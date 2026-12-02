# frozen_string_literal: true

require_relative "slack_scheduling_booking_change"
require_relative "slack_scheduling_booking_change_delivery"

class SlackSchedulingBookingChange
  class Turn # rubocop:disable Metrics/ClassLength
    include Delivery

    def initialize(api:, slack:, state:, save: nil)
      @api = api
      @slack = slack
      @state = state
      @save = save
    end

    def request_status
      @record = conversation
      if @record["initial_booking"]
        @record = @record.except("booking_change_anchor").merge(
          "booking" => @record.fetch("initial_booking"),
          "confirmation_message_id" => @record.fetch("initial_confirmation_message_id")
        )
      end
      reader.request_status
    end

    def run(enabled_at:) # rubocop:disable Metrics/AbcSize
      @record = conversation(booking_change_intake: true)
      refresh_operation
      return @state if pending_operation_work?
      return expire if @change && @change["status"] == "cancelled"

      eligibility = eligibility_from(@record)
      return expire if eligibility["status"] == "expired"

      track_booking(eligibility)
      return expire if expired?

      poll_replies(enabled_at:)
      @state
    rescue SlackSchedulingClient::RateLimited
      @save.call(unverified)
      raise
    rescue SlackSchedulingClient::InvalidCursor, SchedulingAvailabilityClient::RequestError,
           SlackSchedulingWorkflow::Error, ArgumentError
      unverified
    rescue SlackSchedulingClient::RequestError, Unverified
      hold_change_history(reason: "history_unavailable")
      unverified
    end

    private

    def pending_operation_work? = finish_operation_delivery? || finish_history_consultation?

    def conversation(**)
      raise Unverified unless @state["status"] == "completed"

      record = @api.get_conversation(id: @state.fetch("id"), **)
      raise Unverified unless SlackSchedulingWorkflow.matching_conversation?(record, @state) &&
                              record["status"] == "completed"

      record
    end

    def reader(offer: nil)
      @auth ||= @slack.auth_test
      raise Unverified unless SlackSchedulingWorkflow.account(@auth) == @state["account"]

      attributes = { slack: @slack, state: @state, record: @record, auth: @auth }
      attributes[:offer] = offer if offer
      SlackSchedulingBookingChange.new(**attributes)
    end

    def refresh_operation
      return unless @record.key?("booking_change")

      if @record["booking_change"].nil? && @state["booking_change_operation"] &&
         @record.dig("booking_change_intake", "status") == "unavailable"
        raise Unverified
      end

      remember_operation(@record["booking_change"])
      return unless @change && reconcile_operation?

      action("reconcile")
    end

    def reconcile_operation?
      @change["status"] == "unknown" || @change["owner_delivery"] == "pending" ||
        (operation_open? && expired?)
    end

    def finish_operation_delivery?
      return false unless @change
      return true if @change["status"] == "unknown"

      if result_pending?
        deliver_change_message("result")
      elsif offer_recovery?
        deliver_change_message("offer")
      else
        return %w[rescheduled unchanged].include?(@change["status"]) && @change["peer_delivery"] != "sent"
      end
      true
    end

    def result_pending?
      return false unless RESULT_STATUSES.include?(@change["status"])

      intent = local_delivery("result")
      %w[pending sending].include?(@change["peer_delivery"]) ||
        (intent && result_retry?(intent))
    end

    def result_retry?(intent)
      %w[posting sent].include?(intent["stage"]) ||
        (intent["stage"] == "ready" && RETRIABLE_RESULT_HOLDS.include?(@change["result_hold_reason"]))
    end

    def offer_recovery?
      return false unless %w[offer_ready awaiting_selection].include?(@change["status"])

      intent = local_delivery("offer")
      intent && %w[posting sent denied].include?(intent["stage"])
    end

    def eligibility_from(record)
      eligibility = record["booking_change_intake"]
      raise Unverified unless eligibility.is_a?(Hash)

      eligibility
    end

    def track_booking(eligibility)
      raise Unverified unless eligibility["status"] == "eligible"

      booking = @record["booking"]
      identity = booking_identity(booking)
      raise Unverified unless @state.fetch("booking_change_booking", identity) == identity

      @state = @state.merge("booking_change_booking" => identity,
                            "booking_change_poll_until" => poll_deadline(booking, eligibility["expires_at"]),
                            "booking_change_applied_confirmation" => @record["confirmation_message_id"])
      apply_consumed_position
    end

    def booking_identity(booking)
      raise Unverified unless booking.is_a?(Hash) && booking["status"] == "confirmed"

      request_id, booking_id = booking.values_at("request_id", "booking_id")
      raise Unverified unless REQUEST_ID.match?(request_id.to_s) && BOOKING_ID.match?(booking_id.to_s)

      booking.slice("request_id", "booking_id")
    end

    def poll_deadline(booking, expires_at)
      starts_at, = SchedulingTimeWindows.parse_window(booking.slice("starts_at", "ends_at"))
      expiry = SchedulingTimeWindows.parse_timestamp(expires_at)
      [starts_at.to_i, expiry.to_i].min
    end

    def apply_consumed_position
      confirmation = @record["confirmation_message_id"]
      stored = @state["booking_change_consumed_position"]
      position = stored["processed_through"] if stored && stored["confirmation_message_id"] == confirmation
      if @change && %w[unchanged
                       rejected].include?(@change["status"]) && @change["confirmation_message_id"] == confirmation
        position = @change["processed_through"]
        @state = @state.merge("booking_change_consumed_position" => @change.slice("confirmation_message_id",
                                                                                  "processed_through"))
      end
      @record = @record.merge("booking_change_processed_through" => position) if position
    end

    def poll_replies(enabled_at:)
      remember_superseded_selection
      previous = previous_intake
      if verification_phase? && !previous_reply_versions?(previous)
        return hold_change_history(reason: "history_unavailable", evidence: accepted_intake)
      end

      source = reader(offer: intake_offer)
      intake = read_reply_intake(source, enabled_at:, previous:)
      complete_reply_intake(intake, source, previous:)
    end

    def previous_reply_versions?(previous)
      previous&.key?("reply_versions_from") && previous["reply_versions"].is_a?(Hash)
    end

    def complete_reply_intake(intake, source, previous:)
      return if finish_history_consultation?(intake:)

      if expired?
        @state = expire
        return
      end

      return if defer_empty_intake?(intake, source, previous)

      save_reply_intake(intake)
      progress_request(intake, source:) if @record.key?("booking_change")
    end

    def defer_empty_intake?(intake, source, previous)
      return false unless intake["status"] == "none" && previous&.fetch("status") == "none"

      deferred = source.deferred_empty_intake
      return false unless deferred && (scope = history_scope)

      save_state("booking_change_scan" => nil, "booking_change_history" => scope.merge("deferred_none" => deferred))
      true
    end

    def save_reply_intake(intake)
      state = @state.except("booking_change_scan", "booking_change_history", "booking_change_unverified")
      persist(state.merge("booking_change" => intake))
    end

    def read_reply_intake(source, enabled_at:, previous:)
      arguments = { enabled_at:, previous:, scan: @state["booking_change_scan"] }
      history = scoped_history
      arguments[:verify] = true if verification_phase? || rechecking_initial_changes?(history)
      observed = history&.fetch("reply_versions", {})
      arguments[:observed_versions] = observed if observed&.any?
      arguments[:deferred_none] = history["deferred_none"] if history&.key?("deferred_none")
      source.intake(**arguments) do |checkpoint, page|
        save_history_checkpoint(page, "booking_change_scan" => checkpoint)
      end
    end

    def rechecking_initial_changes?(history)
      history&.key?("deferred_none") && @state.dig("booking_change_scan", "latest").nil?
    end

    def verification_phase? = operation_open? && @change["status"] != "needs_clarification"

    def previous_intake
      previous = @state["booking_change"]
      accepted = accepted_intake
      return accepted unless receipt_current?(previous)
      return previous unless accepted
      return accepted if accepted["selection"] && accepted["selection"] != previous["selection"]

      (accepted.fetch("evidence") - previous.fetch("evidence")).empty? ? previous : accepted
    end

    def accepted_intake
      return unless operation_open?

      receipt = @change.slice("confirmation_message_id", "processed_through", "evidence", "selection", "position")
      return unless receipt_current?(receipt) && receipt["evidence"].is_a?(Array)

      receipt.merge("status" => { "cancel" => "cancellation_requested", "reschedule" => "reschedule_requested" }
                                .fetch(@change["kind"], "needs_clarification"))
    end

    def receipt_current?(previous)
      return false unless previous && previous["confirmation_message_id"] == @record["confirmation_message_id"]

      boundary = @record["booking_change_processed_through"]
      !boundary || timestamp(previous["processed_through"])&.>(timestamp(boundary))
    end

    def remember_superseded_selection
      return unless @change && @change["offer_version"].is_a?(Integer)

      key = delivery_key("offer")
      old_key = @state["booking_change_selection_key"]
      return if old_key == key

      prior = old_key ? @state.dig("booking_change", "selection") : nil
      superseded = @state.fetch("booking_change_superseded", {}).dup
      superseded[prior.fetch("message_id")] = prior.fetch("version") if prior
      receipt = @state["booking_change"]&.except("selection", "position")
      save_state("booking_change_selection_key" => key, "booking_change_superseded" => superseded,
                 "booking_change" => receipt)
    end

    def intake_offer
      return unless @change && operation_open?

      context = { "superseded" => @state.fetch("booking_change_superseded", {}) }
      message_id = @change["offer_message_id"]
      return context unless message_id

      key = delivery_key("offer")
      offer = @state["booking_change_offer"]
      raise Unverified unless offer&.values_at("key", "message_id") == [key, message_id]

      context.merge("message_id" => message_id, "block_id" => key, "text" => change_delivery_text("offer"),
                    "slot_count" => offer_slots.size, "offset" => offer_offset)
    end

    def progress_request(intake, source:)
      return unless action_needed?(intake)
      return observe(intake) if new_observation_needed?(intake)

      verified = execution_candidate?(intake) ? verify_execution(source, intake) : intake
      return if verified.nil? || expired?

      if verified["status"] == "needs_clarification"
        observe(verified)
      else
        advance_request(verified)
      end
    end

    def action_needed?(intake)
      intake.fetch("status") != "none" && !unchanged_consultation?(intake)
    end

    def verify_execution(source, intake)
      verified = source.execution_intake(intake) { |page| save_history_checkpoint(page) }
      return if finish_history_consultation?(intake: verified)

      save_reply_intake(verified)
      verified
    end

    def unchanged_consultation?(intake)
      return false unless @change&.fetch("status") == "needs_clarification" && intake["status"] == "needs_clarification"

      intake["evidence"] == @change["evidence"] || @change["reason"] == "history_unavailable"
    end

    def new_observation_needed?(intake)
      binding = %w[confirmation_message_id evidence]
      intake.fetch("status") == "needs_clarification" || !operation_open? ||
        @change.values_at(*binding) != intake.values_at(*binding)
    end

    def execution_candidate?(intake)
      @change["status"] == "ready" || (@change["status"] == "awaiting_selection" && intake["selection"])
    end

    def advance_request(intake)
      case @change["status"]
      when "waiting_webhook" then observe(intake)
      when "offer_ready" then deliver_change_message("offer")
      when "awaiting_selection" then select_slot(intake) if intake["selection"]
      when "ready" then execute_change(intake)
      end
    end

    def select_slot(intake)
      action("select", selection_fields(intake).merge(intake.slice("position", "processed_through")))
    end

    def execute_change(intake)
      fields = intake.slice("confirmation_message_id", "evidence", "processed_through")
      if @change["kind"] == "reschedule"
        return hold_change_history(reason: "history_unavailable") unless selection_matches?(intake)

        fields.merge!(selection_fields(intake))
      end
      action("execute", fields)
    end

    def selection_matches?(intake)
      intake["selection"] && intake.values_at("selection", "position") == @change.values_at("selection", "position")
    end

    def selection_fields(intake)
      @change.slice("offer_message_id", "offer_version").merge(intake.slice("selection"))
    end

    def hold_change_history(reason:, evidence: nil)
      history = scoped_history || history_scope
      return unless history

      evidence ||= history_consultation_intake(history)
      return unless evidence&.fetch("evidence")&.any?

      history = history_page(history, evidence.slice("evidence")).merge(
        "reason" => reason, "processed_through" => evidence.fetch("processed_through")
      )
      save_state("booking_change_history" => history, "booking_change_scan" => nil)
      send_history_consultation(history, evidence)
    end

    def save_history_checkpoint(page, changes = {})
      scope = history_scope
      changes["booking_change_history"] = history_page(scoped_history || scope, page) if scope
      save_state(changes)
    end

    def history_page(history, page)
      return history unless page

      versions = page.fetch("reply_versions", {}).merge(history.fetch("reply_versions", {}))
      reading = history.merge("reply_versions" => versions)
      %w[evidence unconfirmed_evidence].each do |field|
        reading[field] = merge_history_evidence(history.fetch(field, []), page.fetch(field, []))
      end
      reading["deferred_none"] = page["deferred_none"] if page.key?("deferred_none")
      reading["reason"] ||= "history_unavailable" if page["conflict"]
      reading
    end

    def history_scope
      return if %w[needs_clarification unknown].include?(@change&.fetch("status"))
      return unless (booking = history_booking)

      # 直前の操作が正本に残っていても、完了済みの操作と次の受付は別に照合する。
      { "case_id" => @state.fetch("id"), "booking" => booking,
        "confirmation_message_id" => @record.fetch("confirmation_message_id"),
        "thread_binding" => @state.values_at("account", "peer", "channel", "thread_ts"),
        "phase" => operation_open? ? "operation" : "intake", "change_id" => @change&.fetch("id") }
    end

    def history_booking
      booking = @record&.fetch("booking", nil)
      booking.slice("request_id", "booking_id") if booking.is_a?(Hash) && booking["status"] == "confirmed"
    end

    def scoped_history
      scope = history_scope
      saved = @state["booking_change_history"]
      return unless scope && saved.is_a?(Hash)
      return saved if saved.slice(*scope.keys) == scope
      return unless previous_history_scope?(saved, scope)

      scope.merge(saved.slice("reason", "reply_versions", "evidence", "processed_through"))
    end

    def previous_history_scope?(saved, scope)
      return false if saved.key?("thread_binding")

      previous = scope.except("thread_binding")
      saved.slice(*previous.keys) == previous || legacy_history?(saved, scope)
    end

    def legacy_history?(saved, scope)
      keys = %w[change_id confirmation_message_id]
      !saved.key?("phase") && scope["phase"] == "operation" && saved.slice(*keys) == scope.slice(*keys) &&
        @state["booking_change_booking"] == scope["booking"]
    end

    def finish_history_consultation?(intake: nil)
      history = scoped_history
      return false unless history_consultation_due?(history, intake)

      evidence = history_consultation_intake(history, intake)
      return false unless evidence

      hold_change_history(reason: "history_unavailable", evidence:)
      true
    end

    def history_consultation_due?(history, intake)
      return false unless history
      return false if intake.nil? && history["phase"] == "intake" && @state["booking_change_scan"]

      history.key?("reason") || changed_checkpoint?(history, intake)
    end

    def changed_checkpoint?(history, intake)
      observed = history.fetch("reply_versions", {})
      return false unless intake && observed.any?

      versions = intake.fetch("reply_versions")
      superseded = intake.fetch("superseded_replies", {})
      observed.any? { |id, version| versions[id] != version && !superseded.key?(id) }
    end

    def history_consultation_intake(history, intake = nil)
      accepted = accepted_intake
      return accepted if accepted&.fetch("evidence")&.any?

      evidence = consultation_evidence(history, intake)
      return if evidence.empty?

      confirmation = history.fetch("confirmation_message_id")
      through = [confirmation, evidence.last.fetch("message_id"), history["processed_through"],
                 intake&.fetch("processed_through")].compact
      { "confirmation_message_id" => confirmation, "evidence" => evidence,
        "processed_through" => through.max_by { |position| timestamp(position) } }
    end

    def consultation_evidence(history, intake)
      evidence = history.fetch("evidence", [])
      return evidence unless intake

      # 完読して同じ確定投稿を照合できた場合だけ、確認前の追伸も根拠に使う。
      merge_history_evidence(evidence, history.fetch("unconfirmed_evidence", []), intake.fetch("evidence"))
    end

    def merge_history_evidence(*entries)
      entries.flatten(1).uniq { |entry| entry.fetch("message_id") }
             .sort_by { |entry| timestamp(entry.fetch("message_id")) }.first(MAX_EVIDENCE)
    end

    def send_history_consultation(history, evidence)
      fields = history["phase"] == "intake" && history["change_id"] ? {} : history.slice("reason")
      observe(evidence.merge("status" => "needs_clarification"), fields)
      return unless history_consultation_recorded?(history)

      persist(@state.except("booking_change_history", "booking_change_scan"))
    rescue SchedulingAvailabilityClient::RequestError
      nil
    end

    def history_consultation_recorded?(history)
      return false unless @change
      if history["phase"] == "operation"
        return @change.values_at("id", "status") == [history["change_id"], "needs_clarification"]
      end

      @change["id"] != history["change_id"] && @change["kind"] == "clarify" &&
        %w[needs_clarification waiting_webhook].include?(@change["status"])
    end

    def observe(intake, additional = {})
      fields = @state.slice("account", "peer").merge("thread_id" => @state.fetch("thread_ts"))
      fields.merge!(intake.slice("confirmation_message_id", "evidence", "processed_through"),
                    "request_status" => intake.fetch("status"))
      action("observe", fields.merge(additional))
    end

    def action(name, fields = {})
      operation = fields.merge("action" => name)
      operation["change_id"] = @change.fetch("id") unless name == "observe"
      response = @api.advance_booking_change(id: @state.fetch("id"), operation:)
      raise Unverified if operation["change_id"] && (!response.is_a?(Hash) || response["id"] != operation["change_id"])

      remember_operation(response)
    end

    def remember_operation(change)
      projection = SlackSchedulingBookingChange.operation_snapshot(change, case_id: @state["id"])
      raise Unverified unless change.nil? || (projection && valid_operation_id?(change["id"]))

      @change = change
      if change && change["status"] == "rescheduled" && change["peer_delivery"] == "sent"
        result = change["result_message_id"]
      end
      save_state("booking_change_operation" => projection, "booking_change_result_confirmation" => result)
    end

    def valid_operation_id?(id) = id.is_a?(String) && /\A[-a-zA-Z0-9_.:]{1,255}\z/.match?(id)

    def operation_open?
      @change && !RESULT_STATUSES.include?(@change["status"]) && @change["status"] != "unknown"
    end

    def expired? = @state.fetch("booking_change_poll_until", 0) <= Time.now.to_i

    def expire
      confirmation = @record["confirmation_message_id"]
      expired = { "booking_change_poll_until" => 0, "booking_change_applied_confirmation" => confirmation }
      @state.except("booking_change_scan").merge(expired)
    end

    def unverified = @state.merge("booking_change_unverified" => true)

    def timestamp(value)
      Rational(value) if value.is_a?(String) && SlackSchedulingClient::TIMESTAMP.match?(value)
    end

    def save_state(changes) = persist(@state.merge(changes))

    def persist(replacement)
      @save.call(replacement)
      @state = replacement
    end
  end
end
