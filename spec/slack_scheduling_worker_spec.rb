# frozen_string_literal: true

require "slack_scheduling_worker"
require "tmpdir"
require "open3"

RSpec.describe SlackSchedulingWorker do
  let(:workflow) { instance_double(SlackSchedulingWorkflow) }
  let(:worker) { described_class.new(workflow:, directory: @directory) }
  let(:id) { "conversation_#{'a' * 64}" }
  let(:second_id) { "conversation_#{'b' * 64}" }
  let(:arguments) do
    { operation_id: "meeting", peer: "UPEER", requester_name: "依頼者", title: "定例相談", duration_minutes: 30,
      start_date: "2026-12-08", end_date: "2026-12-11" }
  end
  let(:active) do
    { "id" => id, "account" => "slack:T123:UBOT", "peer" => arguments[:peer], "status" => "active",
      "start_date" => arguments[:start_date], "end_date" => arguments[:end_date] }
  end
  let(:started) { active.slice("id", "status") }

  around do |example|
    Dir.mktmpdir("sukesan-slack-worker-") do |parent|
      @directory = File.join(parent, "state")
      example.run
    end
  end

  def state_path(id) = File.join(@directory, "#{id}.json")

  def intent_path = state_path("start-#{Digest::SHA256.hexdigest(arguments.fetch(:operation_id))}")

  def save_active
    allow(workflow).to receive(:start).with(**arguments).and_return(active)
    worker.start(**arguments)
  end

  def authorize_started_case
    allow(workflow).to receive(:followup_cases) do |&candidate_ids|
      ids = candidate_ids.call(active.fetch("account"))
      ids.include?(id) ? [active.slice("id", "account", "peer").merge("status" => "started")] : []
    end
  end

  def fail_start(error)
    allow(workflow).to receive(:start).with(**arguments)
                                      .and_yield(active.fetch("account"), "c" * 64).and_raise(error)
  end

  def run_cli(*)
    script = File.expand_path("../bin/sukesan-slack", __dir__)
    guard = File.expand_path("support/protected_file_guard.rb", __dir__)
    env = { "SUKESAN_SLACK_STATE_DIR" => @directory, "SUKESAN_MCP_KEY_FILE" => nil, "SUKESAN_MCP_API_SCHEME" => "http",
            "SUKESAN_MCP_API_PORT" => "invalid",
            "SUKESAN_SLACK_BOT_TOKEN_FILE" => nil, "RUBYOPT" => nil }
    Open3.capture3(env, RbConfig.ruby, "-r", guard, script, *)
  end

  describe "開始と保存" do
    it "受付を永続化し、開始時の名前・件名はローカルファイルへ保存しない" do
      expect(save_active).to eq(started)
      expect(File.stat(@directory).mode & 0o777).to eq(0o700)
      Dir.children(@directory).each do |file|
        path = File.join(@directory, file)
        expect(File.stat(path).mode & 0o777).to eq(0o600)
        expect(File.read(path)).not_to include(arguments[:requester_name], arguments[:title])
      end

      expect(described_class.new(workflow:, directory: @directory).status(id:)).to eq("id" => id, "status" => "active")
    end

    it "同じ操作IDと入力での開始は既存の進行状態を返す" do
      save_active
      authorize_started_case
      completed = active.merge("status" => "completed")
      allow(workflow).to receive(:tick).with(active).and_yield(completed).and_return(completed)
      worker.once

      restarted = described_class.new(workflow:, directory: @directory)
      expect(restarted.start(**arguments)).to eq(completed.slice("id", "status"))
      expect(workflow).to have_received(:start).once
      expect do
        restarted.start(**arguments, end_date: "2026-12-12")
      end.to raise_error(described_class::Error, /入力を変更できません/)
    end

    it "受付の成否が不明でも期間の変更を拒否し、同じ入力で続行できる" do
      allow(workflow).to receive(:start) do |&bind|
        bind.call(active.fetch("account"), "c" * 64)
        raise SchedulingAvailabilityClient::RequestError, "private response"
      end
      expect { worker.start(**arguments) }.to raise_error(described_class::Error, /同じ操作IDと入力/)
      expect(worker.status).to be_empty

      restarted = described_class.new(workflow:, directory: @directory)
      expect do
        restarted.start(**arguments, start_date: "2026-12-09")
      end.to raise_error(described_class::Error, /入力を変更できません/)
      allow(workflow).to receive(:start).with(**arguments)
                                        .and_yield(active.fetch("account"), "c" * 64).and_return(active)
      expect(restarted.start(**arguments)).to eq(started)
    end

    it "初回の開始 POST に401が返った場合はキーを替えて同じ操作IDを使える" do
      intent_present_at_sync = []
      allow_any_instance_of(File).to receive(:fsync).and_wrap_original do |sync|
        intent_present_at_sync << File.exist?(intent_path) if sync.receiver.path == @directory
        sync.call
      end
      fail_start(SchedulingAvailabilityClient::ConversationHTTPError.new("401"))
      expect { worker.start(**arguments) }.to raise_error(described_class::Error, /専用キーを確認/)
      expect(File).not_to exist(intent_path)
      expect(intent_present_at_sync).to eq([true, false])

      allow(workflow).to receive(:start).with(**arguments)
                                        .and_yield(active.fetch("account"), "d" * 64).and_return(active)
      expect(worker.start(**arguments)).to eq(started)
    end

    it "初回の401で開始記録を削除した後の同期に失敗したら保存先のエラーを返す" do
      expect(DurableFile).to receive(:delete).with(intent_path).and_call_original
      allow_any_instance_of(File).to receive(:fsync).and_wrap_original do |sync|
        raise Errno::EIO if sync.receiver.path == @directory && !File.exist?(intent_path)

        sync.call
      end
      fail_start(SchedulingAvailabilityClient::ConversationHTTPError.new("401"))
      expect { worker.start(**arguments) }.to raise_error(described_class::Error, described_class::INVALID_STORAGE)
      expect(File).not_to exist(intent_path)
    end

    it "初回の受付結果が不明なら再試行で401が返っても紐付けを維持する" do
      fail_start(SchedulingAvailabilityClient::RequestError.new)
      expect { worker.start(**arguments) }.to raise_error(described_class::Error, /同じ操作IDと入力/)
      intent = File.read(intent_path)

      fail_start(SchedulingAvailabilityClient::ConversationHTTPError.new("401"))
      expect { worker.start(**arguments) }.to raise_error(described_class::Error, /同じ操作IDと入力/)
      expect(File.read(intent_path)).to eq(intent)

      allow(workflow).to receive(:start).with(**arguments)
                                        .and_yield(active.fetch("account"), "d" * 64).and_return(active)
      expect { worker.start(**arguments) }.to raise_error(described_class::Error, described_class::INVALID_CASE)
    end

    it "紐付け導入前に結果が不明となった操作の再試行でも、401で記録を取り除かない" do
      worker
      signature = Digest::SHA256.hexdigest(JSON.generate(arguments))
      File.write(intent_path, JSON.generate("signature" => signature), perm: 0o600)

      fail_start(SchedulingAvailabilityClient::ConversationHTTPError.new("401"))
      expect { worker.start(**arguments) }.to raise_error(described_class::Error, /同じ操作IDと入力/)
      binding = { "account" => active.fetch("account"), "key_binding" => "c" * 64 }
      expect(JSON.parse(File.read(intent_path))).to eq("signature" => signature, "binding" => binding)
    end

    it "新規の紐付けの保存結果を確かめられなかったときは後から401でも紐付けを維持する" do
      expect(DurableFile).to receive(:replace).with(intent_path, kind_of(String)).and_call_original
      allow_any_instance_of(File).to receive(:fsync).and_wrap_original do |sync|
        raise IOError if sync.receiver.path == @directory

        sync.call
      end
      fail_start(SchedulingAvailabilityClient::ConversationHTTPError.new("401"))
      expect { worker.start(**arguments) }.to raise_error(described_class::Error, described_class::INVALID_STORAGE)
      intent = File.read(intent_path)

      expect { worker.start(**arguments) }.to raise_error(described_class::Error, /同じ操作IDと入力/)
      expect(File.read(intent_path)).to eq(intent)
    end

    it "2つのワーカーが同じ操作を開始しても会話を一度だけ作る" do
      allow(workflow).to receive(:start).with(**arguments).and_return(active)
      authorize_started_case
      first = worker
      second = described_class.new(workflow:, directory: @directory)
      threads = [first, second].map { |instance| Thread.new { instance.start(**arguments) } }
      expect(threads.map(&:value)).to eq([started, started])
      expect(workflow).to have_received(:start).once
    end

    it "日付、時間、相手ID、入力文字列を API に渡す前に検証する" do
      expect(workflow).not_to receive(:start)
      [arguments.merge(start_date: "2026-02-30"), arguments.merge(end_date: "2026-12-01"),
       arguments.merge(duration_minutes: 16), arguments.merge(peer: "UPEER,UANOTHER"),
       arguments.merge(title: " "), arguments.merge(requester_name: "依頼者\n改行")].each do |invalid|
        expect { worker.start(**invalid) }.to raise_error(described_class::Error)
      end
    end

    it "既存の公開ディレクトリの権限を変えずに拒否する" do
      Dir.mkdir(@directory, 0o755)
      expect { worker }.to raise_error(described_class::Error)
      expect(File.stat(@directory).mode & 0o777).to eq(0o755)
    end
  end

  describe "CLI のローカル診断" do
    it "キーや接続先の設定がなくても一覧と個別の進行状況・承認情報を読める" do
      worker
      slot = { "starts_at" => "2026-12-14T05:00:00Z", "ends_at" => "2026-12-14T05:30:00Z" }
      pending = active.merge("notice" => "owner_approval_required", "approval" => slot, "title" => "非公開の件名")
      File.write(state_path(id), JSON.generate(pending), perm: 0o600)
      expected = started.merge("notice" => "owner_approval_required",
                               "approval" => slot.merge("path" => "/admin/scheduling/conversations/#{id}/approval"))

      [[[], [expected]], [[id], expected]].each do |ids, response|
        stdout, stderr, exit_status = run_cli("status", *ids)
        expect(exit_status).to be_success
        expect(stderr).to be_empty
        expect(JSON.parse(stdout)).to eq(response)
      end
    end

    it "公開されている保存先やファイルから状態を返さない" do
      worker
      File.write(state_path(id), JSON.generate(active), perm: 0o600)

      { state_path(id) => 0o644, @directory => 0o755 }.each do |path, mode|
        File.chmod(mode, path)
        stdout, stderr, exit_status = run_cli("status", id)
        expect(exit_status).not_to be_success
        expect(stdout).to be_empty
        expect(stderr).to include(described_class::INVALID_STORAGE)
      end
    end

    it "保存先が未作成なら空の一覧を返し、詳細と再開には接続設定が必要なままにする" do
      stdout, stderr, exit_status = run_cli("status")
      expect(exit_status).to be_success
      expect(stderr).to be_empty
      expect(JSON.parse(stdout)).to eq([])
      expect(File.stat(@directory).mode & 0o777).to eq(0o700)

      %w[detail resume].each do |command|
        _, stderr, exit_status = run_cli(command, id)
        expect(exit_status).not_to be_success
        expect(stderr).to include("SUKESAN_MCP_API_PORT")
      end
    end
  end

  describe "進行と再開" do
    it "送信直前の記録を保存し、エラーの詳細を出さず別案件を処理する" do
      save_active
      other = active.merge("id" => second_id)
      allow(workflow).to receive(:start).with(**arguments, operation_id: "another").and_return(other)
      worker.start(**arguments, operation_id: "another")
      checkpoint = active.merge("delivery" => { "stage" => "posting", "operation_id" => "original-delivery" })
      allow(workflow).to receive(:tick).with(active) do |&save|
        save.call(checkpoint)
        raise SlackSchedulingClient::RequestError, "Slack DM の私的な本文"
      end
      done = other.merge("status" => "completed")
      allow(workflow).to receive(:tick).with(other).and_return(done)

      expect(worker.once).to eq("cases" => [{ "id" => id, "error" => "progress_unconfirmed" },
                                            { "id" => second_id, "status" => "completed" }])
      expect(JSON.parse(File.read(state_path(id)))).to eq(checkpoint)
    end

    it "保留した送信を同じ会話と操作を使って照合する" do
      save_active
      delivery = { "stage" => "posting", "operation_id" => "original-delivery" }
      held = active.merge("status" => "needs_attention", "notice" => "delivery_unconfirmed", "delivery" => delivery)
      allow(workflow).to receive(:tick).with(active).and_return(held)
      worker.once
      expect(worker.once).to eq("cases" => [])

      reactivated = held.merge("status" => "active", "notice" => nil)
      resumed = reactivated.merge("delivery" => nil)
      allow(workflow).to receive(:tick).with(reactivated).and_yield(resumed).and_return(resumed)
      restarted = described_class.new(workflow:, directory: @directory)
      expect(restarted.resume(id:)).to eq("id" => id, "status" => "active", "notice" => nil)
      expect(workflow).to have_received(:start).once
    end

    it "明示再開の照合中に通信エラーになっても保留を維持する" do
      save_active
      held = active.merge("status" => "needs_attention", "notice" => "delivery_unconfirmed")
      allow(workflow).to receive(:tick).with(active).and_return(held)
      worker.once
      allow(workflow).to receive(:tick).with(held.merge("status" => "active", "notice" => nil))
                                       .and_raise(SlackSchedulingClient::RequestError)

      expect { worker.resume(id:) }.to raise_error(described_class::Error, /照合結果/)
      expect(worker.status(id:)).to eq("id" => id, "status" => "needs_attention", "notice" => "delivery_unconfirmed")
    end

    it "承認待ちの候補日時と、案件 ID を使った管理画面への相対パスを返す" do
      save_active
      slot = { "starts_at" => "2026-12-14T05:00:00Z", "ends_at" => "2026-12-14T05:30:00Z" }
      pending = active.merge("notice" => "owner_approval_required",
                             "approval" => slot.merge("path" => "/private", "message_id" => "123.123456"))
      allow(workflow).to receive(:tick).with(active).and_return(pending)

      worker.once
      expected = pending.slice("id", "status", "notice")
                        .merge("approval" => slot.merge("path" => "/admin/scheduling/conversations/#{id}/approval"))
      expect(worker.status(id:)).to eq(expected)
      expect(worker.status).to eq([expected])

      completed = pending.merge("status" => "completed", "notice" => nil)
      allow(workflow).to receive(:tick).with(pending).and_return(completed)
      worker.once
      expect(worker.status(id:)).to eq(completed.slice("id", "status", "notice"))
    end

    it "通常の間隔以上の Retry-After を次の巡回まで待つ" do
      save_active
      allow(workflow).to receive(:tick).with(active).and_raise(SlackSchedulingClient::RateLimited.new("120"))
      expect(worker).to receive(:sleep).with(120).and_throw(:stop)
      poll = nil

      catch(:stop) { worker.run { |result| poll = result } }
      expect(poll).to eq("retry_after" => 120, "cases" => [{ "id" => id, "error" => "slack_rate_limited" }])
    end

    it "再起動後も待機期限を守り、巡回途中または先頭で429になった案件を公平に進める" do
      save_active
      other = active.merge("id" => second_id)
      allow(workflow).to receive(:start).with(**arguments, operation_id: "another").and_return(other)
      worker.start(**arguments, operation_id: "another")
      limited = SlackSchedulingClient::RateLimited.new("60")
      now = Time.at(1_760_000_000)
      allow(Time).to receive(:now) { now }
      attempts = []
      allow(workflow).to receive(:tick).with(active) do
        attempts << id
        raise limited if attempts.count(id) > 1

        active
      end
      allow(workflow).to receive(:tick).with(other) do
        attempts << second_id
        raise limited if attempts.count(second_id) == 1

        other
      end

      worker.once # 先頭の案件が枠を使い、次の案件で429。
      restarted = described_class.new(workflow:, directory: @directory)
      expect(restarted.once).to eq("cases" => [], "retry_after" => 60)

      3.times do
        now += 60
        restarted.once
      end
      expect(attempts).to eq([id, second_id, second_id, id, id, second_id, id])
    end

    it "途中のファイルが壊れていても別の案件の状態を返す" do
      save_active
      File.write(state_path(second_id), "broken", perm: 0o600)

      expect(worker.status).to eq([{ "id" => id, "status" => "active" },
                                   { "id" => second_id, "error" => "state_unreadable" }])
      expect { worker.status(id: "../unknown") }.to raise_error(described_class::Error)
    end
  end

  describe "認証で巡回が止まった後の返信待ち" do
    let(:identity) { { "team_id" => "T123", "user_id" => "UBOT", "bot_id" => "BBOT" } }
    let(:slack) { instance_double(SlackSchedulingClient) }
    let(:api) { instance_double(SchedulingAvailabilityClient) }
    let(:workflow) { SlackSchedulingWorkflow.new(api:, slack:) }
    let(:account) { active.fetch("account") }
    let(:thread_ts) { "1796774400.100001" }
    let(:check_time) { Time.at(Rational(thread_ts) + 10).utc }
    let(:version) { "a" * 32 }
    let(:record) do
      active.merge("status" => "awaiting_reply", "version" => 4, "thread_id" => thread_ts,
                   "title" => arguments.fetch(:title), "offer" => { "message_id" => thread_ts })
    end

    before do
      worker
      restore_poll_access
      allow(Time).to receive(:now).and_return(check_time)
      allow(slack).to receive(:replies).with(channel: "D123", thread_ts:, oldest: thread_ts, cursor: nil,
                                             inclusive: false).and_return("messages" => [], "next_cursor" => nil)
      allow(api).to receive(:followup_cases).with(account:, ids: [id])
                                            .and_return([record.merge("offer_message_id" => thread_ts)])
    end

    def restore_poll_access
      allow(slack).to receive(:auth_test).and_return(identity)
      allow(api).to receive(:get_conversation).with(id:).and_return(record)
    end

    def store_wait(answered: false)
      wait = { "kind" => "initial_offer", "message_ts" => thread_ts, "answered" => answered }
      state = active.merge("thread_ts" => thread_ts, "offer_ts" => thread_ts, "channel" => "D123",
                           "reply_tracking_offer_ts" => thread_ts, "reply_observations" => {},
                           "followup_wait" => wait, "followup_version" => version)
      File.write(state_path(id), JSON.generate(state), perm: 0o600)
    end

    shared_examples "返信待ちの確認状況を保持する" do
      it "認証が戻っても未確認と表示し、再開で履歴を確認できた時点で解消する" do
        store_wait
        worker.once
        expect(worker.followup_detail(id:)).to include("checked_at" => check_time.iso8601, "version" => version)
        fail_poll
        worker.once
        restore_poll_access

        last_check = { "checked_at" => check_time.iso8601, "version" => version }
        expect(worker.waiting_cases).to match("cases" => [a_hash_including(last_check)], "incomplete" => true)
        expect(worker.followup_detail(id:)).to include(last_check.merge("incomplete" => true, "notice" => notice))
        expect(slack).to have_received(:replies).once

        resumed_at = check_time + 60
        allow(Time).to receive(:now).and_return(resumed_at)
        expect(worker.resume(id:)).to include("status" => "active")
        refreshed = { "checked_at" => resumed_at.iso8601, "version" => version }
        expect(worker.waiting_cases).to match("cases" => [a_hash_including(refreshed)], "incomplete" => false)
        expect(worker.followup_detail(id:)).to include(refreshed)
        expect(worker.followup_detail(id:)).not_to have_key("incomplete")
        expect(slack).to have_received(:replies).twice
      end

      it "回答済みの案件を未確認にしない" do
        store_wait(answered: true)
        fail_poll
        worker.once
        restore_poll_access

        expect(worker.waiting_cases).to eq("cases" => [], "incomplete" => false)
        detail = worker.followup_detail(id:)
        expect(detail).to include("notice" => notice)
        expect(detail).not_to have_key("incomplete")
        expect(JSON.parse(File.read(state_path(id)))).not_to have_key("followup_unchecked")
        expect(slack).not_to have_received(:replies)
      end
    end

    context "別の Bot に変わった場合" do
      let(:notice) { "slack_account_changed" }

      def fail_poll
        allow(slack).to receive(:auth_test).and_return(identity.merge("user_id" => "UOTHER"))
      end

      include_examples "返信待ちの確認状況を保持する"
    end

    context "案件の取得で401を受けた場合" do
      let(:notice) { "scheduling_api_rejected" }

      def fail_poll
        allow(api).to receive(:get_conversation).with(id:)
                                                .and_raise(SchedulingAvailabilityClient::ConversationHTTPError, "401")
      end

      include_examples "返信待ちの確認状況を保持する"
    end
  end
end
