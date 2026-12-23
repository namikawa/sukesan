# frozen_string_literal: true

require "io/wait"
require "json"
require "open3"
require "openssl"
require "socket"
require "timeout"
require "tmpdir"
require "scheduling_availability_client"

RSpec.describe "SUKESAN MCP stdio" do
  let(:script) { File.expand_path("../bin/sukesan-mcp", __dir__) }
  let(:guard) { File.expand_path("support/protected_file_guard.rb", __dir__) }
  let(:key) { @key }
  let(:title) { "カレンダーの予定の件名" }
  let(:query) { { start_date: "2026-12-01", end_date: "2026-12-31", duration_minutes: 30 } }
  let(:request_id) { "availability_de305d54-75b4-431b-adb2-eb6b9e546014" }
  let(:starts_at) { "2026-12-01T09:00:00+09:00" }
  let(:ends_at) { "2026-12-01T09:30:00+09:00" }
  let(:booking) { { request_id:, requester_name: "依頼者", title:, selected_starts: [starts_at] } }
  let(:confirmed) do
    { "request_id" => request_id, "status" => "confirmed", "booking_id" => "~a1b2c3d4",
      "starts_at" => starts_at, "ends_at" => ends_at }
  end
  let(:cancelled) { confirmed.merge("status" => "cancelled", "google_deleted" => false) }
  let(:result) do
    {
      "request_id" => request_id,
      "query_only" => true,
      "reason" => "booking_unavailable",
      "duration_minutes" => 30,
      "slots" => [{ "starts_at" => starts_at, "ends_at" => ends_at, "priority" => 1 }],
      "unsearched_period" => { "start_date" => "2026-12-08", "end_date" => "2026-12-31" }
    }
  end

  before(:context) do
    @idle_mcps = {}
    @key = "d" * 64
    @workdir = Dir.mktmpdir("sukesan-mcp")
    @key_file = File.join(@workdir, "scheduling-key")
    File.open(@key_file, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |file| file.puts(@key) }
    @api = TCPServer.open("127.0.0.1", 0)
  end

  # 失敗したテストが残した接続を、次のテストの要求と取り違えないように捨てる。
  before { @api.accept.close while @api.wait_readable(0) }

  after(:context) do
    @idle_mcps.each_value { |mcp| verify_shutdown(*mcp) }
  ensure
    @idle_mcps.each_value { |mcp| stop_mcp(*mcp) }
    @api&.close
    FileUtils.remove_entry(@workdir)
  end

  it "別の作業ディレクトリから起動し、stdio 経由の空き検索結果から予定名やキーを除く" do
    api_result = result.merge("title" => title, "credentials" => key)
    api_result["slots"] = result["slots"].map { |slot| slot.merge("title" => title) }
    api_result["unsearched_period"] = result["unsearched_period"].merge("title" => title)

    with_api_response(api_result) do |request|
      with_mcp do |stdin, stdout|
        tools = rpc(stdin, stdout, 2, "tools/list").fetch("tools")
        expect(tools.map { |tool| tool["name"] }).to eq(%w[search_availability book_schedule])
        expect(tools.first.dig("annotations", "readOnlyHint")).to be true
        expect(tools.last.dig("annotations", "readOnlyHint")).to be false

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

  it "自動確定可能な空き検索の応答を返す" do
    bookable = result.merge("query_only" => false, "reason" => nil)
    with_api_response(bookable) do
      with_mcp do |stdin, stdout|
        expect(call_search(stdin, stdout, query).fetch("structuredContent")).to eq(bookable)
      end
    end
  end

  context "会話ツールを有効にした場合" do
    let(:conversation_id) { "conversation_#{'a' * 64}" }
    let(:conversation_path) { "/api/v1/scheduling/conversations" }
    let(:contact) { { account: "mail:owner@example.test", peer: "other@example.test" } }
    let(:initial) { contact.merge(requester_name: "依頼者", title: "相談", duration_minutes: 30) }
    let(:snapshot) do
      initial.transform_keys(&:to_s).merge("id" => conversation_id, "status" => "started", "version" => 1)
    end
    let(:awaiting_reply) do
      offer = { "message_id" => "proposal", "request_id" => request_id, "expires_at" => starts_at,
                "slots" => [{ "starts_at" => starts_at, "ends_at" => ends_at }] }
      snapshot.merge("status" => "awaiting_reply", "version" => 4, "thread_id" => "thread", "offer" => offer)
    end

    it "開始・ID照会・着信からの解決・進行を、同じローカル API と専用キーで実行する" do
      with_mcp("SUKESAN_MCP_CONVERSATIONS" => "1") do |stdin, stdout|
        tools = rpc(stdin, stdout, 2, "tools/list").fetch("tools")
        expect(tools.map { |tool| tool["name"] }).to eq(
          %w[search_availability book_schedule start_scheduling_conversation get_scheduling_conversation
             advance_scheduling_conversation]
        )
        cases = conversation_calls
        cases.each_with_index do |(name, arguments, method, path, expected_body, result), index|
          with_api_response(result) do |request|
            response = rpc(stdin, stdout, index + 3, "tools/call", { name:, arguments: })
            expect(response.fetch("structuredContent")).to eq(result)
            request_line, headers, payload = request.value
            expect(request_line).to eq("#{method} #{path} HTTP/1.1\r\n")
            expect(headers).to include("Authorization: Bearer #{key}\r\n")
            expect(payload && JSON.parse(payload, symbolize_names: true)).to eq(expected_body)
          end
        end
      end
    end

    it "HTTPエラーに含まれる内部情報を返さず、送信や予約を再試行しない" do
      with_api_response({ "token" => key }, status: "503 Service Unavailable") do
        with_mcp("SUKESAN_MCP_CONVERSATIONS" => "1") do |stdin, stdout|
          operation = { action: "begin_send", operation_id: "send-first", expected_version: 2 }
          response = rpc(stdin, stdout, 2, "tools/call", {
                           name: "advance_scheduling_conversation", arguments: { id: conversation_id, operation: }
                         })
          expect(response.fetch("isError")).to be(true)
          expect(response.dig("content", 0, "text")).to include("連絡の再送や新規予約を止め")
          expect(response.to_json).not_to include(key)
        end
      end
      expect(@api.wait_readable(0)).to be_nil
    end

    def conversation_calls
      start = initial.merge(operation_id: "start-first")
      lookup = { id: conversation_id }
      existing = "#{conversation_path}/#{conversation_id}"
      target = contact.merge(thread_id: "thread", in_reply_to: "proposal")
      operation = { action: "stop", operation_id: "stop-first", expected_version: 1 }
      closed = snapshot.merge("status" => "closed", "close_reason" => "stopped", "version" => 2, "applied" => true)
      [
        ["start_scheduling_conversation", start, "POST", conversation_path, start, snapshot],
        ["get_scheduling_conversation", lookup, "GET", existing, nil, snapshot],
        ["get_scheduling_conversation", target, "POST", "#{conversation_path}/resolve", target, awaiting_reply],
        ["advance_scheduling_conversation", lookup.merge(operation:), "POST",
         "#{existing}/actions", operation, closed]
      ]
    end
  end

  it "希望時間帯を指定した空き検索は JSON の POST で送る" do
    restricted = query.merge(windows: [{ starts_at:, ends_at: }])
    with_api_response(result) do |request|
      with_mcp do |stdin, stdout|
        response = call_search(stdin, stdout, restricted)
        expect(response.fetch("structuredContent")).to eq(result)
      end

      request_line, headers, payload = request.value
      expect(request_line).to eq("POST /api/v1/scheduling/availability HTTP/1.1\r\n")
      expect(headers).to include("Authorization: Bearer #{key}\r\n", "Content-Type: application/json\r\n")
      expect(JSON.parse(payload, symbolize_names: true)).to eq(restricted)
    end
  end

  it "希望時間帯を受け付けないサーバで、時間帯を省いた検索に切り替えない" do
    restricted = query.merge(windows: [{ starts_at:, ends_at: }])
    with_mcp do |stdin, stdout|
      ["403 Forbidden", "404 Not Found"].each do |status|
        with_api_response({}, status:) do |request|
          response = call_search(stdin, stdout, restricted)
          expect(response.fetch("isError")).to be(true)
          expect(response.dig("content", 0, "text")).to include("SUKESAN の版")
          expect(request.value.first).to start_with("POST ")
          expect(@api.wait_readable(0)).to be_nil
        end
      end
    end
  end

  it "不正な時間帯や結果照会に加えた時間帯を API に送らない" do
    windows = [{ starts_at:, ends_at: }]
    arguments = [
      { request_id:, windows: }, query.merge(request_id:, windows:), { windows: },
      query.merge(windows: []), query.merge(windows: nil), query.merge(windows: windows * 101),
      query.merge(windows: [{ starts_at: ends_at, ends_at: starts_at }]),
      query.merge(windows: [{ starts_at: "2026-12-01T00:00:00Z", ends_at: starts_at }]),
      query.merge(windows: [{ starts_at: "2026-02-30T09:00:00+09:00", ends_at: }])
    ]
    with_mcp do |stdin, stdout|
      arguments.each do |invalid|
        expect(call_search(stdin, stdout, invalid).fetch("isError")).to be(true)
      end
      expect(@api.wait_readable(0)).to be_nil
    end
  end

  it "依頼 ID だけで、同じ専用キーを使って予約の記録を照会する" do
    no_record = { "request_id" => request_id, "status" => "no_record" }
    with_api_response(no_record) do |request|
      with_mcp do |stdin, stdout|
        expect(call_search(stdin, stdout, { request_id: }).fetch("structuredContent")).to eq(no_record)
      end

      request_line, headers, payload = request.value
      expect(request_line).to eq("GET /api/v1/scheduling/requests/#{request_id} HTTP/1.1\r\n")
      expect(headers).to include("Authorization: Bearer #{key}\r\n")
      expect(payload).to be_nil
    end
  end

  it "取消済みの結果と Google 側の削除確認を返す" do
    with_api_response(cancelled.merge("title" => title, "event_id" => key)) do
      with_mcp do |stdin, stdout|
        response = call_search(stdin, stdout, { request_id: })
        expect(response.fetch("structuredContent")).to eq(cancelled)
        expect(response.to_json).not_to include(title, key)
      end
    end
  end

  it "取消結果に予約 ID・開始・終了・Google 側の削除確認がそろうことを求める" do
    with_mcp do |stdin, stdout|
      %w[booking_id starts_at ends_at google_deleted].each do |field|
        with_api_response(cancelled.except(field).merge("title" => title)) do
          expect_unconfirmed(call_search(stdin, stdout, { request_id: }))
        end
      end
    end
  end

  it "確定・取消の応答で実在しない日時や時差を含めて終了が開始以下の時間帯を拒否する" do
    with_mcp do |stdin, stdout|
      booking_result_calls.each do |name, arguments|
        [confirmed, cancelled].each do |result|
          invalid_result_intervals.each do |times|
            with_api_response(result.merge(times)) do
              response = rpc(stdin, stdout, 3, "tools/call", { name:, arguments: })
              expect_unconfirmed(response)
            end
          end
        end
      end
    end
    expect(@api.wait_readable(0)).to be_nil
  end

  it "時差をそろえると終了が開始より後になる予約結果を返す" do
    with_mcp do |stdin, stdout|
      booking_result_calls.each do |name, arguments|
        [confirmed, cancelled].each do |result|
          payload = result.merge("ends_at" => "2026-12-01T00:30:00Z")
          with_api_response(payload) do
            response = rpc(stdin, stdout, 3, "tools/call", { name:, arguments: })
            expect(response.fetch("structuredContent")).to eq(payload)
          end
        end
      end
    end
  end

  it "選んだ開始日時で予約し、招待を既定でオフにする" do
    api_response = confirmed.merge("title" => title, "attendees" => ["example@example.test"], "event_id" => key)
    with_api_response(api_response, status: "201 Created") do |request|
      with_mcp do |stdin, stdout|
        response = call_book(stdin, stdout, booking)
        expect(response.fetch("structuredContent")).to eq(confirmed)
        expect(response.to_json).not_to include(title, key, "example@example.test")
      end

      request_line, headers, payload = request.value
      expect(request_line).to eq("POST /api/v1/scheduling/bookings HTTP/1.1\r\n")
      expect(headers).to include("Authorization: Bearer #{key}\r\n", "Content-Type: application/json\r\n")
      expect(JSON.parse(payload, symbolize_names: true)).to eq(booking.merge(send_invites: false))
    end
  end

  it "予約の HTTP 201 は新規確定を求め、HTTP 200 の未登録も予約結果として返さない" do
    no_record = { "request_id" => request_id, "status" => "no_record" }
    with_mcp do |stdin, stdout|
      [["201 Created", cancelled], ["201 Created", no_record], ["200 OK", no_record]].each do |status, payload|
        with_api_response(payload.merge("title" => title), status:) do
          expect_unconfirmed(call_book(stdin, stdout, booking))
        end
      end
    end
    expect(@api.wait_readable(0)).to be_nil
  end

  it "同じ依頼で内容が異なる場合の競合は予約の結果でのみ受け付ける" do
    payload = { "request_id" => request_id, "status" => "conflict", "reason" => "content_mismatch" }
    with_mcp do |stdin, stdout|
      with_api_response(payload) do
        expect_unconfirmed(call_search(stdin, stdout, { request_id: }))
      end
      with_api_response(payload) do
        response = call_book(stdin, stdout, booking)
        expect(response.fetch("structuredContent")).to eq(payload)
        expect(response.dig("content", 1, "text")).to include("別の内容が指定", "元の依頼 ID")
      end
    end
  end

  it "範囲外にある以前の試行と競合したときは元の依頼の確認を案内する" do
    conflict = { "request_id" => request_id, "status" => "conflict", "reason" => "original_outside_search" }
    original_id = "availability_12345678-1234-4123-8123-123456789abc"
    payload = conflict.merge("original_request_id" => original_id, "original_starts_at" => starts_at)
    with_mcp do |stdin, stdout|
      booking_result_calls.each do |name, arguments|
        with_api_response(payload) do
          response = rpc(stdin, stdout, 3, "tools/call", { name:, arguments: })
          expect(response.fetch("structuredContent")).to eq(conflict)
          instruction = response.dig("content", 1, "text")
          expect(instruction).to include("自動登録を止め", "元の依頼 ID が分かる場合", "search_availability",
                                         "管理画面または元の Google カレンダー")
          expect(response.to_json).not_to include(original_id, starts_at)
        end
      end
    end
  end

  it "競合の応答に予約情報が混じる場合は結果未確認として扱う" do
    payload = confirmed.merge("status" => "conflict", "reason" => "original_outside_search")
    with_api_response(payload) do
      with_mcp do |stdin, stdout|
        response = call_book(stdin, stdout, booking)
        expect_unconfirmed(response)
        expect(response.to_json).not_to include(confirmed.fetch("booking_id"), starts_at, ends_at)
      end
    end
  end

  it "合意済みの時間帯と参加者、招待指定を予約 API に送る" do
    arguments = booking.except(:selected_starts).merge(windows: [{ starts_at:, ends_at: }],
                                                       attendees: ["example@example.test"], send_invites: true)
    with_api_response(confirmed) do |request|
      with_mcp do |stdin, stdout|
        expect(call_book(stdin, stdout, arguments).fetch("structuredContent")).to eq(confirmed)
      end
      expect(JSON.parse(request.value.last, symbolize_names: true)).to eq(arguments)
    end
  end

  it "不正な照会、許可の日時、参加者、招待指定を API へ送らない" do
    with_mcp do |stdin, stdout|
      [query.merge(request_id:), { request_id: "#{request_id}/#{key}" }].each do |arguments|
        expect(call_search(stdin, stdout, arguments).fetch("isError")).to be true
      end

      invalid_bookings.each do |arguments|
        response = call_book(stdin, stdout, arguments)
        expect(response.fetch("isError")).to be true
        expect(response.to_json).not_to include(title, key)
      end
    end
    expect(@api.wait_readable(0)).to be_nil
  end

  it "別の依頼 ID や想定外の理由を含む予約応答を確認済みとして返さない" do
    altered = [confirmed.merge("request_id" => "availability_12345678-1234-1234-1234-123456789abc"),
               confirmed.merge("status" => "rejected", "reason" => title)]
    altered.each do |api_result|
      with_api_response(api_result) do
        with_mcp do |stdin, stdout|
          response = call_book(stdin, stdout, booking)
          expect(response.fetch("isError")).to be true
          expect(response.dig("content", 0, "text")).to include("自動登録を止め", "同じ依頼 ID")
          expect(response.to_json).not_to include(title, api_result["request_id"])
        end
      end
    end
  end

  it "予約が結果不明のときは同じ依頼 ID での照会を案内する" do
    unknown = { "request_id" => request_id, "status" => "unknown" }
    with_api_response(unknown) do
      with_mcp do |stdin, stdout|
        response = call_book(stdin, stdout, booking)
        expect(response.fetch("structuredContent")).to eq(unknown)
        expect(response.dig("content", 1, "text")).to include("同じ依頼 ID", "自動登録は止めて")
      end
    end
    expect(@api.wait_readable(0)).to be_nil
  end

  it "予約できなかった理由と未検索の期間を返す" do
    rejected = { "request_id" => request_id, "status" => "rejected", "reason" => "no_available_slot",
                 "unsearched_period" => result.fetch("unsearched_period") }
    with_api_response(rejected) do
      with_mcp do |stdin, stdout|
        expect(call_book(stdin, stdout, booking).fetch("structuredContent")).to eq(rejected)
      end
    end
  end

  {
    400 => ["入力を受け付けませんでした", "依頼 ID と指定内容を確認"],
    401 => %w[日程調整専用キーを認証できませんでした 元のキーファイル],
    404 => ["同じ日程調整専用キーと依頼 ID で予約結果を参照できません",
            "予約を一度も試していないと確認できる場合に限り、候補を検索し直せます",
            "すでに予約を試した場合や試行の有無が分からない場合は自動登録を止め", "管理画面か Google カレンダー"],
    429 => ["回数制限に達しました", "1 分ほど待ってから、同じ依頼 ID で search_availability"]
  }.each do |code, guidance|
    it "予約と結果照会の HTTP #{code} に応じた固定案内を返す" do
      with_mcp do |stdin, stdout|
        [["book_schedule", booking], ["search_availability", { request_id: }]].each do |name, arguments|
          with_api_response({ error: { message: "#{title} #{key}" } }, status: "#{code} #{key}") do
            response = rpc(stdin, stdout, 3, "tools/call", { name:, arguments: })
            expect(response.fetch("isError")).to be true
            expect(response.dig("content", 0, "text")).to include(*guidance)
            expect(response.to_json).not_to include(key, title)
          end
          expect(@api.wait_readable(0)).to be_nil
        end
      end
    end
  end

  it "予約の HTTP 500 を結果未確認と伝え、予約を再送しない" do
    with_api_response(confirmed.merge("secret" => key), status: "500 #{title}") do
      with_mcp do |stdin, stdout|
        response = call_book(stdin, stdout, booking)
        expect(response.fetch("isError")).to be true
        expect(response.dig("content", 0, "text")).to include("自動登録を止め", "同じ依頼 ID")
        expect(response.to_json).not_to include(key, title)
      end
    end
    expect(@api.wait_readable(0)).to be_nil
  end

  it "応答が途中で切断されたときは、受信済みの JSON で予約を確定扱いにしない" do
    with_api_response(confirmed, content_length: JSON.generate(confirmed).bytesize + 1) do
      with_mcp do |stdin, stdout|
        response = call_book(stdin, stdout, booking)
        expect(response.fetch("isError")).to be true
        expect(response.dig("content", 0, "text")).to include("自動登録を止め", "同じ依頼 ID")
      end
    end
    expect(@api.wait_readable(0)).to be_nil
  end

  it "不正な UTF-8 を含む結果照会の応答は本文を返さず元の依頼 ID の照会を案内する" do
    body = "{\"request_id\":\"#{request_id}\",\"status\":\"#{key}\xFF\"}"
    with_api_response(nil, body:) do
      with_mcp do |stdin, stdout|
        response = call_search(stdin, stdout, { request_id: })
        expect(response.fetch("isError")).to be true
        expect(response.dig("content", 0, "text")).to include("自動登録を止め", "同じ依頼 ID")
        expect(response.to_json).not_to include(key)
      end
    end
  end

  it "予約のタイムアウトを結果未確認と伝え、予約を再送しない" do
    with_api_response(confirmed, delay: 2) do
      with_mcp("SUKESAN_MCP_READ_TIMEOUT" => "1") do |stdin, stdout|
        response = call_book(stdin, stdout, booking)
        expect(response.fetch("isError")).to be true
        expect(response.dig("content", 0, "text")).to include("同じ依頼 ID", "search_availability")
      end
    end
    expect(@api.wait_readable(0)).to be_nil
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
      with_mcp(**env, shared: false) do |stdin, stdout|
        expect(call_search(stdin, stdout, query).fetch("structuredContent")).to eq(result)
      end
    end
  end

  it "証明書の IP アドレスが一致しない接続を拒否する" do
    ssl_server, env = tls_api("127.0.0.2")
    with_api_response(result, server: ssl_server) do |request|
      with_mcp(**env, shared: false) do |stdin, stdout|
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
    # ポート 1 は待ち受けが無く、OS によらず接続がすぐに拒否される。
    with_mcp("SUKESAN_MCP_API_PORT" => "1", shared: false) do |stdin, stdout|
      response = call_search(stdin, stdout, query)
      expect(response.fetch("isError")).to be true
      expect(response.dig("content", 0, "text")).to eq("ローカルの SUKESAN API に接続できませんでした。")
    end
  end

  it "日時の項目に任意の文字列が入っていた場合は結果を返さない" do
    invalid_result = result.merge("slots" => [result["slots"].first.merge("starts_at" => "#{starts_at}\n#{title}")])
    with_api_response(invalid_result) do
      with_mcp do |stdin, stdout|
        response = call_search(stdin, stdout, query)
        expect(response.fetch("isError")).to be true
        expect(response.to_json).not_to include(title)
      end
    end
  end

  it "実行ユーザー以外に読めるキーファイルで起動を拒否する" do
    readable_key_file = File.join(@workdir, "readable-key")
    File.write(readable_key_file, key)
    File.chmod(0o644, readable_key_file)
    env = mcp_env.merge("SUKESAN_MCP_KEY_FILE" => readable_key_file)
    stdout, stderr, status = Open3.capture3(env, RbConfig.ruby, "-r", guard, script, chdir: @workdir)

    expect(status).not_to be_success
    expect(stdout).to be_empty
    expect(stderr.force_encoding("UTF-8")).to include("権限を 600")
    expect(stderr).not_to include(key)
    expect(@api.wait_readable(0)).to be_nil
  end

  it "読み取りタイムアウトの指定が無効なら、固定メッセージだけを出して起動を拒否する" do
    env = mcp_env.merge("SUKESAN_MCP_READ_TIMEOUT" => "0")
    stdout, stderr, status = Open3.capture3(env, RbConfig.ruby, "-r", guard, script, chdir: @workdir)

    expect(status).not_to be_success
    expect(stdout).to be_empty
    expect(stderr.force_encoding("UTF-8"))
      .to eq("SUKESAN_MCP_READ_TIMEOUT に 1〜3600 の整数（秒）を指定してください。\n")
  end

  ["", "0", "-1", "1.5", " 1", "3601", "invalid"].each do |value|
    it "読み取りタイムアウトの無効な指定 #{value.inspect} を設定エラーにする" do
      expect { SchedulingAvailabilityClient.new(env: { "SUKESAN_MCP_READ_TIMEOUT" => value }) }
        .to raise_error(SchedulingAvailabilityClient::ConfigurationError,
                        "SUKESAN_MCP_READ_TIMEOUT に 1〜3600 の整数（秒）を指定してください。")
    end
  end

  def mcp_env
    proxy = "http://127.0.0.1:#{@api.addr[1]}"
    {
      "SUKESAN_MCP_KEY_FILE" => @key_file,
      "SUKESAN_MCP_API_SCHEME" => "http",
      "SUKESAN_MCP_API_PORT" => @api.addr[1].to_s,
      "SUKESAN_MCP_READ_TIMEOUT" => nil,
      "SUKESAN_MCP_CONVERSATIONS" => nil,
      "http_proxy" => proxy,
      "https_proxy" => proxy,
      "no_proxy" => "",
      "BUNDLE_GEMFILE" => File.join(@workdir, "Gemfile"),
      "BUNDLER_SETUP" => nil,
      "RUBYOPT" => nil,
      "LC_ALL" => "C"
    }
  end

  # shared: true なら、同じ env のテストで起動済みのプロセスを使い回す。
  # 最後まで成功したときだけ @idle_mcps に戻し、失敗したテストの状態を次に持ち越さない。
  def with_mcp(shared: true, **env)
    idle = @idle_mcps.delete(env) if shared
    mcp = idle || Open3.popen3(mcp_env.merge(env), RbConfig.ruby, "-r", guard, script, chdir: @workdir)
    stdin, stdout, = mcp
    initialize_mcp(stdin, stdout) unless idle
    yield stdin, stdout
    return verify_shutdown(*mcp) unless shared

    verify_no_output(*mcp)
    @idle_mcps[env] = mcp
  ensure
    stop_mcp(*mcp) unless mcp.equal?(@idle_mcps[env])
  end

  def verify_no_output(_stdin, stdout, stderr, _process)
    expect(stdout.wait_readable(0)).to be_nil
    expect(stderr.wait_readable(0)).to be_nil
  end

  def initialize_mcp(stdin, stdout)
    stdout.set_encoding("UTF-8")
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

  def stop_mcp(*pipes, process)
    Process.kill(:KILL, process.pid) if process.alive?
  rescue Errno::ESRCH
    nil # 確認と同時に終了していた場合。
  ensure
    process.join
    pipes.each(&:close)
  end

  def call_search(stdin, stdout, arguments, id: 3)
    rpc(stdin, stdout, id, "tools/call", { name: "search_availability", arguments: })
  end

  def call_book(stdin, stdout, arguments)
    rpc(stdin, stdout, 3, "tools/call", { name: "book_schedule", arguments: })
  end

  def booking_result_calls
    [["book_schedule", booking], ["search_availability", { request_id: }]]
  end

  def invalid_result_intervals
    [
      { "starts_at" => "2026-02-30T09:00:00+09:00" },
      { "starts_at" => "2026-02-28T09:00:00+09:00", "ends_at" => "2026-02-30T09:30:00+09:00" },
      { "ends_at" => "2026-12-01T10:00:00+11:00" },
      { "ends_at" => "2026-12-01T00:00:00Z" }
    ]
  end

  def expect_unconfirmed(response)
    expect(response.fetch("isError")).to be true
    expect(response.dig("content", 0, "text")).to include("自動登録を止め", "同じ依頼 ID")
    expect(response).not_to have_key("structuredContent")
    expect(response.to_json).not_to include(title, key)
  end

  def invalid_bookings
    windows = [{ starts_at:, ends_at: }]
    changes = [
      { windows: }, { selected_starts: [] }, { selected_starts: ["2026-12-01T09:00:00"] },
      { selected_starts: ["2026-02-30T09:00:00+09:00"] }, { attendees: ["invalid"] },
      { send_invites: true }, { send_invites: "true" }, { requester_name: " " }, { key => title }
    ]
    changes.map { |change| booking.merge(change) } + invalid_booking_windows
  end

  def invalid_booking_windows
    details = booking.except(:selected_starts)
    [details, details.merge(windows: [{ starts_at: ends_at, ends_at: starts_at }]),
     details.merge(windows: [{ starts_at:, ends_at:, title: }])]
  end

  def rpc(stdin, stdout, id, method, params = {})
    stdin.puts(JSON.generate(jsonrpc: "2.0", method:, id:, params:))
    line = Timeout.timeout(15) { stdout.gets }
    expect(line).not_to be_nil
    response = JSON.parse(line)
    expect(response.fetch("id")).to eq(id)
    response.fetch("result")
  end

  def with_api_response(result, status: "200 OK", extra_headers: [], server: @api, delay: 0,
                        body: JSON.generate(result), content_length: body.bytesize)
    request = Thread.new do
      connection = server.accept
      received = read_api_request(connection)
      next unless received

      sleep(delay)
      connection.write(["HTTP/1.1 #{status}", "Content-Type: application/json", "Content-Length: #{content_length}",
                        "Connection: close", *extra_headers, "", body].join("\r\n"))
      received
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

  def read_api_request(connection)
    request_line = connection.gets
    return unless request_line

    headers = connection.to_enum(:each_line).take_while { |line| line != "\r\n" }
    length = headers.find { |header| header.start_with?("Content-Length:") }
    payload = connection.read(length.split(":", 2).last.to_i) if length
    [request_line, headers, payload]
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
