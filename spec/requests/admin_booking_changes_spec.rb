# frozen_string_literal: true

require "slack_scheduling_booking_change"

RSpec.describe "管理画面のSlack予約変更・取消" do
  let(:index_path) { "/admin/scheduling/booking-changes" }
  let(:key_id) { "scheduling-key" }
  let(:connection_id) { "google-connection" }
  let(:event_etag) { '"scheduled-version"' }
  let(:date) { Date.today + 7 }
  let(:original) { slot("10:00", "10:30") }
  let(:destination) { slot("10:15", "10:45") }
  let(:title) { "<script>alert(1)</script>を含む会議" }
  let(:requester) { "&を含む依頼者" }

  before do
    SettingsStore.save(
      "scheduling_api_keys" => { "MCP" => { "id" => key_id, "digest" => Digest::SHA256.hexdigest("s" * 64) } },
      "scheduling_policy" => { "auto_confirm" => true }
    )
    TokenStore.save("access_token" => "test-only", "expires_at" => 4_102_444_800,
                    "scheduling_connection_id" => connection_id)
  end

  def slot(first, last)
    { "starts_at" => "#{date}T#{first}:00+09:00", "ends_at" => "#{date}T#{last}:00+09:00" }
  end

  def seed_change(label: "main", kind: "reschedule", status: "owner_review", attempted_at: Time.now)
    request_id = "availability_#{SecureRandom.uuid}"
    token = SchedulingBookingService.internal_token(request_id)
    record = seed_conversation(label, request_id, token)
    id = record.fetch("id")
    event_id = "event-#{label}"
    seed_booking(token, id, event_id, attempted_at)
    change = change_attributes(id, request_id, event_id, kind:, status:, attempted_at:)
    attrs = { "booking_change" => change }
    saved = TicketStore.update_booking_change!(token, expected: nil, attrs:, now: attempted_at)
    saved.fetch("booking_change")
  end

  it "最新の通知が受付済みでも、以前の結果不明を元の通知内容とともに表示する" do
    change = seed_change
    token = SchedulingBookingService.internal_token(change.fetch("request_id"))
    old = { "state" => "unknown", "text" => "以前の手配結果をSlackで確認してください。", "identity" => {} }
    sent = { "state" => "sent", "text" => "最新の連絡", "identity" => {} }
    updated = change.merge("owner_delivery" => "sent", "owner_notices" => [old, sent])
    TicketStore.update_booking_change!(token, expected: change, attrs: { "booking_change" => updated })
    login_admin!
    get "/admin/scheduling/booking-changes/#{change.fetch('conversation_id')}"
    expect(last_response).to be_ok
    expect(last_response.body).to include("受付済み", "送信結果不明", old.fetch("text"))
  end

  def seed_conversation(label, request_id, token)
    booking = original.merge("status" => "confirmed", "request_id" => request_id,
                             "booking_id" => SchedulingBookingService.short_id(token))
    attributes = {
      "status" => "completed", "booking" => booking, "account" => "slack:T1:U1", "peer" => "U2",
      "thread_id" => "1800000000.000001", "confirmation_message_id" => "1800000000.000002",
      "owner_period" => slot("09:00", "10:30")
    }
    SchedulingConversationStore.create(key_id:, operation_id: label, attributes:)
  end

  def seed_booking(token, conversation_id, event_id, attempted_at)
    query = { "scheduling_key_id" => key_id, "scheduling_connection_id" => connection_id,
              "scheduling_duration_minutes" => 30 }
    TicketStore.create_scheduling!(token, now: attempted_at, attrs: query)
    pending = {
      "status" => "scheduling_pending", "event_id" => event_id, "title" => title, "requester" => requester,
      "slot_start" => original.fetch("starts_at"), "slot_end" => original.fetch("ends_at"),
      "scheduling_intent" => { "conversation_id" => conversation_id }
    }
    TicketStore.update_scheduling!(token, from: "scheduling_query", now: attempted_at, attrs: pending)
    confirmed = { "status" => "used", "scheduling_event_etag" => event_etag }
    TicketStore.update_scheduling!(token, from: "scheduling_pending", now: attempted_at, attrs: confirmed)
  end

  def change_attributes(id, request_id, event_id, kind:, status:, attempted_at:)
    {
      "id" => "change_#{SecureRandom.uuid}", "version" => 4, "kind" => kind, "status" => status,
      "conversation_id" => id, "request_id" => request_id, "created_at" => attempted_at.iso8601,
      "approval_required" => status == "owner_review", "protected" => status == "unknown",
      "event_id" => event_id, "event_etag" => event_etag, "connection_id" => connection_id,
      "trial_phase" => ("sending" if status == "unknown"),
      "reason" => (status == "unknown" ? "result_unconfirmed" : "owner_approval_required"),
      "confirmation_message_id" => "1800000000.000002",
      "evidence" => [{ "message_id" => "1800000000.000003", "revision" => "example-evidence" }],
      "original" => original, "destination" => (destination if kind == "reschedule")
    }
  end

  def detail_path(change) = "#{index_path}/#{change.fetch('conversation_id')}"

  def record(change)
    TicketStore.booking_change_tickets.find { |ticket| ticket.dig("booking_change", "id") == change.fetch("id") }
  end

  def fields(change) = { change_id: change.fetch("id"), expected_version: change.fetch("version") }

  def post_action(change, action, **params)
    post "#{detail_path(change)}/#{action}", fields(change).merge(authenticity_token: csrf_token).merge(params)
  end

  def log_in(return_to)
    post "/settings/login", authenticity_token: csrf_token, password: ENV.fetch("ADMIN_PASSWORD"), return_to:
  end

  def stub_original(change, slot: original, etag: event_etag)
    url = "#{GoogleCalendarClient::BASE}/calendars/primary/events/#{change.fetch('event_id')}"
    payload = {
      "id" => change.fetch("event_id"), "etag" => etag, "status" => "confirmed",
      "organizer" => { "self" => true },
      "start" => { "dateTime" => slot.fetch("starts_at") }, "end" => { "dateTime" => slot.fetch("ends_at") }
    }
    stub_request(:get, url).to_return(status: 200, body: payload.to_json)
  end

  it "ログイン画面から一覧と正規の案件画面へ戻り、未認証では案件の詳細を公開しない" do
    change = seed_change
    [index_path, detail_path(change)].each do |path|
      clear_cookies
      get path
      expect(last_response.body).to include("管理者ログイン", %(name="return_to" value="#{path}"))
      expect(last_response.body).not_to include(requester, change.fetch("id"))
      expect(last_response.headers["Cache-Control"]).to eq("no-store")
      log_in(path)
      expect(URI(last_response.location).path).to eq(path)
      follow_redirect!
      expect(last_response.body).to include("Slack予約の変更・取消", "&amp;を含む依頼者")
    end
  end

  it "ログイン後の戻り先には操作のURL、クエリ付きのURL、外部URLを受け付けない" do
    path = detail_path(seed_change)
    ["#{path}/approve", "#{path}?x=1", "#{index_path}/conversation_short", "//outside.example#{path}"].each do |bad|
      log_in(bad)
      expect(last_response.location).to end_with("/admin")
    end
  end

  it "CSRFトークンを知っていても未認証者は操作できず、管理者にもCSRFを要求する" do
    change = seed_change
    post_action(change, "approve")
    expect(last_response.status).to eq(302)
    expect(last_response.location).to end_with("/admin")

    login_admin!
    post "#{detail_path(change)}/approve", fields(change)
    expect(last_response.status).to eq(403)
    expect(record(change).fetch("booking_change")).to eq(change)
  end

  it "他案件の操作IDと古い版の承認を拒否し、対象の内容を変えない" do
    change = seed_change
    other = seed_change(label: "other")
    login_admin!

    post_action(change, "approve", change_id: other.fetch("id"))
    expect(last_response.status).to eq(409)
    post_action(change, "approve", expected_version: change.fetch("version") - 1)
    expect(last_response.status).to eq(409)
    expect(record(change).fetch("booking_change")).to eq(change)
    expect(record(other).fetch("booking_change")).to eq(other)
  end

  it "承認を保存して手配前の再確認を待ち、画面は選ばれた新旧日時を日本時間で示す" do
    change = seed_change
    calendar = stub_original(change)
    login_admin!
    get detail_path(change)
    today = date.strftime("%Y/%m/%d")
    expect(last_response.body).to include("この日時の日程変更を承認する", "#{today} 10:00", "#{today} 10:15",
                                          "&lt;script&gt;alert(1)&lt;/script&gt;")
    expect(last_response.body).not_to include("<script>alert(1)</script>", "example-evidence")

    post_action(change, "approve")
    expect(last_response.status).to eq(303)
    follow_redirect!
    expect(last_response.body).to include("この依頼を承認しました。", "手配前の再確認待ち")
    expect(last_response.body).not_to include("この日時の日程変更を承認する")
    saved = record(change)
    binding = change.slice("kind", "evidence", "destination")
    expect(saved.fetch("booking_change")).to include("status" => "ready", "approval_required" => false,
                                                     "approval" => include(binding))
    expect(saved).to include("slot_start" => original.fetch("starts_at"), "scheduling_event_etag" => event_etag)
    expect(calendar).to have_been_requested.once
    expect(a_request(:patch, /googleapis\.com/)).not_to have_been_made
  end

  context "APP_TRUST_PROXY=true（前段プロキシ 1 段の背後）" do
    around do |example|
      ENV["APP_TRUST_PROXY"] = "true"
      example.run
    ensure
      ENV.delete("APP_TRUST_PROXY")
    end

    it "承認の監査ログに X-Forwarded-For の最後の IP を渡す" do
      change = seed_change
      stub_original(change)
      login_admin!
      header "X-Forwarded-For", "198.51.100.1, 203.0.113.7"
      allow(AuditLog).to receive(:record)

      post_action(change, "approve")

      expect(last_response.status).to eq(303)
      target = "#{change.fetch('conversation_id')} action=approve"
      expect(AuditLog).to have_received(:record).with(:scheduling_booking_change, ip: "203.0.113.7", target:)
    end
  end

  it "確認待ちでない案件の承認と、承認待ち案件の結果記録を拒否する" do
    ready = seed_change(label: "ready", status: "ready")
    awaiting = seed_change(label: "awaiting")
    login_admin!

    post_action(ready, "approve")
    expect(last_response.status).to eq(409)
    post_action(awaiting, "resolve", verified: "yes", outcome: "unchanged")
    expect(last_response.status).to eq(409)
    expect(record(ready).fetch("booking_change")).to eq(ready)
    expect(record(awaiting).fetch("booking_change")).to eq(awaiting)
  end

  it "専用キーを失効させた案件は新たに承認できない" do
    change = seed_change
    SettingsStore.save("scheduling_api_keys" => {})
    login_admin!

    post_action(change, "approve")
    expect(last_response.status).to eq(409)
    expect(record(change).fetch("booking_change")).to eq(change)
  end

  it "Googleを再連携する前の承認待ちの依頼を承認できない" do
    change = seed_change
    TokenStore.save("access_token" => "test-only", "expires_at" => 4_102_444_800,
                    "scheduling_connection_id" => "reconnected")
    login_admin!

    post_action(change, "approve")
    expect(last_response.status).to eq(409)
    expect(record(change).fetch("booking_change")).to eq(change)
    expect(a_request(:any, /googleapis\.com/)).not_to have_been_made
  end

  it "期限・専用キー失効後も確認済みの変更を記録し、保護枠を解放して結果を表示する" do
    expired = Time.now - (31 * 86_400)
    change = seed_change(status: "unknown", attempted_at: expired)
    SettingsStore.save("scheduling_api_keys" => {})
    TokenStore.clear
    login_admin!
    get detail_path(change)
    expect(last_response.body).to include("カレンダーへの反映を要確認", %(name="outcome" value="rescheduled"),
                                          %(name="verified" value="yes" required))
    expect(TicketStore.pending_for_availability(now: Time.now)).to include(record(change))

    post_action(change, "resolve", verified: "yes", outcome: "rescheduled")
    expect(last_response.status).to eq(303)
    follow_redirect!
    expect(last_response.body).to include("カレンダーで確認した結果を記録しました。", "日程変更済み", "送信待ち")
    expect(last_response.body).to include("依頼者: &amp;を含む依頼者", "件名: &lt;script&gt;alert(1)&lt;/script&gt;")
    expect(last_response.body).not_to include("確認した結果を記録する", "<script>alert(1)</script>")
    saved = record(change)
    expect(saved).to include("slot_start" => destination.fetch("starts_at"), "slot_end" => destination.fetch("ends_at"))
    expect(saved.fetch("booking_change")).to include("protected" => false, "manual" => true,
                                                     "peer_delivery" => "pending", "owner_delivery" => "pending")
    text = saved.dig("booking_change", "owner_notices").last.fetch("text")
    expect(text).to start_with("Slack 予約の変更・取消\n依頼者: #{requester}\n件名: #{title}\n")
    expect(TicketStore.pending_for_availability(now: Time.now)).to be_empty
  end

  it "取消案件では確認チェックと対応する結果だけを受け付ける" do
    change = seed_change(kind: "cancel", status: "unknown")
    login_admin!
    get detail_path(change)
    expect(last_response.body).to include(%(name="outcome" value="cancelled"))
    expect(last_response.body).not_to include(%(name="outcome" value="rescheduled"))

    post_action(change, "resolve", outcome: "cancelled")
    expect(last_response.status).to eq(400)
    %w[rescheduled fabricated].each do |outcome|
      post_action(change, "resolve", verified: "yes", outcome:)
      expect(last_response.status).to eq(409)
    end
    expect(record(change).fetch("booking_change")).to eq(change)

    url = "#{GoogleCalendarClient::BASE}/calendars/primary/events/#{change.fetch('event_id')}"
    get_event = stub_request(:get, url).to_return(status: 404)
    post_action(change, "resolve", verified: "yes", outcome: "cancelled")
    expect(last_response.status).to eq(303)
    follow_redirect!
    expect(last_response.body).to include("取消済み")
    expect(record(change)).to include("status" => "cancelled", "google_deleted" => true,
                                      "booking_change" => include("status" => "cancelled", "protected" => false))
    expect(get_event).to have_been_requested.once
  end

  %w[reschedule cancel].each do |kind|
    it "#{kind} の結果として同じ予定が残った実日時を保存して表示する" do
      change = seed_change(kind: kind, status: "unknown")
      actual = slot("13:00", "13:30")
      get_event = stub_original(change, slot: actual, etag: '"manually-moved"')
      login_admin!
      get detail_path(change)
      expect(last_response.body).to include(%(name="outcome" value="moved"), "実際の開始（日本時間）")

      post_action(change, "resolve", verified: "yes", outcome: "moved",
                                     actual_starts_at: "#{date}T13:00", actual_ends_at: "#{date}T13:30")
      expect(last_response.status).to eq(303)
      follow_redirect!
      expect(last_response.body).to include("記録した実日時（日本時間）", "#{date.strftime('%Y/%m/%d')} 13:00")

      saved = record(change)
      expect(saved).to include("slot_start" => actual.fetch("starts_at"), "slot_end" => actual.fetch("ends_at"),
                               "scheduling_event_etag" => nil)
      expect(saved.fetch("booking_change")).to include(
        "actual_slot" => actual, "original" => original, "destination" => change["destination"], "protected" => false,
        "result_etag" => '"manually-moved"'
      )
      expect(get_event).to have_been_requested.once
      expect(a_request(:patch, /googleapis\.com/)).not_to have_been_made
      expect(a_request(:delete, /googleapis\.com/)).not_to have_been_made
    end
  end

  it "秒付きのGoogle実日時をそのまま記録し、管理画面と双方への通知に秒を表示する" do
    change = seed_change(kind: "cancel", status: "unknown")
    actual = { "starts_at" => "#{date}T13:00:30+09:00", "ends_at" => "#{date}T13:30:45+09:00" }
    google_slot = actual.transform_values { |value| Time.iso8601(value).getutc.iso8601 }
    google = stub_original(change, slot: google_slot, etag: '"manually-moved"')
    login_admin!
    get detail_path(change)
    expect(last_response.body).to include(%(name="actual_starts_at" step="1"), %(name="actual_ends_at" step="1"))

    post_action(change, "resolve", verified: "yes", outcome: "moved",
                                   actual_starts_at: "#{date}T13:00", actual_ends_at: "#{date}T13:30")
    expect(last_response.status).to eq(409)
    expect(last_response.body).to eq("Google カレンダーの今の予定と食い違うため記録できません。元のカレンダーを確認してください。")
    expect(record(change).fetch("booking_change")).to eq(change)
    post_action(change, "resolve", verified: "yes", outcome: "moved",
                                   actual_starts_at: "#{date}T13:00:30", actual_ends_at: "#{date}T13:30:45")
    expect(last_response.status).to eq(303)
    follow_redirect!
    expect(last_response.body).to include("記録した実日時（日本時間）", "13:00:30", "13:30:45")
    get index_path
    expect(last_response.body).to include("13:00:30")

    saved = record(change)
    expect(saved).to include("slot_start" => actual.fetch("starts_at"), "slot_end" => actual.fetch("ends_at"),
                             "scheduling_event_etag" => nil)
    outcome = saved.fetch("booking_change")
    expect(outcome).to include("actual_slot" => actual, "protected" => false, "result_etag" => '"manually-moved"')
    expect(outcome.fetch("owner_notices").last.fetch("text")).to include("13:00:30", "13:30:45")
    peer_text = SlackSchedulingBookingChange.result_text(title, "rescheduled", outcome)
    expect(peer_text).to include("13:00:30〜13:30:45", "10:00〜10:30")
    expect(google).to have_been_requested.twice
  end

  it "存在しない日付と逆転した時刻を手動結果に記録できない" do
    change = seed_change(status: "unknown")
    login_admin!

    ["#{date}T14:00", "#{date}T13:30:01", "#{date}T13:00:60", "2026-02-30T13:00", "#{date}T13:00+09:00"].each do |first|
      post_action(change, "resolve", verified: "yes", outcome: "moved",
                                     actual_starts_at: first, actual_ends_at: "#{date}T13:30")
      expect(last_response.status).to eq(400)
    end
    expect(record(change).fetch("booking_change")).to eq(change)
  end

  it "配信直前の照合で検証した実日時を元枠・選択先と分けて表示する" do
    change = seed_change(status: "unknown")
    token = record(change).fetch("token")
    observed = change.merge("status" => "rescheduled", "observed_slot" => slot("15:00", "15:30"), "protected" => false)
    TicketStore.update_booking_change!(token, expected: change, attrs: { "booking_change" => observed })
    login_admin!

    get detail_path(change)

    expect(last_response.body).to include("元の予約日時（日本時間）", "選んだ変更先（日本時間）",
                                          "配信前に確認した実日時（日本時間）", "#{date.strftime('%Y/%m/%d')} 15:00")
  end
end
