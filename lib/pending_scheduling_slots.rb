# frozen_string_literal: true

require_relative "event"
require_relative "ticket_store"

# Google の一覧にまだ出ない予約でも、保存済みの選定枠はその連携先の空き候補から除く。
module PendingSchedulingSlots
  class Unavailable < StandardError; end

  module_function

  def events(connection_id:, now:)
    TicketStore.pending_for_availability(now: now).flat_map do |ticket|
      next [] unless same_connection?(ticket, connection_id)

      slots(ticket).map { |slot| busy_event(slot) }
    end
  rescue StandardError => e
    warn "[PendingSchedulingSlots] 未確認の予約枠の読み込み失敗: #{e.class}"
    raise Unavailable, "未確認の予約枠を読み込めません", cause: nil
  end

  def known_connection?(value) = value.is_a?(String) && !value.empty?

  def same_connection?(ticket, connection_id)
    key = TicketStatus.scheduling?(ticket) ? "scheduling_connection_id" : "calendar_connection_id"
    original = ticket.fetch(key)
    raise ArgumentError unless known_connection?(connection_id) && known_connection?(original)

    original == connection_id
  end

  def slots(ticket)
    return [ticket] unless ticket["status"] == "held" || ticket.key?("holds")

    holds = ticket.fetch("holds")
    raise ArgumentError unless holds.is_a?(Array) && !holds.empty?

    holds
  end

  def busy_event(ticket)
    starts_at = Time.iso8601(ticket.fetch("slot_start"))
    ends_at = Time.iso8601(ticket.fetch("slot_end"))
    raise ArgumentError unless starts_at < ends_at

    Event.new(starts_at: starts_at, ends_at: ends_at, all_day: false)
  end
end
