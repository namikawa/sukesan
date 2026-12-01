# frozen_string_literal: true

require_relative "scheduling_conversation_mcp_schemas"
require_relative "slack_scheduling_client"

class SlackSchedulingMcp
  SCHEMAS = SchedulingConversationMcpSchemas
  PEER = SchedulingMcpSchemas::SINGLE_LINE.merge(
    type: "string", pattern: "^[UW][A-Z0-9]+$", maxLength: 512,
    description: "相手のプロフィールから取得した Slack メンバー ID。"
  ).freeze
  START_INPUT = SCHEMAS.input(
    SCHEMAS::DETAILS.except(:account, :peer).merge(
      operation_id: SCHEMAS::OPERATION_ID, peer: PEER,
      start_date: SchedulingMcpSchemas::DATE, end_date: SchedulingMcpSchemas::DATE
    )
  )
  STATUS_INPUT = SCHEMAS.input({ id: SCHEMAS::ID })
  STATUSES = %w[active needs_attention completed closed].freeze
  NOTICES = %w[booking_conflict booking_not_delegated booking_reply_unverified booking_unavailable booking_unconfirmed
               conversation_conflict conversation_mismatch delivery_conflict delivery_unconfirmed invalid_dm
               no_available_slot owner_approval_period_unavailable owner_approval_required period_partially_searched
               reply_edit_unverified request_unverifiable scheduling_api_rejected slack_access_denied
               slack_account_changed slack_history_cursor_expired slack_history_incomplete
               untracked_offer untracked_state untracked_thread].freeze
  APPROVAL_PATH = SchedulingMcpSchemas::SINGLE_LINE.merge(
    type: "string",
    pattern: "^/admin/scheduling/conversations/#{SchedulingAvailabilityClient::CONVERSATION_ID_PATTERN}/approval$"
  ).freeze
  APPROVAL = SCHEMAS.object(SchedulingMcpSchemas::SLOT.merge(path: APPROVAL_PATH)).freeze
  OUTPUT = MCP::Tool::OutputSchema.new(
    **SCHEMAS.object({ id: SCHEMAS::ID, status: { enum: STATUSES }, notice: { enum: NOTICES }, approval: APPROVAL },
                     required: %i[id status])
  )

  INPUT_ERROR = "Slack の日程調整に必要な引数を確認してください。"
  START_UNCONFIRMED = "Slack の日程調整の受付を確認できませんでした。設定を確認し、同じ operation_id と同じ内容で再試行してください。"
  STATUS_UNCONFIRMED = "Slack の日程調整の状態を確認できませんでした。受付時の案件 ID とワーカーの設定を確認してください。"

  def initialize(worker_factory: nil)
    @worker_factory = worker_factory || method(:configured_worker)
  end

  def tools
    [start_tool, status_tool]
  end

  private

  def start_tool
    description = <<~DESCRIPTION.strip
      カレンダー所有者から、Slack の相手1人・件名・所要時間・検索期間を指定して手配を任されたときに受け付けます。
      相手はプロフィールで確認した Slack メンバー ID を指定します。検索期間の開始日と終了日を含みます。
      受付後はワーカーが相手に候補を案内します。再試行では同じ operation_id と同じ内容を使います。
    DESCRIPTION
    define_tool("start_slack_scheduling", START_INPUT, description:, read_only: false, handler: method(:start))
  end

  def status_tool
    description = "受付時の案件 ID を指定し、Slack での日程調整の進行状況を照会します。" \
                  "所有者の承認が必要な場合は、対象の日時と管理画面の相対パスを返します。"
    define_tool("get_slack_scheduling_status", STATUS_INPUT, description:, read_only: true, handler: method(:status))
  end

  def define_tool(name, input_schema, description:, read_only:, handler:)
    MCP::Tool.define(
      name:, description:, input_schema:, output_schema: OUTPUT,
      annotations: { read_only_hint: read_only, destructive_hint: false, open_world_hint: !read_only }
    ) { |arguments = {}| handler.call(arguments) }
  end

  def start(arguments)
    invoke(arguments, START_INPUT, START_UNCONFIRMED) do
      validate_start!(arguments)
      @worker_factory.call.start(**arguments)
    end
  end

  def status(arguments)
    invoke(arguments, STATUS_INPUT, STATUS_UNCONFIRMED) do
      id = arguments.fetch(:id)
      result = @worker_factory.call.status(id:)
      result if result.is_a?(Hash) && result["id"] == id
    end
  end

  def invoke(arguments, schema, unconfirmed)
    schema.validate_arguments(arguments)
    result = project(yield)
    OUTPUT.validate_result(result)
    MCP::Tool::Response.new([{ type: "text", text: JSON.generate(result) }], structured_content: result)
  rescue MCP::Tool::InputSchema::ValidationError
    error(INPUT_ERROR)
  rescue SlackSchedulingClient::AccessDenied
    error(SlackSchedulingClient::ACCESS_DENIED)
  rescue StandardError
    # 連携先の応答や file/hook 由来の例外文には機密情報が入り得る。
    error(unconfirmed)
  end

  def validate_start!(arguments)
    first, last = arguments.fetch_values(:start_date, :end_date).map { |value| Date.iso8601(value, Date::GREGORIAN) }
    duration = arguments.fetch(:duration_minutes)
    valid_names = arguments.fetch_values(:requester_name, :title).all? { |name| valid_name?(name) }
    return if first <= last && valid_names && duration.is_a?(Integer)

    raise MCP::Tool::InputSchema::ValidationError, INPUT_ERROR
  rescue Date::Error
    raise MCP::Tool::InputSchema::ValidationError, INPUT_ERROR, cause: nil
  end

  def valid_name?(name) = !name.strip.empty? && !/\p{Cntrl}/.match?(name)

  def project(state)
    result = state.slice("id", "status")
    notice = state["notice"]
    result["notice"] = notice if NOTICES.include?(notice)
    approval = state["approval"]
    if notice == "owner_approval_required" && approval.is_a?(Hash) && approval.key?("path")
      result["approval"] = approval.slice("starts_at", "ends_at", "path")
    end
    result
  end

  def configured_worker
    require_relative "slack_scheduling_worker"

    SlackSchedulingWorker.from_env
  end

  def error(message)
    MCP::Tool::Response.new([{ type: "text", text: message }], error: true)
  end
end
