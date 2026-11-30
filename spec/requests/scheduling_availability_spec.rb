# frozen_string_literal: true

RSpec.describe "日程調整用 API /api/v1/scheduling/availability" do
  let(:scheduling_key) { "s" * 64 }
  let(:api_keys) do
    { "秘書" => { "digest" => Digest::SHA256.hexdigest(scheduling_key), "id" => "test-scheduling-key" } }
  end
  let(:auth) { { "HTTP_AUTHORIZATION" => "Bearer #{scheduling_key}" } }
  let(:settings) { SettingsStore::DEFAULT.merge("scheduling_api_keys" => api_keys, "business_end" => "12:00") }
  let(:token_hash) { { "access_token" => "fake", "expires_at" => 4_102_444_800 } }
  let(:date) { future_business_day }
  let(:events_url) { %r{googleapis\.com/calendar/v3/calendars/primary/events} }

  before do
    allow(SettingsStore).to receive(:load).and_return(settings)
    allow(TokenStore).to receive(:load).with(:google).and_return(token_hash)
    allow(TokenStore).to receive(:load!).with(:google).and_return(token_hash)
  end

  def get_availability(overrides = {})
    query = { start_date: date.to_s, end_date: date.to_s, duration_minutes: "30" }.merge(overrides)
    get "/api/v1/scheduling/availability", query, auth
  end

  def google_response(payload)
    { status: 200, body: JSON.generate(payload), headers: { "Content-Type" => "application/json" } }
  end

  def timed_event(title, start_time, end_time, **attrs)
    { "summary" => title, "start" => { "dateTime" => start_time }, "end" => { "dateTime" => end_time }, **attrs }
  end

  it "仮押さえ・透明な時間指定予定・時差付きの不在を除き、隣り合う枠を優先順で返す" do
    events = [
      timed_event("<script>予定名</script>", "#{date}T09:00:00+09:00", "#{date}T09:30:00+09:00",
                  "transparency" => "transparent", "attendees" => [{ "email" => "person@example.net" }]),
      timed_event("[仮ブロック] 私用", "#{date}T09:30:00+09:00", "#{date}T10:00:00+09:00", "status" => "tentative"),
      timed_event("不在の理由", "#{date - 1}T20:00:00-05:00", "#{date - 1}T21:00:00-05:00",
                  "eventType" => "outOfOffice"),
      { "summary" => "取り消した予定", "status" => "cancelled" }
    ]
    stub_request(:get, events_url).with(query: hash_including("timeZone" => "UTC", "singleEvents" => "true"))
                                  .to_return(google_response("items" => events))

    get_availability
    expect(last_response.status).to eq(200)
    expect(last_response.content_type).to include("application/json")
    expect(last_response.headers["Cache-Control"]).to eq("no-store")
    expect(JSON.parse(last_response.body)).to match(
      "request_id" => a_string_matching(/\Aavailability_[0-9a-f-]{36}\z/),
      "query_only" => true, "reason" => "booking_unavailable", "duration_minutes" => 30,
      "slots" => [
        { "starts_at" => "#{date}T11:00:00+09:00", "ends_at" => "#{date}T11:30:00+09:00", "priority" => 1 },
        { "starts_at" => "#{date}T11:30:00+09:00", "ends_at" => "#{date}T12:00:00+09:00", "priority" => 2 }
      ],
      "unsearched_period" => nil
    )
  end

  it "調べた5営業日に候補がなくても、6営業日目以降の未検索期間を返す" do
    end_date = date + 21
    event = { "summary" => "出張", "start" => { "date" => date.to_s }, "end" => { "date" => end_date.to_s } }
    stub_request(:get, events_url).to_return(google_response("items" => [event]))
    next_date = (date..end_date).select { |day| AvailabilitySearch.business_day?(day, settings["business_days"]) }[5]

    get_availability(end_date: end_date.to_s)

    expect(last_response.status).to eq(200)
    payload = JSON.parse(last_response.body)
    expect(payload["slots"]).to eq([])
    expect(payload["unsearched_period"]).to eq("start_date" => next_date.to_s, "end_date" => end_date.to_s)
  end

  it "後続ページも取得して空き候補に反映する" do
    stub_request(:get, events_url).to_return(google_response("kind" => "calendar#events", "nextPageToken" => "second"))
    event = timed_event("別ページの予定", "#{date}T09:00:00+09:00", "#{date}T11:30:00+09:00")
    stub_request(:get, events_url).with(query: hash_including("pageToken" => "second"))
                                  .to_return(google_response("items" => [event]))

    get_availability

    expect(last_response.status).to eq(200)
    expect(JSON.parse(last_response.body)["slots"]).to contain_exactly(
      "starts_at" => "#{date}T11:30:00+09:00", "ends_at" => "#{date}T12:00:00+09:00", "priority" => 1
    )
  end

  it "ページ上限で続きを取得できない場合は候補を返さない" do
    stub_const("GoogleCalendarClient::MAX_PAGES", 2)
    google = stub_request(:get, events_url).to_return(google_response("items" => [], "nextPageToken" => "more"))

    get_availability

    expect(last_response.status).to eq(502)
    expect(JSON.parse(last_response.body)).to eq(
      "error" => { "code" => "upstream_error", "message" => "日程調整候補の取得に失敗しました。" }
    )
    expect(google).to have_been_requested.twice
  end

  it "Google の通信エラーや日時が欠けている予定を空きとして扱わない" do
    invalid_event = { "summary" => "表示しない件名", "start" => { "date" => date.to_s } }
    stub_request(:get, events_url).to_return(
      { status: 500, body: "表示しないエラー詳細" }, google_response("items" => [invalid_event])
    )

    2.times do
      get_availability
      expect(last_response.status).to eq(502)
      expect(JSON.parse(last_response.body).dig("error", "code")).to eq("upstream_error")
      expect(last_response.body).not_to include("表示しない")
    end
  end

  it "未連携の場合は未確認の空きを返さない" do
    allow(TokenStore).to receive(:load).with(:google).and_return(nil)
    allow(TokenStore).to receive(:load!).with(:google).and_return(nil)

    get_availability

    expect(last_response.status).to eq(503)
    expect(JSON.parse(last_response.body).dig("error", "code")).to eq("provider_not_connected")
  end

  it "入力が不足・不正な照会には Google API を呼ばずエラーを返す" do
    [
      { start_date: "" }, { start_date: "<script>" }, { start_date: "20261201" },
      { end_date: "2026-02-30" }, { end_date: (date - 1).to_s },
      { duration_minutes: "" }, { duration_minutes: "20" }, { duration_minutes: "0" }
    ].each do |overrides|
      get_availability(overrides)
      expect(last_response.status).to eq(400)
      expect(JSON.parse(last_response.body).dig("error", "code")).to eq("invalid_params")
      expect(last_response.body).not_to include("<script>")
    end
    expect(TokenStore).not_to have_received(:load)
  end
end
