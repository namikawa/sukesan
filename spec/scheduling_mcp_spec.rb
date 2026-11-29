# frozen_string_literal: true

require "io/wait"
require "json"
require "open3"
require "openssl"
require "socket"
require "timeout"
require "tmpdir"

RSpec.describe "SUKESAN MCP stdio" do
  let(:script) { File.expand_path("../bin/sukesan-mcp", __dir__) }
  let(:guard) { File.expand_path("support/protected_file_guard.rb", __dir__) }
  let(:key) { "d" * 64 }
  let(:title) { "カレンダーの予定の件名" }
  let(:query) { { start_date: "2026-12-01", end_date: "2026-12-31", duration_minutes: 30 } }
  let(:result) do
    {
      "request_id" => "availability_de305d54-75b4-431b-adb2-eb6b9e546014",
      "query_only" => true,
      "reason" => "booking_unavailable",
      "duration_minutes" => 30,
      "slots" => [{ "starts_at" => "2026-12-01T09:00:00+09:00", "ends_at" => "2026-12-01T09:30:00+09:00",
                    "priority" => 1 }],
      "unsearched_period" => { "start_date" => "2026-12-08", "end_date" => "2026-12-31" }
    }
  end

  around do |example|
    Dir.mktmpdir("sukesan-mcp") do |dir|
      @workdir = dir
      @key_file = File.join(dir, "scheduling-key")
      File.open(@key_file, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |file| file.puts(key) }
      TCPServer.open("127.0.0.1", 0) do |api|
        @api = api
        example.run
      end
    end
  end

  it "別の作業ディレクトリから起動し、stdio 経由の空き検索結果から予定名やキーを除く" do
    api_result = result.merge("title" => title, "credentials" => key)
    api_result["slots"] = result["slots"].map { |slot| slot.merge("title" => title) }
    api_result["unsearched_period"] = result["unsearched_period"].merge("title" => title)

    with_api_response(api_result) do |request|
      with_mcp do |stdin, stdout|
        tools = rpc(stdin, stdout, 2, "tools/list").fetch("tools")
        expect(tools.map { |tool| tool["name"] }).to eq(["search_availability"])
        expect(tools.first.dig("annotations", "readOnlyHint")).to be true
        expect(tools.first.dig("inputSchema", "required")).to eq(%w[start_date end_date duration_minutes])

        response = call_search(stdin, stdout, query)
        expect(response.fetch("structuredContent")).to eq(result)
        expect(response.dig("content", 0, "text")).to eq(JSON.generate(result))
      end

      request_line, headers = request.value
      expect(request_line).to eq("GET /api/v1/scheduling/availability?" \
                                 "start_date=2026-12-01&end_date=2026-12-31&duration_minutes=30 HTTP/1.1\r\n")
      expect(headers).to include("Authorization: Bearer #{key}\r\n")
    end
  end

  it "検索済みの期間に空きがない場合は空の配列を返す" do
    empty_result = result.merge("slots" => [], "unsearched_period" => nil)
    with_api_response(empty_result) do
      with_mcp do |stdin, stdout|
        expect(call_search(stdin, stdout, query).fetch("structuredContent")).to eq(empty_result)
      end
    end
  end

  it "信頼済みの IP アドレス証明書で HTTPS 接続する" do
    ssl_server, env = tls_api("127.0.0.1")
    with_api_response(result, server: ssl_server) do
      with_mcp(env) do |stdin, stdout|
        expect(call_search(stdin, stdout, query).fetch("structuredContent")).to eq(result)
      end
    end
  end

  it "証明書の IP アドレスが一致しない接続を拒否する" do
    ssl_server, env = tls_api("127.0.0.2")
    with_api_response(result, server: ssl_server) do |request|
      with_mcp(env) do |stdin, stdout|
        expect(call_search(stdin, stdout, query).fetch("isError")).to be true
      end
      expect(request.value).to be_nil
    end
  end

  it "不正な日付、所要時間、追加の引数を API へ送らない" do
    with_mcp do |stdin, stdout|
      [
        query.merge(start_date: "2026-02-30"),
        query.merge(end_date: "2026-11-30"),
        query.merge(duration_minutes: 30.0),
        query.merge(duration_minutes: 1),
        query.merge(host: "example.test")
      ].each_with_index do |arguments, index|
        expect(call_search(stdin, stdout, arguments, id: index + 2).fetch("isError")).to be true
      end
    end
    expect(@api.wait_readable(0)).to be_nil
  end

  it "リダイレクト先へキーを再送しない" do
    redirect_target = "http://127.0.0.1:#{@api.addr[1]}/alternate"
    with_api_response({ error: key }, status: "302 Found", extra_headers: ["Location: #{redirect_target}"]) do
      with_mcp do |stdin, stdout|
        response = call_search(stdin, stdout, query)
        expect(response.fetch("isError")).to be true
        expect(response.dig("content", 0, "text")).to include("リダイレクト")
        expect(response.to_json).not_to include(key, redirect_target)
      end
    end
    expect(@api.wait_readable(0)).to be_nil
  end

  {
    401 => "日程調整専用キーを認証できませんでした。",
    404 => "日程調整の空き検索 API を利用できません。",
    429 => "空き検索の回数制限に達しました。",
    502 => "Google カレンダーから予定を取得できませんでした。",
    503 => "Google カレンダーとの連携を利用できません。",
    500 => "SUKESAN API で空き時間を確認できませんでした。"
  }.each do |code, message|
    it "API の HTTP #{code} を固定メッセージで伝える" do
      with_api_response({ error: { message: "#{title} #{key}" } }, status: "#{code} #{key}") do
        with_mcp do |stdin, stdout|
          response = call_search(stdin, stdout, query)
          expect(response.fetch("isError")).to be true
          expect(response.dig("content", 0, "text")).to start_with(message)
          expect(response.to_json).not_to include(title, key)
        end
      end
    end
  end

  it "読み取りタイムアウト以内に到着した空き検索結果を返す" do
    with_api_response(result, delay: 0.1) do
      with_mcp("SUKESAN_MCP_READ_TIMEOUT" => "1") do |stdin, stdout|
        expect(call_search(stdin, stdout, query).fetch("structuredContent")).to eq(result)
      end
    end
  end

  it "読み取りタイムアウトを固定メッセージで伝える" do
    with_api_response(result, delay: 2) do
      with_mcp("SUKESAN_MCP_READ_TIMEOUT" => "1") do |stdin, stdout|
        response = call_search(stdin, stdout, query)
        expect(response.fetch("isError")).to be true
        expect(response.dig("content", 0, "text")).to eq("ローカルの SUKESAN API の応答待ちがタイムアウトしました。")
      end
    end
  end

  it "接続失敗を読み取りタイムアウトと区別して伝える" do
    Socket.open(:INET, :STREAM) do |socket|
      socket.bind(Socket.sockaddr_in(0, "127.0.0.1"))
      with_mcp("SUKESAN_MCP_API_PORT" => socket.local_address.ip_port.to_s) do |stdin, stdout|
        response = call_search(stdin, stdout, query)
        expect(response.fetch("isError")).to be true
        expect(response.dig("content", 0, "text")).to eq("ローカルの SUKESAN API に接続できませんでした。")
      end
    end
  end

  it "日時の項目に任意の文字列が入っていた場合は結果を返さない" do
    invalid_result = result.merge("slots" => [result["slots"].first.merge("starts_at" => title)])
    with_api_response(invalid_result) do
      with_mcp do |stdin, stdout|
        response = call_search(stdin, stdout, query)
        expect(response.fetch("isError")).to be true
        expect(response.to_json).not_to include(title)
      end
    end
  end

  it "実行ユーザー以外に読めるキーファイルで起動を拒否する" do
    File.chmod(0o644, @key_file)
    stdout, stderr, status = Open3.capture3(mcp_env, RbConfig.ruby, "-r", guard, script, chdir: @workdir)

    expect(status).not_to be_success
    expect(stdout).to be_empty
    expect(stderr.force_encoding("UTF-8")).to include("権限を 600")
    expect(stderr).not_to include(key)
    expect(@api.wait_readable(0)).to be_nil
  end

  ["", "0", "-1", "1.5", " 1", "3601", "invalid"].each do |value|
    it "読み取りタイムアウトの無効な指定 #{value.inspect} で起動を拒否する" do
      env = mcp_env.merge("SUKESAN_MCP_READ_TIMEOUT" => value)
      stdout, stderr, status = Open3.capture3(env, RbConfig.ruby, "-r", guard, script, chdir: @workdir)

      expect(status).not_to be_success
      expect(stdout).to be_empty
      expect(stderr.force_encoding("UTF-8"))
        .to eq("SUKESAN_MCP_READ_TIMEOUT に 1〜3600 の整数（秒）を指定してください。\n")
    end
  end

  def mcp_env
    proxy = "http://127.0.0.1:#{@api.addr[1]}"
    {
      "SUKESAN_MCP_KEY_FILE" => @key_file,
      "SUKESAN_MCP_API_SCHEME" => "http",
      "SUKESAN_MCP_API_PORT" => @api.addr[1].to_s,
      "SUKESAN_MCP_READ_TIMEOUT" => nil,
      "http_proxy" => proxy,
      "https_proxy" => proxy,
      "no_proxy" => "",
      "BUNDLE_GEMFILE" => File.join(@workdir, "Gemfile"),
      "BUNDLER_SETUP" => nil,
      "RUBYOPT" => nil,
      "LC_ALL" => "C"
    }
  end

  def with_mcp(env = {})
    command = [RbConfig.ruby, "-r", guard, script]
    Open3.popen3(mcp_env.merge(env), *command, chdir: @workdir) do |stdin, stdout, stderr, process|
      stdout.set_encoding("UTF-8")
      initialize_mcp(stdin, stdout)
      yield stdin, stdout
      verify_shutdown(stdin, stdout, stderr, process)
    end
  end

  def initialize_mcp(stdin, stdout)
    info = rpc(stdin, stdout, 1, "initialize",
               { protocolVersion: "2025-11-25", capabilities: {}, clientInfo: { name: "spec", version: "1" } })
    expect(info.dig("serverInfo", "name")).to eq("sukesan")
    stdin.puts(JSON.generate(jsonrpc: "2.0", method: "notifications/initialized"))
  end

  def verify_shutdown(stdin, stdout, stderr, process)
    stdin.close
    Timeout.timeout(15) do
      expect(stdout.read).to be_empty
      expect(stderr.read).to be_empty
      expect(process.value).to be_success
    end
  end

  def call_search(stdin, stdout, arguments, id: 3)
    rpc(stdin, stdout, id, "tools/call", { name: "search_availability", arguments: })
  end

  def rpc(stdin, stdout, id, method, params = {})
    stdin.puts(JSON.generate(jsonrpc: "2.0", method:, id:, params:))
    line = Timeout.timeout(15) { stdout.gets }
    expect(line).not_to be_nil
    response = JSON.parse(line)
    expect(response.fetch("id")).to eq(id)
    response.fetch("result")
  end

  def with_api_response(result, status: "200 OK", extra_headers: [], server: @api, delay: 0)
    body = JSON.generate(result)
    request = Thread.new do
      connection = server.accept
      request_line = connection.gets
      next unless request_line

      headers = []
      while (line = connection.gets) && line != "\r\n"
        headers << line
      end
      sleep(delay)
      connection.write(["HTTP/1.1 #{status}", "Content-Type: application/json", "Content-Length: #{body.bytesize}",
                        "Connection: close", *extra_headers, "", body].join("\r\n"))
      [request_line, headers]
    rescue OpenSSL::SSL::SSLError
      nil
    ensure
      connection&.close
    end

    yield request
  ensure
    request&.kill
    request&.join
  end

  def tls_api(ip)
    key = OpenSSL::PKey::RSA.new(2048)
    certificate = loopback_certificate(key.public_key)
    factory = OpenSSL::X509::ExtensionFactory.new
    certificate.add_extension(factory.create_extension("subjectAltName", "IP:#{ip}"))
    certificate.sign(key, "SHA256")
    cert_file = File.join(@workdir, "test-certificate.pem")
    File.write(cert_file, certificate.to_pem)
    context = OpenSSL::SSL::SSLContext.new
    context.cert = certificate
    context.key = key

    [OpenSSL::SSL::SSLServer.new(@api, context), { "SUKESAN_MCP_API_SCHEME" => "https", "SSL_CERT_FILE" => cert_file }]
  end

  def loopback_certificate(public_key)
    OpenSSL::X509::Certificate.new.tap do |certificate|
      certificate.version = 2
      certificate.serial = 1
      certificate.subject = certificate.issuer = OpenSSL::X509::Name.parse("/CN=test-sukesan")
      certificate.public_key = public_key
      certificate.not_before = Time.now - 60
      certificate.not_after = Time.now + 60
    end
  end
end
