# frozen_string_literal: true

require "date"
require "digest"
require "fileutils"
require "json"
require "tempfile"
require_relative "scheduling_conversation_store"
require_relative "slack_scheduling_workflow"
require_relative "slack_scheduling_worker_followup"
require_relative "ticket_status"

class SlackSchedulingWorker # rubocop:disable Metrics/ClassLength
  include Followup

  class Error < StandardError; end

  class FollowupConflict < Error; end

  class PastFollowupDeadline < Error; end

  POLL_SECONDS = 60
  CASE_STATUSES = %w[active needs_attention completed closed].freeze
  INVALID_CASE = "Slack の日程調整案件を確認できませんでした。"
  INVALID_STORAGE = "Slack の日程調整の保存先、または保存内容を確認してください。"
  UNVERIFIED_BOOKING_CHANGE = "確定した日程と Slack の変更・取消依頼を照合できませんでした。"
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
      enabled_at = booking_change_enabled_at(state)
      remaining = (state.fetch("retry_at", 0) - Time.now.to_f).ceil
      next({ "cases" => [], "retry_after" => remaining }) if remaining.positive?

      poll_cases(state.merge("booking_change_enabled_at" => enabled_at))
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

  def booking_change_request(id:)
    request_status = @workflow.booking_change_request(read_case(id))
    { "id" => id, "request_status" => request_status }
  rescue SlackSchedulingClient::RateLimited, SlackSchedulingClient::AccessDenied
    raise
  rescue SlackSchedulingClient::RequestError, SchedulingAvailabilityClient::RequestError, SlackSchedulingWorkflow::Error,
         SlackSchedulingBookingChange::Unverified
    raise Error, UNVERIFIED_BOOKING_CHANGE, cause: nil
  rescue SystemCallError, IOError, JSON::ParserError
    raise Error, INVALID_STORAGE, cause: nil
  end

  private

  def poll_state
    state = read_json("poll", missing: :missing)
    return {} if state == :missing
    return state if valid_poll_state?(state)

    raise Error, INVALID_STORAGE
  end

  def valid_poll_state?(state)
    return false unless state.is_a?(Hash)
    return false unless [nil, true, false].include?(state["booking_change_first"])
    return false unless valid_optional_field?(state, "next_booking_change_case_id", CASE_ID)
    return false unless valid_optional_field?(state, "booking_change_enabled_at", SlackSchedulingClient::TIMESTAMP)

    valid_poll_retry?(state)
  end

  def valid_poll_retry?(state)
    return state.key?("booking_change_enabled_at") unless state.key?("retry_at") || state.key?("next_case_id")

    state["retry_at"].is_a?(Numeric) && ascii_match?(CASE_ID, state["next_case_id"])
  end

  def valid_optional_field?(state, key, pattern)
    !state.key?(key) || ascii_match?(pattern, state[key])
  end

  def booking_change_enabled_at(state)
    return state["booking_change_enabled_at"] if state.key?("booking_change_enabled_at")

    now = Time.now
    enabled_at = format("%<seconds>d.%<micros>06d", seconds: now.to_i, micros: now.usec)
    write_json("poll", state.merge("booking_change_enabled_at" => enabled_at))
    enabled_at
  end

  def poll_cases(state)
    ids = case_ids
    results = []
    pause = if state.delete("booking_change_first")
              poll_booking_change_first(state, ids, results)
            else
              poll_active_first(state, ids, results)
            end
    pause || { "cases" => results }
  end

  def poll_active_first(state, ids, results)
    completed_ids = []
    poll_active_cases(state, ids, results, completed_ids:) ||
      poll_one_booking_change(state, completed_ids.sort, results, defer_on_limit: true)
  end

  def poll_booking_change_first(state, ids, results)
    # 完了案件を優先するのは一巡分。履歴取得の途中で止まっても次は通常案件から始める。
    write_json("poll", state)
    completed_ids = ids.select { |id| pollable_booking_change_id?(id) }
    poll_one_booking_change(state, completed_ids, results, defer_on_limit: false) ||
      poll_active_cases(state, ids, results, completed_ids: nil)
  end

  def pollable_booking_change_id?(id)
    pollable_booking_change?(read_case(id))
  rescue Error, SystemCallError, IOError, JSON::ParserError
    false
  end

  def poll_active_cases(state, ids, results, completed_ids:)
    ids = rotate_case_ids(ids, state["next_case_id"])
    completed_was_first = !results.empty?
    ids.each_with_index do |id, index|
      with_lock(id) { poll_active_case(id, completed_ids, results) }
    rescue SlackSchedulingClient::RateLimited => e
      following_id = ids[(index + 1) % ids.length]
      return pause_active_poll(state, results, id, following_id, e.retry_after || POLL_SECONDS, completed_was_first:)
    rescue StandardError
      results << { "id" => id, "error" => "progress_unconfirmed" }
    end
    nil
  end

  def rotate_case_ids(ids, next_case_id)
    return ids unless next_case_id

    ids.rotate(ids.bsearch_index { |id| id >= next_case_id } || 0)
  end

  def pause_active_poll(state, results, id, following_id, retry_after, completed_was_first:)
    # 巡回中に枠を使い切った場合は未処理の案件を先頭にし、先頭の案件で再び止まった場合は次に回す。
    advanced = completed_was_first || results.any? { |result| result.key?("status") }
    state["next_case_id"] = advanced ? id : following_id
    record_poll_pause(state, results, id, retry_after, booking_change_first: !completed_was_first)
  end

  def record_poll_pause(state, results, id, retry_after, booking_change_first:)
    next_case_id = state.fetch("next_case_id", id)
    write_json("poll", state.merge("next_case_id" => next_case_id, "retry_at" => Time.now.to_f + retry_after,
                                   "booking_change_first" => booking_change_first))
    results << { "id" => id, "error" => "slack_rate_limited" }
    { "cases" => results, "retry_after" => retry_after }
  end

  def poll_one_booking_change(state, ids, results, defer_on_limit:)
    id, following_id = rotate_case_ids(ids, state["next_booking_change_case_id"])
    return unless id

    advance_booking_change_cursor(state, following_id || id)
    result = with_lock(id) { poll_booking_change(id, enabled_at: state.fetch("booking_change_enabled_at")) }
    results << result if result
    nil
  rescue SlackSchedulingClient::RateLimited => e
    # 通常案件の後で枠を使い切っていたら、次の優先枠で同じ完了案件を扱う。
    state["next_booking_change_case_id"] = id if defer_on_limit
    record_poll_pause(state, results, id, e.retry_after || POLL_SECONDS, booking_change_first: defer_on_limit)
  end

  def advance_booking_change_cursor(state, next_id)
    return if state["next_booking_change_case_id"] == next_id

    state["next_booking_change_case_id"] = next_id
    write_json("poll", state)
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

  def poll_active_case(id, completed_ids, results)
    state = read_case(id)
    if state["status"] == "active"
      results << tick_case(id, from: "active", checkpoint: state)
    elsif completed_ids && pollable_booking_change?(state)
      completed_ids << id
    end
  end

  def pollable_booking_change?(state)
    return false unless state["status"] == "completed" &&
                        ascii_match?(SlackSchedulingClient::DM_ID, state["channel"]) &&
                        ascii_match?(SlackSchedulingClient::TIMESTAMP, state["thread_ts"])

    deadline = state["booking_change_poll_until"]
    deadline.nil? || (deadline.is_a?(Integer) && deadline > Time.now.to_i) || unresolved_booking_change?(state)
  end

  def unresolved_booking_change?(state)
    operation = state["booking_change_operation"]
    return false unless operation.is_a?(Hash)

    return true if SlackSchedulingBookingChange::OPERATION_STATUSES.include?(operation["status"])
    return true if operation["owner_delivery"] == "pending" || result_delivery_unfinished?(state, operation)

    confirmation = state["booking_change_result_confirmation"]
    confirmation && confirmation != state["booking_change_applied_confirmation"]
  end

  def result_delivery_unfinished?(state, operation)
    intent = state["booking_change_delivery"]
    %w[pending sending].include?(operation["peer_delivery"]) ||
      SlackSchedulingBookingChange::RETRIABLE_RESULT_HOLDS.include?(operation["result_hold_reason"]) ||
      (intent&.fetch("kind") == "result" && %w[posting sent].include?(intent["stage"]))
  end

  def poll_booking_change(id, enabled_at:)
    state = read_case(id)
    return unless pollable_booking_change?(state)

    unless state["booking_change_poll_until"]
      # 元の予約試行は、完了した案件を初めて見た時点より前に行われている。
      state = state.merge("booking_change_poll_until" => Time.now.to_i + TicketStatus::SCHEDULING_RESULT_TTL)
      write_case(id, state)
    end
    updated = @workflow.poll_booking_change(state, enabled_at:) do |replacement|
      write_case(id, replacement) if replacement != state
      state = replacement
    end
    write_case(id, updated) if updated != state
    snapshot(updated)
  rescue SlackSchedulingClient::RateLimited
    raise
  rescue StandardError
    { "id" => id, "error" => "progress_unconfirmed" }
  end

  def tick_case(id, from:, checkpoint: read_case(id))
    return unless checkpoint["status"] == from

    state = checkpoint.merge("status" => "active", "notice" => nil) if from == "needs_attention"
    updated = @workflow.tick(state || checkpoint) do |replacement|
      write_case(id, replacement)
      checkpoint = replacement
    end
    write_case(id, updated) if updated != checkpoint
    snapshot(updated)
  end

  def snapshot(state, include_booking_change: true)
    result = state.slice("id", "status", "notice")
    approval = pending_approval(state)
    result["approval"] = approval if approval
    add_booking_change_status(result, state) if state["status"] == "completed" && include_booking_change
    result
  end

  def add_booking_change_status(result, state)
    unverified = state["booking_change_unverified"] == true
    result["notice"] ||= "booking_change_unverified" if unverified
    operation = SlackSchedulingBookingChange.operation_snapshot(state["booking_change_operation"], case_id: state["id"])
    result["booking_change"] = operation if operation

    intake = state["booking_change"]
    return unless intake.is_a?(Hash) && SlackSchedulingBookingChange::REQUEST_STATUSES.include?(intake["status"])

    result["booking_change_status"] = unverified ? "needs_clarification" : intake["status"]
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

  def read_json(name, missing: nil)
    flags = File::RDONLY | File::NOFOLLOW | File::NONBLOCK
    File.open(File.join(@directory, "#{name}.json"), flags) do |file|
      validate_file!(file)
      JSON.parse(file.read)
    end
  rescue Errno::ENOENT
    missing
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
