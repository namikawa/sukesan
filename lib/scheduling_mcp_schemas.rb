# frozen_string_literal: true

require "mcp"
require "time"
require_relative "scheduling_availability_client"

module SchedulingMcpSchemas
  DATE_PATTERN = SchedulingAvailabilityClient::DATE_PATTERN
  CLOCK_PATTERN = "(?:[01][0-9]|2[0-3]):[0-5][0-9]"
  TIMESTAMP_PATTERN = "#{DATE_PATTERN}T#{CLOCK_PATTERN}:[0-5][0-9](?:Z|[+-]#{CLOCK_PATTERN})".freeze
  # SDK の検証で ^ と $ が行の境界にも一致するため、改行を明示的に拒否する。
  SINGLE_LINE = { not: { pattern: "[\\r\\n\\u2028\\u2029]" } }.freeze
  DATE = SINGLE_LINE.merge(type: "string", format: "date", pattern: "^#{DATE_PATTERN}$").freeze
  TIMESTAMP = SINGLE_LINE.merge(type: "string", format: "date-time", pattern: "^#{TIMESTAMP_PATTERN}$").freeze
  DURATION = { type: "integer", minimum: 15, multipleOf: 15 }.freeze
  REQUEST_ID = SINGLE_LINE.merge(type: "string", pattern: "^#{SchedulingAvailabilityClient::REQUEST_ID_PATTERN}$").freeze
  PERIOD = {
    type: %w[object null], required: %w[start_date end_date], additionalProperties: false,
    properties: { start_date: DATE, end_date: DATE }
  }.freeze
  SLOT = { starts_at: TIMESTAMP, ends_at: TIMESTAMP }.freeze
  QUERY_FIELDS = %w[start_date end_date duration_minutes].freeze
  QUERY_REASONS = %w[auto_confirm_disabled duration_not_allowed booking_unavailable].freeze
  REJECTION_REASONS = %w[booking_disabled request_expired calendar_changed duration_not_allowed attendees_not_allowed
                         unoffered_slot no_available_slot upstream_rejected upstream_error].freeze
  CONFLICT_REASONS = %w[content_mismatch original_outside_search].freeze

  SEARCH_INPUT = MCP::Tool::InputSchema.new(
    additionalProperties: false,
    oneOf: [
      { required: QUERY_FIELDS, not: { required: ["request_id"] } },
      { required: ["request_id"], not: { anyOf: QUERY_FIELDS.map { |key| { required: [key] } } } }
    ],
    properties: {
      start_date: DATE, end_date: DATE, duration_minutes: DURATION,
      request_id: REQUEST_ID.merge(description: "予約結果の照会には、元の検索で発行された依頼 ID だけを指定します。")
    }
  )

  AVAILABILITY_OUTPUT = {
    type: "object",
    additionalProperties: false,
    required: %w[request_id query_only reason duration_minutes slots unsearched_period],
    oneOf: [
      { properties: { query_only: { const: false }, reason: { const: nil } } },
      { properties: { query_only: { const: true }, reason: { enum: QUERY_REASONS } } }
    ],
    properties: {
      request_id: REQUEST_ID,
      query_only: { type: "boolean" },
      reason: { enum: [nil, *QUERY_REASONS] },
      duration_minutes: DURATION,
      slots: {
        type: "array",
        items: {
          type: "object", required: %w[starts_at ends_at priority], additionalProperties: false,
          properties: SLOT.merge(priority: { type: "integer", minimum: 1 })
        }
      },
      unsearched_period: PERIOD
    }
  }.freeze

  BOOKING_INPUT = MCP::Tool::InputSchema.new(
    additionalProperties: false,
    required: %w[request_id requester_name title],
    oneOf: [{ required: ["selected_starts"] }, { required: ["windows"] }],
    properties: {
      request_id: REQUEST_ID.merge(description: "今回の候補検索で発行された依頼 ID。先に確定を試みたら結果を照会。"),
      requester_name: { type: "string", minLength: 1, maxLength: 100 },
      title: { type: "string", minLength: 1, maxLength: 100 },
      selected_starts: {
        type: "array", minItems: 1, maxItems: 100, items: TIMESTAMP,
        description: "依頼者が選んだ候補の開始日時だけを、時差付きで列挙します。"
      },
      windows: {
        type: "array", minItems: 1, maxItems: 100,
        items: { type: "object", required: %w[starts_at ends_at], additionalProperties: false, properties: SLOT },
        description: "依頼者が確定を許可した時間帯の開始・終了を、時差付きで指定します。各候補は一つの時間帯に収まります。"
      },
      attendees: {
        type: "array", maxItems: 50, items: { type: "string", format: "email", maxLength: 254 },
        description: "合意した参加者の確認済みメールアドレス。アドレスの推測や転送メールの CC からの自動追加は行いません。"
      },
      send_invites: {
        type: "boolean", default: false,
        description: "全参加者への招待メール送信に合意しているときだけ true。参加者追加だけなら false。"
      }
    }
  )

  def self.result_variant(status, required = {}, **optional)
    {
      type: "object", additionalProperties: false, required: %w[request_id status] + required.keys.map(&:to_s),
      properties: { request_id: REQUEST_ID, status: { const: status }, **required, **optional }
    }
  end

  def self.parse_timestamp(value)
    raise ArgumentError unless value.match?(/\A#{TIMESTAMP_PATTERN}\z/)

    Date.iso8601(value[0, 10], Date::GREGORIAN)
    Time.iso8601(value)
  end

  def self.validate_interval(starts_at, ends_at)
    raise ArgumentError unless parse_timestamp(starts_at) < parse_timestamp(ends_at)
  end

  BOOKING_DETAILS = SLOT.merge(booking_id: SINGLE_LINE.merge(type: "string", pattern: "^~[0-9a-f]{8}$")).freeze
  GOOGLE_DELETED = {
    type: "boolean", description: "取消済みで false のときは Google 側に予定が残る可能性があります。"
  }.freeze
  UNSEARCHED = PERIOD.merge(type: "object").freeze
  COMMON_RESULTS = [
    result_variant("confirmed", BOOKING_DETAILS, unsearched_period: UNSEARCHED),
    result_variant("cancelled", BOOKING_DETAILS.merge(google_deleted: GOOGLE_DELETED), unsearched_period: UNSEARCHED),
    result_variant("rejected", { reason: { enum: REJECTION_REASONS } }, unsearched_period: UNSEARCHED),
    result_variant("unknown")
  ].freeze
  BOOKING_RESULTS = [*COMMON_RESULTS, result_variant("conflict", { reason: { enum: CONFLICT_REASONS } })].freeze
  LOOKUP_RESULTS = [
    *COMMON_RESULTS, result_variant("no_record"),
    result_variant("conflict", { reason: { const: "original_outside_search" } })
  ].freeze

  SEARCH_OUTPUT = MCP::Tool::OutputSchema.new(type: "object", oneOf: [AVAILABILITY_OUTPUT, *LOOKUP_RESULTS])
  LOOKUP_OUTPUT = MCP::Tool::OutputSchema.new(type: "object", oneOf: LOOKUP_RESULTS)
  RESULT_OUTPUT = MCP::Tool::OutputSchema.new(type: "object", oneOf: BOOKING_RESULTS)
end
