# frozen_string_literal: true

require "openssl"
require "securerandom"
require "time"
require_relative "ticket_store"
require_relative "google_calendar_client"
require_relative "pending_scheduling_slots"

# ワンタイム URL からの予約登録（中核トランザクション）を担うサービス。
#
# 二重予約防止・チケット消費順序・外部 API 失敗時のロールバックという整合性/セキュリティの核を、
# HTTP 層から分離して単体テスト可能にする。Web 関心（params 検証・HTTP ステータス・session/flash）は
# ルート側に残す。
class BookingService
  # status: :ok / :slot_taken / :ticket_used / :api_failure / :idempotency_conflict /
  # :unconfirmed / :connection_changed / :replayed
  Result = Struct.new(:status, :meet_link, :ticket, keyword_init: true)

  # 入力（token・冪等キーなど）から決定的に導く Google イベント ID。再試行で同じ ID になり、
  # Google 側の一意制約（409）で重複作成を防ぐ。入力は直接使わず HMAC で隠す
  # （hex は base32hex の部分集合で ID 制約を満たす）。material に用途を含めて ID 空間を分ける。
  def self.event_id(key, material)
    "sukesan#{OpenSSL::HMAC.hexdigest('SHA256', key, material)[0, 40]}"
  end

  def initialize(lock:, availability:, calendar_client:, event_id_key:, connection_id: nil, connection_valid: nil)
    @lock = lock
    @availability = availability
    @calendar_client = calendar_client
    @event_id_key = event_id_key
    @connection_id = connection_id
    @connection_valid = connection_valid
  end

  # token を消費し、event を Google カレンダーへ登録する。予約は 1 件ずつ直列化し、別トークン同士が
  # 同じ枠をほぼ同時に予約しても、後続はロック内の再確認で先行予約を検知して弾ける。
  # send_invites: true ならゲストのオプトインとして参加者へ Google の標準招待メールを送る（既定は送らない）。
  # private_event: true なら visibility=private で作成する（共有相手には「予定あり」とだけ表示）。
  # event_id: 登録に使う Google イベント ID（未指定なら token から導く）。外部システムからの直接予約は
  # Idempotency-Key 由来の ID を渡し、リトライ時の重複作成を Google 側の 409 で吸収する。
  def call(token:, event:, ticket_attrs:, attendees: [], request_meet: false, send_invites: false,
           private_event: false, event_id: nil, &replay)
    @lock.synchronize do
      previous = replay&.call
      return Result.new(status: :replayed, ticket: previous) if previous
      return Result.new(status: :connection_changed) unless connection_current?
      # ロック内で最新の空き状況を取り直して再検証する（依頼者が見た古い結果は信用しない）。
      return Result.new(status: :slot_taken) unless @availability.slot_available?(event.starts_at, event.ends_at)

      reserve_and_register(token, event, ticket_attrs, attendees, request_meet: request_meet,
                                                                  send_invites: send_invites,
                                                                  private_event: private_event, event_id: event_id)
    end
  rescue PendingSchedulingSlots::Unavailable
    Result.new(status: :api_failure)
  end

  private

  def connection_current?
    @connection_valid.nil? || @connection_valid.call
  end

  def reserve_and_register(token, event, ticket_attrs, attendees, event_id:, **)
    id = event_id || self.class.event_id(@event_id_key, token.to_s)
    operation_id = SecureRandom.uuid
    now = Time.now
    consumed = consume_ticket(token, ticket_attrs, id, operation_id, now)
    return Result.new(status: :unconfirmed) if consumed == :unconfirmed
    return Result.new(status: :ticket_used) unless consumed

    result = register(token, event, attendees, id: id, id_from_caller: !event_id.nil?, **)
    return result unless result.status == :ok
    return result if TicketStore.confirm_calendar_operation!(token, operation_id, status: "used", now: now)

    Result.new(status: :unconfirmed)
  end

  # Google へ送る前にチケットを消費し、取消に使う event id と結果未確認の試行を保存する。
  def consume_ticket(token, ticket_attrs, id, operation_id, now)
    attrs = ticket_attrs.merge("event_id" => id, "calendar_operation_id" => operation_id,
                               "calendar_connection_id" => @connection_id)
    TicketStore.start_calendar_operation(
      token, status: "used", operation_id: operation_id, now: now, recovered: true
    ) do
      TicketStore.use!(token, attrs: attrs, now: now)
    end
  end

  # id_from_caller: 登録に使う ID を呼び出し側が指定したか（＝ token 由来でないか）。409 の扱いを分けるために使う。
  def register(token, event, attendees, request_meet:, send_invites:, private_event:, id:, id_from_caller:)
    response = @calendar_client.create_event(event, attendees: attendees, request_meet: request_meet,
                                                    send_updates: send_invites ? "all" : "none",
                                                    private_event: private_event, id: id)
    ok_result(response, request_meet)
  rescue GoogleCalendarClient::Conflict => e
    conflict_result(token, e, id_from_caller, id: id, event: event, request_meet: request_meet)
  rescue StandardError => e
    recover_or_fail(token, e, id: id, event: event, request_meet: request_meet)
  end

  def ok_result(response, request_meet)
    Result.new(status: :ok, meet_link: request_meet ? GoogleCalendarClient.meet_link(response) : nil)
  end

  # 同じ event id が既に存在する（409）ときの扱い。
  # token 由来の ID は同じチケットの再試行でしか衝突しないが、既存の予定が今回と同じ枠とは限らない
  # （失敗と表示された前回の試行で作られていて、ゲストが別の枠を選び直した場合など）。そのため
  # recover_or_fail と同じ確認を通し、生きていて時間帯が今回と一致するときだけ成功にする。
  # 呼び出し側が指定した ID（Idempotency-Key 由来）は、取り消して削除済みの予定とも衝突する
  # （Google は削除したイベントの ID を再利用できない）。予定が無いのに成功を返さないよう、
  # token を有効へ戻したうえでキーの衝突として呼び出し側へ伝える。
  def conflict_result(token, error, id_from_caller, id:, event:, request_meet:)
    return recover_or_fail(token, error, id: id, event: event, request_meet: request_meet) unless id_from_caller

    reactivate(token, :idempotency_conflict)
  end

  # 応答の受信に失敗しても Google 側では作成できていることがある（タイムアウト等）。存在を 1 回だけ
  # 確認し、今回の登録が成立していればチケットを used のまま成功として扱う（管理外の予定を残さない）。
  # 確認できない・別の予定だった・確認自体が失敗した場合は曖昧なので、token を有効へ戻して失敗を返す。
  # 原因調査のため例外クラスのみ記録する（メッセージは API 応答＝秘密を含み得るため出さない）。
  def recover_or_fail(token, error, id:, event:, request_meet:)
    created = created_event(id, event)
    return ok_result(created, request_meet) if created

    warn "[BookingService] 登録失敗: #{error.class}（token を有効へ戻します）"
    reactivate(token, :api_failure)
  end

  def reactivate(token, status)
    Result.new(status: TicketStore.reactivate!(token) ? status : :unconfirmed)
  rescue StandardError => e
    warn "[BookingService] 予約失敗後の状態確認失敗: #{e.class}"
    Result.new(status: :unconfirmed)
  end

  # ID の予定を取得し、今回の登録内容と一致すれば返す（無い・削除済み・別の予定・確認自体が失敗した場合は nil）。
  # 冪等キー由来の ID は、一覧の対象（30 日）より前に同じキーで登録した予定や、同じキーの並行実行が
  # 作った予定とも一致し得る。token 由来の ID も、前回の試行で別の枠に作られた予定と一致し得る。
  # 別の予定を今回の成功と誤認しないよう、時間帯の一致まで確認する（GoogleCalendarClient.live_at?）。
  # 比較はエポック秒で行う（Google への送信・チケット保存は iso8601 の秒精度で、候補照合 matches_candidate? も
  # 同じ to_i 比較。サブ秒付きの入力でも送信した予定を回収できる）。
  def created_event(id, event)
    found = @calendar_client.get_event(id)
    found if GoogleCalendarClient.live_at?(found, event.starts_at, event.ends_at)
  rescue StandardError => e
    warn "[BookingService] 登録結果の確認失敗: #{e.class}"
    nil
  end
end
