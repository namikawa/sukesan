# frozen_string_literal: true

RSpec.describe SchedulingBookingService do
  subject(:service) { build_service }

  let(:now) { Time.local(2026, 6, 22, 8) }
  let(:starts_at) { Time.local(2026, 6, 22, 10) }
  let(:ends_at) { starts_at + (30 * 60) }
  let(:offered) { FreeSlotFinder::Slot.new(starts_at: starts_at, ends_at: ends_at) }
  let(:calendar) { instance_double(GoogleCalendarClient, list_events: []) }
  let(:event_etag) { '"initial-version"' }
  let(:edited_etag) { '"edited-version"' }
  let(:policy) { { "auto_confirm" => true, "allow_attendees" => true } }
  let(:settings) { SettingsStore::DEFAULT.merge(SchedulingPolicy::FIELD => policy) }
  let(:request_id) { issue_request }
  let(:token) { OpenSSL::HMAC.hexdigest("SHA256", SCHEDULING_REQUEST_ID_KEY, request_id) }
  let(:intent) do
    { "requester_name" => "依頼者", "title" => "打ち合わせ",
      "selected_starts" => [starts_at.getutc.iso8601], "attendees" => [], "send_invites" => false }
  end
  let(:conversation_intent) { intent.merge("conversation_id" => "original-conversation") }
  let(:window_intent) do
    intent.except("selected_starts").merge(
      "windows" => [{ "starts_at" => starts_at.getutc.iso8601, "ends_at" => (ends_at + 3600).getutc.iso8601 }]
    )
  end

  around do |example|
    Dir.mktmpdir("sukesan-scheduling-booking-") do |dir|
      @backend = FileTicketStore.new(cipher: TokenCipher.new("k" * 32), dir: dir)
      example.run
    end
  end

  before { allow(TicketStore).to receive(:backend).and_return(@backend) }

  def build_service(**overrides)
    options = { key_id: "key-id", settings: settings, calendar_client: calendar, connection_id: "connection-id",
                admin_email: "Owner@example.com", now: now }
    described_class.new(**options, **overrides)
  end

  def issue_request(issuer: service, end_date: starts_at.to_date, duration: 30, slots: [offered], windows: nil)
    issuer.issue(start_date: starts_at.to_date, end_date:, duration_minutes: duration, slots:, windows:)
  end

  def booking(subject = service, request: request_id, agreement: intent, &)
    subject.book(request_id: request, intent: agreement, &)
  end

  def ticket
    TicketStore.find_scheduling(token, now: now)
  end

  def google_event(id: ticket["event_id"], start: starts_at, finish: ends_at)
    { "id" => id, "status" => "confirmed", "start" => { "dateTime" => start.getutc.iso8601 },
      "end" => { "dateTime" => finish.getutc.iso8601 } }
  end

  def event_version_fields(etag = event_etag)
    { "etag" => etag, "organizer" => { "self" => true } }
  end

  def allow_create(fields = {})
    allow(calendar).to receive(:create_event) do |event, id:, **|
      google_event(id: id, start: event.starts_at, finish: event.ends_at).merge(fields)
    end
  end

  def untouched_calendar
    provider = -> { calendar }
    expect(provider).not_to receive(:call)
    provider
  end

  def record(id, at: now)
    TicketStore.find_scheduling(described_class.internal_token(id), now: at)
  end

  def leave_pending(agreement: intent)
    allow(calendar).to receive(:create_event).and_raise(Timeout::Error)
    allow(calendar).to receive(:get_event).and_return(nil)
    expect(booking(agreement: agreement)).to eq("status" => "unknown")
  end

  def advance_clock_after_pending(from:, to:)
    allow(Time).to receive(:now).and_return(from)
    allow(TicketStore).to receive(:update_scheduling!).and_wrap_original do |original, *args, **kwargs|
      updated = original.call(*args, **kwargs)
      allow(Time).to receive(:now).and_return(to) if kwargs[:attrs]["status"] == "scheduling_pending"
      updated
    end
  end

  it "依頼を発行し、同じキーだけが未試行の依頼を照会できる" do
    expect(calendar).not_to receive(:list_events)
    expect(request_id).to match(/\Aavailability_[0-9a-f-]+\z/)
    expect(ticket).to include("token" => token, "status" => "scheduling_query", "scheduling_key_id" => "key-id",
                              "scheduling_connection_id" => "connection-id")
    expect(service.lookup(request_id: request_id)).to eq("status" => "no_record")
    other_client = build_service(key_id: "different-key", calendar_client: untouched_calendar)
    expect { other_client.lookup(request_id: request_id) }.to raise_error(described_class::NotFound)
    expect { booking(other_client) }.to raise_error(described_class::NotFound)
    expect { service.lookup(request_id: "availability_#{SecureRandom.uuid}") }.to raise_error(described_class::NotFound)
    expect { service.lookup(request_id: token) }.to raise_error(described_class::NotFound)
  end

  it "24時間を迎えた未試行の依頼では新規予約を始めない" do
    expect(calendar).not_to receive(:list_events)
    request_id
    expired = build_service(now: now + 86_400)

    expect { booking(expired) }.to raise_error(described_class::NotFound)
  end

  it "会話からの予約照会は別の会話の紐付け依頼を確定結果として扱わない" do
    agreement = intent.merge("conversation_id" => "original-conversation")
    leave_pending(agreement: agreement)
    linked_id = issue_request
    expect(booking(request: linked_id, agreement: agreement)).to include("status" => "unknown")
    expect(record(linked_id)).to include("status" => "scheduling_linked")
    allow(calendar).to receive(:get_event).and_return(google_event)

    other_agreement = agreement.merge("conversation_id" => "another-conversation")
    expect(service.lookup(request_id: linked_id, intent: other_agreement))
      .to eq("status" => "conflict", "reason" => "content_mismatch")
    expect(service.lookup(request_id: linked_id, intent: agreement)).to include("status" => "confirmed")
  end

  it "固定鍵なしの候補検索IDは、固定鍵の有無にかかわらずストアを参照せず404にする" do
    expect(TicketStore).not_to receive(:backend)
    stub_const("SCHEDULING_BOOKING_ENABLED", false)
    read_only_id = issue_request
    expect(read_only_id).to match(/\Aavailability_[0-9a-f]{8}-[0-9a-f]{4}-8[0-9a-f]{3}-/)

    expect { service.lookup(request_id: read_only_id) }.to raise_error(described_class::NotFound)
    expect { booking(request: read_only_id) }.to raise_error(described_class::NotFound)
    expect { service.lookup(request_id: "availability_#{SecureRandom.uuid}") }.to raise_error(described_class::NotFound)

    stub_const("SCHEDULING_BOOKING_ENABLED", true)
    expect { service.lookup(request_id: read_only_id) }.to raise_error(described_class::NotFound)
    expect { booking(request: read_only_id) }.to raise_error(described_class::NotFound)
  end

  it "送信前に意図と選定枠を保存し、初回の確定と同時にGoogle予定の版を保存する" do
    agreement = conversation_intent.merge("attendees" => %w[Guest@example.com owner@example.com],
                                          "send_invites" => true)
    expect(calendar).to receive(:create_event).once do |event, id:, attendees:, send_updates:|
      expect(ticket).to include(
        "status" => "scheduling_pending", "attempted_at" => now.iso8601, "event_id" => id,
        "scheduling_intent" => agreement, "slot_start" => starts_at.iso8601, "slot_end" => ends_at.iso8601
      )
      expect(ticket).not_to have_key("scheduling_event_etag")
      expect(TicketStore.all(now: now)).to be_empty
      expect(event).to have_attributes(starts_at: starts_at, ends_at: ends_at)
      expect(attendees).to eq(%w[Owner@example.com Guest@example.com])
      expect(send_updates).to eq("all")
      google_event(id: id).merge(event_version_fields)
    end

    notifications = []
    result = booking(agreement: agreement) do |record|
      expect(ticket).to include("status" => "used", "scheduling_event_etag" => event_etag)
      notifications << record
    end
    expect(result).to eq(
      "status" => "confirmed", "booking_id" => "~#{MaskedAccessLogger.token_short_id(LOG_TOKEN_ID_KEY, token)}",
      "starts_at" => starts_at.iso8601, "ends_at" => ends_at.iso8601
    )
    expect(described_class.booking_id(request_id)).to eq(result["booking_id"])
    expect(notifications).to contain_exactly(
      include("token" => token, "requester" => "依頼者", "title" => "打ち合わせ", "status" => "used")
    )
    replay = agreement.merge("attendees" => %w[guest@example.com owner@example.com])
    expect(booking(agreement: replay) { raise "unexpected notification" }).to eq(result)
    expect(booking(agreement: agreement.merge("title" => "別の会議"))).to eq(
      "status" => "conflict", "reason" => "content_mismatch"
    )
    expect(calendar).to have_received(:list_events).once
  end

  {
    "ETagのない予定" => { "etag" => nil },
    "弱いETag" => { "etag" => 'W/"weak"' },
    "ワイルドカードのETag" => { "etag" => "*" },
    "引用符のないETag" => { "etag" => "unquoted" },
    "改行を含むETag" => { "etag" => "\"version\"\n" },
    "繰り返しの親予定" => { "recurrence" => ["RRULE:FREQ=WEEKLY"] },
    "繰り返しの個別回" => { "recurringEventId" => "recurring-parent" },
    "元の開始日時を持つ個別回" => { "originalStartTime" => { "dateTime" => "2026-06-22T01:00:00Z" } },
    "別カレンダーが主催する予定" => { "organizer" => { "self" => false } },
    "主催カレンダーが不明な予定" => { "organizer" => {} },
    "終了時刻が未指定の予定" => { "endTimeUnspecified" => true }
  }.each do |scenario, fields|
    it "#{scenario}の作成応答でも予約を確定してGoogle予定の版は保存しない" do
      allow_create(event_version_fields.merge(fields))
      expect(calendar).not_to receive(:get_event)

      expect(booking(agreement: conversation_intent)).to include("status" => "confirmed")
      expect(ticket).to include("status" => "used")
      expect(ticket).not_to have_key("scheduling_event_etag")
    end
  end

  it "会話を経由しない予約ではGoogle予定の版を保存しない" do
    allow_create(event_version_fields)

    expect(booking).to include("status" => "confirmed")
    expect(ticket).not_to have_key("scheduling_event_etag")
  end

  it "旧形式の確定済み会話予約に後日の照合でGoogle予定の版を補わない" do
    allow_create
    result = booking(agreement: conversation_intent)
    expect(result).to include("status" => "confirmed")

    fetched_event = google_event.merge(event_version_fields(edited_etag))
    allow(calendar).to receive(:get_event).with(ticket.fetch("event_id")).and_return(fetched_event)
    expect(service.lookup(request_id: request_id, check_calendar: true)).to eq(result)
    expect(booking(agreement: conversation_intent)).to eq(result)
    expect(ticket).not_to have_key("scheduling_event_etag")
  end

  it "確定後の照会でGoogle予定の版が変わっても初回確定時の版を保持する" do
    allow_create(event_version_fields)
    result = booking(agreement: conversation_intent)
    expect(result).to include("status" => "confirmed")

    fetched_event = google_event.merge(event_version_fields(edited_etag))
    allow(calendar).to receive(:get_event).with(ticket.fetch("event_id")).and_return(fetched_event)
    expect(service.lookup(request_id: request_id, check_calendar: true)).to eq(result)
    expect(ticket).to include("scheduling_event_etag" => event_etag)
  end

  it "明示した候補が埋まったら別の枠を使わない" do
    busy = GoogleSchedulingEvents::Event.new(starts_at: starts_at, ends_at: ends_at, all_day: false)
    allow(calendar).to receive(:list_events).and_return([busy])
    expect(calendar).not_to receive(:create_event)

    rejection = { "status" => "rejected", "reason" => "no_available_slot" }
    expect(booking).to eq(rejection)
    expect(service.lookup(request_id: request_id)).to eq(rejection)
  end

  it "個別選択に提示していない枠が混ざれば再検索もしない" do
    agreement = intent.merge("selected_starts" => [starts_at, ends_at].map { |time| time.getutc.iso8601 })
    expect(calendar).not_to receive(:list_events)

    expect(booking(agreement: agreement)).to eq("status" => "rejected", "reason" => "unoffered_slot")
  end

  it "許容時間帯では、初回候補検索の対象にならなかった第6営業日目の枠を選べる" do
    later = starts_at + (7 * 86_400)
    request = issue_request(end_date: later.to_date)
    agreement = intent.except("selected_starts").merge(
      "windows" => [{ "starts_at" => later.getutc.iso8601, "ends_at" => (later + (30 * 60)).getutc.iso8601 }]
    )
    allow_create

    expect(booking(request: request, agreement: agreement)).to include("status" => "confirmed",
                                                                       "starts_at" => later.iso8601)
  end

  it "検索窓と確定を許可された時間帯の共通部分で、空き枠を再計算する" do
    request = issue_request(windows: [[starts_at, ends_at + 1800]])
    agreement = window_intent.merge(
      "windows" => [{ "starts_at" => (starts_at - 3600).iso8601, "ends_at" => (ends_at + 3600).iso8601 }]
    )
    busy = GoogleSchedulingEvents::Event.new(starts_at:, ends_at:, all_day: false)
    allow(calendar).to receive(:list_events).and_return([busy])
    allow_create

    expect(booking(request:, agreement:)).to include(
      "status" => "confirmed", "starts_at" => ends_at.iso8601, "ends_at" => (ends_at + 1800).iso8601
    )
  end

  it "検索窓の外側や一部だけが検索窓に重なる枠を予約しない" do
    request = issue_request(windows: [[starts_at - 1800, starts_at + (15 * 60)]])
    expect(calendar).not_to receive(:create_event)

    expect(booking(request:, agreement: window_intent)).to eq("status" => "rejected", "reason" => "no_available_slot")
  end

  it "希望時間帯を含む第6営業日の合意でも、その日を検索窓との共通部分から調べ直す" do
    later = starts_at + (7 * 86_400)
    windows = [0, 1, 2, 3, 4, 7].map do |offset|
      shift = offset * 86_400
      [starts_at + shift, ends_at + shift]
    end
    request = issue_request(end_date: later.to_date, windows:)
    agreement = window_intent.merge(
      "windows" => [{ "starts_at" => later.iso8601, "ends_at" => (later + 3600).iso8601 }]
    )
    allow_create

    expect(booking(request:, agreement:)).to include("status" => "confirmed", "starts_at" => later.iso8601)
  end

  it "希望時間帯に収まっても、提示していない開始日時を個別指定で予約しない" do
    request = issue_request(windows: [[starts_at, ends_at + 1800]])
    agreement = intent.merge("selected_starts" => [ends_at.getutc.iso8601])
    expect(calendar).not_to receive(:list_events)
    expect(calendar).not_to receive(:create_event)

    expect(booking(request:, agreement:)).to eq("status" => "rejected", "reason" => "unoffered_slot")
  end

  it "保存した検索の時間帯が破損していれば、期間だけで再検索しない" do
    request = issue_request(windows: [[starts_at, ends_at]])
    saved = record(request)
    expect(calendar).not_to receive(:list_events)
    expect(calendar).not_to receive(:create_event)

    [nil, [], [{ "starts_at" => starts_at.iso8601, "ends_at" => "invalid" }]].each do |corrupt|
      allow(TicketStore).to receive(:find_scheduling)
        .with(saved.fetch("token"), now:).and_return(saved.merge("scheduling_search_windows" => corrupt))
      expect(booking(request:, agreement: window_intent)).to eq("status" => "unknown")
      expect(booking(request:, agreement: intent)).to eq("status" => "unknown")
    end
  end

  it "自動確定の停止を反映し、設定や連携先が変わっても確認済みの結果は見られる" do
    allow_create
    result = booking
    unavailable = build_service(
      settings: settings.merge(SchedulingPolicy::FIELD => { "auto_confirm" => false }), connection_id: "other-calendar",
      calendar_client: untouched_calendar, now: now + 86_400
    )

    expect(unavailable.lookup(request_id: request_id)).to eq(result)
    expect(booking(unavailable)).to eq(result)
    another_request = issue_request
    disabled = build_service(settings: settings.merge(SchedulingPolicy::FIELD => { "auto_confirm" => false }))
    expect(booking(disabled, request: another_request)).to eq("status" => "rejected", "reason" => "booking_disabled")
  end

  it "所要時間と参加者の制限を変更したら、既に発行した依頼も再確認する" do
    duration_policy = settings.merge(SchedulingPolicy::FIELD => policy.merge("durations" => [45]))
    duration_limited = build_service(settings: duration_policy, calendar_client: untouched_calendar)
    attendee_policy = settings.merge(SchedulingPolicy::FIELD => policy.merge("allow_attendees" => false))
    attendees_limited = build_service(settings: attendee_policy, calendar_client: untouched_calendar)
    agreement = intent.merge("attendees" => ["guest@example.com"])

    expect(booking(duration_limited)).to eq("status" => "rejected", "reason" => "duration_not_allowed")
    expect(booking(attendees_limited, request: issue_request, agreement: agreement)).to eq(
      "status" => "rejected", "reason" => "attendees_not_allowed"
    )
  end

  it "初回の新規予約でも元のGoogle連携との一致を必須にする" do
    reconnected = build_service(connection_id: "new-connection", calendar_client: untouched_calendar)

    expect(booking(reconnected)).to eq("status" => "rejected", "reason" => "calendar_changed")
  end

  it "Google連携を一時的に読めない未試行の依頼は保持し、読み込めるようになったら確定できる" do
    unavailable = build_service(connection_id: :unavailable, calendar_client: untouched_calendar)

    expect(booking(unavailable)).to eq("status" => "rejected", "reason" => "upstream_error")
    expect(ticket["status"]).to eq("scheduling_query")
    allow_create
    expect(booking).to include("status" => "confirmed")
    expect(unavailable.lookup(request_id: request_id)).to include("status" => "confirmed")
  end

  it "送信前の保留保存に失敗したら Google に書き込まない" do
    allow(TicketStore).to receive(:update_scheduling!).and_return(false)
    expect(calendar).not_to receive(:create_event)

    expect(booking).to eq("status" => "unknown")
    expect(ticket["status"]).to eq("scheduling_query")
  end

  it "再検索中に依頼の24時間が過ぎたら Google に書き込まない" do
    later = starts_at + 86_400
    agreement = intent.except("selected_starts").merge(
      "windows" => [{ "starts_at" => later.getutc.iso8601, "ends_at" => (later + (30 * 60)).getutc.iso8601 }]
    )
    request = issue_request(end_date: later.to_date)
    allow(Time).to receive(:now).and_return(now + 86_399)
    allow(calendar).to receive(:list_events) do
      allow(Time).to receive(:now).and_return(now + 86_400)
      []
    end
    expect(calendar).not_to receive(:create_event)

    expect(booking(build_service(now: nil), request: request, agreement: agreement)).to eq(
      "status" => "rejected", "reason" => "request_expired"
    )
  end

  it "保留の保存を待つ間に24時間が経過したら、Google送信に進まず拒否結果を残す" do
    next_day = starts_at + 86_400
    next_slot = FreeSlotFinder::Slot.new(starts_at: next_day, ends_at: ends_at + 86_400)
    request = issue_request(end_date: next_day.to_date, slots: [next_slot])
    agreement = intent.merge("selected_starts" => [next_day.getutc.iso8601])
    advance_clock_after_pending(from: now + 86_399, to: now + 86_400)
    expect(calendar).not_to receive(:create_event)
    expect(calendar).not_to receive(:get_event)

    rejection = { "status" => "rejected", "reason" => "request_expired" }
    expect(booking(build_service(now: nil), request: request, agreement: agreement)).to eq(rejection)
    expect(build_service(now: nil).lookup(request_id: request)).to eq(rejection)
  end

  it "保留の保存を待つ間に開始まで5分を切ったら、Google送信に進まず拒否結果を残す" do
    advance_clock_after_pending(from: starts_at - 300, to: starts_at - 299)
    expect(calendar).not_to receive(:create_event)
    expect(calendar).not_to receive(:get_event)

    rejection = { "status" => "rejected", "reason" => "no_available_slot" }
    expect(booking(build_service(now: nil))).to eq(rejection)
    expect(build_service(now: nil).lookup(request_id: request_id)).to eq(rejection)
  end

  it "依頼の保管先が読めない場合は新規予約せず結果不明を返す" do
    request_id
    allow(TicketStore).to receive(:find_scheduling).and_raise(IOError, "private bucket data")
    expect(calendar).not_to receive(:list_events)

    expect { expect(booking).to eq("status" => "unknown") }.to output(/IOError\n\z/).to_stderr
    expect { expect(service.lookup(request_id: request_id)).to eq("status" => "unknown") }
      .to output(/IOError\n\z/).to_stderr
  end

  it "送信後の確定保存に失敗したら照会で回復するまで成功を返さない" do
    allow_create(event_version_fields)
    allow(TicketStore).to receive(:update_scheduling!).and_wrap_original do |original, *args, **kwargs|
      kwargs[:from] == "scheduling_pending" ? false : original.call(*args, **kwargs)
    end

    expect(booking(agreement: conversation_intent) { raise "unexpected notification" }).to eq("status" => "unknown")
    expect(TicketStore.all(now: now)).to be_empty
    expect(ticket).not_to have_key("scheduling_event_etag")
    allow(TicketStore).to receive(:update_scheduling!).and_call_original
    fetched_event = google_event.merge(event_version_fields(edited_etag))
    allow(calendar).to receive(:get_event).with(ticket.fetch("event_id")).and_return(fetched_event)
    expect(service.lookup(request_id: request_id)).to include("status" => "confirmed")
    expect(ticket).not_to have_key("scheduling_event_etag")
    expect(calendar).to have_received(:create_event).once
  end

  [false, true].each do |immediate_lookup|
    confirmation = immediate_lookup ? "即時照合での確定" : "Google登録直後の確定"
    it "#{confirmation}の保存応答を失っても発行済みの同じ合意で招待を重ねない" do
      request_id
      duplicate = issue_request
      agreement = window_intent.merge("conversation_id" => "original-conversation",
                                      "attendees" => ["guest@example.test"], "send_invites" => true)
      allow(calendar).to receive(:create_event) do |_event, id:, **|
        raise Timeout::Error if immediate_lookup

        google_event(id: id).merge(event_version_fields)
      end
      allow(calendar).to receive(:get_event) { |id| google_event(id: id).merge(event_version_fields(edited_etag)) }
      allow(TicketStore).to receive(:update_scheduling!).and_wrap_original do |save, *args, **kwargs|
        stored = save.call(*args, **kwargs)
        next stored unless kwargs[:attrs]["status"] == "used"

        raise IOError unless immediate_lookup

        false
      end

      confirmations = []
      booking_service = build_service(on_confirmation: ->(id) { confirmations << id })
      created = []
      confirmed = booking(booking_service, agreement: agreement) { |result| created << result }
      expect(confirmed).to include("status" => "confirmed", "starts_at" => starts_at.iso8601)
      expect(created).to contain_exactly(include("status" => "used"))
      expect(ticket["status"]).to eq("used")
      expect(booking_service.lookup(request_id: request_id)).to eq(confirmed)
      allow(calendar).to receive(:list_events).and_return(
        [GoogleSchedulingEvents::Event.new(starts_at: starts_at, ends_at: ends_at, all_day: false)]
      )
      allow(TicketStore).to receive(:update_scheduling!).and_call_original
      expect(booking(booking_service, request: duplicate, agreement: agreement)).to eq(confirmed)
      if immediate_lookup
        expect(ticket).not_to have_key("scheduling_event_etag")
      else
        expect(ticket).to include("scheduling_event_etag" => event_etag)
      end
      expect(record(duplicate)).not_to have_key("scheduling_event_etag")
      expect(confirmations).to eq([confirmed.fetch("booking_id")])
      expect(calendar).to have_received(:create_event).with(
        anything, id: ticket.fetch("event_id"), attendees: ["Owner@example.com", "guest@example.test"],
                  send_updates: "all"
      ).once
      expect(calendar).to have_received(:create_event).once

      later = issue_request
      allow_create
      expect(booking(request: later, agreement: agreement)).to include(
        "status" => "confirmed", "booking_id" => described_class.booking_id(later), "starts_at" => ends_at.iso8601
      )
    end
  end

  { "読めない" => :unreadable, "別のイベントのIDが保存されている" => :different_event }.each do |scenario, failure|
    it "確定の保存応答を失い読み戻した記録が#{scenario}場合は結果不明を返す" do
      allow_create
      allow(TicketStore).to receive(:update_scheduling!).and_wrap_original do |save, *args, **kwargs|
        stored = save.call(*args, **kwargs)
        raise IOError if kwargs[:attrs]["status"] == "used"

        stored
      end
      allow(TicketStore).to receive(:find_scheduling).and_wrap_original do |read, *args, **kwargs|
        saved = read.call(*args, **kwargs)
        next saved unless saved&.fetch("status") == "used"
        raise IOError if failure == :unreadable

        saved.merge("event_id" => "other-event-id")
      end
      confirmation = ->(_id) { raise "unexpected confirmation" }
      booking_service = build_service(on_confirmation: confirmation)

      expect(booking(booking_service) { raise "unexpected notification" }).to eq("status" => "unknown")
      expect(calendar).to have_received(:create_event).once
    end
  end

  it "送信タイムアウトの後はイベントが見つからなくても再作成せず、日時の一致でのみ回復する" do
    expect(calendar).to receive(:create_event).once.and_raise(Timeout::Error)
    allow(calendar).to receive(:get_event).and_return(nil)

    expect(booking(agreement: conversation_intent)).to eq("status" => "unknown")
    expect(ticket["status"]).to eq("scheduling_pending")
    expect(booking(agreement: conversation_intent)).to eq("status" => "unknown")
    id = ticket.fetch("event_id")
    different_events = [google_event(start: starts_at + 1), google_event(id: "other-id"),
                        google_event.merge("status" => "cancelled")]
    fetched_event = google_event.merge(event_version_fields)
    allow(calendar).to receive(:get_event).with(id).and_return(*different_events, fetched_event)
    different_events.size.times { expect(service.lookup(request_id: request_id)).to eq("status" => "unknown") }
    expect(service.lookup(request_id: request_id)).to include("status" => "confirmed")
    expect(ticket["status"]).to eq("used")
    expect(ticket).not_to have_key("scheduling_event_etag")
  end

  it "作成結果の再照合で主催者を確かめられない予定は変更用の版を保存しない" do
    expect(calendar).to receive(:create_event).once.and_raise(Timeout::Error)
    allow(calendar).to receive(:get_event) do |id|
      google_event(id:).merge(event_version_fields, "organizer" => { "self" => false })
    end

    expect(booking(agreement: conversation_intent)).to include("status" => "confirmed")
    expect(ticket).not_to have_key("scheduling_event_etag")
  end

  it "同じ内容の再送で保留中の予約を確認できても通知しない" do
    expect(calendar).to receive(:create_event).once.and_raise(Timeout::Error)
    allow(calendar).to receive(:get_event).and_return(nil)
    expect(booking).to eq("status" => "unknown")
    allow(calendar).to receive(:get_event).with(ticket.fetch("event_id")).and_return(google_event)

    provider = -> { calendar }
    allow(provider).to receive(:call).and_call_original
    replay = build_service(calendar_client: provider)
    expect(booking(replay, agreement: intent.merge("title" => "別の依頼"))).to include("status" => "conflict")
    expect(provider).not_to have_received(:call)
    expect(booking(replay) { raise "unexpected notification" }).to include("status" => "confirmed")
    expect(provider).to have_received(:call).once
  end

  it "新しい依頼IDで同じ保留を再送すると原本を照合し、元の試行から30日間その結果を返す" do
    leave_pending(agreement: intent.merge("attendees" => ["Guest@example.com"]))
    later = now + 3600
    issuer = build_service(now: later)
    duplicate = issue_request(issuer: issuer)
    agreement = intent.merge("attendees" => ["guest@example.com"])
    expect(calendar).not_to receive(:create_event)
    allow(calendar).to receive(:get_event).with(ticket.fetch("event_id")) do
      expect(record(duplicate, at: later)).to include(
        "status" => "scheduling_linked", "scheduling_linked_token" => token, "attempted_at" => now.iso8601
      )
      expect(TicketStore.scheduling_pending(now: later).map { |item| item["token"] }).to eq([token])
      expect(TicketStore.all(now: later)).to be_empty
      google_event
    end

    result = booking(issuer, request: duplicate, agreement: agreement) { raise "unexpected notification" }
    expect(result).to include("status" => "confirmed", "booking_id" => described_class.booking_id(request_id))
    expect(TicketStore.all(now: later).map { |item| item["token"] }).to eq([token])
    almost_expired = build_service(now: now + (30 * 86_400) - 1)
    expect(almost_expired.lookup(request_id: duplicate)).to eq(result)
    expect(booking(almost_expired, request: duplicate, agreement: agreement)).to eq(result)
    expect(booking(issuer, request: duplicate, agreement: intent)).to include("status" => "conflict")
    linked_token = record(duplicate, at: later).fetch("token")
    attrs = { "status" => "used" }
    edited = TicketStore.update_scheduling!(linked_token, from: "scheduling_linked", attrs: attrs, now: later)
    expect(edited).to be(false)
    expect(TicketStore.cancel_booking!(token, now: later)).to be_a(Hash)
    expect(issuer.lookup(request_id: duplicate)).to eq(result.merge("status" => "cancelled", "google_deleted" => false))
    expired = build_service(now: now + (30 * 86_400))
    expect { expired.lookup(request_id: duplicate) }.to raise_error(described_class::NotFound)
  end

  it "再検索の後に原本だけ先に確定しても、元の結果を返して再招待しない" do
    wide = intent.except("selected_starts").merge(
      "windows" => [{ "starts_at" => starts_at.getutc.iso8601, "ends_at" => (ends_at + 1800).getutc.iso8601 }],
      "attendees" => ["Guest@example.com"], "send_invites" => true
    )
    leave_pending(agreement: wide)
    next_slot = FreeSlotFinder::Slot.new(starts_at: ends_at, ends_at: ends_at + 1800)
    duplicate = issue_request(slots: [next_slot])
    candidate = record(duplicate).fetch("scheduling_pending_references")
    expect(candidate.values).to eq([{ "token" => token, "attempted_at" => now.iso8601 }])
    allow(calendar).to receive(:get_event).with(ticket.fetch("event_id")).and_return(google_event)
    result = service.lookup(request_id: request_id)
    expect(result).to include("status" => "confirmed")
    expect(calendar).not_to receive(:get_event)
    expect(calendar).not_to receive(:create_event)

    window = wide.fetch("windows").first.to_a.reverse.to_h
    same_intent = wide.merge("attendees" => ["guest@example.com"], "windows" => [window])
    expect(booking(request: duplicate, agreement: same_intent)).to eq(result)
    expect(service.lookup(request_id: duplicate)).to eq(result)
    expect(record(duplicate)).not_to have_key("scheduling_pending_references")
  end

  it "再検索後に原本が取り消された場合は、新しい依頼IDにも元の取消結果を返す" do
    leave_pending
    duplicate = issue_request
    allow(calendar).to receive(:get_event).with(ticket.fetch("event_id")).and_return(google_event)
    confirmed = service.lookup(request_id: request_id)
    TicketStore.cancel_booking!(token, now: now)
    attrs = { "status" => "cancelled", "google_deleted" => true }
    TicketStore.update_scheduling!(token, from: "cancelled", attrs: attrs, now: now)
    expect(calendar).not_to receive(:create_event)

    expect(booking(request: duplicate)).to eq(confirmed.merge(attrs))
  end

  it "発行後にできた保留中の元依頼も見つけて紐付ける" do
    duplicate = issue_request
    leave_pending
    allow(calendar).to receive(:get_event).with(ticket.fetch("event_id")).and_return(google_event)
    expect(calendar).not_to receive(:create_event)

    expect(booking(request: duplicate)).to include(
      "status" => "confirmed", "booking_id" => described_class.booking_id(request_id)
    )
  end

  it "紐付けに失敗していた依頼にも、後から確認した元の予約を返して招待を重ねない" do
    agreement = intent.except("selected_starts").merge(
      "windows" => [{ "starts_at" => starts_at.getutc.iso8601, "ends_at" => (ends_at + 1800).getutc.iso8601 }],
      "attendees" => ["guest@example.test"], "send_invites" => true
    )
    duplicate = issue_request
    leave_pending(agreement: agreement)
    expect(calendar).to have_received(:create_event).with(
      anything, id: ticket.fetch("event_id"), attendees: ["Owner@example.com", "guest@example.test"],
                send_updates: "all"
    ).once
    allow(TicketStore).to receive(:update_scheduling!).and_return(false)
    expect(booking(request: duplicate, agreement: agreement)).to eq("status" => "unknown")
    expect(service.lookup(request_id: duplicate)).to eq("status" => "no_record")
    allow(TicketStore).to receive(:update_scheduling!).and_call_original

    allow(calendar).to receive(:get_event).with(ticket.fetch("event_id")).and_return(google_event)
    result = service.lookup(request_id: request_id)
    expect(result).to include("status" => "confirmed", "starts_at" => starts_at.iso8601)
    later_request = issue_request
    expect(record(later_request)["created_at"]).to eq(record(duplicate)["created_at"])
    expect(record(later_request)).not_to have_key("scheduling_pending_references")
    expect(service.lookup(request_id: duplicate)).to eq("status" => "no_record")
    allow(calendar).to receive(:list_events).and_return(
      [GoogleSchedulingEvents::Event.new(starts_at: starts_at, ends_at: ends_at, all_day: false)]
    )
    expect(calendar).not_to receive(:create_event)

    expect(booking(request: duplicate, agreement: agreement)).to eq(result)
    expect(service.lookup(request_id: duplicate)).to eq(result)
  end

  it "参照の一部を保存できなければ保留を維持し、再試行で確定しても別の合意を受け付ける" do
    first_query = issue_request
    failing_query = issue_request
    leave_pending
    allow(calendar).to receive(:get_event).with(ticket.fetch("event_id")).and_return(google_event)
    allow(TicketStore).to receive(:remember_scheduling_reference!).and_wrap_original do |save, *args, **options|
      raise IOError if args.first == described_class.internal_token(failing_query)

      save.call(*args, **options)
    end
    expect(service.lookup(request_id: request_id)).to eq("status" => "unknown")
    expect(ticket["status"]).to eq("scheduling_pending")
    reference = record(first_query).fetch("scheduling_pending_references")
    expect(reference.values).to eq([{ "token" => token, "attempted_at" => now.iso8601 }])
    expect(record(failing_query)).not_to have_key("scheduling_pending_references")

    allow(TicketStore).to receive(:remember_scheduling_reference!).and_call_original
    confirmed = service.lookup(request_id: request_id)
    expect(confirmed).to include("status" => "confirmed")
    expect(record(first_query).fetch("scheduling_pending_references")).to eq(reference)
    expect(record(failing_query).fetch("scheduling_pending_references")).to eq(reference)
    allow_create
    expect(booking(request: first_query, agreement: intent.merge("title" => "別件"))).to include(
      "status" => "confirmed", "booking_id" => described_class.booking_id(first_query)
    )
    expect(booking(request: failing_query)).to eq(confirmed)
  end

  it "元の期限を過ぎた後に初めて一致する予約を試しても、その依頼も元の期限で失効する" do
    window_end = (ends_at + (35 * 86_400)).getutc.iso8601
    agreement = intent.except("selected_starts").merge(
      "windows" => [{ "starts_at" => starts_at.getutc.iso8601, "ends_at" => window_end }]
    )
    leave_pending(agreement: agreement)
    deadline = now + TicketStatus::SCHEDULING_RESULT_TTL
    later_day = deadline.to_date + 1
    duplicate = build_service(now: deadline - 1).issue(
      start_date: later_day, end_date: later_day, duration_minutes: 30, slots: []
    )
    expired = build_service(now: deadline)
    expect { expired.lookup(request_id: request_id) }.to raise_error(described_class::NotFound)
    expect(calendar).not_to receive(:create_event)
    expect(calendar).not_to receive(:get_event)

    expect { booking(expired, request: duplicate, agreement: agreement) }.to raise_error(described_class::NotFound)
    expect { expired.lookup(request_id: duplicate) }.to raise_error(described_class::NotFound)
    expect { booking(expired, request: duplicate, agreement: agreement) }.to raise_error(described_class::NotFound)
    duplicate_token = described_class.internal_token(duplicate)
    expired_link = TicketStore.find_scheduling(duplicate_token, now: deadline, include_expired: true)
    expect(expired_link).to include(
      "status" => "scheduling_linked", "attempted_at" => now.iso8601, "scheduling_linked_token" => token
    )
  end

  it "旧形式の参照は原本が読めるまで再登録せず、原本の期限が判明したらその期限を引き継ぐ" do
    leave_pending
    deadline = now + TicketStatus::SCHEDULING_RESULT_TTL
    allow(TicketStore).to receive(:create_scheduling!).and_wrap_original do |save, key, attrs:, now:|
      refs = attrs.fetch("scheduling_pending_references").transform_values { |entry| entry.fetch("token") }
      save.call(key, attrs: attrs.merge("scheduling_pending_references" => refs), now: now)
    end
    duplicate = issue_request(issuer: build_service(now: deadline - 1))
    expired = build_service(now: deadline)
    allow(TicketStore).to receive(:find_scheduling).and_call_original
    allow(TicketStore).to receive(:find_scheduling).with(token, now: deadline, include_expired: true).and_return(nil)
    expect(calendar).not_to receive(:create_event)
    expect(calendar).not_to receive(:get_event)

    expect(booking(expired, request: duplicate)).to eq("status" => "unknown")
    expect(booking(expired, request: duplicate)).to eq("status" => "unknown")
    allow(TicketStore).to receive(:find_scheduling).with(token, now: deadline, include_expired: true).and_call_original
    expect { booking(expired, request: duplicate) }.to raise_error(described_class::NotFound)
    expect { expired.lookup(request_id: duplicate) }.to raise_error(described_class::NotFound)
  end

  it "原本を読み込む間に期限を迎えたら、新しい依頼も同じ期限で失効する" do
    leave_pending
    deadline = now + TicketStatus::SCHEDULING_RESULT_TTL
    duplicate = issue_request(issuer: build_service(now: deadline - 1))
    allow(Time).to receive(:now).and_return(deadline - 1)
    allow(TicketStore).to receive(:find_scheduling).and_call_original
    allow(TicketStore).to receive(:find_scheduling).with(token, now: deadline - 1) do
      allow(Time).to receive(:now).and_return(deadline)
      nil
    end
    expiring = build_service(now: nil)
    expect(calendar).not_to receive(:create_event)
    expect(calendar).not_to receive(:get_event)

    expect { booking(expiring, request: duplicate) }.to raise_error(described_class::NotFound)
    expect { expiring.lookup(request_id: duplicate) }.to raise_error(described_class::NotFound)
  end

  it "発行時に見つけた元依頼の記録が読めなければ、同じ合意の予定を作らない" do
    leave_pending
    duplicate = issue_request
    allow(TicketStore).to receive(:find_scheduling).and_call_original
    allow(TicketStore).to receive(:find_scheduling).with(token, now: now).and_return(nil)
    expect(calendar).not_to receive(:create_event)
    expect(calendar).not_to receive(:get_event)

    expect(booking(request: duplicate)).to eq("status" => "unknown")
    expect(booking(request: duplicate)).to eq("status" => "unknown")
  end

  it "再検索の時点で確認済みだった予約は、別の依頼の確定と照会を妨げない" do
    allow_create
    original = booking
    duplicate = issue_request
    expect(record(duplicate)).not_to have_key("scheduling_pending_references")

    expect(booking(request: duplicate)).to include(
      "status" => "confirmed", "booking_id" => described_class.booking_id(duplicate)
    )
    expect(original["booking_id"]).not_to eq(described_class.booking_id(duplicate))
  end

  it "原本の枠が新しい依頼の検索期間外なら結果を流用せず、新しい登録も止める" do
    wide = intent.except("selected_starts").merge(
      "windows" => [{ "starts_at" => starts_at.getutc.iso8601, "ends_at" => (ends_at + 86_400).getutc.iso8601 }]
    )
    leave_pending(agreement: wide)
    next_date = starts_at.to_date + 1
    duplicate = service.issue(start_date: next_date, end_date: next_date, duration_minutes: 30, slots: [])
    expect(calendar).not_to receive(:create_event)
    expect(calendar).not_to receive(:get_event)

    conflict = { "status" => "conflict", "reason" => "original_outside_search" }
    expect(booking(request: duplicate, agreement: wide)).to eq(conflict)
    expect(record(duplicate)).to include("status" => "scheduling_linked", "scheduling_link_outside_search" => true)
    expect(service.lookup(request_id: duplicate)).to eq(conflict)
    expect(booking(request: duplicate, agreement: wide)).to eq(conflict)
    expect(ticket["status"]).to eq("scheduling_pending")
  end

  it "原本の枠が新しい依頼の希望時間帯に全体で収まらなければ、同日でも競合を返す" do
    leave_pending(agreement: window_intent)
    duplicate = issue_request(slots: [], windows: [[starts_at + 900, ends_at + 1800]])
    expect(calendar).not_to receive(:create_event)
    expect(calendar).not_to receive(:get_event)

    conflict = { "status" => "conflict", "reason" => "original_outside_search" }
    expect(booking(request: duplicate, agreement: window_intent)).to eq(conflict)
    expect(service.lookup(request_id: duplicate)).to eq(conflict)
  end

  it "原本の枠が新しい希望時間帯にも収まれば、元の記録で予約結果を照会する" do
    leave_pending(agreement: window_intent)
    duplicate = issue_request(slots: [], windows: [[starts_at, ends_at]])
    allow(calendar).to receive(:get_event).with(ticket.fetch("event_id")).and_return(google_event)
    expect(calendar).not_to receive(:create_event)

    confirmed = booking(request: duplicate, agreement: window_intent)
    expect(confirmed).to include("status" => "confirmed", "starts_at" => starts_at.iso8601)
    expect(service.lookup(request_id: duplicate)).to eq(confirmed)
  end

  it "原本にアクセスできなくても紐付けた依頼で再送信せず、照会と同じ内容の再送を結果不明とする" do
    leave_pending
    duplicate = issue_request
    unavailable = build_service(connection_id: :unavailable, calendar_client: untouched_calendar)
    expect(booking(unavailable, request: duplicate)).to eq("status" => "unknown")
    expect(record(duplicate)).to include("status" => "scheduling_linked")

    allow(TicketStore).to receive(:find_scheduling).and_call_original
    allow(TicketStore).to receive(:find_scheduling).with(token, now: now).and_return(nil)
    expect(calendar).not_to receive(:get_event)
    expect(calendar).not_to receive(:create_event)
    expect(service.lookup(request_id: duplicate)).to eq("status" => "unknown")
    expect(booking(request: duplicate)).to eq("status" => "unknown")
  end

  it "原本との紐付けを保存できなければ、Googleへの照会も新規送信も行わない" do
    leave_pending
    duplicate = issue_request
    allow(TicketStore).to receive(:update_scheduling!).and_return(false)
    expect(calendar).not_to receive(:get_event)
    expect(calendar).not_to receive(:create_event)

    expect(booking(request: duplicate)).to eq("status" => "unknown")
    expect(record(duplicate)["status"]).to eq("scheduling_query")
  end

  it "保留中の依頼を厳密に読み取れなければ、空き検索と送信を止める" do
    request_id
    allow(TicketStore).to receive(:scheduling_pending).and_raise(IOError, "private bucket data")
    expect(calendar).not_to receive(:list_events)
    expect(calendar).not_to receive(:create_event)

    expect { expect(booking).to eq("status" => "unknown") }.to output(/IOError\n\z/).to_stderr
  end

  [
    ["発行キー", { key_id: "different-key" }, 30, {}],
    ["Google連携", { connection_id: "different-connection" }, 30, {}],
    ["所要時間", {}, 45, {}],
    ["合意した件名", {}, 30, { "title" => "別の予定" }]
  ].each do |difference, identity, duration, details|
    it "#{difference}が違う場合は別依頼として扱う" do
      leave_pending(agreement: window_intent)
      issuer = build_service(**identity)
      independent = issue_request(issuer: issuer, duration: duration)
      allow_create

      booked = booking(issuer, request: independent, agreement: window_intent.merge(details))
      expected_start = identity.key?(:connection_id) ? starts_at : ends_at
      expect(booked).to include(
        "status" => "confirmed", "booking_id" => described_class.booking_id(independent),
        "starts_at" => expected_start.iso8601
      )
      expect(ticket["status"]).to eq("scheduling_pending")
    end
  end

  it "元のGoogle連携に戻せない保留依頼は結果不明のまま残す" do
    expect(calendar).to receive(:create_event).once.and_raise(Timeout::Error)
    allow(calendar).to receive(:get_event).and_return(nil)
    booking
    reconnected = build_service(connection_id: "different", calendar_client: untouched_calendar)

    expect(reconnected.lookup(request_id: request_id)).to eq("status" => "unknown")
    expect(booking(reconnected)).to eq("status" => "unknown")
    expect(ticket["status"]).to eq("scheduling_pending")
  end

  it "イベントID競合では保存済みのイベントだけを照合して初回の成功を通知する" do
    expect(calendar).to receive(:create_event).once.and_raise(GoogleCalendarClient::Conflict)
    expect(calendar).to receive(:get_event).once do |id|
      expect(id).to eq(ticket.fetch("event_id"))
      google_event(id: id).merge(event_version_fields(edited_etag))
    end

    expect { |notification| booking(agreement: conversation_intent, &notification) }
      .to yield_with_args(include("status" => "used"))
    expect(ticket).not_to have_key("scheduling_event_etag")
  end

  it "Googleの明確な拒否は終端状態として残し、後続の照会でイベント取得を行わない" do
    response = instance_double(OAuth2::Response, status: 400, parsed: nil, body: "private upstream response")
    expect(calendar).to receive(:create_event).once.and_raise(OAuth2::Error.new(response))
    expect(calendar).not_to receive(:get_event)

    rejection = { "status" => "rejected", "reason" => "upstream_rejected" }
    expect { expect(booking).to eq(rejection) }.to output(/OAuth2::Error\n\z/).to_stderr
    expect(booking).to eq(rejection)
    expect(service.lookup(request_id: request_id)).to eq(rejection)
  end

  it "取消後の照会にはGoogleの削除確認の有無を含め、予定を再作成しない" do
    allow_create
    booked = booking
    expect(TicketStore.cancel_booking!(token, now: now)).to be_a(Hash)
    cancelled = booked.merge("status" => "cancelled", "google_deleted" => false)
    expect(service.lookup(request_id: request_id)).to eq(cancelled)
    deleted = { "status" => "cancelled", "google_deleted" => true }
    TicketStore.update_scheduling!(token, from: "cancelled", attrs: deleted, now: now)
    expect(booking).to eq(cancelled.merge(deleted))
    expect(calendar).to have_received(:create_event).once
  end
end
