# frozen_string_literal: true

require_relative "slack_notifier"
require_relative "booking_change_labels"

module SchedulingBookingChangeOwnerNotice
  private

  def consult(change, reason, status: "owner_review")
    add_owner_notice(change.merge("status" => status, "reason" => reason), "consult")
  end

  def add_owner_notice(change, type)
    notices = change.fetch("owner_notices", [])
    identity = change.slice("id", "kind", "status", "reason", "original", "destination", "evidence", "selection",
                            "actual_slot", "observed_slot")
    identity["type"] = type
    return change if notices.any? { |notice| notice["identity"] == identity }

    notice = { "identity" => identity, "text" => owner_message(change, type), "state" => "pending" }
    change.merge("owner_delivery" => "pending", "owner_notices" => notices + [notice])
  end

  def deliver_owner
    return unless @change

    notices = @change.fetch("owner_notices", [])
    if notices.any? { |notice| notice["state"] == "sending" }
      changed = notices.map { |notice| notice["state"] == "sending" ? notice.merge("state" => "unknown") : notice }
      persist("owner_notices" => changed, "owner_delivery" => changed.last.fetch("state"))
    end

    return unless SlackNotifier.configured?

    send_pending_owner_notices
  end

  def send_pending_owner_notices
    @change.fetch("owner_notices", []).each_with_index do |notice, index|
      next unless notice["state"] == "pending"

      set_notice_state(index, "sending")
      delivery = transmit_notice(notice.fetch("text"))
      set_notice_state(index, delivery)
    end
  end

  def transmit_notice(text)
    delivery = SlackNotifier.deliver(text)
    %i[sent rejected].include?(delivery) ? delivery.to_s : "unknown"
  rescue StandardError => e
    warn "[SchedulingBookingChange] 所有者への連絡結果を確認できませんでした: #{e.class}"
    "unknown"
  end

  def set_notice_state(index, state)
    notices = @change.fetch("owner_notices").dup
    notices[index] = notices.fetch(index).merge("state" => state)
    persist("owner_notices" => notices, "owner_delivery" => notices.last.fetch("state"))
  end

  def owner_message(change, type)
    id = change.fetch("conversation_id")
    action = BookingChangeLabels::KINDS.fetch(change["kind"])
    lines = ["Slack 予約の変更・取消", "依頼者: #{@ticket['requester']}", "件名: #{@ticket['title']}",
             "案件 #{id}", "依頼 #{action}"]
    lines.concat(owner_message_slots(change))
    lines << owner_message_state(change, type)
    base_url = ENV.fetch("APP_BASE_URL", "").delete_suffix("/")
    lines << "#{base_url}/admin/scheduling/booking-changes/#{id}"
    lines.join("\n")
  end

  def owner_message_slots(change)
    if (earlier = change["observed_slots"])
      return ["直前の変更前 #{japan_slot(earlier.fetch('original'))}",
              "直前の変更後 #{japan_slot(earlier.fetch('destination'))}"]
    end

    { "original" => "元の日時", "destination" => "変更先", "actual_slot" => "所有者が確認した日時",
      "observed_slot" => "配信前に取得した現在の日時" }.filter_map do |field, label|
      "#{label} #{japan_slot(change[field])}" if change[field]
    end
  end

  def owner_message_state(change, type)
    return owner_result_message(change) if type == "result"
    return BookingChangeLabels.reason(change["result_hold_reason"]) if type.start_with?("peer_")

    BookingChangeLabels.reason(change["reason"])
  end

  def owner_result_message(change)
    status = change.fetch("status")
    return "所有者がGoogleカレンダーで確認した日時を記録しました。" if status == "rescheduled" && change["manual"]

    { "rescheduled" => "日程を変更しました。", "cancelled" => "予約を取り消しました。",
      "unchanged" => "元の予約日時を維持しました。",
      "rejected" => "操作は成立しませんでした。#{BookingChangeLabels.reason(change['reason'])}" }.fetch(status)
  end

  def japan_slot(slot)
    parse_slot(slot).map { |time| BookingChangeLabels.date_and_clock(time.getlocal("+09:00")) }.join("〜")
  end
end
