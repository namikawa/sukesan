# frozen_string_literal: true

require_relative "../lib/scheduling_conversation"

module SchedulingConversationParams
  START_FIELDS = %w[operation_id account peer requester_name title duration_minutes].freeze
  PERIOD_FIELDS = SchedulingConversation::PERIOD_FIELDS
  REPLY_FIELDS = [*SchedulingConversation::MESSAGE_FIELDS, *SchedulingConversation::REPLY_FIELDS].uniq.freeze
  ACTION_FIELDS = {
    "prepare_offer" => %w[request_id selected_starts],
    "begin_send" => [],
    "check_send" => ["send_operation_id"],
    "record_sent" => [*SchedulingConversation::MESSAGE_FIELDS, "send_operation_id"],
    "receive_reply" => REPLY_FIELDS,
    "supersede_reply" => [*REPLY_FIELDS, "send_operation_id"],
    "lookup_booking" => [],
    "resume_booking" => [],
    "stop" => []
  }.freeze
  ACTION_COMMON = %w[action operation_id expected_version].freeze
  OPERATION_ID = SchedulingConversationStore::OPERATION_ID_PATTERN

  def scheduling_conversation_start!(body)
    invalid_conversation! unless (START_FIELDS - body.keys).empty? && (body.keys - START_FIELDS - PERIOD_FIELDS).empty?
    validate_conversation_operation!(body)
    validate_conversation_duration!(body["duration_minutes"])
    validate_conversation_message!(body, %w[account peer])
    validate_conversation_period!(body)

    body.merge("requester_name" => conversation_text!(body, "requester_name"),
               "title" => conversation_text!(body, "title"))
  end

  def scheduling_conversation_action!(body)
    validate_conversation_action!(body)
    case body["action"]
    when "prepare_offer" then conversation_offer_params!(body)
    when "check_send" then validate_send_operation!(body)
    when "record_sent" then validate_conversation_receipt!(body)
    when "receive_reply" then conversation_reply_params!(body)
    when "supersede_reply" then conversation_supersede_params!(body)
    else body
    end
  end

  def scheduling_conversation_resolve!(body)
    fields = SchedulingConversation::RESOLVE_FIELDS
    invalid_conversation! unless body.keys.sort == fields.sort
    validate_conversation_message!(body, fields)
    body
  end

  def scheduling_followup_case_ids!(body)
    invalid_conversation! unless body.keys.sort == %w[account ids] &&
                                 conversation_id_value?(body["account"], SchedulingConversation::SLACK_ACCOUNT_PATTERN)
    ids = body.fetch("ids")
    pattern = SchedulingConversationStore::ID_PATTERN
    invalid_conversation! unless ids.is_a?(Array) && ids.size <= 10 &&
                                 ids.all? { |id| conversation_id_value?(id, pattern) }
    ids.uniq
  end

  private

  def validate_conversation_operation!(body)
    invalid_conversation! unless conversation_id_value?(body["operation_id"], OPERATION_ID)
  end

  def validate_conversation_duration!(duration)
    step = AvailabilitySearch::DURATION_STEP_MINUTES
    invalid_conversation! unless duration.is_a?(Integer) && duration.between?(step, 24 * 60) && (duration % step).zero?
  end

  def validate_conversation_period!(body)
    return unless PERIOD_FIELDS.any? { |key| body.key?(key) }

    first, last = PERIOD_FIELDS.map { |key| scheduling_date_param!(key, body[key]) }
    invalid_conversation! if last < first
  end

  def validate_conversation_action!(body)
    fields = ACTION_FIELDS[body["action"]]
    invalid_conversation! unless fields && (body.keys - (ACTION_COMMON + fields)).empty?
    validate_conversation_operation!(body)
    version = body["expected_version"]
    invalid_conversation! unless version.is_a?(Integer) && version.positive?
  end

  def conversation_offer_params!(body)
    invalid_conversation! unless SchedulingBookingService.stored_request_id?(body["request_id"])
    body.merge("selected_starts" => conversation_starts!(body["selected_starts"]))
  end

  def conversation_starts!(starts)
    invalid_conversation! unless starts.is_a?(Array) && starts.size.between?(1, 3)
    starts = starts.map { |start| SchedulingTimeWindows.parse_timestamp(start).getutc.iso8601 }
    invalid_conversation! unless starts.uniq == starts

    starts
  rescue ArgumentError
    invalid_conversation!
  end

  def conversation_reply_params!(body)
    validate_conversation_message!(body, SchedulingConversation::MESSAGE_FIELDS + ["in_reply_to"])
    validate_conversation_reply_choice!(body)
    return body unless body.key?("windows")

    windows = SchedulingTimeWindows.parse(body["windows"])
    body.merge("windows" => SchedulingTimeWindows.dump(windows))
  rescue ArgumentError
    invalid_conversation!
  end

  def conversation_supersede_params!(body)
    invalid_conversation! unless body.key?("reply_kind")
    validate_send_operation!(body) if body.key?("send_operation_id")
    conversation_reply_params!(body)
  end

  def validate_conversation_reply_choice!(body)
    return validate_nonbooking_reply!(body) if body.key?("reply_kind")

    invalid_conversation! if body.key?("selected_position") == body.key?("windows")
    return unless body.key?("selected_position")

    position = body["selected_position"]
    invalid_conversation! unless position.is_a?(Integer) && position.between?(1, 3)
  end

  def validate_nonbooking_reply!(body)
    kind = body["reply_kind"]
    invalid_conversation! if body.key?("selected_position") || !%w[inquiry clarification declined].include?(kind)
    invalid_conversation! if body.key?("windows") && kind != "inquiry"
  end

  def validate_conversation_receipt!(body)
    validate_conversation_message!(body, SchedulingConversation::MESSAGE_FIELDS)
    validate_send_operation!(body)
  end

  def validate_send_operation!(body)
    invalid_conversation! unless conversation_id_value?(body["send_operation_id"], OPERATION_ID)
    body
  end

  def validate_conversation_message!(body, fields)
    pattern = SchedulingConversationStore::MESSAGE_ID_PATTERN
    invalid_conversation! unless fields.all? { |field| conversation_id_value?(body[field], pattern) }
  end

  def conversation_id_value?(value, pattern) = value.is_a?(String) && value.ascii_only? && pattern.match?(value)

  def conversation_text!(body, field)
    value = body[field]
    invalid_conversation! unless value.is_a?(String) && !/\p{Cntrl}/.match?(value)
    api_text_param!(body, field)
  end

  def invalid_conversation!
    api_error!(400, "invalid_params", "日程調整の会話の指定を確認してください。")
  end
end
