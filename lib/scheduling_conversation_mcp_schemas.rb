# frozen_string_literal: true

require_relative "scheduling_mcp_schemas"

module SchedulingConversationMcpSchemas
  COMMON = SchedulingMcpSchemas
  ID = COMMON::SINGLE_LINE.merge(
    type: "string", pattern: "^#{SchedulingAvailabilityClient::CONVERSATION_ID_PATTERN}$"
  ).freeze
  OPERATION_ID = COMMON::SINGLE_LINE.merge(type: "string", pattern: "^[!-~]{1,128}$").freeze
  MESSAGE_ID = COMMON::SINGLE_LINE.merge(type: "string", pattern: "^[!-~]{1,512}$").freeze
  STORED_REQUEST_ID = COMMON::SINGLE_LINE.merge(
    type: "string", pattern: "^availability_[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[0-9a-f]{4}-[0-9a-f]{12}$"
  ).freeze
  TEXT = { type: "string", minLength: 1, maxLength: 100 }.freeze
  VERSION = { type: "integer", minimum: 1 }.freeze
  CONTACT = { account: MESSAGE_ID, peer: MESSAGE_ID }.freeze
  CHANNEL_MESSAGE = CONTACT.merge(thread_id: MESSAGE_ID, message_id: MESSAGE_ID).freeze
  REPLY_TARGET = CONTACT.merge(thread_id: MESSAGE_ID, in_reply_to: MESSAGE_ID).freeze
  DETAILS = CONTACT.merge(
    requester_name: TEXT, title: TEXT, duration_minutes: COMMON::DURATION.merge(maximum: 1440)
  ).freeze
  PERIOD = { start_date: COMMON::DATE, end_date: COMMON::DATE }.freeze
  PERIOD_PAIR = { oneOf: [{ required: %w[start_date end_date] },
                          { not: { anyOf: [{ required: ["start_date"] }, { required: ["end_date"] }] } }] }.freeze

  def self.object(properties, required: properties.keys, **constraints)
    { type: "object", additionalProperties: false, required: required.map(&:to_s), properties:, **constraints }
  end

  def self.input(properties, **)
    MCP::Tool::InputSchema.new(**object(properties, **).except(:type))
  end

  START_INPUT = input(DETAILS.merge(operation_id: OPERATION_ID).merge(PERIOD),
                      required: [*DETAILS.keys, :operation_id], **PERIOD_PAIR)
  GET_INPUT = MCP::Tool::InputSchema.new(oneOf: [object({ id: ID }), object(REPLY_TARGET)])

  NONBOOKING_CHOICE = { windows: COMMON::WINDOWS, reply_kind: { enum: %w[inquiry clarification declined] } }.freeze
  CHOICE = NONBOOKING_CHOICE.merge(selected_position: { type: "integer", minimum: 1, maximum: 3 }).freeze
  REPLY_FIELDS = {
    oneOf: [
      { required: ["selected_position"], not: { anyOf: [{ required: ["windows"] }, { required: ["reply_kind"] }] } },
      { required: ["windows"], not: { anyOf: [{ required: ["selected_position"] }, { required: ["reply_kind"] }] } },
      { required: ["reply_kind"], properties: { reply_kind: { const: "inquiry" } },
        not: { required: ["selected_position"] } },
      { required: ["reply_kind"], properties: { reply_kind: { enum: %w[clarification declined] } },
        not: { anyOf: [{ required: ["selected_position"] }, { required: ["windows"] }] } }
    ]
  }.freeze

  def self.operation(action, fields = {}, required: fields.keys, **)
    common = { action: { const: action }, operation_id: OPERATION_ID, expected_version: VERSION }
    object(common.merge(fields), required: common.keys + required, **)
  end

  REPLY_METADATA = { message_id: MESSAGE_ID, in_reply_to: MESSAGE_ID }.freeze
  REPLY_INPUT_METADATA = CHANNEL_MESSAGE.merge(REPLY_METADATA).freeze
  REPLY = object(REPLY_METADATA.merge(CHOICE), required: REPLY_METADATA.keys, **REPLY_FIELDS).freeze
  ADVANCE_INPUT = input(
    {
      id: ID, operation: {
        type: "object",
        oneOf: [
          operation("prepare_offer", {
                      request_id: STORED_REQUEST_ID,
                      selected_starts: { type: "array", minItems: 1, maxItems: 3, uniqueItems: true,
                                         items: COMMON::TIMESTAMP }
                    }),
          operation("begin_send"),
          operation("check_send", { send_operation_id: OPERATION_ID }),
          operation("record_sent", CHANNEL_MESSAGE.merge(send_operation_id: OPERATION_ID)),
          operation("receive_reply", REPLY_INPUT_METADATA.merge(CHOICE),
                    required: REPLY_INPUT_METADATA.keys, **REPLY_FIELDS),
          operation("supersede_reply", REPLY_INPUT_METADATA.merge(NONBOOKING_CHOICE, send_operation_id: OPERATION_ID),
                    required: [*REPLY_INPUT_METADATA.keys, :reply_kind], **REPLY_FIELDS),
          operation("lookup_booking"),
          operation("resume_booking"),
          operation("stop")
        ]
      }
    }
  )

  OFFER = object(
    {
      request_id: STORED_REQUEST_ID, expires_at: COMMON::TIMESTAMP, message_id: MESSAGE_ID,
      slots: { type: "array", minItems: 1, maxItems: 3, items: object(COMMON::SLOT) }
    }, required: %i[request_id expires_at slots]
  ).freeze

  # 候補がなく新しい依頼を発行していない場合は、拒否理由だけが記録される。
  NO_SLOT = object(
    { status: { const: "rejected" }, reason: { const: "no_available_slot" }, unsearched_period: COMMON::UNSEARCHED },
    required: %i[status reason]
  ).freeze
  BOOKING = {
    type: "object", oneOf: [*COMMON::BOOKING_RESULTS, COMMON.result_variant("no_record"), NO_SLOT,
                            COMMON.result_variant("conflict", { reason: { const: "request_unverifiable" } })]
  }.freeze
  STATUSES = %w[started offer_ready offer_sending awaiting_reply needs_offer owner_approval_pending booking_pending
                confirmed confirmation_sending completed closed].freeze
  SEND_STATES = %w[offer_sending confirmation_sending].freeze
  SNAPSHOT_FIELDS = DETAILS.merge(id: ID, status: { enum: STATUSES }, version: VERSION).freeze
  SNAPSHOT = SNAPSHOT_FIELDS.merge(
    offer: OFFER, reply: REPLY, booking: BOOKING, thread_id: MESSAGE_ID, approval: object(COMMON::SLOT),
    search_windows: COMMON::WINDOWS,
    send_operation_id: { anyOf: [OPERATION_ID, { type: "null" }] }, confirmation_message_id: MESSAGE_ID,
    close_reason: { enum: %w[declined stopped booking_cancelled] }
  ).merge(PERIOD).freeze

  def self.for_status(*statuses, required:, properties: {})
    { if: { properties: { status: { enum: statuses } } }, then: { required:, properties: } }
  end

  # 再提案時も以前の提示・予約結果は残るため、状態ごとに必要な項目を追加して検証する。
  STATE_REQUIREMENTS = [
    PERIOD_PAIR,
    for_status("offer_ready", "offer_sending", required: ["offer"]),
    for_status("awaiting_reply", required: %w[offer thread_id], properties: { offer: { required: ["message_id"] } }),
    for_status("owner_approval_pending", required: %w[approval reply start_date end_date]),
    for_status(
      "booking_pending",
      required: ["booking"],
      properties: {
        booking: { required: ["request_id"], properties: { status: { enum: %w[unknown no_record conflict] } } }
      }
    ),
    for_status(
      "confirmed", "confirmation_sending", "completed",
      required: %w[booking thread_id], properties: { booking: { properties: { status: { const: "confirmed" } } } }
    ),
    for_status(*SEND_STATES, required: ["send_operation_id"], properties: { send_operation_id: OPERATION_ID }),
    for_status("completed", required: ["confirmation_message_id"]),
    for_status("closed", required: ["close_reason"])
  ].freeze
  SNAPSHOT_OUTPUT = MCP::Tool::OutputSchema.new(
    **object(SNAPSHOT, required: SNAPSHOT_FIELDS.keys, allOf: STATE_REQUIREMENTS)
  )
  ADVANCE_OUTPUT = MCP::Tool::OutputSchema.new(
    **object(
      SNAPSHOT.merge(applied: { type: "boolean" }),
      required: [*SNAPSHOT_FIELDS.keys, :applied], allOf: STATE_REQUIREMENTS
    )
  )
end
