# frozen_string_literal: true

require "digest"
require "json"

module SchedulingBookingChangeReceipts
  private

  def execution_fingerprint(input)
    evidence = ordered_evidence(input.fetch("evidence")).map { |item| item.values_at("message_id", "version") }
    selection = input["selection"]&.values_at("message_id", "version")
    fields = input.values_at("confirmation_message_id", "processed_through", "offer_message_id", "offer_version")
    Digest::SHA256.hexdigest(JSON.generate([fields, evidence, selection]))
  end

  # 新しい操作へ切り替える書き込みに、前の操作の結果と再送の照合に必要な情報を含める。
  def archive_current_change
    return {} unless @change

    result = self.class.view(@change).except("evidence", "selection", "slots", "observed_slots")
    receipt = { "result" => result, "execution_fingerprint" => @change["execution_fingerprint"] }
    { "booking_change_receipts" => closed_receipts.merge(@change.fetch("id") => receipt) }
  end

  def closed_receipts = @ticket.fetch("booking_change_receipts", {})

  def replay_closed_change(input)
    receipt = closed_receipts[input.fetch("change_id")]
    conflict! unless receipt && matching_closed_request?(receipt, input)

    receipt.fetch("result")
  end

  def matching_closed_request?(receipt, input)
    case input.fetch("action")
    when "reconcile"
      true
    when "execute"
      receipt["execution_fingerprint"] == execution_fingerprint(input)
    when "result_sent"
      receipt.dig("result", "result_message_id") == input.fetch("message_id")
    else
      false
    end
  end
end
