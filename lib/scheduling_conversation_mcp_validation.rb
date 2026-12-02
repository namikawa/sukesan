# frozen_string_literal: true

require_relative "scheduling_conversation_mcp_schemas"

module SchedulingConversationMcpValidation
  SCHEMAS = SchedulingConversationMcpSchemas
  CLIENT = SchedulingAvailabilityClient

  private

  def validate_start!(details)
    raise ArgumentError unless details.fetch("duration_minutes").is_a?(Integer)

    validate_period!(details)

    %w[requester_name title].each do |field|
      value = details.fetch(field)
      raise ArgumentError if value.strip.empty? || /\p{Cntrl}/.match?(value)

      details[field] = value.strip
    end
  rescue ArgumentError
    raise MCP::Tool::InputSchema::ValidationError, cause: nil
  end

  def validate_action!(operation)
    raise ArgumentError unless operation.fetch(:expected_version).is_a?(Integer)
    raise ArgumentError if operation.key?(:selected_position) && !operation[:selected_position].is_a?(Integer)

    validate_starts!(operation.fetch(:selected_starts, []))
    validate_windows!(operation.fetch(:windows, []))
  rescue ArgumentError
    raise MCP::Tool::InputSchema::ValidationError, cause: nil
  end

  def validate_lookup!(snapshot, arguments)
    if arguments.key?(:id)
      raise CLIENT::RequestError unless snapshot["id"] == arguments[:id]

      return
    end

    raise CLIENT::RequestError unless snapshot["status"] == "awaiting_reply"
    raise CLIENT::RequestError unless snapshot.values_at("account", "peer", "thread_id") ==
                                      arguments.values_at(:account, :peer, :thread_id)
    raise CLIENT::RequestError unless snapshot.dig("offer", "message_id") == arguments[:in_reply_to]
  end

  def validate_applied!(snapshot, operation)
    expected = operation.fetch(:expected_version)
    raise CLIENT::RequestError unless snapshot["version"] > expected
    return unless operation[:action] == "begin_send" && SCHEMAS::SEND_STATES.include?(snapshot["status"])

    expected_send = [operation[:operation_id], expected + 1]
    raise CLIENT::RequestError unless snapshot.values_at("send_operation_id", "version") == expected_send
  end

  def fresh_send?(snapshot, operation)
    operation[:action] == "begin_send" && snapshot["applied"] == true
  end

  def slack_stop_guidance(snapshot, operation)
    return unless operation[:action] == "stop" && snapshot.values_at("status", "close_reason") == %w[closed stopped]
    return unless snapshot.fetch("account").start_with?("slack:")

    "Slack へのフォローが行き違いで、停止の完了後に1通届くことがあります。"
  end

  def unchanged_send?(snapshot, operation)
    operation[:action] == "check_send" && snapshot["applied"] == false &&
      snapshot.values_at("version", "send_operation_id") == operation.values_at(:expected_version, :send_operation_id)
  end

  def validate_snapshot!(snapshot, schema)
    schema.validate_result(snapshot)
    version, duration = snapshot.values_at("version", "duration_minutes")
    raise CLIENT::RequestError unless version.is_a?(Integer) && duration.is_a?(Integer)

    validate_period!(snapshot)
    validate_windows!(snapshot.dig("reply", "windows") || [])
    validate_windows!(snapshot.fetch("search_windows", []))
    validate_snapshot_slots!(snapshot, duration)
  end

  def validate_snapshot_slots!(snapshot, duration)
    validate_offer!(snapshot.fetch("offer"), duration) if snapshot.key?("offer")
    %w[approval booking].each do |key|
      slot = snapshot[key]
      validate_slot_duration!(slot, duration) if slot&.key?("starts_at")
    end
  end

  def validate_offer!(offer, duration)
    SchedulingTimeWindows.parse_timestamp(offer.fetch("expires_at"))
    starts = offer.fetch("slots").map { |slot| validate_slot_duration!(slot, duration) }
    raise ArgumentError unless starts.uniq == starts
  end

  def validate_period!(details)
    return unless details.key?("start_date")

    first, last = details.fetch_values("start_date", "end_date").map { |date| Date.iso8601(date) }
    raise ArgumentError if last < first
  end

  def validate_slot_duration!(slot, duration)
    starts_at, ends_at = slot.fetch_values("starts_at", "ends_at").map do |value|
      SchedulingTimeWindows.parse_timestamp(value)
    end
    raise ArgumentError unless ends_at - starts_at == duration * 60

    starts_at
  end

  def validate_starts!(values)
    starts = values.map { |start| SchedulingTimeWindows.parse_timestamp(start) }
    raise ArgumentError unless starts.uniq == starts
  end

  def validate_windows!(windows)
    windows.each do |window|
      starts_at, ends_at = window.transform_keys(&:to_s).fetch_values("starts_at", "ends_at")
      SCHEMAS::COMMON.validate_interval(starts_at, ends_at)
    end
  end
end
