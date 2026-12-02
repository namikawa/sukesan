# frozen_string_literal: true

require "securerandom"
require "time"
require_relative "../cross_process_lock"
require_relative "../ticket_status"
require_relative "../ticket_transitions"
require_relative "file_scheduling_tickets"
require_relative "file_ticket_buckets"

# チケットのファイル永続化アダプタ（STORE_BACKEND=file）。
#
# 週次ローテーションのため、ISO 週ごとのファイル（tickets-YYYY-Www.json）に分割して保存する。
# - 検索・更新は直近 SEARCH_WEEKS（3 週）のファイル、一覧は直近 RETENTION_DAYS（30日）分のみを対象とし、
#   古い週ファイルは自動削除する。
# - 保存内容（トークン・依頼者名・予定名・参加者など）は TokenCipher で暗号化し、0600 で保存する。
# - read-modify-write は CrossProcessLock（Mutex＋flock）で直列化する。書き込みはアトミック（tmp→rename）なので、
#   読み取り（find/all）はロック不要。
# - 状態遷移の内容判定・組み立ては TicketTransitions（純粋ロジック）に委譲する。
class FileTicketStore
  include FileSchedulingTickets
  include FileTicketBuckets

  RETENTION_DAYS = 30 # 管理画面の一覧対象（直近 30 日）
  # 物理保持する週ファイル数。当週＋過去 5 週＝6 バケットを保持し、6 週以上前の週ファイルは prune! で物理削除する。
  # 30 日表示を確実にカバーするための最小バケット数でもある（ISO 週境界の最悪ケースで 6 バケット必要）。
  KEEP_WEEKS = 6
  # 検索・更新で探す週ファイル数。チケットの寿命は最長「発行 TTL 7 日（168h）＋仮押さえ 7 日 = 14 日」。
  # 14 日間は ISO 週で最大 3 バケットにまたがり、now / now-7d / now-14d の週が連続してそれを全部
  # カバーするため 3 週分で足りる（TTL の許可値を延ばす場合はここも見直す）。
  # 例外は used → cancelled（cancel_booking!）と無効化（revoke）で、対象は寿命 14 日ではなく一覧（KEEP_WEEKS）
  # から逆引きされたチケット（確定済みの予約・期限切れの仮押さえ）のため、探索範囲も一覧と同じ KEEP_WEEKS に
  # する（一覧に出るのに取消・無効化だけできない、を防ぐ）。
  SEARCH_WEEKS = 3
  # 正規の週ファイル名（キーは "%G-W%V"＝ゼロ埋め）。prune! はこれに一致するファイルだけを削除対象にする。
  BUCKET_FILE_PATTERN = /\Atickets-(\d{4}-W\d{2})\.json\z/

  # 当週のファイルが存在するのに復号・解析できないとき、create が書き込みを中止して送出する
  # （空として扱って上書きすると元のチケットが戻らないため、ファイルはそのまま残す）。
  class UnreadableBucket < StandardError; end
  class UnwritableBucket < StandardError; end

  def initialize(cipher:, dir: nil)
    @cipher = cipher
    @dir = dir
    @lock = CrossProcessLock.new(-> { File.join(self.dir, ".lock") })
  end

  def dir
    @dir || ENV.fetch("TICKETS_DIR") { File.expand_path("../../data/tickets", __dir__) }
  end

  # 予約の臨界区間（空き再確認〜カレンダー登録）を直列化するロック。チケット保存先と同じ
  # ディレクトリにロックファイルを置く。Mutex＋flock で同一ホスト上の複数プロセスでも有効。
  def booking_lock = (@booking_lock ||= CrossProcessLock.new(-> { File.join(dir, ".booking.lock") }))

  # 新しいワンタイム URL を発行し、トークンを返す。ttl_hours は発行時に選んだ有効期間（時間）。
  def create(now: Time.now, ttl_hours: TicketStatus::DEFAULT_TTL_HOURS)
    token = SecureRandom.urlsafe_base64(32)
    ticket = { "token" => token, "created_at" => now.iso8601, "status" => "active", "ttl_hours" => ttl_hours }
    @lock.synchronize { write_new_ticket(ticket, now: now) }
    token
  end

  def find(token, now: Time.now, strict: false)
    _, bucket = find_bucket(token.to_s, now: now, weeks: SEARCH_WEEKS, strict: strict)
    ticket = bucket&.[](token.to_s)
    ticket if ticket && TicketStatus.guest_ticket?(ticket)
  end

  # 直近 RETENTION_DAYS 日に発行されたチケットを新しい順で返す（管理画面の一覧用）。
  def all(now: Time.now, strict: false)
    cutoff = now - (RETENTION_DAYS * 86_400)
    recent_bucket_keys(now, KEEP_WEEKS)
      .flat_map { |key| load_bucket(key, strict: strict).values }
      .select { |t| TicketStatus.listed?(t) && created_after?(t, cutoff) }
      .sort_by { |t| t["created_at"] }
      .reverse
  end

  # 使用可能なら使用済みにして true。使えない場合は false。
  def use!(token, attrs:, now: Time.now)
    apply_transition(token, now: now) { |t| TicketTransitions.use(t, attrs: attrs, now: now) } || false
  end

  # 登録に失敗したときなど、使用可能状態へ戻す。
  def reactivate!(token, now: Time.now)
    apply_transition(token, now: now) { |t| TicketTransitions.reactivate(t) } || false
  end

  def confirm_calendar_operation!(token, operation_id, now: Time.now)
    apply_transition(token, now: now) { |ticket| TicketTransitions.confirm_calendar_operation(ticket, operation_id) }
  end

  # 確定済み予約の取消（used → cancelled）。成功時は遷移前のチケットを返す（失敗は false）。
  # 探索範囲は一覧（KEEP_WEEKS）に合わせる。取消の対象は一覧から選ばれた予約で、SEARCH_WEEKS より
  # 古くても一覧には並ぶため（詳細は見えるのに取消だけできない、という食い違いを作らない）。
  def cancel_booking!(token, now: Time.now)
    apply_transition(token, now: now, weeks: KEEP_WEEKS, strict: true) do |t|
      TicketTransitions.cancel_booking(t, now: now)
    end || false
  end

  # 仮押さえ（active → held）。attrs には requester/title/holds/holder_key を渡す。
  def hold!(token, attrs:, now: Time.now)
    apply_transition(token, now: now) { |t| TicketTransitions.hold(t, attrs: attrs, now: now) } || false
  end

  # 仮押さえから 1 件を選んで確定（held → used）。成功時は確定前の holds を返す（失敗は nil）。
  def confirm_hold!(token, slot_start:, attrs:, now: Time.now)
    apply_transition(token, now: now) do |t|
      TicketTransitions.confirm_hold(t, slot_start: slot_start, attrs: attrs, now: now)
    end
  end

  # 仮押さえから 1 件を取り除く（最後の 1 件なら cancelled へ）。取り除いたエントリを返す（失敗は nil）。
  def remove_hold!(token, slot_start:, now: Time.now)
    apply_transition(token, now: now) { |t| TicketTransitions.remove_hold(t, slot_start: slot_start, now: now) }
  end

  # 仮押さえをすべて取りやめて終了（held → cancelled）。取りやめた holds を返す（失敗は nil）。
  def cancel_hold!(token, now: Time.now)
    apply_transition(token, now: now) { |t| TicketTransitions.cancel_hold(t, now: now) }
  end

  # 管理者による無効化（active/held と期限切れの仮押さえ → revoked）。成功時は遷移前のチケットを返す（失敗は false）。
  # 探索範囲は cancel_booking! と同じく一覧（KEEP_WEEKS）に合わせる。期限切れの仮押さえは SEARCH_WEEKS より
  # 古くても一覧には並ぶため（残った [仮ブロック] が見えるのに無効化だけできない、という食い違いを作らない）。
  def revoke(token, now: Time.now)
    apply_transition(token, now: now, weeks: KEEP_WEEKS) { |t| TicketTransitions.revoke(t, now: now) } || false
  end

  private

  # 呼び出し側が @lock を確保し、読めないファイルがあれば上書き前に中断する。
  def write_new_ticket(ticket, now:)
    key = bucket_key(now)
    data = load_bucket(key, strict: true)
    data[ticket.fetch("token")] = ticket
    write_bucket(key, data, require_sync: TicketStatus.scheduling?(ticket))
    prune!(now: now)
  end

  # 保持する最も古い週（直近 KEEP_WEEKS 週の最古）より古い週ファイルを削除する（create 時に呼ぶ内部処理）。
  # now より新しい週のファイル（週の変わり目に発行が重なった・時計が巻き戻った場合）と、正規の名前でない
  # ファイルは削除しない。キーはゼロ埋めの "%G-W%V" なので、文字列比較で週の前後を判定できる（年をまたいでも可）。
  def prune!(now: Time.now)
    oldest_kept = recent_bucket_keys(now, KEEP_WEEKS).min
    Dir.glob(File.join(dir, "tickets-*.json")).each do |file|
      key = File.basename(file)[BUCKET_FILE_PATTERN, 1]
      next unless key && key < oldest_kept

      prune_old_bucket(key, file)
    end
  end

  def prune_old_bucket(key, file)
    bucket = read_old_bucket(key)
    return unless bucket

    retained = bucket.select { |_, ticket| TicketStatus.retain_booking_change?(ticket) }
    if retained.empty?
      File.delete(file)
    elsif retained.size < bucket.size
      write_bucket(key, retained, require_sync: true)
    end
  end

  def read_old_bucket(key)
    load_bucket(key, strict: true)
  rescue UnreadableBucket
    nil
  rescue SystemCallError, IOError => e
    warn "[FileTicketStore] 古い週ファイルの読み込み失敗 #{key}: #{e.class}"
    nil
  end

  # 状態遷移を read-modify-write で適用する。ブロックは TicketTransitions の規約
  # （[遷移後チケット, 戻り値] または nil）で応答し、nil（遷移不可）なら何も書かず nil を返す。
  # weeks は探索する週ファイル数（既定はチケットの寿命をカバーする SEARCH_WEEKS）。
  def apply_transition(token, now:, weeks: SEARCH_WEEKS, strict: false)
    token = token.to_s
    @lock.synchronize do
      key, data = find_bucket(token, now: now, weeks: weeks, strict: strict)
      return nil if data.nil?

      updated, value = yield(data[token])
      return nil if updated.nil?

      data[token] = updated
      write_bucket(key, data, require_sync: strict)
      value
    end
  end

  def find_bucket(token, now:, weeks:, strict: false)
    recent_bucket_keys(now, weeks).each do |key|
      data = load_bucket(key, strict: strict)
      return [key, data] if data.key?(token)
    end
    nil
  end

  def created_after?(ticket, cutoff)
    Time.iso8601(ticket["created_at"]) >= cutoff
  rescue ArgumentError
    false
  end

  def bucket_key(time)
    time.strftime("%G-W%V")
  end

  def recent_bucket_keys(now, weeks)
    today = now.to_date
    bucket_keys_by_date(today - ((weeks - 1) * 7), today).reverse
  end
end
