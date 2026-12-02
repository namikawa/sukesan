# frozen_string_literal: true

require "openssl"
require_relative "token_cipher"
require_relative "ticket_status"
require_relative "stores/file_ticket_store"

# 1回限りのスケジュール調整 URL（チケット）ストアのファサード。
#
# 公開 API は変えず、STORE_BACKEND（file/firestore）で永続化の実装（アダプタ）を切り替える。
# 状態判定（status/active?/held?）は永続化に依存しない純粋ロジック（TicketStatus）へ委譲する。
module TicketStore
  module_function

  # 起動時に暗号鍵（32 バイト）とバックエンドを設定する（TokenStore と同じ鍵を渡す）。
  def configure(key, backend: ENV.fetch("STORE_BACKEND", "file"))
    @backend = build_backend(backend, key)
  end

  def build_backend(name, key)
    cipher = TokenCipher.new(key)
    case name
    when "file" then FileTicketStore.new(cipher: cipher)
    when "firestore" then build_firestore_backend(cipher, key)
    else raise "未対応の STORE_BACKEND: #{name}"
    end
  end

  # Firestore 関連の require は firestore モードのときだけ行う（file モードで重い gem を読み込まない）。
  # doc id 用の HMAC 鍵は暗号鍵から用途別に派生する（生 token を doc id に出さないため）。
  def build_firestore_backend(cipher, key)
    require_relative "stores/firestore_client"
    require_relative "stores/firestore_ticket_store"
    doc_id_key = OpenSSL::HMAC.digest("SHA256", key, "sukesan-ticket-doc-id")
    FirestoreTicketStore.new(cipher: cipher, firestore: FirestoreClient.build, doc_id_key: doc_id_key)
  end

  def backend
    @backend || raise("TicketStore.configure が未実行です")
  end

  # --- 永続化（アダプタへ委譲） ---
  # ttl_hours: 発行時に選んだ有効期間（許可値の検証は呼び出し側で TicketStatus.normalize_ttl_hours を通す）。
  def create(now: Time.now, ttl_hours: TicketStatus::DEFAULT_TTL_HOURS) = backend.create(now: now, ttl_hours: ttl_hours)
  def find(token, now: Time.now) = backend.find(token, now: now)
  def all(now: Time.now, strict: false) = backend.all(now: now, strict: strict)
  def use!(token, attrs:, now: Time.now) = backend.use!(token, attrs: attrs, now: now)
  def reactivate!(token, now: Time.now) = backend.reactivate!(token, now: now)
  def revoke(token, now: Time.now) = backend.revoke(token, now: now)
  def cancel_booking!(token, now: Time.now) = backend.cancel_booking!(token, now: now)

  # 予約ロック内で使う。保存応答を失っても、この呼び出しが書いた試行と一致する場合は続行できる。
  # SDK のブロック再実行が先に保存した行を読むと、例外を発生させず遷移不可を返すこともある。
  def start_calendar_operation(token, status:, operation_id:, now:, recovered:, &)
    result = calendar_transition_result("操作前の状態", &)
    return result if result && result != :unconfirmed

    saved = calendar_operation_record(token, operation_id, status: status, now: now)
    return :unconfirmed if saved == :unconfirmed
    return recovered if TicketStatus.calendar_unconfirmed?(saved)

    result
  end

  def confirm_calendar_operation!(token, operation_id, status:, now: Time.now) # rubocop:disable Naming/PredicateMethod
    confirmed = calendar_transition_result("操作結果") do
      backend.confirm_calendar_operation!(token, operation_id, now: now)
    end
    return true if confirmed == true

    saved = calendar_operation_record(token, operation_id, status: status, now: now)
    saved.is_a?(Hash) && saved["calendar_operation_confirmed"] == true
  end

  def calendar_transition_result(subject)
    yield
  rescue StandardError => e
    warn "[TicketStore] カレンダーの#{subject}の保存確認に失敗: #{e.class}"
    :unconfirmed
  end

  def calendar_operation_record(token, operation_id, status:, now:)
    return unless operation_id.is_a?(String) && !operation_id.empty?

    ticket = backend.find(token, now: now, strict: true)
    ticket if ticket&.values_at("token", "status", "calendar_operation_id") == [token, status, operation_id]
  rescue StandardError => e
    warn "[TicketStore] カレンダー操作記録の再読込に失敗: #{e.class}"
    :unconfirmed
  end
  private_class_method :calendar_transition_result, :calendar_operation_record

  # 操作できるのは通常一覧の期間内に表示される行。照会中のみ見える ID も衝突検出に使う。
  def api_id_candidates(now: Time.now)
    listed_since = now - (FileTicketStore::RETENTION_DAYS * 86_400)
    scheduling_since = now - TicketStatus::SCHEDULING_QUERY_TTL - TicketStatus::SCHEDULING_RESULT_TTL
    cutoff = [listed_since, scheduling_since].min
    backend.tickets_for_api_id(now: now, cutoff: cutoff).filter_map do |ticket, indexed_at|
      api_id_candidate(ticket, now: now, cutoff: cutoff, listed_since: listed_since, indexed_at: indexed_at)
    end
  end

  def api_id_candidate(ticket, now:, cutoff:, listed_since:, indexed_at:)
    created = Time.iso8601(ticket.fetch("created_at"))
    return if created < cutoff

    listed = listed_in_api?(ticket, created: created, indexed_at: indexed_at, cutoff: listed_since)
    return unless listed || visible_scheduling_id?(ticket, now: now)

    token = ticket.fetch("token")
    raise ArgumentError, "invalid ticket token" unless token.is_a?(String) && !token.empty?

    [ticket, listed]
  end

  def listed_in_api?(ticket, created:, indexed_at:, cutoff:)
    indexed_at.is_a?(Time) && indexed_at >= cutoff && created >= cutoff && TicketStatus.listed?(ticket)
  end

  def visible_scheduling_id?(ticket, now:)
    status = ticket["status"]
    finished_booking = TicketStatus.scheduling?(ticket) && %w[used cancelled].include?(status)
    return false unless status == "scheduling_pending" || finished_booking

    now < TicketStatus.scheduling_expires_at(ticket)
  end
  private_class_method :api_id_candidate, :listed_in_api?, :visible_scheduling_id?

  # --- 秘書の日程調整 ---
  def create_scheduling!(token, attrs:, now: Time.now) = backend.create_scheduling!(token, attrs: attrs, now: now)
  def find_scheduling(token, now: Time.now, **) = backend.find_scheduling(token, now: now, **)

  def update_scheduling!(token, from:, attrs:, now: Time.now)
    backend.update_scheduling!(token, from: from, attrs: attrs, now: now)
  end

  def scheduling_pending(now: Time.now) = backend.scheduling_pending(now: now)
  def booking_change_tickets = backend.booking_change_tickets

  def update_booking_change!(token, expected:, attrs:, now: Time.now)
    backend.update_booking_change!(token, expected:, attrs:, now:)
  end

  def scheduling_queries(now: Time.now) = backend.scheduling_queries(now: now)

  def pending_for_availability(now:)
    backend.pending_availability_candidates(now: now).select do |ticket|
      TicketStatus.pending_for_availability?(ticket, now: now)
    end
  end

  def remember_scheduling_reference!(token, fingerprint:, reference:, now: Time.now)
    backend.remember_scheduling_reference!(token, fingerprint: fingerprint, reference: reference, now: now)
  end

  # Google の削除は成立済み。確認結果を書けなくても取消は完了として報告する。
  def record_scheduling_deletion(token)
    attrs = { "status" => "cancelled", "google_deleted" => true }
    update_scheduling!(token, from: "cancelled", attrs: attrs)
  rescue StandardError => e
    warn "[TicketStore] Google での削除確認の保存失敗: #{e.class}"
    false
  end

  # --- 仮押さえ（複数カレンダー仮押さえ機能） ---
  def hold!(token, attrs:, now: Time.now) = backend.hold!(token, attrs: attrs, now: now)

  def confirm_hold!(token, slot_start:, attrs:, now: Time.now)
    backend.confirm_hold!(token, slot_start: slot_start, attrs: attrs, now: now)
  end

  def remove_hold!(token, slot_start:, now: Time.now) = backend.remove_hold!(token, slot_start: slot_start, now: now)
  def cancel_hold!(token, now: Time.now) = backend.cancel_hold!(token, now: now)
  # 予約の臨界区間用ロック（backend ごとに適切なものを返す: file=flock / firestore=プロセス内 Mutex）。
  def booking_lock = backend.booking_lock

  # --- 状態判定（純粋ロジックへ委譲） ---
  def status(ticket, now: Time.now) = TicketStatus.status(ticket, now: now)
  def active?(ticket, now: Time.now) = TicketStatus.active?(ticket, now: now)
  def held?(ticket, now: Time.now) = TicketStatus.held?(ticket, now: now)
  def expired_hold?(ticket, now: Time.now) = TicketStatus.expired_hold?(ticket, now: now)
end
