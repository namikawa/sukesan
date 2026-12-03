# frozen_string_literal: true

require "slack_scheduling_worker"
require "tmpdir"

RSpec.describe SlackSchedulingWorker, "確定後の自動受付" do
  let(:api) { instance_double(SchedulingAvailabilityClient) }
  let(:slack) { instance_double(SlackSchedulingClient, auth_test: { "team_id" => "T123", "user_id" => "UBOT" }) }
  let(:workflow) { SlackSchedulingWorkflow.new(api:, slack:) }
  let(:reader) { instance_double(SlackSchedulingBookingChange) }
  let(:worker) { restart_worker }
  let(:id) { "conversation_#{'a' * 64}" }
  let(:other_id) { "conversation_#{'b' * 64}" }
  let(:active_id) { "conversation_#{'0' * 64}" }
  let(:enabled_at) { "1796173200.123456" }
  let(:state) do
    { "id" => id, "status" => "completed", "account" => "slack:T123:UBOT", "peer" => "UPEER", "channel" => "D123",
      "thread_ts" => "1796172000.000000", "start_date" => "2026-12-02", "end_date" => "2026-12-02" }
  end
  let(:record) do
    state.slice("id", "status", "account", "peer", "start_date", "end_date").merge(
      "thread_id" => state["thread_ts"], "version" => 9, "title" => "面談",
      "confirmation_message_id" => "1796172300.000000",
      "booking" => { "status" => "confirmed", "booking_id" => "~12345678", "starts_at" => "2026-12-03T06:30:00Z",
                     "ends_at" => "2026-12-03T07:00:00Z",
                     "request_id" => "availability_00000000-0000-4000-8000-000000000000" },
      "booking_change_intake" => { "status" => "eligible", "expires_at" => "2026-12-01T17:25:00-08:00" }
    )
  end
  let(:receipt) do
    { "confirmation_message_id" => "1796172300.000000", "processed_through" => "1796173201.000000",
      "status" => "reschedule_requested",
      "evidence" => [{ "message_id" => "1796173201.000000", "version" => "f" * 64 }] }
  end

  around do |example|
    Dir.mktmpdir("sukesan-slack-change-worker-") do |parent|
      @directory = File.join(parent, "state")
      example.run
    end
  end

  before do
    @now = Time.at(Rational(enabled_at))
    allow(Time).to receive(:now) { @now }
    worker
    write_state(id, state)
    allow(api).to receive(:get_conversation).with(id:, booking_change_intake: true).and_return(record)
    allow(SlackSchedulingBookingChange).to receive(:new).and_return(reader)
  end

  def restart_worker = described_class.new(workflow:, directory: @directory)

  def path(name) = File.join(@directory, "#{name}.json")

  def write_state(name, state) = File.write(path(name), JSON.generate(state), perm: 0o600)

  def read_state(name) = JSON.parse(File.read(path(name)))

  it "旧版の429待機中も受付開始時刻を保存し、停止中の返信を同じ基準で調べる" do
    write_state("poll", { "next_case_id" => id, "retry_at" => @now.to_f + 60 })
    expect(worker.once).to eq("cases" => [], "retry_after" => 60)
    expect(read_state("poll")).to include("booking_change_enabled_at" => enabled_at)
    expect(api).not_to have_received(:get_conversation)

    @now += 62
    expect(reader).to receive(:intake).with(enabled_at:, previous: nil, scan: nil).and_return(receipt)
    restarted = restart_worker
    expected = { "id" => id, "status" => "completed", "booking_change_status" => "reschedule_requested" }
    expect(restarted.once).to eq("cases" => [expected])
    expect(restarted.status(id:)).to eq(expected)
    expect(read_state(id)).to include("booking_change" => receipt,
                                      "booking_change_booking" => record["booking"].slice("booking_id", "request_id"))
    expect(reader).to receive(:intake).with(enabled_at:, previous: receipt, scan: nil).and_return(receipt)
    before_replay = File.read(path(id))
    restarted.once
    expect(File.read(path(id))).to eq(before_replay)
  end

  it "後から見た完了案件が429なら次は先に再試行し、再び429でも通常優先に戻す" do
    active = state.merge("id" => active_id, "status" => "active")
    write_state(active_id, active)
    write_state(other_id, state.merge("id" => other_id))
    expect(workflow).to receive(:tick).with(active).ordered.and_return(active)
    expect(api).to receive(:get_conversation).with(id:, booking_change_intake: true).ordered.and_return(record)
    expect(reader).to receive(:intake).with(enabled_at:, previous: nil, scan: nil).ordered
                                      .and_raise(SlackSchedulingClient::RateLimited.new("60"))
    expect(worker.once).to eq("cases" => [{ "id" => active_id, "status" => "active" },
                                          { "id" => id, "error" => "slack_rate_limited" }], "retry_after" => 60)
    expect(restart_worker.once).to eq("cases" => [], "retry_after" => 60)

    @now += 62
    expect(api).to receive(:get_conversation).with(id:, booking_change_intake: true).ordered.and_return(record)
    expect(reader).to receive(:intake).with(enabled_at:, previous: nil, scan: nil).ordered
                                      .and_raise(SlackSchedulingClient::RateLimited.new("60"))
    expect(restart_worker.once).to eq("cases" => [{ "id" => id, "error" => "slack_rate_limited" }], "retry_after" => 60)

    @now += 62
    expect(workflow).to receive(:tick).with(active).ordered.and_return(active)
    expect(api).to receive(:get_conversation).with(id: other_id, booking_change_intake: true).ordered
                                             .and_return(record.merge("id" => other_id))
    expect(reader).to receive(:intake).with(enabled_at:, previous: nil, scan: nil).ordered.and_return(receipt)
    expect(restart_worker.once.fetch("cases").map { |result| result.fetch("id") }).to eq([active_id, other_id])
  end

  it "共有の履歴取得枠が毎分1回でも、通常と完了の各案件が再起動を挟んで順番に進む" do
    other_active_id = "conversation_#{'1' * 64}"
    [active_id, other_active_id].each do |active|
      write_state(active, state.merge("id" => active, "status" => "active"))
    end
    write_state(other_id, state.merge("id" => other_id))
    other_record = record.merge("id" => other_id)
    allow(api).to receive(:get_conversation).with(id: other_id, booking_change_intake: true).and_return(other_record)

    advances = []
    last_read_at = nil
    read_replies = lambda do |case_id|
      raise SlackSchedulingClient::RateLimited, "60" if last_read_at == @now

      advances << case_id
      last_read_at = @now
    end
    allow(workflow).to receive(:tick) do |current|
      read_replies.call(current.fetch("id"))
      current.merge("turns" => current.fetch("turns", 0) + 1)
    end
    allow(SlackSchedulingBookingChange).to receive(:new) do |state:, **|
      instance_double(SlackSchedulingBookingChange).tap do |change_reader|
        allow(change_reader).to receive(:intake) do
          read_replies.call(state.fetch("id"))
          receipt
        end
      end
    end

    8.times do
      expect(restart_worker.once).to include("retry_after" => 60)
      @now += 62
    end
    expect(advances).to eq([active_id, id, other_active_id, other_id] * 2)
    expect(read_state(active_id)).to include("turns" => 2)
    expect(read_state(other_active_id)).to include("turns" => 2)
    expect(read_state(id)).to include("booking_change" => receipt)
    expect(read_state(other_id)).to include("booking_change" => receipt)
  end

  it "未完読のページを別に保存し、再起動後の完読で受付と既読を確定する" do
    modified = receipt.merge("status" => "needs_clarification", "processed_through" => "1796173202.000000")
    scan = { "next_oldest" => "1796173202.000000" }
    write_state(id, state.merge("booking_change" => receipt))
    expect(reader).to receive(:intake).with(enabled_at:, previous: receipt, scan: nil) do |&save|
      save.call(scan)
      raise SlackSchedulingClient::RateLimited, "60"
    end
    worker.once

    restarted = restart_worker
    expect(read_state(id)).to include("booking_change" => receipt, "booking_change_scan" => scan)
    expect(restarted.status(id:)).to eq("id" => id, "status" => "completed", "notice" => "booking_change_unverified",
                                        "booking_change_status" => "needs_clarification")
    @now += 62
    expect(reader).to receive(:intake).with(enabled_at:, previous: receipt, scan:).and_return(modified)
    restarted.once
    expect(read_state(id)).to include("booking_change" => modified)
    expect(read_state(id)).not_to have_key("booking_change_scan")
    expect(restarted.status(id:)).to eq("id" => id, "status" => "completed",
                                        "booking_change_status" => "needs_clarification")
  end

  it "元予約を照会できない間は受付なしと区別し、回復後は早い方の期限で終了する" do
    unavailable = record.merge("booking_change_intake" => { "status" => "unavailable" })
    allow(api).to receive(:get_conversation).with(id:, booking_change_intake: true).and_return(unavailable, record)
    result = { "id" => id, "status" => "completed", "notice" => "booking_change_unverified" }
    expect(worker.once).to eq("cases" => [result])
    expect(SlackSchedulingBookingChange).not_to have_received(:new)

    expect(reader).to receive(:intake).with(enabled_at:, previous: nil, scan: nil).and_return(receipt)
    @now += 62
    worker.once
    @now = Time.iso8601(record.dig("booking_change_intake", "expires_at"))
    expect(restart_worker.once).to eq("cases" => [])
    expect(api).to have_received(:get_conversation).with(id:, booking_change_intake: true).twice
    expect(worker.status(id:)).to include("booking_change_status" => "reschedule_requested")
  end

  it "元予約の期限が得られない旧案件も初回照会から30日で止める" do
    allow(api).to receive(:get_conversation).with(id:, booking_change_intake: true)
                                            .and_raise(SchedulingAvailabilityClient::ConversationHTTPError.new("404"))
    worker.once
    @now += TicketStatus::SCHEDULING_RESULT_TTL
    expect(restart_worker.once).to eq("cases" => [])
    expect(api).to have_received(:get_conversation).with(id:, booking_change_intake: true).once
  end

  it "Slack の取得中に元予約の期限を迎えたら進捗を更新しない" do
    expect(reader).to receive(:intake).with(enabled_at:, previous: nil, scan: nil) do
      @now = Time.iso8601(record.dig("booking_change_intake", "expires_at"))
      receipt
    end

    expect(worker.once).to eq("cases" => [{ "id" => id, "status" => "completed" }])
    expect(restart_worker.once).to eq("cases" => [])
    expect(read_state(id)).not_to have_key("booking_change")
  end

  describe "自動手配" do
    let(:change_id) { "change_#{'c' * 64}" }
    let(:original) { record.fetch("booking").slice("starts_at", "ends_at") }
    let(:destination) { { "starts_at" => "2026-12-03T07:00:00Z", "ends_at" => "2026-12-03T07:30:00Z" } }
    let(:offer_slots) { [destination] }

    before do
      allow(SlackSchedulingBookingChange).to receive(:new).and_call_original
      @messages = []
      @operations = []
      @server_change = nil
      @booking_record = record
      allow(api).to receive(:get_conversation).with(id:, booking_change_intake: true) do
        @booking_record.merge("booking_change" => @server_change)
      end
      allow(api).to receive(:advance_booking_change) do |id:, operation:|
        expect(id).to eq(state["id"])
        @operations << operation
        @server_change = respond_to_operation(operation)
      end
      allow(slack).to receive(:replies) do |oldest:, latest: nil, inclusive: false, **|
        messages = replies_in_range(oldest:, latest:, inclusive:)
        { "messages" => messages, "next_cursor" => nil }
      end
      allow(slack).to receive(:all_replies) do |oldest:, inclusive: false, **|
        replies_in_range(oldest:, inclusive:)
      end
      allow(slack).to receive(:post_message) do |channel:, thread_ts:, text:, block_id:|
        expect([channel, thread_ts]).to eq(state.values_at("channel", "thread_ts"))
        post(text, user: "UBOT", block_id:)
      end
      post(SlackSchedulingReply.confirmation(record), user: "UBOT", posted_at: record.fetch("confirmation_message_id"))
      poll
    end

    def poll = restart_worker.once

    def replies_in_range(oldest:, latest: nil, inclusive: false)
      @messages.select do |message|
        stamp = Rational(message.fetch("ts"))
        (stamp > Rational(oldest) || (inclusive && stamp == Rational(oldest))) &&
          (!latest || stamp <= Rational(latest))
      end
    end

    def post(text, user: "UPEER", block_id: nil, posted_at: nil)
      @now += 1
      ts = posted_at || "#{@now.to_i}.000000"
      message = { "type" => "message", "ts" => ts, "thread_ts" => state["thread_ts"], "user" => user, "text" => text }
      if block_id
        message["blocks"] =
          [{ "type" => "section", "block_id" => block_id, "text" => { "type" => "plain_text", "text" => text } }]
      end
      @messages << message
      ts
    end

    def respond_to_operation(operation) # rubocop:disable Metrics/CyclomaticComplexity
      case operation.fetch("action")
      when "observe" then observe_reply(operation)
      when "offer_sent"
        @server_change.merge("status" => "awaiting_selection", "offer_message_id" => operation.fetch("message_id"))
      when "select" then select_reply(operation)
      when "execute" then execute_reply(operation)
      when "reconcile" then @server_change.merge("owner_delivery" => "sent")
      when "begin_result" then @server_change.merge("peer_delivery" => "sending")
      when "result_sent" then record_result(operation.fetch("message_id"))
      when "hold_result"
        @server_change.merge("peer_delivery" => "unknown", "result_hold_reason" => operation.fetch("reason"))
      else raise "Unknown action"
      end
    end

    def observe_reply(operation)
      intent = { "reschedule_requested" => %w[offer_ready reschedule], "cancellation_requested" => %w[ready cancel],
                 "needs_clarification" => %w[needs_clarification clarify] }
      status, kind = intent.fetch(operation.fetch("request_status"))
      change = operation.slice("confirmation_message_id", "processed_through", "evidence").merge(
        "id" => change_id, "status" => status, "kind" => kind, "original" => original
      )
      change.merge!("offer_version" => 1, "slots" => offer_slots) if kind == "reschedule"
      change
    end

    def select_reply(operation)
      fields = operation.slice("position", "selection", "processed_through")
      selected_slot = destination unless operation.fetch("position").zero?
      @server_change.merge(fields, "status" => "ready", "destination" => selected_slot)
    end

    def execute_reply(operation)
      status = if @server_change["kind"] == "cancel"
                 "cancelled"
               else
                 @server_change["position"].zero? ? "unchanged" : "rescheduled"
               end
      @server_change.merge("status" => status, "peer_delivery" => "pending", "owner_delivery" => "pending",
                           "processed_through" => operation.fetch("processed_through"))
    end

    def record_result(message_id)
      if %w[rescheduled unchanged rejected].include?(@server_change["status"])
        slot = @server_change["actual_slot"] || @server_change["destination"] || @server_change.fetch("original")
        anchor = @server_change.slice("status", "original", "destination", "processed_through", "actual_slot", "manual")
        anchor["message_id"] = message_id
        @booking_record = record.merge("booking" => record.fetch("booking").merge(slot),
                                       "confirmation_message_id" => message_id, "booking_change_anchor" => anchor)
      end
      @server_change.merge("peer_delivery" => "sent", "result_message_id" => message_id, "result_hold_reason" => nil)
    end

    def stage_selection
      post("日程変更")
      poll
      poll
      selection = post("1番でお願いします")
      poll
      selection
    end

    it "同じスレッドに変更候補を投稿し、本人が選んだ1枠の依頼を直前に再照合して結果を伝える" do
      selection = stage_selection
      courtesy = post("ありがとうございます")
      poll
      poll

      expect(@operations.map { |operation| operation.fetch("action") })
        .to eq(%w[observe offer_sent select execute reconcile begin_result result_sent])
      offer = @messages.find { |message| message["ts"] == @operations[1]["message_id"] }
      expect(offer.fetch("text")).to include("\n1. ")
      expect(@operations[2]).to include("offer_version" => 1, "position" => 1,
                                        "selection" => include("message_id" => selection))
      expect(@operations[3]).to include("selection" => @operations[2].fetch("selection"),
                                        "offer_message_id" => @operations[1].fetch("message_id"),
                                        "processed_through" => courtesy)
      expect(@messages.last.fetch("text")).to include("日程を変更しました", "変更前", "変更後", "日本時間")
      expect(worker.status(id:).fetch("booking_change")).to include(
        "status" => "rescheduled", "peer_delivery" => "sent", "owner_delivery" => "sent"
      )
    end

    context "確定前に候補を3件送った案件" do
      let(:later) { { "starts_at" => "2026-12-03T08:00:00Z", "ends_at" => "2026-12-03T08:30:00Z" } }
      let(:offer_slots) { [destination, later] }

      %w[2番で 2つ目].each do |answer|
        it "変更候補を4番から振り、#{answer}を選択として扱わない" do
          write_state(id, read_state(id).merge("next_offset" => 3))
          post("日程変更")
          poll
          poll
          expect(@messages.last.fetch("text")).to include("\n4. ", "\n5. ")
          expect(read_state(id)).to include("booking_change_next_offer_offset" => 5)

          post(answer)
          poll
          expect(@operations.map { |operation| operation.fetch("action") }).to eq(%w[observe offer_sent observe])
          expect(@operations.last).to include("request_status" => "needs_clarification")
        end
      end
    end

    it "候補への同意を編集、削除、別の追伸で変更した場合は相談に進む" do
      changes = [
        ->(reply) { reply["edited"] = { "ts" => "#{@now.to_i}.000001" } },
        ->(reply) { @messages.delete(reply) },
        ->(_reply) { post("やっぱり元の日程でお願いします") }
      ]
      changes.each do |change|
        write_state(id, state)
        @server_change = nil
        @messages = @messages.take(1)
        @operations.clear
        choice = stage_selection
        change.call(@messages.find { |message| message["ts"] == choice })
        poll

        expect(@operations.map { |operation| operation.fetch("action") }).to eq(%w[observe offer_sent select observe])
        expect(@operations.last).to include("request_status" => "needs_clarification")
        expect(worker.status(id:).dig("booking_change", "status")).to eq("needs_clarification")
      end
    end

    it "候補の選択中に対象を省いた取消を相談に回す" do
      post("日程変更")
      poll
      poll
      post("キャンセルしてください")
      poll

      expect(@operations.last).to include("request_status" => "needs_clarification")
      expect(@server_change.fetch("status")).to eq("needs_clarification")
    end

    it "候補より前の番号は候補への同意とせず、確認に回す" do
      post("日程変更")
      poll
      post("1番でお願いします")
      poll

      expect(@operations.last).to include("request_status" => "needs_clarification")
      expect(slack).not_to have_received(:post_message)
    end

    it "旧版の途中カーソルを引き継がず、新しい受付に本人の版を保存する" do
      stored = read_state(id)
      stored.fetch("booking_change").delete("reply_versions")
      stored.fetch("booking_change").delete("reply_versions_from")
      stored["booking_change_scan"] = { "context" => "a" * 64, "cursors" => ["old-page"] }
      write_state(id, stored)
      cancellation = post("予約取消")

      poll

      received = read_state(id)
      expect(received).not_to have_key("booking_change_scan")
      expect(received.dig("booking_change", "reply_versions"))
        .to match(cancellation => a_string_matching(/\A[0-9a-f]{64}\z/))
      expect(@operations.last).to include("action" => "observe", "request_status" => "cancellation_requested")
    end

    it "版一覧のない受付済みの取消は、再起動後に所有者へ相談する" do
      post("予約取消")
      poll
      stored = read_state(id)
      stored.fetch("booking_change").delete("reply_versions")
      write_state(id, stored)

      poll

      expect(@operations.last).to include(
        "action" => "observe", "request_status" => "needs_clarification", "reason" => "history_unavailable"
      )
      expect(@operations.map { |operation| operation["action"] }).to eq(%w[observe observe])
    end

    %w[waiting_webhook owner_review].each do |status|
      it "#{status} で旧形式の版一覧を上書きする前に所有者へ相談する" do
        post("予約取消")
        poll
        @server_change = @server_change.merge("status" => status)
        stored = read_state(id)
        stored.fetch("booking_change").delete("reply_versions_from")
        write_state(id, stored)

        expect(slack).not_to receive(:replies)
        poll

        expect(@operations.last).to include(
          "action" => "observe", "request_status" => "needs_clarification", "reason" => "history_unavailable"
        )
        expect(read_state(id).fetch("booking_change")).not_to have_key("reply_versions_from")
        expect(@operations.map { |operation| operation["action"] }).to eq(%w[observe observe])
      end
    end

    it "自動受付開始前に読んだ挨拶が消えても、依頼がなければ相談を作らない" do
      courtesy = post("ありがとうございます", posted_at: "1796173200.000001")
      poll
      expect(read_state(id).fetch("booking_change")).to include(
        "status" => "none", "reply_versions" => have_key(courtesy)
      )
      @messages.reject! { |message| message["ts"] == courtesy }

      poll

      expect(@operations).to be_empty
      expect(read_state(id).fetch("booking_change")).to include("status" => "none", "evidence" => [])
    end

    it "旧版の相談を送信できなかった場合も、次の巡回では相談から再開する" do
      post("予約取消")
      poll
      stored = read_state(id)
      stored.fetch("booking_change").delete("reply_versions_from")
      write_state(id, stored)
      failed = false
      allow(self).to receive(:observe_reply).and_wrap_original do |handler, operation|
        unless failed
          failed = true
          raise SchedulingAvailabilityClient::RequestError
        end

        handler.call(operation)
      end

      poll
      expect(read_state(id).fetch("booking_change")).not_to have_key("reply_versions_from")
      poll
      expect(@operations.last).to include("action" => "observe", "request_status" => "needs_clarification")
      expect(@operations.map { |operation| operation["action"] }).to eq(%w[observe observe observe])
    end

    it "選ばれた枠が埋まったら別の番号で再提示し、その投稿より後の選択を結び付ける" do
      old_choice = stage_selection
      allow(self).to receive(:execute_reply).and_return(
        @server_change.except("selection", "position", "destination", "offer_message_id").merge(
          "status" => "offer_ready", "offer_version" => 2, "reason" => "slot_taken"
        )
      )
      poll
      poll
      offer = @messages.last
      expect(offer.fetch("text")).to include("2. ")

      new_choice = post("2番でお願いします")
      poll
      expect(@operations.last).to include(
        "action" => "select", "offer_version" => 2, "offer_message_id" => offer.fetch("ts"), "position" => 1,
        "selection" => include("message_id" => new_choice)
      )
      expect(new_choice).not_to eq(old_choice)
    end

    it "複数ページを読み終えても再照合が429なら、次の巡回で全履歴を再照合する" do
      stage_selection
      earlier, selection = @messages.partition { |message| !message.fetch("text").start_with?("1番") }
      allow(slack).to receive(:replies).with(hash_including(cursor: nil))
                                       .and_return("messages" => earlier, "next_cursor" => "second")
      final_page = ->(**) { { "messages" => selection, "next_cursor" => nil } }
      allow(slack).to receive(:replies).with(hash_including(cursor: "second")).and_invoke(
        ->(**) { raise SlackSchedulingClient::RateLimited, "60" },
        final_page,
        ->(**) { raise SlackSchedulingClient::RateLimited, "60" },
        final_page
      )
      expect(poll).to include("retry_after" => 60)

      @now += 61
      expect(poll).to include("retry_after" => 60)
      expect(@operations.map { |operation| operation["action"] }).to eq(%w[observe offer_sent select])
      @now += 61
      poll
      expect(@operations.map { |operation| operation["action"] }).to eq(%w[observe offer_sent select execute])
    end

    it "途中で取得した取り下げを版と操作ごとに保存し、削除されても相談を続ける" do
      post("予約取消")
      poll
      retraction = "やっぱり取り消さないでください"
      observed = post(retraction)
      allow(slack).to receive(:replies).with(hash_including(cursor: nil))
                                       .and_return("messages" => @messages, "next_cursor" => "second")
      allow(slack).to receive(:replies).with(hash_including(cursor: "second"))
                                       .and_raise(SlackSchedulingClient::RateLimited, "60")
      expect(poll).to include("retry_after" => 60)

      history = read_state(id).fetch("booking_change_history")
      expect(history).to include(
        "change_id" => change_id, "confirmation_message_id" => record["confirmation_message_id"],
        "reason" => "history_unavailable",
        "reply_versions" => include(observed => a_string_matching(/\A[0-9a-f]{64}\z/))
      )
      expect(history.to_json).not_to include(retraction)
      @messages.reject! { |message| message["ts"] == observed }

      @now += 61
      expect(slack).not_to receive(:replies)
      poll
      expect(@operations.last).to include("action" => "observe", "request_status" => "needs_clarification")
      expect(read_state(id)).not_to have_key("booking_change_history")
      expect(@operations.map { |operation| operation["action"] }).not_to include("execute")
    end

    context "カーソル失効後の再開" do
      before do
        post("予約取消")
        poll
        @courtesy = post("ありがとうございます")
        allow(slack).to receive(:replies).with(hash_including(cursor: nil))
                                         .and_return("messages" => @messages, "next_cursor" => "second")
        allow(slack).to receive(:replies).with(hash_including(cursor: "second")).and_invoke(
          ->(**) { raise SlackSchedulingClient::RateLimited, "60" },
          ->(**) { raise SlackSchedulingClient::InvalidCursor }
        )
        expect(poll).to include("retry_after" => 60)
        @now += 61
        poll
        expect(read_state(id)["booking_change_scan"]).to be_nil
        expect(read_state(id).fetch("booking_change_history")).not_to have_key("reason")
        expect(@operations.map { |operation| operation["action"] }).to eq(%w[observe])
        allow(slack).to receive(:replies).with(hash_including(cursor: nil))
                                         .and_return("messages" => @messages, "next_cursor" => nil)
      end

      it "先頭から読み直し、既読の版が一致していれば取消を実行する" do
        poll
        expect(@operations.map { |operation| operation["action"] }).to eq(%w[observe execute])
      end

      it "読み直して発見した挨拶の削除を相談し、失敗時は再起動後に同じ相談を再送する" do
        @messages.reject! { |message| message["ts"] == @courtesy }
        fail_once = true
        allow(self).to receive(:observe_reply).and_wrap_original do |handler, operation|
          if fail_once
            fail_once = false
            raise SchedulingAvailabilityClient::RequestError
          end
          handler.call(operation)
        end

        poll
        persisted = read_state(id)
        expect(persisted["booking_change_scan"]).to be_nil
        expect(persisted.fetch("booking_change_history")).to include(
          "change_id" => change_id, "reason" => "history_unavailable"
        )
        expect(slack).not_to receive(:replies)
        poll
        expect(@operations.last).to include(
          "action" => "observe", "request_status" => "needs_clarification", "reason" => "history_unavailable"
        )
        expect(@operations.map { |operation| operation["action"] }).to eq(%w[observe observe observe])
      end
    end

    it "後続ページを読む間に初期ページの同意が編集されたら、適用せず相談に進む" do
      selection = stage_selection
      post("ありがとうございます")
      split_history do
        @messages.find { |message| message["ts"] == selection }["edited"] = { "ts" => "#{@now.to_i}.000001" }
      end

      poll

      expect(@operations.last).to include(
        "action" => "observe", "request_status" => "needs_clarification"
      )
      expect(@operations.map { |operation| operation["action"] }).not_to include("execute")
    end

    it "複数ページを読み終えた後に到着した追伸も確認して所有者へ相談する" do
      stage_selection
      post("ありがとうございます")
      split_history(before_final: -> { post("やっぱり元の日時でお願いします") })

      poll

      expect(@operations.last).to include(
        "action" => "observe", "request_status" => "needs_clarification",
        "processed_through" => @messages.last.fetch("ts")
      )
      expect(@operations.map { |operation| operation["action"] }).not_to include("execute")
    end

    it "読み直した複数ページに処理済み位置より古い取り下げがあれば相談する" do
      selection = stage_selection
      post("ありがとうございます")
      before_final = lambda do
        seconds = selection.split(".").first.to_i
        retract = post("やはり変更しないでください", posted_at: "#{seconds - 1}.999999")
        expect(Rational(retract)).to be < Rational(selection)
      end
      split_history(before_final:)

      poll

      expect(@operations.last).to include("action" => "observe", "request_status" => "needs_clarification")
      expect(@operations.map { |operation| operation["action"] }).not_to include("execute")
    end

    def split_history(before_final: nil, &before_tail)
      pass = 0
      allow(slack).to receive(:replies) do |cursor: nil, **|
        if cursor
          before_tail&.call if pass == 1
          { "messages" => [@messages.last], "next_cursor" => nil }
        else
          pass += 1
          before_final&.call if pass == 2
          { "messages" => @messages[0...-1], "next_cursor" => "second" }
        end
      end
    end

    it "提示後の明示的な現状維持を元の枠への選択として記録する" do
      post("日程変更")
      poll
      poll
      expect(@messages.last.fetch("text")).to include("元の日時のまま")
      selection = post("元の日時のままでお願いします")
      poll
      poll
      poll

      choice = @operations.find { |operation| operation["action"] == "select" }
      expect(choice).to include("position" => 0, "selection" => include("message_id" => selection))
      expect(@messages.last.fetch("text")).to include("予約は", "のままです")
      expect(@server_change.fetch("status")).to eq("unchanged")

      confirmation = @messages.last.fetch("ts")
      post("予約取消")
      poll
      expect(@operations.last).to include("confirmation_message_id" => confirmation,
                                          "request_status" => "cancellation_requested")
    end

    it "結果DMまでに届いた追伸を照合し、新旧の日程を示せる相談として渡す" do
      stage_selection
      poll
      followup = post("予約取消")
      poll
      result = @messages.last.fetch("ts")
      poll

      expect(@operations.last).to include(
        "action" => "observe", "request_status" => "needs_clarification", "confirmation_message_id" => result,
        "processed_through" => result, "evidence" => [include("message_id" => followup)]
      )
    end

    it "失効後に結果DMより前の追伸が消えても、結果DM以降の既読位置で所有者に相談する" do
      stage_selection
      poll
      followup = post("予約取消")
      poll
      result = @messages.last.fetch("ts")
      expect(Rational(followup)).to be < Rational(result)
      next_cursor = "second"
      allow(slack).to receive(:replies).with(hash_including(cursor: nil)) do |oldest:, latest:, inclusive:, **|
        { "messages" => replies_in_range(oldest:, latest:, inclusive:), "next_cursor" => next_cursor }
      end
      allow(slack).to receive(:replies).with(hash_including(cursor: "second")).and_invoke(
        ->(**) { raise SlackSchedulingClient::RateLimited, "60" },
        ->(**) { raise SlackSchedulingClient::InvalidCursor }
      )
      expect(poll).to include("retry_after" => 60)
      @messages.reject! { |message| message["ts"] == followup }
      @now += 61
      poll
      next_cursor = nil
      retry_consultation = false
      allow(self).to receive(:observe_reply).and_wrap_original do |handler, operation|
        unless retry_consultation
          retry_consultation = true
          raise SchedulingAvailabilityClient::RequestError
        end

        handler.call(operation).merge("id" => "change_#{'d' * 64}")
      end
      poll

      attempt = @operations.last
      expect(attempt).to include(
        "action" => "observe", "request_status" => "needs_clarification", "confirmation_message_id" => result,
        "processed_through" => result, "evidence" => [include("message_id" => followup)]
      )
      expect(read_state(id).fetch("booking_change_history")).to include("processed_through" => result)
      expect(slack).not_to receive(:replies)
      poll
      expect(@operations.last).to eq(attempt)
      expect(read_state(id)).not_to have_key("booking_change_history")
    end

    it "変更後に新しい取消を受け付け、結果DMの応答を失ったら期限後も同じ投稿を照合する" do
      stage_selection
      old_courtesy = post("ありがとうございます")
      poll
      poll
      changes_sent = @messages.last.fetch("ts")
      # 直前の変更で役目を終えた返信の削除は、新しい確定連絡についた依頼へ持ち越さない。
      @messages.reject! { |message| message["ts"] == old_courtesy }
      post("予約を取り消してください")
      poll
      poll

      allow(slack).to receive(:post_message) do |text:, block_id:, **|
        post(text, user: "UBOT", block_id:)
        raise SlackSchedulingClient::RequestError
      end
      poll
      expect(@server_change.fetch("peer_delivery")).to eq("unknown")
      @now = Time.iso8601(record.dig("booking_change_intake", "expires_at")) + 1
      failed_ack = false
      allow(self).to receive(:record_result).and_wrap_original do |handler, message_id|
        unless failed_ack
          failed_ack = true
          raise SchedulingAvailabilityClient::RequestError
        end

        handler.call(message_id)
      end
      poll
      expect(read_state(id).dig("booking_change_delivery", "stage")).to eq("sent")
      poll

      expect(@operations.count { |operation| operation["action"] == "execute" }).to eq(2)
      expect(@operations.select { |operation| operation["action"] == "execute" }.last)
        .to include("confirmation_message_id" => changes_sent)
      expect(@server_change.fetch("peer_delivery")).to eq("sent")
      expect(slack).to have_received(:post_message).exactly(3).times
    end

    it "Slack の投稿開始を保存できなければ、明示的な取消の結果DMは次の巡回で送る" do
      post("予約取消")
      poll
      poll
      stalled = restart_worker
      allow(stalled).to receive(:write_case).and_wrap_original do |method, case_id, replacement|
        raise IOError if replacement.dig("booking_change_delivery", "stage") == "posting"

        method.call(case_id, replacement)
      end
      expect(stalled.once.fetch("cases")).to eq([{ "id" => id, "error" => "progress_unconfirmed" }])
      expect(slack).not_to have_received(:post_message)
      expect(@server_change.fetch("peer_delivery")).to eq("sending")
      poll
      expect(@server_change.fetch("peer_delivery")).to eq("sent")
      expect(slack).to have_received(:post_message).once
    end

    it "結果通知前に元の予定を確認できないときは保留の理由を表示する" do
      post("予約取消")
      poll
      poll
      allow(self).to receive(:respond_to_operation).and_wrap_original do |handler, operation|
        if operation["action"] == "begin_result"
          @server_change.merge("peer_delivery" => "held", "result_hold_reason" => "result_changed")
        else
          handler.call(operation)
        end
      end
      poll
      poll

      expect(slack).not_to have_received(:post_message)
      expect(worker.status(id:).fetch("booking_change")).to include(
        "status" => "cancelled", "owner_delivery" => "sent", "peer_delivery" => "held",
        "result_hold_reason" => "result_changed"
      )
    end

    it "手動で確認した日時を結果DMと案件照会に示し、同じ投稿を次の依頼の基点にする" do
      stage_selection
      actual_slot = { "starts_at" => "2026-12-03T08:00:00Z", "ends_at" => "2026-12-03T08:30:00Z" }
      allow(self).to receive(:execute_reply).and_return(
        @server_change.merge("status" => "rescheduled", "peer_delivery" => "pending", "manual" => true,
                             "actual_slot" => actual_slot, "owner_delivery" => "sent",
                             "owner_notice_pending_attention" => true)
      )
      poll
      poll
      confirmation = @messages.last
      expect(confirmation.fetch("text")).to include("Google カレンダーで確認した現在の日時", "17:00〜17:30")
      expect(worker.status(id:).fetch("booking_change")).to include(
        "manual" => true, "actual_slot" => actual_slot, "destination" => destination,
        "owner_notice_pending_attention" => true
      )

      post("予約取消")
      poll
      expect(@operations.last).to include("request_status" => "cancellation_requested",
                                          "confirmation_message_id" => confirmation.fetch("ts"))
    end

    it "結果DMが429で明示的に拒まれたら再起動後も待ち、カレンダーを再照合して送る" do
      post("予約取消")
      poll
      poll
      allow(slack).to receive(:post_message).and_invoke(
        ->(**) { raise SlackSchedulingClient::RateLimited, "60" },
        ->(text:, block_id:, **) { post(text, user: "UBOT", block_id:) }
      )
      expect(poll).to include("retry_after" => 60)
      expect(poll).to include("cases" => [], "retry_after" => 60)

      @now += 61
      poll
      expect(@operations.count { |operation| operation["action"] == "begin_result" }).to eq(2)
      expect(@server_change.fetch("peer_delivery")).to eq("sent")
      expect(@messages.count { |message| message.fetch("text").include?("取り消しました") }).to eq(1)
    end
  end
end
