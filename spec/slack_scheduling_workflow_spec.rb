# frozen_string_literal: true

require_relative "../lib/slack_scheduling_workflow"

RSpec.describe SlackSchedulingWorkflow do
  subject(:workflow) { described_class.new(api:, slack:) }

  let(:api) { instance_double(SchedulingAvailabilityClient) }
  let(:slack) { instance_double(SlackSchedulingClient) }
  let(:id) { "conversation_#{'a' * 64}" }
  let(:peer) { "UPERSON1" }
  let(:channel) { "DDIRECT1" }
  let(:root) { "1796126400.000001" }
  let(:reply_ts) { "1796126401.000001" }
  let(:followup) { "1796126402.000001" }
  let(:request_id) { "availability_11111111-2222-4333-8444-555555555555" }
  let(:meta) { { "id" => id, "account" => "slack:TWORKSPACE:UBOT1", "peer" => peer } }
  let(:start_state) do
    meta.merge("status" => "active", "start_date" => "2026-12-01", "end_date" => "2026-12-04")
  end
  let(:waiting_state) do
    start_state.merge("channel" => channel, "thread_ts" => root, "offer_ts" => root, "after_ts" => root,
                      "offer_offset" => 0, "next_offset" => 2, "reply_tracking_offer_ts" => root)
  end
  let(:slots) do
    (13..14).map do |hour|
      { "starts_at" => "2026-12-02T#{hour}:00:00+09:00", "ends_at" => "2026-12-02T#{hour}:30:00+09:00" }
    end
  end
  let(:record) do
    meta.merge(start_state.slice("start_date", "end_date"), "status" => "started", "version" => 1,
                                                            "duration_minutes" => 30, "title" => "打ち合わせ")
  end
  let(:ready) { record.merge("status" => "offer_ready", "version" => 2, "offer" => { "slots" => slots }) }
  let(:waiting) do
    ready.merge("status" => "awaiting_reply", "version" => 4, "thread_id" => root,
                "offer" => ready.fetch("offer").merge("message_id" => root))
  end
  let(:saved) { [] }

  before do
    auth = { "team_id" => "TWORKSPACE", "user_id" => "UBOT1", "bot_id" => "BAPP1" }
    allow(slack).to receive(:auth_test).and_return(auth)
  end

  def tick(state)
    workflow.tick(state) { |updated| saved << updated }
  end

  def incoming(text, message_ts: reply_ts, **attributes)
    { "type" => "message", "text" => text, "ts" => message_ts, "thread_ts" => root, "user" => peer }
      .merge(attributes.transform_keys(&:to_s))
  end

  def page(messages, cursor: nil) = { "messages" => messages, "next_cursor" => cursor }

  def reply_request(oldest: root, latest: nil, inclusive: false, cursor: nil)
    { channel: channel, thread_ts: root, oldest: oldest, inclusive: inclusive, cursor: cursor }
      .merge(latest ? { latest: latest } : {})
  end

  describe "#start" do
    it "指定されたユーザーで会話を開始し、Slack 投稿はワーカーに任せる" do
      intent = { "account" => "slack:TWORKSPACE:UBOT1", "peer" => peer, "operation_id" => "intent-1",
                 "requester_name" => "さとう", "title" => "打ち合わせ", "duration_minutes" => 30,
                 "start_date" => "2026-12-01", "end_date" => "2026-12-04" }
      expect(api).to receive(:start_conversation).with(intent)
                                                 .and_return(record)

      result = workflow.start(operation_id: "intent-1", peer:, requester_name: "さとう", title: "打ち合わせ",
                              duration_minutes: 30, start_date: "2026-12-01", end_date: "2026-12-04")

      expect(result).to eq(start_state)
    end

    it "ボット自身、複数人、DM ID、表示名を相手に使わない" do
      ["UBOT1", "UONE,UOTHER", channel, "さとう"].each do |invalid|
        expect do
          workflow.start(operation_id: "intent-1", peer: invalid, requester_name: "さとう", title: "打ち合わせ",
                         duration_minutes: 30, start_date: "2026-12-01", end_date: "2026-12-04")
        end.to raise_error(described_class::Error)
      end
    end
  end

  describe "候補を作るとき" do
    it "空き検索の上位3枠を API に記録する" do
      expect(api).to receive(:get_conversation).with(id:).and_return(record)
      found_slots = (13..16).map { |hour| { "starts_at" => "2026-12-02T#{hour}:00:00+09:00" } }
      found = { "slots" => found_slots, "query_only" => false, "request_id" => request_id }
      starts = found_slots.first(3).map { |slot| slot.fetch("starts_at") }
      expect(api).to receive(:search).with(start_date: "2026-12-01", end_date: "2026-12-04", duration_minutes: 30,
                                           windows: nil).and_return(found)
      expect(api).to receive(:advance_conversation).with(
        id:, operation: hash_including("action" => "prepare_offer", "expected_version" => 1, "request_id" => request_id,
                                       "selected_starts" => starts)
      ).and_return(ready.merge("applied" => true))

      tick(start_state)
    end

    it "問い合わせに記録された希望時間帯で再検索し、空きがなければ保留する" do
      windows = [{ "starts_at" => "2026-12-03T03:00:00Z", "ends_at" => "2026-12-03T15:00:00Z" }]
      reply = { "reply_kind" => "inquiry", "windows" => windows }
      needs_offer = waiting.merge("status" => "needs_offer", "reply" => reply)
      expect(api).to receive(:get_conversation).with(id:).and_return(needs_offer)
      expect(slack).to receive(:replies).with(**reply_request).and_return(page([]))
      expect(api).to receive(:search).with(start_date: "2026-12-02", end_date: "2026-12-04", duration_minutes: 30,
                                           windows:)
                                     .and_return({ "slots" => [], "unsearched_period" => nil })

      expect(tick(waiting_state)).to include("status" => "needs_attention", "notice" => "no_available_slot")
    end

    it "番号で選んだ候補が埋まっても最後の希望時間帯で再提案する" do
      windows = [{ "starts_at" => "2026-12-03T03:00:00Z", "ends_at" => "2026-12-03T08:00:00Z" }]
      needs_offer = waiting.merge("status" => "needs_offer", "search_windows" => windows,
                                  "reply" => { "message_id" => reply_ts, "selected_position" => 1 })
      expect(api).to receive(:get_conversation).with(id:).and_return(needs_offer)
      expect(slack).to receive(:replies).with(**reply_request(oldest: reply_ts, inclusive: true)).and_return(page([]))
      expect(api).to receive(:search).with(start_date: "2026-12-02", end_date: "2026-12-04", duration_minutes: 30,
                                           windows:).and_return({ "slots" => [] })

      tick(waiting_state)
    end

    it "自動確定が無効でも、検索を永続化できた場合は候補を用意する" do
      expect(api).to receive(:get_conversation).with(id:).and_return(record)
      expect(api).to receive(:search).and_return({ "query_only" => true, "request_id" => request_id, "slots" => slots })
      expect(api).to receive(:advance_conversation).with(
        id:, operation: hash_including("action" => "prepare_offer", "request_id" => request_id)
      ).and_return(ready)

      tick(start_state)
    end

    it "検索記録を保存できない場合は候補を用意できないことを示す" do
      expect(api).to receive(:get_conversation).with(id:).and_return(record)
      expect(api).to receive(:search).and_return({ "query_only" => true, "slots" => slots,
                                                   "request_id" => request_id.sub("-4333-", "-8333-") })

      expect(tick(start_state)).to include("status" => "needs_attention", "notice" => "booking_unavailable")
    end

    it "Slack の送信アカウントが変わった場合は保留する" do
      allow(slack).to receive(:auth_test).and_return({ "team_id" => "TOTHER", "user_id" => "UBOT1" })

      expect(tick(start_state)).to include("status" => "needs_attention", "notice" => "slack_account_changed")
    end

    it "Slack から認証・権限エラーを受けた案件を所有者に示す" do
      allow(slack).to receive(:auth_test).and_raise(SlackSchedulingClient::AccessDenied.new("invalid_auth"))

      expect(tick(start_state)).to include("status" => "needs_attention", "notice" => "slack_access_denied")
    end
  end

  describe "投稿と復旧" do
    it "投稿に先立って操作を永続化し、DM 投稿の受領証から初回提示を記録する" do
      expect(api).to receive(:get_conversation).with(id:).and_return(ready)
      expect(slack).to receive(:open_dm).with(peer:).and_return(channel)
      expect(api).to receive(:advance_conversation).with(id:,
                                                         operation: hash_including("action" => "begin_send")) do |args|
        key = args.fetch(:operation).fetch("operation_id")
        expect(saved.last.fetch("delivery")).to include("stage" => "ready", "operation_id" => key)
        ready.merge("status" => "offer_sending", "version" => 3, "send_operation_id" => key, "applied" => true)
      end
      expect(slack).to receive(:post_message).with(channel:, thread_ts: nil, text: a_string_including("1. "),
                                                   block_id: anything) do |args|
        expect(saved.last.fetch("delivery")).to include("stage" => "posting", "operation_id" => args.fetch(:block_id))
        root
      end
      expect(api).to receive(:advance_conversation).with(
        id:, operation: hash_including("action" => "record_sent", "account" => meta.fetch("account"), "peer" => peer,
                                       "thread_id" => root, "message_id" => root, "expected_version" => 3)
      ) do
        expect(saved.last.fetch("delivery")).to include("stage" => "sent", "message_ts" => root)
        waiting.merge("applied" => true)
      end

      expect(tick(start_state)).to include("offer_ts" => root, "thread_ts" => root, "next_offset" => 2,
                                           "delivery" => nil)
    end

    it "再起動時は Slack 履歴の本人・識別子・親投稿を照合して送信済みを記録する" do
      key = "original-send"
      intent = { "kind" => "offer", "operation_id" => key, "offset" => 0, "stage" => "posting", "version" => 2 }
      sending = ready.merge("status" => "offer_sending", "version" => 3, "send_operation_id" => key)
      expect(api).to receive(:get_conversation).with(id:).and_return(sending)
      post = { "type" => "message", "ts" => root, "user" => "UBOT1", "blocks" => [{ "block_id" => key }] }
      irrelevant = [post.merge("user" => peer, "ts" => followup), post.merge("thread_ts" => reply_ts, "ts" => followup)]
      expect(slack).to receive(:history).with(channel:, oldest: nil, cursor: nil).and_return(
        page([post, *irrelevant])
      )
      expect(api).to receive(:advance_conversation).with(
        id:, operation: hash_including("action" => "record_sent", "send_operation_id" => key, "message_id" => root)
      ).and_return(waiting.merge("applied" => true))

      expect(tick(start_state.merge("channel" => channel, "delivery" => intent))).to include("offer_ts" => root)
    end

    it "begin_send 記録後に停止した場合、未投稿の意図を再検証して投稿する" do
      key = "original-send"
      intent = { "kind" => "offer", "operation_id" => key, "offset" => 0, "stage" => "ready", "version" => 2 }
      sending = ready.merge("status" => "offer_sending", "version" => 3, "send_operation_id" => key)
      expect(api).to receive(:get_conversation).with(id:).and_return(sending)
      expect(api).to receive(:advance_conversation).with(
        id:, operation: hash_including("action" => "check_send", "send_operation_id" => key)
      ).and_return(sending.merge("applied" => false))
      expect(slack).to receive(:post_message).with(channel:, text: anything, thread_ts: nil, block_id: key)
                                             .and_return(root)
      expect(api).to receive(:advance_conversation).with(id:, operation: hash_including("action" => "record_sent"))
                                                   .and_return(waiting.merge("applied" => true))

      expect(tick(start_state.merge("channel" => channel, "delivery" => intent))).to include("offer_ts" => root)
    end

    it "Slack の429応答を意図とともに保存し、指定時刻までは再送しない" do
      now = Time.at(1_796_126_400)
      allow(Time).to receive(:now).and_return(now)
      allow(api).to receive(:get_conversation).with(id:).and_return(ready)
      expect(slack).to receive(:open_dm).with(peer:).and_return(channel)
      expect(api).to receive(:advance_conversation).with(id:,
                                                         operation: hash_including("action" => "begin_send")) do |args|
        key = args.fetch(:operation).fetch("operation_id")
        ready.merge("status" => "offer_sending", "version" => 3, "send_operation_id" => key, "applied" => true)
      end
      expect(slack).to receive(:post_message).and_raise(SlackSchedulingClient::RateLimited.new("15"))
      expect { tick(start_state) }.to raise_error(SlackSchedulingClient::RateLimited)

      queued = saved.last
      key = queued.dig("delivery", "operation_id")
      expect(queued.fetch("delivery")).to include("stage" => "rate_limited", "retry_at" => now.to_f + 15)
      allow(api).to receive(:get_conversation).with(id:).and_return(
        ready.merge("status" => "offer_sending", "version" => 3, "send_operation_id" => key)
      )
      expect(tick(queued)).to eq(queued)

      allow(Time).to receive(:now).and_return(now + 15)
      sending = ready.merge("status" => "offer_sending", "version" => 3, "send_operation_id" => key)
      expect(api).to receive(:advance_conversation).with(
        id:, operation: hash_including("action" => "check_send", "send_operation_id" => key)
      ).and_return(sending.merge("applied" => false))
      expect(slack).to receive(:post_message).with(channel:, text: anything, thread_ts: nil,
                                                   block_id: key).and_return(root)
      expect(api).to receive(:advance_conversation).with(id:, operation: hash_including("action" => "record_sent"))
                                                   .and_return(waiting.merge("applied" => true))
      expect(tick(queued)).to include("offer_ts" => root)
    end

    it "投稿前に期限切れになった提示を破棄し、新しい検索に戻る" do
      expired = ready.merge("status" => "needs_offer", "version" => 3)
      expect(api).to receive(:get_conversation).with(id:).and_return(ready, expired)
      expect(slack).to receive(:open_dm).with(peer:).and_return(channel)
      expect(api).to receive(:advance_conversation).with(id:, operation: hash_including("action" => "begin_send"))
                                                   .and_return(expired)
      expect(api).to receive(:search).and_return({ "slots" => [] })

      after = tick(start_state)
      expect(after).to include("delivery" => nil, "status" => "active")
      tick(after)
    end

    it "429 で未送信だった確定通知は予約取消後に投稿しない" do
      key = "notify-confirmation"
      intent = { "kind" => "confirmation", "operation_id" => key, "stage" => "rate_limited", "version" => 5,
                 "retry_at" => 0 }
      sending = waiting.merge("status" => "confirmation_sending", "version" => 6, "send_operation_id" => key)
      expect(api).to receive(:get_conversation).with(id:).and_return(sending)
      expect(api).to receive(:advance_conversation).with(
        id:, operation: hash_including("action" => "check_send", "send_operation_id" => key)
      ).and_return(sending.merge("status" => "closed", "close_reason" => "booking_cancelled"))

      expect(tick(waiting_state.merge("delivery" => intent))).to include("status" => "closed", "delivery" => nil)
    end

    it "再提案が429で未送信の間に届いた辞退を前回の提示に対する返信として適用する" do
      key = "next-offer"
      intent = { "kind" => "offer", "operation_id" => key, "stage" => "rate_limited", "version" => 5,
                 "offset" => 2, "retry_at" => 0 }
      sending = waiting.merge("status" => "offer_sending", "version" => 6, "send_operation_id" => key)
      expect(api).to receive(:get_conversation).with(id:).and_return(sending)
      expect(slack).to receive(:replies).with(**reply_request).and_return(page([incoming("今回は辞退します")]))
      expect(api).to receive(:advance_conversation).with(
        id:, operation: hash_including("action" => "supersede_reply", "in_reply_to" => root, "message_id" => reply_ts,
                                       "reply_kind" => "declined", "send_operation_id" => key)
      ).and_return(waiting.merge("status" => "closed", "version" => 7, "reply" => { "message_id" => reply_ts }))

      expect(tick(waiting_state.merge("delivery" => intent))).to include("delivery" => nil, "last_reply_ts" => reply_ts)
    end

    it "投稿の成否が不明な再提案は追伸があっても送信履歴との照合を先に行う" do
      key = "next-offer"
      intent = { "kind" => "offer", "operation_id" => key, "stage" => "posting", "version" => 5, "offset" => 2 }
      sending = waiting.merge("status" => "offer_sending", "version" => 6, "send_operation_id" => key)
      expect(api).to receive(:get_conversation).with(id:).and_return(sending)
      expect(slack).to receive(:replies).with(**reply_request(oldest: nil)).and_return(page([incoming("辞退します")]))

      expect(tick(waiting_state.merge("delivery" => intent))).to include("status" => "needs_attention",
                                                                         "notice" => "delivery_unconfirmed")
    end

    it "再提案と前後して届いた辞退を投稿時刻まで既読にしない" do
      key = "next-offer"
      intent = { "kind" => "offer", "operation_id" => key, "stage" => "sent", "version" => 5,
                 "offset" => 2, "message_ts" => followup }
      sending = waiting.merge("status" => "offer_sending", "version" => 6, "send_operation_id" => key)
      offered = waiting.merge("version" => 7, "offer" => { "message_id" => followup, "slots" => slots })
      expect(api).to receive(:get_conversation).with(id:).and_return(sending, offered)
      expect(api).to receive(:advance_conversation).with(id:, operation: hash_including("action" => "record_sent"))
                                                   .and_return(offered)
      expect(slack).to receive(:replies).with(**reply_request).and_return(page([incoming("今回は辞退します")]))
      expect(api).to receive(:advance_conversation).with(
        id:, operation: hash_including("action" => "receive_reply", "message_id" => reply_ts,
                                       "in_reply_to" => followup, "reply_kind" => "declined")
      ).and_return(offered.merge("status" => "closed", "reply" => { "message_id" => reply_ts }))

      expect(tick(tick(waiting_state.merge("delivery" => intent)))).to include("last_reply_ts" => reply_ts)
    end
  end

  describe "返信と予約" do
    it "別人、別スレッド、古い返信、アプリ通知を採用しない" do
      expect(api).to receive(:get_conversation).with(id:).and_return(waiting)
      messages = [incoming("1番", user: "UOTHER"), incoming("1番", thread_ts: followup), incoming("1番", message_ts: root),
                  incoming("1番", subtype: "bot_message"),
                  incoming("1番", bot_id: "BAPP2"), incoming("1番", channel: "DOTHER")]
      expect(slack).to receive(:replies).with(**reply_request).and_return(page(messages))

      expect(tick(waiting_state)).to eq(waiting_state)
    end

    it "編集済み返信が単独でも聞き返す" do
      expect(api).to receive(:get_conversation).with(id:).and_return(waiting)
      expect(slack).to receive(:replies).with(**reply_request)
                                        .and_return(page([incoming("1番", edited: { "ts" => followup })]))
      expect(slack).to receive(:post_message).with(channel:, thread_ts: root, block_id: anything,
                                                   text: SlackSchedulingReply.clarification).and_return(followup)

      expect(tick(waiting_state)).to include("last_reply_ts" => followup, "reply_through_ts" => reply_ts)
    end

    it "本文付きの本人の特殊形式の追伸があれば番号だけで予約しない" do
      expect(api).to receive(:get_conversation).with(id:).and_return(waiting)
      messages = [incoming("2番でお願いします"), incoming("待ってください", message_ts: followup, subtype: "me_message")]
      expect(slack).to receive(:replies).with(**reply_request).and_return(page(messages))
      expect(slack).to receive(:post_message).with(channel:, thread_ts: root, block_id: anything,
                                                   text: a_string_including("1通にまとめて")).and_return("1796126403.000001")

      expect(tick(waiting_state)).to include("last_reply_ts" => followup)
    end

    it "聞き返した元投稿に新しい編集があれば後続の番号と一緒に聞き返す" do
      expect(api).to receive(:get_conversation).with(id:).and_return(waiting)
      edited_at = "1796126403.000001"
      after = waiting_state.merge("last_reply_ts" => reply_ts, "reply_through_ts" => reply_ts,
                                  "reply_observations" => { reply_ts => nil })
      messages = [incoming("辞退します", edited: { "ts" => edited_at }),
                  incoming("2番でお願いします", message_ts: followup)]
      expect(slack).to receive(:replies).with(**reply_request(oldest: reply_ts, inclusive: true))
                                        .and_return(page(messages))
      expect(slack).to receive(:post_message).with(channel:, thread_ts: root, block_id: anything,
                                                   text: a_string_including("1通にまとめて")).and_return("1796126404.000001")

      expect(tick(after)).to include("last_reply_ts" => edited_at, "reply_through_ts" => followup,
                                     "reply_observations" => { reply_ts => edited_at, followup => nil })
    end

    it "聞き返した元投稿の編集時刻が不明なら後続の番号では予約しない" do
      expect(api).to receive(:get_conversation).with(id:).and_return(waiting)
      after = waiting_state.merge("last_reply_ts" => reply_ts, "reply_through_ts" => reply_ts,
                                  "reply_observations" => { reply_ts => nil })
      messages = [incoming("辞退します", edited: { "user" => peer }),
                  incoming("2番でお願いします", message_ts: followup)]
      expect(slack).to receive(:replies).with(**reply_request(oldest: reply_ts, inclusive: true))
                                        .and_return(page(messages))

      expect(tick(after)).to include("status" => "needs_attention", "notice" => "reply_edit_unverified")
    end

    it "同じ巡回の後続ページを取得中に編集された辞退では案件を終了しない" do
      expect(api).to receive(:get_conversation).with(id:).and_return(waiting)
      expect(slack).to receive(:replies).with(**reply_request).and_return(page([incoming("辞退します")], cursor: "page2"))
      expect(slack).to receive(:replies).with(**reply_request(cursor: "page2")).and_return(page([]))
      exact = reply_request(oldest: reply_ts, latest: reply_ts, inclusive: true)
      edited = incoming("間違いです", edited: { "ts" => followup })
      expect(slack).to receive(:replies).with(**exact).and_return(page([edited]))
      expect(slack).to receive(:post_message).with(channel:, thread_ts: root, block_id: anything,
                                                   text: SlackSchedulingReply.clarification).and_return(followup)

      expect(tick(waiting_state)).to include("status" => "active", "last_reply_ts" => followup)
    end

    it "対象投稿の再確認が繰り返し429になる場合は保留し、ワーカーにも待機を知らせる" do
      expect(api).to receive(:get_conversation).with(id:).twice.and_return(waiting)
      expect(slack).to receive(:replies).with(**reply_request).and_return(page([incoming("辞退します")], cursor: "page2"))
      expect(slack).to receive(:replies).with(**reply_request(cursor: "page2")).and_return(page([]))
      exact = reply_request(oldest: reply_ts, latest: reply_ts, inclusive: true)
      limited = SlackSchedulingClient::RateLimited.new("60")
      expect(slack).to receive(:replies).with(**exact).twice.and_raise(limited)
      expect { tick(waiting_state) }.to raise_error(SlackSchedulingClient::RateLimited)

      expect(slack).to receive(:replies).with(**reply_request(oldest: reply_ts)).and_return(page([]))
      expect { tick(saved.last) }.to raise_error(SlackSchedulingClient::RateLimited)
      expect(saved.last).to include("status" => "needs_attention", "notice" => "slack_history_incomplete")
    end

    it "履歴の2ページ目が429でも、確認した返信を保持して次の巡回で続きから読む" do
      allow(api).to receive(:get_conversation).with(id:).and_return(waiting)
      expect(slack).to receive(:replies).with(**reply_request).once
                                        .and_return(page([incoming("1番でお願いします")], cursor: "page2"))
      expect(slack).to receive(:replies).with(**reply_request(cursor: "page2"))
                                        .and_raise(SlackSchedulingClient::RateLimited.new("1"))
      expect { tick(waiting_state) }.to raise_error(SlackSchedulingClient::RateLimited)

      checkpoint = saved.last
      expect(checkpoint.dig("message_scan", "matches")).to eq(
        [{ "ts" => reply_ts, "source_ts" => reply_ts, "parsed" => { "selected_position" => 1 } }]
      )
      extra = incoming("やはり待ってください", message_ts: followup)
      expect(slack).to receive(:replies).with(**reply_request(cursor: "page2")).and_return(page([extra]))
      expect(slack).to receive(:replies).with(**reply_request(oldest: followup)).and_return(page([]))
      expect(slack).to receive(:post_message).with(channel:, thread_ts: root, block_id: anything,
                                                   text: a_string_including("1通にまとめて")).and_return("1796126405.000001")

      expect(tick(checkpoint)).to include("message_scan" => nil, "last_reply_ts" => followup)
    end

    it "429 前に保存した合意の現在の内容を再読し、編集されていれば聞き返す" do
      allow(api).to receive(:get_conversation).with(id:).and_return(waiting)
      expect(slack).to receive(:replies).with(**reply_request).once
                                        .and_return(page([incoming("2番でお願いします")], cursor: "page2"))
      expect(slack).to receive(:replies).with(**reply_request(cursor: "page2"))
                                        .and_raise(SlackSchedulingClient::RateLimited.new("1"))
      expect { tick(waiting_state) }.to raise_error(SlackSchedulingClient::RateLimited)

      checkpoint = saved.last
      expect(slack).to receive(:replies).with(**reply_request(cursor: "page2")).and_return(page([]))
      expect(slack).to receive(:replies).with(**reply_request(oldest: reply_ts)).and_return(page([]))
      exact = reply_request(oldest: reply_ts, latest: reply_ts, inclusive: true)
      expect(slack).to receive(:replies).with(**exact).and_return(page([], cursor: "source2"))
      edited = incoming("やはり待ってください", edited: { "ts" => followup })
      expect(slack).to receive(:replies).with(**exact, cursor: "source2").and_return(page([edited]))
      expect(slack).to receive(:post_message).with(channel:, thread_ts: root, block_id: anything,
                                                   text: SlackSchedulingReply.clarification).and_return(followup)

      expect(tick(checkpoint)).to include("message_scan" => nil, "last_reply_ts" => followup)
    end

    it "同じ投稿 ID の候補選択が重複しても、現在の提示に対応付けて1回だけ処理する" do
      updated_state = waiting_state.merge("offer_ts" => reply_ts, "after_ts" => reply_ts, "offer_offset" => 2)
      latest = waiting.merge("offer" => { "message_id" => reply_ts, "slots" => slots })
      expect(api).to receive(:get_conversation).with(id:).and_return(latest)
      selection = incoming("3番でお願いします", message_ts: followup)
      messages = [selection, selection.merge("reactions" => [{ "name" => "thumbsup" }])]
      expect(slack).to receive(:replies).with(**reply_request(oldest: reply_ts)).and_return(page(messages))
      expect(api).to receive(:advance_conversation).with(
        id:, operation: hash_including("action" => "receive_reply", "selected_position" => 1, "thread_id" => root,
                                       "in_reply_to" => reply_ts, "message_id" => followup, "peer" => peer)
      ).and_return(latest.merge("status" => "booking_pending", "version" => 5, "applied" => true,
                                "reply" => { "message_id" => followup, "selected_position" => 1 }))

      expect(tick(updated_state)).to include("last_reply_ts" => followup)
    end

    it "希望条件と予約依頼が別々に届いたら、1通にまとめた回答を求める" do
      clarification = "1796126403.000001"
      explicit_reply = "1796126404.000001"
      messages = [incoming("木曜13時は難しいです"),
                  incoming("木曜午後の空いているところでお願いします", message_ts: followup)]
      allow(api).to receive(:get_conversation).with(id:).and_return(waiting)
      expect(slack).to receive(:replies).with(**reply_request).and_return(page(messages))
      expect(slack).to receive(:post_message).with(channel:, thread_ts: root, block_id: anything,
                                                   text: a_string_including("1通にまとめて")).and_return(clarification)

      after = tick(waiting_state)
      expect(after).to include("offer_ts" => root, "last_reply_ts" => followup)

      reply = incoming("2番でお願いします", message_ts: explicit_reply)
      expect(slack).to receive(:replies).with(**reply_request(oldest: reply_ts, inclusive: true))
                                        .and_return(page(messages + [reply]))
      expect(api).to receive(:advance_conversation).with(
        id:, operation: hash_including("action" => "receive_reply", "selected_position" => 2,
                                       "in_reply_to" => root, "message_id" => explicit_reply)
      ).and_return(waiting.merge("status" => "booking_pending", "version" => 5, "applied" => true,
                                 "reply" => { "message_id" => explicit_reply, "selected_position" => 2 }))

      expect(tick(after)).to include("last_reply_ts" => explicit_reply)
    end

    it "旧番号で予約せず聞き返し、その後の回答を同じ提示に結び付ける" do
      newest_offer = followup
      old_reply = "1796126403.000001"
      clarification = "1796126404.000001"
      explicit_reply = "1796126405.000001"
      updated_state = waiting_state.merge("offer_ts" => newest_offer, "after_ts" => newest_offer, "offer_offset" => 2,
                                          "reply_tracking_offer_ts" => newest_offer)
      latest = waiting.merge("offer" => { "message_id" => newest_offer, "slots" => slots })
      allow(api).to receive(:get_conversation).with(id:).and_return(latest)
      expect(slack).to receive(:replies).with(**reply_request(oldest: newest_offer))
                                        .and_return(page([incoming("1番でお願いします", message_ts: old_reply)]))
      expect(slack).to receive(:post_message).with(channel:, text: SlackSchedulingReply.clarification, thread_ts: root,
                                                   block_id: anything).and_return(clarification)

      after = tick(updated_state)
      expect(after).to include("offer_ts" => newest_offer, "last_reply_ts" => old_reply)

      expect(slack).to receive(:replies).with(**reply_request(oldest: old_reply, inclusive: true))
                                        .and_return(page([incoming("1番でお願いします", message_ts: old_reply),
                                                          incoming("4番でお願いします", message_ts: explicit_reply)]))
      expect(api).to receive(:advance_conversation).with(
        id:, operation: hash_including("action" => "receive_reply", "selected_position" => 2,
                                       "in_reply_to" => newest_offer, "message_id" => explicit_reply)
      ).and_return(latest.merge("status" => "booking_pending", "version" => 5, "applied" => true))

      tick(after)
    end

    it "予約結果を照会し、元の依頼の未試行を確認できた場合だけ予約を再開する" do
      unknown = waiting.merge("status" => "booking_pending", "version" => 5, "booking" => { "status" => "unknown" },
                              "reply" => { "message_id" => reply_ts, "selected_position" => 1, "in_reply_to" => root })
      no_record = unknown.merge("version" => 6, "booking" => { "status" => "no_record" })
      expect(api).to receive(:get_conversation).with(id:).and_return(unknown)
      expect(api).to receive(:advance_conversation).with(id:, operation: hash_including("action" => "lookup_booking"))
                                                   .ordered.and_return(no_record.merge("applied" => true))
      expect(slack).to receive(:replies).with(**reply_request(oldest: reply_ts, inclusive: true)).ordered
                                        .and_return(page([incoming("1番でお願いします")]))
      expect(api).to receive(:advance_conversation).with(id:, operation: hash_including("action" => "resume_booking"))
                                                   .ordered.and_return(no_record.merge("status" => "confirmed",
                                                                                       "applied" => true))

      tick(waiting_state)
    end

    it "保存済みの合意自体が編集された場合は未試行の予約を取り下げ、確認を求める" do
      selection = { "message_id" => reply_ts, "selected_position" => 1 }
      pending = waiting.merge("status" => "booking_pending", "version" => 5, "booking" => { "status" => "no_record" },
                              "reply" => selection)
      expect(api).to receive(:get_conversation).with(id:).and_return(pending)
      expect(api).to receive(:advance_conversation).with(id:, operation: hash_including("action" => "lookup_booking"))
                                                   .and_return(pending)
      modified = incoming("待ってください", edited: { "ts" => followup, "user" => peer })
      expect(slack).to receive(:replies).with(**reply_request(oldest: reply_ts, inclusive: true))
                                        .and_return(page([modified]))
      changed = { "message_id" => reply_ts, "reply_kind" => "clarification" }
      expect(api).to receive(:advance_conversation).with(
        id:, operation: hash_including("action" => "supersede_reply", "in_reply_to" => root, "message_id" => reply_ts,
                                       "reply_kind" => "clarification")
      ).and_return(waiting.merge("version" => 6, "reply" => changed))
      expect(slack).to receive(:post_message).with(channel:, thread_ts: root, block_id: anything,
                                                   text: SlackSchedulingReply.clarification)
                                             .and_return("1796126403.000001")

      expect(tick(waiting_state)).to include("last_reply_ts" => reply_ts, "delivery" => nil,
                                             "reply_observations" => { reply_ts => followup })
    end

    it "空の先頭ページだけでは元の合意がないと判断しない" do
      selection = { "message_id" => reply_ts, "selected_position" => 1, "in_reply_to" => root }
      pending = waiting.merge("status" => "booking_pending", "version" => 5, "booking" => { "status" => "no_record" },
                              "reply" => selection)
      expect(api).to receive(:get_conversation).with(id:).and_return(pending)
      expect(api).to receive(:advance_conversation).with(id:, operation: hash_including("action" => "lookup_booking"))
                                                   .and_return(pending)
      first = reply_request(oldest: reply_ts, inclusive: true)
      expect(slack).to receive(:replies).with(**first).and_return(page([], cursor: "page2"))
      expect(slack).to receive(:replies).with(**first, cursor: "page2")
                                        .and_return(page([incoming("1番でお願いします")]))
      expect(api).to receive(:advance_conversation).with(id:, operation: hash_including("action" => "resume_booking"))
                                                   .and_return(pending.merge("status" => "confirmed"))

      expect(tick(waiting_state)).to include("status" => "active")
    end

    it "旧解釈の合意は未試行を確認してから聞き直し、新しい回答で予約に進める" do
      window = [{ "starts_at" => "2026-12-03T03:00:00+09:00", "ends_at" => "2026-12-03T17:00:00+09:00" }]
      agreement = { "message_id" => reply_ts, "windows" => window, "in_reply_to" => root }
      pending = waiting.merge("status" => "booking_pending", "version" => 5, "booking" => { "status" => "no_record" },
                              "reply" => agreement)
      changed = { "message_id" => reply_ts, "reply_kind" => "clarification", "in_reply_to" => root }
      reopened = waiting.merge("version" => 6, "reply" => changed)
      expect(api).to receive(:get_conversation).with(id:).and_return(pending, reopened)
      expect(api).to receive(:advance_conversation).with(id:, operation: hash_including("action" => "lookup_booking"))
                                                   .and_return(pending)
      original = incoming("木曜3時から17時で予約してください")
      answer = incoming("1番でお願いします", message_ts: followup)
      expect(slack).to receive(:replies).with(**reply_request(oldest: reply_ts, inclusive: true))
                                        .and_return(page([original]), page([original, answer]))
      expect(api).to receive(:advance_conversation).with(
        id:, operation: hash_including("action" => "supersede_reply", "in_reply_to" => root, "message_id" => reply_ts,
                                       "reply_kind" => "clarification")
      ).and_return(reopened)
      expect(slack).to receive(:post_message).with(channel:, thread_ts: root, block_id: anything,
                                                   text: SlackSchedulingReply.clarification)
                                             .and_return("1796126401.100000")
      expect(api).to receive(:advance_conversation).with(
        id:, operation: hash_including("action" => "receive_reply", "in_reply_to" => root, "message_id" => followup,
                                       "selected_position" => 1)
      ).and_return(reopened.merge("status" => "confirmed", "reply" => { "message_id" => followup }))

      expect(tick(tick(waiting_state))).to include("last_reply_ts" => followup)
    end

    it "二度の429の後でも取得済みの末尾より後の辞退を確認してから判断する" do
      reply = { "message_id" => reply_ts, "selected_position" => 1, "in_reply_to" => root }
      pending = waiting.merge("status" => "booking_pending", "version" => 5, "booking" => { "status" => "no_record" },
                              "reply" => reply)
      expect(api).to receive(:get_conversation).with(id:).exactly(3).times.and_return(pending)
      expect(api).to receive(:advance_conversation).with(id:, operation: hash_including("action" => "lookup_booking"))
                                                   .exactly(3).times.and_return(pending)
      first = reply_request(oldest: reply_ts, inclusive: true)
      next_page = first.merge(cursor: "page2")
      limited = SlackSchedulingClient::RateLimited.new("60")
      original = incoming("1番でお願いします")
      expect(slack).to receive(:replies).with(**first).and_return(page([original], cursor: "page2"))
      expect(slack).to receive(:replies).with(**next_page).ordered.and_raise(limited)
      expect { tick(waiting_state) }.to raise_error(SlackSchedulingClient::RateLimited)

      bot = incoming("照会中", message_ts: followup, user: "UBOT1", bot_id: "BAPP1")
      expect(slack).to receive(:replies).with(**next_page).ordered.and_return(page([bot]))
      decline_ts = "1796126403.000001"
      decline = incoming("今回は辞退します", message_ts: decline_ts)
      tail = reply_request(oldest: followup)
      expect(slack).to receive(:replies).with(**tail).ordered.and_return(page([]))
      expect(slack).to receive(:replies).with(**first, latest: reply_ts).ordered.and_raise(limited)
      expect { tick(saved.last) }.to raise_error(SlackSchedulingClient::RateLimited)

      expect(slack).to receive(:replies).with(**tail).ordered.and_return(page([decline]))
      expect(slack).to receive(:replies).with(**first, latest: reply_ts).ordered.and_return(page([original]))
      exact_decline = reply_request(oldest: decline_ts, latest: decline_ts, inclusive: true)
      expect(slack).to receive(:replies).with(**exact_decline).ordered.and_return(page([decline]))
      expect(api).to receive(:advance_conversation).with(
        id:, operation: hash_including("action" => "supersede_reply", "message_id" => decline_ts,
                                       "reply_kind" => "declined")
      ).and_return(pending.merge("status" => "closed", "reply" => { "message_id" => decline_ts }))
      expect(tick(saved.last)).to include("last_reply_ts" => decline_ts, "message_scan" => nil)
    end

    it "未試行照会から履歴を再開するとき、429中に編集された元の合意を再読して聞き返す" do
      selection = { "message_id" => reply_ts, "selected_position" => 1 }
      pending = waiting.merge("status" => "booking_pending", "version" => 5, "booking" => { "status" => "no_record" },
                              "reply" => selection)
      expect(api).to receive(:get_conversation).with(id:).twice.and_return(pending)
      expect(api).to receive(:advance_conversation).with(id:, operation: hash_including("action" => "lookup_booking"))
                                                   .twice.and_return(pending)
      first = reply_request(oldest: reply_ts, inclusive: true)
      next_page = first.merge(cursor: "page2")
      original = incoming("1番でお願いします")
      edited = incoming("やはり待ってください", edited: { "ts" => followup, "user" => peer })
      expect(slack).to receive(:replies).with(**first).and_return(page([original], cursor: "page2"))
      expect(slack).to receive(:replies).with(**next_page).and_raise(SlackSchedulingClient::RateLimited.new("1"))
      expect { tick(waiting_state) }.to raise_error(SlackSchedulingClient::RateLimited)

      checkpoint = saved.last
      expect(slack).to receive(:replies).with(**next_page).and_return(page([]))
      expect(slack).to receive(:replies).with(**reply_request(oldest: reply_ts)).and_return(page([]))
      expect(slack).to receive(:replies).with(**first, latest: reply_ts).and_return(page([edited]))
      changed = { "message_id" => reply_ts, "reply_kind" => "clarification" }
      expect(api).to receive(:advance_conversation).with(
        id:, operation: hash_including("action" => "supersede_reply", "message_id" => reply_ts,
                                       "reply_kind" => "clarification")
      ).and_return(waiting.merge("version" => 6, "reply" => changed))
      expect(slack).to receive(:post_message).with(channel:, thread_ts: root, block_id: anything,
                                                   text: SlackSchedulingReply.clarification)
                                             .and_return("1796126403.000001")

      expect(tick(checkpoint)).to include("last_reply_ts" => reply_ts, "message_scan" => nil,
                                          "reply_observations" => { reply_ts => followup })
    end

    it "履歴の再開後に元の合意を照合できなければ、手動再開でも予約しない" do
      selection = { "message_id" => reply_ts, "selected_position" => 1 }
      pending = waiting.merge("status" => "booking_pending", "version" => 5, "booking" => { "status" => "no_record" },
                              "reply" => selection)
      expect(api).to receive(:get_conversation).with(id:).exactly(3).times.and_return(pending)
      expect(api).to receive(:advance_conversation).with(id:, operation: hash_including("action" => "lookup_booking"))
                                                   .exactly(3).times.and_return(pending)
      first = reply_request(oldest: reply_ts, inclusive: true)
      next_page = first.merge(cursor: "page2")
      original = page([incoming("1番でお願いします")], cursor: "page2")
      other_author = page([incoming("1番でお願いします", user: "UOTHER")])
      expect(slack).to receive(:replies).with(**first).twice.and_return(original, page([]))
      expect(slack).to receive(:replies).with(**next_page).and_raise(SlackSchedulingClient::RateLimited.new("1"))
      expect { tick(waiting_state) }.to raise_error(SlackSchedulingClient::RateLimited)

      expect(slack).to receive(:replies).with(**next_page).and_return(page([]))
      expect(slack).to receive(:replies).with(**reply_request(oldest: reply_ts)).and_return(page([]))
      expect(slack).to receive(:replies).with(**first, latest: reply_ts).and_return(other_author)
      held = tick(saved.last)
      reason = { "status" => "needs_attention", "notice" => "booking_reply_unverified", "message_scan" => nil }
      expect(held).to include(reason)
      expect(tick(held.merge("status" => "active"))).to include(reason)
    end

    it "元の期間をサーバーに保存していない案件は期間内に見える時間帯指定も保留する" do
      expect(api).to receive(:get_conversation).with(id:).and_return(waiting.except("start_date", "end_date"))
      expect(slack).to receive(:replies).with(**reply_request)
                                        .and_return(page([incoming("木曜午後の空いているところでお願いします")]))

      expect(tick(waiting_state)).to include("status" => "needs_attention",
                                             "notice" => "owner_approval_period_unavailable")
    end

    it "予約の委任を無効にしている場合は理由を表示し、委任後に同じ返信を処理できる" do
      expect(api).to receive(:get_conversation).with(id:).twice.and_return(waiting)
      expect(slack).to receive(:replies).with(**reply_request).twice
                                        .and_return(page([incoming("1番でお願いします")]))
      operation = hash_including("action" => "receive_reply", "message_id" => reply_ts, "selected_position" => 1)
      denied = SchedulingAvailabilityClient::ConversationHTTPError.new("409", code: "booking_not_delegated")
      expect(api).to receive(:advance_conversation).with(id:, operation:).ordered.and_raise(denied)
      allowed = waiting.merge("status" => "booking_pending", "version" => 5, "reply" => { "message_id" => reply_ts })
      expect(api).to receive(:advance_conversation).with(id:, operation:).ordered.and_return(allowed)

      held = tick(waiting_state)
      expect(held).to include("status" => "needs_attention", "notice" => "booking_not_delegated")
      expect(tick(held.merge("status" => "active"))).to include("last_reply_ts" => reply_ts, "notice" => nil)
    end

    it "期間をサーバーに保存していない案件でも試行済みの予約を照会し、同じスレッドに確定を投稿する" do
      legacy = waiting.except("start_date", "end_date")
      pending = legacy.merge("status" => "booking_pending", "version" => 4, "booking" => { "status" => "unknown" })
      confirmed = legacy.merge("status" => "confirmed", "version" => 5,
                               "booking" => slots.first.merge("status" => "confirmed"))
      expect(api).to receive(:get_conversation).with(id:).twice.and_return(pending, confirmed)
      expect(api).to receive(:advance_conversation).with(id:, operation: hash_including("action" => "lookup_booking"))
                                                   .and_return(confirmed)
      expect(api).to receive(:advance_conversation).with(id:,
                                                         operation: hash_including("action" => "begin_send")) do |args|
        key = args.fetch(:operation).fetch("operation_id")
        confirmed.merge("status" => "confirmation_sending", "version" => 6, "send_operation_id" => key,
                        "applied" => true)
      end
      expect(slack).to receive(:post_message).with(channel:, text: a_string_including("確定しました"), thread_ts: root,
                                                   block_id: anything).and_return(followup)
      expect(api).to receive(:advance_conversation).with(
        id:, operation: hash_including("action" => "record_sent", "thread_id" => root, "message_id" => followup)
      ).and_return(confirmed.merge("status" => "completed", "confirmation_message_id" => followup, "applied" => true))

      expect(tick(tick(waiting_state))).to include("status" => "completed", "delivery" => nil)
    end
  end
end
