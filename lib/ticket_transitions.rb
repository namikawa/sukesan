# frozen_string_literal: true

require "time"
require_relative "ticket_status"

# チケットの状態遷移（純粋ロジック）。現在のチケット内容から遷移後の内容を計算する。
# 永続化と排他（file=flock / firestore=トランザクション）は各バックエンドが担い、
# ここは「遷移できるかの判定」と「遷移後ハッシュの組み立て」だけを持つ（両バックエンドで共有）。
#
# 戻り値の規約: 遷移できる場合は [遷移後のチケット, 呼び出し側へ返す値]、できない場合は nil。
module TicketTransitions
  module_function

  # 予約（現行のカレンダー登録）: active → used。
  def use(ticket, attrs:, now:)
    return nil unless TicketStatus.active?(ticket, now: now)

    [ticket.merge(attrs).merge("status" => "used", "used_at" => now.iso8601), true]
  end

  # 予約失敗時の巻き戻し: used / held → active（保存した入力値・仮押さえ関連キーも消す）。
  # 遷移元を限定し、終端（revoked/cancelled）や不正状態からは戻せないようにする。
  # - used: 通常予約（use! 後にカレンダー登録失敗）の巻き戻し（BookingService）。
  # - held: 仮押さえイベントの作成が途中失敗したときの巻き戻し（HoldService.rollback_attempted）。
  REACTIVATABLE_FROM = %w[used held].freeze

  def reactivate(ticket)
    return nil unless REACTIVATABLE_FROM.include?(ticket["status"])
    return nil if TicketStatus.scheduling?(ticket)

    updated = ticket.except("status", "used_at", "requester", "title", "slot_start", "slot_end",
                            "attendees", "event_id", "idempotency_key", "holds", "held_at", "holder_key",
                            "calendar_connection_id", "calendar_operation_id", "calendar_operation_confirmed")
                    .merge("status" => "active")
    [updated, true]
  end

  def confirm_calendar_operation(ticket, operation_id)
    return unless TicketStatus.calendar_unconfirmed?(ticket) && ticket["calendar_operation_id"] == operation_id

    confirmed = ticket.merge("calendar_operation_confirmed" => true)
    confirmed.delete("holds") if confirmed["status"] == "used"
    [confirmed, true]
  end

  # 確定済み予約の取消: used → cancelled。取り消せるのは event_id を保存しているチケットだけで、
  # 未保存の used（event_id 保存より前に登録された既存チケット）は削除対象の予定を特定できないため受理しない。
  # 呼び出し側が Google の予定を削除できるよう、遷移前のチケットを返す（revoke と同じ流儀）。
  # 仮押さえの全取りやめと同じ cancelled に合流させ、取消日時（cancelled_at）で区別できるようにする。
  def cancel_booking(ticket, now:)
    return if TicketStatus.change_protected?(ticket)
    return nil unless TicketStatus.status(ticket, now: now) == "used" && !ticket["event_id"].to_s.empty?

    cancelled = ticket.merge("status" => "cancelled", "cancelled_at" => now.iso8601)
    cancelled["google_deleted"] = false if TicketStatus.scheduling?(ticket)
    [cancelled, ticket]
  end

  # 元の操作を照合し、予約・保護枠・連絡記録を同じ書き込みで切り替える。
  def update_booking_change(ticket, expected:, attrs:, now:)
    return unless TicketStatus.scheduling?(ticket) && %w[used cancelled].include?(ticket["status"])
    return unless ticket["booking_change"] == expected
    return if expected.nil? && (ticket["status"] != "used" || now >= TicketStatus.scheduling_expires_at(ticket))

    updated = ticket.merge(attrs)
    [updated, updated]
  end

  def create_scheduling(token, attrs:, now:)
    attrs.except("attempted_at").merge(
      "token" => token, "created_at" => now.iso8601, "status" => "scheduling_query", "scheduling" => true
    )
  end

  SCHEDULING_TRANSITIONS = {
    "scheduling_query" => %w[scheduling_pending scheduling_rejected scheduling_linked].freeze,
    "scheduling_pending" => %w[used scheduling_rejected].freeze
  }.freeze

  def remember_scheduling_reference(ticket, fingerprint:, reference:)
    return unless ticket["status"] == "scheduling_query"

    references = ticket.fetch("scheduling_pending_references", {})
    return [ticket, true] unless scheduling_reference_needed?(references, fingerprint, reference)

    [ticket.merge("scheduling_pending_references" => references.merge(fingerprint => reference)), true]
  end

  def scheduling_reference_needed?(references, fingerprint, reference)
    !references.key?(fingerprint) || references[fingerprint] == reference.fetch("token")
  end

  def update_scheduling(ticket, from:, attrs:, now:)
    return nil unless ticket["status"] == from
    return confirm_scheduling_deletion(ticket, attrs) if from == "cancelled"

    target = attrs["status"]
    return nil unless SCHEDULING_TRANSITIONS.fetch(from, []).include?(target)

    update_scheduling_record(ticket.except("scheduling_pending_references"), attrs, now)
  end

  def update_scheduling_record(ticket, attrs, now)
    return link_scheduling(ticket, attrs) if attrs["status"] == "scheduling_linked"

    updated = ticket.merge(attrs.except("token", "scheduling", "created_at", "attempted_at", "used_at"))
    updated["attempted_at"] = now.iso8601 if ticket["status"] == "scheduling_query"
    updated["used_at"] = now.iso8601 if attrs["status"] == "used"
    [updated, true]
  end

  def link_scheduling(ticket, attrs)
    link = attrs.slice("status", "scheduling_linked_token", "scheduling_intent", "attempted_at",
                       "scheduling_link_outside_search")
    linked = ticket.merge(link)
    # 原本が期限切れでも、別依頼として再送されないよう同じ期限の記録を残す。
    TicketStatus.scheduling_expires_at(linked)
    [linked, true]
  end

  def confirm_scheduling_deletion(ticket, attrs)
    return nil unless attrs["status"] == "cancelled" && attrs["google_deleted"] == true
    return nil if ticket["google_deleted"] == true

    [ticket.merge("google_deleted" => true), true]
  end

  # 仮押さえ: active → held。attrs には requester/title/holds/holder_key を渡す。
  def hold(ticket, attrs:, now:)
    return nil unless TicketStatus.active?(ticket, now: now)

    [ticket.merge(attrs).merge("status" => "held", "held_at" => now.iso8601), true]
  end

  # 仮押さえから 1 件を選んで確定: held → used。選択スロットの日時を確定内容として記録し、
  # 確定前の holds（呼び出し側がイベントの件名更新・削除に使う）を返す。
  # 決定したイベントの ID は use（通常の予約）と同じくトップレベルの event_id に保存する
  # （取消＝cancel_booking が「チケット保存値の event_id」だけを対象にするため）。
  def confirm_hold(ticket, slot_start:, attrs:, now:)
    chosen = find_hold(ticket, slot_start, now: now)
    return nil if chosen.nil?

    updated = ticket.except("holds", "holder_key").merge(attrs)
                    .merge("status" => "used", "used_at" => now.iso8601,
                           "slot_start" => chosen["slot_start"], "slot_end" => chosen["slot_end"],
                           "event_id" => chosen["event_id"])
    # 決定と残りの候補の処理を確認するまでは、元の仮押さえ枠も空き判定に使う。
    updated["holds"] = ticket["holds"] if TicketStatus.calendar_unconfirmed?(updated)
    [updated, ticket["holds"]]
  end

  # 仮押さえから 1 件を取り除く。最後の 1 件を取り除いた場合は cancelled（終了）へ遷移する。
  # 取り除いた hold エントリを返す。
  def remove_hold(ticket, slot_start:, now:)
    removed = find_hold(ticket, slot_start, now: now)
    return nil if removed.nil?

    rest = ticket["holds"] - [removed]
    updated = if rest.empty?
                ticket.except("holds", "holder_key").merge("status" => "cancelled")
              else
                ticket.merge("holds" => rest)
              end
    [updated, removed]
  end

  # 仮押さえをすべて取りやめて終了: held → cancelled。取りやめた holds を返す。
  def cancel_hold(ticket, now:)
    return nil unless TicketStatus.held?(ticket, now: now)

    [ticket.except("holds", "holder_key").merge("status" => "cancelled"), ticket["holds"]]
  end

  # 管理者による無効化: active / held、または held のまま期限切れ → revoked。仮押さえ中だった場合の
  # 残イベント掃除用に、遷移前のチケットを返す。期限切れの仮押さえは自動では掃除しないため、残った
  # [仮ブロック] をここで掃除できるよう受け付ける。未使用のまま期限切れは掃除するものが無いため受け付けない。
  def revoke(ticket, now:)
    revocable = %w[active held].include?(TicketStatus.status(ticket, now: now)) ||
                TicketStatus.expired_hold?(ticket, now: now)
    return nil unless revocable

    [ticket.except("holds", "holder_key").merge("status" => "revoked"), ticket]
  end

  # held のチケットから slot_start（ISO8601 文字列）が一致する hold エントリを探す。
  # クライアントにはイベント ID を渡さず、スロット開始時刻をキーとして照合するための関数。
  def find_hold(ticket, slot_start, now:)
    return nil unless TicketStatus.held?(ticket, now: now)

    Array(ticket["holds"]).find { |hold| hold["slot_start"] == slot_start }
  end
end
