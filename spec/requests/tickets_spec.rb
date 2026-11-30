# frozen_string_literal: true

RSpec.describe "ワンタイム URL" do
  let(:token_hash) { { "access_token" => "fake", "expires_at" => 4_102_444_800 } }
  let(:settings) do
    {
      "business_start" => "09:00", "business_end" => "18:00", "business_days" => [1, 2, 3, 4, 5],
      "lunch_start" => "11:00", "lunch_end" => "14:00", "lunch_minutes" => 60
    }
  end

  before do
    allow(TokenStore).to receive(:load).and_return(token_hash)
    allow(SettingsStore).to receive(:load).and_return(settings)
  end

  describe "発行 POST /tickets" do
    it "未認証では発行できず /admin へリダイレクト" do
      post "/tickets", authenticity_token: csrf_token
      expect(last_response.status).to eq(302)
      expect(last_response.headers["Location"]).to end_with("/admin")
      expect(TicketStore.all).to be_empty
    end

    it "CSRF トークンが無いと 403" do
      login_admin!
      post "/tickets"
      expect(last_response.status).to eq(403)
    end

    it "管理者なら発行でき、管理画面の一覧に URL とコピーボタンが表示される" do
      login_admin!
      post "/tickets", authenticity_token: csrf_token
      expect(last_response.status).to eq(302)

      token = TicketStore.all.first["token"]
      get "/tickets"
      expect(last_response.body).to include("/t/#{token}")
      expect(last_response.body).to include("copy-btn")
    end

    it "発行フォームに有効期限のセレクト（24 時間・72 時間・7 日）がある" do
      login_admin!
      get "/tickets"
      expect(last_response.body).to include('name="ttl_hours"')
      %w[24 72 168].each { |v| expect(last_response.body).to include(%(value="#{v}")) }
    end

    it "有効期限を選んで発行でき、一覧に期限の日時が表示される" do
      login_admin!
      post "/tickets", authenticity_token: csrf_token, ttl_hours: "168"

      ticket = TicketStore.all.first
      expect(ticket["ttl_hours"]).to eq(168)

      get "/tickets"
      expected = (Time.iso8601(ticket["created_at"]) + (168 * 3600)).getlocal.strftime("%Y-%m-%d %H:%M")
      expect(last_response.body).to include(expected)
    end

    it "許可外の有効期限（48・abc・欠落）は既定の 24 時間で発行する（fail-closed）" do
      login_admin!
      post "/tickets", authenticity_token: csrf_token, ttl_hours: "48"
      post "/tickets", authenticity_token: csrf_token, ttl_hours: "abc"
      post "/tickets", authenticity_token: csrf_token

      expect(TicketStore.all.size).to eq(3)
      expect(TicketStore.all.map { |t| t["ttl_hours"] }).to all(eq(24))
    end
  end

  describe "一覧のページネーション GET /tickets" do
    before { login_admin! }

    # active チケットは各行にコピーボタンを持つため、その数で表示件数を数える。
    def shown_rows = last_response.body.scan("copy-btn").size

    it "既定は 1 ページ 10 件" do
      12.times { TicketStore.create }
      get "/tickets"
      expect(shown_rows).to eq(10)
      expect(last_response.body).to include("12 件中")
      expect(last_response.body).to include("1 / 2 ページ")
    end

    it "per で表示件数を変えられる" do
      25.times { TicketStore.create }
      get "/tickets", per: "20"
      expect(shown_rows).to eq(20)
      expect(last_response.body).to include("1 / 2 ページ")
    end

    it "ホワイトリスト外の per は既定 10 にフォールバックする" do
      12.times { TicketStore.create }
      get "/tickets", per: "13"
      expect(shown_rows).to eq(10)
    end

    it "page で次ページの残りだけを表示する" do
      12.times { TicketStore.create }
      get "/tickets", page: "2"
      expect(shown_rows).to eq(2)
      expect(last_response.body).to include("2 / 2 ページ")
    end

    it "範囲外の page は端にクランプする" do
      12.times { TicketStore.create }
      get "/tickets", page: "99"
      expect(last_response.body).to include("2 / 2 ページ")
      get "/tickets", page: "0"
      expect(last_response.body).to include("1 / 2 ページ")
    end

    it "1 ページに収まるときはページ送りを出さない" do
      5.times { TicketStore.create }
      get "/tickets"
      expect(shown_rows).to eq(5)
      expect(last_response.body).not_to include("ページ送り")
    end
  end

  describe "秘書の予約結果 GET /tickets" do
    before { login_admin! }

    def create_scheduling_booking(title:, attempted_at:)
      token = SecureRandom.hex(32)
      TicketStore.create_scheduling!(token, attrs: {}, now: attempted_at - 3600)
      attrs = {
        "status" => "scheduling_pending", "event_id" => "fake-event-id", "title" => title,
        "slot_start" => "2026-12-02T10:00:00+09:00", "slot_end" => "2026-12-02T10:30:00+09:00"
      }
      TicketStore.update_scheduling!(token, from: "scheduling_query", attrs: attrs, now: attempted_at)
      confirmed = { "status" => "used" }
      TicketStore.update_scheduling!(token, from: "scheduling_pending", attrs: confirmed, now: attempted_at)
      token
    end

    it "秘書の予約は試行から30日後を結果照会期限とし、旧チケットは通常の有効期限を表示する" do
      attempted_at = Time.now - 3600
      create_scheduling_booking(title: "予約した打ち合わせ", attempted_at: attempted_at)
      TicketStore.create(now: attempted_at, ttl_hours: 72)

      get "/tickets"

      result_expires = (attempted_at + (30 * 86_400)).strftime("%Y-%m-%d %H:%M")
      ticket_expires = (attempted_at + (72 * 3600)).strftime("%Y-%m-%d %H:%M")
      expect(last_response.body).to include("結果照会期限 #{result_expires}", ticket_expires)
    end

    it "削除を確認できていない取消済みの予約にだけ元のカレンダーの確認を表示する" do
      token = create_scheduling_booking(title: "取り消す打ち合わせ", attempted_at: Time.now - 3600)
      TicketStore.cancel_booking!(token)
      notice = "Google の予定削除は未確認です。元の Google カレンダーで予定を確認してください。"

      get "/tickets"
      expect(last_response.body).to include("取り消す打ち合わせ", notice)

      TicketStore.record_scheduling_deletion(token)
      get "/tickets"
      expect(last_response.body).to include("取り消す打ち合わせ")
      expect(last_response.body).not_to include(notice)
    end
  end

  it "結果未確認の通常予約と仮押さえには照合情報を表示する" do
    booking_token = TicketStore.create
    held_token = TicketStore.create
    confirming_token = TicketStore.create
    TicketStore.use!(booking_token, attrs: {
                       "calendar_operation_id" => "booking-operation", "requester" => "山田", "title" => "打ち合わせ",
                       "slot_start" => "2026-12-02T10:00:00+09:00", "slot_end" => "2026-12-02T10:30:00+09:00"
                     })
    TicketStore.hold!(held_token, attrs: {
                        "calendar_operation_id" => "hold-operation", "requester" => "佐藤", "title" => "候補調整",
                        "holds" => [
                          { "slot_start" => "2026-12-02T14:00:00+09:00", "slot_end" => "2026-12-02T14:30:00+09:00" }
                        ]
                      })
    choices = %w[16 17].map do |hour|
      { "slot_start" => "2026-12-02T#{hour}:00:00+09:00", "slot_end" => "2026-12-02T#{hour}:30:00+09:00" }
    end
    TicketStore.hold!(confirming_token, attrs: { "requester" => "鈴木", "title" => "商談", "holds" => choices })
    selected_start = choices.first.fetch("slot_start")
    pending_confirmation = { "calendar_operation_id" => "confirm-operation" }
    TicketStore.confirm_hold!(confirming_token, slot_start: selected_start, attrs: pending_confirmation)

    get "/tickets"
    expect(last_response.body).not_to include("打ち合わせ", "候補調整", "商談")

    login_admin!
    get "/tickets"

    body = last_response.body
    expect(body).to include("山田 /「打ち合わせ」", "2026-12-02 10:00〜10:30", "佐藤 /「候補調整」", "2026-12-02 14:00〜14:30")
    expect(body).to include("鈴木 /「商談」", "2026-12-02 16:00〜16:30", "2026-12-02 17:00〜17:30")
    expect(body.scan("元の Google カレンダーで予定を確認してください。").size).to eq(3)
    expect(body.scan("結果未確認").size).to eq(3)
    expect(body).not_to include("使用済み", "仮押さえ中", "/tickets/revoke")
  end

  describe "アクセス GET /t/:token" do
    it "有効なトークンなら調整画面（検索フォーム）を表示する" do
      token = TicketStore.create
      get "/t/#{token}"
      expect(last_response.status).to eq(200)
      expect(last_response.body).to include("action=\"/t/#{token}\"")
      expect(last_response.body).to include("空き時間をチェック")
      expect(last_response.body).to include(APP_TIMEZONE) # タイムゾーン注記
    end

    it "存在しないトークンは 410 で案内を表示する" do
      get "/t/does-not-exist"
      expect(last_response.status).to eq(410)
      expect(last_response.body).to include("無効")
    end

    it "使用済みトークンは 410 で完了案内を表示する" do
      token = TicketStore.create
      TicketStore.use!(token, attrs: { "requester" => "山田", "title" => "打合せ" })
      get "/t/#{token}"
      expect(last_response.status).to eq(410)
      expect(last_response.body).to include("完了")
    end

    it "空き時間検索が規定回数を超えると 429 を返す" do
      stub_request(:get, %r{googleapis\.com/calendar/v3/calendars/primary/events})
        .to_return(status: 200, body: { "items" => [] }.to_json, headers: { "Content-Type" => "application/json" })
      token = TicketStore.create
      query = { start_date: "2026-06-22", end_date: "2026-06-22", duration: "30" }

      statuses = Array.new(25) do
        get "/t/#{token}", query
        last_response.status
      end

      expect(statuses.first).to eq(200) # 最初の検索は通る
      expect(statuses).to include(429)  # 上限超過で 429
    end

    it "パラメータ無しのページ表示はレート制限を消費しない" do
      token = TicketStore.create
      30.times { get "/t/#{token}" }
      expect(last_response.status).to eq(200)
    end
  end

  describe "無効化 POST /tickets/revoke" do
    it "管理者は有効なトークンを無効化できる（token は POST body で送る）" do
      token = TicketStore.create
      login_admin!
      post "/tickets/revoke", authenticity_token: csrf_token, token: token
      expect(last_response.status).to eq(302)
      expect(TicketStore.status(TicketStore.find(token))).to eq("revoked")
    end

    it "未認証では無効化できない" do
      token = TicketStore.create
      post "/tickets/revoke", authenticity_token: csrf_token, token: token
      expect(last_response.status).to eq(302)
      expect(TicketStore.status(TicketStore.find(token))).to eq("active")
    end

    # 生 token は bearer 資格情報。無効化フォームの action に載せると、マスク対象外の URL として
    # アクセスログへそのまま記録される。フォームは token を hidden input（POST body）で送る。
    it "一覧の無効化フォームは action に生トークンを含めず、hidden input で送る" do
      token = TicketStore.create
      login_admin!
      get "/tickets"

      expect(last_response.body).to include('action="/tickets/revoke"')
      expect(last_response.body).not_to include("/tickets/#{token}/revoke")
      expect(last_response.body).to include(%(<input type="hidden" name="token" value="#{token}">))
    end
  end

  describe "取消済み予約の表示" do
    # 予約の取消（used → cancelled）は登録内容を残すため、一覧でも内容を確認できるようにする。
    it "日時を持つ cancelled は登録内容と取消日時を表示する" do
      token = TicketStore.create
      TicketStore.use!(token, attrs: { "requester" => "山田", "title" => "打合せ",
                                       "event_id" => "sukesanaaa",
                                       "slot_start" => "2026-07-10T10:00:00+09:00",
                                       "slot_end" => "2026-07-10T10:30:00+09:00" })
      TicketStore.cancel_booking!(token)
      login_admin!
      get "/tickets"

      expect(last_response.body).to include("キャンセル")
      expect(last_response.body).to include("山田")
      expect(last_response.body).to include("打合せ")
      expect(last_response.body).to include("2026-07-10 10:00")
      expect(last_response.body).to include("取消:")
      # 終端したチケットなので URL・無効化ボタンは出さない（従来どおり）。
      expect(last_response.body).not_to include("/t/#{token}")
      expect(last_response.body).not_to include("copy-btn")
    end
  end

  # 2 枠の仮押さえ済みチケットを作るヘルパ（at は発行・仮押さえの時刻）。
  def create_held_ticket(at: Time.now)
    token = TicketStore.create(now: at)
    TicketStore.hold!(token, now: at, attrs: {
                        "requester" => "山田", "title" => "打合せ", "holder_key" => "k",
                        "calendar_connection_id" => "hold-account",
                        "holds" => [
                          { "event_id" => "sukesanaaa", "slot_start" => "2026-07-10T10:00:00+09:00",
                            "slot_end" => "2026-07-10T10:30:00+09:00" },
                          { "event_id" => "sukesanbbb", "slot_start" => "2026-07-11T14:00:00+09:00",
                            "slot_end" => "2026-07-11T14:30:00+09:00" }
                        ]
                      })
    token
  end

  describe "仮押さえ中チケットの管理" do
    let(:held_token) { create_held_ticket }

    before do
      TokenStore.save("access_token" => "fake", "expires_at" => 4_102_444_800,
                      "scheduling_connection_id" => "hold-account")
      stub_request(:delete, %r{googleapis\.com/calendar/v3/calendars/primary/events/})
        .to_return(status: 204, body: "")
    end

    it "一覧に「仮押さえ中」と残件数・日程を表示する" do
      held_token
      login_admin!
      get "/tickets"
      expect(last_response.body).to include("仮押さえ中")
      expect(last_response.body).to include("仮押さえ 残 2 件")
      expect(last_response.body).to include("2026-07-10 10:00")
      expect(last_response.body).to include("2026-07-11 14:00")
      expect(last_response.body).not_to include("不明")
    end

    it "全取りやめ（日時を持たない cancelled）は登録内容を表示しない" do
      TicketStore.cancel_hold!(held_token)
      login_admin!
      get "/tickets"

      expect(last_response.body).to include("キャンセル")
      expect(last_response.body).not_to include("打合せ")
      expect(last_response.body).not_to include("取消:")
    end

    it "無効化すると残りの仮押さえイベントも削除する（kill switch）" do
      login_admin!
      post "/tickets/revoke", authenticity_token: csrf_token, token: held_token

      expect(TicketStore.status(TicketStore.find(held_token))).to eq("revoked")
      expect(a_request(:delete, %r{googleapis\.com/calendar/v3/calendars/primary/events/}))
        .to have_been_made.times(2)
    end
  end

  # 期限切れの仮押さえは自動では掃除しないため、カレンダーに残った [仮ブロック] を一覧の無効化で消せるようにする。
  describe "期限切れの仮押さえの掃除" do
    let(:expired_held_token) { create_held_ticket(at: Time.now - (8 * 86_400)) } # held_at から 7 日超

    before do
      TokenStore.save("access_token" => "fake", "expires_at" => 4_102_444_800,
                      "scheduling_connection_id" => "hold-account")
      stub_request(:delete, %r{googleapis\.com/calendar/v3/calendars/primary/events/})
        .to_return(status: 204, body: "")
    end

    it "一覧に残りの候補と無効化フォームを出す（コピーボタンは出さない）" do
      expired_held_token
      login_admin!
      get "/tickets"

      expect(last_response.body).to include("仮押さえ 残 2 件（期限切れ）")
      expect(last_response.body).to include("2026-07-10 10:00")
      expect(last_response.body).to include("2026-07-11 14:00")
      expect(last_response.body).to include(%(<input type="hidden" name="token" value="#{expired_held_token}">))
      expect(last_response.body).not_to include("copy-btn")
    end

    it "無効化すると revoked になり、残りの仮押さえイベントも削除する" do
      login_admin!
      post "/tickets/revoke", authenticity_token: csrf_token, token: expired_held_token

      expect(TicketStore.status(TicketStore.find(expired_held_token))).to eq("revoked")
      expect(a_request(:delete, %r{googleapis\.com/calendar/v3/calendars/primary/events/}))
        .to have_been_made.times(2)
    end

    it "未使用のまま期限切れの行には無効化フォームを出さない" do
      token = TicketStore.create(now: Time.now - (25 * 3600))
      login_admin!
      get "/tickets"

      expect(TicketStore.status(TicketStore.find(token))).to eq("expired")
      expect(last_response.body).not_to include(%(name="token" value="#{token}"))
      expect(last_response.body).not_to include('action="/tickets/revoke"')
    end
  end
end
