# frozen_string_literal: true

require "stores/firestore_ticket_store" if ENV["FIRESTORE_EMULATOR_HOST"]

RSpec.describe "短縮 ID でチケットの対象を特定する API" do
  include_context "API リクエスト"

  let(:now) { Time.now }
  let(:connection_id) { "test-calendar-connection" }
  let(:scheduling_token) { "a" * 64 }
  let(:event_attrs) do
    {
      "event_id" => "testbookingevent", "requester" => "依頼者", "title" => "打合せ",
      "slot_start" => "2026-12-01T10:00:00+09:00", "slot_end" => "2026-12-01T10:30:00+09:00"
    }
  end
  let(:calendar_delete) do
    stub_request(:delete, %r{https://www.googleapis.com/calendar/v3/calendars/primary/events/})
      .with(query: { "sendUpdates" => "none" }).to_return(status: 204)
  end

  before do
    SettingsStore.save("api_keys" => api_keys)
    TokenStore.save("access_token" => "test-only", "expires_at" => 4_102_444_800,
                    "scheduling_connection_id" => connection_id)
    calendar_delete
  end

  def create_booking(at: now)
    token = TicketStore.create(now: at)
    TicketStore.use!(token, attrs: event_attrs.merge("calendar_connection_id" => connection_id), now: at)
    token
  end

  def create_pending(at: now, attempted_at: at)
    TicketStore.create_scheduling!(scheduling_token, attrs: {}, now: at)
    pending = event_attrs.merge("status" => "scheduling_pending")
    TicketStore.update_scheduling!(scheduling_token, from: "scheduling_query", attrs: pending, now: attempted_at)
  end

  def collision_for(token)
    short_id = api_id(token)
    allow(MaskedAccessLogger).to receive(:token_short_id).and_call_original
    allow(MaskedAccessLogger).to receive(:token_short_id)
      .with(LOG_TOKEN_ID_KEY, scheduling_token).and_return(short_id.delete_prefix("~"))
    short_id
  end

  def post_cancel(id)
    post_json("/api/v1/bookings/#{id}/cancel")
  end

  it "未確認の依頼だけが一致する場合は404で、確定予約と同じ短縮 ID なら409で停止する" do
    create_pending
    post_cancel(api_id(scheduling_token))
    expect(last_response.status).to eq(404)

    current = create_booking
    post_cancel(collision_for(current))
    expect(last_response.status).to eq(409)
    expect(JSON.parse(last_response.body).dig("error", "code")).to eq("ambiguous_id")
    expect(last_response.body).not_to include(current, scheduling_token)
    expect(TicketStore.find(current)).to include("status" => "used")
    expect(calendar_delete).not_to have_been_requested
  end

  it "発行から30日を過ぎた原本は操作対象外で、結果照会が有効なら衝突を検出する" do
    issued_at = now - (30 * 86_400) - (12 * 3_600)
    attempted_at = issued_at + (23 * 3_600)
    create_pending(at: issued_at, attempted_at: attempted_at)
    TicketStore.update_scheduling!(scheduling_token, from: "scheduling_pending",
                                                     attrs: { "status" => "used" }, now: attempted_at)

    post_cancel(api_id(scheduling_token))
    expect(last_response.status).to eq(404)

    current = create_booking
    post_cancel(collision_for(current))
    expect(last_response.status).to eq(409)
    expect(JSON.parse(last_response.body).dig("error", "code")).to eq("ambiguous_id")
    expect(TicketStore.find(current)).to include("status" => "used")
    expect(calendar_delete).not_to have_been_requested
  end

  it "通常一覧を表示できても、逆引き範囲に読めない週がある場合は503で停止する" do
    older = now - (7 * 86_400)
    create_booking(at: older)
    current = create_booking
    File.write(File.join(TestEnvironment::TICKETS_DIR, older.strftime("tickets-%G-W%V.json")), "壊れた記録")

    get "/api/v1/tickets", {}, read_auth
    expect(last_response.status).to eq(200)
    expect(JSON.parse(last_response.body).fetch("tickets").map { |ticket| ticket["id"] }).to eq([api_id(current)])

    post_cancel(api_id(current))
    expect(last_response.status).to eq(503)
    expect(JSON.parse(last_response.body).dig("error", "code")).to eq("ticket_lookup_unavailable")
    expect(last_response.body).not_to include(current, "壊れた記録")
    expect(TicketStore.find(current)).to include("status" => "used")
    expect(calendar_delete).not_to have_been_requested
  end

  context "Firestore", :firestore do
    let(:firestore) { Google::Cloud::Firestore.new(project_id: "sukesan-api-id-#{SecureRandom.hex(4)}") }
    let(:doc_id_key) { "test-api-doc-key" }
    let(:store) do
      FirestoreTicketStore.new(cipher: TokenCipher.new("0" * 32), firestore: firestore, doc_id_key: doc_id_key)
    end

    before do
      allow(TicketStore).to receive(:backend).and_return(store)
    end

    it "発行日時のメタデータが欠けた確定原本との衝突を検出し、Google の予定を削除しない" do
      create_pending
      used = { "status" => "used" }
      TicketStore.update_scheduling!(scheduling_token, from: "scheduling_pending", attrs: used, now: now)
      ref = firestore.doc("tickets/#{OpenSSL::HMAC.hexdigest('SHA256', doc_id_key, scheduling_token)}")
      ref.set(ref.get.data.except(:created_at_ts))

      post_cancel(api_id(scheduling_token))
      expect(last_response.status).to eq(404)
      expect(calendar_delete).not_to have_been_requested

      current = create_booking
      expect(TicketStore.all(now: now).map { |ticket| ticket["token"] }).to eq([current])
      post_cancel(collision_for(current))

      expect(last_response.status).to eq(409)
      expect(JSON.parse(last_response.body).dig("error", "code")).to eq("ambiguous_id")
      expect(last_response.body).not_to include(scheduling_token, current)
      expect(TicketStore.find(current)).to include("status" => "used")
      expect(TicketStore.find_scheduling(scheduling_token)).to include("status" => "used")
      expect(calendar_delete).not_to have_been_requested
    end

    it "通常一覧の予約だけが一致する場合はその予定を取り消す" do
      current = create_booking
      post_cancel(api_id(current))

      expect(last_response.status).to eq(200)
      expect(TicketStore.find(current)).to include("status" => "cancelled")
      expect(calendar_delete).to have_been_requested.once
    end

    it "発行日時が不明で読めない文書がある場合は503で停止する" do
      current = create_booking
      firestore.doc("tickets/unreadable-record").set({ enc: "壊れた記録" })

      post_cancel(api_id(current))
      expect(last_response.status).to eq(503)
      expect(JSON.parse(last_response.body).dig("error", "code")).to eq("ticket_lookup_unavailable")
      expect(last_response.body).not_to include(current, "壊れた記録")
      expect(calendar_delete).not_to have_been_requested
    end
  end
end
