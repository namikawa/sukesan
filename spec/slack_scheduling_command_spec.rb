# frozen_string_literal: true

require "open3"
require "timeout"
require "tmpdir"

RSpec.describe "bin/sukesan-slack" do
  let(:script) { File.expand_path("../bin/sukesan-slack", __dir__) }
  let(:guard) { File.expand_path("support/protected_file_guard.rb", __dir__) }
  let(:id) { "conversation_#{'b' * 64}" }

  let(:fixture) do
    <<~RUBY
      script, json, expected_id = ARGV.shift(3)
      command_name = ARGV.first
      ENV["BUNDLE_GEMFILE"] = File.expand_path("../Gemfile", File.dirname(script))
      require "bundler/setup"
      require File.expand_path("../lib/slack_scheduling_worker", File.dirname(script))

      SlackSchedulingWorker.define_singleton_method(:from_env) do
        raise "fixture loaded worker settings for status" if command_name == "status"

        if command_name == "detail"
          record = JSON.parse(json)
          workflow = Object.new
          workflow.define_singleton_method(:followup_cases) do |&candidates|
            candidates.call(record.fetch("account")).include?(record.fetch("id")) ? [record] : []
          end
          next SlackSchedulingWorker.new(workflow:, directory: ENV.fetch("SUKESAN_SLACK_STATE_DIR"))
        end

        worker = Object.new
        worker.define_singleton_method(:booking_change_request) do |id:|
          raise "fixture received unexpected case ID" unless id == expected_id

          case result = JSON.parse(json)
          when "access_denied" then raise SlackSchedulingClient::AccessDenied, "private-scope"
          when "rate_limited" then raise SlackSchedulingClient::RateLimited, "37"
          when "unavailable" then raise SlackSchedulingWorker::Error, "private-error"
          else result
          end
        end
        worker
      end
      load script
    RUBY
  end

  def run_command(*args, response: nil, state: nil)
    Dir.mktmpdir("sukesan-slack-command") do |dir|
      state_dir = File.join(dir, "state")
      if state
        Dir.mkdir(state_dir, 0o700)
        File.write(File.join(state_dir, "#{id}.json"), JSON.generate(state), perm: 0o600)
      end
      env = { "SUKESAN_MCP_KEY_FILE" => nil, "SUKESAN_SLACK_BOT_TOKEN_FILE" => nil,
              "SUKESAN_SLACK_STATE_DIR" => state_dir, "RUBYOPT" => nil }
      command = [RbConfig.ruby, "-r", guard, "-e", fixture, "--", script, JSON.generate(response), id, *args]
      Timeout.timeout(15) { Open3.capture3(env, *command, chdir: dir) }
    end
  end

  it "ヘルプで返信待ちと予約変更のコマンドを表示する" do
    stdout, stderr, status = run_command("change-request", "--help")

    expect(status).to be_success
    expect(stdout).to include("bin/sukesan-slack waiting", "bin/sukesan-slack detail ID",
                              "bin/sukesan-slack followup ID VERSION DATETIME",
                              "bin/sukesan-slack followup ID VERSION --clear",
                              "bin/sukesan-slack change-request ID", "日程変更・取消の希望を照会")
    expect(stderr).to be_empty
  end

  it "status はワーカーの接続設定を開かず、保存済みの予約変更の状態を表示する" do
    summary = { "id" => id, "status" => "completed" }
    change = { "kind" => "cancel", "status" => "owner_review" }
    request = { "status" => "cancellation_requested" }
    state = summary.merge("booking_change" => request, "booking_change_operation" => change)
    expected = summary.merge("booking_change_status" => "cancellation_requested", "booking_change" => change)
    stdout, stderr, status = run_command("status", id, state:)

    expect(status).to be_success
    expect(JSON.parse(stdout)).to eq(expected)
    expect(stderr).to be_empty
  end

  it "detail は正本とスレッドが一致するときだけ予約変更情報を表示する" do
    thread = "1806950000.100001"
    change = { "kind" => "cancel", "status" => "ready",
               "original" => { "starts_at" => "2027-04-10T05:00:00Z", "ends_at" => "2027-04-10T05:30:00Z" } }
    summary = { "id" => id, "status" => "completed", "peer" => "UPEER" }
    state = summary.merge("account" => "slack:T123:UBOT", "thread_ts" => thread,
                          "booking_change" => { "status" => "cancellation_requested" },
                          "booking_change_operation" => change)
    detail = summary.merge("title" => "相談")
    authorized = detail.merge("account" => state.fetch("account"), "thread_id" => thread)
    full_detail = detail.merge("booking_change_status" => "cancellation_requested", "booking_change" => change)

    mismatched = authorized.merge("thread_id" => "1806950030.100001")
    [[authorized, full_detail], [mismatched, detail]].each do |record, expected|
      stdout, stderr, status = run_command("detail", id, response: record, state:)

      expect(status).to be_success
      expect(JSON.parse(stdout)).to eq(expected)
      expect(stderr).to be_empty
    end
  end

  it "案件 ID がない場合、形式が不正な場合、余計な引数がある場合は使い方を表示する" do
    [[], ["#{id}\nprivate-id"], [id, "private-id"]].each do |args|
      stdout, stderr, status = run_command("change-request", *args)

      expect(status.exitstatus).to eq(1)
      expect(stdout).to be_empty
      expect(stderr).to include("bin/sukesan-slack change-request ID")
      expect(stderr).not_to include("private-id")
    end
  end

  it "同じ案件 ID を渡し、応答を照会状態と案件 ID に限定する" do
    projected = { "id" => id, "request_status" => "cancellation_requested" }
    response = projected.merge("body" => "private-message", "event_id" => "private-event")
    stdout, stderr, status = run_command("change-request", id, response:)

    expect(status).to be_success
    expect(JSON.parse(stdout)).to eq(projected)
    expect(stderr).to be_empty
  end

  it "異なる案件 ID、定義外の状態、照会失敗には例外や内部値を表示しない" do
    wrong_id = "conversation_#{'c' * 64}"
    invalid = [{ "id" => wrong_id, "request_status" => "none" },
               { "id" => id, "request_status" => "private-state" }, "unavailable"]
    invalid.each do |response|
      stdout, stderr, status = run_command("change-request", id, response:)

      expect(status.exitstatus).to eq(1)
      expect(stdout).to be_empty
      expect(stderr).to include("変更・取消の希望を確認できませんでした")
      expect(stderr).not_to include(wrong_id, "private-state", "private-error")
    end
  end

  it "Slack のアクセス拒否と回数制限には既存の案内を表示する" do
    messages = { "access_denied" => "Slack API の認証情報と権限を確認してください。",
                 "rate_limited" => "Slack API の回数制限に達しました。37秒待ってください。" }
    messages.each do |response, message|
      stdout, stderr, status = run_command("change-request", id, response:)

      expect(status.exitstatus).to eq(1)
      expect(stdout).to be_empty
      expect(stderr.chomp).to eq(message)
    end
  end
end
