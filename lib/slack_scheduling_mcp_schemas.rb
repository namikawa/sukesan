# frozen_string_literal: true

require_relative "scheduling_conversation_mcp_schemas"
require_relative "slack_scheduling_booking_change"

module SlackSchedulingMcpSchemas
  CONVERSATION = SchedulingConversationMcpSchemas
  COMMON = SchedulingMcpSchemas
  CHANGE = SlackSchedulingBookingChange
  PEER = COMMON::SINGLE_LINE.merge(
    type: "string", pattern: "^[UW][A-Z0-9]+$", maxLength: 512,
    description: "相手のプロフィールから取得した Slack メンバー ID。"
  ).freeze
  START_FIELDS = CONVERSATION::DETAILS.except(:account, :peer).merge(
    operation_id: CONVERSATION::OPERATION_ID, peer: PEER, start_date: COMMON::DATE, end_date: COMMON::DATE
  ).freeze
  NULLABLE_TIME = { anyOf: [COMMON::TIMESTAMP, { type: "null" }] }.freeze
  FOLLOWUP_AT = NULLABLE_TIME.merge(description: "時差付きの未来の日時（秒単位）。省略と null は期限なし。").freeze
  VERSION = CONVERSATION::OPERATION_ID.merge(description: "直近の照会で返された期限の照合値。").freeze
  START_INPUT = CONVERSATION.input(START_FIELDS.merge(followup_at: FOLLOWUP_AT), required: START_FIELDS.keys)
  STATUS_INPUT = CONVERSATION.input({ id: CONVERSATION::ID })
  LIST_INPUT = CONVERSATION.input({})
  UPDATE_INPUT = CONVERSATION.input(
    { id: CONVERSATION::ID, version: VERSION,
      followup_at: NULLABLE_TIME.merge(description: "新規設定と変更には時差付きの未来の日時を指定します。解除は null。") }
  )

  STATUSES = %w[active needs_attention completed closed].freeze
  NOTICES = %w[booking_change_unverified booking_conflict booking_not_delegated booking_reply_unverified
               booking_unavailable booking_unconfirmed conversation_conflict conversation_mismatch
               delivery_conflict delivery_unconfirmed invalid_dm
               no_available_slot owner_approval_required period_partially_searched
               reply_edit_unverified request_unverifiable scheduling_api_rejected slack_access_denied
               slack_account_changed slack_history_cursor_expired slack_history_incomplete
               untracked_offer untracked_state untracked_thread].freeze
  APPROVAL_PATH = COMMON::SINGLE_LINE.merge(
    type: "string",
    pattern: "^/admin/scheduling/conversations/#{SchedulingAvailabilityClient::CONVERSATION_ID_PATTERN}/approval$"
  ).freeze
  APPROVAL = CONVERSATION.object(COMMON::SLOT.merge(path: APPROVAL_PATH)).freeze
  SUMMARY = { id: CONVERSATION::ID, status: { enum: STATUSES }, notice: { enum: NOTICES }, approval: APPROVAL }.freeze
  CHANGE_SLOT = CONVERSATION.object(COMMON::SLOT).freeze
  CHANGE_APPROVAL_PATH = {
    type: "string", pattern: "^#{CHANGE::APPROVAL_PATH}/#{SchedulingAvailabilityClient::CONVERSATION_ID_PATTERN}$"
  }.freeze
  CHANGE_OPERATION = CONVERSATION.object(
    { status: { enum: CHANGE::OPERATION_STATUSES + CHANGE::RESULT_STATUSES }, kind: { enum: CHANGE::OPERATION_KINDS },
      reason: { enum: CHANGE::REASONS }, original: CHANGE_SLOT, destination: CHANGE_SLOT,
      actual_slot: CHANGE_SLOT, observed_slot: CHANGE_SLOT, manual: { type: "boolean" },
      owner_notice_pending_attention: { type: "boolean" },
      owner_delivery: { enum: CHANGE::DELIVERY_STATUSES }, peer_delivery: { enum: CHANGE::DELIVERY_STATUSES },
      result_hold_reason: { enum: CHANGE::RESULT_HOLD_REASONS }, approval_path: CHANGE_APPROVAL_PATH },
    required: %i[status kind]
  ).freeze
  DETAIL_FIELDS = {
    title: START_FIELDS.fetch(:title), peer: PEER,
    waiting_kind: { enum: %w[initial_offer counteroffer clarification initial_post_pending] },
    waiting_since: NULLABLE_TIME, checked_at: NULLABLE_TIME, followup_at: NULLABLE_TIME, version: VERSION,
    followup_status: { enum: %w[unset scheduled posting sent unconfirmed access_denied] },
    incomplete: { type: "boolean" }
  }.freeze
  REQUIRED_DETAIL = %i[id status title peer].freeze
  DETAILS = SUMMARY.merge(DETAIL_FIELDS).freeze
  DETAIL = CONVERSATION.object(DETAILS, required: REQUIRED_DETAIL).freeze
  START_OUTPUT = MCP::Tool::OutputSchema.new(**CONVERSATION.object(SUMMARY, required: %i[id status]))
  DETAIL_OUTPUT = MCP::Tool::OutputSchema.new(**DETAIL)
  STATUS_OUTPUT = MCP::Tool::OutputSchema.new(
    **CONVERSATION.object(
      DETAILS.merge(booking_change_status: { enum: CHANGE::REQUEST_STATUSES }, booking_change: CHANGE_OPERATION),
      required: REQUIRED_DETAIL
    )
  )
  LIST_OUTPUT = MCP::Tool::OutputSchema.new(
    **CONVERSATION.object({ cases: { type: "array", items: DETAIL }, incomplete: { type: "boolean" } })
  )
  BOOKING_CHANGE_OUTPUT = MCP::Tool::OutputSchema.new(
    **CONVERSATION.object({ id: CONVERSATION::ID, request_status: { enum: CHANGE::STATUSES } })
  )
end
