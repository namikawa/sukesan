# frozen_string_literal: true

class SlackSchedulingBookingChange
  module Delivery # rubocop:disable Metrics/ModuleLength
    private

    def deliver_change_message(kind)
      text = change_delivery_text(kind)
      intent = local_delivery(kind)
      return hold_change_delivery(kind, "send_unknown") if untracked_result_delivery?(kind, intent)

      intent ||= prepare_change_delivery(kind)
      continue_change_delivery(kind, text, intent)
    end

    def untracked_result_delivery?(kind, intent)
      !intent && kind == "result" && @change["peer_delivery"] == "sending"
    end

    def continue_change_delivery(kind, text, intent)
      case intent.fetch("stage")
      when "ready" then post_change_message(kind, text, intent)
      when "posting" then recover_change_message(kind, text, intent)
      when "sent" then record_change_message(kind, intent)
      when "denied" then hold_change_delivery(kind, "denied")
      else raise Unverified
      end
    rescue SlackSchedulingClient::RateLimited
      raise
    rescue SlackSchedulingClient::InvalidCursor
      save_change_delivery(intent.except("scan"))
      hold_change_delivery(kind, "history_unavailable")
    rescue SlackSchedulingClient::RequestError, Unverified
      hold_change_delivery(kind, "history_unavailable")
    end

    def prepare_change_delivery(kind)
      intent = { "kind" => kind, "key" => delivery_key(kind), "stage" => "ready",
                 "after" => @record.fetch("confirmation_message_id") }
      save_change_delivery(intent)
      intent
    end

    def local_delivery(kind)
      intent = @state["booking_change_delivery"]
      return unless intent && intent.values_at("kind", "key") == [kind, delivery_key(kind)]

      intent
    end

    def delivery_key(kind)
      version = @change.fetch("offer_version") if kind == "offer"
      identity = ["booking-change", @state.fetch("id"), @change.fetch("id"), kind, version]
      Digest::SHA256.hexdigest(JSON.generate(identity))
    end

    def change_delivery_text(kind)
      title = @record.fetch("title")
      if kind == "offer"
        SlackSchedulingBookingChange.offer_text(title, offer_slots, offset: offer_offset)
      else
        SlackSchedulingBookingChange.result_text(title, @change.fetch("status"), @change)
      end
    end

    def offer_slots
      slots = @change["slots"]
      raise Unverified unless slots.is_a?(Array) && slots.size.between?(1, 20)

      slots
    end

    def offer_offset
      offer = @state["booking_change_offer"]
      offset = if offer&.fetch("key") == delivery_key("offer")
                 offer.fetch("offset")
               else
                 pending_offer_offset
               end
      raise Unverified unless offset.is_a?(Integer) && offset >= 0

      offset
    end

    def pending_offer_offset
      intent = local_delivery("offer")
      return intent.fetch("offset") if intent&.key?("offset")

      @state.fetch("booking_change_next_offer_offset") { @state.fetch("next_offset", 0) }
    end

    def post_change_message(kind, text, intent)
      return if intent.fetch("retry_at", 0) > Time.now.to_f

      authorized = authorized_delivery_text(kind, text)
      return unless authorized

      posting = intent.except("retry_at").merge("stage" => "posting")
      posting["offset"] = offer_offset if kind == "offer"
      save_change_delivery(posting)
      sent = send_change_message(kind, authorized, posting)
      return unless sent
      return hold_change_delivery(kind, "send_unknown") unless later_delivery_timestamp?(sent, intent)

      mark_change_message_sent(kind, posting, sent)
    end

    def authorized_delivery_text(kind, text)
      reader
      return text if kind == "offer"

      action("begin_result")
      change_delivery_text(kind) if @change["peer_delivery"] == "sending"
    end

    def later_delivery_timestamp?(value, intent)
      posted = timestamp(value)
      boundary = timestamp(intent.fetch("after"))
      posted && boundary && posted > boundary
    end

    def send_change_message(kind, text, intent)
      @slack.post_message(channel: @state.fetch("channel"), thread_ts: @state.fetch("thread_ts"), text:,
                          block_id: intent.fetch("key"))
    rescue SlackSchedulingClient::RateLimited => e
      save_change_delivery(intent.merge("stage" => "ready", "retry_at" => Time.now.to_f + (e.retry_after || 60)))
      raise
    rescue SlackSchedulingClient::AccessDenied
      save_change_delivery(intent.merge("stage" => "denied"))
      hold_change_delivery(kind, "denied")
      nil
    rescue SlackSchedulingClient::RequestError
      hold_change_delivery(kind, "send_unknown") if kind == "result"
      nil
    end

    def recover_change_message(kind, text, intent)
      source = reader
      matches = find_delivery_matches(intent) do |message|
        source.delivery_post?(message, text:, block_id: intent.fetch("key"), after: intent.fetch("after"))
      end
      return hold_change_delivery(kind, "send_unknown") unless matches.one?

      mark_change_message_sent(kind, intent, matches.first)
    end

    def find_delivery_matches(intent, &)
      scan = intent.fetch("scan", { "cursors" => [], "matches" => [] })
      cursors, matches = scan.fetch_values("cursors", "matches")
      loop do
        page = delivery_page(intent, cursors.last)
        matches |= delivery_page_matches(page, &)
        cursor = page.fetch("next_cursor")
        return matches unless cursor
        raise Unverified if cursors.include?(cursor) || cursors.size + 1 >= SlackSchedulingClient::MAX_PAGES

        cursors += [cursor]
        save_change_delivery(intent.merge("scan" => { "cursors" => cursors, "matches" => matches }))
      end
    end

    def delivery_page_matches(page, &)
      page.fetch("messages").select(&).map { |message| message.fetch("ts") }
    end

    def delivery_page(intent, cursor)
      @slack.replies(channel: @state.fetch("channel"), thread_ts: @state.fetch("thread_ts"),
                     oldest: intent.fetch("after"), cursor:)
    end

    def mark_change_message_sent(kind, intent, sent)
      recorded = intent.except("scan").merge("stage" => "sent", "message_id" => sent)
      save_change_delivery(recorded)
      record_change_message(kind, recorded)
    end

    def record_change_message(kind, intent)
      sent = intent.fetch("message_id")
      raise Unverified unless later_delivery_timestamp?(sent, intent)

      if kind == "offer"
        record_offer_message(intent, sent)
      else
        action("result_sent", "message_id" => sent) unless result_recorded?(sent)
        return unless result_recorded?(sent)
      end
      persist(@state.except("booking_change_delivery", "booking_change_unverified"))
    end

    def result_recorded?(sent)
      @change.values_at("result_message_id", "peer_delivery") == [sent, "sent"]
    end

    def record_offer_message(intent, sent)
      offset = offer_offset
      offer = { "key" => intent.fetch("key"), "offset" => offset, "message_id" => sent }
      save_state("booking_change_offer" => offer, "booking_change_next_offer_offset" => offset + offer_slots.size)
      return if @change["offer_message_id"] == sent

      action("offer_sent", "offer_version" => @change.fetch("offer_version"), "message_id" => sent)
      raise Unverified unless @change["offer_message_id"] == sent
    end

    def hold_change_delivery(kind, reason)
      if kind == "result"
        status = reason == "send_unknown" ? "unknown" : "held"
        action("hold_result", "reason" => reason) unless @change.values_at("peer_delivery", "result_hold_reason") ==
                                                         [status, reason]
      else
        hold_change_history(reason: "history_unavailable")
      end
    end

    def save_change_delivery(intent) = save_state("booking_change_delivery" => intent)
  end
end
