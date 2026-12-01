# frozen_string_literal: true

require_relative "../support/scheduling_mcp_integration_context"

RSpec.describe "日をまたいで再開する日程調整の MCP 会話" do
  include_context "日程調整 MCP の stdio 結合"

  let(:friday) { Time.iso8601("2026-12-04T10:00:00+09:00") }
  let(:monday) { Time.iso8601("2026-12-07T10:00:00+09:00") }
  let(:offer_date) { "2026-12-08" }
  let(:offered_starts) { %w[10:30 10:00].map { |time| "#{offer_date}T#{time}:00+09:00" } }
  let(:window_start) { "2026-12-10T14:00:00+09:00" }
  let(:booked_start) { "2026-12-10T14:30:00+09:00" }
  let(:window_end) { "2026-12-10T15:00:00+09:00" }
  let(:contact) { { account: "chat:owner", peer: "chat:peer" } }
  let(:events_url) { "https://www.googleapis.com/calendar/v3/calendars/primary/events" }
  let(:access_token) { "test-conversation-access-token" }
  let(:google_auth) { { "Authorization" => "Bearer #{access_token}" } }
  let(:scheduling_key) { enable_booking_and_issue_key }

  before do
    allow(Time).to receive(:now).and_return(friday)
    TokenStore.save("access_token" => access_token, "expires_at" => (monday + 3600).to_i,
                    "admin_email" => "owner@example.test")
  end

  it "元の送信情報から会話を再開し、合意した木曜午後の空き1件を予約して確定連絡を記録する" do
    google_calendar([])
    insert = google_insert
    outbox = []
    first_offer = nil

    with_http_server do |port|
      with_mcp(port, scheduling_key, conversations: true) do |*streams|
        input = contact.merge(requester_name: "依頼者", title: "日程相談", duration_minutes: 30, operation_id: "start")
        started = call_tool(*streams, 2, "start_scheduling_conversation", input)
        search = { start_date: offer_date, end_date: offer_date, duration_minutes: 30 }
        availability = call_tool(*streams, 3, "search_availability", search)
        expect(availability).to include("query_only" => false)
        expect(availability.fetch("slots").map { |slot| slot.fetch("starts_at") }).to include(*offered_starts)

        prepared = advance(streams, 4, started, "prepare_offer",
                           request_id: availability.fetch("request_id"), selected_starts: offered_starts)
        sending = advance(streams, 5, prepared, "begin_send", operation_id: "send-offer")
        expect(sending).to include("status" => "offer_sending", "applied" => true)
        proposed = sending.dig("offer", "slots").map { |slot| slot.fetch("starts_at") }
        receipt = send_chat(outbox, proposed.join("、"))
        first_offer = advance(streams, 6, sending, "record_sent", **receipt, send_operation_id: "send-offer")
      end
      expect(first_offer).to include("status" => "awaiting_reply")
      expect(outbox.map { |message| message.fetch(:text) }).to eq([offered_starts.join("、")])
      expect(insert).not_to have_been_requested
      expect(Time.iso8601(first_offer.dig("offer", "expires_at"))).to be < monday

      allow(Time).to receive(:now).and_return(monday)
      busy = { id: "new-busy", start: { dateTime: window_start }, end: { dateTime: booked_start } }
      refreshed_calendar = google_calendar([busy])
      wanted_reply = incoming_reply(outbox.fetch(0))

      with_mcp(port, scheduling_key, conversations: true) do |*streams|
        target = wanted_reply.except(:message_id, :text)
        resumed = call_tool(*streams, 2, "get_scheduling_conversation", target)
        expect(resumed).to include("id" => first_offer.fetch("id"), "status" => "awaiting_reply")

        # このテストではクライアントが解釈した許容時間帯を渡す。
        reply = wanted_reply.except(:text).merge(windows: [{ starts_at: window_start, ends_at: window_end }])
        confirmed = advance(streams, 3, resumed, "receive_reply", operation_id: "deliver-1", **reply)
        expect(confirmed).to include("status" => "confirmed", "applied" => true)
        expect(confirmed.fetch("booking")).to include("status" => "confirmed", "starts_at" => booked_start,
                                                      "ends_at" => window_end)
        expect(confirmed.dig("booking", "request_id")).not_to eq(first_offer.dig("offer", "request_id"))
        expect(refreshed_calendar).to have_been_requested.at_least_once

        duplicate = advance(streams, 4, resumed, "receive_reply", operation_id: "deliver-again", **reply)
        expect(duplicate).to eq(confirmed.merge("applied" => false))
        expect(insert).to have_been_requested.once

        confirming = advance(streams, 5, confirmed, "begin_send", operation_id: "send-confirmation")
        expect(confirming).to include("status" => "confirmation_sending", "applied" => true)
        receipt = send_chat(outbox, confirming.dig("booking", "starts_at"))
        completed = advance(streams, 6, confirming, "record_sent", **receipt,
                            operation_id: "record-confirmation", send_operation_id: "send-confirmation")
        expect(completed).to include("status" => "completed", "confirmation_message_id" => receipt.fetch(:message_id),
                                     "booking" => confirmed.fetch("booking"))
        by_id = call_tool(*streams, 7, "get_scheduling_conversation", { id: confirmed.fetch("id") })
        expect(by_id).to eq(completed.except("applied"))
      end
    end

    expect(outbox.map { |message| message.fetch(:text) }).to eq([offered_starts.join("、"), booked_start])
    expect(a_request(:post, /\A#{Regexp.escape(events_url)}(?:\?|\z)/)).to have_been_made.once
  end

  def incoming_reply(sent_message)
    sent_message.slice(:account, :peer, :thread_id).merge(
      in_reply_to: sent_message.fetch(:message_id), message_id: "reply-1",
      text: "木曜の14時から15時の間で、空いているところにお願いします。"
    )
  end

  def send_chat(outbox, text)
    metadata = contact.merge(thread_id: "chat-thread", message_id: "sent-#{outbox.size + 1}")
    outbox << metadata.merge(text:)
    metadata
  end

  def advance(streams, rpc_id, current, action, **input)
    operation = { action:, operation_id: action, expected_version: current.fetch("version"), **input }
    call_tool(*streams, rpc_id, "advance_scheduling_conversation", { id: current.fetch("id"), operation: })
  end

  def google_calendar(items)
    stub_request(:get, events_url).with(headers: google_auth, query: hash_including("singleEvents" => "true"))
                                  .to_return(google_response(items:))
  end

  def google_insert
    period = { "start" => { "dateTime" => booked_start }, "end" => { "dateTime" => window_end } }
    stub_request(:post, events_url)
      .with(headers: google_auth, query: { "sendUpdates" => "none" }, body: hash_including(period))
      .to_return do |request|
        event = JSON.parse(request.body).merge("status" => "confirmed")
        google_get(event)
        google_response(event)
      end
  end

  def google_get(event)
    stub_request(:get, "#{events_url}/#{event.fetch('id')}")
      .with(headers: google_auth).to_return(google_response(event))
  end

  def google_response(payload)
    { status: 200, body: JSON.generate(payload), headers: { "Content-Type" => "application/json" } }
  end
end
