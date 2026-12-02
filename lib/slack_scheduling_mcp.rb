# frozen_string_literal: true

require_relative "slack_scheduling_mcp_schemas"
require_relative "slack_scheduling_worker"

class SlackSchedulingMcp
  SCHEMAS = SlackSchedulingMcpSchemas

  INPUT_ERROR = "Slack の日程調整に必要な引数を確認してください。"
  START_UNCONFIRMED = "Slack の日程調整の受付を確認できませんでした。設定を確認し、同じ operation_id と同じ内容で再試行してください。"
  STATUS_UNCONFIRMED = "Slack の日程調整の状態を確認できませんでした。受付時の案件 ID とワーカーの設定を確認してください。"
  LIST_UNCONFIRMED = "Slack の返信待ちを確認できませんでした。専用キーと Slack Bot の設定を確認してください。"
  UPDATE_UNCONFIRMED = "期限の更新結果を確認できませんでした。案件を再照会してください。"
  UPDATE_CONFLICT = "期限を更新できませんでした。案件を再照会してください。"
  CHANGE_UNCONFIRMED = "Slack の確定連絡への変更・取消の希望を確認できませんでした。案件 ID とワーカーの設定を確認してください。"

  def initialize(worker_factory: nil)
    @worker_factory = worker_factory || SlackSchedulingWorker.method(:from_env)
  end

  def tools
    [start_tool, status_tool, list_tool, update_tool, booking_change_tool]
  end

  private

  def start_tool
    description = <<~DESCRIPTION.strip
      カレンダー所有者から、Slack の相手1人・件名・所要時間・検索期間を指定して手配を任されたときに受け付けます。
      相手はプロフィールで確認した Slack メンバー ID を指定します。検索期間の開始日と終了日を含みます。
      受付後はワーカーが相手に候補を案内します。再試行では同じ operation_id と同じ内容を使います。
      所有者が初回の候補へのフォロー期限を指定したときは、時差付きの followup_at を渡します。
    DESCRIPTION
    define_tool("start_slack_scheduling", SCHEMAS::START_INPUT, SCHEMAS::START_OUTPUT,
                description:, read_only: false, handler: method(:start))
  end

  def status_tool
    description = "受付時の案件 ID を指定し、Slack での日程調整の進行状況（返信待ちや初回投稿待ちを含む）、" \
                  "確定後の変更・取消、相手と所有者への連絡の状態を照会します。" \
                  "承認が必要な場合は対象日時と管理画面の相対パスを返します。"
    define_tool("get_slack_scheduling_status", SCHEMAS::STATUS_INPUT, SCHEMAS::STATUS_OUTPUT,
                description:, read_only: true, handler: method(:status))
  end

  def list_tool
    description = "現在その Slack Bot が相手の返信を待っている案件を一覧します。" \
                  "incomplete が true の場合は、返信の有無を確認できていない案件があります。"
    define_tool("list_slack_scheduling_waits", SCHEMAS::LIST_INPUT, SCHEMAS::LIST_OUTPUT,
                description:, read_only: true, handler: method(:waiting_cases))
  end

  def update_tool
    description = "所有者が明示した期限を設定・変更・解除します。直近の照会で得た案件 ID と version を指定します。" \
                  "followup_at は時差付きの期限を渡し、解除には null を指定します。"
    define_tool("set_slack_scheduling_followup", SCHEMAS::UPDATE_INPUT, SCHEMAS::DETAIL_OUTPUT,
                description:, read_only: false, handler: method(:update_followup))
  end

  def booking_change_tool
    description = "受付時の案件 ID を指定し、Slack の確定連絡への相手の日程変更・取消の希望を照会します。" \
                  "現在の予定の所在と日時は Google カレンダーで確認してください。"
    define_tool("get_slack_booking_change_request", SCHEMAS::STATUS_INPUT, SCHEMAS::BOOKING_CHANGE_OUTPUT,
                description:, read_only: true, open_world: true,
                handler: method(:booking_change_request))
  end

  def define_tool(name, input_schema, output_schema, description:, read_only:, handler:, open_world: !read_only)
    MCP::Tool.define(
      name:, description:, input_schema:, output_schema:,
      annotations: { read_only_hint: read_only, destructive_hint: false, open_world_hint: open_world }
    ) { |arguments = {}| handler.call(arguments) }
  end

  def start(arguments)
    invoke(arguments, SCHEMAS::START_INPUT, SCHEMAS::START_OUTPUT, START_UNCONFIRMED) do
      validate_start!(arguments)
      project_summary(@worker_factory.call.start(**arguments.compact))
    end
  end

  def status(arguments)
    invoke(arguments, SCHEMAS::STATUS_INPUT, SCHEMAS::STATUS_OUTPUT, STATUS_UNCONFIRMED) do
      state = @worker_factory.call.followup_detail(**arguments)
      detail = project_detail(state, id: arguments.fetch(:id))
      classification = state["booking_change_status"]
      classification = nil unless SlackSchedulingBookingChange::REQUEST_STATUSES.include?(classification)
      operation = SlackSchedulingBookingChange.operation_snapshot(state["booking_change"], case_id: detail.fetch("id"))
      detail.merge({ "booking_change_status" => classification, "booking_change" => operation }.compact)
    end
  end

  def waiting_cases(arguments)
    invoke(arguments, SCHEMAS::LIST_INPUT, SCHEMAS::LIST_OUTPUT, LIST_UNCONFIRMED) do
      state = @worker_factory.call.waiting_cases
      { "cases" => state.fetch("cases").map { |row| project_detail(row) }, "incomplete" => state.fetch("incomplete") }
    end
  end

  def update_followup(arguments)
    invoke(arguments, SCHEMAS::UPDATE_INPUT, SCHEMAS::DETAIL_OUTPUT, UPDATE_UNCONFIRMED) do
      project_detail(@worker_factory.call.set_followup(**arguments), id: arguments.fetch(:id))
    end
  end

  def booking_change_request(arguments)
    invoke(arguments, SCHEMAS::STATUS_INPUT, SCHEMAS::BOOKING_CHANGE_OUTPUT, CHANGE_UNCONFIRMED) do
      id = arguments.fetch(:id)
      result = @worker_factory.call.booking_change_request(id:)
      result.slice("id", "request_status") if result.is_a?(Hash) && result["id"] == id
    end
  end

  def invoke(arguments, input_schema, output_schema, unconfirmed)
    input_schema.validate_arguments(arguments)
    validate_followup_at!(arguments[:followup_at])
    result = yield
    output_schema.validate_result(result)
    MCP::Tool::Response.new([{ type: "text", text: JSON.generate(result) }], structured_content: result)
  rescue MCP::Tool::InputSchema::ValidationError
    error(INPUT_ERROR)
  rescue SlackSchedulingClient::AccessDenied
    error(SlackSchedulingClient::ACCESS_DENIED)
  rescue SlackSchedulingWorker::FollowupConflict
    error(UPDATE_CONFLICT)
  rescue SlackSchedulingWorker::PastFollowupDeadline
    error(SlackSchedulingWorker::Followup::PAST_DEADLINE)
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

  def validate_followup_at!(value)
    SchedulingTimeWindows.parse_timestamp(value) unless value.nil?
  rescue ArgumentError
    raise MCP::Tool::InputSchema::ValidationError, cause: nil
  end

  def project_summary(state)
    result = state.slice("id", "status")
    notice = state["notice"]
    result["notice"] = notice if SCHEMAS::NOTICES.include?(notice)
    approval = state["approval"]
    if notice == "owner_approval_required" && approval.is_a?(Hash) && approval.key?("path")
      result["approval"] = approval.slice("starts_at", "ends_at", "path")
    end
    result
  end

  def project_detail(state, id: nil)
    raise ArgumentError if id && state.fetch("id") != id

    project_summary(state).merge(state.slice(*SCHEMAS::DETAIL_FIELDS.keys.map(&:to_s)))
  end

  def error(message)
    MCP::Tool::Response.new([{ type: "text", text: message }], error: true)
  end
end
