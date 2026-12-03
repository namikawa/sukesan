# frozen_string_literal: true

require_relative "booking_change_labels"
require_relative "scheduling_availability_client"
require_relative "slack_scheduling_booking_change_history"
require_relative "slack_scheduling_client"
require_relative "slack_scheduling_reply"

class SlackSchedulingBookingChange # rubocop:disable Metrics/ClassLength
  include IntakeHistory

  class Unverified < StandardError; end

  REQUEST_STATUSES = %w[reschedule_requested cancellation_requested needs_clarification].freeze
  STATUSES = ["none", *REQUEST_STATUSES].freeze
  RESULT_STATUSES = %w[rescheduled cancelled unchanged rejected].freeze
  OPERATION_STATUSES = %w[needs_clarification waiting_webhook owner_review offer_ready awaiting_selection ready
                          unknown].freeze
  OPERATION_KINDS = %w[reschedule cancel clarify].freeze
  DELIVERY_STATUSES = %w[pending sending sent rejected unknown held].freeze
  REASONS = BookingChangeLabels::REASONS.keys.freeze
  RESULT_HOLD_REASONS = %w[history_unavailable result_unavailable result_unverifiable result_changed denied
                           send_unknown].freeze
  RETRIABLE_RESULT_HOLDS = %w[history_unavailable result_unavailable].freeze
  APPROVAL_PATH = "/admin/scheduling/booking-changes"
  EVIDENCE_VERSION = /\A[0-9a-f]{64}\z/
  BOOKING_ID = /\A~[0-9a-f]{8}\z/
  REQUEST_ID = /\A#{SchedulingAvailabilityClient::STORED_REQUEST_ID_PATTERN}\z/
  MAX_EVIDENCE = 100
  PLEASE = /(?:ください|下さい|もらえますか\??|いただけますか\??)/
  REQUEST = /お願い(?:します|いたします)/
  MEETING = /(?:(?:この|確定した)?(?:日程|日時|予定|予約|打ち合わせ|面談))/
  RESCHEDULE = /
    \A#{MEETING}(?:を(?:変更して|変えて|ずらして|再調整して)#{PLEASE}|の?(?:変更|再調整)(?:を?#{REQUEST})?)\z
  /x
  CANCELLATION = /(?:キャンセル|取り消し|取消し?|中止)/
  CANCEL_ACTION = /(?:(?:キャンセルして|取り消して|取消して|中止して)#{PLEASE}|#{CANCELLATION}を?#{REQUEST})/
  CANCEL = /\A(?:#{MEETING}の?#{CANCELLATION}|(?:#{MEETING}を?)?#{CANCEL_ACTION})\z/
  COURTESY = /
    (?:(?:どうも)?ありがとう(?:ござい(?:ます|ました))?|(?:いつも|ご連絡|ご対応|日程調整)ありがとうござい(?:ます|ました)|
      どうも|助かり(?:ます|ました)|感謝です|
      (?:承知|了解)(?:しました|いたしました|です)?|かしこまりました|承りました|(?:わ|分)かりました|
      (?:[Oo][Kk]|オッケー)(?:です)?|はい|
      お世話になっております|お疲れ(?:さま|様)です|(?:当日は?|引き続き)?よろしく(?:です|#{REQUEST})?)
  /x
  POSITIVE_EMOJI = /
    (?::(?:\+1|thumbsup|ok_hand|pray|bow|smile|blush|tada|
           white_check_mark|heavy_check_mark|ok|sparkles|raised_hands|clap):
      (?::skin-tone-[2-6]:)?|
      [👍👌🙏🙌👏]\uFE0F?[🏻🏼🏽🏾🏿]?|🙇\uFE0F?[🏻🏼🏽🏾🏿]?(?:\u200D[♀♂]\uFE0F?)?|[😄😊🎉✅✔🆗✨]\uFE0F?)
  /x
  COURTESY_SEPARATOR = /[。.!、,~〜〰ー[:space:]]/
  NEUTRAL = /\A(?:(?:#{COURTESY}|#{POSITIVE_EMOJI})#{COURTESY_SEPARATOR}*+)++\z/
  KEEP_ORIGINAL = /\A元の(?:日時|日程)のまま(?:で#{REQUEST})?\z/

  def initialize(slack:, state:, record:, auth:, offer: nil)
    @slack = slack
    @state = state
    @record = record
    @auth = auth
    @anchor = record["booking_change_anchor"]
    @offer = offer
  end

  def request_status = classify_replies(verified_messages)

  def delivery_post?(message, text:, block_id:, after:)
    posted = timestamp(message["ts"])
    boundary = timestamp(after)
    posted && boundary && posted > boundary && bot_post?(message, text, block_id:)
  end

  private

  def intake_decision(replies, previous)
    decisions = replies.reject { |reply| reply["status"] == "none" }
    evidence = decisions.map { |reply| reply.slice("message_id", "version") }
    if clarification_required?(previous, evidence)
      prior = previous.fetch("evidence")
      return ["needs_clarification", (prior + evidence).uniq { |entry| entry.fetch("message_id") }]
    end

    intents = decisions.map { |reply| reply.fetch("status") }.uniq
    [request_intent(intents), evidence]
  end

  def clarification_required?(previous, current)
    return true if previous["status"] == "needs_clarification"

    through = timestamp(previous["processed_through"])
    return false unless through

    prior = previous.fetch("evidence")
    (prior - current).any? || (current - prior).any? { |entry| timestamp(entry.fetch("message_id")) <= through }
  end

  def request_intent(intents) = intents.size > 1 ? "needs_clarification" : intents.first || "none"

  def verified_messages
    verify_thread!
    verify_booking!
    messages = @slack.all_replies(channel: @state["channel"], thread_ts: @state["thread_ts"],
                                  oldest: @record["confirmation_message_id"], inclusive: true)
    verify_confirmation!(messages)
    verify_before_start!

    messages
  end

  def verify_thread!
    peer, channel, thread_ts = @state.values_at("peer", "channel", "thread_ts")
    raise Unverified unless matches?(SlackSchedulingClient::USER_ID, peer) && peer != @auth["user_id"]
    raise Unverified unless matches?(SlackSchedulingClient::DM_ID, channel)

    @confirmation_at = timestamp(@record["confirmation_message_id"])
    thread_at = timestamp(thread_ts)
    raise Unverified unless thread_at && @confirmation_at && thread_at < @confirmation_at

    @reply_after = reply_boundary(thread_at)
  end

  def reply_boundary(thread_at)
    return @confirmation_at unless @anchor

    boundary = timestamp(@anchor["processed_through"])
    raise Unverified unless @anchor["message_id"] == @record["confirmation_message_id"]
    raise Unverified unless boundary && thread_at < boundary && boundary < @confirmation_at

    boundary
  end

  def verify_booking!
    booking = @record["booking"]
    title = @record["title"]
    raise Unverified unless confirmed_booking?(booking) && title.is_a?(String) && !title.empty?

    @starts_at, = confirmed_window(booking)
    raise Unverified unless @starts_at > Time.now && @confirmation_at < @starts_at.to_r
  rescue ArgumentError
    raise Unverified, cause: nil
  end

  def confirmed_window(booking)
    window = SchedulingTimeWindows.parse_window(booking.slice("starts_at", "ends_at"))
    raise Unverified if @anchor && window != SchedulingTimeWindows.parse_window(confirmed_anchor_slot)

    window
  end

  def confirmed_anchor_slot
    if %w[unchanged rejected].include?(@anchor["status"])
      @anchor.fetch("original")
    else
      self.class.result_destination(@anchor)
    end
  end

  def verify_before_start!
    raise Unverified unless @starts_at > Time.now
  end

  def confirmed_booking?(booking)
    booking.is_a?(Hash) && booking["status"] == "confirmed" &&
      matches?(BOOKING_ID, booking["booking_id"]) && matches?(REQUEST_ID, booking["request_id"])
  end

  def verify_confirmation!(messages)
    posts = messages.select { |message| message["ts"] == @record["confirmation_message_id"] }
    raise Unverified unless posts.one? && confirmation_post?(posts.first)
  end

  def confirmation_post?(message)
    expected = if @anchor
                 self.class.result_text(@record.fetch("title"), @anchor.fetch("status", "rescheduled"), @anchor)
               else
                 SlackSchedulingReply.confirmation(@record)
               end
    bot_post?(message, expected)
  end

  def bot_post?(message, expected, block_id: nil)
    return false unless ordinary_bot_post?(message)

    texts = confirmation_texts(message, block_id)
    texts.include?(expected) || texts.include?(expected.gsub(/[&<>]/, SlackSchedulingClient::SLACK_ESCAPES))
  end

  def ordinary_bot_post?(message)
    in_thread?(message) && message["edited"].nil? && !message["hidden"] && bot_author?(message) &&
      [nil, "bot_message"].include?(message["subtype"])
  end

  def confirmation_texts(message, block_id)
    blocks = Array(message["blocks"])
    blocks = blocks.select { |block| block["block_id"] == block_id } if block_id
    texts = blocks.filter_map { |block| plain_section_text(block) }
    texts.empty? && !block_id ? [message["text"]] : texts
  end

  def plain_section_text(block)
    text = block["text"]
    text["text"] if block["type"] == "section" && text.is_a?(Hash) && text["type"] == "plain_text"
  end

  def bot_author?(message)
    bot = @auth["bot_id"]
    return false if message["bot_id"] && bot && message["bot_id"] != bot

    user = message["user"]
    user ? user == @auth["user_id"] : bot && bot == message["bot_id"]
  end

  def later_peer_reply?(message)
    in_thread?(message) && message["user"] == @state["peer"] &&
      message.values_at("bot_id", "app_id").all?(&:nil?) && message["subtype"] != "bot_message" &&
      timestamp(message["ts"])&.>(@reply_after)
  end

  def in_thread?(message)
    message["type"] == "message" && message["thread_ts"] == @state["thread_ts"] &&
      (message["channel"].nil? || message["channel"] == @state["channel"])
  end

  def classify_replies(messages)
    intents = messages.filter_map { |message| classify(message) if later_peer_reply?(message) }.uniq
    request_intent(intents)
  end

  def classify(message, distinguish_cancellation_target: false)
    return "needs_clarification" if message["edited"] || message["subtype"] || message["hidden"]

    text = message["text"]
    return "needs_clarification" unless text.is_a?(String) && text.valid_encoding?

    normalized = text.unicode_normalize(:nfkc).gsub(/[[:space:]]+/, " ").strip.sub(/[。!]+\z/, "")
    return if NEUTRAL.match?(normalized)

    classify_request(normalized.sub(SlackSchedulingReply::THANKS, "").sub(SlackSchedulingReply::GREETING, ""),
                     distinguish_cancellation_target:)
  end

  def classify_request(text, distinguish_cancellation_target:)
    return "reschedule_requested" if RESCHEDULE.match?(text)
    return "cancellation_without_target" if distinguish_cancellation_target && /\A#{CANCEL_ACTION}\z/.match?(text)
    return "cancellation_requested" if CANCEL.match?(text)

    "needs_clarification"
  end

  def timestamp(value)
    Rational(value) if matches?(SlackSchedulingClient::TIMESTAMP, value)
  end

  def matches?(pattern, value) = value.is_a?(String) && value.ascii_only? && pattern.match?(value)

  class << self
    def operation_snapshot(change, case_id:)
      return unless change.is_a?(Hash) && (RESULT_STATUSES + OPERATION_STATUSES).include?(change["status"])
      return unless OPERATION_KINDS.include?(change["kind"])

      statuses = public_status_fields(change)
      slots = change.slice("original", "destination", "actual_slot", "observed_slot")
                    .transform_values { |slot| public_slot(slot) }
      approval = approval_path(change, case_id)
      statuses.merge(slots, "approval_path" => approval).compact
    end

    def offer_text(title, slots, offset:)
      times = slots.map.with_index(offset + 1) { |slot, number| "#{number}. #{slot_label(slot)}" }
      ["「#{title}」の変更候補です（日本時間）。", times.join("\n"),
       "変更を希望する候補の番号を、このスレッドで1つお知らせください。\n" \
       "「元の日時のまま」と返信すると、元の予約を維持します。"].join("\n\n")
    end

    def result_text(title, status, change)
      original = slot_label(change.fetch("original"))
      case status
      when "rescheduled"
        rescheduled_text(title, original, change)
      when "cancelled"
        "「#{title}」（#{original}、日本時間）の予約を取り消しました。"
      when "unchanged"
        "「#{title}」の予約は #{original}（日本時間）のままです。"
      when "rejected"
        "ご依頼の操作は成立しませんでした。\n「#{title}」の予約は #{original}（日本時間）のままです。"
      else
        raise Unverified
      end
    end

    def result_destination(change)
      return change["actual_slot"] if change["manual"] == true && change["actual_slot"]

      change.fetch("destination")
    end

    private

    def rescheduled_text(title, original, change)
      destination = slot_label(result_destination(change))
      if change["manual"] == true
        "「#{title}」について、Google カレンダーで確認した現在の日時は #{destination}（日本時間）です。\n" \
          "元の日時 #{original}（日本時間）"
      else
        "「#{title}」の日程を変更しました。\n変更前 #{original}（日本時間）\n変更後 #{destination}（日本時間）"
      end
    end

    def public_status_fields(change)
      fields = { "reason" => REASONS, "result_hold_reason" => RESULT_HOLD_REASONS,
                 "owner_delivery" => DELIVERY_STATUSES, "peer_delivery" => DELIVERY_STATUSES }
      snapshot = change.slice("status", "kind")
      fields.each do |key, allowed|
        value = change[key]
        snapshot[key] = value if allowed.include?(value)
      end
      %w[manual owner_notice_pending_attention].each { |flag| snapshot[flag] = true if change[flag] == true }
      snapshot
    end

    def approval_path(change, case_id)
      return unless change["status"] == "owner_review" &&
                    /\A#{SchedulingAvailabilityClient::CONVERSATION_ID_PATTERN}\z/.match?(case_id)

      path = "#{APPROVAL_PATH}/#{case_id}"
      path if change["approval_required"] == true || change["approval_path"] == path
    end

    def public_slot(slot)
      return unless slot.is_a?(Hash)

      window = slot.slice("starts_at", "ends_at")
      SchedulingTimeWindows.parse_window(window)
      window
    rescue ArgumentError
      nil
    end

    def slot_label(slot)
      starts_at, ends_at = SchedulingTimeWindows.parse_window(slot)
      first, last = [starts_at, ends_at].map { |time| time.getlocal("+09:00") }
      finish = first.to_date == last.to_date ? BookingChangeLabels.clock(last) : date_and_time(last)
      "#{date_and_time(first)}〜#{finish}"
    end

    def date_and_time(time)
      "#{time.month}/#{time.day}（#{SlackSchedulingReply::WEEKDAYS.fetch(time.wday)}）#{BookingChangeLabels.clock(time)}"
    end
  end
end
