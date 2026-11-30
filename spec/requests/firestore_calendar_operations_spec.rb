# frozen_string_literal: true

require "stores/firestore_ticket_store" if ENV["FIRESTORE_EMULATOR_HOST"]

RSpec.describe "Firestore に保存する通常の予約と仮押さえ", :firestore do
  include_context "API リクエスト"

  let(:firestore) { Google::Cloud::Firestore.new(project_id: "sukesan-spec-calendar-ops") }
  let(:store) do
    FirestoreTicketStore.new(cipher: TokenCipher.new("0" * 32), firestore: firestore, doc_id_key: "test-doc-id-key")
  end
  let(:events_url) { %r{googleapis\.com/calendar/v3/calendars/primary/events} }
  let(:event_url) { %r{googleapis\.com/calendar/v3/calendars/primary/events/} }
  let(:date) { future_business_day }
  let(:slot) { { "starts_at" => "#{date}T09:00:00+09:00", "ends_at" => "#{date}T09:30:00+09:00" } }
  let(:other_slot) { { "starts_at" => "#{date}T11:00:00+09:00", "ends_at" => "#{date}T11:30:00+09:00" } }
  let(:details) { { "requester" => "佐藤", "title" => "面談" } }
  let(:headers) { write_auth.merge("HTTP_IDEMPOTENCY_KEY" => "test-key") }
  let(:json_headers) { { "Content-Type" => "application/json" } }

  before do
    firestore.col("tickets").get { |snapshot| snapshot.ref.delete }
    allow(TicketStore).to receive(:backend).and_return(store)
    stub_const("BOOKING_LOCK", store.booking_lock)
    SettingsStore.save("api_keys" => api_keys)
    TokenStore.save("access_token" => "test-google", "expires_at" => 4_102_444_800)
    stub_request(:get, events_url).to_return(status: 200, body: '{"items":[]}', headers: json_headers)
    stub_request(:post, events_url).to_return(status: 200, body: "{}", headers: json_headers)
  end

  after { firestore.col("tickets").get { |snapshot| snapshot.ref.delete } }

  def lose_transaction_responses
    allow(firestore).to receive(:transaction).and_wrap_original do |transaction, &block|
      transaction.call(&block)
      nil
    end
  end

  # コミット応答の喪失後、SDK が同じブロックを新しいトランザクションで再実行する場合。
  def repeat_transaction_blocks
    allow(firestore).to receive(:transaction).and_wrap_original do |transaction, &block|
      transaction.call(&block)
      transaction.call(&block)
    end
  end

  def deny_record_reads
    allow(store).to receive(:find).and_call_original
    allow(store).to receive(:find).with(anything, now: anything, strict: true).and_raise(IOError)
  end

  def create_booking
    post_json("/api/v1/bookings", details.merge("slot" => slot), headers)
  end

  it "予約の両方の保存応答を失っても再読込で確認し、再送も1件の予約を返す" do
    lose_transaction_responses
    create_booking
    expect(last_response.status).to eq(201)
    booking_id = JSON.parse(last_response.body).fetch("id")

    create_booking
    expect(last_response.status).to eq(200)
    expect(JSON.parse(last_response.body)).to include("id" => booking_id, "status" => "used")
    expect(a_request(:post, events_url)).to have_been_made.once
  end

  it "コミット後にトランザクションを再実行しても通常予約を一度だけ作成し、再送で同じ予約を返す" do
    repeat_transaction_blocks
    create_booking
    expect(last_response.status).to eq(201)
    id = JSON.parse(last_response.body).fetch("id")

    create_booking
    expect(last_response.status).to eq(200)
    expect(JSON.parse(last_response.body)).to include("id" => id, "status" => "used")
    expect(a_request(:post, events_url)).to have_been_made.once
  end

  it "予約の保存を読み直せない場合、未確認を返して冪等再送や一覧でも確定を示さない" do
    repeat_transaction_blocks
    deny_record_reads
    create_booking
    expect(last_response.status).to eq(503)
    expect(JSON.parse(last_response.body).dig("error", "code")).to eq("calendar_operation_unconfirmed")
    expect(TicketStore.all.first).to include("status" => "used")

    create_booking
    expect(last_response.status).to eq(503)
    get "/api/v1/tickets", { "status" => "unconfirmed" }, write_auth
    expect(JSON.parse(last_response.body).fetch("tickets")).to match([a_hash_including(
      "status" => "unconfirmed", "slot" => nil, "used_at" => nil
    )])
    expect(a_request(:post, events_url)).not_to have_been_made
  end

  it "ゲスト予約の保存を読み直せなければ完了画面を表示しない" do
    token = TicketStore.create
    lose_transaction_responses
    deny_record_reads
    post "/schedule", authenticity_token: csrf_token, token: token, requester: "佐藤", title: "面談",
                      slot: slot.values.join("/")
    expect(last_response.status).to eq(302)
    follow_redirect!

    expect(last_response.status).to eq(503)
    expect(last_response.body).to include("予約または仮押さえの結果を確認できません。")
    expect(a_request(:post, events_url)).not_to have_been_made
  end

  it "仮押さえ作成の保存を読み直せない場合は Google に作成せず、ゲスト画面にも確保済みを表示しない" do
    token = TicketStore.create
    lose_transaction_responses
    deny_record_reads
    post "/hold", authenticity_token: csrf_token, token: token, requester: "佐藤", title: "面談",
                  slots: [slot.values.join("/"), other_slot.values.join("/")]
    expect(last_response.status).to eq(302)
    follow_redirect!

    expect(last_response.status).to eq(503)
    expect(TicketStore.find(token)).to include("status" => "held")
    expect(a_request(:post, events_url)).not_to have_been_made
  end

  it "作成と決定でトランザクションを再実行しても各仮予定の作成と更新・削除を一度ずつ行う" do
    repeat_transaction_blocks
    post_json("/api/v1/holds", details.merge("slots" => [slot, other_slot]), write_auth)
    expect(last_response.status).to eq(201)
    id = JSON.parse(last_response.body).fetch("id")
    events = TicketStore.all.first.fetch("holds")
    original_connection = TicketStore.all.first.fetch("calendar_connection_id")
    live_event = { "start" => { "dateTime" => slot["starts_at"] }, "end" => { "dateTime" => slot["ends_at"] } }
    stub_request(:get, event_url).to_return(status: 200, body: JSON.generate(live_event), headers: json_headers)
    updated = stub_request(:patch, event_url).to_return(status: 200, body: "{}", headers: json_headers)
    removed = stub_request(:delete, event_url).to_return(status: 204)

    post_json("/api/v1/holds/#{id}/confirm", { "slot_starts_at" => slot["starts_at"] }, write_auth)
    expect(last_response.status).to eq(200)
    expect(TicketStore.all.first).to include("calendar_connection_id" => original_connection,
                                             "event_id" => events.first.fetch("event_id"))

    post_json("/api/v1/holds/#{id}/confirm", { "slot_starts_at" => slot["starts_at"] }, write_auth)
    expect(last_response.status).to eq(409)
    expect(a_request(:post, events_url)).to have_been_made.twice
    expect(updated).to have_been_requested.once
    expect(removed).to have_been_requested.once
  end

  it "同じチケットの別試行を今回の遷移成功と扱わない" do
    now = Time.now
    token = TicketStore.create(now: now)
    previous_id = SecureRandom.uuid
    current_id = SecureRandom.uuid
    TicketStore.use!(token, attrs: { "calendar_operation_id" => previous_id }, now: now)
    repeat_transaction_blocks

    consumed = TicketStore.start_calendar_operation(
      token, status: "used", operation_id: current_id, now: now, recovered: true
    ) do
      TicketStore.use!(token, attrs: { "calendar_operation_id" => current_id }, now: now)
    end
    expect(consumed).to be(false)
    expect(TicketStore.confirm_calendar_operation!(token, previous_id, status: "used", now: now)).to be(true)
    expect(TicketStore.confirm_calendar_operation!(token, current_id, status: "used", now: now)).to be(false)
  end
end
