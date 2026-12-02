# frozen_string_literal: true

module SchedulingBookingChangeParams
  OBSERVATION = %w[account peer thread_id confirmation_message_id processed_through request_status evidence].freeze
  SELECTION = %w[offer_message_id offer_version selection].freeze
  FIELD_RULES = {
    "observe" => [OBSERVATION, %w[reason]],
    "offer_sent" => [%w[message_id offer_version], []],
    "select" => [SELECTION + %w[position], %w[processed_through]],
    "execute" => [%w[confirmation_message_id processed_through evidence], SELECTION],
    "reconcile" => [[], []],
    "begin_result" => [[], []],
    "result_sent" => [%w[message_id], []],
    "hold_result" => [%w[reason], []]
  }.freeze
  TIMESTAMP = /\A[0-9]{1,16}\.[0-9]{6}\z/
  DIGEST = /\A[0-9a-f]{64}\z/
  CHANGE_ID = /\Achange_[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}\z/
  REQUEST_STATUSES = %w[none reschedule_requested cancellation_requested needs_clarification].freeze
  HOLD_REASONS = %w[history_unavailable denied send_unknown].freeze

  def scheduling_booking_change_action!(body)
    validate_change_fields!(body)
    validate_change_ids!(body)
    validate_change_evidence!(body["evidence"]) if body.key?("evidence")
    validate_change_observation!(body) if body["action"] == "observe"
    validate_change_selection!(body)
    validate_change_reason!(body)
    body
  end

  private

  def validate_change_fields!(body)
    action = body["action"]
    required, optional = FIELD_RULES[action] || invalid_booking_change_input!
    required += action == "observe" ? %w[action] : %w[action change_id]
    invalid_booking_change_input! unless (required - body.keys).empty? && (body.keys - required - optional).empty?
  end

  def validate_change_ids!(body)
    invalid_booking_change_input! if body.key?("change_id") && !change_id_matches?(body["change_id"], CHANGE_ID)
    timestamps = body.slice("confirmation_message_id", "thread_id", "processed_through", "offer_message_id",
                            "message_id")
    metadata = body.slice("account", "peer")
    invalid_booking_change_input! unless timestamps.values.all? { |value| change_id_matches?(value, TIMESTAMP) } &&
                                         metadata.values.all? do |value|
                                           change_id_matches?(value, SchedulingConversationStore::MESSAGE_ID_PATTERN)
                                         end
  end

  def validate_change_evidence!(evidence)
    invalid_booking_change_input! unless evidence.is_a?(Array) && evidence.size <= 100 &&
                                         evidence.all? { |entry| valid_change_evidence?(entry) }
    message_ids = evidence.map { |entry| entry.fetch("message_id") }
    invalid_booking_change_input! unless message_ids.uniq == message_ids
  end

  def validate_change_observation!(body)
    status = body["request_status"]
    invalid_booking_change_input! unless REQUEST_STATUSES.include?(status)
    return if body["reason"] == "history_unavailable"

    invalid_booking_change_input! unless body.fetch("evidence").empty? == (status == "none")
  end

  def validate_change_selection!(body)
    if body["action"] == "execute" && body.slice(*SELECTION).size.between?(1, SELECTION.size - 1)
      invalid_booking_change_input!
    end
    invalid_booking_change_input! if body.key?("selection") && !valid_change_evidence?(body["selection"])
    validate_change_number!(body, "offer_version", minimum: 1)
    validate_change_number!(body, "position", minimum: 0)
  end

  def validate_change_number!(body, field, minimum:)
    return unless body.key?(field)

    number = body[field]
    invalid_booking_change_input! unless number.is_a?(Integer) && number >= minimum
  end

  def validate_change_reason!(body)
    return unless body.key?("reason")

    reason = body["reason"]
    valid = if body["action"] == "observe"
              reason == "history_unavailable" && body["request_status"] == "needs_clarification"
            else
              HOLD_REASONS.include?(reason)
            end
    invalid_booking_change_input! unless valid
  end

  def valid_change_evidence?(entry)
    entry.is_a?(Hash) && entry.size == 2 && change_id_matches?(entry["message_id"], TIMESTAMP) &&
      change_id_matches?(entry["version"], DIGEST)
  end

  def change_id_matches?(value, pattern) = value.is_a?(String) && value.ascii_only? && pattern.match?(value)

  def invalid_booking_change_input!
    api_error!(400, "invalid_params", "予約変更・取消の操作の指定を確認してください。")
  end
end
