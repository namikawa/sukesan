# frozen_string_literal: true

require "date"
require "digest"
require "fileutils"
require "json"
require "tempfile"
require_relative "scheduling_conversation_store"
require_relative "slack_scheduling_workflow"
require_relative "slack_scheduling_worker_followup"

class SlackSchedulingWorker # rubocop:disable Metrics/ClassLength
  include Followup

  class Error < StandardError; end

  class FollowupConflict < Error; end

  class PastFollowupDeadline < Error; end

  POLL_SECONDS = 60
  CASE_STATUSES = %w[active needs_attention completed closed].freeze
  INVALID_CASE = "Slack の日程調整案件を確認できませんでした。"
  INVALID_STORAGE = "Slack の日程調整の保存先、または保存内容を確認してください。"
  CASE_ID = SchedulingConversationStore::ID_PATTERN
  OPERATION_ID = SchedulingConversationStore::OPERATION_ID_PATTERN
  DATE = /\A#{SchedulingAvailabilityClient::DATE_PATTERN}\z/
  DIGEST = /\A[0-9a-f]{64}\z/

  def self.from_env(env: ENV)
    api = SchedulingAvailabilityClient.new(env:)
    slack = SlackSchedulingClient.new(env:)
    workflow = SlackSchedulingWorkflow.new(api:, slack:)
    new(workflow:, directory: state_directory(env))
  end

  def self.local_status(id: nil, env: ENV)
    new(workflow: nil, directory: state_directory(env)).status(id:)
  end

  def self.state_directory(env)
    env.fetch("SUKESAN_SLACK_STATE_DIR") { File.join(Dir.home, ".local/state/sukesan/slack") }
  end
  private_class_method :state_directory

  def initialize(workflow:, directory:)
    raise Error, INVALID_STORAGE unless directory.is_a?(String) && !directory.empty?

    @workflow = workflow
    @directory = File.expand_path(directory)
    FileUtils.mkdir_p(@directory, mode: 0o700)
    stat = File.lstat(@directory)
    raise Error, INVALID_STORAGE unless stat.directory? && owner_only?(stat, 0o700)
  rescue SystemCallError, IOError, ArgumentError
    raise Error, INVALID_STORAGE, cause: nil
  end

  def start(operation_id:, peer:, requester_name:, title:, duration_minutes:, start_date:, end_date:, followup_at: nil)
    arguments = { operation_id:, peer:, requester_name:, title:, duration_minutes:, start_date:, end_date: }
    validate_start!(arguments)
    deadline = normalize_followup_at(followup_at)
    operation = "start-#{Digest::SHA256.hexdigest(operation_id)}"
    signed = deadline ? arguments.merge(followup_at: deadline) : arguments
    signature = Digest::SHA256.hexdigest(JSON.generate(signed))
    with_lock(operation) { start_with_intent(operation, signature, arguments, deadline) }
  rescue SlackSchedulingClient::RateLimited, SlackSchedulingClient::AccessDenied
    raise
  rescue SlackSchedulingClient::RequestError, SchedulingAvailabilityClient::RequestError, SlackSchedulingWorkflow::Error
    raise Error, "案件を受け付けたか確認できませんでした。同じ操作IDと入力で再試行してください。", cause: nil
  rescue SystemCallError, IOError, JSON::ParserError
    raise Error, INVALID_STORAGE, cause: nil
  end

  def once
    with_lock("poll") do
      state = poll_state
      remaining = (state.fetch("retry_at", 0) - Time.now.to_f).ceil
      next({ "cases" => [], "retry_after" => remaining }) if remaining.positive?

      poll_cases(state["next_case_id"])
    end
  rescue SystemCallError, IOError, JSON::ParserError
    raise Error, INVALID_STORAGE, cause: nil
  end

  def run
    loop do
      result = once
      yield result if block_given?
      sleep([POLL_SECONDS, result.fetch("retry_after", 0)].max)
    end
  end

  def status(id: nil)
    return snapshot(read_case(id)) unless id.nil?

    case_ids.map do |case_id|
      snapshot(read_case(case_id))
    rescue Error, SystemCallError, IOError, JSON::ParserError
      { "id" => case_id, "error" => "state_unreadable" }
    end
  rescue SystemCallError, IOError, JSON::ParserError
    raise Error, INVALID_STORAGE, cause: nil
  end

  def resume(id:)
    validate_case_id!(id)
    with_lock(id) do
      tick_case(id, from: "needs_attention") || snapshot(read_case(id))
    end
  rescue Error, SlackSchedulingClient::RateLimited
    raise
  rescue StandardError
    raise Error, "案件の照合結果を確認できませんでした。", cause: nil
  end

  private

  def poll_state
    state = read_json("poll")
    return {} unless state
    return state if state.is_a?(Hash) && state["retry_at"].is_a?(Numeric) &&
                    ascii_match?(CASE_ID, state["next_case_id"])

    raise Error, INVALID_STORAGE
  end

  def poll_cases(next_case_id)
    ids = ordered_case_ids(next_case_id)
    results = []
    ids.each_with_index do |id, index|
      result = with_lock(id) { tick_case(id, from: "active") }
      results << result if result
    rescue SlackSchedulingClient::RateLimited => e
      following_id = ids[(index + 1) % ids.length]
      return pause_poll(results, id, following_id, e.retry_after || POLL_SECONDS)
    rescue StandardError
      results << { "id" => id, "error" => "progress_unconfirmed" }
    end
    { "cases" => results }
  end

  def ordered_case_ids(next_case_id)
    ids = case_ids
    return ids unless next_case_id

    ids.rotate(ids.bsearch_index { |id| id >= next_case_id } || 0)
  end

  def pause_poll(results, id, following_id, retry_after)
    # 巡回中に枠を使い切った場合は未処理の案件を先頭にし、先頭の案件で再び止まった場合は次に回す。
    next_case_id = results.any? { |result| result.key?("status") } ? id : following_id
    write_json("poll", { "next_case_id" => next_case_id, "retry_at" => Time.now.to_f + retry_after })
    results << { "id" => id, "error" => "slack_rate_limited" }
    { "cases" => results, "retry_after" => retry_after }
  end

  def start_with_intent(operation, signature, arguments, deadline)
    intent = read_json(operation)
    if intent
      cached = recover_start(intent, signature)
      return snapshot(cached) if cached
    else
      validate_future_followup!(deadline)
    end

    state = submit_start(operation, intent, signature, arguments)
    state = state.merge("followup_at" => deadline) if deadline
    id = state.fetch("id")
    validate_case_id!(id)
    state = with_lock(id) { initialize_case(id, state) }
    write_json(operation, { "signature" => signature, "id" => id })
    snapshot(state)
  end

  def submit_start(operation, intent, signature, arguments)
    fresh_binding = false
    @workflow.start(**arguments) do |account, key_binding|
      bind_start_intent(operation, intent, signature, account, key_binding)
      fresh_binding = intent.nil?
    end
  rescue SchedulingAvailabilityClient::ConversationHTTPError => e
    # 以前の開始 POST が成立している可能性がある場合は、今回の401でも元のキーとの紐付けを残す。
    raise unless fresh_binding && e.message == "401"

    File.unlink(File.join(@directory, "#{operation}.json"))
    File.open(@directory, &:fsync)
    raise Error, "日程調整専用キーを確認し、同じ操作IDと入力で再試行してください。", cause: nil
  end

  def recover_start(intent, signature)
    raise Error, INVALID_STORAGE unless intent.is_a?(Hash) && ascii_match?(DIGEST, intent["signature"])
    return unless intent.key?("id")

    cached, = authorized_case(intent.fetch("id"))
    validate_start_signature!(intent, signature)
    cached
  end

  def bind_start_intent(operation, intent, signature, account, key_binding)
    binding = { "account" => account, "key_binding" => key_binding }
    if intent
      raise Error, INVALID_CASE if intent.key?("binding") && intent["binding"] != binding

      validate_start_signature!(intent, signature)
    end
    write_json(operation, { "signature" => signature, "binding" => binding }) unless intent&.key?("binding")
  end

  def validate_start_signature!(intent, signature)
    raise Error, "同じ操作IDで入力を変更できません。" unless intent["signature"] == signature
  end

  def initialize_case(id, state)
    saved = read_json(id)
    unless saved
      write_case(id, state)
      return state
    end

    fields = %w[id account peer start_date end_date]
    validate_case!(id, saved)
    raise Error, INVALID_CASE unless saved.slice(*fields) == state.slice(*fields)

    saved
  end

  def tick_case(id, from:)
    checkpoint = read_case(id)
    return unless checkpoint["status"] == from

    state = checkpoint.merge("status" => "active", "notice" => nil) if from == "needs_attention"
    updated = @workflow.tick(state || checkpoint) do |replacement|
      write_case(id, replacement)
      checkpoint = replacement
    end
    write_case(id, updated) if updated != checkpoint
    snapshot(updated)
  end

  def snapshot(state)
    result = state.slice("id", "status", "notice")
    approval = pending_approval(state)
    result["approval"] = approval if approval
    result
  end

  def pending_approval(state)
    return unless state["notice"] == "owner_approval_required" && state["approval"].is_a?(Hash)

    slot = state["approval"].slice("starts_at", "ends_at")
    SchedulingTimeWindows.parse_window(slot)
    slot.merge("path" => "/admin/scheduling/conversations/#{state.fetch('id')}/approval")
  rescue ArgumentError
    nil
  end

  def case_ids
    Dir.children(@directory).sort.filter_map do |entry|
      next unless entry.end_with?(".json")

      id = entry.delete_suffix(".json")
      id if ascii_match?(CASE_ID, id)
    end
  end

  def read_case(id)
    validate_case_id!(id)
    state = read_json(id)
    validate_case!(id, state)
    state
  end

  def write_case(id, state)
    validate_case!(id, state)
    write_json(id, state)
  end

  def validate_case!(id, state)
    return if state.is_a?(Hash) && state["id"] == id && CASE_STATUSES.include?(state["status"])

    raise Error, INVALID_CASE
  end

  def validate_case_id!(id)
    raise Error, INVALID_CASE unless ascii_match?(CASE_ID, id)
  end

  def validate_start!(arguments)
    validate_identifiers!(arguments)
    validate_search!(arguments)
    return if arguments.values_at(:requester_name, :title).all? { |value| valid_title?(value) }

    raise Error, "依頼者名と件名は100文字以内で入力してください。"
  end

  def validate_identifiers!(arguments)
    raise Error, "操作IDの形式を確認してください。" unless ascii_match?(OPERATION_ID, arguments[:operation_id])
    return if ascii_match?(SlackSchedulingClient::USER_ID, arguments[:peer])

    raise Error, "相手の Slack ユーザーIDを1件指定してください。"
  end

  def validate_search!(arguments)
    duration, start_date, end_date = arguments.values_at(:duration_minutes, :start_date, :end_date)
    unless duration.is_a?(Integer) && duration.between?(15, 1440) && (duration % 15).zero?
      raise Error, "所要時間は15分の倍数で指定してください（最大1440分）。"
    end

    return if valid_date?(start_date) && valid_date?(end_date) && start_date <= end_date

    raise Error, "開始日・終了日を YYYY-MM-DD 形式で、開始日から順に指定してください。"
  end

  def valid_date?(value)
    ascii_match?(DATE, value) && Date.iso8601(value, Date::GREGORIAN)
  rescue Date::Error
    false
  end

  def valid_title?(value)
    return false unless value.is_a?(String) && value.valid_encoding?

    text = value.encode(Encoding::UTF_8)
    !text.match?(/\p{Cntrl}/) && text.strip.length.between?(1, 100)
  rescue EncodingError
    false
  end

  def ascii_match?(pattern, value) = value.is_a?(String) && value.ascii_only? && pattern.match?(value)

  def with_lock(name)
    flags = File::CREAT | File::RDWR | File::NOFOLLOW | File::NONBLOCK
    File.open(File.join(@directory, "#{name}.lock"), flags, 0o600) do |file|
      validate_file!(file)
      raise Error, INVALID_STORAGE unless file.flock(File::LOCK_EX)

      yield
    end
  end

  def read_json(name)
    flags = File::RDONLY | File::NOFOLLOW | File::NONBLOCK
    File.open(File.join(@directory, "#{name}.json"), flags) do |file|
      validate_file!(file)
      JSON.parse(file.read)
    end
  rescue Errno::ENOENT
    nil
  end

  def write_json(name, data)
    Tempfile.create(["slack-", ".tmp"], @directory) do |file|
      file.write(JSON.generate(data))
      file.fsync
      File.rename(file.path, File.join(@directory, "#{name}.json"))
    end
    File.open(@directory, &:fsync)
  end

  def validate_file!(file)
    stat = file.stat
    raise Error, INVALID_STORAGE unless stat.file? && owner_only?(stat, 0o600)
  end

  def owner_only?(stat, mode) = stat.uid == Process.euid && (stat.mode & 0o7777) == mode
end # rubocop:enable Metrics/ClassLength
