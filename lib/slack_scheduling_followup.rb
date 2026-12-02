# frozen_string_literal: true

require "securerandom"
require "time"

module SlackSchedulingFollowup # rubocop:disable Metrics/ModuleLength
  FOLLOWUP_TEXT = "ご都合のよい候補番号をお知らせください。" \
                  "別の時間帯をご希望なら『木曜午後は空いていますか？』のように、このスレッドでお尋ねください"
  INITIAL_OFFER_STATES = %w[started needs_offer offer_ready offer_sending].freeze
  MAX_RECOVERY_RATE_LIMITS = 2

  private

  def retire_followup_wait(status)
    return if status == "awaiting_reply" || awaiting_initial_post?(status)
    return if awaiting_offer_recording?(status)

    fields = %w[followup_wait waiting followup_at followup_update followup_unchecked]
    return unless @state.values_at(*fields).any?

    update(followup_wait_changes(nil, nil))
  end

  def awaiting_initial_post?(status)
    INITIAL_OFFER_STATES.include?(status) && @state.values_at("thread_ts", "offer_ts").all?(&:nil?)
  end

  def awaiting_offer_recording?(status)
    status == "offer_sending" && @state["delivery"]&.values_at("kind", "stage") == %w[offer sent]
  end

  def prepare_followup_wait
    return mark_followup_unchecked unless tracked_reply_thread?(supersede: false)

    wait = current_followup_wait
    update(restore_followup_wait(*wait)) unless followup_wait_matches?(*wait)
    mark_followup_answered if followup_reply_after?(recorded_peer_reply_ts)
    @followup_scan_started = Time.now
  end

  def current_followup_wait
    offer_ts = @state.fetch("offer_ts")
    clarification = @state["clarification_ts"]
    if timestamp(clarification)&.>(timestamp(offer_ts)) && [nil, offer_ts].include?(@state["reply_tracking_offer_ts"])
      return ["clarification", clarification]
    end

    [offer_ts == @state["thread_ts"] ? "initial_offer" : "counteroffer", offer_ts]
  end

  def new_followup_wait(kind, message_ts)
    wait = { "kind" => kind, "message_ts" => message_ts }
    deadline = followup_deadline
    inherited = kind == "initial_offer" && @state["offer_ts"].nil? && deadline &&
                timestamp(message_ts) <= deadline.to_r
    followup_wait_changes(wait, inherited ? @state["followup_at"] : nil)
  end

  def followup_wait_matches?(kind, message_ts)
    @state["followup_wait"]&.values_at("kind", "message_ts") == [kind, message_ts]
  end

  def restore_followup_wait(kind, message_ts)
    # 導入前の投稿に対する版は、返信履歴の初回確認が終わったときに発行する。
    followup_wait_changes({ "kind" => kind, "message_ts" => message_ts }, nil, version: nil)
  end

  def followup_wait_changes(wait, deadline, version: SecureRandom.uuid)
    { "followup_wait" => wait, "waiting" => nil, "followup_unchecked" => wait && !wait["answered"],
      "followup_at" => deadline, "followup_status" => nil, "followup_retry_at" => nil,
      "followup_version" => version, "followup_update" => nil }
  end

  def followup_new_version = { "followup_version" => SecureRandom.uuid, "followup_update" => nil }

  def recorded_peer_reply_ts
    reply_ts = @record.dig("reply", "message_id")
    if reply_ts && reply_ts == @state["reply_attempt_ts"]
      source_ts = @state.fetch("reply_attempt_observations", {}).keys
      return source_ts.max_by { |ts| timestamp(ts) } unless source_ts.empty?
    end

    @state["reply_through_ts"] || reply_ts
  end

  def followup_reply_after?(source_ts)
    wait = @state["followup_wait"]
    wait && !wait["answered"] && timestamp(source_ts)&.>(timestamp(wait["message_ts"]))
  end

  def observe_followup_replies(messages)
    answered = messages.any? do |message|
      followup_reply_after?(message["ts"]) && followup_peer_reply?(message)
    end
    mark_followup_answered if answered
  end

  def followup_peer_reply?(message)
    peer_thread_message?(message) && (message["subtype"] == "file_share" || human_message_subtype?(message))
  end

  def mark_followup_answered
    update(followup_wait_changes(@state.fetch("followup_wait").merge("answered" => true), nil))
  end

  def mark_followup_unchecked
    return unless followup_check_pending?
    return if @state.dig("followup_wait", "answered") || @state["followup_unchecked"]

    update("followup_unchecked" => true)
  end

  def followup_check_pending?
    return @record["status"] == "awaiting_reply" if @record

    @state.values_at("waiting", "followup_wait").any?
  end

  def confirm_followup_wait
    wait = @state["followup_wait"]
    return unless wait && !wait["answered"]

    @followup_history_checked = true
    changes = { "waiting" => wait.merge("checked_at" => Time.now.utc.iso8601), "followup_unchecked" => nil }
    changes.merge!(followup_new_version) unless @state["followup_version"]
    update(changes)
  end

  def followup_deadline
    value = @state["followup_at"]
    SchedulingTimeWindows.parse_timestamp(value) if value
  rescue ArgumentError
    nil
  end

  def send_due_followup
    return unless followup_due?

    latest = @api.get_conversation(id: @state.fetch("id"))
    return hold("conversation_mismatch") unless matching_conversation?(latest)
    return retire_followup_wait(latest["status"]) unless latest["status"] == "awaiting_reply"
    return unless latest["version"] == @record["version"] && latest.dig("offer", "message_id") == @state["offer_ts"]

    post_followup(@state.dig("waiting", "message_ts"))
  end

  def followup_due?
    return false unless @followup_history_checked && @state["status"] == "active" && @state["delivery"].nil?
    return false if @state.values_at("followup_delivery", "followup_status").any?
    return false if @state["followup_retry_at"].to_f > Time.now.to_f

    followup_deadline&.<=(@followup_scan_started)
  end

  def post_followup(message_ts)
    marker = operation_id("followup", message_ts)
    attempt = { "operation_id" => marker, "message_ts" => message_ts }
    update(followup_new_version.merge("followup_status" => "posting", "followup_delivery" => attempt))
    posted_ts = @slack.post_message(channel: @state.fetch("channel"), thread_ts: @state.fetch("thread_ts"),
                                    text: FOLLOWUP_TEXT, block_id: marker)
    finish_followup("sent") if timestamp(posted_ts)&.>(timestamp(message_ts))
  rescue SlackSchedulingClient::RateLimited => e
    defer_followup(e.retry_after || 60)
    raise
  rescue SlackSchedulingClient::AccessDenied
    finish_followup("access_denied")
  rescue SlackSchedulingClient::RequestError
    # Slack 側で投稿済みの可能性があるので、次の巡回で履歴と照合する。
    nil
  end

  def defer_followup(seconds)
    update("followup_delivery" => nil, "followup_status" => nil, "followup_retry_at" => Time.now.to_f + seconds)
  end

  def recover_pending_followup
    attempt = @state["followup_delivery"]
    return unless attempt && attempt["retry_at"].to_f <= Time.now.to_f

    recover_followup_pages(attempt)
  rescue SlackSchedulingClient::RateLimited => e
    pause_followup_recovery(e.retry_after || 60)
    raise
  rescue SlackSchedulingClient::RequestError
    finish_followup("unconfirmed")
  end

  def pause_followup_recovery(seconds)
    attempt = @state.fetch("followup_delivery")
    rate_limits = attempt.fetch("rate_limits", 0) + 1
    return finish_followup("unconfirmed") if rate_limits >= MAX_RECOVERY_RATE_LIMITS

    update("followup_delivery" => attempt.merge("rate_limits" => rate_limits, "retry_at" => Time.now.to_f + seconds))
  end

  def recover_followup_pages(attempt)
    loop do
      cursors = attempt.fetch("cursors", [])
      page = followup_history_page(attempt, cursors.last)
      matches = followup_page_matches(attempt, page.fetch("messages"))

      cursor = page.fetch("next_cursor")
      return finish_followup(matches.one? ? "sent" : "unconfirmed") unless cursor
      return finish_followup("unconfirmed") unless next_cursor?(cursors, cursor)

      attempt = attempt.merge("cursors" => cursors + [cursor], "matches" => matches, "rate_limits" => 0)
      update("followup_delivery" => attempt)
    end
  end

  def followup_history_page(attempt, cursor)
    @slack.replies(channel: @state.fetch("channel"), thread_ts: @state.fetch("thread_ts"),
                   oldest: attempt.fetch("message_ts"), cursor:, inclusive: false)
  end

  def followup_page_matches(attempt, messages)
    sources = messages.filter_map do |message|
      ts = message["ts"]
      ts if same_delivery?(message, marker: attempt.fetch("operation_id")) &&
            timestamp(ts) > timestamp(attempt.fetch("message_ts"))
    end
    (attempt.fetch("matches", []) + sources).uniq.first(2)
  end

  def finish_followup(status)
    changes = { "followup_delivery" => nil }
    changes.merge!("followup_status" => status, "followup_retry_at" => nil) if @state["followup_status"] == "posting"
    update(changes)
  end
end # rubocop:enable Metrics/ModuleLength
