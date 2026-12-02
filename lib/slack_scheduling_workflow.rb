# frozen_string_literal: true

require "date"
require "digest"
require "json"
require_relative "scheduling_availability_client"
require_relative "scheduling_time_windows"
require_relative "slack_scheduling_booking_change_turn"
require_relative "slack_scheduling_client"
require_relative "slack_scheduling_delivery"
require_relative "slack_scheduling_followup"
require_relative "slack_scheduling_messages"
require_relative "slack_scheduling_reply"
require_relative "slack_scheduling_replies"

class SlackSchedulingWorkflow
  class Error < StandardError; end

  USER_ID = SlackSchedulingClient::USER_ID
  TEAM_ID = SlackSchedulingClient::TEAM_ID

  def initialize(api:, slack:)
    @api = api
    @slack = slack
  end

  def start(operation_id:, peer:, requester_name:, title:, duration_minutes:, start_date:, end_date:)
    validate_period!(start_date, end_date)
    auth = @slack.auth_test
    unless peer.is_a?(String) && USER_ID.match?(peer) && peer != auth["user_id"]
      raise Error, "相手にはボット自身と異なる Slack ユーザー ID を1件指定してください。"
    end

    account = self.class.account(auth)
    yield account, @api.start_key_binding(operation_id) if block_given?
    metadata = { "account" => account, "peer" => peer, "start_date" => start_date, "end_date" => end_date }
    record = @api.start_conversation(metadata.merge("operation_id" => operation_id, "requester_name" => requester_name,
                                                    "title" => title, "duration_minutes" => duration_minutes))
    id = started_id!(record, metadata)
    metadata.merge("id" => id, "status" => "active")
  end

  def tick(state, &save)
    return state unless state["status"] == "active"

    Turn.new(api: @api, slack: @slack, state:, save:).run
  end

  def followup_cases
    account = self.class.account(@slack.auth_test)
    ids = yield account
    batches = ids.empty? ? [[]] : ids.each_slice(10)
    batches.flat_map { |batch| @api.followup_cases(account:, ids: batch) }
  end

  def booking_change_request(state)
    SlackSchedulingBookingChange::Turn.new(api: @api, slack: @slack, state:).request_status
  end

  def poll_booking_change(state, enabled_at:, &save)
    SlackSchedulingBookingChange::Turn.new(api: @api, slack: @slack, state:, save:).run(enabled_at:)
  end

  def self.account(auth)
    team, user = auth.values_at("team_id", "user_id")
    raise Error, "Slack のワークスペースと送信アカウントを確認してください。" unless TEAM_ID.match?(team) && USER_ID.match?(user)

    "slack:#{team}:#{user}"
  end

  def self.matching_conversation?(record, state)
    fields = %w[id account peer start_date end_date]
    record.is_a?(Hash) && record.slice(*fields) == state.slice(*fields) && record["version"].is_a?(Integer) &&
      record["version"].positive? && (state["thread_ts"].nil? || state["thread_ts"] == record["thread_id"])
  end

  private

  def started_id!(record, metadata)
    pattern = /\A#{SchedulingAvailabilityClient::CONVERSATION_ID_PATTERN}\z/
    if record.is_a?(Hash) && record.slice(*metadata.keys) == metadata
      id = record["id"]
      return id if id.is_a?(String) && pattern.match?(id)
    end

    raise Error, "開始した日程調整の会話を照合できませんでした。"
  end

  def validate_period!(start_date, end_date)
    pattern = /\A#{SchedulingAvailabilityClient::DATE_PATTERN}\z/
    valid = [start_date, end_date].all? { |date| date.is_a?(String) && pattern.match?(date) && Date.iso8601(date) }
    return if valid && start_date <= end_date

    raise Date::Error
  rescue Date::Error
    raise Error, "開始日・終了日を YYYY-MM-DD 形式で、開始日から順に指定してください。", cause: nil
  end

  # ワーカーが案件をロックした間にのみ使う、1回分の進行状態。
  class Turn
    include SlackSchedulingDelivery
    include SlackSchedulingFollowup
    include SlackSchedulingMessages
    include SlackSchedulingReplies

    API = SchedulingAvailabilityClient
    STORED_REQUEST_ID = /\A#{API::STORED_REQUEST_ID_PATTERN}\z/

    def initialize(api:, slack:, state:, save:)
      @api = api
      @slack = slack
      @state = state
      @save = save
    end

    def run
      @auth = @slack.auth_test
      account = SlackSchedulingWorkflow.account(@auth)
      return hold("slack_account_changed", history_unchecked: true) if account != @state.fetch("account")

      @record = @api.get_conversation(id: @state.fetch("id"))
      return hold("conversation_mismatch") unless matching_conversation?(@record)

      progress_conversation
    rescue API::ConversationHTTPError => e
      mark_followup_unchecked if e.message == "401" && @record.nil?
      handle_api_error(e)
    rescue SlackSchedulingClient::AccessDenied
      hold("slack_access_denied", history_unchecked: true)
    end

    private

    def progress_conversation
      retire_followup_wait(@record["status"])
      finish_delivery_or_progress unless reconcile_reply
      @state["followup_delivery"] ? recover_pending_followup : send_due_followup
      @state
    end

    def finish_delivery_or_progress = @state["delivery"] ? finish_delivery : progress

    def progress
      case @record["status"]
      when "started", "needs_offer" then prepare_offer
      when "offer_ready" then start_delivery("offer")
      when "confirmed" then start_delivery("confirmation")
      when "awaiting_reply", "owner_approval_pending" then wait_for_reply
      when "booking_pending" then check_booking
      when "completed", "closed"
        update(reset_reply_tracking.merge("status" => @record["status"], "notice" => nil, "approval" => nil))
      else hold("untracked_state")
      end
    end

    def prepare_offer
      return if @record["thread_id"] && handle_new_replies?(supersede: true)

      windows = @record["search_windows"]
      first, last = search_period(windows)
      found = @api.search(start_date: first, end_date: last, duration_minutes: @record.fetch("duration_minutes"),
                          windows:)
      apply_offer(found)
    end

    def apply_offer(found)
      starts = found.fetch("slots").first(3).map { |slot| slot.fetch("starts_at") }
      return hold(found["unsearched_period"] ? "period_partially_searched" : "no_available_slot") if starts.empty?

      request_id = found["request_id"]
      return hold("booking_unavailable") unless request_id.is_a?(String) && STORED_REQUEST_ID.match?(request_id)

      advance("prepare_offer", { "request_id" => request_id, "selected_starts" => starts },
              operation_id: operation_id("prepare_offer", request_id))
    end

    def search_period(windows)
      return @state.fetch_values("start_date", "end_date") if windows.nil?

      # API 側のタイムゾーンによる日付ずれを含め、実際の候補は windows で限定する。
      dates = SchedulingTimeWindows.parse(windows).flatten.map { |time| time.getutc.to_date }
      [(dates.min - 1).iso8601, (dates.max + 1).iso8601]
    end

    def check_booking
      return if @state["lookup_after"].to_i > Time.now.to_i

      advance("lookup_booking")
      return unless @record["status"] == "booking_pending"

      case @record.dig("booking", "status")
      when "no_record" then resume_booking
      when "conflict" then hold(booking_conflict_notice)
      when "unknown" then update("lookup_after" => Time.now.to_i + 60, "notice" => "booking_unconfirmed")
      end
    end

    def booking_conflict_notice
      reason = @record.dig("booking", "reason")
      reason == "request_unverifiable" ? reason : "booking_conflict"
    end

    def resume_booking
      return if handle_new_replies?(supersede: true)

      advance("resume_booking")
      return unless @state["lookup_after"] || @state["notice"] || @state["approval"]

      update("lookup_after" => nil, "notice" => nil, "approval" => nil)
    end

    def wait_for_reply
      return check_approval unless @record["status"] == "awaiting_reply"

      prepare_followup_wait
      handle_new_replies?
    rescue SlackSchedulingClient::RequestError
      mark_followup_unchecked
      raise
    end

    def check_approval
      return if handle_new_replies?(supersede: true)

      changes = { "notice" => "owner_approval_required", "approval" => @record["approval"] }
      update(changes) unless @state.slice(*changes.keys) == changes
    end

    def handle_api_error(error)
      return hold("scheduling_api_rejected") if %w[400 401 403 404].include?(error.message)
      raise error unless error.message == "409" && @record
      return hold("booking_not_delegated") if error.code == "booking_not_delegated"

      latest = @api.get_conversation(id: @state.fetch("id"))
      return hold("conversation_conflict") if !matching_conversation?(latest) || latest["version"] == @record["version"]

      @state
    end

    def operation_id(*parts)
      "slack-#{Digest::SHA256.hexdigest(JSON.generate([@state.fetch('id'), *parts]))}"
    end

    def advance(action, fields = {}, operation_id: operation_id(action, @record.fetch("version")))
      operation = fields.merge("action" => action, "operation_id" => operation_id,
                               "expected_version" => @record.fetch("version"))
      result = @api.advance_conversation(id: @state.fetch("id"), operation:)
      raise Error, "日程調整の会話操作を照合できませんでした。" unless matching_conversation?(result)

      @record = result
    end

    def message_fields(message_id, thread_id: @state.fetch("thread_ts"))
      @state.slice("account", "peer").merge("thread_id" => thread_id, "message_id" => message_id)
    end

    def matching_conversation?(record)
      SlackSchedulingWorkflow.matching_conversation?(record, @state)
    end

    def hold(notice, history_unchecked: false)
      mark_followup_unchecked if history_unchecked
      update("status" => "needs_attention", "notice" => notice)
    end

    def update(changes)
      updated = @state.merge(changes)
      @save.call(updated)
      @state = updated
    end
  end
end
