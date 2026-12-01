# frozen_string_literal: true

require "digest"
require "json"
require_relative "scheduling_conversation_booking"
require_relative "scheduling_conversation_store"

class SchedulingConversation # rubocop:disable Metrics/ClassLength
  class NotFound < StandardError; end

  Conflict = SchedulingConversationStore::Conflict
  Unavailable = SchedulingConversationBooking::Unavailable
  MESSAGE_FIELDS = %w[account peer thread_id message_id].freeze
  RESOLVE_FIELDS = %w[account peer thread_id in_reply_to].freeze
  REPLY_FIELDS = %w[message_id in_reply_to selected_position windows reply_kind].freeze
  OFFER_STATES = %w[started offer_ready needs_offer].freeze
  SEND_STATES = %w[offer_sending confirmation_sending].freeze
  PERIOD_FIELDS = %w[start_date end_date].freeze
  PUBLIC_FIELDS = (%w[id status version account peer requester_name title duration_minutes thread_id reply booking
                      send_operation_id confirmation_message_id close_reason search_windows approval] + PERIOD_FIELDS)
                  .freeze

  def self.create(key_id:, operation_id:, attributes:)
    initial = attributes.merge("status" => "started", "version" => 1)
    with_store do
      SchedulingConversationStore.create(key_id:, operation_id:, attributes: initial,
                                         derived_attributes: owner_period_attributes(attributes))
    end
  end

  def self.owner_period_attributes(attributes)
    return {} unless attributes.key?("start_date")

    first, last = attributes.fetch_values(*PERIOD_FIELDS).map { |date| Date.iso8601(date, Date::GREGORIAN) }
    starts_at, ends_at = [first, last + 1].map { |date| Time.local(date.year, date.month, date.day) }
    { "owner_period" => SchedulingTimeWindows.dump([[starts_at, ends_at]]).fetch(0) }
  end
  private_class_method :owner_period_attributes

  def self.fetch(key_id:, id:)
    with_store { SchedulingConversationStore.fetch(key_id:, id:) } || raise(NotFound)
  end

  def self.resolve(key_id:, input:)
    metadata = input.slice("account", "peer", "thread_id")
    message_id = input.fetch("in_reply_to")
    id = with_store do
      SchedulingConversationStore.resolve_message(key_id:, message_id:, **metadata.transform_keys(&:to_sym))
    end
    record = fetch(key_id:, id:)
    if record["status"] == "awaiting_reply" && record.slice(*metadata.keys) == metadata &&
       record.dig("offer", "message_id") == message_id
      return record
    end

    raise NotFound
  end

  def self.with_store
    yield
  rescue Conflict
    raise
  rescue StandardError => e
    warn "[SchedulingConversation] 会話の保存状態を確認できませんでした: #{e.class}"
    raise Unavailable, cause: nil
  end

  def self.view(record)
    view = record.slice(*PUBLIC_FIELDS)
    %w[booking approval search_windows].each { |key| view.delete(key) if view[key].nil? }
    view["offer"] = record["offer"].except("connection_id") if record["offer"]
    view
  end

  def initialize(key_id:, id:, booking:)
    @identity = { key_id:, id: }
    @booking = booking
  end

  def apply(input)
    current = self.class.fetch(**@identity)
    receipts = action_receipts(current, input)
    return [current, false] unless receipts

    check_version!(current, input.fetch("expected_version"))

    attributes = action_attributes(current, input)
    return [current, false] if attributes.nil? || unchanged_lookup?(current, input, attributes)

    saved = replace(current, attributes.merge(receipts))
    return [saved, true] unless starts_booking?(input, saved)

    [replace(saved, booking_attributes(@booking.book(saved))), true]
  end

  def approve(expected_version:, reply_message_id:)
    current = self.class.fetch(**@identity)
    check_version!(current, expected_version)
    ensure_state!(current, "owner_approval_pending")
    raise Conflict, "承認する返信を照合できません。" unless current.dig("reply", "message_id") == reply_message_id

    plan = @booking.approval_plan(current)
    attrs = booking_attributes({ "status" => "no_record" }.merge(plan))
    replace(current, attrs.merge("approved_slot" => current.fetch("approval"), "approval" => nil))
  end

  private

  def unchanged_lookup?(record, input, attrs)
    input["action"] == "lookup_booking" && record.slice(*attrs.keys) == attrs
  end

  # 操作ごとに状態と入力の照合先を明示する。
  def action_attributes(current, input) # rubocop:disable Metrics/CyclomaticComplexity
    action = input.fetch("action")
    case action
    when "prepare_offer" then prepare_offer(current, input)
    when "begin_send" then begin_send(current, input.fetch("operation_id"))
    when "check_send" then check_send(current, input.fetch("send_operation_id"))
    when "record_sent" then record_sent(current, input)
    when "receive_reply" then receive_reply(current, input)
    when "supersede_reply" then supersede_reply(current, input)
    when "lookup_booking", "resume_booking" then pending_booking(current, action)
    when "stop" then stop(current)
    end
  end

  def prepare_offer(current, input)
    ensure_state!(current, *OFFER_STATES)
    offer = @booking.offer(current, input.fetch("request_id"), input.fetch("selected_starts"))
    { "status" => "offer_ready", "offer" => offer, "sent_offer" => last_sent_offer(current),
      "connection_id" => offer.fetch("connection_id") }
  end

  def begin_send(current, operation_id)
    ensure_state!(current, "offer_ready", "confirmed")
    if current["status"] == "offer_ready"
      return offer_expired unless @booking.offer_current?(current)

      return { "status" => "offer_sending", "send_operation_id" => operation_id }
    end

    booking = @booking.lookup(current, check_calendar: true)
    return booking_attributes(booking) if booking["status"] == "cancelled"
    raise Unavailable unless booking == current["booking"]

    { "status" => "confirmation_sending", "send_operation_id" => operation_id }
  end

  def check_send(current, send_operation_id)
    ensure_state!(current, *SEND_STATES)
    verify_send!(current, send_operation_id)
    if current["status"] == "offer_sending"
      return offer_expired unless @booking.offer_current?(current)

      return
    end

    booking = @booking.lookup(current, check_calendar: true)
    return booking_attributes(booking).merge("send_operation_id" => nil) if booking["status"] == "cancelled"
    raise Unavailable unless booking == current["booking"]

    nil
  end

  def offer_expired = { "status" => "needs_offer", "send_operation_id" => nil }

  def record_sent(current, input)
    ensure_state!(current, "offer_sending", "confirmation_sending")
    verify_message!(current, input)
    verify_send!(current, input["send_operation_id"])

    attrs = { "thread_id" => input.fetch("thread_id"), "send_operation_id" => nil }
    message_id = input.fetch("message_id")
    if current["status"] == "offer_sending"
      bind_offer_message!(input)
      offer = current.fetch("offer").merge("message_id" => message_id)
      return attrs.merge("status" => "awaiting_reply", "offer" => offer, "sent_offer" => offer)
    end

    attrs.merge("status" => "completed", "confirmation_message_id" => message_id)
  end

  def bind_offer_message!(input)
    metadata = input.slice(*MESSAGE_FIELDS).transform_keys(&:to_sym)
    self.class.with_store { SchedulingConversationStore.bind_message(**@identity, **metadata) }
  end

  def receive_reply(current, input)
    ensure_state!(current, "awaiting_reply")
    verify_reply_message!(current, input, current.fetch("offer"))

    reply = input.slice(*REPLY_FIELDS)
    attrs = reply.key?("reply_kind") ? nonbooking_reply(reply) : agreed_reply(current, reply)
    reply_attributes(current, reply).merge(attrs)
  end

  def agreed_reply(current, reply)
    booking_plan_attributes(@booking.plan(current, reply))
  end

  def booking_plan_attributes(plan)
    return plan.merge("status" => "owner_approval_pending", "booking" => nil) if plan.key?("approval")

    booking_attributes({ "status" => "unknown" }.merge(plan))
  end

  def supersede_reply(current, input)
    ensure_state!(current, "awaiting_reply", "needs_offer", "offer_ready", "offer_sending", "booking_pending",
                  "owner_approval_pending")
    verify_superseded_send!(current, input)
    offer = last_sent_offer(current)
    raise Conflict, "送信済みの提示を照合できません。" unless offer

    verify_reply_message!(current, input, offer)
    require_unattempted!(lookup_pending(current)) if current["status"] == "booking_pending"
    reply = input.slice(*REPLY_FIELDS)
    reconfirming = reconfirming_saved_agreement?(current, input)
    attrs = reply_attributes(current, reply, reconfirming:)
    nonbooking_reply(reply, clarification_status: "awaiting_reply")
      .merge(attrs, "offer" => offer, "booking" => nil, "send_operation_id" => nil)
  end

  def verify_superseded_send!(current, input)
    return verify_send!(current, input["send_operation_id"]) if current["status"] == "offer_sending"
    return unless input.key?("send_operation_id")

    raise Conflict, "中止する候補の送信開始を照合できません。"
  end

  def nonbooking_reply(reply, clarification_status: "needs_offer")
    case reply.fetch("reply_kind")
    when "declined" then closed("declined")
    when "clarification" then { "status" => clarification_status }
    else { "status" => "needs_offer" }
    end
  end

  def reply_attributes(current, reply, reconfirming: false)
    windows = current["search_windows"] || current.dig("reply", "windows")
    windows = previous_search_windows(current) if reconfirming && current.dig("reply", "windows")
    window_agreement = reply.key?("windows") && !reply.key?("reply_kind")
    { "reply" => reply, "approval" => nil, "approved_slot" => nil, "search_windows" => reply["windows"] || windows,
      "previous_search_windows" => (windows if window_agreement) }
  end

  def previous_search_windows(record)
    return record["previous_search_windows"] if record.key?("previous_search_windows")

    windows = record["search_windows"]
    return unless windows

    # 旧記録では、同意と同じ時間帯に由来する検索条件を引き継がない。
    agreement = record.dig("reply", "windows")
    return if SchedulingTimeWindows.parse(windows).uniq.sort == SchedulingTimeWindows.parse(agreement).uniq.sort

    windows
  rescue ArgumentError
    nil
  end

  def last_sent_offer(record)
    record["sent_offer"] || (record["offer"] if record.dig("offer", "message_id"))
  end

  def pending_booking(current, action)
    ensure_state!(current, "booking_pending")
    booking = lookup_pending(current)
    return booking_attributes(booking) if action == "lookup_booking"

    require_unattempted!(booking)
    booking_plan_attributes(@booking.resume_plan(current))
  end

  def lookup_pending(current) = @booking.lookup(current, include_expired_query: true)

  def require_unattempted!(booking)
    return if booking["status"] == "no_record"

    raise Conflict, "元の予約依頼を照会し、未試行と確認できる場合だけ合意を変更または再開してください。"
  end

  def starts_booking?(input, saved)
    %w[receive_reply resume_booking].include?(input["action"]) && saved["status"] == "booking_pending"
  end

  def booking_attributes(booking)
    status = case booking["status"]
             when "confirmed" then "confirmed"
             when "cancelled" then return closed("booking_cancelled").merge("booking" => booking)
             when "rejected" then "needs_offer"
             else "booking_pending"
             end
    { "status" => status, "booking" => booking }
  end

  def stop(current)
    ensure_state!(current, *OFFER_STATES, "awaiting_reply", "owner_approval_pending")
    closed("stopped").merge("approval" => nil)
  end

  def closed(reason) = { "status" => "closed", "close_reason" => reason }

  def verify_message!(current, input)
    return if current.values_at("account", "peer") == input.values_at("account", "peer") &&
              (current["thread_id"].nil? || current["thread_id"] == input["thread_id"])

    raise Conflict, "送受信に使ったアカウント・相手・スレッドを照合できません。"
  end

  def verify_reply_message!(current, input, offer)
    verify_message!(current, input)
    return if offer["message_id"] == input["in_reply_to"] &&
              input.fetch("selected_position", 1) <= offer.fetch("slots").length

    raise Conflict, "現在の提示と返信の対象を照合できません。"
  end

  def verify_send!(current, send_operation_id)
    return if send_operation_id && current["send_operation_id"] == send_operation_id

    raise Conflict, "送信を開始した操作を照合できません。"
  end

  def ensure_state!(record, *statuses)
    return if statuses.include?(record.fetch("status"))

    raise Conflict, "会話の状態を確認してください。"
  end

  def check_version!(record, version)
    raise Conflict, "最新の会話を取得してください。" unless record.fetch("version") == version
  end

  def replayed?(saved, signature)
    return false unless saved
    return true if saved == signature

    raise Conflict, "同じ操作またはメッセージ ID が別の操作内容に使われています。"
  end

  def action_receipts(current, input)
    signature = digest(input.except("operation_id", "expected_version").sort.to_h)
    operation_key = "operation:#{input.fetch('operation_id')}"
    saved = current.fetch("receipts", {})
    return if replayed?(saved[operation_key], signature)

    message_key = action_message_key(current, input)
    return if message_key && replayed?(saved[message_key], signature)

    keys = [operation_key, message_key].compact
    { "receipts" => saved.merge(keys.to_h { |key| [key, signature] }) }
  end

  def action_message_key(current, input)
    # 同意の聞き返しでは元の受領記録を残し、同意の再配信による予約を防ぐ。
    return unless input.key?("message_id") && !reconfirming_saved_agreement?(current, input)

    "message:#{digest(input.values_at(*MESSAGE_FIELDS))}"
  end

  def reconfirming_saved_agreement?(current, input)
    return false unless input["action"] == "supersede_reply" && input["reply_kind"] == "clarification" &&
                        %w[booking_pending owner_approval_pending].include?(current["status"])

    saved_reply = current.fetch("reply")
    return false if saved_reply.key?("reply_kind")

    agreement = saved_reply.key?("windows") || saved_reply.key?("selected_position")
    agreement && saved_reply.values_at("message_id", "in_reply_to") == input.values_at("message_id", "in_reply_to")
  end

  def replace(before, attrs)
    self.class.with_store do
      SchedulingConversationStore.update(**@identity) do |current|
        check_version!(current, before.fetch("version"))
        current.merge(attrs, "version" => current.fetch("version") + 1)
      end
    end || raise(NotFound)
  end

  def digest(value) = Digest::SHA256.hexdigest(JSON.generate(value))
end
