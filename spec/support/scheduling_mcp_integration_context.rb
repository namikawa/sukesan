# frozen_string_literal: true

require "json"
require "open3"
require "puma"
require "timeout"
require "tmpdir"

RSpec.shared_context "日程調整 MCP の stdio 結合" do
  def enable_booking_and_issue_key
    login_admin!
    post "/settings/scheduling_policy", authenticity_token: csrf_token, auto_confirm: "1", allow_attendees: "1",
                                        protect_lunch: "1", durations: "30", leave_terms: ""
    expect(last_response).to be_redirect
    post "/settings/scheduling_api_keys", authenticity_token: csrf_token, label: "stdio 結合テスト"
    follow_redirect!
    key = last_response.body[/id="new-scheduling-api-key">([a-f0-9]{64})</, 1]
    expect(key).not_to be_nil
    key
  end

  def with_http_server
    rack_env = ENV.fetch("RACK_ENV", nil)
    reverse_lookup = BasicSocket.do_not_reverse_lookup
    server = Puma::Server.new(app, Puma::Events.new, force_shutdown_after: 5)
    listener = server.add_tcp_listener("127.0.0.1", 0)
    server.run
    yield server.connected_ports.first
  ensure
    server&.stop(true)
    listener&.close unless listener&.closed?
    ENV["RACK_ENV"] = rack_env
    BasicSocket.do_not_reverse_lookup = reverse_lookup
  end

  def with_mcp(port, key, conversations: false, &)
    Dir.mktmpdir("sukesan-mcp-integration-") do |dir|
      key_file = File.join(dir, "scheduling-key")
      File.open(key_file, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |file| file.puts(key) }
      run_mcp(port, key_file, dir, conversations:, &)
    end
  end

  def run_mcp(port, key_file, dir, conversations:)
    script = File.expand_path("../../bin/sukesan-mcp", __dir__)
    guard = File.expand_path("../support/protected_file_guard.rb", __dir__)
    env = { "SUKESAN_MCP_KEY_FILE" => key_file, "SUKESAN_MCP_API_SCHEME" => "http",
            "SUKESAN_MCP_API_PORT" => port.to_s, "SUKESAN_MCP_READ_TIMEOUT" => "5", "RUBYOPT" => nil,
            "SUKESAN_MCP_CONVERSATIONS" => conversations ? "1" : nil }
    Open3.popen3(env, RbConfig.ruby, "-r", guard, script, chdir: dir) do |stdin, stdout, stderr, child|
      stdout.set_encoding("UTF-8")
      initialize_mcp(stdin, stdout)
      yield stdin, stdout
      verify_shutdown(stdin, stderr, child)
    ensure
      stdin.close unless stdin.closed?
      stop_child(child)
    end
  end

  def verify_shutdown(stdin, stderr, child)
    stdin.close
    expect(child.join(5)&.value).to be_success
    expect(stderr.read).to be_empty
  end

  def stop_child(child)
    return if child.join(5)

    Process.kill("KILL", child.pid)
  rescue Errno::ESRCH
    # 終了待ちの直後に子プロセスが自ら終了した。
  ensure
    child.join
  end

  def initialize_mcp(stdin, stdout)
    params = { protocolVersion: "2025-11-25", capabilities: {}, clientInfo: { name: "integration-spec", version: "1" } }
    expect(rpc(stdin, stdout, 1, "initialize", params).dig("serverInfo", "name")).to eq("sukesan")
    stdin.puts(JSON.generate(jsonrpc: "2.0", method: "notifications/initialized"))
  end

  def call_tool(stdin, stdout, id, name, arguments)
    response = rpc(stdin, stdout, id, "tools/call", { name:, arguments: })
    expect(response["isError"]).not_to be(true), response.dig("content", 0, "text")
    response.fetch("structuredContent")
  end

  def rpc(stdin, stdout, id, method, params = {})
    stdin.puts(JSON.generate(jsonrpc: "2.0", id:, method:, params:))
    response = JSON.parse(Timeout.timeout(15) { stdout.readline })
    expect(response.fetch("id")).to eq(id)
    response.fetch("result")
  end
end
