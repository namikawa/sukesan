# frozen_string_literal: true

require_relative "scheduling_booking_service"

class SchedulingConversationBooking # rubocop:disable Metrics/ClassLength
  class InvalidOffer < StandardError; end
  class BookingNotDelegated < InvalidOffer; end
  class Unavailable < StandardError; end

  def initialize(service:, settings:, calendar_provider:)
    @service = service
    @settings = settings
    @calendar_provider = calendar_provider
    @policy = SchedulingPolicy.new(settings)
  end

  def offer(record, request_id, starts)
    duration = record.fetch("duration_minutes")
    verify_connection!(record) if record["connection_id"] || record["offer"]
    ticket = @service.conversation_query(request_id)
    validate_offer!(ticket, duration, starts)
    slots = starts.map { |start| slot_view(start, duration) }
    validate_search_windows!(record, slots)
    expires_at = TicketStatus.scheduling_expires_at(ticket)
    { "request_id" => request_id, "slots" => slots, "expires_at" => expires_at.iso8601,
      "connection_id" => ticket.fetch("scheduling_connection_id") }
  rescue SchedulingBookingService::StorageUnavailable
    raise Unavailable, cause: nil
  end

  def offer_current?(record)
    offer = record.fetch("offer")
    verify_connection!(record)
    return false unless Time.now < Time.iso8601(offer.fetch("expires_at")) && future_slots?(offer)

    reusable?(record)
  end

  def plan(record, reply)
    authorize!(record)
    active_query = reusable?(record)
    choice = choice_from(record.fetch("offer"), reply)
    return prepare_approval(record, choice, bounds: nil) if legacy_owner_period?(record)

    allowed_choice = within_owner_period(record, choice)
    result = plan_allowed(record, allowed_choice, active_query:)
    return result if result&.key?("request_id") || result&.key?("unsearched_period") || choice == allowed_choice

    prepare_approval(record, choice)
  end

  def approval_plan(record)
    authorize!(record)
    refresh_request(record.fetch("duration_minutes"), **exact_choice(record.fetch("approval")))
  end

  def resume_plan(record)
    authorize!(record)
    if legacy_owner_period?(record) && !record["approved_slot"]
      return prepare_approval(record, choice_from(record.fetch("offer"), record.fetch("reply")), bounds: nil)
    end

    request_id = record.fetch("booking").fetch("request_id")
    return { "request_id" => request_id } if @service.conversation_query(request_id)

    refresh_request(record.fetch("duration_minutes"), **booking_choice(record))
  rescue SchedulingBookingService::StorageUnavailable
    raise Unavailable, cause: nil
  end

  def book(record)
    request_id = record.fetch("booking").fetch("request_id")
    @service.book(request_id:, intent: intent_for(record)).merge("request_id" => request_id)
  rescue SchedulingBookingService::NotFound
    { "status" => "unknown", "request_id" => request_id }
  end

  def lookup(record, include_expired_query: false, check_calendar: false)
    request_id = record.fetch("booking").fetch("request_id")
    lookup_result(record, request_id:, include_expired_query:, check_calendar:).merge("request_id" => request_id)
  rescue SchedulingBookingService::NotFound
    if include_expired_query
      return { "status" => "conflict", "reason" => "request_unverifiable", "request_id" => request_id }
    end

    { "status" => "unknown", "request_id" => request_id }
  end

  private

  def lookup_result(record, **)
    if legacy_owner_period?(record) && !record["approved_slot"]
      expected = intent_for(record, choice: choice_from(record.fetch("offer"), record.fetch("reply")))
      return @service.lookup(**) { |recorded| compatible_legacy_intent?(recorded, expected) }
    end

    @service.lookup(intent: intent_for(record), **)
  end

  def compatible_legacy_intent?(recorded, expected)
    return recorded == expected unless expected.key?("windows")
    return false unless recorded.is_a?(Hash) && recorded.except("windows") == expected.except("windows")

    # 過去の委任期間は復元せず、保存された予約の時間帯が実際の同意範囲内だったかを読む。
    consented = SchedulingTimeWindows.parse(expected.fetch("windows"))
    SchedulingTimeWindows.parse(recorded["windows"]).all? do |start, finish|
      SchedulingTimeWindows.cover?(consented, start, finish)
    end
  rescue ArgumentError
    false
  end

  def intent_for(record, choice: booking_choice(record))
    selection = if choice.key?(:allowed_starts)
                  { "selected_starts" => choice.fetch(:allowed_starts).map(&:iso8601) }
                else
                  { "windows" => SchedulingTimeWindows.dump(choice.fetch(:allowed_windows)) }
                end
    metadata = { "attendees" => [], "send_invites" => false, "conversation_id" => record.fetch("id") }
    record.slice("requester_name", "title").merge(selection, metadata)
  end

  def booking_choice(record)
    return exact_choice(record.fetch("approved_slot")) if record["approved_slot"]

    within_owner_period(record, choice_from(record.fetch("offer"), record.fetch("reply")))
  end

  def exact_choice(slot)
    { allowed_starts: [Time.iso8601(slot.fetch("starts_at")).getutc] }
  end

  def within_owner_period(record, choice)
    return choice unless record.key?("start_date")

    first, last = owner_period(record)
    if choice.key?(:allowed_starts)
      seconds = record.fetch("duration_minutes") * 60
      starts = choice.fetch(:allowed_starts).select { |start| first <= start && start + seconds <= last }
      return { allowed_starts: starts }
    end

    { allowed_windows: SchedulingTimeWindows.intersect(choice.fetch(:allowed_windows), [[first, last]]) }
  end

  def owner_period(record)
    SchedulingTimeWindows.parse_window(record["owner_period"])
  rescue ArgumentError
    raise Unavailable, cause: nil
  end

  def legacy_owner_period?(record)
    record.key?("start_date") && !record.key?("owner_period")
  end

  def plan_allowed(record, choice, active_query:)
    return if choice.values.first.empty?

    return { "request_id" => record.fetch("offer").fetch("request_id") } if active_query && choice.key?(:allowed_starts)

    refresh_request(record.fetch("duration_minutes"), **choice)
  end

  def prepare_approval(record, choice, bounds: owner_period(record))
    duration = record.fetch("duration_minutes")
    _, result = search_reply(duration, choice)
    first, last = bounds
    slot = result.slots.find { |candidate| !bounds || candidate.starts_at < first || last < candidate.ends_at }
    return no_slot(result) unless slot

    { "approval" => slot_view(slot.starts_at.iso8601, duration) }
  end

  def validate_offer!(ticket, duration, starts)
    if ticket && ticket["status"] == SchedulingBookingService::QUERY &&
       ticket["scheduling_duration_minutes"] == duration &&
       (starts - ticket.fetch("scheduling_offered_starts")).empty? && within_search?(ticket, starts, duration)
      return
    end

    raise InvalidOffer, "同じ所要時間で検索した候補から提示する日時を選んでください。"
  end

  def within_search?(ticket, starts, duration)
    first, last = ticket.fetch_values("scheduling_start_date", "scheduling_end_date").map { |date| Date.iso8601(date) }
    days = first..last
    windows = search_windows(ticket)
    starts.all? do |start|
      local_start = Time.iso8601(start).getlocal
      days.cover?(local_start.to_date) &&
        (!windows || SchedulingTimeWindows.cover?(windows, local_start, local_start + (duration * 60)))
    end
  end

  def search_windows(ticket)
    windows = ticket["scheduling_search_windows"]
    SchedulingTimeWindows.parse(windows) if windows
  end

  def validate_search_windows!(record, slots)
    reply = record.fetch("reply", {})
    stored = record["search_windows"] || reply["windows"]
    return unless stored

    windows = SchedulingTimeWindows.parse(stored)
    return if slots.all? do |slot|
      start, finish = slot.fetch_values("starts_at", "ends_at").map { |value| Time.iso8601(value) }
      SchedulingTimeWindows.cover?(windows, start, finish)
    end

    raise InvalidOffer, "相手が最後に希望した時間帯内で提示する候補を選んでください。"
  end

  def future_slots?(offer)
    offer.fetch("slots").none? do |slot|
      AvailabilitySearch.too_soon?(Time.iso8601(slot.fetch("starts_at")), now: Time.now)
    end
  end

  def authorize!(record)
    allowed = @policy.auto_confirm? && @policy.duration_allowed?(record.fetch("duration_minutes"))
    raise BookingNotDelegated, "委任設定でこの予約が許可されていません。" unless allowed

    verify_connection!(record)
  end

  def verify_connection!(record)
    connection_id = record["connection_id"] || record.fetch("offer").fetch("connection_id")
    return if @service.conversation_connection?(connection_id)

    raise InvalidOffer, "候補を検索した Google 連携を確認してください。"
  end

  def reusable?(record)
    offer = record.fetch("offer")
    ticket = @service.conversation_query(offer.fetch("request_id"), include_expired: true)
    expires_at = Time.iso8601(offer.fetch("expires_at"))
    return Time.now < expires_at if ticket && ticket["status"] == SchedulingBookingService::QUERY
    return false if rejected_for_conversation?(ticket, record.fetch("id"))

    # Firestore で検索記録が消えた場合も、予約試行が残っている期間だけ未試行と判断できる。
    return false if ticket.nil? && expired_query_only?(expires_at)

    raise Unavailable, "提示に使った予約依頼の状態を確認してください。"
  rescue SchedulingBookingService::StorageUnavailable
    raise Unavailable, cause: nil
  end

  def rejected_for_conversation?(ticket, id)
    ticket && ticket["status"] == SchedulingBookingService::REJECTED &&
      ticket.dig("scheduling_intent", "conversation_id") == id
  end

  def expired_query_only?(expires_at)
    checked_at = Time.now
    oldest_attempt_expiry = expires_at - TicketStatus::SCHEDULING_QUERY_TTL + TicketStatus::SCHEDULING_RESULT_TTL
    expires_at <= checked_at && checked_at < oldest_attempt_expiry
  end

  def slot_view(start, duration)
    starts_at = Time.iso8601(start).getlocal
    { "starts_at" => starts_at.iso8601, "ends_at" => (starts_at + (duration * 60)).iso8601 }
  end

  def choice_from(offer, reply)
    return { allowed_windows: SchedulingTimeWindows.parse(reply.fetch("windows")) } if reply.key?("windows")

    slot = offer.fetch("slots").fetch(reply.fetch("selected_position") - 1)
    { allowed_starts: [Time.iso8601(slot.fetch("starts_at")).getutc] }
  end

  def refresh_request(duration_minutes, **choice)
    period, result = search_reply(duration_minutes, choice)
    return no_slot(result) if result.slots.empty?

    request_id = @service.issue(**period, slots: result.slots, windows: choice[:allowed_windows])
    return { "request_id" => request_id } if SchedulingBookingService.stored_request_id?(request_id)

    raise Unavailable
  end

  def search_reply(duration_minutes, choice)
    period = reply_period(duration_minutes, choice)
    [period, reply_search.search_allowed(**period, **choice)]
  rescue Unavailable
    raise
  rescue StandardError => e
    warn "[SchedulingConversationBooking] 合意した候補の再検索に失敗: #{e.class}"
    raise Unavailable, cause: nil
  end

  def reply_period(duration_minutes, choice)
    dates = choice.values.flatten.map { |instant| instant.getlocal.to_date }
    start_date, end_date = dates.minmax
    { start_date:, end_date:, duration_minutes: }
  end

  def reply_search
    calendar = @calendar_provider.call
    raise Unavailable unless calendar

    SchedulingAvailabilitySearch.new(settings: @settings, calendar_client: calendar,
                                     pending_events: @service.method(:pending_events))
  end

  def no_slot(result)
    rejected = { "status" => "rejected", "reason" => "no_available_slot" }
    return rejected unless result.unsearched_start_date

    period = { "start_date" => result.unsearched_start_date.iso8601, "end_date" => result.unsearched_end_date.iso8601 }
    rejected.merge("unsearched_period" => period)
  end
end
