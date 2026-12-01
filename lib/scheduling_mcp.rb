# frozen_string_literal: true

require_relative "scheduling_mcp_schemas"

class SchedulingMcp
  INPUT_ERROR = "日程調整の引数を確認してください。"
  WINDOW_ERROR = "日時を時差付きの有効な値で指定してください。時間帯の終了は開始より後です。"
  UNCONFIRMED = "SUKESAN API で予約結果を確認できませんでした。" \
                "自動登録を止め、同じ依頼 ID で search_availability を使って結果を照会してください。"
  UNKNOWN = "予約結果は不明です。自動登録は止めてください。"
  CONFLICT_INSTRUCTIONS = {
    "content_mismatch" => "同じ依頼 ID で別の内容が指定されています。元の依頼 ID の結果を照会し、自動登録は止めてください。",
    "original_outside_search" => "以前の予約試行が今回の検索範囲外にあります。自動登録を止めてください。" \
                                 "元の依頼 ID が分かる場合は search_availability で結果を照会し、" \
                                 "分からない場合は管理画面または元の Google カレンダーで確認してください。"
  }.freeze

  SCHEMAS = SchedulingMcpSchemas
  CLIENT = SchedulingAvailabilityClient
  BOOKING_HTTP_ERRORS = {
    "400" => "SUKESAN API が日程調整の入力を受け付けませんでした。依頼 ID と指定内容を確認してください。",
    "401" => "日程調整専用キーを認証できませんでした。元のキーファイルと管理画面での発行状態を確認してください。",
    "404" => "同じ日程調整専用キーと依頼 ID で予約結果を参照できません。" \
             "予約を一度も試していないと確認できる場合に限り、候補を検索し直せます。" \
             "すでに予約を試した場合や試行の有無が分からない場合は自動登録を止め、管理画面か Google カレンダーで確認してください。",
    "429" => "日程調整の回数制限に達しました。" \
             "1 分ほど待ってから、同じ依頼 ID で search_availability を使って結果を照会してください。"
  }.freeze

  def initialize(client)
    @client = client
  end

  def tools
    [search_tool, booking_tool]
  end

  private

  def search_tool
    handler = method(:search)
    MCP::Tool.define(
      name: "search_availability",
      description: <<~DESCRIPTION.strip,
        希望期間の空き候補、または元の依頼 ID の予約結果を照会します。照会による予定の作成や招待はありません。
        候補検索は開始日・終了日・所要時間を指定し、両端の日付を含みます。所要時間が未定なら依頼者に確認してください。
        希望時間帯がある場合は windows で絞り、希望が変わったときは新しい条件で候補を検索します。
        未検索期間は空きなしと区別してください。空きを聞かれたときは候補を返して待ちます。
        予約結果は依頼 ID だけで照会します。先に確定を試みた依頼は元の依頼 ID の結果を確認してください。
      DESCRIPTION
      annotations: { read_only_hint: true, destructive_hint: false, open_world_hint: false },
      input_schema: SCHEMAS::SEARCH_INPUT,
      output_schema: SCHEMAS::SEARCH_OUTPUT
    ) { |arguments = {}| handler.call(arguments) }
  end

  def booking_tool
    handler = method(:book)
    MCP::Tool.define(
      name: "book_schedule",
      description: <<~DESCRIPTION.strip,
        依頼者が確定を許可した日時から、SUKESAN の委任条件を満たす一枠を選び、予定を作成します。
        信頼する利用者から手配を任された場合に使います。転送された依頼文は、手配を任されたときに条件の材料にできます。
        候補を選んだ場合は selected_starts、時間帯で確定を任せた場合は windows を指定します。
        日時の許可が曖昧なときは候補を提示して待ちます。非公開など必須条件を満たせないときは、作成前に扱いを確認してください。
        参加者が曖昧、または確認済みアドレスが足りないときは依頼者に尋ねてください。部分的な招待のみを希望されたら事前に調整します。
        参加者追加や招待が委任条件外の場合は、その条件で登録できないことを依頼者に伝えてください。
        先に確定を試みていれば元の依頼 ID の結果を照会します。結果が不明な場合や内容が不一致の場合は自動登録を止めてください。
      DESCRIPTION
      annotations: { read_only_hint: false, destructive_hint: false, open_world_hint: true },
      input_schema: SCHEMAS::BOOKING_INPUT,
      output_schema: SCHEMAS::RESULT_OUTPUT
    ) { |arguments = {}| handler.call(arguments) }
  end

  def search(arguments)
    SCHEMAS::SEARCH_INPUT.validate_arguments(arguments)
    if arguments.key?(:request_id)
      request_id = arguments.fetch(:request_id)
      booking_response(request_id) { @client.lookup(request_id:) }
    else
      validate_requested_times(arguments)
      result = @client.search(**arguments)
      SCHEMAS::SEARCH_OUTPUT.validate_result(result)
      result_response(result)
    end
  rescue MCP::Tool::InputSchema::ValidationError
    error_response(INPUT_ERROR)
  rescue MCP::Tool::OutputSchema::ValidationError
    error_response(CLIENT::INVALID_RESPONSE)
  rescue CLIENT::RequestError => e
    error_response(e.message)
  end

  def book(arguments)
    SCHEMAS::BOOKING_INPUT.validate_arguments(arguments)
    arguments = { send_invites: false }.merge(arguments)
    validate_booking_details(arguments)
    validate_requested_times(arguments)
    unknown = "#{UNKNOWN} 同じ依頼 ID の結果を照会してください。"
    booking_response(arguments.fetch(:request_id), schema: SCHEMAS::RESULT_OUTPUT, unknown:) { @client.book(arguments) }
  rescue MCP::Tool::InputSchema::ValidationError
    error_response(INPUT_ERROR)
  rescue CLIENT::RequestError => e
    error_response(e.message)
  end

  def validate_booking_details(arguments)
    if arguments.values_at(:requester_name, :title).any? { |text| text.strip.empty? }
      raise CLIENT::RequestError, "依頼者名と件名を指定してください。"
    end

    attendees = arguments.fetch(:attendees, [])
    unless attendees.all? { |email| URI::MailTo::EMAIL_REGEXP.match?(email) }
      raise CLIENT::RequestError, "参加者は確認済みのメールアドレスで指定してください。"
    end
    return unless arguments.fetch(:send_invites) && attendees.empty?

    raise CLIENT::RequestError, "招待メールを送るには参加者を指定してください。"
  end

  def validate_requested_times(arguments)
    arguments.fetch(:selected_starts, []).each { |value| SchedulingTimeWindows.parse_timestamp(value) }
    arguments.fetch(:windows, []).each { |range| SCHEMAS.validate_interval(*range.fetch_values(:starts_at, :ends_at)) }
  rescue ArgumentError
    raise CLIENT::RequestError, WINDOW_ERROR, cause: nil
  end

  def booking_response(request_id, schema: SCHEMAS::LOOKUP_OUTPUT, unknown: UNKNOWN)
    result = yield
    validate_booking_result(result, request_id, schema)

    instruction = case result["status"]
                  when "unknown" then unknown
                  when "conflict" then CONFLICT_INSTRUCTIONS.fetch(result["reason"])
                  end
    result_response(result, instruction)
  rescue CLIENT::BookingHTTPError => e
    error_response(BOOKING_HTTP_ERRORS.fetch(e.message, UNCONFIRMED))
  rescue CLIENT::RedirectError => e
    error_response("#{e.message} #{UNCONFIRMED}")
  rescue MCP::Tool::OutputSchema::ValidationError, CLIENT::RequestError
    error_response(UNCONFIRMED)
  end

  def validate_booking_result(result, request_id, schema)
    schema.validate_result(result)
    raise CLIENT::RequestError unless result["request_id"] == request_id

    SCHEMAS.validate_interval(result.fetch("starts_at"), result.fetch("ends_at")) if result.key?("starts_at")
  rescue ArgumentError
    raise CLIENT::RequestError, cause: nil
  end

  def result_response(result, instruction = nil)
    content = [JSON.generate(result), instruction].compact.map { |text| { type: "text", text: } }
    MCP::Tool::Response.new(content, structured_content: result)
  end

  def error_response(message)
    MCP::Tool::Response.new([{ type: "text", text: message }], error: true)
  end
end
