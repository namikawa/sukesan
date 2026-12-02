# frozen_string_literal: true

# 取得位置と判定結果だけを保存し、途中の回数制限や再起動から取得を再開する。
module SlackSchedulingMessages # rubocop:disable Metrics/ModuleLength
  private

  def scan_messages(kind, oldest: nil, inclusive: false, context: nil, &)
    format = kind == "reply" ? 9 : 2
    query = @state.slice("channel", "thread_ts").merge("format" => format, "kind" => kind, "oldest" => oldest,
                                                       "inclusive" => inclusive, "context" => context)
    scan = previous_message_scan(query)
    scan = read_message_pages(scan, &) unless scan["complete"]
    return unless scan

    scan = verify_reply_scan(scan, &) if kind == "reply"
    return unless scan

    clear_message_scan
    scan
  rescue SlackSchedulingClient::InvalidCursor
    stop_message_scan("slack_history_cursor_expired")
  end

  def previous_message_scan(query)
    scan = @state["message_scan"]
    if scan&.fetch("query") == query
      return scan.merge("continued" => true, "retry_tail" => interrupted_reply_tail?(scan))
    end

    { "query" => query, "cursors" => [], "matches" => [], "latest_ts" => query["oldest"] }
  end

  def interrupted_reply_tail?(scan)
    # 続きのカーソルに中断中の投稿が含まれるとは限らない。
    scan["range"] && !scan["complete"] && !scan.fetch("cursors").empty?
  end

  def read_message_pages(scan, &)
    loop do
      scan = next_message_page(scan, &)
      return scan if scan.nil? || scan["complete"]

      update("message_scan" => scan)
    end
  end

  def next_message_page(scan, &)
    query = scan.fetch("range", scan.fetch("query"))
    cursors = scan.fetch("cursors")
    page = message_page(query, cursors.last)
    scan = observe_message_page(scan, page, &)
    cursor = page.fetch("next_cursor")
    return scan.merge("complete" => true) unless cursor
    return stop_message_scan("slack_history_incomplete") unless next_cursor?(cursors, cursor)

    scan.merge("cursors" => cursors + [cursor])
  end

  def observe_message_page(scan, page, &)
    messages = page.fetch("messages")
    observe_followup_replies(messages) if scan.fetch("query")["kind"] == "reply"
    observations = messages.filter_map(&)
    scan = scan.merge("latest_ts" => latest_message_ts(scan, messages),
                      "fresh_sources" => observations.map { |entry| entry.fetch("source_ts") })
    summarize_message_observations(scan, observations)
  end

  def summarize_message_observations(scan, observations)
    if scan.fetch("query")["kind"] == "reply"
      replies = observations.reject { |entry| entry["prior"] }
      files, regular = replies.partition { |message| message["file_only"] }
      return summarize_reply_observations(remember_latest_file_reply(scan, files), regular)
    end

    scan.merge("matches" => merge_message_matches(scan.fetch("matches"), observations))
  end

  def summarize_reply_observations(scan, new_replies)
    agreements, replies = new_replies.partition { |message| message["agreement"] }
    early, ordinary = replies.partition { |message| message["before_clarification"] }
    scan = scan.merge("matches" => merge_message_matches(scan.fetch("matches"), ordinary),
                      "agreement" => agreements.last || scan["agreement"])
    remember_reply_versions(remember_early_replies(scan, early), new_replies)
  end

  def remember_latest_file_reply(scan, files)
    return scan if files.empty?

    latest = [*files.reverse, scan["latest_file_reply"]].compact.max_by { |reply| timestamp(reply.fetch("source_ts")) }
    scan.merge("latest_file_reply" => latest)
  end

  def remember_early_replies(scan, replies)
    return scan if replies.empty?

    agreements, declines = replies.partition { |message| booking_reply?(message.fetch("parsed")) }
    latest = merge_message_matches([scan["early_agreement"]].compact, agreements).first
    scan.merge("early_agreement" => latest,
               "early_declines" => merge_message_matches(scan.fetch("early_declines", []), declines))
  end

  def remember_reply_versions(scan, replies)
    # 判断に使う2件とは別に、一緒に処理した全投稿を既読にする。
    scan.merge("reply_versions" => scan.fetch("reply_versions", {}).merge(observed_versions(replies)))
  end

  def latest_message_ts(scan, messages)
    [scan["latest_ts"], *messages.map { |message| message["ts"] }].compact.max_by { |value| timestamp(value) }
  end

  def verify_reply_scan(scan, &)
    scan = scan_reply_tail(scan, &) if catch_up_replies?(scan)
    return unless scan

    scan = include_file_followup(resolve_early_replies(scan))
    scan = verify_reply_references(scan, &)
    return unless scan

    scan = verify_agreement_for_decline(scan, &)
    return unless scan

    verify_reply_candidate(scan, &)
  end

  def verify_agreement_for_decline(scan, &)
    agreement = scan["agreement"]
    return scan unless single_decline?(scan) && agreement && !fresh_reply_source?(scan, agreement)

    verify_reply_source(scan, agreement, &)
  end

  def verify_reply_candidate(scan, &)
    candidate = reply_scan_candidate(scan)
    return scan unless candidate
    return scan if fresh_reply_source?(scan, candidate)

    verify_reply_source(scan, candidate, &)
  end

  def fresh_reply_source?(scan, reply) = scan.fetch("fresh_sources").include?(reply.fetch("source_ts"))

  def resolve_early_replies(scan)
    early_agreement = scan["early_agreement"]
    declines = scan.fetch("early_declines", [])
    newer, older = declines.partition { |reply| !earlier_than_agreement?(reply, early_agreement) }
    matches = merge_message_matches(scan.fetch("matches"), newer)
    references = older.empty? ? [] : [early_agreement, *older]
    scan.merge("decision_matches" => matches, "early_references" => references)
  end

  def include_file_followup(scan)
    attachment = scan["latest_file_reply"]
    return scan unless attachment && attachment_after_agreement?(attachment, scan)

    matches = merge_message_matches(reply_matches(scan), [attachment])
    remember_reply_versions(scan.merge("decision_matches" => matches), [attachment])
  end

  def attachment_after_agreement?(attachment, scan)
    choices = reply_matches(scan).select { |reply| booking_reply?(reply.fetch("parsed")) }
    posted_at = timestamp(attachment.fetch("source_ts"))
    [scan["agreement"], *choices].compact.any? { |choice| timestamp(choice.fetch("source_ts")) < posted_at }
  end

  def earlier_than_agreement?(reply, agreement)
    agreement && timestamp(reply.fetch("ts")) < timestamp(agreement.fetch("ts"))
  end

  def verify_reply_references(scan, &)
    candidate = reply_scan_candidate(scan)
    return scan unless candidate

    references = reply_references(scan, candidate)
    return scan if references.empty?

    references.each do |source_ts, expected|
      verified = find_reply_source(scan, source_ts, &)
      return nil unless @state["status"] == "active"
      next if same_reply_reference?(verified, expected)

      return revised_reply_reference(scan, candidate, source_ts, verified)
    end
    # 先の投稿を再確認している間に、判断候補も編集されている可能性がある。
    scan.merge("fresh_sources" => [])
  rescue SlackSchedulingClient::RateLimited
    pause_reply_verification(scan)
  end

  def reply_references(scan, candidate)
    references = reply_observations.keys.to_h { |source_ts| [source_ts, nil] }
    excluded = [candidate.fetch("source_ts"), agreement_ts, *scan.fetch("fresh_sources")]
    references.merge(early_reply_references(scan)).except(*excluded)
  end

  def early_reply_references(scan)
    sent_at = timestamp(@state["clarification_ts"])
    return {} unless sent_at

    # 予約に使えない送信前の投稿も、再確認中に意向が変わることがある。
    versions = scan.fetch("reply_versions").select { |source_ts, _| timestamp(source_ts) <= sent_at }
    references = versions.transform_values { |revision| { "revision" => revision } }
    cancelled = scan.fetch("early_references").to_h { |reply| [reply.fetch("source_ts"), reply] }
    references.merge(cancelled)
  end

  def same_reply_reference?(verified, expected)
    return false unless verified
    return verified["prior"] unless expected
    return false if verified["unverified_edit"] || verified["revision"] != expected["revision"]
    return true unless expected.key?("parsed")

    verified["before_clarification"] && verified.fetch("parsed") == expected.fetch("parsed")
  end

  def revised_reply_reference(scan, candidate, source_ts, verified)
    if verified
      clarification = verified.merge("parsed" => SlackSchedulingReply::CLARIFICATION)
      matches = merge_message_matches(reply_matches(scan), [clarification])
      remember_reply_versions(scan.merge("decision_matches" => matches), [verified])
    else
      versions = scan.fetch("reply_versions").merge(source_ts => false)
      clarification = candidate.merge("parsed" => SlackSchedulingReply::CLARIFICATION)
      scan.merge("decision_matches" => [clarification], "reply_versions" => versions)
    end
  end

  def catch_up_replies?(scan)
    scan["continued"] && (!scan["range"] || scan["retry_source"] || scan["retry_tail"])
  end

  def scan_reply_tail(scan, &)
    range = scan.fetch("query").merge("oldest" => scan["latest_ts"], "inclusive" => false)
    scan = scan.merge("range" => range, "cursors" => [], "complete" => false,
                      "retry_source" => false, "retry_tail" => false)
    update("message_scan" => scan)
    read_message_pages(scan, &)
  end

  def verify_reply_source(scan, candidate, &)
    verified = find_reply_source(scan, candidate.fetch("source_ts"), &)
    return unless @state["status"] == "active"
    return stop_message_scan("booking_reply_unverified") unless verified

    verified = rechecked_reply(verified, candidate)
    scan = remember_reply_versions(scan.merge("fresh_sources" => [verified.fetch("source_ts")]), [verified])
    candidate["agreement"] ? scan.merge("agreement" => verified) : scan.merge("decision_matches" => [verified])
  rescue SlackSchedulingClient::RateLimited
    pause_reply_verification(scan)
  end

  def find_reply_source(scan, source_ts, &)
    query = scan.fetch("query").merge("oldest" => source_ts, "latest" => source_ts, "inclusive" => true)
    cursors = verification_cursors(scan["source_check"], source_ts)
    loop do
      persist_reply_verification(scan, source_ts, cursors)
      messages, cursor = message_page(query, cursors.last).fetch_values("messages", "next_cursor")
      match = messages.filter_map(&).find { |entry| entry["source_ts"] == source_ts }
      return match if match

      return unless cursor
      return stop_message_scan("slack_history_incomplete") unless next_cursor?(cursors, cursor)

      cursors += [cursor]
    end
  end

  def verification_cursors(checkpoint, source_ts)
    checkpoint&.fetch("ts") == source_ts ? checkpoint.fetch("cursors") : []
  end

  def persist_reply_verification(scan, source_ts, cursors)
    source_check = { "ts" => source_ts, "cursors" => cursors }
    update("message_scan" => scan.merge("source_check" => source_check, "retry_source" => true))
  end

  def rechecked_reply(verified, candidate)
    return verified if verified["edited"] || verified["parsed"] == candidate["parsed"]

    verified.merge("parsed" => SlackSchedulingReply::CLARIFICATION)
  end

  def pause_reply_verification(scan)
    attempts = scan.fetch("verify_attempts", 0) + 1
    if attempts >= 2
      stop_message_scan("slack_history_incomplete")
    else
      update("message_scan" => @state.fetch("message_scan").merge("verify_attempts" => attempts))
    end
    raise
  end

  def next_cursor?(cursors, cursor)
    !cursors.include?(cursor) && cursors.size + 1 < SlackSchedulingClient::MAX_PAGES
  end

  def message_page(query, cursor)
    channel, thread_ts, oldest = query.values_at("channel", "thread_ts", "oldest")
    if thread_ts
      arguments = { channel:, thread_ts:, oldest:, cursor:, inclusive: query.fetch("inclusive") }
      arguments[:latest] = query["latest"] if query["latest"]
      @slack.replies(**arguments)
    else
      @slack.history(channel:, oldest:, cursor:)
    end
  end

  def merge_message_matches(known, found)
    # 最新の2件があれば、返答が1件か複数かを判別できる。同じ投稿は後の取得結果を使う。
    (known + found).reverse.uniq { |message| message.fetch("source_ts") }
                   .sort_by { |message| timestamp(message.fetch("ts")) }.last(2).reverse
  end

  def clear_message_scan
    update("message_scan" => nil) if @state["message_scan"]
  end

  def stop_message_scan(notice)
    update("message_scan" => nil, "status" => "needs_attention", "notice" => notice)
    nil
  end

  def ordinary_message?(message)
    message.is_a?(Hash) && message["type"] == "message" &&
      (message["channel"].nil? || message["channel"] == @state["channel"])
  end

  def timestamp(value)
    Rational(value) if value.is_a?(String) && SlackSchedulingClient::TIMESTAMP.match?(value)
  end
end
