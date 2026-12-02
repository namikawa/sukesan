# frozen_string_literal: true

require_relative "google_calendar_client"
require_relative "scheduling_availability_search"
require_relative "scheduling_booking_change_result_check"
require_relative "scheduling_time_windows"
require_relative "ticket_status"

class SchedulingBookingChangeCalendar
  include SchedulingBookingChangeResultCheck

  OriginalUnverified = GoogleSchedulingEvents::OriginalUnverified
  DEFINITE_REJECTIONS = [400, 401, 403, 404, 405, 410, 412, 422].freeze

  def initialize(settings:, calendar_client:, connection_id:, pending_events: nil)
    @settings = settings
    @calendar_client = calendar_client
    @connection_id = connection_id
    @pending_events = pending_events
  end

  def original_event(ticket)
    return unless same_connection?(ticket)

    event = get_event(ticket)
    event if original_matches?(ticket, event)
  rescue StandardError => e
    warn "[SchedulingBookingChangeCalendar] 元予約の照合失敗: #{e.class}"
    nil
  end

  # 拒否を受けた試行を解決するため、版が変わっていても元の予定と日時が残っているかを確かめる。
  def original_at?(ticket)
    same_connection?(ticket) && GoogleSchedulingEvents.single_organized_at?(
      get_event(ticket), ticket.fetch("event_id"), original_period(ticket)
    )
  rescue StandardError => e
    warn "[SchedulingBookingChangeCalendar] 元枠の照合失敗: #{e.class}"
    false
  end

  def candidates(ticket, original_event:, start_date:, end_date:, allowed_windows: nil, now: Time.now)
    raise OriginalUnverified unless original_matches?(ticket, original_event)

    duration = allowed_duration(ticket)
    return SchedulingAvailabilitySearch::Result.new(slots: []) unless duration && sendable?(ticket, now:)

    search = change_search(original_event)
    period = { start_date:, end_date:, duration_minutes: duration, now: }
    result = allowed_windows ? search.search_allowed(**period, allowed_windows:) : search.search(**period)
    old_period = original_period(ticket)
    result.slots.reject! { |slot| [slot.starts_at, slot.ends_at] == old_period }
    result
  end

  def available?(ticket, original_event:, starts_at:, ends_at:, now: Time.now)
    raise OriginalUnverified unless original_matches?(ticket, original_event)

    destination = [starts_at, ends_at]
    return false unless sendable?(ticket, destination:, now:) && allowed_duration(ticket)
    return false if destination == original_period(ticket)

    change_search(original_event).slot_available?(starts_at, ends_at, now:)
  end

  # 送信開始の保存直後にも、実際の送信時刻で確かめられる条件。
  def sendable?(ticket, destination: nil, now: Time.now)
    starts_at, ends_at = original_period(ticket)
    return false unless starts_at < ends_at && now < starts_at
    return false unless now < TicketStatus.scheduling_result_expires_at(ticket.fetch("attempted_at"))

    destination.nil? || valid_destination?(destination, ends_at - starts_at, now)
  rescue ArgumentError, KeyError, TypeError
    false
  end

  def apply(ticket, original_event:, operation_id:, destination: nil)
    return [:unknown] unless original_matches?(ticket, original_event) && valid_operation_id?(operation_id)

    id, etag = original_event.values_at("id", "etag")
    return apply_cancellation(id, etag) unless destination

    starts_at, ends_at = destination
    event = @calendar_client.reschedule_event(id, etag:, starts_at:, ends_at:, operation_id:)
    change_result(event, id, operation_id, destination)
  rescue OAuth2::Error => e
    rejection_result(e, cancellation: destination.nil?)
  rescue StandardError => e
    warn "[SchedulingBookingChangeCalendar] Google 操作結果を確認できません: #{e.class}"
    [:unknown]
  end

  def reconcile(ticket, operation_id:, destination:)
    return [:unknown] unless destination && same_connection?(ticket)

    change_result(get_event(ticket), ticket.fetch("event_id"), operation_id, destination)
  rescue StandardError => e
    warn "[SchedulingBookingChangeCalendar] 変更結果の照合失敗: #{e.class}"
    [:unknown]
  end

  private

  def get_event(ticket) = @calendar_client.get_scheduling_event(ticket.fetch("event_id"))

  def same_connection?(ticket)
    !@calendar_client.nil? && @connection_id.is_a?(String) && !@connection_id.empty? &&
      @connection_id == ticket["scheduling_connection_id"]
  end

  def original_matches?(ticket, event)
    return false unless same_connection?(ticket) && event.is_a?(Hash)

    etag = GoogleSchedulingEvents.strong_etag(ticket["scheduling_event_etag"])
    !etag.nil? && event["etag"] == etag &&
      GoogleSchedulingEvents.single_organized_at?(event, ticket.fetch("event_id"), original_period(ticket))
  rescue ArgumentError, KeyError, TypeError
    false
  end

  def original_period(ticket)
    ticket.fetch_values("slot_start", "slot_end").map { |value| SchedulingTimeWindows.parse_timestamp(value) }
  end

  def allowed_duration(ticket)
    starts_at, ends_at = original_period(ticket)
    duration, remainder = (ends_at.to_i - starts_at.to_i).divmod(60)
    duration if remainder.zero? && SchedulingPolicy.new(@settings).duration_allowed?(duration)
  end

  def valid_destination?(destination, duration, now)
    return false unless destination.is_a?(Array) && destination.size == 2

    starts_at, ends_at = destination
    starts_at.is_a?(Time) && ends_at.is_a?(Time) && starts_at.subsec.zero? && ends_at - starts_at == duration &&
      !AvailabilitySearch.too_soon?(starts_at, now:)
  end

  def change_search(original_event)
    SchedulingAvailabilitySearch.new(settings: @settings, calendar_client: @calendar_client,
                                     pending_events: @pending_events, exclude_original: original_event,
                                     step_minutes: AvailabilitySearch::DURATION_STEP_MINUTES)
  end

  def matching_change?(event, id, operation_id, destination)
    GoogleSchedulingEvents.single_organized_at?(event, id, destination) && operation_marked?(event, operation_id)
  end

  def operation_marked?(event, operation_id)
    return false unless valid_operation_id?(operation_id)

    event.dig("extendedProperties", "private", GoogleSchedulingEvents::CHANGE_OPERATION_PROPERTY) == operation_id
  end

  def valid_operation_id?(value) = value.is_a?(String) && value.bytesize.between?(1, 1024)

  def apply_cancellation(id, etag)
    @calendar_client.delete_event_if_match(id, etag:) == :deleted ? [:confirmed] : [:unknown]
  end

  def change_result(event, id, operation_id, destination)
    return [:unknown] unless matching_change?(event, id, operation_id, destination)

    [:confirmed, GoogleSchedulingEvents.strong_etag(event["etag"])]
  end

  def rejection_result(error, cancellation:)
    status = error.response&.status
    return [:unknown] if cancellation && [404, 410].include?(status)

    DEFINITE_REJECTIONS.include?(status) ? [:rejected] : [:unknown]
  end
end
