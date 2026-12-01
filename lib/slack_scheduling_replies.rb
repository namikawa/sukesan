# frozen_string_literal: true

module SlackSchedulingReplies # rubocop:disable Metrics/ModuleLength
  private

  def handle_new_replies?(supersede: false)
    unless tracked_reply_thread?(supersede:)
      hold("untracked_offer")
      return true
    end

    scan = reply_scan
    return true unless scan

    apply_reply_scan?(scan, supersede:)
  end

  def apply_reply_scan?(scan, supersede:)
    issue = reply_scan_issue(scan)
    if issue
      hold(issue)
      return true
    end
    restore_reply_tracking(scan) if restoring_reply_tracking?

    matches = reply_matches(scan)
    if matches.empty? && !scan.fetch("early_references").empty?
      update(reply_observation_checkpoint(scan.fetch("reply_versions")))
      return true
    end
    return reconfirm_agreement?(scan, supersede:) if reconfirmation_required?(scan, supersede:)

    process_replies(matches, supersede:, observations: scan.fetch("reply_versions"))
    true
  end

  def reply_scan_issue(scan)
    return "booking_reply_unverified" if agreement_pending? && !scan["agreement"]

    "reply_edit_unverified" if reply_matches(scan).any? { |message| message["unverified_edit"] }
  end

  def reply_scan
    frontier = reply_watermark
    sources = reply_sources
    sources << agreement_ts if timestamp(agreement_ts)
    oldest = [frontier, *sources].min_by { |value| timestamp(value) }
    context = [@record.fetch("version"), *@state.values_at("offer_ts", "offer_offset", "clarification_ts"), frontier]
    scan_messages("reply", oldest:, inclusive: sources.include?(oldest), context:) do |message|
      reply_summary(message, frontier)
    end
  end

  def reply_sources
    sources = reply_observations.keys
    latest = @record.dig("reply", "message_id")
    sources |= [latest] if timestamp(latest)
    sources |= [@state.fetch("offer_ts")] if restoring_reply_tracking?
    sources
  end

  def restoring_reply_tracking?
    offer = @state.fetch("offer_ts")
    return false if @state["reply_tracking_offer_ts"] == offer

    timestamp(@state["clarification_ts"])&.>(timestamp(offer))
  end

  def restore_reply_tracking(scan)
    versions = scan.fetch("restored_reply_versions", {})
    update("reply_tracking_offer_ts" => @state.fetch("offer_ts"),
           "reply_observations" => reply_observations.merge(versions))
  end

  def agreement_ts
    @record.dig("reply", "message_id") if agreement_pending?
  end

  def agreement_pending?
    %w[booking_pending owner_approval_pending].include?(@record["status"])
  end

  def reply_scan_candidate(scan)
    matches = reply_matches(scan)
    return scan["agreement"] if matches.empty?
    return unless matches.size == 1

    match = matches.first
    match if booking_reply?(match.fetch("parsed")) || single_decline?(scan)
  end

  def single_decline?(scan)
    matches = reply_matches(scan)
    matches.size == 1 && matches.first.dig("parsed", "reply_kind") == "declined"
  end

  def reconfirmation_required?(scan, supersede:)
    matches = reply_matches(scan)
    return true if matches.empty?

    agreement = scan["agreement"]
    return false unless agreement

    agreement_edit_conflicts?(agreement, matches.first) ||
      (clarification_needed?(matches, supersede:) && !current_agreement?(agreement))
  end

  def agreement_edit_conflicts?(agreement, latest)
    return false unless agreement["edited"]

    agreement["unverified_edit"] || timestamp(agreement.fetch("ts")) >= timestamp(latest.fetch("ts"))
  end

  def reply_matches(scan) = scan.fetch("decision_matches")

  def tracked_reply_thread?(supersede:)
    timestamp(@state["thread_ts"]) && timestamp(@state["offer_ts"]) &&
      SlackSchedulingClient::DM_ID.match?(@state["channel"]) &&
      (supersede || @record.dig("offer", "message_id") == @state["offer_ts"])
  end

  def reply_watermark
    initial = @state["after_ts"] || @state.fetch("offer_ts")
    last = @state["reply_through_ts"] || @state["last_reply_ts"]
    record_ts = @record.dig("reply", "message_id") unless @state["reply_through_ts"]
    [initial, last, record_ts].select { |value| timestamp(value) }.max_by { |value| timestamp(value) }
  end

  def reply_observations
    observations = @state.fetch("reply_observations") do
      last = @state["last_reply_ts"]
      last ? { last => nil } : {}
    end
    offer = @state["offer_ts"]
    return observations if @state["reply_tracking_offer_ts"] == offer

    instant = timestamp(offer)
    observations.select { |source_ts, _| timestamp(source_ts)&.>(instant) }
  end

  def reply_summary(message, frontier)
    return unless peer_reply?(message)

    source_ts = message["ts"]
    instant = timestamp(source_ts)
    return unless instant

    reply = observed_reply(message, source_ts, instant)
    return reply.merge("agreement" => true) if source_ts == agreement_ts

    classify_reply(reply, instant, frontier)
  end

  def classify_reply(reply, instant, frontier)
    return reply.merge("before_clarification" => true) if instant > timestamp(frontier) && early_reply?(reply, instant)
    return reply if instant > timestamp(frontier) || revised_observation?(reply)

    return reply.merge("prior" => true) if reply_observations.key?(reply.fetch("source_ts"))

    restore_reply_observation(reply, instant) if restoring_reply_tracking?
  end

  def restore_reply_observation(reply, instant)
    return unless instant > timestamp(@state.fetch("offer_ts"))

    restored = reply.merge("restored" => true)
    return restored if restored_reply_changed?(reply)

    restored.merge("prior" => true)
  end

  def restored_reply_changed?(reply)
    return false unless reply["edited"]

    reply["unverified_edit"] || timestamp(reply.fetch("revision")) > timestamp(@state["clarification_ts"])
  end

  def early_reply?(reply, instant)
    sent_at = timestamp(@state["clarification_ts"])
    return false unless sent_at && instant <= sent_at

    parsed = reply.fetch("parsed")
    booking_reply?(parsed) || parsed["reply_kind"] == "declined"
  end

  def peer_reply?(message)
    ordinary_message?(message) && message["user"] == @state["peer"] &&
      message.values_at("bot_id", "app_id").all?(&:nil?) && message["thread_ts"] == @state["thread_ts"] &&
      human_message_subtype?(message)
  end

  def human_message_subtype?(message)
    subtype = message["subtype"]
    return true if subtype.nil?

    subtype != "bot_message" && message["text"].is_a?(String) && !message["text"].empty?
  end

  def observed_reply(message, source_ts, instant)
    return edited_reply(message, source_ts, instant) if message["edited"]

    parsed = message["subtype"] ? SlackSchedulingReply::CLARIFICATION : parse_message(message["text"], instant)
    { "ts" => source_ts, "source_ts" => source_ts, "parsed" => parsed }
  end

  def edited_reply(message, source_ts, instant)
    edit = message["edited"]
    revision = edit["ts"] if edit.is_a?(Hash)
    revision = nil unless timestamp(revision)&.>(instant)
    { "ts" => revision || source_ts, "source_ts" => source_ts, "revision" => revision, "edited" => true,
      "unverified_edit" => revision.nil?, "parsed" => SlackSchedulingReply::CLARIFICATION }
  end

  def revised_observation?(reply)
    source = reply.fetch("source_ts")
    return false unless reply["edited"] && reply_observations.key?(source)

    reply["unverified_edit"] || reply["revision"] != reply_observations[source]
  end

  def parse_message(text, instant)
    count = @record.dig("offer", "slots").size
    reply = SlackSchedulingReply.parse(text, now: Time.at(instant), slot_count: count,
                                             offset: @state.fetch("offer_offset"))
    return SlackSchedulingReply::CLARIFICATION if instant < timestamp(@state["offer_ts"]) && booking_reply?(reply)

    reply
  end

  def process_replies(messages, supersede:, observations:)
    reply_ts, reply = messages.first.fetch_values("ts", "parsed")
    reply = SlackSchedulingReply::CLARIFICATION if clarification_needed?(messages, supersede:)
    apply_reply(reply, reply_ts, multiple: messages.size > 1, supersede:, observations:)
  end

  def clarification_needed?(messages, supersede:)
    reply = messages.first.fetch("parsed")
    messages.size > 1 || reply["reply_kind"] == "clarification" || (supersede && booking_reply?(reply))
  end

  def apply_reply(reply, reply_ts, multiple:, supersede:, observations:)
    clarification = reply["reply_kind"] == "clarification"
    if clarification && !supersede
      return start_delivery("clarification", reply_ts:, combine_replies: multiple, observations:)
    end
    return hold("owner_approval_period_unavailable") unless legacy_period_allows?(reply)

    mode = multiple ? "combined" : "single" if clarification
    submit_reply(reply, reply_ts, supersede:, clarification: mode, observations:)
  end

  def reconfirm_agreement?(scan, supersede:)
    return false unless agreement_pending?

    actual = scan.fetch("agreement")
    return false if current_agreement?(actual)

    if actual["unverified_edit"]
      hold("reply_edit_unverified")
      return true
    end

    observations = scan.fetch("reply_versions")
    clarification = reply_matches(scan).empty? ? "single" : "combined"
    submit_reply(SlackSchedulingReply::CLARIFICATION, actual.fetch("source_ts"), supersede:, clarification:,
                                                                                 observations:, reconfirm: true)
    true
  end

  def current_agreement?(agreement)
    !agreement["edited"] && same_agreement?(agreement.fetch("parsed"))
  end

  def same_offer_as_agreement?
    source_offer = @record.dig("reply", "in_reply_to")
    offer = @state["offer_ts"]
    offset = @state["offer_offset"]
    offer == source_offer && offer == @record.dig("offer", "message_id") && offset.is_a?(Integer) && offset >= 0
  end

  def same_agreement?(parsed)
    return false unless booking_reply?(parsed) && same_offer_as_agreement?

    selected = @record.fetch("reply").slice("selected_position", "windows")
    return parsed == selected unless parsed.key?("windows") && selected.key?("windows")

    SchedulingTimeWindows.parse(parsed.fetch("windows")).uniq.sort ==
      SchedulingTimeWindows.parse(selected.fetch("windows")).uniq.sort
  rescue ArgumentError
    false
  end

  def observed_versions(messages)
    messages.to_h { |message| [message.fetch("source_ts"), message["revision"]] }
  end

  def submit_reply(reply, reply_ts, supersede:, clarification:, observations:, reconfirm: false)
    action = supersede ? "supersede_reply" : "receive_reply"
    fields = reply_message_fields(reply, reply_ts, supersede:)
    return unless fields

    key = reply_operation_id(action, reply_ts, reconfirm:)
    update("reply_attempt_ts" => reply_ts, "reply_clarification" => clarification,
           "reply_attempt_observations" => observations, "reply_reconfirmation" => reconfirm)
    advance(action, fields, operation_id: key)
    reconcile_reply
  end

  def reply_message_fields(reply, reply_ts, supersede:)
    fields = message_fields(reply_ts).merge(reply, "in_reply_to" => @state.fetch("offer_ts"))
    return fields unless @record["status"] == "offer_sending"

    if unposted_offer? && sending? && supersede
      fields.merge("send_operation_id" => delivery.fetch("operation_id"))
    else
      hold("delivery_conflict")
      nil
    end
  end

  def reply_operation_id(action, reply_ts, reconfirm:)
    return operation_id(action, reply_ts) unless reconfirm

    operation_id("reconfirm_reply", @state.fetch("offer_ts"), agreement_ts, reply_ts)
  end

  def reconcile_reply
    ts = @state["reply_attempt_ts"]
    return unless ts && @record.dig("reply", "message_id") == ts
    return unless reconfirmed_reply?

    if @state["reply_clarification"] && @record["status"] == "awaiting_reply"
      start_delivery("clarification", reply_ts: ts, combine_replies: @state["reply_clarification"] == "combined")
      return true
    end

    changes = reply_checkpoint(ts)
    changes["delivery"] = nil if unposted_offer?
    update(changes)
    false
  end

  def reconfirmed_reply?
    !@state["reply_reconfirmation"] ||
      (@record["status"] == "awaiting_reply" && @record.dig("reply", "reply_kind") == "clarification")
  end

  def booking_reply?(reply) = !reply.key?("reply_kind")

  def unposted_offer? = @state.dig("delivery", "kind") == "offer" && unposted_delivery?

  def reply_checkpoint(reply_ts, observations: nil)
    observations ||= @state["reply_attempt_observations"]
    changes = { "reply_attempt_ts" => nil, "reply_attempt_observations" => nil, "reply_reconfirmation" => nil,
                "reply_clarification" => nil, "last_reply_ts" => reply_ts, "approval" => nil, "notice" => nil }
    observations ? changes.merge(reply_observation_checkpoint(observations)) : changes
  end

  def reply_observation_checkpoint(observations)
    sources = [reply_watermark, *observations.keys]
    known = reply_observations.merge(observations).reject { |_, revision| revision == false }
    { "reply_through_ts" => sources.max_by { |value| timestamp(value) }, "reply_observations" => known }
  end

  def reset_reply_tracking = { "reply_observations" => {}, "clarification_ts" => nil, "reply_tracking_offer_ts" => nil }

  def legacy_period_allows?(reply)
    @record.key?("start_date") || !booking_reply?(reply)
  end
end
