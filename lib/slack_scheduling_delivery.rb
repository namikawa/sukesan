# frozen_string_literal: true

# Slack への書き込みの直前に意図を保存し、応答が不明な書き込みは履歴から照合する。
module SlackSchedulingDelivery # rubocop:disable Metrics/ModuleLength
  CHANNEL_ID = SlackSchedulingClient::DM_ID
  SEND_STATES = { "offer" => %w[offer_ready offer_sending], "confirmation" => %w[confirmed confirmation_sending],
                  "clarification" => %w[awaiting_reply awaiting_reply] }.freeze

  private

  def start_delivery(kind, reply_ts: nil, combine_replies: false, observations: nil)
    thread_ts = @state["thread_ts"]
    return hold("untracked_thread") if thread_ts != @record["thread_id"] || (thread_ts.nil? && kind != "offer")

    channel = @state["channel"] || @slack.open_dm(peer: @state.fetch("peer"))
    return hold("invalid_dm") unless CHANNEL_ID.match?(channel)

    changes = delivery_checkpoint(kind, reply_ts, combine_replies, observations)
    update(changes.merge("channel" => channel))
    finish_delivery
  end

  def delivery_checkpoint(kind, reply_ts, combine_replies, observations)
    version = @record.fetch("version")
    key = operation_id(kind, version, reply_ts)
    delivery = { "kind" => kind, "version" => version, "operation_id" => key, "stage" => "ready",
                 "offset" => @state.fetch("next_offset", 0), "combine_replies" => combine_replies }
    changes = { "delivery" => delivery }
    changes.merge!(reply_checkpoint(reply_ts, observations:)) if reply_ts
    changes
  end

  def finish_delivery
    return hold("invalid_dm") unless CHANNEL_ID.match?(@state["channel"])
    return finish_unsent_delivery if unsent_delivery_changed?

    case delivery.fetch("stage")
    when "ready" then authorize_delivery
    when "posting" then recover_delivery
    when "rate_limited" then retry_delivery
    when "sent" then record_delivery
    else hold("delivery_conflict")
    end
  end

  def authorize_delivery
    return recover_ready_delivery unless ready_to_send?
    return post_delivery if clarification?
    return if followup_before_offer?

    result = advance("begin_send", operation_id: delivery.fetch("operation_id"))
    return reauthorize_delivery if result["applied"] == false && sending?

    deliver_authorized
  end

  def recover_ready_delivery
    return reauthorize_delivery if sending?
    return recover_delivery if already_recorded?

    hold("delivery_conflict")
  end

  def retry_delivery
    return if delivery.fetch("retry_at") > Time.now.to_f

    reauthorize_delivery
  end

  def reauthorize_delivery
    return hold("delivery_conflict") unless sending?
    return post_delivery if clarification?
    return if followup_before_offer?

    advance("check_send", { "send_operation_id" => delivery.fetch("operation_id") })
    deliver_authorized
  end

  def deliver_authorized
    return finish_unsent_delivery if unsent_delivery_changed?

    sending? ? post_delivery : hold("delivery_conflict")
  end

  def unsent_delivery_changed?
    return false unless unposted_delivery?

    @record["status"] == "closed" || (@record["status"] == "needs_offer" && delivery["kind"] == "offer")
  end

  def unposted_delivery? = %w[ready rate_limited].include?(@state.dig("delivery", "stage"))

  def finish_unsent_delivery
    changes = { "delivery" => nil, "notice" => nil }
    changes.merge!(reset_reply_tracking, "status" => "closed", "approval" => nil) if @record["status"] == "closed"
    update(changes)
  end

  def followup_before_offer?
    delivery["kind"] == "offer" && @state["thread_ts"] && handle_new_replies?(supersede: true)
  end

  def post_delivery
    text = delivery_text
    save_delivery("stage" => "posting", "followup_tracked" => true)
    sent = send_to_slack(text)
    return hold("delivery_unconfirmed") unless timestamp(sent)

    finish_confirmed_post(sent)
  end

  def send_to_slack(text)
    @slack.post_message(channel: @state.fetch("channel"), text:, thread_ts: @state["thread_ts"], block_id:)
  rescue SlackSchedulingClient::RateLimited => e
    save_delivery("stage" => "rate_limited", "retry_at" => Time.now.to_f + (e.retry_after || 60))
    raise
  rescue SlackSchedulingClient::AccessDenied
    save_delivery("stage" => "ready")
    raise
  end

  def delivery_text
    case delivery.fetch("kind")
    when "offer" then SlackSchedulingReply.offer(@record, offset: delivery.fetch("offset"))
    when "confirmation" then SlackSchedulingReply.confirmation(@record)
    when "clarification" then clarification_text
    end
  end

  def clarification_text
    return SlackSchedulingReply.clarification unless delivery["combine_replies"]

    "ご希望の候補番号や日程の条件を、このスレッドで1通にまとめてお知らせください。"
  end

  def recover_delivery
    return hold("delivery_conflict") unless sending? || already_recorded?

    scan = scan_messages(block_id) do |message|
      { "ts" => message["ts"], "source_ts" => message["ts"] } if same_delivery?(message)
    end
    return unless scan

    matches = scan.fetch("matches")
    return hold("delivery_unconfirmed") unless matches.size == 1

    finish_confirmed_post(matches.first.fetch("ts"))
  end

  def finish_confirmed_post(sent)
    return record_clarification(sent) if clarification?

    save_sent_delivery(sent)
    record_delivery
  end

  def save_sent_delivery(sent)
    changes = { "delivery" => delivery.merge("stage" => "sent", "message_ts" => sent) }
    changes.merge!(posted_followup_wait(offer_wait_kind, sent)) if delivery["kind"] == "offer"
    update(changes)
  end

  def posted_followup_wait(kind, sent)
    return {} if followup_wait_matches?(kind, sent)

    delivery["followup_tracked"] == true ? new_followup_wait(kind, sent) : restore_followup_wait(kind, sent)
  end

  def offer_wait_kind = @state["offer_ts"] ? "counteroffer" : "initial_offer"

  def same_delivery?(message, marker: block_id)
    return false unless ordinary_message?(message) && message["edited"].nil? && bot_author?(message) &&
                        timestamp(message["ts"])
    return false unless delivery_thread?(message)

    marked_delivery?(message["blocks"], marker)
  end

  def marked_delivery?(blocks, marker)
    blocks.is_a?(Array) && blocks.any? { |block| block.is_a?(Hash) && block["block_id"] == marker }
  end

  def delivery_thread?(message)
    thread_ts = @state["thread_ts"]
    if thread_ts
      message["thread_ts"] == thread_ts && timestamp(message["ts"]) > timestamp(thread_ts)
    else
      message["thread_ts"].nil? || message["thread_ts"] == message["ts"]
    end
  end

  def bot_author?(message)
    bot = @auth["bot_id"]
    return false if bot && message["bot_id"] && bot != message["bot_id"]

    user = message["user"]
    user ? user == @auth.fetch("user_id") : bot && bot == message["bot_id"]
  end

  def record_delivery
    sent = delivery.fetch("message_ts")
    return record_clarification(sent) if clarification?

    thread_id = @state["thread_ts"] || sent
    record_sent(sent, thread_id) if sending?
    return hold("delivery_conflict") unless recorded_as?(thread_id, sent)

    finish_recording(sent, thread_id)
  end

  def record_clarification(sent)
    return hold("delivery_conflict") unless ready_to_send?
    return hold("delivery_unconfirmed") unless timestamp(sent)

    changes = { "delivery" => nil, "notice" => nil, "clarification_ts" => sent }
    update(posted_followup_wait("clarification", sent).merge(changes))
  end

  def record_sent(sent, thread_id)
    key = delivery.fetch("operation_id")
    fields = message_fields(sent, thread_id:).merge("send_operation_id" => key)
    advance("record_sent", fields, operation_id: operation_id("record_sent", key))
  end

  def finish_recording(sent, thread_id)
    return finish_offer_recording(sent, thread_id) if delivery.fetch("kind") == "offer"

    update(reset_reply_tracking.merge("status" => "completed", "delivery" => nil, "notice" => nil))
  end

  def finish_offer_recording(sent, thread_id)
    offset = delivery.fetch("offset")
    count = @record.dig("offer", "slots").size
    # 再提案の投稿までに届いた返信を既読にしない。
    after_ts = @state["after_ts"] || @state["offer_ts"] || sent
    changes = { "thread_ts" => thread_id, "offer_ts" => sent, "after_ts" => after_ts, "offer_offset" => offset,
                "next_offset" => offset + count, "delivery" => nil, "notice" => nil, "reply_tracking_offer_ts" => sent }
    update(reset_reply_tracking.merge(posted_followup_wait(offer_wait_kind, sent), changes))
  end

  def recorded_as?(thread_id, sent)
    return false unless @record["thread_id"] == thread_id

    if delivery.fetch("kind") == "offer"
      @record["status"] == "awaiting_reply" && @record.dig("offer", "message_id") == sent
    else
      @record["status"] == "completed" && @record["confirmation_message_id"] == sent
    end
  end

  def already_recorded?
    ts = delivery.fetch("kind") == "offer" ? @record.dig("offer", "message_id") : @record["confirmation_message_id"]
    !clarification? && timestamp(ts) && recorded_as?(@state["thread_ts"] || ts, ts)
  end

  def ready_to_send?
    @record["status"] == SEND_STATES.fetch(delivery.fetch("kind")).first &&
      @record["version"] == delivery["version"]
  end

  def sending?
    return ready_to_send? if clarification?

    @record.values_at("status", "send_operation_id", "version") ==
      [SEND_STATES.fetch(delivery.fetch("kind")).last, delivery.fetch("operation_id"), delivery.fetch("version") + 1]
  end

  def block_id = delivery.fetch("operation_id")
  def delivery = @state.fetch("delivery")
  def clarification? = delivery.fetch("kind") == "clarification"
  def save_delivery(changes) = update("delivery" => delivery.merge(changes))
end # rubocop:enable Metrics/ModuleLength
