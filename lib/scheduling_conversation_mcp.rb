# frozen_string_literal: true

require_relative "scheduling_conversation_mcp_validation"

class SchedulingConversationMcp
  include SchedulingConversationMcpValidation

  SCHEMAS = SchedulingConversationMcpSchemas
  CLIENT = SchedulingAvailabilityClient
  INPUT_ERROR = "日程調整の会話操作に必要な引数を確認してください。"
  UNCONFIRMED = "会話の操作結果を確認できませんでした。連絡の再送や新規予約を止め、同じ会話 ID で状態を照会してください。"
  START_UNCONFIRMED = "会話を開始できたか確認できませんでした。同じ operation_id と同じ内容を使って確認してください。"
  RESOLVE_UNCONFIRMED = "着信に対応する会話を確認できませんでした。接続先で識別子を確かめ、送信や予約を止めてください。"
  CHECK_SEND = "送信済みかを接続先で確認し、実際のメッセージ ID が得られた場合だけ record_sent で記録してください。"
  BOOKING_NOT_DELEGATED = "この予約は自動確定の委任範囲に含まれません。予約せず、所有者に委任設定を確認してください。"
  HTTP_ERRORS = {
    "401" => "日程調整専用キーを認証できませんでした。元のキーファイルとキーの発行状態を確認してください。",
    "403" => "会話 API を利用できません。SUKESAN の版とローカル接続の設定を確認してください。",
    "409" => "指定した操作と保存済みの会話が一致しません。最新の状態を確認してください。",
    "429" => "会話 API の回数制限に達しました。1 分ほど待ってください。"
  }.freeze

  def initialize(client)
    @client = client
  end

  def tools
    [start_tool, lookup_tool, advance_tool]
  end

  private

  def start_tool
    description = <<~DESCRIPTION.strip
      カレンダー所有者から、相手と会議の条件を指定して日程調整を任されたときに会話を開始します。
      account と peer は、接続済みのメールや Slack などで確認した送信アカウントと相手の識別子です。
      所有者が自動確定を任せる期間を指定したときは、start_date と end_date を合わせて渡します。
      開始結果が不明なら同じ operation_id と同じ内容で確認します。ここでは候補送信や予約は発生しません。
    DESCRIPTION
    define_tool("start_scheduling_conversation", SCHEMAS::START_INPUT, SCHEMAS::SNAPSHOT_OUTPUT,
                read_only: false, handler: method(:start), description:)
  end

  def lookup_tool
    description = <<~DESCRIPTION.strip
      同じ会話 ID で調整状態を照会します。新しい着信を既存の会話に結び付けるときは、着信を受け取った
      コネクタから取得した account、peer、thread_id、in_reply_to を指定します。返信本文や自由入力から
      これらの識別子を作らず、送信元と返信先をコネクタの信頼できる情報で確認できないときは処理を止めてください。
      照会結果だけでは、候補や確定連絡を送信する権限は発生しません。
    DESCRIPTION
    define_tool("get_scheduling_conversation", SCHEMAS::GET_INPUT, SCHEMAS::SNAPSHOT_OUTPUT,
                read_only: true, handler: method(:lookup), description:)
  end

  def advance_tool
    description = <<~DESCRIPTION.strip
      会話 ID と現在の version を使って調整を一段進めます。一つの操作は同じ operation_id で識別します。
      prepare_offer は検索済みの候補を提示する順に指定します。初回の送信は今回の begin_send に applied が true で、
      status が offer_sending または confirmation_sending のときに行います。窓口に未投稿を証明する記録がある場合は、
      check_send に元の send_operation_id を渡し、同じ送信操作が有効と確認できた場合だけ送信を再開します。
      送信後はコネクタの送信結果から得たメッセージを record_sent で記録します。送信結果が不明なら再送を止めます。
      確定連絡は保存済みの予約結果に従います。record_sent は連絡の記録です。
      receive_reply では、接続済みコネクタが取得した account、peer、thread_id、message_id、in_reply_to が必須です。
      本文、転送、手入力で識別子を補わず、送信元を確認できない着信には使いません。確定の合意があるときだけ
      selected_position または windows を渡します。空きを尋ねる返信には reply_kind の inquiry を使います。
      予約が未確認の場合は lookup_booking で元の依頼を照会し、別の依頼を使った予約を止めます。
      resume_booking は、lookup_booking が no_record を返し、先方から新たな返信が届いていない場合に使います。
      未試行の合意への辞退や予定変更は、実際の着信の識別子を使い supersede_reply で記録します。
      再提案が offer_sending のときは、窓口に未投稿を証明する記録がある場合だけ、元の send_operation_id と
      以前の送信済み候補の in_reply_to を添えて、追伸を supersede_reply で記録できます。
    DESCRIPTION
    define_tool("advance_scheduling_conversation", SCHEMAS::ADVANCE_INPUT, SCHEMAS::ADVANCE_OUTPUT,
                read_only: false, open_world: true, handler: method(:advance), description:)
  end

  def define_tool(name, input_schema, output_schema, read_only:, handler:, description:, open_world: false)
    MCP::Tool.define(
      name:, description:, input_schema:, output_schema:,
      annotations: { read_only_hint: read_only, destructive_hint: false, open_world_hint: open_world }
    ) { |arguments = {}| handler.call(arguments) }
  end

  def start(arguments)
    run_operation(SCHEMAS::START_INPUT, arguments, START_UNCONFIRMED) do
      details = arguments.except(:operation_id).transform_keys(&:to_s)
      validate_start!(details)
      snapshot = @client.start_conversation(arguments)
      validate_snapshot!(snapshot, SCHEMAS::SNAPSHOT_OUTPUT)
      raise CLIENT::RequestError unless snapshot.slice(*details.keys) == details

      respond(snapshot)
    end
  end

  def lookup(arguments)
    unconfirmed = arguments.is_a?(Hash) && arguments.key?(:id) ? UNCONFIRMED : RESOLVE_UNCONFIRMED
    run_operation(SCHEMAS::GET_INPUT, arguments, unconfirmed) do
      snapshot = if arguments.key?(:id)
                   @client.get_conversation(id: arguments.fetch(:id))
                 else
                   @client.resolve_conversation(arguments)
                 end
      validate_snapshot!(snapshot, SCHEMAS::SNAPSHOT_OUTPUT)
      validate_lookup!(snapshot, arguments)
      respond(snapshot)
    end
  end

  def advance(arguments)
    run_operation(SCHEMAS::ADVANCE_INPUT, arguments) do
      operation = arguments.fetch(:operation)
      validate_action!(operation)
      snapshot = @client.advance_conversation(**arguments)
      validate_snapshot!(snapshot, SCHEMAS::ADVANCE_OUTPUT)
      raise CLIENT::RequestError unless snapshot["id"] == arguments.fetch(:id)

      validate_applied!(snapshot, operation) if snapshot["applied"]
      guidance = slack_stop_guidance(snapshot, operation) || send_guidance(snapshot, operation)
      respond(snapshot, guidance:)
    end
  end

  def run_operation(schema, arguments, unconfirmed = UNCONFIRMED)
    schema.validate_arguments(arguments)
    yield
  rescue MCP::Tool::InputSchema::ValidationError
    error(INPUT_ERROR)
  rescue CLIENT::ConversationHTTPError => e
    return error(BOOKING_NOT_DELEGATED) if e.code == "booking_not_delegated"

    error([HTTP_ERRORS[e.message], unconfirmed].compact.join(" "))
  rescue MCP::Tool::OutputSchema::ValidationError, CLIENT::RequestError, ArgumentError
    error(unconfirmed)
  end

  def send_guidance(snapshot, operation)
    return unless SCHEMAS::SEND_STATES.include?(snapshot["status"])
    return "指定のアカウントと相手に送信し、記録済みのスレッドがあれば使ってください。" if fresh_send?(snapshot, operation)

    "窓口に未投稿を証明する記録がある場合だけ、同じ操作の送信を再開してください。" if unchanged_send?(snapshot, operation)
  end

  def respond(snapshot, guidance: nil)
    notes = [JSON.generate(snapshot), guidance || instruction_for(snapshot)].compact
    MCP::Tool::Response.new(notes.map { |text| { type: "text", text: } }, structured_content: snapshot)
  end

  def instruction_for(snapshot)
    return "連絡の再送を止めてください。#{CHECK_SEND}" if SCHEMAS::SEND_STATES.include?(snapshot["status"])
    if snapshot["status"] == "owner_approval_pending"
      return "所有者の承認を待ってください。承認ページは /admin/scheduling/conversations/#{snapshot.fetch('id')}/approval です。"
    end

    return unless snapshot["status"] == "booking_pending"

    if snapshot.dig("booking", "status") == "no_record"
      return "lookup_booking で未試行と確認し、先方の追伸を確認してから同じ会話の resume_booking を使ってください。"
    end
    if snapshot.dig("booking", "reason") == "request_unverifiable"
      return "元の予約依頼を確認できません。新しく予約せず、所有者にカレンダーの確認を依頼してください。"
    end

    "予約結果を確認できていません。同じ会話の lookup_booking で結果を照会し、別の依頼での自動予約を止めてください。"
  end

  def error(message)
    MCP::Tool::Response.new([{ type: "text", text: message }], error: true)
  end
end
