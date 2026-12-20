# frozen_string_literal: true

RSpec.describe "日程調整専用 API の会話" do
  let(:path) { "/api/v1/scheduling/conversations" }
  let(:date) { future_business_day(from: Date.today + 14) }
  let(:morning) { "#{date}T09:00:00+09:00" }
  let(:afternoon) { "#{date}T13:30:00+09:00" }
  let(:key) { "s" * 64 }
  let(:other_key) { "t" * 64 }
  let(:auth) { bearer(key) }
  let(:events) { "https://www.googleapis.com/calendar/v3/calendars/primary/events" }
  let(:contact) { { account: "gmail:owner@example.com", peer: "peer@example.com" } }
  let(:initial) { contact.merge(requester_name: "依頼者", title: "相談", duration_minutes: 30, operation_id: "initial") }
  let(:sent) { contact.merge(thread_id: "thread", message_id: "proposal", send_operation_id: "send-proposal") }

  before do
    SettingsStore.save(
      "scheduling_api_keys" => {
        "MCP" => { "id" => "first", "digest" => Digest::SHA256.hexdigest(key) },
        "別の専用キー" => { "id" => "second", "digest" => Digest::SHA256.hexdigest(other_key) }
      },
      "api_keys" => { "通常" => { "scope" => "write", "digest" => Digest::SHA256.hexdigest("n" * 64) } },
      "scheduling_policy" => { "auto_confirm" => true }
    )
    TokenStore.save("access_token" => "test-only", "expires_at" => 4_102_444_800)
    availability_events([])
  end

  def bearer(value) = { "HTTP_AUTHORIZATION" => "Bearer #{value}", "CONTENT_TYPE" => "application/json" }
  def body = JSON.parse(last_response.body)

  def start(**input)
    post path, JSON.generate(initial.merge(input)), auth
    expect(last_response.status).to eq(200)
    body
  end

  def action(record, name, operation_id: name, **input)
    params = { action: name, operation_id: operation_id, expected_version: record.fetch("version") }
    post "#{path}/#{record.fetch('id')}/actions", JSON.generate(params.merge(input)), auth
    body
  end

  def issue(day = date)
    get "/api/v1/scheduling/availability", { start_date: day.iso8601, end_date: day.iso8601, duration_minutes: 30 },
        auth
    expect(last_response.status).to eq(200)
    body.fetch("request_id")
  end

  def prepare(record, request_id = issue, **input)
    action(record, "prepare_offer", request_id: request_id, selected_starts: [afternoon, morning], **input)
  end

  def offer(record = start, **receipt)
    prepared = prepare(record)
    sending = action(prepared, "begin_send", operation_id: sent.fetch(:send_operation_id))
    action(sending, "record_sent", **sent, **receipt)
  end

  def reply(record, **input)
    params = contact.merge(thread_id: "thread", message_id: "reply", in_reply_to: "proposal")
    action(record, "receive_reply", **params, **input)
  end

  def resolve(credentials: auth, **input)
    parent = contact.merge(thread_id: sent.fetch(:thread_id), in_reply_to: sent.fetch(:message_id))
    post "#{path}/resolve", JSON.generate(parent.merge(input)), credentials
    body
  end

  def lose_conversation_response
    allow(SchedulingConversationStore).to receive(:update).and_wrap_original do |write, **identity, &block|
      write.call(**identity, &block)
      raise IOError
    end
  end

  def interrupt_reply(record, choice = { selected_position: 2 })
    lose_conversation_response
    reply(record, **choice)
    expect(last_response.status).to eq(503)
    allow(SchedulingConversationStore).to receive(:update).and_call_original
    read_conversation(record)
  end

  def read_conversation(record, **query)
    get "#{path}/#{record.fetch('id')}", query, auth
    body
  end

  def complete_booking
    google_accept
    confirmed = reply(offer, selected_position: 2)
    confirming = action(confirmed, "begin_send", operation_id: "send-confirmation")
    confirmation = sent.merge(send_operation_id: "send-confirmation", message_id: "confirmation")
    action(confirming, "record_sent", operation_id: "record-confirmation", **confirmation)
  end

  def booking_change_intake(record)
    read_conversation(record, booking_change_intake: "1").fetch("booking_change_intake")
  end

  def scheduling_ticket(request_id)
    TicketStore.find_scheduling(SchedulingBookingService.internal_token(request_id), include_expired: true)
  end

  def in_timezone(zone)
    previous = ENV.fetch("TZ", nil)
    ENV["TZ"] = zone
    yield
  ensure
    ENV["TZ"] = previous
  end

  def supersede_with_clarification(record, message_id:, in_reply_to: "proposal")
    followup = contact.merge(thread_id: "thread", message_id:, in_reply_to:, reply_kind: "clarification")
    action(record, "supersede_reply", operation_id: "ask-again", **followup)
  end

  def availability_events(items)
    stub_request(:get, events).with(query: hash_including("singleEvents" => "true"))
                              .to_return(status: 200, body: JSON.generate("items" => items))
  end

  def confirmed_response(payload)
    { status: 200, headers: { "Content-Type" => "application/json" }, body: JSON.generate(payload) }
  end

  def google_create
    stub_request(:post, events).with(query: { "sendUpdates" => "none" })
  end

  def google_accept
    google_create.to_return do |request|
      event = JSON.parse(request.body).slice("id", "start", "end")
      stub_request(:get, "#{events}/#{event.fetch('id')}").to_return(confirmed_response(event))
      confirmed_response(event)
    end
  end

  def approval_path(record) = "/admin/scheduling/conversations/#{record.fetch('id')}/approval"

  def approve(record, **overrides)
    params = { expected_version: record.fetch("version"), reply_message_id: record.dig("reply", "message_id") }
    post approval_path(record), params.merge(overrides).merge(authenticity_token: csrf_token)
  end

  it "提示した順番で返信を受け、予約と確定連絡を再開できる" do
    accepted = google_accept
    record = start
    expect(start.fetch("id")).to eq(record.fetch("id"))
    prepared = prepare(record)
    expect(prepared.dig("offer", "slots").map { |slot| slot.fetch("starts_at") }).to eq([afternoon, morning])
    sending = action(prepared, "begin_send", operation_id: sent.fetch(:send_operation_id))
    expect(sending).to include("status" => "offer_sending", "applied" => true)
    replay = action(prepared, "begin_send", operation_id: sent.fetch(:send_operation_id))
    expect(replay).to include("status" => "offer_sending", "applied" => false)
    awaiting = action(sending, "record_sent", **sent)

    confirmed = reply(awaiting, selected_position: 1)
    expect(confirmed).to include("status" => "confirmed", "applied" => true)
    expect(confirmed.fetch("booking")).to include("status" => "confirmed", "starts_at" => afternoon)
    expect(reply(awaiting, selected_position: 1, operation_id: "duplicate")).to include("applied" => false)

    get "#{path}/#{record.fetch('id')}", {}, auth
    expect(body).to eq(confirmed.except("applied"))

    confirming = action(confirmed, "begin_send", operation_id: "send-confirmation")
    confirmation = sent.merge(send_operation_id: "send-confirmation", message_id: "confirmation")
    completed = action(confirming, "record_sent", operation_id: "record-confirmation", **confirmation)
    expect(completed).to include("status" => "completed", "confirmation_message_id" => "confirmation")
    expect(accepted).to have_been_requested.once
  end

  it "専用キーと発行 ID を要求し、JSON のみを返す" do
    get path, { token: key }
    expect(last_response.status).to eq(401)
    post path, JSON.generate(initial), bearer("n" * 64)
    expect(last_response.status).to eq(401)
    record = start(title: "<script>alert(1)</script>")
    expect(last_response.headers["Cache-Control"]).to eq("no-store")
    expect(last_response.media_type).to eq("application/json")
    expect(record.fetch("title")).to eq("<script>alert(1)</script>")
    get "#{path}/#{record.fetch('id')}", {}, bearer(other_key)
    expect(last_response.status).to eq(404)
    get "#{path}/#{record.fetch('id')}", { booking_change_intake: "1" }, bearer(other_key)
    expect(last_response.status).to eq(404)
    get "#{path}/#{record.fetch('id')}", { booking_change_intake: "1" }
    expect(last_response.status).to eq(401)
  end

  it "元予約の開始まで受付可能と判定し、予約・連携・通知を更新しない" do
    record = complete_booking
    ticket = scheduling_ticket(record.dig("booking", "request_id"))
    expect(ticket).not_to have_key("scheduling_event_etag")
    SettingsStore.save("scheduling_policy" => { "auto_confirm" => false })
    expect(GoogleCalendarClient).not_to receive(:new)
    expect(TokenStore).not_to receive(:save)
    expect(TicketStore).not_to receive(:update_scheduling!)
    expect(SchedulingConversationStore).not_to receive(:update)
    expect(AuditLog).not_to receive(:record)
    expect(SlackNotifier).not_to receive(:notify)

    expect(read_conversation(record)).to eq(record.except("applied"))
    expect(booking_change_intake(record)).to eq("status" => "eligible", "expires_at" => morning)
    allow(Time).to receive(:now).and_return(Time.iso8601(morning))
    expect(booking_change_intake(record)).to eq("status" => "expired")
  end

  it "連携IDが未保存なら、元予約の受付照会でもIDを作成しない" do
    record = complete_booking
    TokenStore.save("access_token" => "test-only", "expires_at" => 4_102_444_800)
    expect(TokenStore).not_to receive(:save)
    expect(GoogleCalendarClient).not_to receive(:new)

    expect(booking_change_intake(record)).to eq("status" => "eligible", "expires_at" => morning)
    expect(TokenStore.load).not_to have_key("scheduling_connection_id")
  end

  it "元チケットが未確認なら、会話に確定済みの予約結果があってもGoogleで照会しない" do
    record = complete_booking
    ticket = scheduling_ticket(record.dig("booking", "request_id"))
    allow(TicketStore).to receive(:find_scheduling).and_wrap_original do |read, token, **options|
      stored = read.call(token, **options)
      token == ticket["token"] ? stored.merge("status" => "scheduling_pending") : stored
    end
    expect(GoogleCalendarClient).not_to receive(:new)
    expect(TicketStore).not_to receive(:update_scheduling!)

    expect(booking_change_intake(record)).to eq("status" => "unavailable")
  end

  it "同じ専用キーで別の完了会話に元の予約結果を置いても受け付けない" do
    record = complete_booking
    another = start(operation_id: "another-booking")
    SchedulingConversationStore.update(key_id: "first", id: another.fetch("id")) do |stored|
      stored.merge(record.slice("status", "booking", "confirmation_message_id"))
    end

    expect(booking_change_intake(another)).to eq("status" => "unavailable")
  end

  it "元の予約IDや枠を照合できなければ期限切れと判定しない" do
    record = complete_booking
    allow(Time).to receive(:now).and_return(Time.iso8601(morning))

    [{ "booking_id" => "~00000000" }, { "ends_at" => afternoon }].each do |difference|
      SchedulingConversationStore.update(key_id: "first", id: record.fetch("id")) do |stored|
        stored.merge("booking" => record.fetch("booking").merge(difference))
      end
      expect(booking_change_intake(record)).to eq("status" => "unavailable")
    end
  end

  context "開始が初回試行から30日より先の予約" do
    let(:date) { future_business_day(from: Date.today + 35) }

    it "同じ合意に紐付く依頼から元予約を読み、初回試行の30日後まで受け付ける" do
      record = complete_booking
      original = scheduling_ticket(record.dig("booking", "request_id"))
      linked_id = issue
      linked = scheduling_ticket(linked_id)
      attrs = original.slice("scheduling_intent", "attempted_at").merge(
        "status" => "scheduling_linked", "scheduling_linked_token" => original.fetch("token")
      )
      expect(TicketStore.update_scheduling!(linked.fetch("token"), from: "scheduling_query", attrs:)).to be(true)
      SchedulingConversationStore.update(key_id: "first", id: record.fetch("id")) do |stored|
        stored.merge("booking" => stored.fetch("booking").merge("request_id" => linked_id))
      end

      expires_at = TicketStatus.scheduling_result_expires_at(original.fetch("attempted_at"))
      expect(booking_change_intake(record)).to eq("status" => "eligible", "expires_at" => expires_at.iso8601)
      allow(Time).to receive(:now).and_return(expires_at)
      expect(booking_change_intake(record)).to eq("status" => "expired")
    end
  end

  describe "Slack 案件の一括照会" do
    let(:account) { "slack:TTEAM:UBOT" }
    let(:peer) { "UPEER" }
    let(:title) { "<script>alert(1)</script>" }
    let(:contact) { { account:, peer: } }

    def followup_cases(ids, credentials: auth, **params)
      post "#{path}/followup_cases", JSON.generate({ account:, ids: }.merge(params)), credentials
      body
    end

    it "認証したキーの発行と指定された Bot の両方が一致する案件の必要項目だけを返す" do
      record = offer(start(title:))
      id = record.fetch("id")
      other_bot = start(operation_id: "another-account", account: "slack:TTEAM:UOTHER")
      details = { "account" => account, "peer" => peer, "title" => "別の会話" }
      foreign = SchedulingConversation.create(key_id: "second", operation_id: "initial", attributes: details)
      expect(followup_cases([id, id, other_bot.fetch("id"), foreign.fetch("id"), "conversation_#{'f' * 64}"])).to eq(
        "cases" => [{ "id" => id, "account" => account, "peer" => peer, "title" => title, "status" => "awaiting_reply",
                      "thread_id" => "thread", "offer_message_id" => "proposal" }]
      )
      expect(last_response.media_type).to eq("application/json")
      expect(last_response.headers["Cache-Control"]).to eq("no-store")
      expect(followup_cases([id], credentials: bearer(other_key))).to eq("cases" => [])
    end

    it "空の照会も認証し、参照のレート制限だけを適用する" do
      allow(API_WRITE_LIMITER).to receive(:allow?).and_return(false)
      expect(followup_cases([])).to eq("cases" => [])
      expect(followup_cases([], credentials: bearer("n" * 64)).dig("error", "code")).to eq("unauthorized")
      login_admin!
      expect(followup_cases([], credentials: {}).dig("error", "code")).to eq("unauthorized")

      SettingsStore.update do |settings|
        [settings.merge("scheduling_api_keys" => settings.fetch("scheduling_api_keys").except("MCP")), nil]
      end
      expect(followup_cases([]).dig("error", "code")).to eq("unauthorized")
      expect(last_response.status).to eq(401)
    end

    it "10件を受け付け、不正な入力を保存先へ渡さない" do
      id = "conversation_#{'f' * 64}"
      expect(followup_cases([id] * 10)).to eq("cases" => [])
      expect(SchedulingConversationStore).not_to receive(:fetch)
      [nil, id, [nil], ["invalid"], [id] * 11].each do |ids|
        expect(followup_cases(ids).dig("error", "code")).to eq("invalid_params")
      end
      expect(followup_cases([], account: "mail:owner@example.test").dig("error", "code")).to eq("invalid_params")
      expect(followup_cases([], extra: "<script>1</script>").dig("error", "code")).to eq("invalid_params")
      expect(last_response.body).not_to include("<script>")
    end

    it "保存先の障害を空の結果とは区別する" do
      record = start
      allow(SchedulingConversationStore).to receive(:fetch).and_raise(IOError, "非公開の詳細")
      expect(followup_cases([record.fetch("id")]).dig("error", "code")).to eq("conversation_unavailable")
      expect(last_response.status).to eq(503)
      expect(last_response.body).not_to include("非公開の詳細")
    end
  end

  it "開始内容の変更、候補外の時刻、未送信メッセージの申告、古い更新を適用しない" do
    record = start
    post path, JSON.generate(initial.merge(title: "異なる予定")), auth
    expect(last_response.status).to eq(409)
    post path, JSON.generate(initial.merge(booking: "confirmed")), auth
    expect(last_response.status).to eq(400)
    request_id = issue
    prepare(record, request_id, selected_starts: ["#{date}T03:00:00+09:00"])
    expect(body.dig("error", "code")).to eq("invalid_offer")
    prepared = prepare(record, request_id)
    action(prepared, "record_sent", **sent)
    expect(last_response.status).to eq(409)
    action(record, "stop")
    expect(last_response.status).to eq(409)
    expect(a_request(:post, events)).not_to have_been_made
  end

  it "送信を開始した直後に保存の応答を失っても、再試行では送信権を渡さない" do
    prepared = prepare(start)
    lose_conversation_response
    action(prepared, "begin_send", operation_id: sent.fetch(:send_operation_id))
    expect(last_response.status).to eq(503)
    allow(SchedulingConversationStore).to receive(:update).and_call_original

    snapshot = action(prepared, "begin_send", operation_id: sent.fetch(:send_operation_id))
    expect(snapshot).to include("status" => "offer_sending", "applied" => false)
    expect(snapshot["send_operation_id"]).to eq(sent.fetch(:send_operation_id))
    action(snapshot, "record_sent", **sent, send_operation_id: "different-send")
    expect(last_response.status).to eq(409)
    expect(action(snapshot, "record_sent", **sent)).to include("status" => "awaiting_reply")
  end

  it "送信操作を照合し、未送信の候補が期限切れなら検索できる状態に戻す" do
    prepared = prepare(start)
    sending = action(prepared, "begin_send", operation_id: sent.fetch(:send_operation_id))
    action(sending, "check_send", send_operation_id: "wrong-send")
    expect(last_response.status).to eq(409)
    active = action(sending, "check_send", send_operation_id: sent.fetch(:send_operation_id))
    expect(active).to eq(sending.merge("applied" => false))

    allow(Time).to receive(:now).and_return(Time.iso8601(prepared.dig("offer", "expires_at")) + 1)
    expired = action(sending, "check_send", send_operation_id: sent.fetch(:send_operation_id))
    expect(expired).to include("status" => "needs_offer", "applied" => true, "send_operation_id" => nil)
    expect(prepare(expired, issue, operation_id: "reoffer")).to include("status" => "offer_ready")
  end

  it "送信開始前に期限切れの候補も検索できる状態に戻す" do
    prepared = prepare(start)
    allow(Time).to receive(:now).and_return(Time.iso8601(prepared.dig("offer", "expires_at")) + 1)
    expect(action(prepared, "begin_send")).to include("status" => "needs_offer", "send_operation_id" => nil)
  end

  it "確定連絡の再送前に予定を再照会し、取得に失敗したり削除済みだったりする予定を伝えない" do
    google_accept
    confirmed = reply(offer, selected_position: 2)
    sending = action(confirmed, "begin_send", operation_id: "send-confirmation")
    event_path = %r{\A#{Regexp.escape(events)}/sukesan[0-9a-f]+\z}
    event = stub_request(:get, event_path).to_return({ status: 500 }, { status: 404 })
    action(sending, "check_send", send_operation_id: "send-confirmation")
    expect(last_response.status).to eq(503)

    cancelled = action(sending, "check_send", send_operation_id: "send-confirmation")
    expect(cancelled).to include("status" => "closed", "close_reason" => "booking_cancelled")
    expect(cancelled.fetch("booking")).to include("status" => "cancelled", "google_deleted" => true)
    expect(event).to have_been_requested.times(3)
  end

  it "同じ相手の別件、他の相手・スレッド、提示していない番号の返信を処理しない" do
    first = offer
    second = offer(start(operation_id: "another-conversation"), message_id: "another-proposal")
    reply(second, selected_position: 1)
    expect(last_response.status).to eq(409)
    API_WRITE_LIMITER.reset!
    reply(first, selected_position: 1, account: "gmail:another@example.com")
    expect(last_response.status).to eq(409)
    reply(first, selected_position: 1, peer: "other@example.com")
    expect(last_response.status).to eq(409)
    reply(first, selected_position: 1, thread_id: "unrelated")
    expect(last_response.status).to eq(409)
    reply(first, selected_position: 3)
    expect(last_response.status).to eq(409)
    expect(a_request(:post, events)).not_to have_been_made
  end

  it "送信した候補への返信から、現在の会話だけを照合する" do
    awaiting = offer
    expect(resolve).to eq(awaiting.except("applied"))
    resolve(peer: "different-person")
    expect(last_response.status).to eq(404)
    resolve(credentials: bearer(other_key))
    expect(last_response.status).to eq(404)
    reply(awaiting, reply_kind: "clarification")
    resolve
    expect(last_response.status).to eq(404)
  end

  it "メッセージの紐付けだけ保存されたときは送信記録が確定するまで照合できない" do
    sending = action(prepare(start), "begin_send", operation_id: sent.fetch(:send_operation_id))
    allow(SchedulingConversationStore).to receive(:update).and_raise(IOError)
    action(sending, "record_sent", **sent)
    expect(last_response.status).to eq(503)
    resolve
    expect(last_response.status).to eq(404)
    allow(SchedulingConversationStore).to receive(:update).and_call_original

    awaiting = action(sending, "record_sent", **sent)
    expect(resolve).to eq(awaiting.except("applied"))
    second = action(prepare(start(operation_id: "another-conversation")), "begin_send",
                    operation_id: sent.fetch(:send_operation_id))
    action(second, "record_sent", **sent)
    expect(last_response.status).to eq(409)
    expect(resolve.fetch("id")).to eq(awaiting.fetch("id"))
  end

  it "翌週の返信でも提示した開始時刻だけを新しい依頼で検索する" do
    accepted = google_accept
    awaiting = offer
    allow(Time).to receive(:now).and_return(Time.now + (8 * 86_400))
    get "/api/v1/scheduling/requests/#{awaiting.dig('offer', 'request_id')}", {}, auth
    expect(last_response.status).to eq(404)

    result = reply(awaiting, selected_position: 2)
    expect(result.fetch("booking")).to include("status" => "confirmed", "starts_at" => morning)
    expect(result.dig("booking", "request_id")).not_to eq(awaiting.dig("offer", "request_id"))
    expect(accepted).to have_been_requested.once
  end

  it "合意した新しい時間帯と元の提示を比較し、その期間内だけで予約する" do
    accepted = google_accept
    awaiting = offer
    next_date = future_business_day(from: date + 5)
    windows = [{ starts_at: "#{next_date}T14:00:00+09:00", ends_at: "#{next_date}T15:00:00+09:00" }]
    result = reply(awaiting, windows: windows)
    expect(result.fetch("booking")).to include("status" => "confirmed", "starts_at" => windows.first.fetch(:starts_at))
    expect(accepted).to have_been_requested.once
  end

  it "自動確定を任せる期間は開始日と終了日を組にして固定する" do
    first = date.iso8601
    last = (date + 2).iso8601
    [initial.merge(start_date: first), initial.merge(start_date: last, end_date: first)].each do |input|
      post path, JSON.generate(input), auth
      expect(last_response.status).to eq(400)
    end
    record = start(start_date: first, end_date: last)
    expect(record).to include("start_date" => first, "end_date" => last)
    post path, JSON.generate(initial.merge(start_date: first, end_date: first)), auth
    expect(last_response.status).to eq(409)
  end

  it "夏時間が切り替わる日の開始と翌日を別々に絶対時刻で保存する" do
    period = { start_date: "2026-11-01", end_date: "2026-11-01" }
    record = in_timezone("America/New_York") { start(**period) }
    retried = in_timezone("UTC") { start(**period) }
    expect(retried).to eq(record)
    expect(retried).not_to have_key("owner_period")

    saved = SchedulingConversationStore.fetch(key_id: "first", id: record.fetch("id"))
    expect(saved.fetch("owner_period")).to eq("starts_at" => "2026-11-01T04:00:00Z",
                                              "ends_at" => "2026-11-02T05:00:00Z")
  end

  it "タイムゾーンの変更後も、開始時の期間を越える枠は所有者承認を待つ" do
    # 依頼の記録は発行時のローカル時刻の週ごとのファイルに入り、UTC へ切り替えた後の返信は UTC の週までを探す。
    # 日本時間の月曜 0〜9 時は UTC ではまだ前の週で記録が見つからないため、その間は時計を時差の分だけ進める。
    now = Time.now
    shift = now.strftime("%G-W%V") == now.getutc.strftime("%G-W%V") ? 0 : now.utc_offset
    allow(Time).to receive(:now).and_wrap_original do |original, *args, **kwargs|
      original.call(*args, **kwargs) + shift
    end
    period = date.iso8601
    awaiting = offer(start(start_date: period, end_date: period))
    start_at = "#{date}T16:00:00Z"
    windows = [{ starts_at: start_at, ends_at: "#{date}T17:00:00Z" }]
    pending = in_timezone("UTC") { reply(awaiting, windows: windows) }
    expect(pending).to include("status" => "owner_approval_pending")
    expect(Time.iso8601(pending.dig("approval", "starts_at"))).to eq(Time.iso8601(start_at))
    expect(a_request(:post, events)).not_to have_been_made

    stub_const("APP_TIMEZONE", "UTC")
    login_admin!
    in_timezone("UTC") { get approval_path(pending) }
    expect(last_response.status).to eq(200)
    first_day = date.strftime("%Y/%m/%d")
    next_day = (date + 1).strftime("%Y/%m/%d")
    expect(last_response.body).to include("受付時に指定した日付", "自動確定を任せた期間（日本時間）",
                                          "#{first_day} 00:00", "#{next_day} 00:00", "#{next_day} 01:00")
    expect(last_response.body).not_to include("（UTC）")
  end

  it "期間外の候補も送信でき、所有者承認の後に一致する枠だけ再開する" do
    google = google_accept
    previous_day = (date - 1).iso8601
    awaiting = offer(start(start_date: previous_day, end_date: previous_day, title: "<script>alert(1)</script>"))
    pending = reply(awaiting, selected_position: 2)
    expect(pending).to include("status" => "owner_approval_pending", "approval" => {
                                 "starts_at" => morning, "ends_at" => "#{date}T09:30:00+09:00"
                               })
    expect(pending).not_to have_key("booking")
    action(pending, "approve")
    expect(last_response.status).to eq(400)
    get approval_path(pending), {}, auth
    expect(last_response.body).not_to include("alert(1)")
    approve(pending)
    expect(last_response.status).to eq(302)
    expect(google).not_to have_been_requested

    login_admin!
    get approval_path(pending)
    expect(last_response.headers["Cache-Control"]).to eq("no-store")
    expect(last_response.body).not_to include("<script>alert(1)</script>")
    post approval_path(pending), expected_version: pending.fetch("version"), reply_message_id: "reply"
    expect(last_response.status).to eq(403)
    approve(pending, reply_message_id: "a-different-reply")
    expect(last_response.status).to eq(409)
    approve(pending)
    expect(last_response.status).to eq(303)
    expect(google).not_to have_been_requested

    get approval_path(pending)
    expect(last_response.body).to include("この案件で現在承認を待っている日時はありません。")
    expect(last_response.body).not_to include("この日時を承認する")
    get "#{path}/#{pending.fetch('id')}", {}, auth
    approved = body
    expect(approved).to include("status" => "booking_pending")
    expect(approved.fetch("booking")).to include("status" => "no_record")
    resumed = action(approved, "resume_booking")
    expect(resumed.fetch("booking")).to include("status" => "confirmed", "starts_at" => morning)
    expect(google).to have_been_requested.once
  end

  it "承認した時間が埋まっても、相手が指定した時間帯の別の枠は確定しない" do
    awaiting = offer(start(start_date: date.iso8601, end_date: date.iso8601))
    next_date = future_business_day(from: date + 5)
    first = "#{next_date}T14:00:00+09:00"
    second = "#{next_date}T14:30:00+09:00"
    windows = [{ starts_at: first, ends_at: "#{next_date}T15:00:00+09:00" }]
    pending = reply(awaiting, windows: windows)
    expect(pending.dig("approval", "starts_at")).to eq(first)
    login_admin!
    approve(pending)
    expect(last_response.status).to eq(303)

    availability_events([{ "id" => "busy", "start" => { "dateTime" => first }, "end" => { "dateTime" => second } }])
    get "#{path}/#{pending.fetch('id')}", {}, auth
    result = action(body, "resume_booking")
    expect(result).to include("status" => "needs_offer")
    expect(result.fetch("booking")).to include("status" => "rejected", "reason" => "no_available_slot")
    expect(a_request(:post, events)).not_to have_been_made
  end

  it "期間をまたぐ委任でも、期間内の空きがあればその中から自動確定する" do
    google = google_accept
    awaiting = offer(start(start_date: date.iso8601, end_date: date.iso8601))
    before = future_business_day(from: date - 6)
    windows = [{ starts_at: "#{before}T09:00:00+09:00", ends_at: "#{before}T10:00:00+09:00" },
               { starts_at: afternoon, ends_at: "#{date}T14:30:00+09:00" }]
    confirmed = reply(awaiting, windows: windows)
    expect(confirmed.fetch("booking")).to include("status" => "confirmed", "starts_at" => afternoon)
    expect(google).to have_been_requested.once
  end

  it "問い合わせは予約として扱わず、再提案と中止ができる" do
    awaiting = offer
    windows = [{ starts_at: "#{date}T14:00:00+09:00", ends_at: "#{date}T15:00:00+09:00" }]
    inquiry = reply(awaiting, reply_kind: "inquiry", windows: windows)
    expect(inquiry).to include("status" => "needs_offer")
    expect(inquiry.fetch("reply")).to include("message_id" => "reply", "reply_kind" => "inquiry")
    expect(inquiry).not_to have_key("booking")
    request_id = issue
    prepare(inquiry, request_id, operation_id: "another-offer", selected_starts: [morning])
    expect(body.dig("error", "code")).to eq("invalid_offer")
    inside = windows.first.fetch(:starts_at)
    new_offer = prepare(inquiry, request_id, operation_id: "another-offer", selected_starts: [inside])
    expect(new_offer).to include("status" => "offer_ready")
    expect(action(new_offer, "stop")).to include("status" => "closed", "close_reason" => "stopped")
    expect(a_request(:post, events)).not_to have_been_made
  end

  %i[selected_position windows].each do |choice|
    it "枠が埋まった後に聞き返してから、#{choice} の範囲で検索し直す" do
      accepted = google_accept
      awaiting = offer
      availability_events([{ "id" => "busy", "start" => { "dateTime" => morning },
                             "end" => { "dateTime" => "#{date}T09:30:00+09:00" } }])
      rejected = reply(awaiting, selected_position: 2)
      expect(rejected).to include("status" => "needs_offer")
      expect(rejected.fetch("booking")).to include("status" => "rejected", "reason" => "no_available_slot")
      restored = supersede_with_clarification(rejected, message_id: "followup")
      expect(restored).to include("status" => "awaiting_reply")

      value = choice == :selected_position ? 1 : [{ starts_at: afternoon, ends_at: "#{date}T14:30:00+09:00" }]
      confirmed = reply(restored, operation_id: "new-agreement", message_id: "new-reply", choice => value)
      expect(confirmed.fetch("booking")).to include("status" => "confirmed", "starts_at" => afternoon)
      expect(confirmed.dig("booking", "request_id")).not_to eq(rejected.dig("booking", "request_id"))
      expect(accepted).to have_been_requested.once
    end
  end

  it "元の未試行の同意を同じ投稿で聞き返しに戻し、古い同意を再配信しても登録しない" do
    awaiting = offer
    pending = interrupt_reply(awaiting)
    restored = supersede_with_clarification(pending, message_id: "reply")
    expect(restored).to include("status" => "awaiting_reply", "applied" => true)
    expect(restored).not_to have_key("booking")
    expect(supersede_with_clarification(pending, message_id: "reply")).to include("applied" => false)
    expect(reply(awaiting, selected_position: 2, operation_id: "redelivery")).to include("applied" => false)
    expect(a_request(:post, events)).not_to have_been_made
  end

  it "時間帯の同意を取り下げても、先に問い合わせで確認した希望を次の再提案に使う" do
    awaiting = offer
    windows = [{ starts_at: morning, ends_at: "#{date}T14:00:00+09:00" }]
    inquiry = reply(awaiting, reply_kind: "inquiry", windows:)
    prepared = prepare(inquiry, issue, operation_id: "prepare-narrowed-offer")
    sending = action(prepared, "begin_send", operation_id: "send-narrowed-offer")
    second = sent.merge(message_id: "narrowed-proposal", send_operation_id: "send-narrowed-offer")
    awaiting = action(sending, "record_sent", operation_id: "record-narrowed-offer", **second)
    API_WRITE_LIMITER.reset!

    next_date = future_business_day(from: date + 5)
    misread = [{ starts_at: "#{next_date}T14:00:00+09:00", ends_at: "#{next_date}T15:00:00+09:00" }]
    pending = interrupt_reply(
      awaiting, windows: misread, message_id: "misread-reply", in_reply_to: "narrowed-proposal", operation_id: "misread"
    )
    restored = supersede_with_clarification(pending, message_id: "misread-reply", in_reply_to: "narrowed-proposal")
    expect(restored).to include("status" => "awaiting_reply", "search_windows" => inquiry.fetch("search_windows"))

    availability_events([{ "id" => "busy", "start" => { "dateTime" => morning },
                           "end" => { "dateTime" => "#{date}T09:30:00+09:00" } }])
    rejected = reply(restored, selected_position: 2, message_id: "second-reply", operation_id: "new-agreement",
                               in_reply_to: "narrowed-proposal")
    expect(rejected).to include("status" => "needs_offer", "search_windows" => inquiry.fetch("search_windows"))
    request_id = issue
    prepare(rejected, request_id, operation_id: "offer-outside-window", selected_starts: ["#{date}T14:00:00+09:00"])
    expect(body.dig("error", "code")).to eq("invalid_offer")
    prepared = prepare(rejected, request_id, operation_id: "offer-inside-window", selected_starts: [afternoon])
    expect(prepared).to include("status" => "offer_ready")
    expect(a_request(:post, events)).not_to have_been_made
  end

  it "所有者承認を待つ同意も、同じ投稿の照合によって承認を取り下げられる" do
    period = (date - 1).iso8601
    pending = reply(offer(start(start_date: period, end_date: period)), selected_position: 2)
    expect(pending).to include("status" => "owner_approval_pending")
    restored = supersede_with_clarification(pending, message_id: "reply")
    expect(restored).to include("status" => "awaiting_reply")
    expect(restored).not_to have_key("approval")
    expect(a_request(:post, events)).not_to have_been_made
  end

  it "候補の再準備前に Google を再連携した場合は新しい連携に切り替えない" do
    awaiting = offer
    inquiry = reply(awaiting, reply_kind: "inquiry")
    TokenStore.save("access_token" => "test-other-calendar", "expires_at" => 4_102_444_800,
                    "scheduling_connection_id" => "new-google-connection")
    prepare(inquiry, issue, operation_id: "other-calendar")
    expect(last_response.status).to eq(409)
    expect(body.dig("error", "code")).to eq("invalid_offer")
    expect(a_request(:post, events)).not_to have_been_made
  end

  it "準備済みの再提案の前に追伸を受け、直近の送信済み候補へ照合する" do
    awaiting = offer
    inquiry = reply(awaiting, reply_kind: "inquiry")
    prepared = prepare(inquiry, issue, operation_id: "another-offer")
    expect(prepared.dig("offer", "message_id")).to be_nil
    followup = contact.merge(thread_id: "thread", message_id: "new-reply", in_reply_to: "proposal",
                             reply_kind: "declined")
    action(prepared, "supersede_reply", **followup, send_operation_id: sent.fetch(:send_operation_id))
    expect(last_response.status).to eq(409)
    declined = action(prepared, "supersede_reply", **followup)
    expect(declined).to include("status" => "closed", "close_reason" => "declined")
    expect(a_request(:post, events)).not_to have_been_made
  end

  it "送信開始を記録した再提案は元の操作 ID が一致する場合に限り追伸で破棄する" do
    awaiting = offer
    inquiry = reply(awaiting, reply_kind: "inquiry")
    prepared = prepare(inquiry, issue, operation_id: "another-offer")
    sending = action(prepared, "begin_send", operation_id: "send-another-offer")
    followup = contact.merge(thread_id: "thread", message_id: "new-reply", in_reply_to: "proposal",
                             reply_kind: "clarification")
    action(sending, "supersede_reply", **followup)
    expect(last_response.status).to eq(409)
    action(sending, "supersede_reply", **followup, send_operation_id: sent.fetch(:send_operation_id))
    expect(last_response.status).to eq(409)

    restored = action(sending, "supersede_reply", **followup, send_operation_id: "send-another-offer")
    expect(restored).to include("status" => "awaiting_reply", "send_operation_id" => nil, "applied" => true)
    expect(restored.fetch("offer")).to eq(awaiting.fetch("offer"))
    expect(restored.fetch("reply")).to include("message_id" => "new-reply")
    expect(a_request(:post, events)).not_to have_been_made
  end

  it "自動確定を委任していなくても候補を提示でき、返信で予約は行わない" do
    SettingsStore.save("scheduling_policy" => { "auto_confirm" => false })
    request_id = issue
    expect(body.fetch("query_only")).to be(true)
    prepared = prepare(start, request_id)
    sending = action(prepared, "begin_send", operation_id: sent.fetch(:send_operation_id))
    awaiting = action(sending, "record_sent", **sent)
    expect(awaiting).to include("status" => "awaiting_reply")
    reply(awaiting, selected_position: 2)
    expect(last_response.status).to eq(409)
    expect(body.dig("error", "code")).to eq("booking_not_delegated")
    expect(a_request(:post, events)).not_to have_been_made
  end

  it "所要時間が委任設定の対象外でも候補を提示でき、確定しない理由を返す" do
    SettingsStore.save("scheduling_policy" => { "auto_confirm" => true, "durations" => [60] })
    awaiting = offer
    expect(awaiting).to include("status" => "awaiting_reply")
    reply(awaiting, selected_position: 2)
    expect(last_response.status).to eq(409)
    expect(body.dig("error", "code")).to eq("booking_not_delegated")
    expect(a_request(:post, events)).not_to have_been_made
  end

  it "結果不明の予約は元の依頼だけを照会し、登録を繰り返さない" do
    allow(SlackNotifier).to receive(:notify)
    attempt = {}
    unreliable = google_create.to_return do |request|
      attempt.replace(JSON.parse(request.body).slice("id", "start", "end"))
      { status: 500 }
    end
    event_path = %r{\A#{Regexp.escape(events)}/sukesan[0-9a-f]+\z}
    stub_request(:get, event_path).to_return(status: 404)

    awaiting = offer
    unknown = reply(awaiting, selected_position: 2)
    expect(unknown).to include("status" => "booking_pending")
    expect(unknown.fetch("booking")).to include("status" => "unknown",
                                                "request_id" => awaiting.dig(
                                                  "offer", "request_id"
                                                ))
    expect(reply(awaiting, selected_position: 2)).to include("status" => "booking_pending", "applied" => false)
    action(unknown, "resume_booking")
    expect(last_response.status).to eq(409)
    action(unknown, "stop")
    expect(last_response.status).to eq(409)
    expect(SlackNotifier).not_to have_received(:notify)
    stub_request(:get, event_path).to_return(confirmed_response(attempt))
    recovered = action(unknown, "lookup_booking")
    expect(recovered.fetch("booking")).to include("status" => "confirmed", "starts_at" => morning)
    action(unknown, "lookup_booking")
    expect(SlackNotifier).to have_received(:notify).with(/新規のスケジュールが追加されました/).once
    expect(unreliable).to have_been_requested.once
  end

  it "照会を繰り返しても結果不明のままなら会話の履歴や版を増やさない" do
    google_create.to_return(status: 500)
    stub_request(:get, %r{\A#{Regexp.escape(events)}/sukesan[0-9a-f]+\z}).to_return(status: 404)
    pending = reply(offer, selected_position: 2)
    expect(SchedulingConversationStore).not_to receive(:update)
    2.times do |index|
      result = action(pending, "lookup_booking", operation_id: "poll-#{index}")
      expect(result).to eq(pending.merge("applied" => false))
    end
    action(pending, "supersede_reply", **contact, thread_id: "thread", message_id: "new-reply",
                                                  in_reply_to: "proposal", reply_kind: "declined")
    expect(last_response.status).to eq(409)
    supersede_with_clarification(pending, message_id: "reply")
    expect(last_response.status).to eq(409)
  end

  it "返信の保存直後に中断した予約は未試行を確認し、同じ依頼 ID で再開できる" do
    accepted = google_accept
    pending = interrupt_reply(offer)
    looked_up = action(pending, "lookup_booking")
    expect(looked_up).to include("status" => "booking_pending")
    expect(looked_up.fetch("booking")).to include("status" => "no_record")
    expect(accepted).not_to have_been_requested

    recovered = action(looked_up, "resume_booking")
    expect(recovered).to include("status" => "confirmed")
    expect(recovered.dig("booking", "request_id")).to eq(pending.dig("booking", "request_id"))
    expect(action(looked_up, "resume_booking")).to include("applied" => false)
    expect(accepted).to have_been_requested.once
  end

  it "期限切れでも元の依頼が未試行なら同じ枠だけを改めて検索する" do
    accepted = google_accept
    pending = interrupt_reply(offer)
    allow(Time).to receive(:now).and_return(Time.iso8601(pending.dig("offer", "expires_at")) + 1)
    looked_up = action(pending, "lookup_booking")
    expect(looked_up.dig("booking", "status")).to eq("no_record")
    expect(accepted).not_to have_been_requested
    resumed = action(looked_up, "resume_booking")
    expect(resumed.fetch("booking")).to include("status" => "confirmed", "starts_at" => morning)
    expect(resumed.dig("booking", "request_id")).not_to eq(looked_up.dig("booking", "request_id"))
    expect(accepted).to have_been_requested.once
  end

  it "元の依頼が消失していたら未試行と判断せずに手配を保留する" do
    pending = interrupt_reply(offer)
    allow(TicketStore).to receive(:find_scheduling).and_return(nil)
    looked_up = action(pending, "lookup_booking")
    expect(looked_up.fetch("booking")).to include("status" => "conflict", "reason" => "request_unverifiable")
    action(looked_up, "resume_booking")
    expect(last_response.status).to eq(409)
    expect(a_request(:post, events)).not_to have_been_made
  end

  it "未試行の合意に届いた辞退を反映し、古い予約再開要求を拒否する" do
    pending = interrupt_reply(offer)
    looked_up = action(pending, "lookup_booking")
    declined = action(looked_up, "supersede_reply", **contact, thread_id: "thread", message_id: "new-reply",
                                                               in_reply_to: "proposal", reply_kind: "declined")
    expect(declined).to include("status" => "closed", "close_reason" => "declined")
    action(looked_up, "resume_booking")
    expect(last_response.status).to eq(409)
    expect(a_request(:post, events)).not_to have_been_made
  end

  it "中断中に元の依頼 ID が直接予約された場合は、別件の結果を確定連絡に使わない" do
    accepted = google_accept
    pending = interrupt_reply(offer)
    raw_booking = initial.slice(:requester_name, :title).merge(
      request_id: pending.dig("booking", "request_id"), selected_starts: [morning]
    )
    post "/api/v1/scheduling/bookings", JSON.generate(raw_booking), auth
    expect(last_response.status).to eq(201)

    looked_up = action(pending, "lookup_booking")
    expect(looked_up).to include("status" => "booking_pending")
    expect(looked_up.fetch("booking")).to include("status" => "conflict", "reason" => "content_mismatch")
    action(looked_up, "begin_send")
    expect(last_response.status).to eq(409)
    action(looked_up, "resume_booking")
    expect(last_response.status).to eq(409)
    expect(accepted).to have_been_requested.once
  end

  it "合意した枠が埋まっているときは別の枠を取らず、再提案に戻る" do
    awaiting = offer
    availability_events([{ "id" => "busy", "start" => { "dateTime" => morning },
                           "end" => { "dateTime" => "#{date}T09:30:00+09:00" } }])
    result = reply(awaiting, selected_position: 2)
    expect(result).to include("status" => "needs_offer")
    expect(result.fetch("booking")).to include("status" => "rejected", "reason" => "no_available_slot")
    expect(a_request(:post, events)).not_to have_been_made
  end

  it "番号だけの合意を保存しても直近に指定された希望時間帯を保持する" do
    awaiting = offer
    windows = [{ starts_at: afternoon, ends_at: "#{date}T14:30:00+09:00" }]
    inquiry = reply(awaiting, reply_kind: "inquiry", windows: windows)
    prepared = prepare(inquiry, issue, operation_id: "afternoon-offer", selected_starts: [afternoon])
    sending = action(prepared, "begin_send", operation_id: "send-afternoon-offer")
    later = sent.merge(message_id: "afternoon-proposal", send_operation_id: "send-afternoon-offer")
    awaiting = action(sending, "record_sent", operation_id: "record-afternoon-offer", **later)
    availability_events([{ "id" => "busy", "start" => { "dateTime" => afternoon },
                           "end" => { "dateTime" => "#{date}T14:00:00+09:00" } }])
    rejected = reply(awaiting, operation_id: "afternoon-reply", message_id: "reply-afternoon", selected_position: 1,
                               in_reply_to: "afternoon-proposal")
    expect(rejected).to include("status" => "needs_offer", "search_windows" => inquiry.fetch("search_windows"))
    expect(rejected.fetch("reply")).not_to have_key("windows")
    prepare(rejected, issue, operation_id: "wide-search", selected_starts: [morning])
    expect(last_response.status).to eq(409)
  end

  it "同じ件名と時間の別件を、すでに確定した予約に紐付けない" do
    accepted = google_accept
    first = offer
    second = offer(start(operation_id: "another-conversation"), message_id: "another-proposal")
    expect(reply(first, selected_position: 2)).to include("status" => "confirmed")
    availability_events([{ "id" => "first-booking", "start" => { "dateTime" => morning },
                           "end" => { "dateTime" => "#{date}T09:30:00+09:00" } }])

    rejected = reply(second, selected_position: 2, in_reply_to: "another-proposal", message_id: "another-reply")
    expect(rejected).to include("status" => "needs_offer")
    expect(rejected.fetch("booking")).to include("status" => "rejected", "reason" => "no_available_slot")
    expect(accepted).to have_been_requested.once
  end
end
