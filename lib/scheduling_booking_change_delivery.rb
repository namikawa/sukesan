# frozen_string_literal: true

module SchedulingBookingChangeDelivery
  RESULT_HOLD_REASONS = { different: "result_changed", unverifiable: "result_unverifiable" }.freeze

  private

  def begin_result(_input)
    conflict! unless terminal? && @change["peer_delivery"]
    return if result_already_handled?

    status, observed = check_result
    return authorize_result_delivery if status == :current

    reason = RESULT_HOLD_REASONS.fetch(status, "result_unavailable")
    hold_result({ "reason" => reason }, observed_slot: observed && format_slot(*observed))
  end

  def result_already_handled?
    %w[sent unknown].include?(@change["peer_delivery"]) || @change["result_hold_reason"] == "denied"
  end

  def check_result
    expected_status = @change["status"] == "cancelled" ? "cancelled" : "used"
    return [:different] unless @ticket["status"] == expected_status
    return [:unverifiable] if result_unverifiable?

    read_calendar do
      calendar&.result_check(
        @ticket, operation_id: @change.fetch("id"), destination: result_period,
                 etag: @change["result_etag"], manual: @change["manual"] == true,
                 original: %w[unchanged rejected].include?(@change["status"])
      )
    end
  end

  def result_unverifiable?
    known_connection = @connection_id.is_a?(String) && !@connection_id.empty?
    return true if known_connection && !same_connection?

    @change["manual"] && result_slot && @change["result_etag"].nil?
  end

  def result_slot
    return unless @change["status"] == "rescheduled"

    @change["actual_slot"] || @change["destination"]
  end

  def result_period
    slot = result_slot
    parse_slot(slot) if slot
  end

  def authorize_result_delivery
    persist("peer_delivery" => "sending", "result_hold_reason" => nil, "observed_slot" => nil,
            "result_started_at" => @change["result_started_at"] || now.iso8601)
  end

  def result_sent(input)
    message_id = input.fetch("message_id")
    return if @change["peer_delivery"] == "sent" && @change["result_message_id"] == message_id

    conflict! unless result_receipt?(message_id)

    anchor = result_anchor(message_id)
    persist({ "peer_delivery" => "sent", "result_message_id" => message_id, "result_hold_reason" => nil },
            "booking_change_anchor" => anchor)
  end

  def result_anchor(message_id)
    anchor = @change.slice("status", "original", "processed_through")
    anchor["actual_slot"] = @change["actual_slot"] if @change["actual_slot"]
    anchor["manual"] = true if @change["manual"]
    anchor.merge("destination" => result_slot, "message_id" => message_id)
  end

  def result_receipt?(message_id)
    %w[sending held unknown].include?(@change["peer_delivery"]) && @change["result_started_at"] &&
      timestamp(message_id) > timestamp(@change["confirmation_message_id"]) && new_message?(message_id)
  end

  def hold_result(input, observed_slot: nil)
    conflict! unless %w[pending sending held unknown].include?(@change["peer_delivery"])

    reason = input["reason"]
    return if @change["peer_delivery"] == "unknown" && reason != "send_unknown"

    state = reason == "send_unknown" ? "unknown" : "held"
    held = @change.merge("peer_delivery" => state, "result_hold_reason" => reason)
    held["observed_slot"] = observed_slot if observed_slot
    persist_changes(add_owner_notice(held, "peer_#{reason}"))
  end
end
