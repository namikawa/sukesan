# frozen_string_literal: true

require "slack_scheduling_worker"
require "tmpdir"

RSpec.describe SlackSchedulingWorker, "所有者用の返信待ち操作" do
  let(:id) { "conversation_#{'a' * 64}" }
  let(:identity) { { "team_id" => "T123", "user_id" => "UBOT" } }
  let(:account) { "slack:T123:UBOT" }
  let(:slack) { instance_double(SlackSchedulingClient, auth_test: identity) }
  let(:api) { instance_double(SchedulingAvailabilityClient, start_key_binding: "c" * 64) }
  let(:workflow) { SlackSchedulingWorkflow.new(api:, slack:) }
  let(:worker) { described_class.new(workflow:, directory: @directory) }
  let(:arguments) do
    { operation_id: "meeting", peer: "UPEER", requester_name: "依頼者", title: "定例相談", duration_minutes: 30,
      start_date: "2027-04-06", end_date: "2027-04-09" }
  end
  let(:state) do
    { "id" => id, "account" => account, "peer" => arguments[:peer], "status" => "active",
      "start_date" => arguments[:start_date], "end_date" => arguments[:end_date] }
  end
  let(:record) do
    state.slice("id", "account", "peer").merge("title" => arguments[:title], "status" => "started")
  end
  let(:offer_ts) { "1806950000.100001" }
  let(:checked_at) { "2027-04-06T00:00:00Z" }
  let(:deadline) { "2027-04-06T15:00:00+09:00" }
  let(:normalized_deadline) { "2027-04-06T06:00:00Z" }
  let(:waiting) do
    state.merge("thread_ts" => offer_ts, "offer_ts" => offer_ts,
                "waiting" => { "kind" => "initial_offer", "message_ts" => offer_ts, "checked_at" => checked_at })
  end
  let(:awaiting) do
    record.merge("status" => "awaiting_reply", "thread_id" => offer_ts, "offer_message_id" => offer_ts)
  end

  around do |example|
    Dir.mktmpdir("sukesan-slack-followup-") do |parent|
      @directory = File.join(parent, "state")
      example.run
    end
  end

  before { allow(Time).to receive(:now).and_return(Time.iso8601(checked_at)) }

  def path(identifier) = File.join(@directory, "#{identifier}.json")

  def store_case(saved)
    worker
    File.write(path(saved.fetch("id")), JSON.generate(saved), perm: 0o600)
  end

  def allow_cases(*rows)
    allow(api).to receive(:followup_cases) do |account:, ids:|
      rows.select { |row| row["account"] == account && ids.include?(row["id"]) }
    end
  end

  def allow_start
    attributes = record.slice("account").merge(arguments.transform_keys(&:to_s))
    allow(api).to receive(:start_conversation).with(attributes).and_return(record.merge(attributes))
  end

  def worker_with_key(key)
    key_path = File.join(File.dirname(@directory), "test-key")
    File.write(key_path, key, perm: 0o600)
    client = SchedulingAvailabilityClient.new(env: { "SUKESAN_MCP_KEY_FILE" => key_path })
    described_class.new(workflow: SlackSchedulingWorkflow.new(api: client, slack:), directory: @directory)
  end

  it "候補が空でも専用キーとBotを認証し、接続失敗は空の一覧と区別する" do
    expect(api).to receive(:followup_cases).with(account:, ids: []).and_return([])
    expect(worker.waiting_cases).to eq("cases" => [], "incomplete" => false)
    expect(slack).to have_received(:auth_test).once

    allow(api).to receive(:followup_cases).and_raise(SchedulingAvailabilityClient::RequestError, "private error")
    expect { worker.waiting_cases }.to raise_error(described_class::Error, /接続と認証/)
  end

  it "10件ずつ照会し、終了済みと別Botを候補から外し、別キーの情報を返さない" do
    identifiers = Array.new(12) { |number| format("conversation_%064x", number) }
    identifiers.each { |identifier| store_case(waiting.merge("id" => identifier)) }
    store_case(waiting.merge("status" => "closed"))
    foreign_id = "conversation_#{'f' * 64}"
    store_case(waiting.merge("id" => foreign_id, "account" => "slack:T123:UOTHER"))
    expect(api).to receive(:followup_cases).with(account:, ids: identifiers.first(10))
                                           .and_return([awaiting.merge("id" => identifiers.first)])
    expect(api).to receive(:followup_cases).with(account:, ids: identifiers.last(2)).and_return([])

    result = worker.waiting_cases
    expect(result).to match(
      "cases" => [{
        "id" => identifiers.first, "status" => "active", "peer" => "UPEER", "title" => arguments[:title],
        "waiting_kind" => "initial_offer", "waiting_since" => Time.at(1_806_950_000).utc.iso8601,
        "checked_at" => checked_at, "followup_status" => "unset", "followup_at" => nil,
        "version" => a_string_matching(/\A[0-9a-f]+\z/)
      }],
      "incomplete" => false
    )
  end

  it "許可が取れた旧案件の未確認だけを一覧に反映し、読み取り操作で保存しない" do
    store_case(waiting.except("waiting"))
    allow_cases(awaiting)
    original = File.read(path(id))
    expect(worker.waiting_cases).to eq("cases" => [], "incomplete" => true)
    expect(worker.followup_detail(id:)).to include("incomplete" => true, "title" => arguments[:title])
    expect(File.read(path(id))).to eq(original)
    expect(Dir.children(@directory)).to eq(["#{id}.json"])

    allow_cases
    expect(worker.waiting_cases).to eq("cases" => [], "incomplete" => false)
    expect { worker.followup_detail(id:) }.to raise_error(described_class::Error, described_class::INVALID_CASE)
  end

  it "初回、再提案、聞き返しの実投稿直後に期限を変更・解除でき、履歴確認前は一覧に載せない" do
    subsequent_ts = "1806950300.100001"
    %w[initial_offer counteroffer clarification].each do |kind|
      offer = kind == "counteroffer" ? subsequent_ts : offer_ts
      clarification = (subsequent_ts if kind == "clarification")
      origin = { "kind" => kind, "message_ts" => clarification || offer }
      pending = waiting.except("waiting").merge("offer_ts" => offer, "clarification_ts" => clarification,
                                                "followup_wait" => origin, "followup_unchecked" => true,
                                                "followup_at" => normalized_deadline, "followup_version" => "posted")
      store_case(pending)
      allow_cases(awaiting.merge("offer_message_id" => offer))

      detail = worker.followup_detail(id:)
      expect(detail).to include("waiting_kind" => kind, "followup_at" => normalized_deadline, "incomplete" => true)
      expect(detail.fetch("waiting_since")).to eq(Time.at(Rational(origin.fetch("message_ts"))).utc.iso8601)
      expect(detail).not_to have_key("checked_at")
      expect(worker.waiting_cases).to eq("cases" => [], "incomplete" => true)

      changed = worker.set_followup(id:, version: detail.fetch("version"), followup_at: "2027-04-07T06:00:00Z")
      expect(changed).to include("followup_at" => "2027-04-07T06:00:00Z", "incomplete" => true)
      expect(changed).not_to have_key("checked_at")
      cleared = worker.set_followup(id:, version: changed.fetch("version"), followup_at: nil)
      expect(cleared).to include("followup_status" => "unset", "followup_at" => nil)

      saved = JSON.parse(File.read(path(id)))
      store_case(saved.merge("waiting" => origin.merge("checked_at" => checked_at), "followup_unchecked" => nil))
      expect(worker.followup_detail(id:)).to include("checked_at" => checked_at)
      expect(worker.set_followup(id:, version: changed.fetch("version"), followup_at: nil)).to eq(cleared)
    end
  end

  it "確定した投稿でも現在の候補との不一致や返信済みがあれば期限を設定できない" do
    origin = waiting.fetch("waiting").except("checked_at")
    pending = waiting.except("waiting").merge(
      "followup_wait" => origin, "followup_unchecked" => true, "followup_version" => "posted"
    )
    store_case(pending)
    allow_cases(awaiting)
    version = worker.followup_detail(id:).fetch("version")

    allow_cases(awaiting.merge("offer_message_id" => "1806950300.100001"))
    expect(worker.followup_detail(id:)).not_to have_key("version")
    expect { worker.set_followup(id:, version:, followup_at: deadline) }
      .to raise_error(described_class::FollowupConflict)

    store_case(pending.merge("followup_wait" => origin.merge("answered" => true), "followup_unchecked" => false))
    allow_cases(awaiting)
    expect(worker.followup_detail(id:)).not_to have_key("version")
    expect { worker.set_followup(id:, version:, followup_at: deadline) }
      .to raise_error(described_class::FollowupConflict)
  end

  it "記録応答を失った候補は、開始時のキー・Botと現在のスレッドおよび候補が一致するときだけ扱う" do
    receipt = state.merge(
      "channel" => "D123", "delivery" => { "kind" => "offer", "stage" => "sent", "message_ts" => offer_ts },
      "followup_wait" => { "kind" => "initial_offer", "message_ts" => offer_ts },
      "followup_version" => "posted-version"
    )
    store_case(receipt)
    allow_cases(awaiting)
    expect(worker.followup_detail(id:)).to include("version" => "posted-version", "incomplete" => true)

    allow_cases(awaiting.merge("thread_id" => "1806950300.100001"))
    expect(worker.followup_detail(id:)).not_to have_key("version")
    expect do
      worker.set_followup(id:, version: "posted-version", followup_at: deadline)
    end.to raise_error(described_class::FollowupConflict)

    allow_cases
    expect { worker.followup_detail(id:) }.to raise_error(described_class::Error, described_class::INVALID_CASE)

    allow_cases(awaiting)
    store_case(receipt.except("followup_wait", "followup_version"))
    expect(worker.followup_detail(id:)).not_to have_key("version")
  end

  it "投稿権限エラーを表示し、新しい期限で再開または解除できる" do
    denied = waiting.merge("followup_status" => "access_denied", "followup_at" => "2027-04-05T06:00:00Z")
    store_case(denied)
    allow_cases(awaiting)
    detail = worker.followup_detail(id:)
    expect(detail).to include("followup_status" => "access_denied")
    expect(worker.waiting_cases.fetch("cases")).to eq([detail])

    version = detail.fetch("version")
    restarted = worker.set_followup(id:, version:, followup_at: deadline)
    expect(restarted).to include("followup_status" => "scheduled", "followup_at" => normalized_deadline)
    expect(JSON.parse(File.read(path(id))).fetch("followup_status")).to be_nil
    expect(worker.set_followup(id:, version:, followup_at: normalized_deadline)).to eq(restarted)

    store_case(denied.merge("followup_version" => "denied-again"))
    expect(worker.set_followup(id:, version: "denied-again", followup_at: nil))
      .to include("followup_status" => "unset", "followup_at" => nil)
    expect(JSON.parse(File.read(path(id))).fetch("followup_status")).to be_nil
  end

  it "返信済みと承認待ちを一覧に含めず、承認が必要な案件の詳細は確認できる" do
    answered = waiting.except("waiting").merge("followup_wait" => { "answered" => true })
    store_case(answered)
    allow_cases(awaiting)
    expect(worker.waiting_cases).to eq("cases" => [], "incomplete" => false)

    approval = { "starts_at" => "2027-04-07T05:00:00Z", "ends_at" => "2027-04-07T05:30:00Z" }
    store_case(answered.merge("notice" => "owner_approval_required", "approval" => approval))
    allow_cases(awaiting.merge("status" => "owner_approval_pending"))
    expect(worker.waiting_cases).to eq("cases" => [], "incomplete" => false)
    expect(worker.followup_detail(id:)).to include(
      "status" => "active", "notice" => "owner_approval_required",
      "approval" => approval.merge("path" => "/admin/scheduling/conversations/#{id}/approval")
    )
  end

  it "既に返信を受けた案件は投稿権限エラーで止まっても未確認として表示しない" do
    answered = waiting.except("waiting").merge(
      "followup_wait" => { "answered" => true }, "status" => "needs_attention", "notice" => "slack_access_denied"
    )
    store_case(answered)
    allow_cases(awaiting)

    expect(worker.waiting_cases).to eq("cases" => [], "incomplete" => false)
    expect(worker.followup_detail(id:)).to include("notice" => "slack_access_denied")
    expect(worker.followup_detail(id:)).not_to have_key("incomplete")
  end

  it "開始時の期限を正規化し、開始再試行は過去になっても後の変更を保つ" do
    allow_start
    allow_cases(record)
    expect(worker.start(**arguments, followup_at: deadline)).to eq("id" => id, "status" => "active")
    pending = worker.followup_detail(id:)
    expect(pending).to include("waiting_kind" => "initial_post_pending", "followup_at" => normalized_deadline)

    changed = worker.set_followup(id:, version: pending.fetch("version"), followup_at: "2027-04-07T06:00:00Z")
    allow(Time).to receive(:now).and_return(Time.iso8601("2027-04-07T00:00:00Z"))
    expect(worker.start(**arguments, followup_at: normalized_deadline)).to eq("id" => id, "status" => "active")
    expect(worker.followup_detail(id:)).to eq(changed)
    expect { worker.start(**arguments) }.to raise_error(described_class::Error, /入力を変更できません/)
    expect(api).to have_received(:start_conversation).once
    expect(File.read(path(id))).not_to include(arguments[:title], arguments[:requester_name])
  end

  it "期限を省いた旧受付と明示的に期限を省略した再試行を同じ操作として再認可する" do
    store_case(state)
    operation = "start-#{Digest::SHA256.hexdigest(arguments.fetch(:operation_id))}"
    previous = { "signature" => Digest::SHA256.hexdigest(JSON.generate(arguments)), "id" => id }
    File.write(path(operation), JSON.generate(previous), perm: 0o600)
    allow_cases(record)

    expect(worker.start(**arguments, followup_at: nil)).to eq("id" => id, "status" => "active")
    expect do
      worker.start(**arguments, followup_at: deadline)
    end.to raise_error(described_class::Error, /入力を変更できません/)
    allow_cases
    expect do
      worker.start(**arguments, followup_at: deadline)
    end.to raise_error(described_class::Error, described_class::INVALID_CASE)
    expect { worker.start(**arguments) }.to raise_error(described_class::Error, described_class::INVALID_CASE)
  end

  it "開始APIの応答が途切れた後にキーやBotが変わると再送せず、元の環境では再試行できる" do
    key = "a" * 64
    url = "http://127.0.0.1:3000/api/v1/scheduling/conversations"
    attributes = arguments.transform_keys(&:to_s).merge("account" => account)
    start_call = stub_request(:post, url).with(headers: { "Authorization" => "Bearer #{key}" }, body: attributes)
    start_call.to_timeout.then.to_return(status: 200, body: JSON.generate(record.merge(attributes)))
    first = worker_with_key(key)
    expect { first.start(**arguments) }.to raise_error(described_class::Error, /同じ操作IDと入力/)
    operation = "start-#{Digest::SHA256.hexdigest(arguments.fetch(:operation_id))}"
    intent = File.read(path(operation))
    expect(JSON.parse(intent)).to match(
      "signature" => a_string_matching(/\A[0-9a-f]{64}\z/),
      "binding" => { "account" => account, "key_binding" => a_string_matching(/\A[0-9a-f]{64}\z/) }
    )
    expect(intent).not_to include(key)
    expect { worker_with_key("b" * 64).start(**arguments) }
      .to raise_error(described_class::Error, described_class::INVALID_CASE)

    allow(slack).to receive(:auth_test).and_return(identity.merge("user_id" => "UOTHER"))
    expect { worker_with_key(key).start(**arguments) }
      .to raise_error(described_class::Error, described_class::INVALID_CASE)
    expect(start_call).to have_been_requested.once
    expect(File.read(path(operation))).to eq(intent)

    allow(slack).to receive(:auth_test).and_return(identity)
    expect(worker_with_key(key).start(**arguments)).to eq("id" => id, "status" => "active")
    expect(start_call).to have_been_requested.twice
  end

  it "案件IDのない旧開始記録を従来の署名で再試行できる" do
    store_case(state)
    operation = "start-#{Digest::SHA256.hexdigest(arguments.fetch(:operation_id))}"
    signature = Digest::SHA256.hexdigest(JSON.generate(arguments))
    File.write(path(operation), JSON.generate("signature" => signature), perm: 0o600)
    allow_start

    expect(worker.start(**arguments)).to eq("id" => id, "status" => "active")
    expect(JSON.parse(File.read(path(operation)))).to eq("signature" => signature, "id" => id)
  end

  it "新規受付では過去や不正形式の期限を保存せず、Slack とAPIに接続しない" do
    invalid = ["2027-04-05T23:59:59Z", "2027-02-30T06:00:00Z", "2027-04-06T15:00:00", "2027-04-06T15:00:00.1Z"]
    invalid.each do |followup_at|
      expect { worker.start(**arguments, followup_at:) }.to raise_error(described_class::Error, /期限/)
    end
    expect(slack).not_to have_received(:auth_test)
    expect(Dir.children(@directory).grep(/\.json\z/)).to be_empty
  end

  it "更新の再試行は期限切れや確認時刻の変更を経ても、保存済みの結果を返す" do
    store_case(waiting)
    allow_cases(awaiting)
    version = worker.followup_detail(id:).fetch("version")
    original = worker.set_followup(id:, version:, followup_at: deadline)
    expect(original).to include("followup_at" => normalized_deadline, "followup_status" => "scheduled")
    saved = JSON.parse(File.read(path(id)))
    store_case(saved.merge("waiting" => saved.fetch("waiting").merge("checked_at" => "2027-04-06T06:01:00Z")))
    allow(Time).to receive(:now).and_return(Time.iso8601("2027-04-06T06:02:00Z"))
    expect(worker.set_followup(id:, version:, followup_at: normalized_deadline)).to eq(original)
    expect do
      worker.set_followup(id:, version: original.fetch("version"), followup_at: deadline)
    end.to raise_error(described_class::Error, /未来/)

    cleared = worker.set_followup(id:, version: original.fetch("version"), followup_at: nil)
    expect(cleared).to include("followup_at" => nil, "followup_status" => "unset")
    expect do
      worker.set_followup(id:, version:, followup_at: deadline)
    end.to raise_error(described_class::FollowupConflict, /再照会/)
    expect(worker.set_followup(id:, version: cleared.fetch("version"), followup_at: "2027-04-07T06:00:00Z"))
      .to include("followup_status" => "scheduled")
  end

  it "初回の投稿や後続の返信で失効した照合値では更新できない" do
    store_case(state)
    allow_cases(record)
    pending = worker.followup_detail(id:).fetch("version")
    store_case(waiting)
    allow_cases(awaiting)
    expect { worker.set_followup(id:, version: pending, followup_at: deadline) }
      .to raise_error(described_class::FollowupConflict)

    version = worker.followup_detail(id:).fetch("version")
    allow_cases(awaiting.merge("status" => "needs_offer"))
    expect { worker.set_followup(id:, version:, followup_at: deadline) }
      .to raise_error(described_class::FollowupConflict)
    expect(worker.waiting_cases).to eq("cases" => [], "incomplete" => false)
  end

  it "一度も投稿していない状態での候補の準備し直しを初回投稿待ちとして扱う" do
    store_case(state)
    allow_cases(record.merge("status" => "needs_offer"))
    pending = worker.followup_detail(id:)

    expect(pending).to include("waiting_kind" => "initial_post_pending")
    expect(worker.set_followup(id:, version: pending.fetch("version"), followup_at: deadline))
      .to include("followup_at" => normalized_deadline)
  end

  it "巡回が同じ案件の送信開始を保存し終わってから更新を判定する" do
    store_case(waiting)
    allow_cases(awaiting)
    version = worker.followup_detail(id:).fetch("version")
    started = Queue.new
    release = Queue.new
    allow(workflow).to receive(:tick).with(waiting) do |&save|
      started << true
      release.pop
      posting = waiting.merge("followup_version" => "new_version", "followup_status" => "posting")
      save.call(posting)
      posting
    end
    polling = Thread.new { worker.once }
    started.pop
    update = Thread.new do
      expect do
        worker.set_followup(id:, version:, followup_at: deadline)
      end.to raise_error(described_class::FollowupConflict)
    end
    release << true
    polling.value
    update.value
    expect(worker.waiting_cases.fetch("cases").first).to include("followup_status" => "posting")
  end
end
