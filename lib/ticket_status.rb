# frozen_string_literal: true

require "time"

# チケットの状態判定。保存内容（ハッシュ）に対する純粋ロジックで、永続化方式（file/firestore）に依存しない。
# - active（未使用）: 発行（created_at）から ttl_hours（発行時に選択。既定 24 時間）で期限切れ
# - held（仮押さえ中）: 仮押さえ（held_at）から HOLD_TTL_SECONDS（7日）で期限切れ
# - used / revoked / cancelled は終端状態（時間経過で変化しない）
module TicketStatus
  module_function

  # 発行時に選べる有効期間（時間）。許可値以外・未保存（ttl_hours 導入前の既存チケット）は
  # 既定の 24 時間に落とす（fail-closed。改ざん・破損データで無期限化させない）。
  DEFAULT_TTL_HOURS = 24
  ALLOWED_TTL_HOURS = [24, 72, 168].freeze # 24 時間 / 72 時間 / 7 日
  # 仮押さえ後に決定画面を操作できる期間（仮押さえ実行時から）。
  HOLD_TTL_SECONDS = 7 * 24 * 60 * 60

  TERMINAL_STATUSES = %w[used revoked cancelled].freeze
  SCHEDULING_STATES = %w[scheduling_query scheduling_pending scheduling_rejected scheduling_linked].freeze
  TIME_INDEPENDENT_STATUSES = (TERMINAL_STATUSES + SCHEDULING_STATES).freeze
  SCHEDULING_RECORD_STATES = (SCHEDULING_STATES + %w[used cancelled]).freeze
  SCHEDULING_QUERY_TTL = 86_400
  SCHEDULING_RESULT_TTL = 30 * 86_400

  class UnreadableSchedulingTicket < StandardError; end

  # 保存・遷移で扱う正規のステータス集合。これ以外の値（データ破損・改ざん）は "invalid" とみなす。
  # active はハッシュ上では status キー未設定（nil）または "active" のどちらでも表す。
  VALID_STATUSES = (TERMINAL_STATUSES + SCHEDULING_STATES + %w[held active]).freeze

  # 発行時に受け取った有効期間（時間）の正規化。許可外・欠落は既定へ（fail-closed）。
  # POST params（文字列）と保存値（整数）の両方を受ける。
  def normalize_ttl_hours(value)
    hours = value.to_s.to_i
    ALLOWED_TTL_HOURS.include?(hours) ? hours : DEFAULT_TTL_HOURS
  end

  # チケットの有効期間（時間）。ttl_hours 未保存の既存チケットは既定の 24 時間扱い（後方互換）。
  def ttl_hours(ticket)
    normalize_ttl_hours(ticket["ttl_hours"])
  end

  # チケットの有効期限。active は created_at + ttl_hours（発行時に選択）、
  # held は held_at + HOLD_TTL_SECONDS（現行どおり固定）。日時が不正なら ArgumentError。
  def expires_at(ticket)
    if ticket["status"] == "held"
      Time.iso8601(ticket["held_at"].to_s) + HOLD_TTL_SECONDS
    else
      Time.iso8601(ticket["created_at"].to_s) + (ttl_hours(ticket) * 60 * 60)
    end
  end

  def expired?(ticket, now: Time.now)
    expires_at(ticket) < now
  rescue ArgumentError
    true
  end

  # 表示用ステータス: used / revoked / cancelled / expired / held / active / unconfirmed / invalid
  # 未知の status 値（データ破損・改ざん）は fail-closed で "invalid" を返し、active?/held? を
  # false にして操作（予約・仮押さえ・決定）を一切許さない。
  def status(ticket, now: Time.now)
    raw = ticket["status"]
    return "invalid" unless raw.nil? || VALID_STATUSES.include?(raw)
    return "unconfirmed" if calendar_unconfirmed?(ticket)
    return raw if TIME_INDEPENDENT_STATUSES.include?(raw)
    return "expired" if expired?(ticket, now: now)

    raw == "held" ? "held" : "active"
  end

  def active?(ticket, now: Time.now)
    !ticket.nil? && status(ticket, now: now) == "active"
  end

  # 仮押さえ中（決定・削除の操作が可能な状態）か。
  def held?(ticket, now: Time.now)
    !ticket.nil? && status(ticket, now: now) == "held"
  end

  # 保存上の status が held のまま期限を過ぎたか（決定・削除はできないが、カレンダーに
  # [仮ブロック] が残り得るため、管理者の無効化で掃除する対象になる）。
  def expired_hold?(ticket, now: Time.now)
    !ticket.nil? && ticket["status"] == "held" && status(ticket, now: now) == "expired"
  end

  def scheduling?(ticket) = ticket["scheduling"] == true

  def change_protected?(ticket) = ticket.dig("booking_change", "protected") == true

  def retain_booking_change?(ticket)
    change = ticket["booking_change"]
    return false unless change
    return true if change_protected?(ticket) || incomplete_owner_notices?(change)
    return true unless %w[rescheduled cancelled unchanged rejected].include?(change["status"])

    %w[peer_delivery owner_delivery].any? { |key| ![nil, "sent", "not_required"].include?(change[key]) }
  end

  def incomplete_owner_notices?(change)
    change.fetch("owner_notices", []).any? { |notice| notice["state"] != "sent" }
  end

  def calendar_unconfirmed?(ticket)
    ticket&.key?("calendar_operation_id") && ticket["calendar_operation_confirmed"] != true
  end

  def pending_for_availability?(ticket, now:)
    return true if change_protected?(ticket)

    case ticket["status"]
    when "scheduling_pending" then now < scheduling_expires_at(ticket)
    when "used", "held" then calendar_unconfirmed?(ticket)
    else false
    end
  end

  def guest_ticket?(ticket)
    !scheduling?(ticket) && !SCHEDULING_STATES.include?(ticket["status"])
  end

  def listed?(ticket)
    return %w[used cancelled].include?(ticket["status"]) if scheduling?(ticket)

    !SCHEDULING_STATES.include?(ticket["status"])
  end

  def scheduling_expires_at(ticket, token: nil)
    raise ArgumentError unless scheduling_record?(ticket, token)

    status = ticket["status"]
    raise ArgumentError if status == "scheduling_linked" && !scheduling_link?(ticket)

    created = Time.iso8601(ticket["created_at"].to_s)
    return created + SCHEDULING_QUERY_TTL if status == "scheduling_query"

    scheduling_result_expires_at(ticket["attempted_at"])
  rescue ArgumentError
    raise UnreadableSchedulingTicket, "日程調整の依頼記録を読み込めません", cause: nil
  end

  def scheduling_result_expires_at(attempted_at)
    Time.iso8601(attempted_at.to_s) + SCHEDULING_RESULT_TTL
  end

  def scheduling_record?(ticket, token)
    return false unless ticket.is_a?(Hash) && scheduling?(ticket) && SCHEDULING_RECORD_STATES.include?(ticket["status"])

    stored_token = ticket["token"]
    stored_token.is_a?(String) && (token.nil? || stored_token == token)
  end

  def scheduling_link?(ticket)
    original = ticket["scheduling_linked_token"]
    original.is_a?(String) && !original.empty? && original != ticket["token"] && ticket["scheduling_intent"].is_a?(Hash)
  end
end
