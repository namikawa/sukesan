# frozen_string_literal: true

require_relative "../../lib/slack_scheduling_booking_change"

RSpec.describe "Slack 確定予約の変更 API" do
  let(:key) { "s" * 64 }
  let(:other_key) { "t" * 64 }
  let(:auth) { bearer(key) }
  let(:settings) { { "scheduling_policy" => { "auto_confirm" => true } } }
  let(:account) { "slack:TWORKSPACE:UBOT" }
  let(:peer) { "UPEER" }
  let(:clock) { Time.now }
  let(:day) { clock.to_date + 10 }
  let(:first) { Time.new(day.year, day.month, day.day, 10, 0, 0, "+09:00") }
  let(:original) { slot(first) }
  let(:destination) { slot(first + (2 * 60 * 60)) }
  let(:later_slot) { slot(first + (3 * 60 * 60)) }
  let(:request_id) { "availability_3a5c8c01-fa02-49ea-a007-29f8af282359" }
  let(:token) { SchedulingBookingService.internal_token(request_id) }
  let(:binding) { { "account" => account, "peer" => peer, "thread_id" => slack_ts(60) } }
  let(:confirmation_message_id) { slack_ts(50) }
  let(:evidence) { [message(slack_ts(40))] }
  let(:calendar) { instance_double(SchedulingBookingChangeCalendar) }
  let(:event) { { "id" => "event-id", "etag" => '"old"' } }
  let(:period) { ["#{day}T00:00:00+09:00", "#{day + 1}T00:00:00+09:00"] }
  let(:record) { save_booking }
  let(:path) { "/api/v1/scheduling/conversations/#{record.fetch('id')}" }
  let(:manual_mismatch) { "Google カレンダーの今の予定と食い違うため記録できません。元のカレンダーを確認してください。" }

  before do
    clock
    SettingsStore.save(settings.merge("scheduling_api_keys" => {
                                        "Slack" => { "id" => "first", "digest" => Digest::SHA256.hexdigest(key) },
                                        "Another" => { "id" => "second", "digest" => Digest::SHA256.hexdigest(other_key) }
                                      }, "api_keys" => {
                                        "Ordinary" => { "scope" => "write", "digest" => Digest::SHA256.hexdigest("n" * 64) }
                                      }))
    TokenStore.save("scheduling_connection_id" => "connection-id", "google_account_id" => "calendar-owner",
                    "access_token" => "test-only", "expires_at" => 4_102_444_800)
    allow(SlackNotifier).to receive(:configured?).and_return(true)
    allow(SlackNotifier).to receive(:deliver).and_return(:sent)
    allow(SchedulingBookingChangeCalendar).to receive(:new).and_return(calendar)
    allow(calendar).to receive_messages(original_event: event, original_at?: true, available?: true, sendable?: true,
                                        result_check: [:current], reconcile: [:unknown],
                                        current_occurrence: [:unavailable])
    stub_candidates(destination)
  end

  def bearer(secret) = { "HTTP_AUTHORIZATION" => "Bearer #{secret}", "CONTENT_TYPE" => "application/json" }
  def slack_ts(seconds_ago) = "#{clock.to_i - seconds_ago}.000000"
  def message(id) = { "message_id" => id, "version" => Digest::SHA256.hexdigest(id) }
  def slot(starts_at) = { "starts_at" => starts_at.iso8601, "ends_at" => (starts_at + 1800).iso8601 }
  def body = JSON.parse(last_response.body)
  def ticket = TicketStore.find_scheduling(token, include_expired: true)

  def save_booking
    created = SchedulingConversation.create(key_id: "first", operation_id: "initial", attributes: binding)
    id = created.fetch("id")
    save_original_ticket(id)
    booking = { "status" => "confirmed", "request_id" => request_id,
                "booking_id" => SchedulingBookingService.short_id(token) }.merge(original)
    owner_period = { "starts_at" => period.first, "ends_at" => period.last }
    SchedulingConversationStore.update(key_id: "first", id:) do |stored|
      stored.merge("status" => "completed", "booking" => booking, "confirmation_message_id" => confirmation_message_id,
                   "owner_period" => owner_period)
    end
  end

  def save_original_ticket(id)
    attrs = { "scheduling_key_id" => "first", "scheduling_connection_id" => "connection-id",
              "scheduling_duration_minutes" => 30,
              "scheduling_intent" => { "conversation_id" => id, "attendees" => [] },
              "slot_start" => original["starts_at"], "slot_end" => original["ends_at"], "event_id" => "event-id",
              "scheduling_event_etag" => '"old"' }
    TicketStore.create_scheduling!(token, attrs:, now: clock)
    TicketStore.update_scheduling!(token, from: "scheduling_query", attrs: { "status" => "scheduling_pending" },
                                          now: clock)
    TicketStore.update_scheduling!(token, from: "scheduling_pending", attrs: { "status" => "used" }, now: clock)
  end

  def stub_candidates(slot)
    candidate = Struct.new(:starts_at, :ends_at).new(*SchedulingTimeWindows.parse_window(slot))
    allow(calendar).to receive(:candidates).and_return(SchedulingAvailabilitySearch::Result.new(slots: [candidate]))
  end

  def submit(action, change: nil, credentials: auth, **input)
    fields = { "action" => action }.merge(input.transform_keys(&:to_s))
    fields["change_id"] = change.fetch("id") if change
    post "#{path}/booking-change", JSON.generate(fields), credentials
    body
  end

  def observe(status = "cancellation_requested", credentials: auth, **overrides)
    attrs = binding.merge("confirmation_message_id" => confirmation_message_id, "request_status" => status,
                          "processed_through" => slack_ts(40), "evidence" => evidence)
    submit("observe", credentials:, **attrs, **overrides.transform_keys(&:to_s))
  end

  def execute(change, **overrides)
    attrs = change.slice("confirmation_message_id", "processed_through", "evidence")
    attrs.merge!(change.slice("offer_version", "offer_message_id", "selection")) if change["selection"]
    submit("execute", change:, **attrs.merge(overrides.transform_keys(&:to_s)))
  end

  def select_slot(change, offer: slack_ts(30), selected: slack_ts(20), position: 1)
    sent = submit("offer_sent", change:, message_id: offer, offer_version: change.fetch("offer_version"))
    expect(last_response.status).to eq(200)
    submit("select", change: sent, offer_message_id: offer, offer_version: change.fetch("offer_version"),
                     position:, selection: message(selected))
  end

  def lose_save_of_sending(changes_saved:)
    allow(TicketStore).to receive(:update_booking_change!).and_wrap_original do |save, *args, **kwargs|
      sending = kwargs.fetch(:attrs).dig("booking_change", "trial_phase") == "sending"
      saved = save.call(*args, **kwargs) unless sending && !changes_saved
      raise IOError if sending

      saved
    end
  end

  def allow_booking_change_save
    allow(TicketStore).to receive(:update_booking_change!).and_call_original
  end

  def google_event_url = "https://www.googleapis.com/calendar/v3/calendars/primary/events/event-id"

  def google_event_response(etag, period: original, fields: {})
    value = { "id" => "event-id", "status" => "confirmed", "organizer" => { "self" => true }, "etag" => etag,
              "start" => { "dateTime" => period.fetch("starts_at") },
              "end" => { "dateTime" => period.fetch("ends_at") } }
    { status: 200, body: JSON.generate(value.merge(fields)), headers: { "Content-Type" => "application/json" } }
  end

  def expect_manual_mismatch(change, outcome)
    before = ticket
    resolve_in_admin(change, outcome, status: 409)
    expect(last_response.body).to eq(manual_mismatch)
    expect(ticket).to eq(before)
  end

  def link_request_to_original
    record
    original_ticket = ticket
    identifier = "availability_2a5c8c01-fa02-49ea-a007-29f8af282359"
    link = SchedulingBookingService.internal_token(identifier)
    attrs = original_ticket.slice(*SchedulingBookingService::REQUEST_BINDING).merge(
      "scheduling_start_date" => day.iso8601, "scheduling_end_date" => day.iso8601
    )
    TicketStore.create_scheduling!(link, attrs:, now: clock)
    TicketStore.update_scheduling!(link, from: "scheduling_query", now: clock, attrs: {
                                     "status" => "scheduling_linked", "scheduling_linked_token" => token,
                                     **original_ticket.slice("scheduling_intent", "attempted_at")
                                   })
    identifier
  end

  def lookup_request(id)
    get "/api/v1/scheduling/requests/#{id}", {}, auth
    expect(last_response.status).to eq(200)
    body
  end

  def resolve_in_admin(change, outcome, status: 303, **fields)
    login_admin!
    post "/admin/scheduling/booking-changes/#{record.fetch('id')}/resolve", {
      authenticity_token: csrf_token, expected_version: change.fetch("version"), change_id: change.fetch("id"),
      outcome:, verified: "yes", **fields
    }
    expect(last_response.status).to eq(status)
  end

  def reject_slack_cancellation
    stub_request(:delete, google_event_url)
      .with(query: { "sendUpdates" => "none" }, headers: { "If-Match" => '"old"' }).to_return(status: 412)
  end

  def failed_normal_delete
    allow(SlackNotifier).to receive(:notify)
    stub_request(:delete, google_event_url).with(query: { "sendUpdates" => "none" }) do |request|
      !request.headers.key?("If-Match")
    end.to_return(status: 503)
  end

  def cancel_from_normal_api
    booking_id = record.fetch("booking").fetch("booking_id")
    post "/api/v1/bookings/#{booking_id}/cancel", "{}", bearer("n" * 64)
    expect(last_response.status).to eq(200)
    expect(body).to include("status" => "cancelled", "event_deleted" => false)
  end

  it "専用キーと元の会話の相手・元投稿を照合し、書き込み制限を適用する" do
    observe(peer: "UBYSTANDER")
    expect(last_response.status).to eq(409)
    observe(confirmation_message_id: "2026-12-02")
    expect(last_response.status).to eq(400)
    observe(credentials: bearer(other_key))
    expect(last_response.status).to eq(404)
    observe(credentials: bearer("n" * 64))
    expect(last_response.status).to eq(401)
    allow(API_WRITE_LIMITER).to receive(:allow?).with([:scheduling, "first"]).and_return(false)
    observe
    expect(last_response.status).to eq(429)
    expect(calendar).not_to have_received(:original_event)
  end

  it "Webhook設定後に元の意向を再照合して取消し、週ファイルの原本と結果を同時に確定する" do
    allow(SlackNotifier).to receive(:configured?).and_return(false)
    waiting = observe
    expect(waiting).to include("status" => "waiting_webhook", "reason" => "webhook_not_configured")
    expect(calendar).not_to have_received(:original_event)

    allow(SlackNotifier).to receive(:configured?).and_return(true)
    ready = observe
    expect(ready).to include("id" => waiting.fetch("id"), "status" => "ready")
    expect(calendar).to receive(:apply) do |_ticket, **options|
      persisted = ticket.fetch("booking_change")
      expect(options).to include(operation_id: ready.fetch("id"), destination: nil)
      expect(persisted).to include("trial_phase" => "sending", "protected" => true,
                                   "calendar_identity" => "calendar-owner")
      [:confirmed]
    end
    cancelled = execute(ready)
    expect(cancelled).to include("status" => "cancelled", "peer_delivery" => "pending", "owner_delivery" => "sent")
    expect(ticket).to include("status" => "cancelled", "google_deleted" => true)
    expect(ticket.dig("booking_change", "protected")).to be(false)
    expect(execute(ready)).to eq(cancelled)
    expect(SlackNotifier).to have_received(:deliver).once
  end

  it "選択した候補が埋まれば再提案し、前の番号では変更できない" do
    held = observe("reschedule_requested")
    expect(held).to include("status" => "offer_ready", "slots" => [destination])
    ready = select_slot(held)
    expect(ready).to include("status" => "ready", "destination" => destination)
    allow(calendar).to receive(:available?).and_return(false)
    stub_candidates(later_slot)
    replacement = execute(ready)
    expect(replacement).to include("id" => held["id"], "status" => "offer_ready", "offer_version" => 2,
                                   "slots" => [later_slot], "reason" => "slot_taken")
    execute(ready)
    expect(last_response.status).to eq(409)
    submit("offer_sent", change: replacement, message_id: slack_ts(30), offer_version: held["offer_version"])
    expect(last_response.status).to eq(409)
    expect(ticket["slot_start"]).to eq(original["starts_at"])
  end

  it "通常取消を保存した後はGoogleの削除に失敗して元の版が残っても変更しない" do
    ready = select_slot(observe("reschedule_requested"))
    delete = stub_request(:delete, google_event_url).with(query: { "sendUpdates" => "none" }).to_return(status: 503)
    allow(SlackNotifier).to receive(:notify)
    expect(calendar).not_to receive(:apply)

    booking_id = record.fetch("booking").fetch("booking_id")
    post "/api/v1/bookings/#{booking_id}/cancel", "{}", bearer("n" * 64)
    expect(body).to include("status" => "cancelled", "event_deleted" => false)
    expect(execute(ready)).to include("status" => "rejected", "reason" => "booking_cancelled")
    expect(ticket).to include("status" => "cancelled", "slot_start" => original["starts_at"], "google_deleted" => false)
    expect(delete).to have_been_requested.once
    expect(SlackNotifier).not_to have_received(:deliver).with(a_string_including("日程を変更しました"))
  end

  it "元の日時でよいとの返信を照合し、Googleへの書き込みなしで現状維持を記録する" do
    ready = select_slot(observe("reschedule_requested"), position: 0)
    expect(ready).to include("status" => "ready", "position" => 0, "destination" => nil)
    expect(calendar).not_to receive(:apply)

    result = execute(ready, processed_through: slack_ts(19))
    expect(result).to include("status" => "unchanged", "original" => original, "processed_through" => slack_ts(19))
    expect(ticket).to include("slot_start" => original["starts_at"], "scheduling_event_etag" => '"old"')
    submit("begin_result", change: result)
    submit("result_sent", change: result, message_id: slack_ts(10))
    expect(ticket["booking_change_anchor"]).to include("status" => "unchanged", "message_id" => slack_ts(10))
  end

  it "取消の結果が不明なら照会と再送で再実行せず、保護を維持する" do
    ready = observe
    expect(calendar).to receive(:apply).once.and_return([:unknown])
    unknown = execute(ready)
    expect(unknown).to include("status" => "unknown", "reason" => "result_unconfirmed", "resolvable" => true)
    expect(execute(ready)).to eq(unknown)
    expect(submit("reconcile", change: unknown)).to eq(unknown)
    expect(ticket.fetch("booking_change")).to include("protected" => true)
    expect(ticket["status"]).to eq("used")
  end

  it "取消の応答喪失中は元と関連の依頼IDを結果不明とし、確認済みの解決を反映する" do
    linked_id = link_request_to_original
    ready = observe
    allow(SchedulingBookingChangeCalendar).to receive(:new).and_call_original
    deleted = false
    stub_request(:get, google_event_url).to_return do
      deleted ? { status: 404 } : google_event_response('"old"')
    end
    delete = stub_request(:delete, google_event_url).with(query: { "sendUpdates" => "none" }).to_return do
      deleted = true
      raise Timeout::Error
    end
    expect(lookup_request(request_id)).to include("status" => "confirmed")
    expect(lookup_request(linked_id)).to include("status" => "confirmed")

    unresolved = execute(ready)
    expect(unresolved).to include("status" => "unknown")
    expect(deleted).to be(true)
    expect(ticket.dig("booking_change", "protected")).to be(true)
    expect(lookup_request(request_id)).to eq("status" => "unknown", "request_id" => request_id)
    expect(lookup_request(linked_id)).to eq("status" => "unknown", "request_id" => linked_id)

    resolve_in_admin(unresolved, "cancelled")
    expect(lookup_request(request_id)).to include("status" => "cancelled")
    expect(lookup_request(linked_id)).to include("status" => "cancelled")
    expect(delete).to have_been_requested.once
  end

  it "明示拒否の直後に元枠を取得できなくても拒否を記録し、照合時に元枠と相手への結果を確定する" do
    allow(SchedulingBookingChangeCalendar).to receive(:new).and_call_original
    read = stub_request(:get, google_event_url).to_return(
      google_event_response('"old"'), google_event_response('"old"'), { status: 503 },
      google_event_response('"edited"')
    )
    delete = reject_slack_cancellation
    ready = observe
    unresolved = execute(ready)
    expect(unresolved).to include("status" => "unknown", "reason" => "upstream_rejected_original_unverified")
    expect(ticket.dig("booking_change", "protected")).to be(true)

    result = submit("reconcile", change: ready)
    expect(result).to include("status" => "rejected", "reason" => "upstream_rejected", "peer_delivery" => "pending")
    expect(ticket.dig("booking_change", "protected")).to be(false)
    expect(submit("begin_result", change: result)).to include("peer_delivery" => "sending")
    expect(submit("result_sent", change: result, message_id: slack_ts(10))).to include("peer_delivery" => "sent")
    expect(ticket["booking_change_anchor"]).to include("status" => "rejected", "destination" => nil)
    expect(delete).to have_been_requested.once
    expect(read).to have_been_requested.times(5)
  end

  it "通常取消後は元の予定が残っていても、不成立の結果DMを保留して所有者に相談する" do
    allow(SchedulingBookingChangeCalendar).to receive(:new).and_call_original
    read = stub_request(:get, google_event_url).to_return(google_event_response('"old"'))
    refusal = reject_slack_cancellation
    result = execute(observe)
    expect(result).to include("status" => "rejected", "reason" => "upstream_rejected", "peer_delivery" => "pending")
    failed_delete = failed_normal_delete
    cancel_from_normal_api

    2.times do
      expect(submit("begin_result", change: result)).to include("peer_delivery" => "held",
                                                                "result_hold_reason" => "result_changed")
    end
    expect(ticket).to include("status" => "cancelled", "google_deleted" => false)
    expect(ticket.fetch("booking_change")).not_to have_key("result_started_at")
    expect(SlackNotifier).to have_received(:deliver).with(a_string_including("現在の予約状態が")).once
    expect(refusal).to have_been_requested.once
    expect(failed_delete).to have_been_requested.once
    expect(read).to have_been_requested.times(3)
  end

  it "配信開始後に通常取消が保存されても、Slackで確認した既投稿の受領は記録できる" do
    allow(calendar).to receive(:apply).and_return([:rejected])
    result = execute(observe)
    expect(submit("begin_result", change: result)).to include("peer_delivery" => "sending")
    failed_delete = failed_normal_delete
    cancel_from_normal_api

    expect(submit("begin_result", change: result)).to include("peer_delivery" => "held")
    message_id = slack_ts(10)
    sent = submit("result_sent", change: result, message_id:)
    expect(sent).to include("peer_delivery" => "sent", "result_message_id" => message_id)
    expect(submit("result_sent", change: result, message_id:)).to eq(sent)
    expect(calendar).to have_received(:result_check).once
    expect(failed_delete).to have_been_requested.once
  end

  it "明示拒否の後に手動で元枠維持を記録しても、不成立とその日時を両者に伝える" do
    allow(SchedulingBookingChangeCalendar).to receive(:new).and_call_original
    read = stub_request(:get, google_event_url).to_return(
      google_event_response('"old"'), google_event_response('"old"'), { status: 503 },
      google_event_response('"edited"', period: later_slot), google_event_response('"edited"')
    )
    refusal = reject_slack_cancellation
    ready = observe
    unresolved = execute(ready)
    expect(unresolved).to include("status" => "unknown", "reason" => "upstream_rejected_original_unverified")
    expect_manual_mismatch(unresolved, "unchanged")
    resolve_in_admin(unresolved, "unchanged")

    result = submit("reconcile", change: ready)
    expect(result).to include("status" => "rejected", "reason" => "upstream_rejected", "manual" => true,
                              "original" => original, "peer_delivery" => "pending")
    expect(ticket.dig("booking_change", "protected")).to be(false)
    expect(execute(ready)).to eq(result)
    expect(submit("begin_result", change: result)).to include("peer_delivery" => "sending")
    text = SlackSchedulingBookingChange.result_text("相談", result.fetch("status"), result)
    expect(text).to include("操作は成立しませんでした", "10:00", "10:30")
    expect(submit("result_sent", change: result, message_id: slack_ts(10))).to include("peer_delivery" => "sent")
    expect(SlackNotifier).to have_received(:deliver).with(a_string_including("操作は成立しませんでした",
                                                                             "10:00", "10:30")).once
    expect(SlackNotifier).to have_received(:deliver).twice
    expect(refusal).to have_been_requested.once
    expect(read).to have_been_requested.times(6)
  end

  %w[unchanged cancelled].each do |outcome|
    it "手動結果 #{outcome} は別日時や終日の予定が残る場合に拒み、読取失敗なら記録する" do
      ready = observe
      allow(calendar).to receive(:apply).and_return([:unknown])
      unresolved = execute(ready)
      expect(ticket.dig("booking_change", "protected")).to be(true)
      allow(SchedulingBookingChangeCalendar).to receive(:new).and_call_original
      all_day = { "start" => { "date" => day.iso8601 }, "end" => { "date" => (day + 1).iso8601 } }
      read = stub_request(:get, google_event_url).to_return(
        google_event_response(nil, period: later_slot), google_event_response(nil, fields: all_day), { status: 503 }
      )

      expect_manual_mismatch(unresolved, outcome)
      expect_manual_mismatch(unresolved, outcome)
      resolve_in_admin(unresolved, outcome)
      expect(ticket.fetch("booking_change")).to include("status" => outcome, "protected" => false, "manual" => true)
      expect(read).to have_been_requested.times(3)
    end
  end

  it "繰り返し予定が残っていれば手動取消を拒み、同じIDが取消済みなら記録する" do
    ready = observe
    allow(calendar).to receive(:apply).and_return([:unknown])
    unresolved = execute(ready)
    allow(SchedulingBookingChangeCalendar).to receive(:new).and_call_original
    read = stub_request(:get, google_event_url).to_return(
      google_event_response(nil, fields: { "recurrence" => ["RRULE:FREQ=WEEKLY"] }),
      { status: 200, body: JSON.generate("id" => "event-id", "status" => "cancelled") }
    )

    expect_manual_mismatch(unresolved, "cancelled")
    resolve_in_admin(unresolved, "cancelled")
    expect(ticket).to include("status" => "cancelled", "google_deleted" => true)
    expect(ticket.fetch("booking_change")).to include("status" => "cancelled", "protected" => false, "manual" => true)
    expect(read).to have_been_requested.twice
  end

  it "送信開始の保存応答を失った時は送信せず、元枠に予定があっても自動再送しない" do
    ready = observe
    lose_save_of_sending(changes_saved: true)
    expect(calendar).not_to receive(:apply)

    execute(ready)
    expect(last_response.status).to eq(503)
    allow_booking_change_save
    expect(execute(ready)).to include("status" => "unknown")
    expect(submit("reconcile", change: ready)).to include("status" => "unknown")
    expect(ticket.fetch("booking_change")).to include("protected" => true)
  end

  it "準備の保存後に停止した場合は証跡と元予定を取り直した実行だけが一度送信する" do
    ready = observe
    lose_save_of_sending(changes_saved: false)
    allow(calendar).to receive(:apply).and_return([:confirmed])
    execute(ready)
    expect(last_response.status).to eq(503)
    expect(ticket.fetch("booking_change")).to include("trial_phase" => "prepared", "protected" => true)
    expect(calendar).not_to have_received(:apply)

    allow_booking_change_save
    expect(submit("reconcile", change: ready)).to include("status" => "ready")
    execute(ready, evidence: [message(slack_ts(39))])
    expect(last_response.status).to eq(409)
    expect(calendar).not_to have_received(:apply)

    expect(calendar).to receive(:original_event).once.and_return(event)
    expect(execute(ready)).to include("status" => "cancelled", "peer_delivery" => "pending")
    expect(execute(ready)).to include("status" => "cancelled")
    expect(calendar).to have_received(:apply).once
    expect(ticket.dig("booking_change", "protected")).to be(false)
  end

  it "準備のまま期限を越えた試行は元予定を確認して保護を解除する" do
    ready = observe
    lose_save_of_sending(changes_saved: false)
    expect(calendar).not_to receive(:apply)
    execute(ready)
    expect(last_response.status).to eq(503)
    allow_booking_change_save
    allow(Time).to receive(:now).and_return(first)

    expect(submit("reconcile", change: ready)).to include("status" => "rejected", "reason" => "request_expired")
    expect(ticket.dig("booking_change", "protected")).to be(false)
  end

  it "期限後も元予定の所在が不明な準備は保護し、元枠の再取得後に解決する" do
    ready = observe
    lose_save_of_sending(changes_saved: false)
    expect(calendar).not_to receive(:apply)
    execute(ready)
    expect(last_response.status).to eq(503)
    allow_booking_change_save
    allow(Time).to receive(:now).and_return(first)
    allow(calendar).to receive(:original_at?).and_return(false, true)

    unresolved = submit("reconcile", change: ready)
    expect(unresolved).to include("status" => "unknown", "reason" => "original_unverified",
                                  "resolvable_outcomes" => %w[unchanged moved])
    expect(ticket.dig("booking_change", "protected")).to be(true)
    expect(submit("reconcile", change: ready)).to include("status" => "rejected", "reason" => "request_expired")
    expect(ticket.dig("booking_change", "protected")).to be(false)
  end

  it "送信開始の保存を待つ間に期限を切った操作はGoogleに送らず保護を解除する" do
    ready = observe
    allow(calendar).to receive(:sendable?).and_return(true, false)
    expect(calendar).not_to receive(:apply)

    expect(execute(ready)).to include("status" => "rejected", "reason" => "request_expired")
    expect(ticket.fetch("booking_change")).to include("protected" => false, "trial_phase" => "finished")
  end

  it "日程変更後は最新枠を専用の照会だけに出し、結果前の追伸を所有者に相談する" do
    ready = select_slot(observe("reschedule_requested"))
    expect(calendar).to receive(:apply).and_return([:confirmed, '"new"'])
    result = execute(ready)
    expect(result).to include("status" => "rescheduled", "owner_delivery" => "sent")
    expect(ticket).to include("slot_start" => destination["starts_at"], "scheduling_event_etag" => '"new"')
    expect(ticket["scheduling_initial_slot"]).to eq(original)

    get path, {}, auth
    expect(body).not_to have_key("booking_change")
    expect(body["booking"]).to include(original)
    get path, { booking_change_intake: "1" }, auth
    expect(body["booking"]).to include(destination)
    expect(body["initial_booking"]).to include(original)
    expect(body["confirmation_message_id"]).to eq(confirmation_message_id)

    sending = submit("begin_result", change: result)
    expect(sending).to include("peer_delivery" => "sending")
    sent_id = slack_ts(10)
    expect(submit("result_sent", change: sending, message_id: sent_id)).to include("peer_delivery" => "sent")
    get path, { booking_change_intake: "1" }, auth
    expect(body["booking_change_anchor"]).to eq("message_id" => sent_id, "processed_through" => slack_ts(20),
                                                "status" => "rescheduled",
                                                "original" => original, "destination" => destination)
    disputed = observe("needs_clarification", confirmation_message_id: sent_id, processed_through: sent_id,
                                              evidence: [message(slack_ts(15))])
    expect(disputed).to include("status" => "needs_clarification", "owner_delivery" => "sent",
                                "observed_slots" => { "original" => original, "destination" => destination })
    expect(SlackNotifier).to have_received(:deliver).with(a_string_including("直前の変更前", "直前の変更後"))
  end

  it "後から照合した変更の版は結果配信に使い、移動後の取消は所有者に相談する" do
    ready = select_slot(observe("reschedule_requested"))
    allow(calendar).to receive(:apply).and_return([:unknown])
    expect(execute(ready)).to include("status" => "unknown")
    allow(SchedulingBookingChangeCalendar).to receive(:new).and_call_original
    response = google_event_response('"edited"', period: destination)
    changed_event = JSON.parse(response.fetch(:body)).merge(
      "extendedProperties" => { "private" => { GoogleSchedulingEvents::CHANGE_OPERATION_PROPERTY => ready.fetch("id") } }
    )
    stub_request(:get, google_event_url).to_return(response.merge(body: JSON.generate(changed_event)))

    result = submit("reconcile", change: ready)
    expect(result).to include("status" => "rescheduled", "peer_delivery" => "pending")
    expect(ticket).to include("slot_start" => destination["starts_at"], "scheduling_event_etag" => nil)
    expect(ticket.dig("booking_change", "result_etag")).to eq('"edited"')
    sending = submit("begin_result", change: result)
    expect(sending["peer_delivery"]).to eq("sending")
    posted = slack_ts(10)
    submit("result_sent", change: sending, message_id: posted)

    later = slack_ts(9)
    following = observe(confirmation_message_id: posted, processed_through: later, evidence: [message(later)])
    expect(following).to include(
      "status" => "owner_review", "reason" => "original_unverified", "owner_delivery" => "sent"
    )
    expect(a_request(:delete, google_event_url)).not_to have_been_made
    expect(a_request(:patch, google_event_url)).not_to have_been_made
  end

  it "配信前の一時取得失敗を再照合できるが、相手への送信結果不明から新しい送信を許可しない" do
    ready = observe
    allow(calendar).to receive(:apply).and_return([:confirmed])
    result = execute(ready)
    allow(calendar).to receive(:result_check).and_return([:unavailable], [:current])

    expect(submit("begin_result", change: result)).to include("peer_delivery" => "held",
                                                              "result_hold_reason" => "result_unavailable")
    expect(ticket.fetch("booking_change")).not_to have_key("result_started_at")
    expect(submit("begin_result", change: result)).to include("peer_delivery" => "sending")
    expect(submit("hold_result", change: result, reason: "send_unknown")).to include("peer_delivery" => "unknown")
    recovery = submit("hold_result", change: result, reason: "history_unavailable")
    expect(recovery).to include("peer_delivery" => "unknown")
    expect(submit("begin_result", change: result)).to include("peer_delivery" => "unknown")
    expect(calendar).to have_received(:result_check).twice
    expect(submit("result_sent", change: result, message_id: slack_ts(10))).to include("peer_delivery" => "sent")
  end

  it "結果連絡の前に別のGoogle連携に変わっていた場合は恒久保留とする" do
    ready = observe
    allow(calendar).to receive(:apply).and_return([:confirmed])
    result = execute(ready)
    TokenStore.save("scheduling_connection_id" => "another-connection", "access_token" => "test-only",
                    "expires_at" => 4_102_444_800)

    expect(submit("begin_result", change: result)).to include("peer_delivery" => "held",
                                                              "result_hold_reason" => "result_unverifiable")
    expect(calendar).not_to have_received(:result_check)
  end

  it "手動確定時に元の連携から版を得られなかった場合は後日の版で配信を許可しない" do
    ready = select_slot(observe("reschedule_requested"))
    allow(calendar).to receive(:apply).and_return([:unknown])
    resolve_in_admin(execute(ready), "rescheduled")
    expect(ticket).to include("slot_start" => destination["starts_at"], "scheduling_event_etag" => nil)
    expect(ticket.dig("booking_change", "protected")).to be(false)

    expect(submit("begin_result", change: ready)).to include("peer_delivery" => "held",
                                                             "result_hold_reason" => "result_unverifiable")
    expect(calendar).not_to have_received(:result_check)
  end

  ['W/"weak"', nil].each do |etag|
    context "Googleの強い版を取得できない場合（#{etag ? '弱い版' : '版なし'}）" do
      it "取得した日時と異なる手動入力を拒み、一致した日時は記録してDMを保留する" do
        ready = select_slot(observe("reschedule_requested"))
        allow(calendar).to receive(:apply).and_return([:unknown])
        unresolved = execute(ready)
        allow(SchedulingBookingChangeCalendar).to receive(:new).and_call_original
        read = stub_request(:get, google_event_url).to_return(google_event_response(etag, period: later_slot))

        expect_manual_mismatch(unresolved, "rescheduled")
        expect(ticket).to include("slot_start" => original["starts_at"], "scheduling_event_etag" => '"old"')
        expect(ticket.dig("booking_change", "protected")).to be(true)

        actual = first + (3 * 3600)
        resolve_in_admin(unresolved, "moved", actual_starts_at: actual.strftime("%Y-%m-%dT%H:%M"),
                                              actual_ends_at: (actual + 1800).strftime("%Y-%m-%dT%H:%M"))
        expect(ticket).to include("slot_start" => later_slot["starts_at"], "scheduling_event_etag" => nil)
        expect(ticket.dig("booking_change", "protected")).to be(false)
        expect(submit("begin_result", change: ready)).to include("peer_delivery" => "held",
                                                                 "result_hold_reason" => "result_unverifiable")
        expect(read).to have_been_requested.twice
      end
    end
  end

  it "手動確定の実枠は後の再移動で書き換えず、配信を保留して両方の日時を所有者に示す" do
    ready = select_slot(observe("reschedule_requested"))
    allow(calendar).to receive(:apply).and_return([:unknown])
    manual_start = first + (3 * 3600)
    manual_end = manual_start + (45 * 60)
    stored_period = [manual_start, manual_end]
    observed_period = stored_period.map { |time| time + 3600 }
    stored_slot = stored_period.map(&:iso8601).then { |values| %w[starts_at ends_at].zip(values).to_h }
    observed_slot = observed_period.map(&:iso8601).then { |values| %w[starts_at ends_at].zip(values).to_h }
    allow(calendar).to receive(:current_occurrence).and_return([:present, stored_period, '"manual"'])
    resolve_in_admin(execute(ready), "moved", actual_starts_at: manual_start.strftime("%Y-%m-%dT%H:%M"),
                                              actual_ends_at: manual_end.strftime("%Y-%m-%dT%H:%M"))
    expect(ticket).to include("slot_start" => stored_slot["starts_at"], "slot_end" => stored_slot["ends_at"],
                              "scheduling_event_etag" => nil, "scheduling_duration_minutes" => 30)
    expect(ticket.dig("booking_change", "result_etag")).to eq('"manual"')

    allow(calendar).to receive(:result_check)
      .with(anything, operation_id: ready.fetch("id"), destination: stored_period, etag: '"manual"',
                      manual: true, original: false).and_return([:different, observed_period], [:current])
    held = submit("begin_result", change: ready)
    expect(held).to include("status" => "rescheduled", "manual" => true, "actual_slot" => stored_slot,
                            "destination" => destination, "observed_slot" => observed_slot, "peer_delivery" => "held")
    expect(SlackNotifier).to have_received(:deliver).with(a_string_including("所有者が確認した日時",
                                                                             "配信前に取得した現在の日時", "14:00"))
    expect(submit("begin_result", change: ready)).to include("actual_slot" => stored_slot, "peer_delivery" => "sending")
    posted = slack_ts(10)
    expect(submit("result_sent", change: ready, message_id: posted)).to include("peer_delivery" => "sent")
    expect(ticket["booking_change_anchor"]).to include("destination" => stored_slot, "manual" => true)

    later = slack_ts(9)
    followup = observe(confirmation_message_id: posted, processed_through: later, evidence: [message(later)])
    expect(followup).to include("status" => "owner_review", "reason" => "duration_not_allowed")
    expect(calendar).to have_received(:apply).once
  end

  it "Webhook送信の開始記録後に応答を失った連絡を重複送信しない" do
    allow(SlackNotifier).to receive(:deliver).and_raise(Timeout::Error)
    clarify = observe("needs_clarification")
    expect(clarify).to include("status" => "needs_clarification", "owner_delivery" => "unknown")
    expect(submit("reconcile", change: clarify)).to eq(clarify)
    expect(observe("needs_clarification")).to eq(clarify)
    expect(SlackNotifier).to have_received(:deliver).once
  end

  it "後から送った通知が受付済みでも以前の未確定通知を保持し、次の操作にも引き継ぐ" do
    ready = select_slot(observe("reschedule_requested"))
    allow(SlackNotifier).to receive(:deliver).and_return(:unknown, :sent)
    allow(calendar).to receive_messages(apply: [:unknown], reconcile: [:confirmed, '"new"'])
    expect(execute(ready)).to include("status" => "unknown", "owner_delivery" => "unknown")
    result = submit("reconcile", change: ready)
    expect(result).to include("status" => "rescheduled", "owner_delivery" => "sent",
                              "owner_notice_pending_attention" => true)
    issues = SchedulingBookingChange.owner_notice_issues(ticket["booking_change"])
    expect(issues).to contain_exactly(a_hash_including("state" => "unknown", "text" => a_string_including("反映結果")))

    submit("begin_result", change: result)
    sent_id = slack_ts(10)
    expect(submit("result_sent", change: result, message_id: sent_id)).to include("peer_delivery" => "sent")
    later_reply = slack_ts(9)
    following = observe(confirmation_message_id: sent_id, processed_through: later_reply,
                        evidence: [message(later_reply)])
    expect(following.fetch("id")).not_to eq(result.fetch("id"))
    expect(SchedulingBookingChange.owner_notice_issues(ticket["booking_change"])).to eq(issues)
    expect(SlackNotifier).to have_received(:deliver).twice
  end

  it "次の依頼を始めた後に旧IDを再送しても一致した実行・照会・投稿確認だけに以前の結果を返す" do
    ready = select_slot(observe("reschedule_requested"))
    allow(calendar).to receive(:apply).and_return([:confirmed, '"new"'])
    result = execute(ready)
    submit("begin_result", change: result)
    posted = slack_ts(10)
    delivered = submit("result_sent", change: result, message_id: posted)

    later = slack_ts(9)
    following = observe(confirmation_message_id: posted, processed_through: later, evidence: [message(later)])
    expect(following).to include("status" => "ready", "original" => destination)
    allow(Time).to receive(:now).and_return(clock + 61)

    historical = delivered.except("evidence", "selection", "slots", "observed_slots")
    expect(execute(ready)).to eq(historical)
    expect(submit("reconcile", change: result)).to eq(historical)
    expect(submit("result_sent", change: result, message_id: posted)).to eq(historical)
    execute(ready, evidence: [message(slack_ts(39))])
    expect(last_response.status).to eq(409)
    execute(ready, offer_version: ready.fetch("offer_version") + 1)
    expect(last_response.status).to eq(409)
    submit("result_sent", change: result, message_id: later)
    expect(last_response.status).to eq(409)

    get path, { booking_change_intake: "1" }, auth
    expect(body.fetch("booking_change")).to eq(following)
    expect(body).not_to have_key("booking_change_receipts")
    expect(calendar).to have_received(:apply).once
    expect(SlackNotifier).to have_received(:deliver).once
  end
end
