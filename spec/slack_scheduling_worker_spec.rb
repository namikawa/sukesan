# frozen_string_literal: true

require "slack_scheduling_worker"
require "tmpdir"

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

  around do |example|
    Dir.mktmpdir("sukesan-slack-worker-") do |parent|
      @directory = File.join(parent, "state")
      example.run
    end
  end

  def state_path(id) = File.join(@directory, "#{id}.json")

  def save_active
    allow(workflow).to receive(:start).with(**arguments).and_return(active)
    worker.start(**arguments)
  end

  describe "開始と保存" do
    it "受付を永続化し、開始時の名前・件名はローカルファイルへ保存しない" do
      expect(save_active).to eq(active)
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
      completed = active.merge("status" => "completed")
      allow(workflow).to receive(:tick).with(active).and_yield(completed).and_return(completed)
      worker.once

      restarted = described_class.new(workflow:, directory: @directory)
      expect(restarted.start(**arguments)).to eq(completed)
      expect(workflow).to have_received(:start).once
      expect do
        restarted.start(**arguments, end_date: "2026-12-12")
      end.to raise_error(described_class::Error, /入力を変更できません/)
    end

    it "受付の成否が不明でも期間の変更を拒否し、同じ入力で続行できる" do
      allow(workflow).to receive(:start).with(**arguments) do
        raise SchedulingAvailabilityClient::RequestError, "private response"
      end
      expect { worker.start(**arguments) }.to raise_error(described_class::Error, /同じ操作IDと入力/)
      expect(worker.status).to be_empty

      restarted = described_class.new(workflow:, directory: @directory)
      expect do
        restarted.start(**arguments, start_date: "2026-12-09")
      end.to raise_error(described_class::Error, /入力を変更できません/)
      allow(workflow).to receive(:start).with(**arguments).and_return(active)
      expect(restarted.start(**arguments)).to eq(active)
    end

    it "2つのワーカーが同じ操作を開始しても会話を一度だけ作る" do
      allow(workflow).to receive(:start).with(**arguments).and_return(active)
      first = worker
      second = described_class.new(workflow:, directory: @directory)
      threads = [first, second].map { |instance| Thread.new { instance.start(**arguments) } }
      expect(threads.map(&:value)).to eq([active, active])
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
end
