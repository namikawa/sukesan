# frozen_string_literal: true

require "open3"
require "timeout"
require "tmpdir"
require_relative "../lib/slack_scheduling_mcp"

RSpec.describe SlackSchedulingMcp do
  let(:worker) { double("Slack scheduling worker") }
  let(:worker_factory) { -> { worker } }
  let(:server) do
    configuration = MCP::Configuration.new(validate_tool_call_arguments: false)
    MCP::Server.new(name: "sukesan", tools: described_class.new(worker_factory:).tools, configuration:)
  end
  let(:id) { "conversation_#{'b' * 64}" }
  let(:version) { "d" * 32 }
  let(:deadline) { "2027-04-08T15:00:00+09:00" }
  let(:details) do
    {
      operation_id: "slack-design-1", peer: "U12345", requester_name: "依頼者", title: "設計相談", duration_minutes: 30,
      start_date: "2027-04-05", end_date: "2027-04-09"
    }
  end
  let(:snapshot) do
    { "id" => id, "status" => "active", "title" => details.fetch(:title), "peer" => details.fetch(:peer) }
  end
  let(:waiting) do
    snapshot.merge("waiting_kind" => "initial_offer", "waiting_since" => "2027-04-06T07:00:00Z",
                   "checked_at" => "2027-04-06T07:03:00Z", "version" => version,
                   "followup_at" => "2027-04-08T06:00:00Z", "followup_status" => "scheduled")
  end

  def request(method, id: 1, params: {})
    JSON.generate(jsonrpc: "2.0", id:, method:, params:)
  end

  def tool_call(name, arguments)
    response = server.handle_json(request("tools/call", params: { name:, arguments: }))
    JSON.parse(response).fetch("result")
  end

  def start(arguments = details) = tool_call("start_slack_scheduling", arguments)
  def lookup(arguments = { id: }) = tool_call("get_slack_scheduling_status", arguments)
  def waits(arguments = {}) = tool_call("list_slack_scheduling_waits", arguments)
  def update(arguments) = tool_call("set_slack_scheduling_followup", arguments)
  def change_request(arguments = { id: }) = tool_call("get_slack_booking_change_request", arguments)

  it "開始と同じ内容での再試行をワーカーに渡し、案件 ID と状態を返す" do
    receipt = { "id" => id, "status" => "active", "token" => "dummy-secret", "peer" => details[:peer] }
    expect(worker).to receive(:start).with(**details).twice.and_return(receipt)

    2.times do
      result = start
      expect(result.fetch("structuredContent")).to eq(receipt.slice("id", "status"))
      expect(result.to_json).not_to include("dummy-secret", "U12345", "設計相談")
    end
  end

  it "所有者の明示した初回期限を受け付け、開始結果は従来の概要を返す" do
    expect(worker).to receive(:start).with(**details, followup_at: deadline).and_return(waiting)

    expect(start(details.merge(followup_at: deadline)).fetch("structuredContent")).to eq(snapshot.slice("id", "status"))
  end

  it "同じ案件 ID の進行状況と定義された通知だけを返す" do
    state = snapshot.merge("status" => "needs_attention", "notice" => "delivery_unconfirmed")
    internal = state.merge("channel" => "D12345", "delivery" => { "message_id" => "123.123456" })
    expect(worker).to receive(:followup_detail).with(id:).twice.and_return(
      internal, internal.merge("notice" => "dummy-secret")
    )

    first = lookup
    second = lookup
    expect(first.fetch("structuredContent")).to eq(state)
    expect(second.fetch("structuredContent")).to eq(state.except("notice"))
    expect([first, second].to_json).not_to include("D12345", "123.123456", "dummy-secret")
  end

  it "確定後に受け付けた依頼の分類だけを案件照会に返す" do
    state = snapshot.merge("status" => "completed")
    %w[reschedule_requested cancellation_requested needs_clarification].each do |classification|
      public_state = state.merge("booking_change_status" => classification)
      internal = public_state.merge("evidence" => "private-message")
      expect(worker).to receive(:followup_detail).with(id:).and_return(internal)
      expect(lookup.fetch("structuredContent")).to eq(public_state)
    end
    unverified = state.merge("notice" => "booking_change_unverified")
    internal = unverified.merge("booking_change_status" => "private-message")
    expect(worker).to receive(:followup_detail).with(id:).and_return(internal)
    expect(lookup.fetch("structuredContent")).to eq(unverified)
  end

  it "手配結果と宛先ごとの通知状態を案件照会に返す" do
    slot = { "starts_at" => "2027-04-10T05:00:00Z", "ends_at" => "2027-04-10T05:30:00Z" }
    change = { "kind" => "cancel", "status" => "cancelled", "original" => slot,
               "owner_delivery" => "sent", "owner_notice_pending_attention" => true, "peer_delivery" => "held",
               "result_hold_reason" => "result_changed", "observed_slot" => slot }
    state = snapshot.merge("status" => "completed", "booking_change" => change)
    internal = change.merge("id" => "private-change", "evidence" => ["private-evidence"])
    expect(worker).to receive(:followup_detail).with(id:).and_return(state.merge("booking_change" => internal))

    expect(lookup.fetch("structuredContent")).to eq(state)
  end

  it "所有者の承認が必要な候補の開始・終了日時と管理画面の相対パスを照会できる" do
    slot = { "starts_at" => "2027-04-10T05:00:00Z", "ends_at" => "2027-04-10T05:30:00Z" }
    approval = slot.merge("path" => "/admin/scheduling/conversations/#{id}/approval")
    pending = snapshot.merge("notice" => "owner_approval_required")
    expect(worker).to receive(:followup_detail).with(id:).and_return(
      pending.merge("approval" => approval.merge("reply_message_id" => "private-123"))
    )
    expect(worker).to receive(:start).with(**details).and_return(pending.merge("approval" => slot))

    expect(lookup.fetch("structuredContent")).to eq(pending.merge("approval" => approval))
    expect(start.fetch("structuredContent")).to eq(pending.except("title", "peer"))
  end

  it "Slack の認証・権限不足で開始できない場合に確認先を知らせる" do
    allow(worker).to receive(:start).with(**details).and_raise(SlackSchedulingClient::AccessDenied.new("invalid_auth"))
    response = start
    expect(response.fetch("isError")).to be true
    expect(response.dig("content", 0, "text")).to eq(SlackSchedulingClient::ACCESS_DENIED)
  end

  it "確定の権限不足と、過去の検索・合意を確認できない理由を返す" do
    %w[booking_not_delegated booking_reply_unverified reply_edit_unverified request_unverifiable].each do |notice|
      state = snapshot.merge("status" => "needs_attention", "notice" => notice)
      expect(worker).to receive(:followup_detail).with(id:).and_return(state)

      expect(lookup.fetch("structuredContent")).to eq(state)
    end
  end

  it "別の案件 ID や壊れた状態を成功として返さない" do
    wrong_id = "conversation_#{'c' * 64}"
    expect(worker).to receive(:followup_detail).with(id:).twice.and_return(
      snapshot.merge("id" => wrong_id), snapshot.merge("status" => "internal-state")
    )
    2.times do
      result = lookup
      expect(result.fetch("isError")).to be true
      expect(result).not_to have_key("structuredContent")
      expect(result.to_json).not_to include(wrong_id, "internal-state")
    end
  end

  it "返信待ち一覧と案件の詳細には許可された項目と確認状況を表示する" do
    internal = waiting.merge("account" => "slack:T123:U123", "thread_id" => "123.123456", "body" => "private")
    expect(worker).to receive(:waiting_cases).and_return("cases" => [internal], "incomplete" => true, "secret" => "key")
    expect(worker).to receive(:followup_detail).with(id:).and_return(internal)

    list = waits
    expect(list.fetch("structuredContent")).to eq("cases" => [waiting], "incomplete" => true)
    expect(list.to_json).not_to include("slack:T123:U123", "123.123456", "private", '"secret"')
    expect(lookup.fetch("structuredContent")).to eq(waiting)
  end

  it "開始で受け付けた Unicode の行区切り・段落区切りを含む件名を詳細と一覧で返す" do
    separated = ["設計\u2028相談", "設計\u2029相談"].zip(%w[c d]).map do |title, digit|
      case_id = "conversation_#{digit * 64}"
      input = details.merge(operation_id: "start-#{digit}", title:)
      saved = waiting.merge("id" => case_id, "title" => title)
      receipt = saved.slice("id", "status")
      expect(worker).to receive(:start).with(**input).and_return(receipt)
      expect(start(input).fetch("structuredContent")).to eq(receipt)
      saved
    end

    cases = [separated.first, waiting, separated.last]
    expect(worker).to receive(:waiting_cases).and_return("cases" => cases, "incomplete" => false)
    expect(waits.fetch("structuredContent")).to eq("cases" => cases, "incomplete" => false)

    separated.each do |saved|
      args = { id: saved.fetch("id") }
      expect(worker).to receive(:followup_detail).with(**args).and_return(saved)
      expect(lookup(args).fetch("structuredContent")).to eq(saved)
    end
  end

  it "フォロー投稿権限のエラーを一覧と詳細の両方で返せる" do
    denied = waiting.merge("followup_status" => "access_denied")
    expect(worker).to receive(:waiting_cases).and_return("cases" => [denied], "incomplete" => false)
    expect(worker).to receive(:followup_detail).with(id:).and_return(denied)

    expect(waits.fetch("structuredContent")).to eq("cases" => [denied], "incomplete" => false)
    expect(lookup.fetch("structuredContent")).to eq(denied)
  end

  it "期限の設定と明示的な null による解除を渡し、競合時は案件の再照会を促す" do
    expect(worker).to receive(:set_followup).with(id:, version:, followup_at: deadline).and_return(waiting)
    cleared = waiting.merge("followup_at" => nil, "followup_status" => "unset", "version" => "e" * 32)
    expect(worker).to receive(:set_followup).with(id:, version:, followup_at: nil).and_return(cleared)
    expect(worker).to receive(:set_followup).with(id:, version: "stale", followup_at: nil).and_raise(
      SlackSchedulingWorker::FollowupConflict, "private identifier"
    )

    expect(update({ id:, version:, followup_at: deadline }).fetch("structuredContent")).to eq(waiting)
    expect(update({ id:, version:, followup_at: nil }).fetch("structuredContent")).to eq(cleared)
    conflict = update({ id:, version: "stale", followup_at: nil })
    expect(conflict.fetch("isError")).to be true
    expect(conflict.dig("content", 0, "text")).to include("案件を再照会")
    expect(conflict.to_json).not_to include("private identifier")
  end

  it "取得できなかった一覧と確認できた空の一覧を区別する" do
    expect(worker).to receive(:waiting_cases).twice.and_return("cases" => [], "incomplete" => false)
    expect(worker).to receive(:waiting_cases).and_raise(SchedulingAvailabilityClient::ConversationHTTPError, "401")

    2.times { expect(waits.fetch("structuredContent")).to eq("cases" => [], "incomplete" => false) }
    expect(waits.fetch("isError")).to be true
  end

  it "送信設定を読む前に入力を検証する" do
    allow(worker_factory).to receive(:call).and_raise("構成を読まないはずです")
    invalid = [
      { peer: "@handle" }, { operation_id: "改行\n操作" }, { title: " " }, { title: "改行\n件名" },
      { duration_minutes: 20 }, { duration_minutes: 30.0 }, { end_date: "2027-04-04" },
      { start_date: "2027-02-30" }, { another_field: "dummy-secret" }, { followup_at: "2027-02-30T15:00:00+09:00" }
    ]
    invalid.each do |change|
      result = start(details.merge(change))
      expect(result.fetch("isError")).to be true
      expect(result.dig("content", 0, "text")).to eq(described_class::INPUT_ERROR)
      expect(result.to_json).not_to include("dummy-secret")
    end
    expect(lookup({ id: "#{id}/actions" }).dig("content", 0, "text")).to eq(described_class::INPUT_ERROR)
    expect(waits({ account: "slack:TTEAM:UBOT" }).dig("content", 0, "text")).to eq(described_class::INPUT_ERROR)
    expect(update({ id:, version: }).fetch("isError")).to be true
    expect(update({ id:, version:, followup_at: "2027-04-08T15:00:00" }).dig("content", 0, "text"))
      .to eq(described_class::INPUT_ERROR)
    expect(worker_factory).not_to have_received(:call)
  end

  it "生の例外を含めず、開始を確認するとき同じ操作 ID と内容を案内する" do
    allow(worker).to receive(:start).with(**details).and_raise("dummy-secret")
    result = start
    expect(result.fetch("isError")).to be true
    expect(result.dig("content", 0, "text")).to include("同じ operation_id と同じ内容")
    expect(result.to_json).not_to include("dummy-secret")
  end

  describe "実ワーカーに対する開始と期限更新" do
    let(:workflow) { instance_double(SlackSchedulingWorkflow) }
    let(:account) { "slack:T123:UBOT" }
    let(:state) { snapshot.except("title").merge("account" => account) }
    let(:worker) { SlackSchedulingWorker.new(workflow:, directory: File.join(@directory, "state")) }

    around do |example|
      Dir.mktmpdir("sukesan-slack-mcp") do |dir|
        @directory = dir
        example.run
      end
    end

    before do
      allow(Time).to receive(:now).and_return(Time.iso8601("2027-04-08T00:00:00Z"))
      allow(workflow).to receive(:start).with(**details).and_yield(account, "a" * 64).and_return(state)
      allow(workflow).to receive(:followup_cases) do |&candidates|
        ids = candidates.call(account)
        ids.include?(id) ? [snapshot.merge("account" => account, "status" => "started")] : []
      end
    end

    it "開始時の null と省略は同じ内容として受け付ける" do
      receipt = start(details.merge(followup_at: nil)).fetch("structuredContent")
      expect(start.fetch("structuredContent")).to eq(receipt)
      expect(lookup.fetch("structuredContent")).to include("followup_at" => nil)
      expect(workflow).to have_received(:start).once
    end

    it "過去の初回期限には固定文を返すが、同じ開始の再試行では期限を再検証しない" do
      error = start(details.merge(followup_at: "2027-04-07T06:00:00Z"))
      expect(error.fetch("isError")).to be true
      expect(error.dig("content", 0, "text")).to eq("期限は未来の日時を指定してください。")
      expect(workflow).not_to have_received(:start)

      receipt = start(details.merge(followup_at: deadline)).fetch("structuredContent")
      allow(Time).to receive(:now).and_return(Time.iso8601("2027-04-08T06:01:00Z"))
      expect(start(details.merge(followup_at: "2027-04-08T06:00:00Z")).fetch("structuredContent")).to eq(receipt)
      expect(workflow).to have_received(:start).once
    end

    it "過去の新しい期限には固定文を返すが、直近の更新の再試行では期限を再検証しない" do
      start
      input = { id:, version: lookup.fetch("structuredContent").fetch("version"), followup_at: deadline }
      updated = update(input).fetch("structuredContent")
      allow(Time).to receive(:now).and_return(Time.iso8601("2027-04-08T06:01:00Z"))
      expect(update(input).fetch("structuredContent")).to eq(updated)

      error = update(input.merge(version: updated.fetch("version")))
      expect(error.fetch("isError")).to be true
      expect(error.dig("content", 0, "text")).to eq("期限は未来の日時を指定してください。")
    end
  end

  describe "実ワーカーに対する確定後の案件照会" do
    let(:workflow) { instance_double(SlackSchedulingWorkflow) }
    let(:worker) { SlackSchedulingWorker.new(workflow:, directory: @directory) }
    let(:account) { "slack:T123:UBOT" }
    let(:thread) { "1806950000.100001" }
    let(:slot) { { "starts_at" => "2027-04-10T05:00:00Z", "ends_at" => "2027-04-10T05:30:00Z" } }
    let(:change) { { "status" => "ready", "kind" => "cancel", "original" => slot } }
    let(:state) do
      snapshot.except("title").merge(
        "status" => "completed", "account" => account, "thread_ts" => thread,
        "booking_change" => { "status" => "cancellation_requested" }, "booking_change_operation" => change
      )
    end
    let(:record) do
      snapshot.merge("status" => "completed", "account" => account, "thread_id" => thread)
    end

    around do |example|
      Dir.mktmpdir("sukesan-slack-mcp") do |dir|
        @directory = File.join(dir, "state")
        example.run
      end
    end

    def save_case(state)
      worker
      File.write(File.join(@directory, "#{id}.json"), JSON.generate(state), perm: 0o600)
    end

    def allow_case(record)
      allow(workflow).to receive(:followup_cases) do |&candidates|
        candidates.call(account).include?(id) ? [record] : []
      end
    end

    it "同じスレッドで双方が完了していると、予約変更の希望・元日時・操作状態を返す" do
      save_case(state)
      allow_case(record)

      expect(lookup.fetch("structuredContent")).to include(
        "booking_change_status" => "cancellation_requested", "booking_change" => change
      )
    end

    it "スレッドが不一致か未記録、またはどちらかが未完了なら認可された基本情報だけを返す" do
      mismatches = [[state, record.merge("thread_id" => "1806950030.100001")],
                    [state, record.merge("status" => "closed")],
                    [state.merge("status" => "active"), record],
                    [state.except("thread_ts"), record.except("thread_id")]]
      mismatches.each do |local, authoritative|
        save_case(local)
        allow_case(authoritative)

        expect(lookup.fetch("structuredContent")).to eq(snapshot.merge("status" => local.fetch("status")))
      end
    end
  end

  describe "確定連絡への変更・取消希望の照会" do
    it "案件 ID と定義された照会状態を返す" do
      %w[none reschedule_requested cancellation_requested needs_clarification].each do |status|
        projected = { "id" => id, "request_status" => status }
        internal = projected.merge("text" => "private-message", "confirmation_message_id" => "123.123456",
                                   "event_id" => "secret")
        expect(worker).to receive(:booking_change_request).with(id:).and_return(internal)

        result = change_request
        expect(result.fetch("structuredContent")).to eq(projected)
        expect(JSON.parse(result.dig("content", 0, "text"))).to eq(projected)
        expect(result.to_json).not_to include("private-message", "123.123456", "secret")
      end
    end

    it "空の入力、正規形式でない案件 ID、追加の引数を設定の読み込み前に拒否する" do
      allow(worker_factory).to receive(:call).and_raise("構成を読まないはずです")

      expect(change_request({}).fetch("isError")).to be true
      [{ id: 12 }, { id: "#{id}\nprivate-id" }, { id:, message_id: "private-id" }].each do |invalid|
        result = change_request(invalid)
        expect(result.fetch("isError")).to be true
        expect(result.dig("content", 0, "text")).to eq(described_class::INPUT_ERROR)
        expect(result.to_json).not_to include("private-id")
      end
      expect(worker_factory).not_to have_received(:call)
    end

    it "別案件や定義外の結果を返さない" do
      wrong_id = "conversation_#{'c' * 64}"
      invalid = [{ "id" => wrong_id, "request_status" => "reschedule_requested" },
                 { "id" => id, "request_status" => "dummy-secret" }, { "id" => id }, nil]
      allow(worker).to receive(:booking_change_request).with(id:).and_return(*invalid)

      invalid.length.times do
        result = change_request
        expect(result.fetch("isError")).to be true
        expect(result.dig("content", 0, "text")).to eq(described_class::CHANGE_UNCONFIRMED)
        expect(result).not_to have_key("structuredContent")
        expect(result.to_json).not_to include(wrong_id, "dummy-secret")
      end
    end

    it "照会中に生じた例外の内容を返さない" do
      allow(worker).to receive(:booking_change_request).with(id:).and_raise("dummy-secret")
      result = change_request
      expect(result.fetch("isError")).to be true
      expect(result.dig("content", 0, "text")).to eq(described_class::CHANGE_UNCONFIRMED)
      expect(result.to_json).not_to include("dummy-secret")
    end

    it "Slack へのアクセスを拒否されたときは固定の案内を返す" do
      error = SlackSchedulingClient::AccessDenied.new("private-reason")
      allow(worker).to receive(:booking_change_request).with(id:).and_raise(error)
      result = change_request
      expect(result.fetch("isError")).to be true
      expect(result.dig("content", 0, "text")).to eq(SlackSchedulingClient::ACCESS_DENIED)
    end
  end

  describe "stdio での tools/list" do
    let(:script) { File.expand_path("../bin/sukesan-mcp", __dir__) }
    let(:guard) { File.expand_path("support/protected_file_guard.rb", __dir__) }

    def stdio_tools(slack:, conversations:)
      Dir.mktmpdir("sukesan-slack-mcp") do |dir|
        key_file = File.join(dir, "scheduling-key")
        File.open(key_file, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |file| file.puts("f" * 64) }
        env = {
          "SUKESAN_MCP_KEY_FILE" => key_file, "SUKESAN_MCP_SLACK" => slack,
          "SUKESAN_MCP_CONVERSATIONS" => conversations, "SUKESAN_SLACK_BOT_TOKEN_FILE" => nil, "RUBYOPT" => nil
        }
        list_stdio_tools(env, dir)
      end
    end

    def list_stdio_tools(env, dir)
      stdout = run_stdio(env, dir, stdio_input)
      result = JSON.parse(stdout.lines.fetch(1))
      expect(result.fetch("id")).to eq(2)
      result.fetch("result").fetch("tools")
    end

    def run_stdio(env, dir, input)
      stdout, stderr, status = Timeout.timeout(15) do
        Open3.capture3(env, RbConfig.ruby, "-r", guard, script, stdin_data: input, chdir: dir)
      end
      expect(status).to be_success
      expect(stderr).to be_empty
      stdout
    end

    def stdio_input
      initialize_request = request("initialize", params: {
                                     protocolVersion: "2025-11-25", capabilities: {},
                                     clientInfo: { name: "test", version: "1" }
                                   })
      initialized = JSON.generate(jsonrpc: "2.0", method: "notifications/initialized")
      [initialize_request, initialized, request("tools/list", id: 2), ""].join("\n")
    end

    it "Slack 設定がなくても、オプトインしたときに Slack ツールを一覧に加える" do
      tools = stdio_tools(slack: "1", conversations: nil)
      expect(tools.map { |tool| tool.fetch("name") }).to eq(
        %w[search_availability book_schedule start_slack_scheduling get_slack_scheduling_status
           list_slack_scheduling_waits set_slack_scheduling_followup get_slack_booking_change_request]
      )
      _, _, _, status, list, followup, change = tools
      expect(status.dig("annotations", "readOnlyHint")).to be true
      expect(status.dig("outputSchema", "properties"))
        .to include("followup_at", "booking_change_status", "booking_change")
      expect(list.dig("annotations", "readOnlyHint")).to be true
      expect(followup.dig("annotations", "readOnlyHint")).to be false
      expect(followup.dig("inputSchema", "required")).to contain_exactly("id", "version", "followup_at")
      annotations = { "readOnlyHint" => true, "destructiveHint" => false, "openWorldHint" => true }
      expect(change.fetch("annotations")).to include(annotations)
      expect(change.fetch("inputSchema")).to include("required" => ["id"], "additionalProperties" => false)
      output = change.fetch("outputSchema")
      expect(output).to include("required" => %w[id request_status], "additionalProperties" => false)
      expect(output.dig("properties", "request_status", "enum")).to eq(
        %w[none reschedule_requested cancellation_requested needs_clarification]
      )
    end

    it "Slack のオプトインがなければ既存ツールの一覧を維持する" do
      tools = stdio_tools(slack: nil, conversations: nil)
      expect(tools.map { |tool| tool.fetch("name") }).to eq(%w[search_availability book_schedule])
    end

    it "汎用の会話ツールのオプトインと Slack のオプトインを両方使える" do
      tools = stdio_tools(slack: "1", conversations: "1")
      expect(tools.map { |tool| tool.fetch("name") }).to eq(
        %w[search_availability book_schedule start_scheduling_conversation get_scheduling_conversation
           advance_scheduling_conversation start_slack_scheduling get_slack_scheduling_status
           list_slack_scheduling_waits set_slack_scheduling_followup get_slack_booking_change_request]
      )
    end
  end
end
