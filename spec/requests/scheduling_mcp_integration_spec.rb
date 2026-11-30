# frozen_string_literal: true

require "json"
require "open3"
require "puma"
require "timeout"
require "tmpdir"

RSpec.describe "管理画面で委任した日程調整の MCP 予約" do
  let(:date) { future_business_day }
  let(:window_start) { "#{date}T10:00:00+09:00" }
  let(:second_slot_start) { "#{date}T10:30:00+09:00" }
  let(:window_end) { "#{date}T11:00:00+09:00" }
  let(:attendee) { "Scheduling-Attendee@example.net" }
  let(:owner) { "scheduling-owner@example.net" }
  let(:access_token) { "test-scheduling-access-token" }
  let(:events_url) { "https://www.googleapis.com/calendar/v3/calendars/primary/events" }
  let(:google_auth) { { "Authorization" => "Bearer #{access_token}" } }
  let(:scheduling_key) { enable_booking_and_issue_key }
  let(:search) { { start_date: date.iso8601, end_date: date.iso8601, duration_minutes: 30 } }

  before do
    TokenStore.save("access_token" => access_token, "admin_email" => owner, "expires_at" => Time.now.to_i + 3600)
  end

  it "最新の空きから希望時間内に30分の予定を予約し、照会と再送でも同じ予約を返す" do
    busy = { summary: "あとから入った予定", start: { dateTime: window_start }, end: { dateTime: second_slot_start } }
    google_events_list.to_return(google_response(items: []), google_response(items: [busy]))
    insert = google_insert(second_slot_start, window_end)
             .to_return { |request| google_response(created_event(request)) }

    with_http_server do |port|
      with_mcp(port, scheduling_key) do |stdin, stdout|
        tools = rpc(stdin, stdout, 2, "tools/list").fetch("tools")
        expect(tools.map { |tool| tool.fetch("name") }).to contain_exactly("search_availability", "book_schedule")

        availability = call_tool(stdin, stdout, 3, "search_availability", search)
        expect(availability).to include("query_only" => false, "duration_minutes" => 30)
        expect(slot_starts(availability)).to include(window_start, second_slot_start)
        expect(insert).not_to have_been_requested

        request_id = availability.fetch("request_id")
        arguments = booking_arguments(request_id)
        booking = call_tool(stdin, stdout, 4, "book_schedule", arguments)
        expect(booking).to include(
          "request_id" => request_id, "status" => "confirmed", "booking_id" => a_string_matching(/\A~[0-9a-f]{8}\z/),
          "starts_at" => second_slot_start, "ends_at" => window_end
        )
        expect(insert).to have_been_requested.once
        expect(call_tool(stdin, stdout, 5, "search_availability", { request_id: })).to eq(booking)
        expect(call_tool(stdin, stdout, 6, "book_schedule", arguments)).to eq(booking)
      end
    end

    expect(insert).to have_been_requested.once
  end

  it "招待付き登録の応答を失った後に別の依頼IDで再手配しても元の予約を照合する" do
    calendar_events = []
    google_events_list.to_return { google_response(items: calendar_events) }
    insert = google_insert_then_timeout(calendar_events)
    missing_event = google_missing_event

    with_http_server do |port|
      with_mcp(port, scheduling_key) do |stdin, stdout|
        first_search = call_tool(stdin, stdout, 2, "search_availability", search)
        expect(slot_starts(first_search)).to include(window_start, second_slot_start)
        original_id = first_search.fetch("request_id")
        original = booking_arguments(original_id)
        expect(call_tool(stdin, stdout, 3, "book_schedule", original))
          .to eq("request_id" => original_id, "status" => "unknown")
        expect(insert).to have_been_requested.once
        expect(missing_event).to have_been_requested.once

        new_search = call_tool(stdin, stdout, 4, "search_availability", search)
        expect(slot_starts(new_search)).to include(second_slot_start)
        expect(slot_starts(new_search)).not_to include(window_start)
        new_id = new_search.fetch("request_id")
        expect(new_id).not_to eq(original_id)
        retried = booking_arguments(new_id)
        expect(call_tool(stdin, stdout, 5, "book_schedule", retried))
          .to eq("request_id" => new_id, "status" => "unknown")
        expect(insert).to have_been_requested.once
        other_search = call_tool(stdin, stdout, 6, "search_availability", search)
        other_id = other_search.fetch("request_id")

        google_find_event(calendar_events.fetch(0))
        confirmed = call_tool(stdin, stdout, 7, "search_availability", { request_id: new_id })
        expect(confirmed).to include(
          "request_id" => new_id, "status" => "confirmed", "booking_id" => a_string_matching(/\A~[0-9a-f]{8}\z/),
          "starts_at" => window_start, "ends_at" => second_slot_start
        )
        original_result = confirmed.merge("request_id" => original_id)
        expect(call_tool(stdin, stdout, 8, "search_availability", { request_id: original_id })).to eq(original_result)
        expect(call_tool(stdin, stdout, 9, "book_schedule", original)).to eq(original_result)
        expect(call_tool(stdin, stdout, 10, "book_schedule", retried)).to eq(confirmed)
        expect(call_tool(stdin, stdout, 11, "book_schedule", booking_arguments(other_id)))
          .to eq(confirmed.merge("request_id" => other_id))
      end
    end

    expect(insert).to have_been_requested.once
  end

  it "招待付きの予約を元の依頼に結び付ける保存が一度失敗しても別の枠に再登録しない" do
    calendar_events = []
    google_events_list.to_return { google_response(items: calendar_events) }
    insert = google_insert_then_timeout(calendar_events)
    late_insert = google_insert(second_slot_start, window_end)
                  .to_return { |request| google_response(created_event(request)) }
    missing_event = google_missing_event
    fail_first_link_save

    with_http_server do |port|
      with_mcp(port, scheduling_key) do |stdin, stdout|
        original = call_tool(stdin, stdout, 2, "search_availability", search).fetch("request_id")
        retry_search = call_tool(stdin, stdout, 3, "search_availability", search)
        retry_id = retry_search.fetch("request_id")
        expect(retry_id).not_to eq(original)
        expect(slot_starts(retry_search)).to include(window_start, second_slot_start)

        expect(call_tool(stdin, stdout, 4, "book_schedule", booking_arguments(original)))
          .to eq("request_id" => original, "status" => "unknown")
        expect(insert).to have_been_requested.once
        expect(missing_event).to have_been_requested.once

        arguments = booking_arguments(retry_id)
        expect(call_tool(stdin, stdout, 5, "book_schedule", arguments))
          .to eq("request_id" => retry_id, "status" => "unknown")
        linked_attrs = hash_including("status" => "scheduling_linked")
        link_attempt = { from: "scheduling_query", attrs: linked_attrs, now: anything }
        expect(TicketStore).to have_received(:update_scheduling!).with(anything, **link_attempt).once

        google_find_event(calendar_events.fetch(0))
        original_booking = call_tool(stdin, stdout, 6, "search_availability", { request_id: original })
        expect(original_booking).to include(
          "status" => "confirmed", "starts_at" => window_start, "ends_at" => second_slot_start,
          "booking_id" => a_string_matching(/\A~[0-9a-f]{8}\z/)
        )

        call_tool(stdin, stdout, 7, "search_availability", { request_id: retry_id })
        current = call_tool(stdin, stdout, 8, "search_availability", search)
        expect(slot_starts(current)).to include(second_slot_start)
        expect(slot_starts(current)).not_to include(window_start)

        retry_booking = call_tool(stdin, stdout, 9, "book_schedule", arguments)
        expect(late_insert).not_to have_been_requested
        expect(retry_booking).to eq(original_booking.merge("request_id" => retry_id))
      end
    end

    expect(a_request(:post, /\A#{Regexp.escape(events_url)}(?:\?|\z)/)).to have_been_made.once
  end

  def fail_first_link_save
    failed = false
    allow(TicketStore).to receive(:update_scheduling!).and_wrap_original do |original, token, **options|
      if !failed && options.fetch(:attrs)["status"] == "scheduling_linked"
        failed = true
        raise IOError
      end

      original.call(token, **options)
    end
  end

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

  def google_events_list
    stub_request(:get, events_url).with(headers: google_auth, query: hash_including("singleEvents" => "true"))
  end

  def google_missing_event
    event_path = %r{\A#{Regexp.escape(events_url)}/[^/?]+\z}
    stub_request(:get, event_path).with(headers: google_auth).to_return(status: 404)
  end

  def google_find_event(event)
    event_url = "#{events_url}/#{event.fetch('id')}"
    stub_request(:get, event_url).with(headers: google_auth).to_return(google_response(event))
  end

  def google_insert(starts_at, ends_at)
    event = { "start" => { "dateTime" => starts_at }, "end" => { "dateTime" => ends_at },
              "attendees" => [{ "email" => owner }, { "email" => attendee }] }
    stub_request(:post, events_url)
      .with(headers: google_auth, query: { "sendUpdates" => "all" }, body: hash_including(event))
  end

  def google_insert_then_timeout(calendar_events)
    google_insert(window_start, second_slot_start).to_return do |request|
      calendar_events << created_event(request)
      { should_timeout: true }
    end
  end

  def slot_starts(availability) = availability.fetch("slots").map { |slot| slot.fetch("starts_at") }

  def booking_arguments(request_id)
    { request_id:, requester_name: "依頼者", title: "打ち合わせ", attendees: [attendee], send_invites: true,
      windows: [{ starts_at: window_start, ends_at: window_end }] }
  end

  def created_event(request) = JSON.parse(request.body).merge("status" => "confirmed")

  def google_response(payload)
    { status: 200, body: JSON.generate(payload), headers: { "Content-Type" => "application/json" } }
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

  def with_mcp(port, key, &)
    Dir.mktmpdir("sukesan-mcp-integration-") do |dir|
      key_file = File.join(dir, "scheduling-key")
      File.open(key_file, File::WRONLY | File::CREAT | File::EXCL, 0o600) { |file| file.puts(key) }
      run_mcp(port, key_file, dir, &)
    end
  end

  def run_mcp(port, key_file, dir)
    script = File.expand_path("../../bin/sukesan-mcp", __dir__)
    guard = File.expand_path("../support/protected_file_guard.rb", __dir__)
    env = { "SUKESAN_MCP_KEY_FILE" => key_file, "SUKESAN_MCP_API_SCHEME" => "http",
            "SUKESAN_MCP_API_PORT" => port.to_s, "SUKESAN_MCP_READ_TIMEOUT" => "5", "RUBYOPT" => nil }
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
