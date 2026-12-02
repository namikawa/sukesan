# frozen_string_literal: true

require "json"
require "securerandom"
require_relative "booking_service"
require_relative "masked_access_logger"
require_relative "scheduling_availability_search"
require_relative "scheduling_booking_event"

# 単一の依頼記録に対する状態判定と書き込み順序をここで管理する。
class SchedulingBookingService # rubocop:disable Metrics/ClassLength
  class NotFound < StandardError; end
  class StorageUnavailable < StandardError; end

  STORED_REQUEST_ID_PATTERN = /\Aavailability_[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[0-9a-f]{4}-[0-9a-f]{12}\z/
  QUERY = "scheduling_query"
  PENDING = "scheduling_pending"
  REJECTED = "scheduling_rejected"
  LINKED = "scheduling_linked"
  LINK_TARGET_STATES = [PENDING, REJECTED, "used", "cancelled"].freeze
  REQUEST_BINDING = %w[scheduling_key_id scheduling_connection_id scheduling_duration_minutes].freeze

  def self.booking_id(request_id)
    short_id(internal_token(request_id))
  end

  def self.internal_token(request_id)
    OpenSSL::HMAC.hexdigest("SHA256", SCHEDULING_REQUEST_ID_KEY, request_id)
  end

  def self.short_id(token)
    "~#{MaskedAccessLogger.token_short_id(LOG_TOKEN_ID_KEY, token)}"
  end

  def self.stored_request_id?(request_id)
    request_id.is_a?(String) && request_id.ascii_only? && STORED_REQUEST_ID_PATTERN.match?(request_id)
  end

  # 呼び出し側は予約ロック内で最新のキー・設定・Google 連携を取得する。
  def initialize(key_id:, settings:, calendar_client:, connection_id:, admin_email:, now: nil, on_confirmation: nil,
                 on_confirmed_ticket: nil)
    @key_id = key_id
    @settings = settings
    @policy = SchedulingPolicy.new(settings)
    @calendar_client = calendar_client
    @connection_id = connection_id
    @admin_email = admin_email
    @now = now
    @on_confirmation = on_confirmation
    @on_confirmed_ticket = on_confirmed_ticket
  end

  def issue(start_date:, end_date:, duration_minutes:, slots:, booking_available: true, windows: nil)
    return new_request_id(stored: false) unless SCHEDULING_BOOKING_ENABLED && booking_available

    request_id = new_request_id(stored: true)
    attrs = {
      "scheduling_key_id" => @key_id, "scheduling_connection_id" => @connection_id,
      "scheduling_start_date" => start_date.iso8601, "scheduling_end_date" => end_date.iso8601,
      "scheduling_duration_minutes" => duration_minutes,
      "scheduling_offered_starts" => slots.map { |slot| slot.starts_at.getutc.iso8601 }
    }
    attrs["scheduling_search_windows"] = SchedulingTimeWindows.dump(windows) if windows
    save_request(request_id, attrs) ? request_id : new_request_id(stored: false)
  end

  def pending_events(now:) = PendingSchedulingSlots.events(connection_id: @connection_id, now: now)

  # 会話が提示できるのは、このキーと現在の Google 連携で検索した依頼の枠だけ。
  def conversation_query(request_id, include_expired: false)
    ticket = find_request(request_id, include_expired:)
    raise StorageUnavailable unless same_connection?(ticket)

    ticket
  rescue NotFound
    nil
  end

  def conversation_connection?(connection_id)
    @connection_id.is_a?(String) && @connection_id == connection_id
  end

  def book(request_id:, intent:, &)
    ticket = find_request(request_id)
    return start_booking(ticket, intent, &) if ticket["status"] == QUERY

    return outcome("conflict", "reason" => "content_mismatch") unless same_intent?(ticket, intent)

    result_for(ticket)
  rescue StorageUnavailable
    outcome("unknown")
  end

  def lookup(request_id:, intent: nil, include_expired_query: false, check_calendar: false)
    ticket = find_request(request_id, include_expired: include_expired_query)
    raise NotFound if ticket["status"] != QUERY && expired?(ticket, now)

    return outcome("conflict", "reason" => "content_mismatch") unless lookup_intent_matches?(ticket, intent)

    result_for(ticket, check_calendar:)
  rescue StorageUnavailable
    outcome("unknown")
  end

  # 受付の可否は保存済みの元予約だけで判定する。未確認の予約は再照会しない。
  def booking_change_intake(record, original: booking_change_original_for(record))
    return outcome("unavailable") unless original && original["status"] == "used" && same_connection?(original)

    expires_at = booking_change_expires_at(original)
    now >= expires_at ? outcome("expired") : outcome("eligible", "expires_at" => expires_at.iso8601)
  rescue NotFound, StorageUnavailable, KeyError, ArgumentError, TypeError
    outcome("unavailable")
  end

  def booking_change_original_for(record)
    booking = record["booking"]
    return unless record["status"] == "completed" && booking.is_a?(Hash) && booking["status"] == "confirmed"

    original = booking_change_request(booking["request_id"]) || retained_booking_change(record)
    original if booking_change_matches?(original, record)
  end

  private

  def booking_change_request(request_id)
    ticket = find_request(request_id, include_expired: true)
    booking_change_original(ticket)
  rescue NotFound
    nil
  end

  def retained_booking_change(record)
    booking = record.fetch("booking")
    TicketStore.booking_change_tickets.find do |ticket|
      ticket["scheduling_key_id"] == @key_id &&
        ticket.dig("booking_change", "conversation_id") == record["id"] &&
        ticket.dig("booking_change", "request_id") == booking["request_id"]
    end
  rescue StandardError => e
    warn "[SchedulingBookingService] 予約変更の読み込み失敗: #{e.class}"
    raise StorageUnavailable, cause: nil
  end

  def booking_change_original(ticket)
    return ticket unless ticket["status"] == LINKED
    return if ticket["scheduling_link_outside_search"] == true

    original = linked_original(ticket, include_expired: true)
    original if original && original_slot_in_search?(original, ticket)
  rescue NoMethodError
    # 保存済みの合意を読み取れなければ、紐付けた元予約を確かめられない。
    nil
  end

  def booking_change_matches?(ticket, record)
    return false unless ticket && (ticket["status"] == "used" || ticket["booking_change"])

    intent = ticket["scheduling_intent"]
    return false unless intent.is_a?(Hash) && intent["conversation_id"] == record.fetch("id")

    booking = record.fetch("booking")
    booking["booking_id"] == self.class.short_id(ticket.fetch("token")) &&
      booking.values_at("starts_at", "ends_at") == initial_slot(ticket)
  end

  def booking_change_expires_at(ticket)
    starts_at, ends_at = ticket.fetch_values("slot_start", "slot_end").map { |value| Time.iso8601(value) }
    raise ArgumentError unless starts_at < ends_at

    [starts_at, TicketStatus.scheduling_result_expires_at(ticket.fetch("attempted_at"))].min
  end

  def new_request_id(stored:)
    uuid = SecureRandom.uuid
    uuid[14] = "8" unless stored # 照会専用の UUID は保存先が利用可能になっても予約に使わない。
    "availability_#{uuid}"
  end

  def save_request(request_id, attrs)
    candidates = pending_references(attrs)
    attrs["scheduling_pending_references"] = candidates unless candidates.empty?
    TicketStore.create_scheduling!(self.class.internal_token(request_id), attrs: attrs, now: now)
  rescue StorageUnavailable
    false
  rescue StandardError => e
    warn "[SchedulingBookingService] 依頼の発行に失敗: #{e.class}"
    false
  end

  def comparable_intent(intent)
    intent&.merge("attendees" => intent.fetch("attendees").map(&:downcase))
  end

  def same_intent?(ticket, intent)
    comparable_intent(ticket["scheduling_intent"]) == comparable_intent(intent)
  end

  def lookup_intent_matches?(ticket, intent)
    ticket["status"] == QUERY || !intent || same_intent?(ticket, intent)
  end

  def now = @now || Time.now

  def calendar_client
    @calendar_client = @calendar_client.call if @calendar_client.respond_to?(:call)
    @calendar_client
  rescue StandardError => e
    warn "[SchedulingBookingService] Google 連携の取得失敗: #{e.class}"
    @calendar_client = nil
  end

  def find_request(request_id, **)
    raise NotFound unless SCHEDULING_BOOKING_ENABLED
    raise NotFound unless self.class.stored_request_id?(request_id)

    ticket = read_ticket(self.class.internal_token(request_id), **)
    raise NotFound unless ticket && ticket["scheduling_key_id"] == @key_id

    ticket
  end

  def read_ticket(token, **)
    TicketStore.find_scheduling(token, now: now, **)
  rescue StandardError => e
    warn "[SchedulingBookingService] 依頼の読み込み失敗: #{e.class}"
    raise StorageUnavailable, cause: nil
  end

  def transition(ticket, status, attrs = {})
    token = ticket.fetch("token")
    return unless TicketStore.update_scheduling!(token, from: ticket.fetch("status"),
                                                        attrs: attrs.merge("status" => status), now: now)

    ticket.merge(attrs, "status" => status)
  rescue StandardError => e
    warn "[SchedulingBookingService] 依頼の保存失敗: #{e.class}"
    raise StorageUnavailable, cause: nil
  end

  def start_booking(ticket, intent, &)
    original = matching_original(ticket, intent)
    return link_to_original(ticket, intent, original) if original
    return outcome("rejected", "reason" => "upstream_error") if @connection_id == :unavailable

    reason = policy_rejection(ticket, intent)
    return reject(ticket, intent, reason) if reason
    return outcome("rejected", "reason" => "upstream_error") unless calendar_client

    found = search_allowed(ticket, intent)
    return outcome("rejected", "reason" => "upstream_error") unless found

    unsearched = unsearched_period(found)
    slot = current_slot(found.slots)
    return reject(ticket, intent, "no_available_slot", unsearched) unless slot

    submit_booking(ticket, intent, slot, unsearched, &)
  end

  # 発行時に未確認だった予約は、確定や取り消しが先に済んでも元の記録を参照する。
  def pending_references(ticket)
    pending_records(ticket).each_with_object({}) do |original, references|
      digest = agreement_fingerprint(original.fetch("scheduling_intent"))
      references[digest] ||= attempt_reference(original)
    end
  end

  def matching_original(ticket, intent)
    references = saved_references(ticket)
    unless references.empty?
      digest = agreement_fingerprint(intent)
      return referenced_original(references.fetch(digest), ticket, intent) if references.key?(digest)
    end

    pending_records(ticket).find { |original| same_agreement?(original, ticket, intent) }
  end

  def saved_references(ticket)
    references = ticket.fetch("scheduling_pending_references", {})
    raise StorageUnavailable unless references.is_a?(Hash)

    references
  end

  def attempt_reference(ticket) = ticket.slice("token", "attempted_at")

  def pending_records(ticket)
    TicketStore.scheduling_pending(now: now).select do |original|
      original["status"] == PENDING && same_binding?(original, ticket)
    end
  rescue StandardError => e
    warn "[SchedulingBookingService] 未確認の依頼の読み込み失敗: #{e.class}"
    raise StorageUnavailable, cause: nil
  end

  def referenced_original(reference, ticket, intent)
    return legacy_original(reference, ticket, intent) if reference.is_a?(String)

    raise StorageUnavailable unless valid_attempt_reference?(reference, ticket)
    return reference if attempt_expired?(reference)

    original = read_ticket(reference.fetch("token"))
    return reference if original.nil? && attempt_expired?(reference)

    raise StorageUnavailable unless matching_attempt?(original, reference, ticket, intent)

    original
  end

  def legacy_original(token, ticket, intent)
    raise StorageUnavailable unless valid_reference_token?(token, ticket)

    original = read_ticket(token, include_expired: true)
    raise StorageUnavailable unless valid_original?(original, ticket, intent)

    original
  end

  def valid_reference_token?(token, ticket)
    token.is_a?(String) && /\A[0-9a-f]{64}\z/.match?(token) && token != ticket["token"]
  end

  def valid_attempt_reference?(reference, ticket)
    reference.is_a?(Hash) && valid_reference_token?(reference["token"], ticket)
  end

  def matching_attempt?(original, reference, ticket, intent)
    valid_original?(original, ticket, intent) && original["attempted_at"] == reference["attempted_at"]
  end

  def attempt_expired?(reference)
    now >= TicketStatus.scheduling_result_expires_at(reference.fetch("attempted_at"))
  rescue ArgumentError, KeyError
    raise StorageUnavailable, cause: nil
  end

  # 別リクエストで確定する直前に、その時点までに発行された未送信の同じ用途の依頼へ参照を残す。
  # 呼び出し側の共通ロックで発行と確定の順序を付ける。
  def remember_pending_attempt(original)
    checked_at = now
    reference = attempt_reference(original)
    fingerprint = agreement_fingerprint(original.fetch("scheduling_intent"))
    TicketStore.scheduling_queries(now: checked_at).each do |query|
      remember_reference(query, fingerprint, reference, checked_at) if same_binding?(original, query)
    end
  rescue StandardError => e
    warn "[SchedulingBookingService] 未送信の依頼への参照保存失敗: #{e.class}"
    raise StorageUnavailable, cause: nil
  end

  def remember_reference(query, fingerprint, reference, checked_at)
    saved = saved_references(query)
    return unless TicketTransitions.scheduling_reference_needed?(saved, fingerprint, reference)

    updated = TicketStore.remember_scheduling_reference!(
      query.fetch("token"), fingerprint: fingerprint, reference: reference, now: checked_at
    )
    raise StorageUnavailable unless updated
  end

  def valid_original?(original, ticket, intent)
    original && LINK_TARGET_STATES.include?(original["status"]) && same_agreement?(original, ticket, intent)
  end

  def agreement_fingerprint(intent)
    fields = comparable_intent(intent)
    fields["windows"] = fields["windows"].map { |window| window.sort.to_h } if fields["windows"]
    OpenSSL::HMAC.hexdigest("SHA256", SCHEDULING_REQUEST_ID_KEY, "intent:#{JSON.generate(fields.sort.to_h)}")
  end

  def same_binding?(original, ticket)
    original.values_at(*REQUEST_BINDING) == ticket.values_at(*REQUEST_BINDING)
  end

  def same_agreement?(original, ticket, intent)
    same_binding?(original, ticket) && same_intent?(original, intent)
  end

  def link_to_original(ticket, intent, original)
    attrs = { "scheduling_linked_token" => original.fetch("token"), "scheduling_intent" => intent,
              "attempted_at" => original.fetch("attempted_at") }
    unless attempt_expired?(original) || original_slot_in_search?(original, ticket)
      attrs["scheduling_link_outside_search"] = true
    end
    linked = transition(ticket, LINKED, attrs)
    return outcome("unknown") unless linked
    raise NotFound if attempt_expired?(linked)

    result_for(linked)
  end

  def original_slot_in_search?(original, ticket)
    first, last = search_dates(ticket)
    starts_at, ends_at = initial_slot(original).map { |value| Time.iso8601(value.to_s) }
    raise ArgumentError unless starts_at < ends_at

    return false unless local_day_start(first) <= starts_at && ends_at <= local_day_start(last + 1)

    windows = search_windows(ticket)
    windows.nil? || SchedulingTimeWindows.cover?(windows, starts_at, ends_at)
  rescue ArgumentError, KeyError
    raise StorageUnavailable, cause: nil
  end

  def initial_slot(ticket)
    initial = ticket["scheduling_initial_slot"]
    initial ? initial.values_at("starts_at", "ends_at") : ticket.values_at("slot_start", "slot_end")
  end

  def local_day_start(date) = Time.local(date.year, date.month, date.day)

  def search_dates(ticket)
    ticket.fetch_values("scheduling_start_date", "scheduling_end_date").map { |value| Date.iso8601(value) }
  end

  def policy_rejection(ticket, intent)
    return "booking_disabled" unless @policy.auto_confirm?
    return "calendar_changed" unless same_connection?(ticket)
    return "duration_not_allowed" unless @policy.duration_allowed?(ticket.fetch("scheduling_duration_minutes"))
    return "attendees_not_allowed" if !@policy.allow_attendees? && !intent.fetch("attendees").empty?

    "unoffered_slot" unless offered_starts?(ticket, intent)
  end

  def offered_starts?(ticket, intent)
    (Array(intent["selected_starts"]) - ticket.fetch("scheduling_offered_starts")).empty?
  end

  def same_connection?(ticket)
    @connection_id && ticket["scheduling_connection_id"] == @connection_id
  end

  def search_windows(ticket)
    return unless ticket.key?("scheduling_search_windows")

    SchedulingTimeWindows.parse(ticket.fetch("scheduling_search_windows"))
  rescue ArgumentError
    raise StorageUnavailable, cause: nil
  end

  def search_allowed(ticket, intent)
    duration = ticket.fetch("scheduling_duration_minutes")
    start_date, end_date = search_dates(ticket)
    search = SchedulingAvailabilitySearch.new(
      settings: @settings, calendar_client: calendar_client, pending_events: method(:pending_events)
    )
    search.search_allowed(
      start_date:, end_date:, duration_minutes: duration, now: now,
      **booking_constraints(intent, search_windows(ticket), duration)
    )
  rescue StorageUnavailable
    raise
  rescue StandardError => e
    warn "[SchedulingBookingService] 空き枠の再検索失敗: #{e.class}"
    nil
  end

  def booking_constraints(intent, search_windows, duration)
    if intent.key?("selected_starts")
      starts = intent.fetch("selected_starts").map { |value| Time.iso8601(value) }
      if search_windows
        starts.select! { |start| SchedulingTimeWindows.cover?(search_windows, start, start + (duration * 60)) }
      end
      return { allowed_starts: starts }
    end

    agreed_windows = SchedulingTimeWindows.parse(intent.fetch("windows"))
    allowed = search_windows ? SchedulingTimeWindows.intersect(search_windows, agreed_windows) : agreed_windows
    { allowed_windows: allowed }
  end

  def unsearched_period(found)
    return unless found.unsearched_start_date

    { "start_date" => found.unsearched_start_date.iso8601, "end_date" => found.unsearched_end_date.iso8601 }
  end

  def current_slot(slots)
    checked_at = now
    slots.find { |slot| !AvailabilitySearch.too_soon?(slot.starts_at, now: checked_at) }
  end

  def reject(ticket, intent, reason, unsearched = nil)
    attrs = { "scheduling_intent" => intent, "scheduling_rejection_reason" => reason,
              "scheduling_unsearched_period" => unsearched }
    rejected = transition(ticket, REJECTED, attrs)
    rejected ? result_for(rejected) : outcome("unknown")
  end

  def submit_booking(ticket, intent, slot, unsearched, &)
    return outcome("rejected", "reason" => "request_expired") if expired?(ticket, now)

    return outcome("unknown") unless transition(ticket, PENDING, pending_attrs(ticket, intent, slot, unsearched))

    # 別の依頼へ残す参照には、ストアが記録した試行時刻を使う。
    pending = read_ticket(ticket.fetch("token"))
    return outcome("unknown") unless pending && pending["status"] == PENDING

    reason = unsent_rejection(ticket, slot)
    return reject(pending, intent, reason, unsearched) if reason

    register_pending(pending, slot, &)
  end

  def unsent_rejection(ticket, slot)
    checked_at = now
    return "request_expired" if expired?(ticket, checked_at)

    "no_available_slot" if AvailabilitySearch.too_soon?(slot.starts_at, now: checked_at)
  end

  def register_pending(pending, slot)
    registration, etag = SchedulingBookingEvent.new(@calendar_client, pending).register(slot)
    if registration == :rejected
      return reject(pending, pending["scheduling_intent"], "upstream_rejected", pending["scheduling_unsearched_period"])
    end

    confirmed = registration == :confirmed ? confirm(pending, etag:) : reconcile(pending)
    return outcome("unknown") unless confirmed

    yield confirmed if block_given?
    booking_outcome("confirmed", confirmed)
  end

  def expired?(ticket, checked_at) = checked_at >= TicketStatus.scheduling_expires_at(ticket)

  def pending_attrs(ticket, intent, slot, unsearched)
    {
      "scheduling_intent" => intent, "scheduling_unsearched_period" => unsearched,
      "scheduling_admin_email" => @admin_email, "requester" => intent.fetch("requester_name"),
      "title" => intent.fetch("title"), "attendees" => intent.fetch("attendees"),
      "slot_start" => slot.starts_at.iso8601, "slot_end" => slot.ends_at.iso8601,
      "event_id" => BookingService.event_id(EVENT_ID_KEY, "scheduling:#{ticket.fetch('token')}")
    }
  end

  def reconcile(ticket)
    return unless same_connection?(ticket) && calendar_client

    registration, etag = SchedulingBookingEvent.new(@calendar_client, ticket).state_with_etag
    confirm(ticket, etag:) if registration == :confirmed
  end

  def confirm(ticket, etag: nil)
    remember_pending_attempt(ticket)
    confirmed = save_confirmation(ticket, etag) || read_confirmed_attempt(ticket)
    return unless confirmed

    @on_confirmation&.call(self.class.short_id(ticket.fetch("token")))
    @on_confirmed_ticket&.call(confirmed)
    confirmed
  end

  def save_confirmation(ticket, etag)
    attrs = etag ? { "scheduling_event_etag" => etag } : {}
    transition(ticket, "used", attrs)
  rescue StorageUnavailable
    nil
  end

  # 確定の応答が不明なときは、予約ロック内で同じ試行の保存を確認する。
  def read_confirmed_attempt(ticket)
    saved = read_ticket(ticket.fetch("token"))
    return unless saved && saved["status"] == "used"

    identity = %w[token attempted_at event_id]
    saved if saved.values_at(*identity) == ticket.values_at(*identity)
  end

  def result_for(ticket, check_calendar: false)
    case ticket["status"]
    when QUERY then outcome("no_record")
    when PENDING
      confirmed = reconcile(ticket)
      confirmed ? booking_outcome("confirmed", confirmed) : outcome("unknown")
    when REJECTED then outcome("rejected", "reason" => ticket["scheduling_rejection_reason"], **period_outcome(ticket))
    when LINKED then linked_result(ticket, check_calendar:)
    when "used", "cancelled" then saved_booking_outcome(ticket, check_calendar:)
    else outcome("unknown")
    end
  end

  def saved_booking_outcome(ticket, check_calendar:)
    if TicketStatus.change_protected?(ticket) && ticket.dig("booking_change", "status") == "unknown"
      return outcome("unknown")
    end

    if ticket["status"] == "cancelled"
      return booking_outcome("cancelled", ticket).merge("google_deleted" => ticket["google_deleted"] == true)
    end

    check_calendar ? checked_booking_outcome(ticket) : booking_outcome("confirmed", ticket)
  end

  def checked_booking_outcome(ticket)
    return outcome("unknown") unless same_connection?(ticket) && calendar_client

    case SchedulingBookingEvent.new(@calendar_client, ticket).state
    when :confirmed then booking_outcome("confirmed", ticket)
    when :missing then booking_outcome("cancelled", ticket).merge("google_deleted" => true)
    else outcome("unknown")
    end
  end

  def linked_result(ticket, check_calendar: false)
    return outside_search_conflict if ticket["scheduling_link_outside_search"] == true

    original = linked_original(ticket)
    return outcome("unknown") unless original
    return outside_search_conflict unless original_slot_in_search?(original, ticket)

    result_for(original, check_calendar:)
  end

  def linked_original(ticket, **)
    original = read_ticket(ticket.fetch("scheduling_linked_token"), **)
    return unless valid_original?(original, ticket, ticket.fetch("scheduling_intent"))

    original if original["attempted_at"] == ticket["attempted_at"]
  end

  def outside_search_conflict = outcome("conflict", "reason" => "original_outside_search")

  def booking_outcome(status, ticket)
    id = self.class.short_id(ticket.fetch("token"))
    outcome(status, "booking_id" => id, "starts_at" => ticket["slot_start"], "ends_at" => ticket["slot_end"],
                    **period_outcome(ticket))
  end

  def period_outcome(ticket)
    period = ticket["scheduling_unsearched_period"]
    period ? { "unsearched_period" => period } : {}
  end

  def outcome(status, attrs = {}) = { "status" => status }.merge(attrs)
end # rubocop:enable Metrics/ClassLength
