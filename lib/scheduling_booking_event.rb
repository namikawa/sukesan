# frozen_string_literal: true

require_relative "google_calendar_client"
require_relative "event_format"

class SchedulingBookingEvent
  DEFINITE_GOOGLE_REJECTIONS = [400, 401, 403, 404, 405, 410, 422].freeze

  def initialize(calendar_client, ticket)
    @calendar_client = calendar_client
    @ticket = ticket
    @id = ticket.fetch("event_id")
  end

  def register(slot)
    send_updates = @ticket.fetch("scheduling_intent").fetch("send_invites") ? "all" : "none"
    response = @calendar_client.create_event(event_for(slot), id: @id, attendees: attendees, send_updates: send_updates)
    return [:unknown] unless matches?(response)

    [:confirmed, confirmed_etag(response)]
  rescue OAuth2::Error => e
    warn "[SchedulingBookingEvent] 予定の登録失敗: #{e.class}"
    response = e.response
    return [:rejected] if response.respond_to?(:status) && DEFINITE_GOOGLE_REJECTIONS.include?(response.status)

    [:unknown]
  rescue StandardError => e
    warn "[SchedulingBookingEvent] 予定の登録失敗: #{e.class}"
    [:unknown]
  end

  def state = state_with_etag.first

  def state_with_etag
    event = @calendar_client.get_event(@id)
    return [:missing] if event.nil? || (event.is_a?(Hash) && event["id"] == @id && event["status"] == "cancelled")
    return [:unknown] unless matches?(event)

    [:confirmed, confirmed_etag(event)]
  rescue StandardError => e
    warn "[SchedulingBookingEvent] 予約結果の照会失敗: #{e.class}"
    [:unknown]
  end

  private

  def event_for(slot)
    requester, title = @ticket.values_at("requester", "title")
    Event.new(source: "google", title: EventFormat.summary(title: title, requester: requester),
              starts_at: slot.starts_at, ends_at: slot.ends_at, all_day: false,
              description: EventFormat.description(requester: requester))
  end

  def attendees
    [@ticket["scheduling_admin_email"], *@ticket.fetch("attendees")].compact.reject(&:empty?).uniq(&:downcase)
  end

  def confirmed_etag(event)
    return unless @ticket.dig("scheduling_intent", "conversation_id")
    return unless GoogleSchedulingEvents.single_organized_at?(event, @id, expected_period)

    GoogleSchedulingEvents.strong_etag(event["etag"])
  end

  def matches?(event)
    return false unless event.is_a?(Hash) && event["id"] == @id && event["status"] != "cancelled"

    GoogleSchedulingEvents.period(event) == expected_period
  rescue GoogleSchedulingEvents::Incomplete
    false
  end

  def expected_period = @ticket.values_at("slot_start", "slot_end").map { |value| Time.iso8601(value) }
end
