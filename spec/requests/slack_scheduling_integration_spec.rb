# frozen_string_literal: true

require_relative "../support/scheduling_mcp_integration_context"
require_relative "../../lib/slack_scheduling_worker"

RSpec.describe "Slack の DM と日程調整 API" do
  include_context "日程調整 MCP の stdio 結合"

  let(:friday) { Time.iso8601("2026-12-04T09:00:00+09:00") }
  let(:monday) { Time.iso8601("2026-12-07T09:00:00+09:00") }
  let(:outbox) { [] }
  let(:incoming) { [] }
  let(:root_ts) { "#{friday.to_i}.000001" }
  let(:events_url) { "https://www.googleapis.com/calendar/v3/calendars/primary/events" }

  before do
    allow(Time).to receive(:now).and_return(friday)
    TokenStore.save("access_token" => "integration-access", "expires_at" => (monday + 3600).to_i,
                    "admin_email" => "owner@example.test")
    stub_request(:get, events_url).with(query: hash_including("singleEvents" => "true"))
                                  .to_return(json_result(items: []))
    stub_request(:post, "https://slack.com/api/auth.test")
      .to_return(json_result(ok: true, team_id: "T123", user_id: "UBOT", bot_id: "BBOT"))
    stub_request(:post, "https://slack.com/api/conversations.open")
      .with(body: { users: "UPEER" }.to_json).to_return(json_result(ok: true, channel: { id: "D123" }))
    stub_request(:post, "https://slack.com/api/chat.postMessage").to_return do |request|
      message = save_slack_post(request)
      json_result(ok: true, channel: "D123", ts: message.fetch("ts"), message:)
    end
    stub_request(:get, "https://slack.com/api/conversations.replies")
      .with(query: hash_including("channel" => "D123", "ts" => root_ts))
      .to_return { json_result(ok: true, messages: outbox + incoming, has_more: false) }
    local_app = app
    stub_request(:any, %r{\Ahttp://127\.0\.0\.1:3000/api/}).to_rack(lambda do |env|
      local_app.call(env.merge("REMOTE_ADDR" => "127.0.0.1"))
    end)
  end

  it "所有者が設定した期限に同じスレッドへ一度だけフォローし、元の候補番号で予約する" do
    insert = accept_booking
    stub_reply_pages
    with_offered_case do |worker, api, id, restart|
      worker.once
      waiting = worker.waiting_cases.fetch("cases").fetch(0)
      expect(waiting).to include("id" => id, "title" => "設計相談", "peer" => "UPEER", "waiting_kind" => "initial_offer",
                                 "followup_status" => "unset")
      deadline = friday + 60
      updated = worker.set_followup(id:, version: waiting.fetch("version"), followup_at: deadline.iso8601)
      expect(updated).to include("followup_status" => "scheduled")
      offer = api.get_conversation(id:).fetch("offer")

      allow(Time).to receive(:now).and_return(deadline)
      worker = restart.call
      worker.once
      worker.once
      expect(outbox.size).to eq(2)
      expect(outbox.last).to include("thread_ts" => root_ts, "text" => SlackSchedulingFollowup::FOLLOWUP_TEXT)
      sent = worker.waiting_cases.fetch("cases").fetch(0)
      expect(sent).to include("followup_status" => "sent", "waiting_since" => waiting.fetch("waiting_since"))
      expect(api.get_conversation(id:).fetch("offer")).to eq(offer)

      allow(Time).to receive(:now).and_return(deadline + 60)
      confirm_third_option(worker, api, id)
      expect_single_confirmation(insert, post_count: 3)
      expect(worker.waiting_cases).to eq("cases" => [], "incomplete" => false)
    end
  end

  it "最初の候補の記録応答が途切れても、履歴確認前の期限変更を復旧後に保つ" do
    stub_reply_pages
    lost = lose_record_sent_response
    initial_deadline = friday + 60
    with_offered_case(followup_at: initial_deadline.iso8601) do |worker, api, id, restart|
      expect(lost).to have_been_requested.once
      expect(api.get_conversation(id:)).to include("status" => "awaiting_reply", "thread_id" => root_ts)
      expect(worker.waiting_cases).to eq("cases" => [], "incomplete" => true)
      detail = worker.followup_detail(id:)
      expect(detail).to include("waiting_kind" => "initial_offer", "incomplete" => true,
                                "followup_at" => initial_deadline.utc.iso8601)
      expect(detail).not_to have_key("checked_at")

      version = detail.fetch("version")
      deadline = friday + 180
      changed = worker.set_followup(id:, version:, followup_at: deadline.iso8601)
      expect(changed.fetch("version")).not_to eq(version)
      restarted = restart.call
      restarted.once
      expect(restarted.followup_detail(id:)).to eq(changed)
      expect(restarted.waiting_cases).to eq("cases" => [], "incomplete" => true)
      expect(lost).to have_been_requested.once

      allow(Time).to receive(:now).and_return(initial_deadline)
      restarted.once
      expect(outbox.size).to eq(1)
      expect(restarted.set_followup(id:, version:, followup_at: deadline.iso8601)).to eq(changed)
      expect(restarted.followup_detail(id:)).to include("version" => changed.fetch("version"))
      expect(restarted.waiting_cases.fetch("cases").size).to eq(1)

      allow(Time).to receive(:now).and_return(deadline)
      restarted.once
      restarted.once
      expect(outbox.size).to eq(2)
      expect(outbox.last).to include("thread_ts" => root_ts, "text" => SlackSchedulingFollowup::FOLLOWUP_TEXT)
    end
  end

  it "再提案の記録応答が途切れても、新しい版で期限を設定・解除できる" do
    stub_reply_pages
    with_offered_case do |worker, api, id, restart|
      worker.once
      old = set_observed_followup(worker, id, friday + 60)
      allow(Time).to receive(:now).and_return(friday + 30)
      incoming << reply("木曜午後は空いていますか？", "000011")
      progress(worker, id) { api.get_conversation(id:)["status"] == "needs_offer" }
      lost = lose_record_sent_response(initial: false)
      allow(Time).to receive(:now).and_return(friday + 31)
      progress(worker, id) { outbox.size == 2 && api.get_conversation(id:)["status"] == "awaiting_reply" }
      expect(lost).to have_been_requested.once

      detail = worker.followup_detail(id:)
      expect(detail).to include("waiting_kind" => "counteroffer", "incomplete" => true, "followup_at" => nil)
      expect(detail.fetch("version")).not_to eq(old.fetch("version"))
      expect(worker.waiting_cases).to eq("cases" => [], "incomplete" => true)
      expect do
        worker.set_followup(id:, version: old.fetch("version"), followup_at: nil)
      end.to raise_error(SlackSchedulingWorker::FollowupConflict)

      updated = set_observed_followup(worker, id, friday + 90)
      version = updated.fetch("version")
      cleared = worker.set_followup(id:, version:, followup_at: nil)
      restarted = restart.call
      restarted.once
      expect(restarted.set_followup(id:, version:, followup_at: nil)).to eq(cleared)
      expect(restarted.followup_detail(id:)).to include("version" => cleared.fetch("version"), "followup_at" => nil)
      allow(Time).to receive(:now).and_return(friday + 91)
      restarted.once
      expect(outbox.size).to eq(2)
    end
  end

  {
    "Slack の投稿応答" => :response,
    "Slack の履歴にある操作 ID" => :history
  }.each do |source, confirmation|
    it "#{source}で聞き返しを確定した直後に停止しても、同じ版で期限を管理できる" do
      stub_reply_pages
      with_offered_case do |worker, _, id, restart|
        previous = worker.followup_detail(id:).fetch("version")
        allow(Time).to receive(:now).and_return(monday)
        incoming << reply("どちらにするか迷っています。", "000001")
        worker = recover_clarification_via_history(worker, restart) if confirmation == :history
        expect(stop_after_clarification_checkpoint(worker)).to be true
        expect(outbox.size).to eq(2)

        worker = restart.call
        detail = worker.followup_detail(id:)
        expect(detail).to include("waiting_kind" => "clarification", "incomplete" => true)
        expect(detail).not_to have_key("checked_at")
        version = detail.fetch("version")
        expect(version).not_to eq(previous)
        expect(worker.waiting_cases).to eq("cases" => [], "incomplete" => true)
        deadline = monday + 60
        changed = worker.set_followup(id:, version:, followup_at: deadline.iso8601)

        worker.once
        expect(worker.followup_detail(id:)).to include(
          "version" => changed.fetch("version"), "followup_at" => deadline.utc.iso8601
        )
        allow(Time).to receive(:now).and_return(deadline + 1)
        expect(worker.set_followup(id:, version:, followup_at: deadline.iso8601)).to eq(changed)
        worker.once
        worker.once
        expect(outbox.size).to eq(3)
        expect(outbox.last).to include("thread_ts" => root_ts, "text" => SlackSchedulingFollowup::FOLLOWUP_TEXT)
      end
    end
  end

  it "旧形式の案件は、最初の返信履歴取得が429で失敗しても確認が終わるまで期限を受け付けない" do
    stub_reply_pages
    with_offered_case do |worker, _, id, restart, directory|
      rewrite_legacy_case(directory, id)
      expect_unchecked_legacy_wait(worker, id)
      expect_legacy_wait_after_history(restart, id, "initial_offer")
    end
  end

  { "offer" => "initial_offer", "clarification" => "clarification" }.each do |delivery_kind, waiting_kind|
    %w[sent posting].each do |stage|
      it "旧形式の#{delivery_kind}の#{stage}を復旧しても、返信履歴の初回確認までは期限を受け付けない" do
        stub_reply_pages
        stub_request(:get, "https://slack.com/api/conversations.history")
          .with(query: hash_including("channel" => "D123"))
          .to_return { json_result(ok: true, messages: outbox, has_more: false) }
        with_offered_case do |worker, api, id, restart, directory|
          if delivery_kind == "clarification"
            allow(Time).to receive(:now).and_return(monday)
            incoming << reply("どちらにするか迷っています。", "000001")
            worker.once
            expect(outbox.size).to eq(2)
          end
          record = api.get_conversation(id:)
          rewrite_legacy_case(directory, id) do |saved|
            restore_legacy_delivery(saved, record, delivery_kind, stage)
          end

          worker = restart.call
          expect_unchecked_legacy_wait(worker, id)
          expect(worker.once.fetch("cases").first).to include("status" => "active")
          expect_unchecked_legacy_wait(worker, id)
          expect_legacy_wait_after_history(restart, id, waiting_kind)
          expect(outbox.size).to eq(delivery_kind == "offer" ? 1 : 2)
        end
      end
    end
  end

  it "Slack 認証が復旧しても、履歴を再確認するまでは確認済み日時と未確認の表示を保持する" do
    stub_reply_pages
    with_offered_case do |worker, _, id, restart|
      worker.once
      initial_check = worker.followup_detail(id:).fetch("checked_at")
      allow(Time).to receive(:now).and_return(friday + 30)
      denied = stub_request(:post, "https://slack.com/api/auth.test").to_return(
        json_result(ok: false, error: "invalid_auth")
      )
      expect(worker.once.fetch("cases")).to include(
        "id" => id, "status" => "needs_attention", "notice" => "slack_access_denied"
      )
      expect { worker.followup_detail(id:) }.to raise_error(SlackSchedulingClient::AccessDenied)
      remove_request_stub(denied)

      worker = restart.call
      expect(worker.followup_detail(id:)).to include("checked_at" => initial_check, "incomplete" => true)
      list = worker.waiting_cases
      expect(list.fetch("incomplete")).to be true
      expect(list.fetch("cases").first).to include("checked_at" => initial_check)

      worker.resume(id:)
      expect(worker.followup_detail(id:)).to include("checked_at" => (friday + 30).utc.iso8601)
      expect(worker.followup_detail(id:)).not_to have_key("incomplete")
      expect(worker.waiting_cases).to include("incomplete" => false)
    end
  end

  it "前回のフォローの照合だけが繰り返し429になっても、再提案に指定した新しい期限で送る" do
    checks = Hash.new(0)
    recovery_times = [friday + 61, friday + 122]
    stub_reply_pages do |query|
      if recovery_times.include?(Time.now) && query["oldest"] == root_ts
        checks[Time.now] += 1
        slack_rate_limit if checks[Time.now] == 2
      end
    end
    lost_response = stub_request(:post, "https://slack.com/api/chat.postMessage")
                    .with { |request| JSON.parse(request.body)["text"] == SlackSchedulingFollowup::FOLLOWUP_TEXT }
                    .to_return do |request|
                      save_slack_post(request)
                      raise Timeout::Error
                    end

    with_offered_case do |worker, api, id, restart|
      worker.once
      set_observed_followup(worker, id, friday + 60)
      allow(Time).to receive(:now).and_return(friday + 60)
      worker.once
      expect(lost_response).to have_been_requested.once
      remove_request_stub(lost_response)

      recovery_times.each do |time|
        allow(Time).to receive(:now).and_return(time)
        worker = restart.call
        expect(worker.once).to include("retry_after" => 60)
      end
      expect(worker.followup_detail(id:)).to include("followup_status" => "unconfirmed")

      allow(Time).to receive(:now).and_return(friday + 183)
      worker.once
      expect(outbox.size).to eq(2)
      incoming << reply("木曜午後は空いていますか？", "000011")
      progress(worker, id) { api.get_conversation(id:)["status"] == "needs_offer" }
      allow(Time).to receive(:now).and_return(friday + 184)
      progress(worker, id) { outbox.size == 3 && api.get_conversation(id:)["status"] == "awaiting_reply" }
      worker.once
      expect(worker.followup_detail(id:)).to include("waiting_kind" => "counteroffer", "followup_status" => "unset")
      set_observed_followup(worker, id, friday + 243)

      allow(Time).to receive(:now).and_return(friday + 243)
      restart.call.once
      expect(outbox.size).to eq(4)
      expect(outbox.last).to include("thread_ts" => root_ts, "text" => SlackSchedulingFollowup::FOLLOWUP_TEXT)
      expect(worker.followup_detail(id:)).to include("followup_status" => "sent")
    end
  end

  it "二度の聞き返し後も最初の元投稿の編集を確認し、矛盾を解消した新しい番号で確定する" do
    insert = accept_booking
    cursors = []
    stub_reply_pages do |query|
      cursors << query["cursor"] if Time.now == monday + 183
      nil
    end
    with_offered_case do |worker, api, id, restart|
      allow(Time).to receive(:now).and_return(monday)
      first = reply("日程を確認します。", "000011")
      incoming.push(first, reply("少々お待ちください。", "000012"))
      progress(worker, id) { outbox.size == 2 }
      expect(outbox.last.fetch("text")).to include("1通にまとめて")

      allow(Time).to receive(:now).and_return(monday + 61)
      append_bot_replies
      latest = reply("まだ迷っています。", "000021")
      incoming << latest
      progress(worker, id) { outbox.size == 3 }
      expect(outbox.last.fetch("text")).to eq(SlackSchedulingReply.clarification)

      allow(Time).to receive(:now).and_return(monday + 122)
      incoming << reply("2番でお願いします", "000011")
      edit_reply(first, "今回は辞退します。", at: "#{(monday + 122).to_i}.000012")
      worker = restart.call
      progress(worker, id) { outbox.size == 4 }
      expect(api.get_conversation(id:)).to include("status" => "awaiting_reply")
      expect(outbox.last.fetch("text")).to include("1通にまとめて")
      expect(insert).not_to have_been_requested

      allow(Time).to receive(:now).and_return(monday + 183)
      confirm_third_option(restart.call, api, id)
      expect_single_confirmation(insert, post_count: 5)
      expect(cursors).to include("page-#{SlackSchedulingClient::PAGE_SIZE}")
    end
  end

  it "再提案には前の聞き返し元の編集を引き継がず、再提案への新しい番号で確定する" do
    insert = accept_booking
    stub_reply_pages
    with_offered_case do |worker, api, id, restart|
      allow(Time).to receive(:now).and_return(monday)
      original = reply("どちらにするか迷っています。", "000011")
      incoming << original
      progress(worker, id) { outbox.size == 2 }

      allow(Time).to receive(:now).and_return(monday + 61)
      incoming << reply("木曜午後は空いていますか？", "000011")
      progress(worker, id) { outbox.size == 3 && api.get_conversation(id:)["status"] == "awaiting_reply" }
      new_offer = api.get_conversation(id:).fetch("offer")
      expect(outbox.last.fetch("text")).to include("4.")

      allow(Time).to receive(:now).and_return(monday + 122)
      incoming << reply("4番でお願いします", "000011")
      edit_reply(original, "やはり待ってください。", at: "#{(monday + 122).to_i}.000012")
      worker = restart.call
      progress(worker, id) { worker.status(id:).fetch("status") == "completed" }
      expect(api.get_conversation(id:).fetch("booking")).to include(new_offer.fetch("slots").first)
      expect_single_confirmation(insert, post_count: 4)
    end
  end

  it "金曜の候補を再起動後にも使い、月曜の勤務時間の問い合わせと選び直しから予約と確定DMを1件ずつ作る" do
    insert = accept_booking
    with_offered_case do |_worker, api, id, restart|
      expect(outbox.first).not_to have_key("thread_ts")

      allow(Time).to receive(:now).and_return(monday)
      worker = restart.call
      incoming << reply("木曜午後は空いていますか？", "000001")
      progress(worker, id) { outbox.size == 2 && api.get_conversation(id:)["status"] == "awaiting_reply" }
      expect(outbox.last.fetch("thread_ts")).to eq(root_ts)
      expect(insert).not_to have_been_requested

      allow(Time).to receive(:now).and_return(monday + 60)
      incoming << reply("4番でお願いします", "000009")
      progress(worker, id) { api.get_conversation(id:)["status"] == "completed" }
      worker.once
      expect(worker.status(id:)).to include("status" => "completed")
      snapshot = api.get_conversation(id:)
      expect(snapshot.dig("booking", "starts_at")).to eq(snapshot.dig("offer", "slots", 0, "starts_at"))
      expect(Time.iso8601(snapshot.dig("booking", "starts_at")).getlocal("+09:00").hour).to be >= 12
      expect(outbox.size).to eq(3)
      expect(outbox.last.fetch("thread_ts")).to eq(root_ts)
      expect(insert).to have_been_requested.once
    end
  end

  it "問い合わせ後、再提案を送るまでに届いた辞退を再起動後に反映する" do
    insert = accept_booking
    with_offered_case do |worker, api, id, restart|
      allow(Time).to receive(:now).and_return(monday)
      incoming << reply("木曜午後は空いていますか？", "000001")
      progress(worker, id) { api.get_conversation(id:)["status"] == "needs_offer" }
      incoming << reply("今回は辞退します", "000002")
      allow(Time).to receive(:now).and_return(monday + 60)
      worker = restart.call
      progress(worker, id) { worker.status(id:)["status"] == "closed" }
      expect(api.get_conversation(id:)["close_reason"]).to eq("declined")
      expect(outbox.size).to eq(1)
      expect(insert).not_to have_been_requested
    end
  end

  it "回数制限で未送信の再提案は、再送を待つ間に届いた辞退で取り下げる" do
    insert = accept_booking
    with_offered_case do |worker, api, id, restart|
      allow(Time).to receive(:now).and_return(monday)
      incoming << reply("木曜午後は空いていますか？", "000001")
      refused = stub_post_rate_limit
      progress(worker, id) { api.get_conversation(id:)["status"] == "offer_sending" }
      expect(refused).to have_been_requested.once
      remove_request_stub(refused)
      allow(Time).to receive(:now).and_return(monday + 61)
      incoming << reply("今回は辞退します", "000002")
      worker = restart.call
      progress(worker, id) { worker.status(id:)["status"] == "closed" }
      expect(api.get_conversation(id:)["close_reason"]).to eq("declined")
      expect(outbox.size).to eq(1)
      expect(insert).not_to have_been_requested
    end
  end

  it "番号への同意と編集済みの追伸が同時に届いたときは、双方を読み直して聞き返す" do
    insert = accept_booking
    with_offered_case do |worker, api, id|
      allow(Time).to receive(:now).and_return(monday)
      incoming << reply("2番でお願いします", "000001")
      edit = { "user" => "UPEER", "ts" => "#{monday.to_i}.000003" }
      incoming << reply("やはり待ってください", "000002").merge("edited" => edit)
      allow(Time).to receive(:now).and_return(monday + 60)
      progress(worker, id) { outbox.size == 2 }
      expect(api.get_conversation(id:)["status"]).to eq("awaiting_reply")
      expect(outbox.last.fetch("text")).to include("このスレッド")
      expect(insert).not_to have_been_requested
    end
  end

  it "3通の返信を聞き返した後は古い番号で予約せず、番号投稿が後で編集されても読み取る" do
    insert = accept_booking
    stub_reply_pages
    with_offered_case do |worker, api, id, restart|
      allow(Time).to receive(:now).and_return(monday)
      first = reply("日程を確認します。", "000011")
      second = reply("少々お待ちください。", "000012")
      incoming.push(first, second)
      progress(worker, id) { outbox.size == 2 }

      allow(Time).to receive(:now).and_return(monday + 61)
      numbered = reply("2番でお願いします", "000011")
      incoming << numbered
      edit_reply(first, "今回は辞退します。", at: "#{(monday + 61).to_i}.000012")
      edit_reply(second, "別の日なら都合がつきます。", at: "#{(monday + 61).to_i}.000013")
      allow(Time).to receive(:now).and_return(monday + 65)
      progress(restart.call, id) { outbox.size == 3 }
      expect(outbox.last.fetch("text")).to include("1通にまとめて")

      allow(Time).to receive(:now).and_return(monday + 126)
      worker = restart.call
      3.times { worker.once }
      expect(api.get_conversation(id:)).to include("status" => "awaiting_reply")
      expect(outbox.size).to eq(3)
      expect(insert).not_to have_been_requested

      edit_reply(numbered, "やはり待ってください。", at: "#{(monday + 126).to_i}.000011")
      allow(Time).to receive(:now).and_return(monday + 187)
      progress(restart.call, id) { outbox.size == 4 }
      expect(outbox.last).to include("thread_ts" => root_ts, "text" => a_string_including("このスレッド"))
      expect(api.get_conversation(id:)).to include("status" => "awaiting_reply")
      expect(insert).not_to have_been_requested
    end
  end

  it "聞き返した返信が辞退へ編集された場合は、次の番号回答だけで予約しない" do
    insert = accept_booking
    stub_reply_pages
    with_offered_case do |worker, api, id, restart|
      allow(Time).to receive(:now).and_return(monday)
      incoming << reply("どちらにするか迷っています", "000001")
      progress(worker, id) { outbox.size == 2 }

      allow(Time).to receive(:now).and_return(monday + 60)
      incoming << reply("2番でお願いします", "000001")
      edit_reply(incoming.first, "今回は辞退します。", at: "#{(monday + 60).to_i}.000002")
      progress(restart.call, id) { outbox.size == 3 }
      expect(api.get_conversation(id:).fetch("status")).to eq("awaiting_reply")
      expect(outbox.last.fetch("text")).to include("このスレッド")
      expect(insert).not_to have_been_requested
    end
  end

  it "後続ページを読む間に編集された合意で予約せず、同じスレッドで聞き返す" do
    insert = accept_booking
    edited = false
    stub_reply_pages do |query|
      if query["cursor"] && !edited
        edit_reply(incoming.first, "今回は辞退します。", at: "#{monday.to_i}.000020")
        edited = true
      end
      nil
    end
    with_offered_case do |worker, api, id|
      allow(Time).to receive(:now).and_return(monday)
      incoming << reply("2番でお願いします", "000001")
      append_bot_replies

      progress(worker, id) { outbox.size == 2 }
      expect(edited).to be(true)
      expect(api.get_conversation(id:).fetch("status")).to eq("awaiting_reply")
      expect(outbox.last.fetch("text")).to include("このスレッド")
      expect(insert).not_to have_been_requested
    end
  end

  it "ページ取得の429中に本人が訂正した辞退で案件を終了しない" do
    insert = accept_booking
    stub_reply_pages do |query|
      slack_rate_limit if query["cursor"] && Time.now == monday
    end
    with_offered_case do |worker, api, id, restart|
      allow(Time).to receive(:now).and_return(monday)
      incoming << reply("今回は辞退します。", "000001")
      append_bot_replies
      expect(worker.once).to include("retry_after" => 60)

      allow(Time).to receive(:now).and_return(monday + 61)
      edit_reply(incoming.first, "間違いです。", at: "#{(monday + 60).to_i}.000001")
      progress(restart.call, id) { outbox.size == 2 || api.get_conversation(id:).fetch("status") == "closed" }
      expect(api.get_conversation(id:).fetch("status")).to eq("awaiting_reply")
      expect(outbox.last.fetch("text")).to include("このスレッド")
      expect(insert).not_to have_been_requested
    end
  end

  {
    "末尾の2ページ目が429になった後、保存カーソルにない辞退で未試行の予約を中止する" => :rate_limited,
    "末尾の1ページ目を保存して停止した後、保存カーソルにない辞退で未試行の予約を中止する" => :stopped
  }.each do |description, interruption|
    it description do
      insert = accept_booking
      snapshots = {}
      resumed = []
      stub_reply_pages do |query|
        # 一度発行されたカーソルの続きには、待機中の新着投稿を含めない。
        if snapshots.key?(query)
          resumed << query
          reply_page(query, messages: snapshots.fetch(query))
        elsif query["cursor"] && [monday, monday + 61].include?(Time.now)
          snapshots[query] = reply_messages(query)
          throw :poll_stopped if Time.now == monday + 61 && interruption == :stopped

          slack_rate_limit
        end
      end
      with_offered_case do |worker, api, id, restart|
        allow(Time).to receive(:now).and_return(monday)
        save_numbered_agreement(api, id)
        append_bot_replies
        expect(worker.once).to include("retry_after" => 60)

        allow(Time).to receive(:now).and_return(monday + 50)
        append_bot_replies
        incoming << reply("追加の通知", "000020").merge("user" => "UBOT", "bot_id" => "BBOT")
        allow(Time).to receive(:now).and_return(monday + 61)
        if interruption == :stopped
          expect { restart.call.once }.to throw_symbol(:poll_stopped)
        else
          expect(restart.call.once).to include("retry_after" => 60)
        end
        expect(api.get_conversation(id:).dig("booking", "status")).to eq("no_record")
        allow(Time).to receive(:now).and_return(monday + 90)
        incoming << reply("今回は辞退します。", "000001")

        allow(Time).to receive(:now).and_return(monday + 122)
        worker = restart.call
        progress(worker, id) { %w[closed completed].include?(worker.status(id:).fetch("status")) }
        expect(resumed.size).to eq(2)
        expect(api.get_conversation(id:)).to include("status" => "closed", "close_reason" => "declined")
        expect(outbox.size).to eq(1)
        expect(insert).not_to have_been_requested
      end
    end
  end

  it "聞き返しが429で遅れた場合は、実際の送信後に選び直した番号の枠を予約する" do
    insert = accept_booking
    stub_reply_pages
    with_offered_case do |_worker, api, id, restart|
      allow(Time).to receive(:now).and_return(monday)
      pending = save_ambiguous_agreement(api, id)

      refused = stub_post_rate_limit
      allow(Time).to receive(:now).and_return(monday + 61)
      expect(restart.call.once).to include("retry_after" => 60)
      expect(refused).to have_been_requested.once
      expect(outbox.size).to eq(1)
      expect(api.get_conversation(id:).fetch("status")).to eq("awaiting_reply")

      allow(Time).to receive(:now).and_return(monday + 90)
      incoming << reply("2番でお願いします", "000001")
      remove_request_stub(refused)
      allow(Time).to receive(:now).and_return(monday + 122)
      progress(restart.call, id) { outbox.size == 2 }
      expect(outbox.last.fetch("text")).to include("このスレッド")

      allow(Time).to receive(:now).and_return(monday + 183)
      worker = restart.call
      3.times { worker.once }
      expect(api.get_conversation(id:)).to include("status" => "awaiting_reply")
      expect(outbox.size).to eq(2)
      expect(insert).not_to have_been_requested

      incoming << reply("3番でお願いします", "000001")
      progress(worker, id) { worker.status(id:).fetch("status") == "completed" }

      chosen_slot = pending.fetch("offer").fetch("slots").fetch(2)
      expect(api.get_conversation(id:).fetch("booking")).to include(chosen_slot)
      expect(insert).to have_been_requested.once
      expect(outbox.size).to eq(3)
      expect(outbox.last).to include("thread_ts" => root_ts, "text" => a_string_including("確定しました"))
    end
  end

  it "旧解釈の時間帯合意と曖昧な追伸を一緒に読み、元の合意を取り下げて番号回答を待つ" do
    insert = accept_booking
    stub_reply_pages
    with_offered_case do |_worker, api, id, restart|
      allow(Time).to receive(:now).and_return(monday)
      pending = save_ambiguous_agreement(api, id)
      original_id = pending.dig("reply", "message_id")
      expect(pending).to have_key("search_windows")

      allow(Time).to receive(:now).and_return(monday + 61)
      incoming << reply("どちらの日にするか迷っています。", "000011")
      progress(restart.call, id) { outbox.size == 2 }
      clarified = api.get_conversation(id:)
      expect(clarified).not_to have_key("search_windows")
      expect(clarified).to include("status" => "awaiting_reply", "reply" => hash_including(
        "message_id" => original_id, "reply_kind" => "clarification"
      ))
      expect(outbox.last).to include("thread_ts" => root_ts, "text" => a_string_including("1通にまとめて"))

      allow(Time).to receive(:now).and_return(monday + 122)
      worker = restart.call
      worker.once
      expect(api.get_conversation(id:)).to eq(clarified)
      expect(outbox.size).to eq(2)
      expect(insert).not_to have_been_requested

      incoming << reply("3番でお願いします", "000011")
      progress(worker, id) { worker.status(id:).fetch("status") == "completed" }
      expect(api.get_conversation(id:).fetch("booking")).to include(pending.dig("offer", "slots").fetch(2))
      expect(insert).to have_been_requested.once
      expect(outbox.size).to eq(3)
      expect(outbox.last).to include("thread_ts" => root_ts, "text" => a_string_including("確定しました"))
    end
  end

  [
    ["聞き返しの送信待ちに辞退の後で番号が届いた場合は、実送信後の回答を待つ", "2番でお願いします", true],
    ["送信前の辞退と番号を実送信後の番号と一緒に読んでも確定できる", "2番でお願いします", false],
    ["送信前の辞退と時間帯の委任を実送信後の番号と一緒に読んでも確定できる",
     "木曜午後の空いているところでお願いします", false]
  ].each do |description, early_agreement, poll_without_new_reply|
    it description do
      insert = accept_booking
      stub_reply_pages
      with_offered_case do |worker, api, id, restart|
        expect(delay_clarification(worker)).to include("retry_after" => 60)
        expect(outbox.size).to eq(1)
        allow(Time).to receive(:now).and_return(monday + 30)
        incoming.push(reply("今回は辞退します。", "000011"), reply(early_agreement, "000012"))
        allow(Time).to receive(:now).and_return(monday + 61)
        progress(restart.call, id) { outbox.size == 2 }
        expect(outbox.last.fetch("text")).to eq(SlackSchedulingReply.clarification)
        expect(insert).not_to have_been_requested

        allow(Time).to receive(:now).and_return(monday + 122)
        worker = restart.call
        if poll_without_new_reply
          3.times { worker.once }
          expect(api.get_conversation(id:)).to include("status" => "awaiting_reply")
          expect(outbox.size).to eq(2)
          expect(insert).not_to have_been_requested
        end
        confirm_third_option(worker, api, id)
        expect_single_confirmation(insert, post_count: 3)
      end
    end
  end

  {
    "聞き返しの送信を429で待つ間に届いた辞退を反映する" => [],
    "聞き返しの送信待ちに番号の後で辞退が届くと案件を終了する" => ["2番でお願いします"]
  }.each do |description, earlier_replies|
    it description do
      insert = accept_booking
      stub_reply_pages
      with_offered_case do |worker, api, id, restart|
        expect(delay_clarification(worker)).to include("retry_after" => 60)
        expect(outbox.size).to eq(1)
        allow(Time).to receive(:now).and_return(monday + 30)
        earlier_replies.each { |text| incoming << reply(text, "000011") }
        incoming << reply("今回は辞退します。", "000012")
        allow(Time).to receive(:now).and_return(monday + 61)
        worker = restart.call
        progress(worker, id) { worker.status(id:).fetch("status") == "closed" }
        expect(api.get_conversation(id:)).to include("status" => "closed", "close_reason" => "declined")
        expect(outbox).not_to include(hash_including("text" => a_string_including("確定しました")))
        expect(insert).not_to have_been_requested
      end
    end
  end

  it "送信前の番号が履歴の2ページ目を取得する間に辞退へ編集されたら、送信後の番号でも予約しない" do
    insert = accept_booking
    early_agreement = nil
    edited = false
    stub_reply_pages do |query|
      if Time.now == monday + 122 && query["cursor"] && !edited
        edit_reply(early_agreement, "今回は辞退します。", at: "#{(monday + 122).to_i}.000012")
        edited = true
      end
      nil
    end
    with_offered_case do |worker, _api, id, restart|
      expect(delay_clarification(worker)).to include("retry_after" => 60)
      allow(Time).to receive(:now).and_return(monday + 30)
      early_agreement = reply("2番でお願いします", "000011")
      incoming << early_agreement

      allow(Time).to receive(:now).and_return(monday + 61)
      progress(restart.call, id) { outbox.size == 2 }
      expect(outbox.last.fetch("text")).to eq(SlackSchedulingReply.clarification)
      allow(Time).to receive(:now).and_return(monday + 90)
      append_bot_replies
      allow(Time).to receive(:now).and_return(monday + 122)
      incoming << reply("3番でお願いします", "000011")
      worker = restart.call
      3.times do
        expect(worker.once.fetch("cases")).not_to include(hash_including("error" => anything))
      end

      expect(edited).to be(true)
      expect(insert).not_to have_been_requested
      expect(outbox).not_to include(hash_including("text" => a_string_including("確定しました")))
    end
  end

  it "送信応答を失った聞き返しを再送せず、履歴で照合した投稿より後の番号で確定する" do
    insert = accept_booking
    stub_reply_pages
    lost_response = stub_request(:post, "https://slack.com/api/chat.postMessage")
                    .with(body: hash_including("thread_ts" => root_ts, "text" => SlackSchedulingReply.clarification))
                    .to_return do |request|
      incoming << reply("2番でお願いします", "000001")
      save_slack_post(request)
      raise Net::ReadTimeout
    end
    with_offered_case do |_worker, api, id, restart|
      allow(Time).to receive(:now).and_return(monday)
      save_ambiguous_agreement(api, id)
      allow(Time).to receive(:now).and_return(monday + 61)
      expect(restart.call.once.fetch("cases")).to include("id" => id, "error" => "progress_unconfirmed")
      question = outbox.last
      expect(outbox.size).to eq(2)
      expect(incoming.last.fetch("ts").to_r).to be < question.fetch("ts").to_r

      allow(Time).to receive(:now).and_return(monday + 122)
      worker = restart.call
      3.times { worker.once }
      expect(api.get_conversation(id:)).to include("status" => "awaiting_reply")
      expect(outbox.size).to eq(2)
      expect(outbox.last).to eq(question)
      expect(insert).not_to have_been_requested

      confirm_third_option(worker, api, id)
      expect_single_confirmation(insert, post_count: 3)
      expect(lost_response).to have_been_requested.once
    end
  end

  it "同意を保存してから予約前に停止した場合、停止中に届いた辞退を優先する" do
    insert = accept_booking
    with_offered_case do |worker, api, id, restart|
      allow(Time).to receive(:now).and_return(monday)
      incoming << reply("2番でお願いします", "000001")
      without_booking_attempt { progress(worker, id) { api.get_conversation(id:)["status"] == "booking_pending" } }
      allow(Time).to receive(:now).and_return(monday + 60)
      incoming << reply("今回は辞退します", "000002")
      worker = restart.call
      progress(worker, id) { worker.status(id:)["status"] == "closed" }
      expect(api.get_conversation(id:)["close_reason"]).to eq("declined")
      expect(outbox.size).to eq(1)
      expect(insert).not_to have_been_requested
    end
  end

  it "辞退投稿の後に元の合意が編集されていれば、未試行の予約を取り下げて聞き返す" do
    insert = accept_booking
    stub_reply_pages
    with_offered_case do |_worker, api, id, restart|
      allow(Time).to receive(:now).and_return(monday)
      original = save_numbered_agreement(api, id)
      allow(Time).to receive(:now).and_return(monday + 61)
      incoming << reply("今回は辞退します。", "000002")
      edit_reply(original, "辞退は取り消します。まだ日程を確認しています。", at: "#{(monday + 61).to_i}.000003")

      allow(Time).to receive(:now).and_return(monday + 122)
      worker = restart.call
      progress(worker, id) { outbox.size == 2 || worker.status(id:).fetch("status") == "closed" }
      expect(api.get_conversation(id:)).to include("status" => "awaiting_reply",
                                                   "reply" => hash_including("reply_kind" => "clarification"))
      expect(outbox.last).to include("thread_ts" => root_ts, "text" => a_string_including("このスレッド"))
      expect(insert).not_to have_been_requested
    end
  end

  it "元の合意を編集した後の辞退で未試行の予約を中止する" do
    insert = accept_booking
    stub_reply_pages
    with_offered_case do |_worker, api, id, restart|
      allow(Time).to receive(:now).and_return(monday)
      original = save_numbered_agreement(api, id)
      allow(Time).to receive(:now).and_return(monday + 61)
      edit_reply(original, "辞退は取り消します。まだ日程を確認しています。", at: "#{(monday + 61).to_i}.000001")
      incoming << reply("今回は辞退します。", "000002")

      worker = restart.call
      progress(worker, id) { worker.status(id:).fetch("status") == "closed" }
      expect(api.get_conversation(id:)).to include("status" => "closed", "close_reason" => "declined")
      expect(outbox.size).to eq(1)
      expect(insert).not_to have_been_requested
    end
  end

  it "確定連絡が回数制限を受けた後、管理 API で取り消した予約を先方に確定と伝えない" do
    insert = accept_booking
    with_offered_case do |worker, api, id, restart|
      allow(Time).to receive(:now).and_return(monday)
      incoming << reply("2番でお願いします", "000001")
      refused = stub_post_rate_limit
      progress(worker, id) { api.get_conversation(id:)["status"] == "confirmation_sending" }
      expect(refused).to have_been_requested.once

      booking_id = api.get_conversation(id:).dig("booking", "booking_id")
      key = "w" * 64
      SettingsStore.save("api_keys" => { "管理" => { "scope" => "write", "digest" => Digest::SHA256.hexdigest(key) } })
      stub_request(:delete, %r{googleapis\.com/calendar/v3/calendars/primary/events/\w+})
        .with(query: { "sendUpdates" => "none" }).to_return(status: 204)
      post "/api/v1/bookings/#{booking_id}/cancel", "{}",
           { "HTTP_AUTHORIZATION" => "Bearer #{key}", "CONTENT_TYPE" => "application/json" }
      expect(last_response.status).to eq(200)
      remove_request_stub(refused)
      allow(Time).to receive(:now).and_return(monday + 61)
      worker = restart.call
      progress(worker, id) { worker.status(id:)["status"] == "closed" }
      expect(api.get_conversation(id:)["close_reason"]).to eq("booking_cancelled")
      expect(outbox.size).to eq(1)
      expect(insert).to have_been_requested.once
    end
  end

  it "期間外の候補を先方に提示でき、選ばれた日時だけを所有者の承認後に予約する" do
    insert = accept_booking
    with_offered_case do |worker, api, id, restart|
      allow(Time).to receive(:now).and_return(monday)
      incoming << reply("来週の火曜午後は空いていますか？", "000001")
      progress(worker, id) { outbox.size == 2 && api.get_conversation(id:)["status"] == "awaiting_reply" }
      expect(outbox.last.fetch("text")).to include("12/15")
      allow(Time).to receive(:now).and_return(monday + 60)
      incoming << reply("4番でお願いします", "000002")
      progress(worker, id) { !worker.status(id:)["approval"].nil? }
      approval = worker.status(id:).fetch("approval")
      get approval.fetch("path")
      expect(last_response.body).to include("管理者ログイン")
      login_admin!
      get approval.fetch("path")
      expect(last_response.body).to include("設計相談", "この日時を承認する")
      params = last_response.body.scan(/<input type="hidden" name="([^"]+)" value="([^"]*)"/).to_h
      post approval.fetch("path"), params
      expect(last_response).to be_redirect
      expect(insert).not_to have_been_requested
      allow(Time).to receive(:now).and_return(monday + 120)
      worker = restart.call
      progress(worker, id) { worker.status(id:)["status"] == "completed" }
      expect(api.get_conversation(id:).fetch("booking")).to include(approval.slice("starts_at", "ends_at"))
      expect(outbox.size).to eq(3)
      expect(insert).to have_been_requested.once
    end
  end

  it "期間外を任された後に辞退が届くと、所有者が承認していても未試行の予約を中止する" do
    insert = accept_booking
    with_offered_case do |worker, api, id, restart|
      allow(Time).to receive(:now).and_return(monday)
      incoming << reply("来週の火曜午後の空いているところでお願いします", "000001")
      progress(worker, id) { !worker.status(id:)["approval"].nil? }
      approval = worker.status(id:).fetch("approval")
      login_admin!
      get approval.fetch("path")
      params = last_response.body.scan(/<input type="hidden" name="([^"]+)" value="([^"]*)"/).to_h
      allow(Time).to receive(:now).and_return(monday + 60)
      incoming << reply("今回は辞退します", "000002")
      post approval.fetch("path"), params
      expect(last_response).to be_redirect
      expect(insert).not_to have_been_requested
      worker = restart.call
      progress(worker, id) { worker.status(id:)["status"] == "closed" }
      expect(api.get_conversation(id:)["close_reason"]).to eq("declined")
      expect(insert).not_to have_been_requested
    end
  end

  def with_offered_case(followup_at: nil)
    Dir.mktmpdir("sukesan-slack-integration-") do |dir|
      api, slack = clients(dir)
      directory = File.join(dir, "cases")
      restart = lambda do
        workflow = SlackSchedulingWorkflow.new(api:, slack:)
        SlackSchedulingWorker.new(workflow:, directory:)
      end
      worker = restart.call
      id = start_case(worker, followup_at:)
      progress(worker, id) { outbox.size == 1 && api.get_conversation(id:)["status"] == "awaiting_reply" }
      yield worker, api, id, restart, directory
    end
  end

  def start_case(worker, followup_at: nil)
    input = { operation_id: "offer-friday", peer: "UPEER", requester_name: "先方", title: "設計相談",
              duration_minutes: 30, start_date: "2026-12-08", end_date: "2026-12-11" }
    worker.start(**input, followup_at:).fetch("id")
  end

  def lose_record_sent_response(initial: true)
    local_app = app
    endpoint = %r{\Ahttp://127\.0\.0\.1:3000/api/v1/scheduling/conversations/conversation_[0-9a-f]+/actions\z}
    disconnected = lambda do |env|
      status, = local_app.call(env.merge("REMOTE_ADDR" => "127.0.0.1"))
      expect(status).to eq(200)
      raise Net::ReadTimeout
    end
    stub = stub_request(:post, endpoint).with { |request| record_sent_request?(request, initial:) }
    stub.to_rack(disconnected)
    stub
  end

  def record_sent_request?(request, initial:)
    action = JSON.parse(request.body)
    initial_post = action["thread_id"] == action["message_id"]
    action["action"] == "record_sent" && initial_post == initial
  end

  def set_observed_followup(worker, id, deadline)
    version = worker.followup_detail(id:).fetch("version")
    worker.set_followup(id:, version:, followup_at: deadline.iso8601)
  end

  def recover_clarification_via_history(worker, restart)
    lost = stub_request(:post, "https://slack.com/api/chat.postMessage")
           .with { |request| JSON.parse(request.body)["text"] == SlackSchedulingReply.clarification }
           .to_return do |request|
             save_slack_post(request)
             raise Net::ReadTimeout
           end
    worker.once
    expect(lost).to have_been_requested.once
    remove_request_stub(lost)
    restart.call
  end

  def stop_after_clarification_checkpoint(worker)
    allow(worker).to receive(:write_case).and_wrap_original do |write, id, state|
      write.call(id, state)
      if state["clarification_ts"] || state["delivery"]&.values_at("kind", "stage") == %w[clarification sent]
        throw :clarification_saved, true
      end
    end
    catch(:clarification_saved) do
      worker.once
      false
    end
  end

  def rewrite_legacy_case(directory, id)
    path = File.join(directory, "#{id}.json")
    state = JSON.parse(File.read(path)).except("waiting").reject { |key, _| key.start_with?("followup_") }
    state = yield(state) if block_given?
    File.write(path, JSON.generate(state))
  end

  def restore_legacy_delivery(state, record, kind, stage)
    message = outbox.last
    delivery = { "kind" => kind, "stage" => stage, "version" => record.fetch("version"),
                 "operation_id" => message.fetch("blocks").first.fetch("block_id"), "offset" => 0 }
    delivery["message_ts"] = message.fetch("ts") if stage == "sent"
    absent = kind == "offer" ? %w[thread_ts offer_ts after_ts] : %w[clarification_ts]
    state.except(*absent).merge("delivery" => delivery)
  end

  def expect_unchecked_legacy_wait(worker, id)
    expect(worker.waiting_cases).to eq("cases" => [], "incomplete" => true)
    detail = worker.followup_detail(id:)
    expect(detail).to include("incomplete" => true)
    expect(detail).not_to have_key("version")
    expect do
      worker.set_followup(id:, version: "old-version", followup_at: "2026-12-08T00:00:00Z")
    end.to raise_error(SlackSchedulingWorker::FollowupConflict)
  end

  def expect_legacy_wait_after_history(restart, id, kind)
    worker = interrupt_legacy_history(restart, id)
    worker.once
    detail = worker.followup_detail(id:)
    expect(detail).to include("waiting_kind" => kind, "followup_at" => nil, "followup_status" => "unset")
    expect(worker.waiting_cases).to eq("cases" => [detail], "incomplete" => false)
    expect(set_observed_followup(worker, id, Time.now + 90)).to include("followup_status" => "scheduled")
  end

  def interrupt_legacy_history(restart, id)
    worker = restart.call
    limit = stub_reply_pages { slack_rate_limit }
    expect(worker.once).to include("retry_after" => 60)
    worker = restart.call
    expect_unchecked_legacy_wait(worker, id)
    remove_request_stub(limit)
    allow(Time).to receive(:now).and_return(Time.now + 61)
    worker
  end

  def accept_booking
    events = {}
    stub_event_lookup(events)
    stub_request(:post, events_url).with(query: { "sendUpdates" => "none" }).to_return do |request|
      event = JSON.parse(request.body).merge("status" => "confirmed")
      events[event.fetch("id")] = event
      json_result(event)
    end
  end

  def confirm_third_option(worker, api, id)
    slot = api.get_conversation(id:).dig("offer", "slots").fetch(2)
    incoming << reply("3番でお願いします", "000011")
    progress(worker, id) { worker.status(id:).fetch("status") == "completed" }
    expect(api.get_conversation(id:).fetch("booking")).to include(slot)
  end

  def expect_single_confirmation(insert, post_count:)
    expect(insert).to have_been_requested.once
    expect(outbox.size).to eq(post_count)
    expect(outbox.last).to include("thread_ts" => root_ts, "text" => a_string_including("確定しました"))
  end

  def save_unattempted_reply(api, id, original, selection)
    record = api.get_conversation(id:)
    action = { "action" => "receive_reply", "operation_id" => "saved-reply",
               "expected_version" => record.fetch("version"), "message_id" => original.fetch("ts"),
               "in_reply_to" => root_ts }
    operation = record.slice("account", "peer", "thread_id").merge(action, selection)
    without_booking_attempt do
      expect { api.advance_conversation(id:, operation:) }
        .to raise_error(SchedulingAvailabilityClient::ConversationHTTPError, "503")
    end
    api.get_conversation(id:)
  end

  def save_numbered_agreement(api, id)
    agreement = reply("2番でお願いします", "000001")
    incoming << agreement
    pending = save_unattempted_reply(api, id, agreement, "selected_position" => 2)
    expect(pending).to include("status" => "booking_pending")
    agreement
  end

  def save_ambiguous_agreement(api, id)
    agreement = reply("木曜3時から17時の空いているところでお願いします", "000001")
    incoming << agreement
    windows = [{ "starts_at" => "2026-12-10T03:00:00+09:00", "ends_at" => "2026-12-10T17:00:00+09:00" }]
    pending = save_unattempted_reply(api, id, agreement, "windows" => windows)
    expect(pending).to include("status" => "booking_pending")
    pending
  end

  def without_booking_attempt
    allow(SchedulingConversationBooking).to receive(:new).and_wrap_original do |build, **args|
      build.call(**args).tap { |adapter| allow(adapter).to receive(:book).and_raise(SchedulingConversation::Unavailable) }
    end
    yield
  ensure
    allow(SchedulingConversationBooking).to receive(:new).and_call_original
  end

  def stub_reply_pages
    stub_request(:get, "https://slack.com/api/conversations.replies")
      .with(query: hash_including("channel" => "D123", "ts" => root_ts))
      .to_return do |request|
        query = URI.decode_www_form(request.uri.query).to_h
        override = yield(query) if block_given?
        override || reply_page(query)
      end
  end

  def reply_page(query, messages: reply_messages(query))
    offset = query.fetch("cursor", "page-0").delete_prefix("page-").to_i
    limit = Integer(query.fetch("limit"))
    messages = messages.slice(offset, limit + 1) || []
    more = messages.size > limit
    json_result(ok: true, messages: messages.first(limit), has_more: more,
                response_metadata: { next_cursor: more ? "page-#{offset + limit}" : "" })
  end

  def reply_messages(query)
    range = reply_time_range(query)
    messages = (outbox + incoming).select { |message| range.cover?(message.fetch("ts").to_r) }
    messages.sort_by { |message| message.fetch("ts").to_r }
  end

  def reply_time_range(query)
    oldest, latest = query.values_at("oldest", "latest").map { |value| value&.to_r }
    if query["inclusive"] != "true"
      precision = Rational(1, 1_000_000)
      oldest += precision if oldest
      latest -= precision if latest
    end
    Range.new(oldest, latest)
  end

  def slack_rate_limit = { status: 429, headers: { "Retry-After" => "60" } }

  def delay_clarification(worker)
    allow(Time).to receive(:now).and_return(monday)
    incoming << reply("どちらにするか迷っています。", "000011")
    refused = stub_post_rate_limit
    result = worker.once
    expect(refused).to have_been_requested.once
    remove_request_stub(refused)
    result
  end

  def stub_post_rate_limit
    stub_request(:post, "https://slack.com/api/chat.postMessage")
      .with { |request| JSON.parse(request.body)["thread_ts"] == root_ts }.to_return(slack_rate_limit)
  end

  def edit_reply(message, text, at:)
    message.merge!("text" => text, "edited" => { "user" => message.fetch("user"), "ts" => at })
  end

  def save_slack_post(request)
    ts = "#{Time.now.to_i}.#{(outbox.size + 1).to_s.rjust(6, '0')}"
    message = JSON.parse(request.body).merge("type" => "message", "user" => "UBOT", "bot_id" => "BBOT", "ts" => ts)
    outbox << message
    message
  end

  def append_bot_replies
    SlackSchedulingClient::PAGE_SIZE.times do |index|
      incoming << reply("通知", format("%06d", index + 2)).merge("user" => "UBOT", "bot_id" => "BBOT")
    end
  end

  def stub_event_lookup(events)
    stub_request(:get, %r{\A#{Regexp.escape(events_url)}/sukesan[0-9a-f]+\z}).to_return do |request|
      event = events[File.basename(request.uri.path)]
      event ? json_result(event) : { status: 404 }
    end
  end

  def clients(dir)
    key = File.join(dir, "key")
    token = File.join(dir, "bot")
    File.open(key, "w", 0o600) { |file| file.puts(enable_booking_and_issue_key) }
    File.open(token, "w", 0o600) { |file| file.puts("xoxb-integration") }
    [SchedulingAvailabilityClient.new(env: { "SUKESAN_MCP_KEY_FILE" => key }),
     SlackSchedulingClient.new(env: { "SUKESAN_SLACK_BOT_TOKEN_FILE" => token })]
  end

  def progress(worker, id)
    12.times do
      worker.once
      return if yield
    end
    raise "Slack の案件が進みませんでした (#{worker.status(id:)}, 送信#{outbox.size}件)"
  end

  def reply(text, fraction)
    { "type" => "message", "user" => "UPEER", "thread_ts" => root_ts, "text" => text,
      "ts" => "#{Time.now.to_i}.#{fraction}" }
  end

  def json_result(data)
    { status: 200, body: JSON.generate(data), headers: { "Content-Type" => "application/json" } }
  end
end
