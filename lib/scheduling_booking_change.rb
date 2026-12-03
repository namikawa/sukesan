# frozen_string_literal: true

require "securerandom"
require_relative "scheduling_booking_change_calendar"
require_relative "scheduling_booking_change_delivery"
require_relative "scheduling_booking_change_execution"
require_relative "scheduling_booking_change_owner_notice"
require_relative "scheduling_booking_change_receipts"

# 呼び出し側は BOOKING_LOCK 内で専用キー・設定・原本を読み直す。
class SchedulingBookingChange # rubocop:disable Metrics/ClassLength
  include SchedulingBookingChangeDelivery
  include SchedulingBookingChangeExecution
  include SchedulingBookingChangeOwnerNotice
  include SchedulingBookingChangeReceipts

  class Conflict < StandardError; end
  class ManualResultMismatch < StandardError; end
  class Unavailable < StandardError; end

  BINDING = %w[account peer thread_id].freeze
  CHOICES = {
    "reschedule_requested" => "reschedule", "cancellation_requested" => "cancel", "needs_clarification" => "clarify"
  }.freeze
  TERMINAL = %w[rescheduled cancelled unchanged rejected].freeze
  UNSENT_PHASES = %w[prepared unverified_original].freeze
  OWNER_NOTICE_ISSUE_STATES = %w[pending sending unknown rejected].freeze
  PUBLIC_FIELDS = %w[id version status kind reason original destination slots offer_message_id offer_version
                     evidence confirmation_message_id processed_through selection position approval_required
                     owner_delivery peer_delivery result_message_id result_hold_reason observed_slots
                     actual_slot observed_slot].freeze
  ACTIONS = %w[observe offer_sent select execute reconcile begin_result result_sent hold_result].freeze
  OFFER_FIELDS = %w[offer_message_id offer_version].freeze
  SLACK_ACCOUNT = /\Aslack:T[A-Z0-9]+:([UW][A-Z0-9]+)\z/
  SLACK_PEER = /\A[UW][A-Z0-9]+\z/
  SLACK_TIMESTAMP = /\A[0-9]{1,16}\.[0-9]{6}\z/

  def self.view(change)
    return unless change

    view = change.slice(*PUBLIC_FIELDS)
    view["owner_delivery"] = "unknown" if view["owner_delivery"] == "sending"
    view["manual"] = true if change["manual"] == true
    view["owner_notice_pending_attention"] = true if owner_notice_needs_attention?(change)
    outcomes = resolvable_outcomes(change)
    view["resolvable"] = outcomes.any?
    view["resolvable_outcomes"] = outcomes if view["resolvable"]
    view
  end

  def self.owner_notice_needs_attention?(change)
    owner_notice_issues(change).any? { |notice| notice["state"] != "pending" }
  end
  private_class_method :owner_notice_needs_attention?

  def self.resolvable_outcomes(change)
    return [] unless change["protected"] == true
    return %w[unchanged moved] if UNSENT_PHASES.include?(change["trial_phase"])
    return [] unless change["status"] == "unknown"

    change["kind"] == "cancel" ? %w[unchanged cancelled moved] : %w[unchanged rescheduled moved]
  end

  def self.owner_notice_issues(change)
    notices = change ? change.fetch("owner_notices", []) : []
    notices.filter_map do |notice|
      next unless OWNER_NOTICE_ISSUE_STATES.include?(notice["state"])

      notice["state"] == "sending" ? notice.merge("state" => "unknown") : notice
    end
  end

  def initialize(record:, ticket:, settings:, connection_id:, calendar_provider:, calendar_identity: nil, clock: nil)
    @record = record
    @ticket = ticket
    @settings = settings
    @connection_id = connection_id
    @calendar_provider = calendar_provider
    @calendar_identity = calendar_identity
    @clock = clock || -> { Time.now }
    @policy = SchedulingPolicy.new(settings)
    @change = ticket["booking_change"]
  end

  def apply(input)
    action = input.fetch("action")
    conflict! unless ACTIONS.include?(action)
    if action == "observe"
      observe(input)
    else
      return replay_closed_change(input) unless @change && @change["id"] == input["change_id"]

      send(action, input)
    end
    deliver_owner
    self.class.view(@change)
  end

  def approve(expected_version:)
    check_version!(expected_version)
    conflict! unless approvable?

    persist("status" => "ready", "reason" => nil, "approval_required" => false, "approval" => approval_binding)
    self.class.view(@change)
  end

  def resolve(expected_version:, outcome:, actual_slot: nil)
    check_version!(expected_version)
    conflict! unless self.class.resolvable_outcomes(@change).include?(outcome)

    record_manual_result(outcome, actual_slot)
    deliver_owner
    self.class.view(@change)
  end

  private

  def approvable?
    return false unless @record && open_for_new_change?
    return false unless @change["status"] == "owner_review" && @change["approval_required"] == true

    policy_problem.nil? && calendar&.original_event(@ticket)
  end

  def observe(input)
    verify_observation!(input)
    if @change && active_change?
      return if protected_trial? || peer_unfinished?

      observe_active(input)
    else
      observe_new(input)
    end
  end

  def observe_new(input)
    return if input["request_status"] == "none" || !open_for_new_change?
    return unless observation_after_anchor?(input)

    notices = self.class.owner_notice_issues(@change)
    changes = new_change(input).merge("owner_notices" => notices, "owner_delivery" => notices.last&.fetch("state"))
    persist_changes(request_plan(changes), **archive_current_change)
  end

  def observe_active(input)
    return if timestamp(input["processed_through"]) < timestamp(@change.fetch("processed_through"))
    return expire_unstarted if start_expired?

    proposed = observation_attributes(input)
    return resume_observation(proposed) if unchanged_evidence?(proposed)

    supersede_observation(proposed)
  end

  def supersede_observation(proposed)
    reason = proposed["history_reason"] || "clarification_required"
    return unless releasable_trial?(reason)

    changes = @change.merge(proposed, "kind" => "clarify").merge(clear_offer)
    changes["evidence"] = @change.fetch("evidence") if proposed["evidence"].empty?
    persist_changes(consult(changes, reason, status: "needs_clarification"))
  end

  def resume_observation(proposed)
    # 候補選択だけを照合した後は、受付時点の同じ証跡で選択と承認を維持する。
    if @change["status"] == "waiting_webhook" && SlackNotifier.configured?
      persist_changes(request_plan(@change.merge(proposed)))
    elsif proposed["processed_through"] != @change["processed_through"]
      persist("processed_through" => proposed["processed_through"])
    end
  end

  def verify_observation!(input)
    conflict! unless slack_participants?
    conflict! unless @record.slice(*BINDING) == input.slice(*BINDING)

    verify_observation_time!(input)
  end

  def slack_participants?
    return false unless @record

    bot = SLACK_ACCOUNT.match(@record["account"].to_s)
    peer = @record["peer"].to_s
    bot && SLACK_PEER.match?(peer) && bot[1] != peer
  end

  def verify_observation_time!(input)
    expected = confirmation_id
    conflict! unless expected == input["confirmation_message_id"]

    confirmed = timestamp(expected)
    through = timestamp(input["processed_through"])
    conflict! unless timestamp(input["thread_id"]) < confirmed
    conflict! unless recent_enough?(through, confirmed)

    verify_evidence_range!(input.fetch("evidence"), evidence_boundary(input, confirmed), through)
  end

  def verify_evidence_range!(evidence, boundary, through)
    valid = evidence.all? do |entry|
      time = timestamp(entry.fetch("message_id"))
      boundary < time && time <= through
    end
    conflict! unless valid
  end

  def evidence_boundary(input, confirmed)
    processed = @ticket.dig("booking_change_anchor", "processed_through")
    return timestamp(processed) if processed && input["request_status"] == "needs_clarification"

    confirmed
  end

  def observation_after_anchor?(input)
    return @change.nil? if input["reason"] == "history_unavailable"

    boundary = timestamp(processed_boundary)
    evidence = input.fetch("evidence")
    evidence.any? && evidence.all? { |entry| timestamp(entry.fetch("message_id")) > boundary }
  end

  def slots_for_earlier_reply(input)
    anchor = @ticket["booking_change_anchor"]
    return unless anchor && anchor["destination"]

    confirmed = timestamp(input.fetch("confirmation_message_id"))
    return unless input.fetch("evidence").any? { |entry| timestamp(entry.fetch("message_id")) < confirmed }

    anchor.slice("original", "destination")
  end

  def unchanged_evidence?(proposed)
    proposed.values_at("request_status", "evidence", "history_reason") ==
      @change.values_at("request_status", "evidence", "history_reason")
  end

  def new_change(input)
    observation_attributes(input).merge(
      "id" => "change_#{SecureRandom.uuid}", "kind" => CHOICES.fetch(input.fetch("request_status")),
      "conversation_id" => @record.fetch("id"), "request_id" => @record.dig("booking", "request_id"),
      "original" => ticket_slot, "offer_version" => 0, "protected" => false,
      "created_at" => now.iso8601, "observed_slots" => slots_for_earlier_reply(input)
    )
  end

  def observation_attributes(input)
    input.slice("confirmation_message_id", "processed_through", "request_status").merge(
      "evidence" => ordered_evidence(input.fetch("evidence")), "history_reason" => input["reason"]
    )
  end

  def request_plan(change)
    return change.merge(webhook_wait) unless SlackNotifier.configured?
    return clarification_plan(change) if change["kind"] == "clarify"

    reason = delegation_problem
    return consult(change, reason) if reason

    event = calendar&.original_event(@ticket)
    return consult(change, "original_unverified") unless event

    return selected_plan(change) if selected_operation?(change)

    offer_plan(change, event)
  end

  def clarification_plan(change)
    consult(change, change["history_reason"] || "clarification_required", status: "needs_clarification")
  end

  def offer_plan(change, event, reason: nil)
    slots = candidates(event)
    return consult(change.merge(clear_offer), "no_available_slot") if slots.empty?

    change.merge(clear_offer, "status" => "offer_ready", "slots" => slots, "reason" => reason,
                              "offer_version" => change.fetch("offer_version") + 1)
  rescue StandardError => e
    warn "[SchedulingBookingChange] 変更候補を検索できませんでした: #{e.class}"
    consult(change.merge(clear_offer), "upstream_error")
  end

  def candidates(event)
    today = now.getlocal.to_date
    slots = delegated_candidates(event, today)
    slots = candidate_slots(event, today, today + 30) if slots.empty?
    slots.first(3).map { |slot| format_slot(slot.starts_at, slot.ends_at) }
  end

  def delegated_candidates(event, today)
    period = owner_period
    first, finish = period
    search_start = [today, first.getlocal.to_date].max
    last_day = (finish - 1).getlocal.to_date
    return [] if search_start > last_day

    candidate_slots(event, search_start, last_day, allowed_windows: [period])
  end

  def candidate_slots(event, start_date, end_date, allowed_windows: nil)
    calendar.candidates(@ticket, original_event: event, start_date:, end_date:, allowed_windows:, now: now).slots
  end

  def selected_plan(change)
    if approved_or_delegated?(change)
      return change.merge("status" => "ready", "reason" => nil, "approval_required" => false)
    end

    consult(change.merge("approval_required" => true), "owner_approval_required")
  end

  def offer_sent(input)
    conflict! unless @change["offer_version"] == input["offer_version"]
    message_id = input.fetch("message_id")
    return if @change["offer_message_id"] == message_id

    conflict! unless @change["status"] == "offer_ready"
    conflict! unless new_message?(message_id)
    return expire_unstarted if start_expired?

    persist("status" => "awaiting_selection", "offer_message_id" => message_id)
  end

  def select(input)
    verify_offer!(input)
    return if @change.values_at("selection", "position") == input.values_at("selection", "position")

    conflict! unless @change["status"] == "awaiting_selection"
    return expire_unstarted if start_expired?

    persist_changes(selected_plan(selection_attributes(input)))
  end

  def selection_attributes(input)
    selection, position = input.fetch_values("selection", "position")
    through = input.fetch("processed_through", selection.fetch("message_id"))
    verify_selection_time!(selection, through)

    @change.merge("selection" => selection, "position" => position, "processed_through" => through,
                  "destination" => slot_for(position))
  end

  def slot_for(position)
    return if position.zero?

    @change.fetch("slots")[position - 1] || conflict!
  end

  def verify_selection_time!(selection, through)
    selected = timestamp(selection.fetch("message_id"))
    conflict! unless selected > timestamp(@change.fetch("offer_message_id")) &&
                     selected > timestamp(@change.fetch("processed_through")) &&
                     selected <= timestamp(through) && timestamp(through) <= now.to_r
  end

  def verify_offer!(input)
    conflict! unless @change["offer_message_id"] && @change.slice(*OFFER_FIELDS) == input.slice(*OFFER_FIELDS)
  end

  def clear_offer
    { "offer_message_id" => nil, "selection" => nil, "position" => nil, "destination" => nil, "slots" => [],
      "approval" => nil, "approval_required" => false, "protected" => false, "trial_phase" => nil,
      "execution_fingerprint" => nil }
  end

  def check_version!(expected)
    conflict! unless @change && @change["version"] == expected
  end

  def terminal? = TERMINAL.include?(@change["status"])
  def active_change? = !terminal? || peer_unfinished?
  def protected_trial? = @change["protected"] == true && @change["trial_phase"] != "prepared"
  def peer_unfinished? = %w[pending sending held unknown].include?(@change["peer_delivery"])
  def keep_original?(change = @change) = change["kind"] == "reschedule" && change["position"]&.zero?
  def selected_operation?(change = @change) = change["kind"] == "cancel" || change["selection"]

  def new_message?(id)
    posted = timestamp(id)
    timestamp(@change.fetch("processed_through")) < posted && posted.to_i <= now.to_i
  end

  def recent_enough?(point, minimum)
    minimum <= point && point.to_i <= now.to_i
  end

  def confirmation_id = @ticket.dig("booking_change_anchor", "message_id") || initial_confirmation_id
  def initial_confirmation_id = @record&.fetch("confirmation_message_id", nil)

  def processed_boundary
    values = [initial_confirmation_id, @ticket.dig("booking_change_anchor", "processed_through"),
              @change&.fetch("processed_through")]
    values.compact.max_by { |value| timestamp(value) }
  end

  def ordered_evidence(evidence) = evidence.sort_by { |entry| timestamp(entry.fetch("message_id")) }

  def timestamp(value)
    return Rational(value) if value.is_a?(String) && SLACK_TIMESTAMP.match?(value)

    conflict!
  end

  def owner_period
    SchedulingTimeWindows.parse_window(@record&.fetch("owner_period", nil))
  rescue ArgumentError
    nil
  end

  def within_period?(slot) = owner_period && SchedulingTimeWindows.cover?([owner_period], *parse_slot(slot))
  def ticket_slot = { "starts_at" => @ticket.fetch("slot_start"), "ends_at" => @ticket.fetch("slot_end") }
  def parse_slot(slot) = SchedulingTimeWindows.parse_window(slot)
  def format_slot(first, last) = { "starts_at" => first.iso8601, "ends_at" => last.iso8601 }
  def destination = @change["destination"] && parse_slot(@change["destination"])
  def now = @clock.call

  def start_expired?
    now >= parse_slot(ticket_slot).first ||
      now >= TicketStatus.scheduling_result_expires_at(@ticket.fetch("attempted_at"))
  end

  def open_for_new_change? = @ticket["status"] == "used" && !start_expired?

  def policy_problem
    return "calendar_changed" unless same_connection?
    return "booking_disabled" unless SCHEDULING_BOOKING_ENABLED && @policy.auto_confirm?
    return "duration_not_allowed" unless delegated_duration?

    nil
  end

  def delegated_duration?
    duration = @ticket["scheduling_duration_minutes"]
    return false unless @policy.duration_allowed?(duration)

    first, last = parse_slot(ticket_slot)
    last - first == duration * 60
  end

  def delegation_problem = policy_problem || ("owner_period_unavailable" unless owner_period)

  def same_connection?
    @connection_id.is_a?(String) && !@connection_id.empty? && @connection_id == @ticket["scheduling_connection_id"]
  end

  def calendar
    return @calendar if defined?(@calendar)

    client = @calendar_provider&.call if same_connection?
    return @calendar = nil unless client

    pending_events = lambda do |now:|
      PendingSchedulingSlots.events(connection_id: @connection_id, now:, exclude_change_token: @ticket.fetch("token"))
    end
    @calendar = SchedulingBookingChangeCalendar.new(settings: @settings, calendar_client: client,
                                                    connection_id: @connection_id, pending_events:)
  end

  def persist(fields, ticket_attrs = {}) = persist_changes((@change || {}).merge(fields), **ticket_attrs)

  def persist_changes(change, **attrs)
    return if @change == change && attrs.empty?

    version = @change&.fetch("version", 0).to_i + 1
    updates = attrs.merge("booking_change" => change.merge("version" => version),
                          "scheduling_initial_slot" => @ticket["scheduling_initial_slot"] || ticket_slot)
    result = save_ticket(updates)
    conflict! unless result

    @ticket = result
    @change = result.fetch("booking_change")
  end

  def save_ticket(attrs)
    TicketStore.update_booking_change!(@ticket.fetch("token"), expected: @change, attrs:, now: now)
  rescue StandardError => e
    warn "[SchedulingBookingChange] 予約変更の保存を確認できませんでした: #{e.class}"
    raise Unavailable, cause: nil
  end

  def conflict! = raise(Conflict, "予約変更・取消の現在の状態と照合できません。")
end
