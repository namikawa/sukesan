# frozen_string_literal: true

require "slack_scheduling_worker"
require "timeout"
require "tmpdir"

RSpec.describe SlackSchedulingWorker, "#booking_change_request" do
  let(:id) { "conversation_#{'a' * 64}" }
  let(:key) { "f" * 64 }
  let(:bot_token) { "xoxb-test-token" }
  let(:now) { Time.iso8601("2026-12-02T13:00:00+09:00") }
  let(:thread_ts) { "#{(now - 3600).to_i}.000001" }
  let(:confirmation_ts) { "#{(now - 600).to_i}.000002" }
  let(:channel) { "D123" }
  let(:identity) { { "team_id" => "T123", "user_id" => "UBOT", "bot_id" => "BBOT" } }
  let(:case_state) do
    { "id" => id, "status" => "completed", "account" => "slack:T123:UBOT", "peer" => "UPEER", "channel" => channel,
      "thread_ts" => thread_ts, "start_date" => "2026-12-03", "end_date" => "2026-12-04" }
  end
  let(:booking) do
    { "status" => "confirmed", "starts_at" => "2026-12-03T10:00:00+09:00", "ends_at" => "2026-12-03T10:30:00+09:00",
      "booking_id" => "~cafef00d", "request_id" => "availability_88c00351-0772-468e-9510-cc095f372b6d" }
  end
  let(:record) do
    case_state.except("channel", "thread_ts").merge(
      "version" => 6, "title" => "予約 <打合せ> & 相談", "thread_id" => thread_ts,
      "confirmation_message_id" => confirmation_ts, "booking" => booking
    )
  end
  let(:confirmation) do
    reply("「予約 &lt;打合せ&gt; &amp; 相談」を 12/3（木）10:00〜10:30（日本時間）で確定しました。",
          user: "UBOT", posted_at: confirmation_ts).merge("bot_id" => "BBOT")
  end
  let(:sukesan_url) { "http://127.0.0.1:3000/api/v1/scheduling/conversations/#{id}" }
  let(:worker) { described_class.from_env(env: @worker_env) }
  let(:unverified) { described_class::UNVERIFIED_BOOKING_CHANGE }

  around do |example|
    Dir.mktmpdir("sukesan-booking-change-") do |dir|
      @directory = File.join(dir, "state")
      Dir.mkdir(@directory, 0o700)
      @worker_env = { "SUKESAN_SLACK_STATE_DIR" => @directory, "SUKESAN_MCP_KEY_FILE" => File.join(dir, "key"),
                      "SUKESAN_SLACK_BOT_TOKEN_FILE" => File.join(dir, "bot") }
      write_private(@worker_env.fetch("SUKESAN_MCP_KEY_FILE"), key)
      write_private(@worker_env.fetch("SUKESAN_SLACK_BOT_TOKEN_FILE"), bot_token)
      example.run
    end
  end

  before do
    allow(Time).to receive(:now).and_return(now)
    write_case(case_state)
    stub_case
    stub_auth
  end

  it "確定後の本人の明示的な変更を読み、再照会しても同じ結果を返す" do
    first = stub_page([confirmation, reply("ありがとうございます！")], cursor: "page-2")
    second = stub_page([reply("恐れ入りますが、日程を変更してください。", posted_at: "#{now.to_i}.000004")],
                       from: "page-2")
    state_before = Dir.children(@directory).to_h { |name| [name, File.read(File.join(@directory, name))] }

    2.times { expect(request_change).to eq("id" => id, "request_status" => "reschedule_requested") }

    expect(first).to have_been_requested.twice
    expect(second).to have_been_requested.twice
    expect(Dir.children(@directory).to_h { |name| [name, File.read(File.join(@directory, name))] }).to eq(state_before)
  end

  it "plain_text の確定ブロックも照合し、本人の明示的な取消依頼を返す" do
    block = { "type" => "section", "block_id" => "private-operation-id",
              "text" => { "type" => "plain_text", "text" => confirmation.fetch("text") } }
    post = confirmation.except("text").merge("blocks" => [block])
    stub_page([post, reply("予約を取り消してください")])

    expect(request_change).to eq("id" => id, "request_status" => "cancellation_requested")
  end

  it "対象と意図を明記した短い依頼を判定する" do
    { "日程変更" => "reschedule_requested", "予約取消" => "cancellation_requested" }.each do |text, expected|
      stub_page([confirmation, reply(text)])
      expect(request_change).to eq("id" => id, "request_status" => expected)
    end
  end

  it "お礼・確定前の依頼・本人以外・Botからの投稿を無視する" do
    irrelevant = [
      reply("日程を変更してください", posted_at: "#{(now - 900).to_i}.000003"),
      reply("取り消してください", user: "UOTHER"),
      reply("日程を変更してください", posted_at: "#{now.to_i}.000004").merge("bot_id" => "BOTHER"),
      reply("予約を取り消してください", posted_at: "#{now.to_i}.000005").merge("app_id" => "AOTHER"),
      reply("予約を取り消してください", posted_at: "#{now.to_i}.000006").merge("channel" => "DOTHER"),
      reply("予約を取り消してください", posted_at: "#{now.to_i}.000007").merge("subtype" => "bot_message"),
      reply("ご連絡ありがとうございます。当日はよろしくお願いいたします。", posted_at: "#{now.to_i}.000008")
    ]
    stub_page([confirmation, *irrelevant])

    expect(request_change).to eq("id" => id, "request_status" => "none")
  end

  it "挨拶や了承、前向きな絵文字だけの返信は依頼なしと判定する" do
    replies = [
      "ありがとう！ ありがとうございます、ありがとうございました。どうもありがとう〜どうもありがとうございます",
      "どうも, 助かります。助かりました！感謝ですー",
      "了解、了解です、了解しました、了解いたしました、承知、承知です、承知しました、承知いたしました",
      "かしこまりました、承りました、わかりました、分かりました",
      "OK、ＯＫです、オッケー、オッケーです、はい",
      "お疲れさまです、お疲れ様です、よろしく、よろしくです。当日よろしくお願いします！",
      "当日はよろしくお願いいたします　引き続きよろしく",
      ":+1::skin-tone-2: :thumbsup:、:ok_hand: :pray: :bow: :smile: :blush: :tada:",
      ":white_check_mark: :heavy_check_mark: :ok: :sparkles: :raised_hands: :clap::skin-tone-6:",
      "👍🏻👌🙏🏽🙇🏿‍♀️😄😊🎉✅✔️🆗✨🙌👏",
      "ありがとう👍 了解です〜　よろしくですー",
      "はい了解しました", "了解〰ありがとう", "ありがとうございますよろしくお願いします"
    ]
    replies.each do |text|
      stub_page([confirmation, reply(text)])
      expect(request_change).to eq("id" => id, "request_status" => "none"), text
    end
  end

  it "了承に疑問符や別の用件が含まれるときは従来どおり要確認とする" do
    replies = [
      "了解？", "OKです?", "了解です。キャンセルしてください", "キャンセルしないでください", "👍 ところで",
      "はい了解しましたがキャンセルで", "了解〰？"
    ]
    replies.each do |text|
      stub_page([confirmation, reply(text)])
      expect(request_change).to eq("id" => id, "request_status" => "needs_clarification"), text
    end
  end

  it "約4万文字の連続した挨拶と、末尾に別の文字がある返信を判定できる" do
    text = "どうもありがとう" * 5_000
    Timeout.timeout(5) do
      stub_page([confirmation, reply(text)])
      expect(request_change).to eq("id" => id, "request_status" => "none")
      stub_page([confirmation, reply("#{text}が")])
      expect(request_change).to eq("id" => id, "request_status" => "needs_clarification")
    end
  end

  it "編集された依頼、明確でない返信、相反する依頼を要確認にする" do
    edited = reply("予約を取り消してください").merge("edited" => { "user" => "UPEER", "ts" => "#{now.to_i}.000012" })
    cancel = reply("予約を取り消してください", posted_at: "#{now.to_i}.000009")
    [
      [edited],
      [reply("日程を変更できると助かるのですが…")],
      [reply("日程を変更してください"), cancel],
      [reply("日程を変更してください"), reply("すみません、やっぱり大丈夫です", posted_at: "#{now.to_i}.000010")],
      [reply("別件が入ってしまいました")],
      [reply("ありがとうございます。キャンセルはしないでください。")]
    ].each do |messages|
      stub_page([confirmation, *messages])

      expect(request_change).to eq("id" => id, "request_status" => "needs_clarification")
    end
  end

  it "現在のキーで案件を読めない場合は確定を照合できない" do
    stub_case(status: 404, body: { "error" => { "message" => "private server details" } })

    expect { request_change }.to raise_error(described_class::Error, unverified) do |error|
      expect(error.cause).to be_nil
    end
  end

  it "ローカルとサーバーの案件が一致しない場合と Bot のワークスペース・アカウントが違う場合を拒否する" do
    { "id" => "conversation_#{'b' * 64}", "peer" => "UOTHER", "thread_id" => confirmation_ts,
      "status" => "confirmed", "version" => "6" }.each do |field, wrong|
      stub_case(body: record.merge(field => wrong))
      expect { request_change }.to raise_error(described_class::Error, unverified)
    end
    stub_case
    { "user_id" => "UOTHER", "team_id" => "TOTHER" }.each do |field, wrong|
      stub_auth(auth: identity.merge(field => wrong))
      expect { request_change }.to raise_error(described_class::Error, unverified)
    end
  end

  it "ローカル案件が未完了、未来の確定枠を確認できない、または DM が未照合なら履歴を読まない" do
    write_case(case_state.merge("status" => "active"))
    expect { request_change }.to raise_error(described_class::Error, unverified)
    write_case(case_state.merge("channel" => "CPUBLIC"))
    expect { request_change }.to raise_error(described_class::Error, unverified)
    write_case(case_state)
    stub_case(body: record.merge("booking" => booking.merge("starts_at" => (now - 1).iso8601)))
    expect { request_change }.to raise_error(described_class::Error, unverified)
    stub_case(body: record.merge("booking" => booking.merge("ends_at" => 3)))
    expect { request_change }.to raise_error(described_class::Error, unverified)
  end

  it "保存された確定結果に形式の正しい予約 ID と依頼 ID がなければ履歴を読まない" do
    { "booking_id" => "private-booking-id", "request_id" => nil }.each do |field, wrong|
      stub_case(body: record.merge("booking" => booking.merge(field => wrong)))
      expect { request_change }.to raise_error(described_class::Error, unverified)
    end
  end

  it "本人の依頼があっても同じスレッドに未編集の確定投稿が見つからなければエラーにする" do
    bad_posts = [[], [confirmation.merge("text" => "別の打ち合わせの確定通知")],
                 [confirmation.merge("edited" => { "user" => "UBOT" })],
                 [confirmation.merge("bot_id" => "BOTHER")],
                 [confirmation.merge("thread_ts" => "#{now.to_i}.000010")]]
    bad_posts.each do |posts|
      stub_page([*posts, reply("予約を取り消してください")])
      expect { request_change }.to raise_error(described_class::Error, unverified)
    end
  end

  it "全ページを確認できない履歴から部分結果を返さない" do
    stub_page([confirmation, reply("予約を取り消してください")], cursor: "page-2")
    stub_page([], from: "page-2", has_more: true)

    expect { request_change }.to raise_error(described_class::Error, unverified)
  end

  it "レート制限時に残り時間を返せる" do
    stub_request(:get, slack_url("conversations.replies")).with(query: replies_query, headers: slack_headers)
                                                          .to_return(status: 429, headers: { "Retry-After" => "90" })
    expect { request_change }.to raise_error(SlackSchedulingClient::RateLimited) do |error|
      expect(error.retry_after).to eq(90)
    end
  end

  describe "導入後の自動受付" do
    let(:enabled_at) { "#{now.to_i}.000000" }
    let(:latest_ts) { "#{now.to_i}.500000" }

    before { allow(Time).to receive(:now).and_return(now + 0.5) }

    it "導入前の取消と導入後の挨拶を受付に使わず挨拶まで既読にする" do
      old_cancel = reply("予約取消", posted_at: enabled_at)
      edited_cancel = reply("予約取消", posted_at: "#{(now - 1).to_i}.000002")
                      .merge("edited" => { "user" => "UPEER", "ts" => "#{now.to_i}.000002" })
      thanks = reply("ありがとうございます")
      stub_intake_page([confirmation, old_cancel, edited_cancel, thanks])

      result = intake
      expect(result).to include("confirmation_message_id" => confirmation_ts, "processed_through" => thanks.fetch("ts"),
                                "status" => "none", "evidence" => [], "reply_versions_from" => confirmation_ts)
      expect(result.fetch("reply_versions")).to match([old_cancel, edited_cancel, thanks].to_h do |message|
        [message.fetch("ts"), a_string_matching(/\A[0-9a-f]{64}\z/)]
      end)
    end

    it "停止中に届いた同じ操作の依頼を束ね、本人の投稿と版だけを記録する" do
      first = reply("日程変更")
      second = reply("日時を変更してください", posted_at: "#{now.to_i}.000004")
      courtesy = reply("ありがとうございます", posted_at: "#{now.to_i}.000005")
      bot = reply("予約取消", posted_at: "#{now.to_i}.000006").merge("app_id" => "AOTHER")
      stub_intake_page([confirmation, first], cursor: "page-2")
      stub_intake_page([first, bot, courtesy, second], from: "page-2")

      result = intake

      expect(result).to include("confirmation_message_id" => confirmation_ts, "status" => "reschedule_requested",
                                "processed_through" => courtesy.fetch("ts"))
      expect(result.fetch("evidence")).to match([first, second].map do |message|
        { "message_id" => message.fetch("ts"), "version" => a_string_matching(/\A[0-9a-f]{64}\z/) }
      end)
      expect(intake(previous: result)).to eq(result)
      expect(result.to_json).not_to include(first.fetch("text"), second.fetch("text"), courtesy.fetch("text"))
    end

    it "予約確定後の取消を受け付け、先行する日程変更がある取消は要確認にする" do
      cancel = reply("キャンセルしてください", posted_at: "#{now.to_i}.000004")
      stub_intake_page([confirmation, cancel])
      expect(intake.fetch("status")).to eq("cancellation_requested")

      stub_intake_page([confirmation, reply("日程変更"), cancel])
      expect(intake.fetch("status")).to eq("needs_clarification")
    end

    it "導入前の日程変更の相談は、導入後の対象を省略した取消の解釈にだけ使う" do
      change = reply("日程変更", posted_at: "#{(now - 1).to_i}.000002")
      stub_intake_page([confirmation, change])
      expect(intake).to include("status" => "none", "evidence" => [])

      { "キャンセルしてください" => "needs_clarification",
        "予約を取り消してください" => "cancellation_requested" }.each do |text, status|
        cancel = reply(text)
        stub_intake_page([confirmation, change, cancel])

        result = intake
        expect(result).to include("status" => status, "processed_through" => cancel.fetch("ts"))
        expect(result.fetch("evidence").map { |source| source.fetch("message_id") }).to eq([cancel.fetch("ts")])
      end
    end

    it "中断前に観測した日程変更の相談を後続ページの取消の解釈に使う" do
      change = reply("日程変更", posted_at: "#{(now - 1).to_i}.000002")
      initial = stub_intake_page([confirmation, change], cursor: "page-2")
      stub_request(:get, slack_url("conversations.replies"))
        .with(query: replies_query.merge(latest: latest_ts, cursor: "page-2"), headers: slack_headers)
        .to_return(status: 429, headers: { "Retry-After" => "60" })
      checkpoint = nil
      expect { intake { |value| checkpoint = JSON.parse(value.to_json) } }
        .to raise_error(SlackSchedulingClient::RateLimited)
      expect(checkpoint.to_json).not_to include(change.fetch("text"))
      expect(checkpoint.fetch("earlier_versions")).to match(change.fetch("ts") => a_string_matching(/\A[0-9a-f]{64}\z/))

      cancel = reply("キャンセルしてください")
      stub_intake_page([cancel], from: "page-2")
      expect(intake(scan: checkpoint)).to include("status" => "needs_clarification")
      expect(initial).to have_been_requested.once
    end

    it "日程変更の取り下げの追伸で要確認にし、挨拶や再依頼が来ても受付を復活させない" do
      change = reply("日程変更")
      follow_up = reply("やっぱり大丈夫です", posted_at: "#{now.to_i}.000004")
      stub_intake_page([confirmation, change])
      accepted = intake
      stub_intake_page([confirmation, change, follow_up])

      paused = intake(previous: accepted)

      expect(paused).to include("status" => "needs_clarification", "processed_through" => follow_up.fetch("ts"))
      evidence = paused.fetch("evidence").map { |source| source.fetch("message_id") }
      expect(evidence).to eq([change.fetch("ts"), follow_up.fetch("ts")])
      gratitude = reply("ありがとうございます", posted_at: "#{now.to_i}.000005")
      repeated = reply("日程変更", posted_at: "#{now.to_i}.000006")
      stub_intake_page([confirmation, change, follow_up, gratitude, repeated])

      updated = intake(previous: paused)
      expect(updated).to include("status" => "needs_clarification", "processed_through" => repeated.fetch("ts"))
      version = { "message_id" => repeated.fetch("ts"), "version" => a_string_matching(/\A[0-9a-f]{64}\z/) }
      expect(updated.fetch("evidence")).to match([*paused.fetch("evidence"), version])
      expect(intake(previous: JSON.parse(updated.to_json))).to eq(updated)
    end

    it "既に受け付けた投稿の編集や削除を検出し、元の証跡を保つ" do
      cancel = reply("予約取消")
      courtesy = reply("ありがとうございます", posted_at: "#{now.to_i}.000004")
      stub_intake_page([confirmation, cancel, courtesy])
      accepted = intake

      edited = cancel.merge("edited" => { "user" => "UPEER", "ts" => "#{now.to_i}.000005" })
      [[], [edited], [cancel.merge("text" => "予約取消お願いします")]].each do |changed|
        stub_intake_page([confirmation, *changed, courtesy])
        expect(intake(previous: accepted).except("reply_versions"))
          .to eq(accepted.except("reply_versions").merge("status" => "needs_clarification"))
      end
    end

    it "既読の挨拶を編集した追伸も要確認にする" do
      cancel = reply("予約取消")
      courtesy = reply("ありがとうございます", posted_at: "#{now.to_i}.000004")
      stub_intake_page([confirmation, cancel, courtesy])
      accepted = intake
      edited = courtesy.merge("text" => "取り消さずそのままにしてください",
                              "edited" => { "user" => "UPEER", "ts" => "#{now.to_i}.000005" })
      stub_intake_page([confirmation, cancel, edited])

      expect(intake(previous: accepted)).to include("status" => "needs_clarification",
                                                    "processed_through" => courtesy.fetch("ts"))
    end

    it "同じ投稿の異なる版が返ると受付を確定しない" do
      stub_intake_page([confirmation, reply("日程変更"), reply("予約取消")])

      expect { intake }.to raise_error(SlackSchedulingBookingChange::Unverified)
    end

    it "失敗した履歴取得や照合不能な確定投稿から受付を返さない" do
      stub_intake_page([confirmation, reply("予約取消")], cursor: "page-2")
      stub_intake_page([], from: "page-2", has_more: true)
      expect { intake }.to raise_error(SlackSchedulingClient::RequestError)

      stub_intake_page([confirmation.merge("bot_id" => "BOTHER"), reply("予約取消")])
      expect { intake }.to raise_error(SlackSchedulingBookingChange::Unverified)
    end

    it "429 を挟んで本文を含まない途中状態から引き継ぎ、新着は次の巡回で読む" do
      requested = reply("予約取消")
      first = stub_intake_page([confirmation, requested], cursor: "page-2")
      stub_request(:get, slack_url("conversations.replies"))
        .with(query: replies_query.merge(latest: latest_ts, cursor: "page-2"), headers: slack_headers)
        .to_return(status: 429, headers: { "Retry-After" => "60" })
      checkpoint = nil

      expect { intake { |value| checkpoint = JSON.parse(value.to_json) } }
        .to raise_error(SlackSchedulingClient::RateLimited)
      expect(checkpoint.to_json).not_to include(requested.fetch("text"), confirmation.fetch("text"))
      expect(checkpoint).not_to have_key("processed_through")

      allow(Time).to receive(:now).and_return(now + Rational(9, 10))
      newest = reply("やっぱり大丈夫です", posted_at: "#{now.to_i}.700000")
      stub_intake_page([newest], from: "page-2")
      accepted = intake(scan: checkpoint)

      expect(first).to have_been_requested.once
      expect(accepted).to include("status" => "cancellation_requested", "processed_through" => requested.fetch("ts"))
      stub_intake_page([confirmation, requested, newest], latest: "#{now.to_i}.900000")
      expect(intake(previous: accepted)).to include("status" => "needs_clarification",
                                                    "processed_through" => newest.fetch("ts"))
    end

    it "期限切れのカーソルを破棄して次の巡回で履歴を最初から照合できる" do
      stub_intake_page([confirmation], cursor: "expired")
      stub_request(:get, slack_url("conversations.replies"))
        .with(query: replies_query.merge(latest: latest_ts, cursor: "expired"), headers: slack_headers)
        .to_return(body: { ok: false, error: "invalid_cursor" }.to_json)
      checkpoints = []

      expect { intake { |value| checkpoints << value } }.to raise_error(SlackSchedulingClient::InvalidCursor)
      expect(checkpoints.map(&:nil?)).to eq([false, true])

      stub_intake_page([confirmation, reply("日程変更")])
      expect(intake).to include("status" => "reschedule_requested")
    end

    def intake(previous: nil, scan: nil, &)
      slack = SlackSchedulingClient.new(env: @worker_env)
      booking_change = SlackSchedulingBookingChange.new(slack:, state: case_state, record:, auth: identity)
      booking_change.intake(enabled_at:, previous:, scan:, &)
    end

    def stub_intake_page(messages, latest: latest_ts, **)
      stub_page(messages, latest:, **)
    end
  end

  def request_change = worker.booking_change_request(id:)

  def write_private(path, data)
    File.open(path, "w", 0o600) { |file| file.puts(data) }
  end

  def write_case(state)
    write_private(File.join(@directory, "#{id}.json"), state.to_json)
  end

  def reply(text, user: "UPEER", posted_at: "#{now.to_i}.000003")
    { "type" => "message", "user" => user, "thread_ts" => thread_ts, "ts" => posted_at, "text" => text }
  end

  def stub_case(status: 200, body: record)
    stub_request(:get, sukesan_url).with(headers: { "Authorization" => "Bearer #{key}" })
                                   .to_return(status:, body: body.to_json)
  end

  def slack_url(method) = "https://slack.com/api/#{method}"
  def slack_headers = { "Authorization" => "Bearer #{bot_token}" }

  def stub_auth(auth: identity)
    stub_request(:post, slack_url("auth.test")).with(headers: slack_headers).to_return(
      body: auth.merge("ok" => true).to_json
    )
  end

  def replies_query
    { channel:, ts: thread_ts, oldest: confirmation_ts, limit: 15, inclusive: true }
  end

  def stub_page(messages, cursor: nil, from: nil, has_more: !cursor.nil?, latest: nil)
    body = { ok: true, messages:, has_more:, response_metadata: { next_cursor: cursor.to_s } }
    query = replies_query.merge(cursor: from, latest:).compact
    stub_request(:get, slack_url("conversations.replies")).with(query:, headers: slack_headers)
                                                          .to_return(body: body.to_json)
  end
end
