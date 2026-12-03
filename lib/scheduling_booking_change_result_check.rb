# frozen_string_literal: true

module SchedulingBookingChangeResultCheck
  def current_occurrence(ticket)
    return [:unavailable] unless same_connection?(ticket)

    id = ticket.fetch("event_id")
    event = get_event(ticket)
    return [:missing] if event.nil?
    return [:unavailable] unless event["id"] == id
    return [:missing] if event["status"] == "cancelled"

    period = GoogleSchedulingEvents.single_organized_period(event, id)
    period ? [:present, period, GoogleSchedulingEvents.strong_etag(event["etag"])] : [:present]
  rescue StandardError => e
    warn "[SchedulingBookingChangeCalendar] 手動結果と対象の予定を照合できません: #{e.class}"
    [:unavailable]
  end

  def result_check(ticket, operation_id:, destination: nil, etag: nil, manual: false, original: false)
    return [:unverifiable] if manual_version_missing?(destination, etag, manual:, original:)
    return [:unavailable] unless same_connection?(ticket)

    id = ticket.fetch("event_id")
    event = get_event(ticket)
    expected = original ? original_period(ticket) : destination
    return cancelled_result(event, id) unless expected

    timed_result(event, id, expected, operation_id:, etag:, manual:, original:)
  rescue StandardError => e
    warn "[SchedulingBookingChangeCalendar] 配信前の結果照合失敗: #{e.class}"
    [:unavailable]
  end

  private

  def manual_version_missing?(destination, etag, manual:, original:)
    manual && destination && !original && !GoogleSchedulingEvents.strong_etag(etag)
  end

  def cancelled_result(event, id)
    return [:current] if event.nil? || (event["id"] == id && event["status"] == "cancelled")

    [:different, GoogleSchedulingEvents.single_organized_period(event, id)]
  end

  def timed_result(event, id, expected, operation_id:, etag:, manual:, original:)
    actual = GoogleSchedulingEvents.single_organized_period(event, id)
    return [:different, actual] unless actual == expected

    version = GoogleSchedulingEvents.strong_etag(event["etag"])
    return [:different, actual] unless original || result_evidence?(event, version, operation_id:, etag:, manual:)

    [:current, nil, version]
  end

  def result_evidence?(event, version, operation_id:, etag:, manual:)
    return false if etag && etag != version

    manual || operation_marked?(event, operation_id)
  end
end
