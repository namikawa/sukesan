# frozen_string_literal: true

require "digest"
require "json"

class SlackSchedulingBookingChange
  module IntakeHistory # rubocop:disable Metrics/ModuleLength
    def intake(enabled_at:, previous: nil, scan: nil, verify: false, observed_versions: {}, deferred_none: nil,
               &checkpoint)
      verify_thread!
      verify_booking!
      verify_offer!
      @intake_after = intake_boundary(enabled_at)
      @observed_versions = observed_versions
      @deferred_none = deferred_none
      verify_previous_intake!(previous, @intake_after)
      scan = prepare_intake_scan(scan, intake_context(enabled_at, verify), verify:)
      scan = read_history_pages(scan) { |partial| checkpoint&.call(partial, partial_history(partial, previous)) }
      verify_before_start!

      intake_result(scan, previous || {})
    rescue SlackSchedulingClient::InvalidCursor, Unverified
      checkpoint&.call(nil)
      raise
    end

    def deferred_empty_intake = @deferred_empty_intake

    def execution_intake(intake)
      return intake unless @multipage

      scan = read_history_pages(empty_intake_scan) { |partial| yield(partial_history(partial, intake)) if block_given? }
      verified = intake_result(scan, intake)
      fields = %w[evidence selection]
      return verified if verified.values_at(*fields) == intake.values_at(*fields)

      verified.except("selection", "position").merge("status" => "needs_clarification")
    end

    private

    def intake_boundary(enabled_at)
      raise Unverified unless timestamp(enabled_at)

      processed = @anchor ? @anchor.fetch("processed_through") : @record.fetch("confirmation_message_id")
      positions = [enabled_at, processed, @record["booking_change_processed_through"]].compact
      raise Unverified unless positions.all? { |value| timestamp(value) }

      positions.max_by { |value| timestamp(value) }
    end

    def verify_previous_intake!(previous, boundary)
      return if previous.nil?

      raise Unverified unless previous.is_a?(Hash) && STATUSES.include?(previous["status"])
      raise Unverified unless previous["confirmation_message_id"] == @record.fetch("confirmation_message_id")
      raise Unverified unless previous_evidence?(previous, boundary)
      raise Unverified unless valid_reply_versions?(previous, boundary)
    end

    def previous_evidence?(previous, boundary)
      evidence = previous["evidence"]
      return false unless evidence.is_a?(Array) && evidence.empty? == (previous["status"] == "none")

      after = timestamp(boundary)
      through = timestamp(previous["processed_through"])
      return false unless through && through >= after

      evidence.all? { |entry| evidence_in_range?(entry, after, through) }
    end

    def evidence_in_range?(entry, after, through)
      return false unless entry.is_a?(Hash) && entry.size == 2 && matches?(EVIDENCE_VERSION, entry["version"])

      posted = timestamp(entry["message_id"])
      posted && posted > after && posted <= through
    end

    def valid_reply_versions?(previous, boundary)
      return true unless previous.key?("reply_versions")

      versions = previous["reply_versions"]
      return false unless versions.is_a?(Hash)

      floor = previous.fetch("reply_versions_from", reply_versions_from)
      return false unless floor == reply_versions_from

      floor = boundary unless previous.key?("reply_versions_from")
      after, through = [floor, previous.fetch("processed_through")].map { |value| timestamp(value) }
      versions.all? do |id, revision|
        evidence_in_range?({ "message_id" => id, "version" => revision }, after, through)
      end
    end

    def intake_result(scan, previous)
      replies = completed_intake_scan(scan)
      versions = observed_reply_versions(scan)
      choices, requests = replies.partition { |reply| reply["status"] == "selection" }
      requests, ordered = initial_requests(scan, previous, requests)
      previous = prior_with_reply_changes(previous, versions, requests, ordered:)
      status, evidence = intake_decision(requests, previous)
      result = intake_fields(status, evidence, latest_reply_position(replies, previous, @intake_after), versions)
      retain_superseded_replies(result, previous, ordered)
      limit_evidence(add_selection(result, choices, previous))
    end

    def intake_fields(status, evidence, through, versions)
      { "confirmation_message_id" => @record.fetch("confirmation_message_id"), "processed_through" => through,
        "status" => status, "evidence" => evidence, "reply_versions" => versions,
        "reply_versions_from" => reply_versions_from }
    end

    def retain_superseded_replies(result, previous, ordered)
      return unless result["status"] == "cancellation_requested"

      versions = result.fetch("reply_versions")
      superseded = previous.fetch("superseded_replies", {}).merge(ordered)
      superseded.select! { |id, version| versions[id] == version }
      result["superseded_replies"] = superseded if superseded.any?
    end

    def latest_reply_position(replies, previous, boundary)
      points = [boundary, @record["confirmation_message_id"], replies.last&.fetch("message_id"),
                previous["processed_through"]].compact
      points.max_by { |value| timestamp(value) }
    end

    def observed_reply_versions(scan)
      replies = scan.fetch("replies").transform_values { |reply| reply.fetch("version") }
      scan.fetch("earlier_versions").merge(replies)
    end

    def partial_history(scan, previous)
      versions = observed_reply_versions(scan)
      previous ||= {}
      changes = initial_reply_changes(scan, previous, complete: false)
      requests = without_changed_replies(scan.fetch("replies").values, changes)
      known = known_reply_versions(previous)
      changed = partial_version_change?(versions, known, changes)
      conflict = changed || conflicting_partial_reply?(scan, previous, known, requests)
      history = partial_request_evidence(scan, requests).merge("reply_versions" => versions, "conflict" => conflict)
      add_deferred_none(history, changes)
      history
    end

    def partial_version_change?(versions, known, changes)
      versions.any? { |id, version| known.key?(id) && known[id] != version && !changes.key?(id) }
    end

    def add_deferred_none(history, changes)
      history["deferred_none"] = deferred_none_state(changes) if changes.any? || unordered_legacy_changes?
    end

    def partial_request_evidence(scan, replies)
      requests = replies.select { |reply| request_intent?(reply) }
      return { "evidence" => reply_evidence(requests) } if scan.fetch("confirmation_seen")
      return {} unless @anchor

      preceding = requests.select { |reply| timestamp(reply.fetch("message_id")) < @confirmation_at }
      { "unconfirmed_evidence" => reply_evidence(preceding) }
    end

    def reply_evidence(replies) = replies.first(MAX_EVIDENCE).map { |reply| reply.slice("message_id", "version") }

    def request_intent?(reply) = !%w[none selection].include?(reply.fetch("status"))

    def partial_request_conflict?(scan, replies)
      requests = replies.select { |reply| request_intent?(reply) }
      intents = requests.map { |reply| resolved_request_status(reply, scan) }
      intents.uniq.size > 1
    end

    def conflicting_partial_reply?(scan, previous, known, replies)
      return partial_request_conflict?(scan, replies) unless REQUEST_STATUSES.include?(previous["status"])

      fresh = replies.reject { |reply| known.key?(reply.fetch("message_id")) }
      positions, requests = fresh.partition { |reply| reply["status"] == "selection" }
      return true if conflicting_partial_selection?(scan, positions, previous)

      requests.any? { |reply| reply["status"] != "none" }
    end

    def conflicting_partial_selection?(scan, fresh, previous)
      return false if fresh.empty?
      return true if previous["selection"]

      scan.fetch("replies").values.count { |reply| reply["status"] == "selection" } > 1
    end

    def known_reply_versions(previous)
      @observed_versions.merge(previous.fetch("reply_versions", {}))
    end

    def prior_with_reply_changes(previous, versions, requests, ordered:)
      return previous unless intake_has_request?(previous, requests)

      known = known_reply_versions(previous).merge(ordered)
      changed = changed_reply_versions?(known, versions) || missing_legacy_reply?(previous, versions) ||
                (@initial_change_pending && ordered.empty?)
      return previous unless changed

      previous.merge("status" => "needs_clarification", "evidence" => previous.fetch("evidence", []))
    end

    def intake_has_request?(previous, replies)
      REQUEST_STATUSES.include?(previous["status"]) || replies.any? { |reply| request_intent?(reply) }
    end

    def changed_reply_versions?(known, versions) = known.any? { |id, version| versions[id] != version }

    def initial_requests(scan, previous, requests)
      # 後発の取消を受け付けたときに照合した版だけを除外し、再編集された意向は改めて照合する。
      retained = previous.fetch("superseded_replies", {})
      requests = requests.reject { |reply| retained[reply.fetch("message_id")] == reply.fetch("version") }
      changes = initial_reply_changes(scan, previous, complete: true)
      track_initial_changes(scan, previous, changes)
      return [requests, {}] unless @initial_change_pending

      fresh = without_changed_replies(requests, changes)
      ordered = ordered_initial_changes(changes, fresh, scan.fetch("replies"))
      use_fresh = ordered.any? || incomplete_initial_edit?(fresh)
      [use_fresh ? fresh : requests, ordered]
    end

    def incomplete_initial_edit?(replies)
      @deferred_empty_intake && replies.none? { |reply| request_intent?(reply) }
    end

    def without_changed_replies(requests, changes)
      requests.reject { |reply| changes.key?(reply.fetch("message_id")) }
    end

    def track_initial_changes(scan, previous, changes)
      @initial_change_pending = previous["status"] == "none" && (changes.any? || unordered_legacy_changes?)
      @deferred_empty_intake = nil
      return unless @initial_change_pending

      current = deferred_none_state(changes)
      # 変化を知った後に先頭から完読した場合だけ保留を解く。途中で別の変化を知った場合は次も先頭から読む。
      @deferred_empty_intake = current unless scan["latest"].nil? && scan["checked_changes"] == change_digest(current)
    end

    def initial_reply_changes(scan, previous, complete:)
      return {} unless previous["status"] == "none"

      versions = observed_reply_versions(scan)
      edits = scan.fetch("reply_edits", {})
      previous.fetch("reply_versions", {}).each_with_object(previous_initial_changes.dup) do |(id, version), changes|
        next unless complete || versions.key?(id)
        next if version == versions[id] && !changes.key?(id)

        record_initial_change(changes, id, versions[id], edits[id])
      end
    end

    def record_initial_change(changes, id, version, edited_at)
      prior = changes[id]
      return if prior && prior["version"] == version

      boundary = prior ? prior["edited_at"] : id
      changes[id] = { "version" => version, "edited_at" => verified_edit_order(edited_at, boundary) }
    end

    def verified_edit_order(edit, boundary)
      reference = timestamp(boundary)
      edit if reference && timestamp(edit)&.>(reference)
    end

    def ordered_initial_changes(changes, replies, raw_replies)
      return {} if changes.empty? || unordered_legacy_changes?

      latest_edit = latest_known_edit(changes)
      return {} unless latest_edit && explicit_cancellation_after?(replies, latest_edit, raw_replies)

      changes.transform_values { |change| change.fetch("version") }
    end

    def latest_known_edit(changes)
      edits = changes.values.map { |change| timestamp(change["edited_at"]) }
      edits.max unless edits.any?(&:nil?)
    end

    def explicit_cancellation_after?(replies, edit, raw_replies)
      requests = replies.select { |reply| request_intent?(reply) }
      requests.any? && requests.all? do |reply|
        id = reply.fetch("message_id")
        raw_replies.fetch(id)["status"] == "cancellation_requested" && timestamp(id) > edit
      end
    end

    def previous_initial_changes = @deferred_none&.fetch("changes", {}) || {}

    def unordered_legacy_changes?
      return false unless @deferred_none

      @deferred_none.fetch("legacy_unordered", !@deferred_none.key?("changes"))
    end

    def deferred_none_state(changes)
      { "changes" => changes, "legacy_unordered" => unordered_legacy_changes? }
    end

    def change_digest(state)
      Digest::SHA256.hexdigest(JSON.generate(state.merge("changes" => state.fetch("changes").sort.to_h)))
    end

    def missing_legacy_reply?(previous, versions)
      through = previous["processed_through"]
      return false if previous.key?("reply_versions") || through.nil?

      posted = timestamp(through)
      posted > timestamp(@intake_after) && posted > @confirmation_at && !versions.key?(through)
    end

    def add_selection(result, choices, previous)
      unless valid_selection_history?(choices, result.fetch("status"), previous)
        return disputed_selection(result, choices, previous)
      end
      return result if choices.empty?

      result.merge(choices.first.slice("position"), "selection" => choices.first.slice("message_id", "version"))
    end

    def disputed_selection(result, choices, previous)
      sources = result.fetch("evidence") + choices.map { |reply| reply.slice("message_id", "version") }
      sources << previous["selection"] if previous["selection"]
      evidence = sources.uniq { |entry| entry.fetch("message_id") }
      result.merge("status" => "needs_clarification", "evidence" => evidence)
    end

    def limit_evidence(result)
      evidence = result.fetch("evidence")
      return result if evidence.size <= MAX_EVIDENCE

      result.except("selection", "position").merge("status" => "needs_clarification",
                                                   "evidence" => evidence.first(MAX_EVIDENCE))
    end

    def valid_selection_history?(choices, status, previous)
      return choices.empty? unless status == "reschedule_requested"
      return false if choices.size > 1

      selection = choices.first&.slice("message_id", "version")
      return selection == previous["selection"] if previous["selection"]
      return true unless selection && previous["processed_through"]

      timestamp(selection.fetch("message_id")) > timestamp(previous.fetch("processed_through"))
    end

    def read_history_pages(scan)
      # 途中で保存した頁も、カーソル再開が拒まれる前に照合の根拠として控える。
      yield scan if scan.fetch("cursors").any?
      loop do
        page = intake_page(scan)
        scan = observe_intake_page(scan, page, @intake_after)
        cursor = page.fetch("next_cursor")
        return scan unless cursor

        scan = advance_intake_scan(scan, cursor)
        yield scan
      end
    end

    def advance_intake_scan(scan, cursor)
      cursors = scan.fetch("cursors")
      raise Unverified if cursors.include?(cursor) || cursors.size + 1 >= SlackSchedulingClient::MAX_PAGES

      scan.merge("cursors" => cursors + [cursor])
    end

    def intake_context(enabled_at, verify)
      target = @state.values_at("id", "account", "peer", "channel", "thread_ts")
      post = @record.values_at("confirmation_message_id", "title", "booking_change_processed_through")
      booking = @record.fetch("booking").values_at("booking_id", "request_id", "starts_at", "ends_at")
      identity = @auth.values_at("team_id", "user_id", "bot_id")
      Digest::SHA256.hexdigest(JSON.generate([4, verify, enabled_at, target, post, booking, identity, @anchor, @offer]))
    end

    def prepare_intake_scan(scan, context, verify:)
      if scan.is_a?(Hash) && scan["context"] == context
        raise Unverified unless scan["latest"].nil? == verify && valid_intake_scan?(scan, @intake_after)

        return scan
      end

      latest = intake_latest_timestamp
      raise Unverified if timestamp(latest) < timestamp(@intake_after)

      positions = verify ? unbounded_intake_positions : { "latest" => latest }
      empty_intake_scan.merge(positions, "context" => context)
    end

    def unbounded_intake_positions
      checked = change_digest(deferred_none_state(previous_initial_changes)) if @deferred_none
      { "latest" => nil, "checked_changes" => checked }
    end

    def intake_latest_timestamp
      now = Time.now
      "#{now.to_i}.#{format('%06d', now.usec)}"
    end

    def empty_intake_scan
      { "latest" => nil, "cursors" => [], "confirmation_seen" => false, "earlier_consultation" => false,
        "offer_seen" => false, "replies" => {}, "earlier_versions" => {} }
    end

    def valid_intake_scan?(scan, boundary)
      return false unless valid_intake_metadata?(scan)

      latest, replies = scan.values_at("latest", "replies")
      after = timestamp(boundary)
      through = timestamp(latest)
      return false if latest && !(after..).cover?(through)

      replies.all? { |id, reply| valid_intake_observation?(id, reply, after, through) }
    end

    def valid_intake_metadata?(scan)
      flags = scan.values_at("confirmation_seen", "earlier_consultation", "offer_seen")
      flags.all? { |value| [true, false].include?(value) } &&
        valid_intake_cursors?(scan["cursors"]) && valid_scan_versions?(scan)
    end

    def valid_scan_versions?(scan)
      checked = scan["checked_changes"]
      versions = [scan["replies"], scan["earlier_versions"], scan.fetch("reply_edits", {})]
      versions.all?(Hash) && (checked.nil? || matches?(EVIDENCE_VERSION, checked))
    end

    def valid_intake_cursors?(cursors)
      cursors.is_a?(Array) && cursors.size.between?(1, SlackSchedulingClient::MAX_PAGES - 1) &&
        cursors.uniq == cursors && cursors.all? { |cursor| matches?(SlackSchedulingClient::CURSOR, cursor) }
    end

    def valid_intake_observation?(id, reply, after, through)
      posted = timestamp(id)
      return false unless posted&.>(after)
      return false if through && posted > through

      reply.is_a?(Hash) && valid_observed_reply?(id, reply)
    end

    def valid_observed_reply?(id, reply)
      statuses = [*STATUSES, "cancellation_without_target", "selection"]
      return false unless reply["message_id"] == id && statuses.include?(reply["status"]) &&
                          matches?(EVIDENCE_VERSION, reply["version"])

      reply["status"] != "selection" || selection_position?(reply["position"])
    end

    def intake_page(scan)
      @slack.replies(channel: @state["channel"], thread_ts: @state["thread_ts"],
                     oldest: intake_oldest, latest: scan.fetch("latest"),
                     inclusive: true, cursor: scan.fetch("cursors").last)
    end

    def intake_oldest = @anchor ? @anchor["processed_through"] : @record["confirmation_message_id"]

    def reply_versions_from = @record["booking_change_processed_through"] || intake_oldest

    def observe_intake_page(scan, page, boundary)
      observations = scan.merge(duplicate_intake_versions(scan))
      messages = page.fetch("messages")
      messages.each do |message|
        observed_post = verified_bot_post(message)
        if observed_post
          raise Unverified if observations[observed_post]

          observations[observed_post] = true
        else
          observe_intake_reply(observations, message, boundary)
        end
      end
      observations["earlier_consultation"] ||= earlier_consultation?(messages, boundary)
      observations
    end

    def duplicate_intake_versions(scan)
      { "replies" => scan.fetch("replies").dup, "earlier_versions" => scan.fetch("earlier_versions").dup,
        "reply_edits" => scan.fetch("reply_edits", {}).dup }
    end

    def verified_bot_post(message)
      case message["ts"]
      when @record["confirmation_message_id"]
        raise Unverified unless confirmation_post?(message)

        "confirmation_seen"
      when @offer&.fetch("message_id", nil)
        raise Unverified unless bot_post?(message, @offer.fetch("text"), block_id: @offer.fetch("block_id"))

        "offer_seen"
      end
    end

    def earlier_consultation?(messages, boundary)
      after = timestamp(boundary)
      messages.any? do |message|
        next false unless later_peer_reply?(message) && timestamp(message.fetch("ts")) <= after

        %w[reschedule_requested needs_clarification].include?(classify(message))
      end
    end

    def observe_intake_reply(scan, message, boundary)
      return unless later_peer_reply?(message)

      id = message.fetch("ts")
      posted = timestamp(id)
      latest = scan.fetch("latest")
      return if latest && posted > timestamp(latest)

      version = reply_version(message)
      edited_at = peer_edit_timestamp(message, posted)
      scan.fetch("reply_edits")[id] = edited_at if edited_at
      unless posted > timestamp(boundary)
        observe_earlier_version(scan, id, posted, version)
        return
      end

      observe_current_version(scan.fetch("replies"), message, id, version)
    end

    def peer_edit_timestamp(message, posted)
      edited = message["edited"]
      return unless edited.is_a?(Hash) && edited["user"] == @state["peer"]
      return unless message.values_at("subtype", "hidden").all?(&:nil?)

      value = edited["ts"]
      value if timestamp(value)&.>(posted)
    end

    def observe_current_version(replies, message, id, version)
      reply = classify_intake_reply(message, version).merge("message_id" => id, "version" => version)
      raise Unverified if replies.key?(id) && replies[id] != reply

      replies[id] = reply
    end

    def observe_earlier_version(scan, id, posted, version)
      return unless posted > @confirmation_at && posted > timestamp(reply_versions_from)

      versions = scan.fetch("earlier_versions")
      raise Unverified if versions.key?(id) && versions[id] != version

      versions[id] = version
    end

    def reply_version(message)
      fields = message.values_at("ts", "text", "edited", "subtype", "hidden")
      Digest::SHA256.hexdigest(JSON.generate(fields))
    end

    def completed_intake_scan(scan)
      verify_observed_posts!(scan)
      @multipage = scan.fetch("cursors").any?

      replies = scan.fetch("replies").values.map do |reply|
        reply.merge("status" => resolved_request_status(reply, scan))
      end
      replies.sort_by { |reply| timestamp(reply.fetch("message_id")) }
    end

    def resolved_request_status(reply, scan)
      status = reply.fetch("status")
      return status unless status == "cancellation_without_target"

      scan.fetch("earlier_consultation") ? "needs_clarification" : "cancellation_requested"
    end

    def verify_observed_posts!(scan)
      raise Unverified unless scan.fetch("confirmation_seen")
      raise Unverified if @offer_at && !scan.fetch("offer_seen")
    end

    def verify_offer!
      return unless @offer&.key?("message_id")

      @offer_at = timestamp(@offer.fetch("message_id"))
      raise Unverified unless @offer_at && @offer_at > @confirmation_at
    end

    def classify_intake_reply(message, version)
      status = classify(message, distinguish_cancellation_target: true)
      return { "status" => "none" } unless status

      posted = timestamp(message.fetch("ts"))
      status = "needs_clarification" if posted <= @confirmation_at
      superseded = @offer&.dig("superseded", message["ts"])
      return { "status" => "none" } if superseded == version

      position = offer_selection(message, posted)
      return { "status" => "selection", "position" => position } if position

      { "status" => status }
    end

    def offer_selection(message, posted)
      return unless @offer_at && posted > @offer_at && message.values_at("edited", "subtype", "hidden").all?(&:nil?)
      return 0 if keep_original?(message["text"])

      SlackSchedulingReply.parse(message["text"], now: Time.now, slot_count: @offer.fetch("slot_count"),
                                                  offset: @offer.fetch("offset"))["selected_position"]
    end

    def keep_original?(text)
      return false unless text.is_a?(String) && text.valid_encoding?

      KEEP_ORIGINAL.match?(text.unicode_normalize(:nfkc).strip.sub(/[。!]+\z/, ""))
    end

    def selection_position?(position)
      @offer && position.is_a?(Integer) && position.between?(0, @offer.fetch("slot_count", 0))
    end
  end # rubocop:enable Metrics/ModuleLength
end
