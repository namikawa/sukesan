# frozen_string_literal: true

RSpec.describe "日程調整専用 API での予約と結果照会" do
  let(:date) { future_business_day }
  let(:slot) { "#{date}T09:00:00+09:00" }
  let(:key) { "s" * 64 }
  let(:normal_key) { "w" * 64 }
  let(:auth) { { "HTTP_AUTHORIZATION" => "Bearer #{key}", "CONTENT_TYPE" => "application/json" } }
  let(:events) { "https://www.googleapis.com/calendar/v3/calendars/primary/events" }
  let(:book_path) { "/api/v1/scheduling/bookings" }
  let(:account) { { "access_token" => "test-only", "expires_at" => 4_102_444_800 } }
  let(:inserted) do
    stub_request(:post, events).with(query: { "sendUpdates" => "none" }).to_return do |request|
      payload = JSON.parse(request.body).slice("id", "start", "end")
      { status: 200, headers: { "Content-Type" => "application/json" }, body: JSON.generate(payload) }
    end
  end

  before do
    SettingsStore.save(
      "scheduling_api_keys" => { "MCP" => { "id" => "first", "digest" => Digest::SHA256.hexdigest(key) } },
      "api_keys" => { "通常" => { "scope" => "write", "digest" => Digest::SHA256.hexdigest(normal_key) } },
      "scheduling_policy" => { "auto_confirm" => true }
    )
    TokenStore.save(account)
    stub_request(:get, events).with(query: hash_including("singleEvents" => "true"))
                              .to_return(status: 200, body: '{"items":[]}')
  end

  def issue
    get "/api/v1/scheduling/availability", { start_date: date.iso8601, end_date: date.iso8601, duration_minutes: 30 },
        auth
    expect(last_response.status).to eq(200)
    JSON.parse(last_response.body).fetch("request_id")
  end

  def book(id, overrides = {})
    input = { request_id: id, requester_name: "依頼者", title: "相談", selected_starts: [slot] }
    post book_path, JSON.generate(input.merge(overrides)), auth
    JSON.parse(last_response.body)
  end

  def lookup(id)
    get "/api/v1/scheduling/requests/#{id}", {}, auth
    JSON.parse(last_response.body)
  end

  def cancel(id)
    post "/api/v1/bookings/#{id}/cancel", "{}", auth.merge("HTTP_AUTHORIZATION" => "Bearer #{normal_key}")
  end

  def fail_next_directory_sync
    failed = false
    allow_any_instance_of(File).to receive(:fsync).and_wrap_original do |sync|
      if sync.receiver.path == TestEnvironment::TICKETS_DIR && !failed
        failed = true
        raise Errno::EIO
      end
      sync.call
    end
  end

  it "再起動前の鍵で保存されたファイルがあっても照会専用の検索は候補を返す" do
    previous_store = FileTicketStore.new(cipher: TokenCipher.new("x" * 32), dir: TestEnvironment::TICKETS_DIR)
    previous_store.create
    stub_const("SCHEDULING_BOOKING_ENABLED", false)
    id = issue
    result = JSON.parse(last_response.body)
    expect(result.fetch("query_only")).to be(true)
    expect(result.fetch("slots")).not_to be_empty

    stub_const("SCHEDULING_BOOKING_ENABLED", true)
    lookup(id)
    expect(last_response.status).to eq(404)
    book(id)
    expect(last_response.status).to eq(404)
    expect(a_request(:post, /googleapis/)).not_to have_been_made
  end

  it "固定鍵に切り替えたあとに旧鍵の記録を読めなくても、照会専用で候補を返す" do
    previous_store = FileTicketStore.new(cipher: TokenCipher.new("x" * 32), dir: TestEnvironment::TICKETS_DIR)
    previous_store.create
    id = issue

    expect(JSON.parse(last_response.body)).to include("query_only" => true, "reason" => "booking_unavailable")
    expect(JSON.parse(last_response.body).fetch("slots")).not_to be_empty
    expect(id).to match(/\Aavailability_[0-9a-f]{8}-[0-9a-f]{4}-8/)
    lookup(id)
    expect(last_response.status).to eq(404)
    book(id)
    expect(last_response.status).to eq(404)
    expect(a_request(:post, /googleapis/)).not_to have_been_made
  end

  it "依頼の保存を確認できなければ、復旧後も予約に使えない照会専用IDを返す" do
    allow(TicketStore).to receive(:create_scheduling!).and_wrap_original do |save, *args, **kwargs|
      save.call(*args, **kwargs)
      raise IOError
    end
    id = issue
    result = JSON.parse(last_response.body)
    expect(result).to include("query_only" => true, "reason" => "booking_unavailable")
    expect(result.fetch("slots")).not_to be_empty
    expect(id).to match(/\Aavailability_[0-9a-f]{8}-[0-9a-f]{4}-8/)

    allow(TicketStore).to receive(:create_scheduling!).and_call_original
    lookup(id)
    expect(last_response.status).to eq(404)
    book(id)
    expect(last_response.status).to eq(404)
    issue
    expect(JSON.parse(last_response.body)).to include("query_only" => false, "reason" => nil)
    expect(a_request(:post, /googleapis/)).not_to have_been_made
  end

  it "送信前の保留記録のディレクトリ同期に失敗したら、再送しても Google に作成を要求しない" do
    inserted
    stub_request(:get, %r{googleapis\.com/calendar/v3/calendars/primary/events/\w+$}).to_return(status: 404)
    id = issue
    fail_next_directory_sync

    expect(book(id)).to include("status" => "unknown")
    expect(TicketStore.scheduling_pending).to contain_exactly(
      a_hash_including("status" => "scheduling_pending", "token" => SchedulingBookingService.internal_token(id))
    )
    expect(book(id)).to include("status" => "unknown")
    expect(inserted).not_to have_been_requested
  end

  it "初回の確定では監査と通知を行い、再照会と再送で重ねない" do
    inserted
    allow(AuditLog).to receive(:record)
    allow(SlackNotifier).to receive(:notify)
    id = issue
    confirmed = book(id)
    expect(last_response.status).to eq(201)
    expect(confirmed).to include("status" => "confirmed")
    expect(lookup(id)).to eq(confirmed)
    expect(book(id)).to eq(confirmed)
    expect(last_response.status).to eq(200)

    target = "#{confirmed.fetch('booking_id')} via=api:MCP status=confirmed"
    expect(AuditLog).to have_received(:record).with(:scheduling_booking, ip: anything, target: target).once
    expect(SlackNotifier).to have_received(:notify).once
    expect(inserted).to have_been_requested.once
  end

  it "短縮 ID が重なった場合はどちらの予定も取り消さない" do
    inserted
    id = issue
    confirmed = book(id)
    TicketStore.create
    allow(MaskedAccessLogger).to receive(:token_short_id).and_return(confirmed.fetch("booking_id").delete_prefix("~"))

    cancel(confirmed.fetch("booking_id"))
    expect(last_response.status).to eq(409)
    expect(JSON.parse(last_response.body).dig("error", "code")).to eq("ambiguous_id")
    expect(lookup(id)["status"]).to eq("confirmed")
    expect(a_request(:delete, /googleapis/)).not_to have_been_made
  end

  it "Google の削除後に確認の保存が失敗しても、取消済みと保存失敗を応答・通知する" do
    inserted
    id = issue
    confirmed = book(id)
    removed = stub_request(:delete, %r{googleapis\.com/calendar/v3/calendars/primary/events/\w+})
              .with(query: { "sendUpdates" => "none" }).to_return(status: 204)
    allow(TicketStore).to receive(:update_scheduling!).and_raise(IOError)
    allow(AuditLog).to receive(:record)
    allow(SlackNotifier).to receive(:notify)

    cancel(confirmed.fetch("booking_id"))
    expect(last_response.status).to eq(200)
    expect(JSON.parse(last_response.body)).to include("status" => "cancelled", "event_deleted" => true,
                                                      "deletion_recorded" => false)
    audit_target = a_string_including("deletion_recorded=false")
    expect(AuditLog).to have_received(:record).with(:booking_cancelled, ip: anything, target: audit_target)
    expect(SlackNotifier).to have_received(:notify).with(a_string_including("削除済み", "保存に失敗"))
    expect(lookup(id)).to include("status" => "cancelled", "google_deleted" => false)
    cancel(confirmed.fetch("booking_id"))
    expect(last_response.status).to eq(409)
    expect(removed).to have_been_requested.once
  end

  it "Google 連携情報の読み取り障害が復旧すると同じ ID で予約できる" do
    inserted
    id = issue
    storage_path = TestEnvironment::TOKEN_PATHS.fetch(:google)
    allow(File).to receive(:read).and_call_original
    allow(File).to receive(:read).with(storage_path).and_raise(Errno::EIO)
    expect(book(id)).to include("status" => "rejected", "reason" => "upstream_error")
    expect(lookup(id)).to include("status" => "no_record")
    expect(a_request(:post, /googleapis/)).not_to have_been_made
    allow(File).to receive(:read).with(storage_path).and_call_original

    expect(book(id)).to include("status" => "confirmed")
    expect(inserted).to have_been_requested.once
  end

  { "連携情報の読み取り" => 1, "トークン更新時の再読み取り" => 2 }.each do |stage, failed_read|
    it "取消前の#{stage}に失敗したときは予約を保ち、復旧後に同じ ID で一度だけ削除する" do
      inserted
      id = issue
      target = book(id).fetch("booking_id")
      saved = TokenStore.load!
      TokenStore.save(saved.merge("expires_at" => 0, "refresh_token" => "test-refresh")) if failed_read == 2
      storage_path = TestEnvironment::TOKEN_PATHS.fetch(:google)
      reads = 0
      allow(File).to receive(:read).and_call_original
      allow(File).to receive(:read).with(storage_path).and_wrap_original do |read, *args|
        reads += 1
        raise Errno::EIO if reads == failed_read

        read.call(*args)
      end
      removed = stub_request(:delete, %r{googleapis\.com/calendar/v3/calendars/primary/events/\w+})
                .with(query: { "sendUpdates" => "none" }).to_return(status: 204)
      cancel(target)
      expect(last_response.status).to eq(503)
      expect(JSON.parse(last_response.body).dig("error", "code")).to eq("calendar_read_unavailable")
      TokenStore.save(saved) if failed_read == 2
      expect(lookup(id)).to include("status" => "confirmed")
      expect(removed).not_to have_been_requested

      cancel(target)
      expect(last_response.status).to eq(200)
      expect(lookup(id)).to include("status" => "cancelled", "google_deleted" => true)
      expect(removed).to have_been_requested.once
    end
  end

  context "取消記録を書き換えた直後のディレクトリ同期に失敗した場合" do
    let(:request_id) { issue }
    let(:target) { book(request_id).fetch("booking_id") }
    let(:removed) do
      stub_request(:delete, %r{googleapis\.com/calendar/v3/calendars/primary/events/\w+})
        .with(query: { "sendUpdates" => "none" }).to_return(status: 204)
    end

    before do
      inserted
      target
      removed
    end

    it "確認できなければ削除は未実行と応答・通知し、照会と手動確認を案内する" do
      fail_next_directory_sync
      allow(AuditLog).to receive(:record)
      allow(SlackNotifier).to receive(:notify)
      cancel(target)
      expect(last_response.status).to eq(503)
      expect(JSON.parse(last_response.body).fetch("error"))
        .to include("code" => "cancellation_unconfirmed", "message" => a_string_including("未実行", "再試行", "カレンダーで予定を確認"))
      expect(AuditLog).to have_received(:record)
        .with(:booking_cancellation_unconfirmed, ip: anything, target: a_string_including(target))
      expect(SlackNotifier).to have_received(:notify).with(a_string_including(target, "未実行"))
      expect(lookup(request_id)).to include("status" => "cancelled", "google_deleted" => false)
      cancel(target)
      expect(last_response.status).to eq(409)
      expect(removed).not_to have_been_requested
    end
  end

  it "通常キー、別発行の専用キーから元の依頼を取得・確定できない" do
    id = issue
    get "/api/v1/scheduling/requests/#{id}", {}, auth.merge("HTTP_AUTHORIZATION" => "Bearer #{normal_key}")
    expect(last_response.status).to eq(401)
    SettingsStore.save("scheduling_api_keys" => { "MCP" => { "id" => "new",
                                                             "digest" => Digest::SHA256.hexdigest(key) } })
    lookup(id)
    expect(last_response.status).to eq(404)
    book(id)
    expect(last_response.status).to eq(404)
  end

  it "認証通過後に失効したキーを予約ロック内で再検証する" do
    id = issue
    original = SettingsStore.load
    allow(SettingsStore).to receive(:load).and_return(original, original.merge("scheduling_api_keys" => {}))
    book(id)
    expect(last_response.status).to eq(401)
    expect(a_request(:post, /googleapis/)).not_to have_been_made
  end

  it "合意の不足・範囲外の入力は Google に送らない" do
    id = issue
    [{ windows: [] }, { selected_starts: [] }, { selected_starts: ["#{date}T09:00:00"] },
     { send_invites: true }, { attendees: ["invalid"] }, { private_event: true }].each do |overrides|
      book(id, overrides)
      expect(last_response.status).to eq(400)
    end
    expect(lookup(id)).to include("status" => "no_record")
    expect(a_request(:post, /googleapis/)).not_to have_been_made
  end

  it "自動確定を停止しても過去の確定結果と取消時の削除結果を照会できる" do
    inserted
    id = issue
    confirmed = book(id)
    expect(last_response.status).to eq(201)
    SettingsStore.save("scheduling_policy" => { "auto_confirm" => false })
    expect(lookup(id)).to eq(confirmed)
    expect(book(id, selected_starts: [Time.iso8601(slot).utc.iso8601])).to eq(confirmed)
    removed = stub_request(:delete, %r{googleapis\.com/calendar/v3/calendars/primary/events/\w+})
              .with(query: { "sendUpdates" => "none" }).to_return(status: 204)
    cancel(confirmed.fetch("booking_id"))
    expect(last_response.status).to eq(200)
    expect(lookup(id)).to include("status" => "cancelled", "google_deleted" => true)
    expect(removed).to have_been_requested.once
    expect(inserted).to have_been_requested.once
  end

  it "新しい Google 連携のカレンダーへ旧依頼を書き込まず、取消時も削除を確認済みとしない" do
    inserted
    confirmed_id = issue
    confirmed = book(confirmed_id)
    open_id = issue
    TokenStore.save(account.merge("scheduling_connection_id" => SecureRandom.uuid))
    expect(book(open_id)).to include("status" => "rejected", "reason" => "calendar_changed")
    cancel(confirmed.fetch("booking_id"))
    expect(last_response.status).to eq(200)
    expect(lookup(confirmed_id)).to include("status" => "cancelled", "google_deleted" => false)
    expect(a_request(:delete, /googleapis/)).not_to have_been_made
  end

  it "作成の応答を失い Google で未発見の依頼を管理画面に未確認として表示する" do
    insert = stub_request(:post, events).with(query: { "sendUpdates" => "none" }).to_timeout
    stub_request(:get, %r{googleapis\.com/calendar/v3/calendars/primary/events/\w+$}).to_return(status: 404)
    id = issue
    expect(book(id)).to include("status" => "unknown")
    login_admin!
    get "/tickets"
    expect(last_response.body).to include("結果を確認できていない依頼", "相談")
    expect(TicketStore.all).to be_empty
    expect(lookup(id)).to include("status" => "unknown")
    expect(book(id, title: "別件")).to include("status" => "conflict")
    expect(insert).to have_been_requested.once
  end

  [
    ["原本の照会", :original_lookup],
    ["原本の照会で保存応答を失い保存を再確認", :recovered_original_lookup],
    ["別IDでの予約", :duplicate_booking],
    ["紐付け済みIDの照会", :linked_lookup]
  ].each do |description, via|
    it "#{description}で初めて確定した場合も、原本の確定だけを一度監査する" do
      SettingsStore.save("scheduling_policy" => { "auto_confirm" => true, "allow_attendees" => true })
      allow(AuditLog).to receive(:record)
      allow(SlackNotifier).to receive(:notify)
      insert = stub_request(:post, events).with(query: { "sendUpdates" => "all" }).to_timeout
      item_url = %r{googleapis\.com/calendar/v3/calendars/primary/events/\w+$}
      stub_request(:get, item_url).to_return(status: 404)
      id = issue
      agreement = { attendees: ["guest@example.test"], send_invites: true }
      expect(book(id, agreement)).to include("status" => "unknown")
      duplicate = issue
      expect(book(duplicate, agreement)).to include("status" => "unknown") if via == :linked_lookup

      stub_request(:get, item_url).to_return do |request|
        payload = { id: request.uri.path.split("/").last, start: { dateTime: slot },
                    end: { dateTime: (Time.iso8601(slot) + 1800).iso8601 } }
        { status: 200, body: JSON.generate(payload) }
      end
      if via == :recovered_original_lookup
        allow(TicketStore).to receive(:update_scheduling!).and_wrap_original do |save, *args, **kwargs|
          stored = save.call(*args, **kwargs)
          raise IOError if kwargs[:attrs]["status"] == "used"

          stored
        end
      end
      confirmed = case via
                  when :original_lookup, :recovered_original_lookup then lookup(id)
                  when :duplicate_booking then book(duplicate, agreement)
                  when :linked_lookup then lookup(duplicate)
                  end
      booking_id = SchedulingBookingService.booking_id(id)
      expect(confirmed).to include("status" => "confirmed", "booking_id" => booking_id)
      expect(lookup(id)).to include("status" => "confirmed", "booking_id" => booking_id)
      expect(book(duplicate, agreement)).to include("status" => "confirmed", "booking_id" => booking_id)
      expect(book(id, agreement)).to include("status" => "confirmed", "booking_id" => booking_id)
      expect(AuditLog).to have_received(:record)
        .with(:scheduling_booking, ip: anything, target: /status=confirmed\z/).once
      expect(AuditLog).to have_received(:record)
        .with(:scheduling_booking, ip: anything, target: "#{booking_id} via=api:MCP status=confirmed").once
      expect(SlackNotifier).not_to have_received(:notify)
      expect(insert).to have_been_requested.once
    end
  end
end
