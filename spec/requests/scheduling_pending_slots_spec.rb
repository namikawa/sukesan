# frozen_string_literal: true

require "stores/firestore_ticket_store" if ENV["FIRESTORE_EMULATOR_HOST"]

RSpec.describe "日程調整の未確認枠を使った空き判定" do
  include_context "API リクエスト"

  let(:scheduling_key) { "s" * 64 }
  let(:other_key) { "o" * 64 }
  let(:date) { future_business_day.to_s }
  let(:starts_at) { "#{date}T09:00:00+09:00" }
  let(:ends_at) { "#{date}T09:30:00+09:00" }
  let(:period) { { start_date: date, end_date: date, duration_minutes: 30 } }
  let(:google_account) do
    { "access_token" => "test", "expires_at" => 4_102_444_800, "scheduling_connection_id" => "test-calendar" }
  end
  let(:events_url) { "https://www.googleapis.com/calendar/v3/calendars/primary/events" }
  let(:create_event) { stub_request(:post, events_url).with(query: { "sendUpdates" => "none" }).to_timeout }

  before do
    SettingsStore.save(
      "api_keys" => api_keys,
      "scheduling_api_keys" => {
        "秘書1" => { "id" => "first", "digest" => Digest::SHA256.hexdigest(scheduling_key) },
        "秘書2" => { "id" => "second", "digest" => Digest::SHA256.hexdigest(other_key) }
      },
      "scheduling_policy" => { "auto_confirm" => true }
    )
    TokenStore.save(google_account)
    stub_request(:get, events_url).with(query: hash_including("singleEvents" => "true"))
                                  .to_return(status: 200, body: '{"items":[]}')
    stub_request(:get, %r{#{Regexp.escape(events_url)}/}).to_return(status: 404)
    create_event
  end

  def mcp_auth(key = scheduling_key) = { "HTTP_AUTHORIZATION" => "Bearer #{key}" }

  def issue(key: scheduling_key, duration: 30)
    get "/api/v1/scheduling/availability", period.merge(duration_minutes: duration), mcp_auth(key)
    expect(last_response.status).to eq(200)
    JSON.parse(last_response.body)
  end

  def book(request_id, key: scheduling_key, title: "打合せ")
    intent = { request_id: request_id, requester_name: "依頼者", title: title, selected_starts: [starts_at] }
    post_json("/api/v1/scheduling/bookings", intent, mcp_auth(key))
    JSON.parse(last_response.body)
  end

  def leave_pending
    request_id = issue.fetch("request_id")
    expect(book(request_id)).to include("status" => "unknown")
    request_id
  end

  it "別のキーや所要時間にも枠を開放せず、元の依頼から結果を照会できる" do
    another_id = issue(key: other_key, duration: 60).fetch("request_id")
    original_id = leave_pending

    slots = issue(key: other_key, duration: 60).fetch("slots").map { |slot| slot["starts_at"] }
    expect(slots).not_to include(starts_at)
    expect(slots).to include(ends_at)
    expect(book(another_id, key: other_key, title: "別の打合せ"))
      .to include("status" => "rejected", "reason" => "no_available_slot")

    get "/api/v1/scheduling/requests/#{original_id}", {}, mcp_auth
    expect(JSON.parse(last_response.body)).to include("status" => "unknown")
    expect(create_event).to have_been_requested.once
  end

  it "通常 API の候補検索と予約・仮押さえの最終判定で同じ枠を除く" do
    leave_pending

    get "/api/v1/availability", period, read_auth
    expect(last_response.status).to eq(200)
    slots = JSON.parse(last_response.body).fetch("days").first.fetch("slots").map { |slot| slot["starts_at"] }
    expect(slots).not_to include(starts_at)
    expect(slots).to include(ends_at)

    attrs = { requester: "依頼者", title: "別の打合せ" }
    slot = { starts_at: starts_at, ends_at: ends_at }
    post_json("/api/v1/bookings", attrs.merge(slot: slot))
    expect(last_response.status).to eq(409)
    expect(JSON.parse(last_response.body).dig("error", "code")).to eq("slot_taken")
    post_json("/api/v1/holds", attrs.merge(slots: [slot]))
    expect(last_response.status).to eq(409)
    expect(JSON.parse(last_response.body).dig("error", "code")).to eq("slot_taken")
    expect(create_event).to have_been_requested.once
  end

  it "ゲストの候補検索と予約・仮押さえの最終判定でも同じ枠を除く" do
    leave_pending
    token = TicketStore.create
    slot = "#{starts_at}/#{ends_at}"
    get "/t/#{token}", period.except(:duration_minutes).merge(duration: "30")
    expect(last_response.status).to eq(200)
    expect(last_response.body).not_to include(slot)
    expect(last_response.body).to include("#{ends_at}/")

    attrs = { token: token, requester: "依頼者", title: "別の打合せ" }
    post "/schedule", attrs.merge(slot: slot, authenticity_token: csrf_token)
    expect(last_response.status).to eq(302)
    follow_redirect!
    expect(last_response.body).to include("選択した時間帯は予約できません")
    post "/hold", attrs.merge(slots: [slot], authenticity_token: csrf_token)
    expect(last_response.status).to eq(302)
    follow_redirect!
    expect(last_response.body).to include("選択した時間帯は予約できなくなりました")

    expect(TicketStore.find(token)).to include("status" => "active")
    expect(create_event).to have_been_requested.once
  end

  it "元と別の Google 連携では未確認の枠を除外しない" do
    leave_pending
    TokenStore.save(google_account.merge("scheduling_connection_id" => "different-calendar"))

    slots = issue(key: other_key).fetch("slots").map { |slot| slot["starts_at"] }
    expect(slots).to include(starts_at)
  end

  it "未確認枠の保存先を確認できない場合はどの API からも新規登録しない" do
    request_id = issue.fetch("request_id")
    allow(TicketStore).to receive(:scheduling_pending).and_raise(IOError)
    allow(TicketStore).to receive(:pending_for_availability).and_raise(IOError)

    expect(book(request_id)).to include("status" => "unknown")
    attrs = { requester: "依頼者", title: "打合せ" }
    slot = { starts_at: starts_at, ends_at: ends_at }
    post_json("/api/v1/bookings", attrs.merge(slot: slot))
    expect(last_response.status).to eq(502)
    post_json("/api/v1/holds", attrs.merge(slots: [slot]))
    expect(last_response.status).to eq(502)
    expect(create_event).not_to have_been_requested
  end

  context "通常予約が未確認のまま残った場合" do
    let(:create_event) do
      stub_request(:post, events_url).with(query: { "sendUpdates" => "none" }).to_return(status: 200, body: "{}")
    end

    def post_api_booking(idempotency_key)
      attrs = { requester: "依頼者", title: "通常予約", slot: { starts_at: starts_at, ends_at: ends_at } }
      post_json("/api/v1/bookings", attrs, write_auth.merge("HTTP_IDEMPOTENCY_KEY" => idempotency_key))
    end

    shared_examples "通常予約の未確認枠" do
      it "確定の保存が未確認なら別キーや秘書からの登録を止め、確定後に保留を解除する" do
        mcp_id = issue.fetch("request_id")
        backend = TicketStore.backend
        allow(backend).to receive(:confirm_calendar_operation!).and_raise(IOError)
        post_api_booking("first")
        expect(last_response.status).to eq(503)
        pending = TicketStore.all.find { |ticket| ticket["status"] == "used" }
        expect(TicketStatus.calendar_unconfirmed?(pending)).to be(true)

        post_api_booking("another-key")
        expect(last_response.status).to eq(409)
        expect(book(mcp_id, title: "別の登録")).to include("status" => "rejected", "reason" => "no_available_slot")
        expect(create_event).to have_been_requested.once

        allow(backend).to receive(:confirm_calendar_operation!).and_call_original
        confirmed = backend.confirm_calendar_operation!(pending.fetch("token"), pending.fetch("calendar_operation_id"))
        expect(confirmed).to be(true)
        expect(issue.fetch("slots").map { |slot| slot["starts_at"] }).to include(starts_at)
      end
    end

    include_examples "通常予約の未確認枠"

    context "Firestore", :firestore do
      let(:firestore) { Google::Cloud::Firestore.new(project_id: "sukesan-busy-#{SecureRandom.hex(3)}") }

      before do
        store = FirestoreTicketStore.new(cipher: TokenCipher.new("0" * 32), firestore: firestore,
                                         doc_id_key: "test-doc-key")
        allow(TicketStore).to receive(:backend).and_return(store)
        stub_const("BOOKING_LOCK", store.booking_lock)
      end

      include_examples "通常予約の未確認枠"
    end
  end
end
