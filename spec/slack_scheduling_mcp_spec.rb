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
  let(:details) do
    {
      operation_id: "slack-design-1", peer: "U12345", requester_name: "依頼者", title: "設計相談", duration_minutes: 30,
      start_date: "2027-04-05", end_date: "2027-04-09"
    }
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

  it "開始と同じ内容での再試行をワーカーに渡し、案件 ID と状態を返す" do
    receipt = { "id" => id, "status" => "active", "token" => "dummy-secret", "peer" => details[:peer] }
    expect(worker).to receive(:start).with(**details).twice.and_return(receipt)

    2.times do
      result = start
      expect(result.fetch("structuredContent")).to eq(receipt.slice("id", "status"))
      expect(result.to_json).not_to include("dummy-secret", "U12345", "設計相談")
    end
  end

  it "同じ案件 ID の進行状況と定義された通知だけを返す" do
    state = { "id" => id, "status" => "needs_attention", "notice" => "delivery_unconfirmed" }
    internal = state.merge("channel" => "D12345", "delivery" => { "message_id" => "123.123456" })
    expect(worker).to receive(:status).with(id:).twice.and_return(internal, internal.merge("notice" => "dummy-secret"))

    first = lookup
    second = lookup
    expect(first.fetch("structuredContent")).to eq(state)
    expect(second.fetch("structuredContent")).to eq(state.except("notice"))
    expect([first, second].to_json).not_to include("D12345", "123.123456", "dummy-secret")
  end

  it "所有者の承認が必要な候補の開始・終了日時と管理画面の相対パスを照会できる" do
    slot = { "starts_at" => "2027-04-10T05:00:00Z", "ends_at" => "2027-04-10T05:30:00Z" }
    approval = slot.merge("path" => "/admin/scheduling/conversations/#{id}/approval")
    pending = { "id" => id, "status" => "active", "notice" => "owner_approval_required" }
    expect(worker).to receive(:status).with(id:).and_return(
      pending.merge("approval" => approval.merge("reply_message_id" => "private-123"))
    )
    expect(worker).to receive(:start).with(**details).and_return(pending.merge("approval" => slot))

    expect(lookup.fetch("structuredContent")).to eq(pending.merge("approval" => approval))
    expect(start.fetch("structuredContent")).to eq(pending)
  end

  it "Slack の認証・権限不足で開始できない場合に確認先を知らせる" do
    allow(worker).to receive(:start).with(**details).and_raise(SlackSchedulingClient::AccessDenied.new("invalid_auth"))
    response = start
    expect(response.fetch("isError")).to be true
    expect(response.dig("content", 0, "text")).to eq(SlackSchedulingClient::ACCESS_DENIED)
  end

  it "確定の権限不足と、過去の検索・合意を確認できない理由を返す" do
    %w[booking_not_delegated booking_reply_unverified reply_edit_unverified request_unverifiable].each do |notice|
      state = { "id" => id, "status" => "needs_attention", "notice" => notice }
      expect(worker).to receive(:status).with(id:).and_return(state)

      expect(lookup.fetch("structuredContent")).to eq(state)
    end
  end

  it "別の案件 ID や壊れた状態を成功として返さない" do
    wrong_id = "conversation_#{'c' * 64}"
    expect(worker).to receive(:status).with(id:).twice.and_return(
      { "id" => wrong_id, "status" => "active" }, { "id" => id, "status" => "internal-state" }
    )
    2.times do
      result = lookup
      expect(result.fetch("isError")).to be true
      expect(result).not_to have_key("structuredContent")
      expect(result.to_json).not_to include(wrong_id, "internal-state")
    end
  end

  it "送信設定を読む前に入力を検証する" do
    allow(worker_factory).to receive(:call).and_raise("構成を読まないはずです")
    invalid = [
      { peer: "@handle" }, { operation_id: "改行\n操作" }, { title: " " }, { title: "改行\n件名" },
      { duration_minutes: 20 }, { duration_minutes: 30.0 }, { end_date: "2027-04-04" },
      { start_date: "2027-02-30" }, { another_field: "dummy-secret" }
    ]
    invalid.each do |change|
      result = start(details.merge(change))
      expect(result.fetch("isError")).to be true
      expect(result.dig("content", 0, "text")).to eq(described_class::INPUT_ERROR)
      expect(result.to_json).not_to include("dummy-secret")
    end
    expect(lookup({ id: "#{id}/actions" }).dig("content", 0, "text")).to eq(described_class::INPUT_ERROR)
    expect(worker_factory).not_to have_received(:call)
  end

  it "生の例外を含めず、開始を確認するとき同じ操作 ID と内容を案内する" do
    allow(worker).to receive(:start).with(**details).and_raise("dummy-secret")
    result = start
    expect(result.fetch("isError")).to be true
    expect(result.dig("content", 0, "text")).to include("同じ operation_id と同じ内容")
    expect(result.to_json).not_to include("dummy-secret")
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
        %w[search_availability book_schedule start_slack_scheduling get_slack_scheduling_status]
      )
      expect(tools.last.dig("annotations", "readOnlyHint")).to be true
    end

    it "Slack のオプトインがなければ既存ツールの一覧を維持する" do
      tools = stdio_tools(slack: nil, conversations: nil)
      expect(tools.map { |tool| tool.fetch("name") }).to eq(%w[search_availability book_schedule])
    end

    it "汎用の会話ツールのオプトインと Slack のオプトインを両方使える" do
      tools = stdio_tools(slack: "1", conversations: "1")
      expect(tools.map { |tool| tool.fetch("name") }).to eq(
        %w[search_availability book_schedule start_scheduling_conversation get_scheduling_conversation
           advance_scheduling_conversation start_slack_scheduling get_slack_scheduling_status]
      )
    end
  end
end
