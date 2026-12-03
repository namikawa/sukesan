# frozen_string_literal: true

module SchedulingBookingChangeExecution # rubocop:disable Metrics/ModuleLength
  private

  def execute(input)
    verify_execute!(input)

    execution_id = execution_fingerprint(input)
    return verify_execution_replay!(execution_id) unless ready_to_execute?
    return finish("rejected", reason: "booking_cancelled", execution_id:) unless @ticket["status"] == "used"
    return expire_unstarted(execution_id:) if start_expired?

    context = execute_context(input)
    return unless context
    return finish("unchanged", through: input.fetch("processed_through"), execution_id:) if keep_original?

    begin_trial(input, execution_id:)
    send_trial(*context)
  end

  def verify_execution_replay!(execution_id)
    saved = @change["execution_fingerprint"]
    conflict! if saved && saved != execution_id
  end

  def ready_to_execute?
    return false unless %w[ready waiting_webhook].include?(@change["status"]) && !protected_trial?

    selected_operation?
  end

  def verify_execute!(input)
    conflict! unless @change["confirmation_message_id"] == input["confirmation_message_id"]
    conflict! unless @change["evidence"] == ordered_evidence(input.fetch("evidence"))
    verify_execution_selection!(input)

    through = timestamp(input["processed_through"])
    conflict! unless recent_enough?(through, timestamp(@change["processed_through"]))
  end

  def verify_execution_selection!(input)
    if @change["selection"]
      verify_offer!(input)
      conflict! unless @change["selection"] == input["selection"]
    elsif input.key?("selection")
      conflict!
    end
  end

  def execute_context(input)
    return wait_for_webhook unless SlackNotifier.configured?

    reason = delegation_problem
    return stop_for_consultation(reason) if reason

    return stop_for_consultation("owner_approval_required", "approval_required" => true) unless approved_or_delegated?

    verified_destination(input.fetch("processed_through"))
  end

  def verified_destination(through)
    event = read_calendar { calendar&.original_event(@ticket) }
    return stop_for_consultation("original_unverified") unless event

    target = destination
    return if target && !slot_still_open?(event, target, through)

    [event, target]
  end

  def slot_still_open?(event, target, through)
    available = read_calendar do
      calendar.available?(@ticket, original_event: event, starts_at: target.first, ends_at: target.last, now: now)
    end
    return true if available == true
    return stop_for_consultation("original_unverified") if available.nil?

    persist_changes(offer_plan(@change.merge("processed_through" => through), event, reason: "slot_taken"))
    false
  end

  def begin_trial(input, execution_id:)
    persist(
      "trial_phase" => "prepared", "protected" => true, "processed_through" => input["processed_through"],
      "execution_fingerprint" => execution_id,
      "calendar_identity" => @calendar_identity, "connection_id" => @connection_id,
      "event_id" => @ticket.fetch("event_id"), "event_etag" => @ticket["scheduling_event_etag"]
    )
  end

  def send_trial(event, target)
    return expire_unstarted unless calendar.sendable?(@ticket, destination: target, now: now)

    persist("trial_phase" => "sending", "status" => "unknown", "reason" => "result_unconfirmed")
    # 保存処理にかかった時間も含めて送信期限を判定する。
    return expire_unstarted(before_send: true) unless calendar.sendable?(@ticket, destination: target, now: now)

    result, etag = read_calendar do
      calendar.apply(@ticket, original_event: event, operation_id: @change.fetch("id"), destination: target)
    end
    case result
    when :confirmed then finish(target ? "rescheduled" : "cancelled", event_etag: etag)
    when :rejected then refused_trial
    else mark_unknown("result_unconfirmed")
    end
  end

  def refused_trial
    persist("trial_phase" => "unverified_original", "unsent_reason" => "upstream_rejected")
    reconcile_original
  end

  def reconcile(_input)
    if @change["trial_phase"] == "unverified_original"
      reconcile_original
    elsif protected_trial?
      reconcile_trial
    elsif !terminal? && start_expired?
      expire_unstarted
    end
  end

  def reconcile_trial
    target = destination
    result, etag = read_calendar do
      calendar&.reconcile(@ticket, operation_id: @change.fetch("id"), destination: target)
    end
    if target && result == :confirmed
      finish("rescheduled", result_etag: etag)
    else
      mark_unknown("result_unconfirmed")
    end
  end

  def finish(status, event_etag: nil, result_etag: event_etag, reason: nil, manual: false,
             through: @change["processed_through"],
             execution_id: @change["execution_fingerprint"], actual_slot: nil)
    result = @change.merge(
      "status" => status, "protected" => false, "trial_phase" => "finished", "reason" => reason,
      "approval_required" => false, "manual" => manual, "processed_through" => through,
      "peer_delivery" => ("pending" if status != "rejected" || reason == "upstream_rejected"),
      "result_etag" => result_etag,
      "execution_fingerprint" => execution_id, "actual_slot" => actual_slot
    )
    persist_changes(add_owner_notice(result, "result"), **result_ticket_attrs(result, event_etag:))
  end

  def result_ticket_attrs(result, event_etag:)
    case result["status"]
    when "rescheduled"
      slot = result["actual_slot"] || result.fetch("destination")
      starts_at, ends_at = slot.fetch_values("starts_at", "ends_at")
      { "slot_start" => starts_at, "slot_end" => ends_at, "scheduling_event_etag" => event_etag }
    when "cancelled"
      { "status" => "cancelled", "google_deleted" => true, "cancelled_at" => now.iso8601 }
    else {}
    end
  end

  def mark_unknown(reason)
    change = @change.merge("protected" => true, "trial_phase" => "sending", "approval_required" => false)
    persist_changes(consult(change, reason, status: "unknown"))
  end

  def expire_unstarted(before_send: false, execution_id: @change["execution_fingerprint"])
    return unless releasable_trial?("request_expired", before_send:)

    finish("rejected", reason: "request_expired", execution_id:)
    nil
  end

  # prepared は保存済みでも Google には未送信。送信する直前に時刻が進んだ場合も、この呼び出しが未送信と知っている。
  # 保護を解除する前には元日時に予定が残っていることを確かめる。
  def releasable_trial?(reason, before_send: false)
    return true unless @change["protected"] == true
    return false unless before_send || @change["trial_phase"] == "prepared"
    return true if original_at_saved_slot?

    held = @change.merge("trial_phase" => "unverified_original", "unsent_reason" => reason,
                         "approval_required" => false)
    persist_changes(consult(held, "original_unverified", status: "unknown"))
    false
  end

  def reconcile_original
    reason = @change.fetch("unsent_reason")
    return finish("rejected", reason:) if original_at_saved_slot?
    return unless reason == "upstream_rejected"

    persist_changes(consult(@change, "upstream_rejected_original_unverified", status: "unknown"))
  end

  def original_at_saved_slot?
    read_calendar { calendar&.original_at?(@ticket) } == true
  end

  def wait_for_webhook
    return unless releasable_trial?("webhook_not_configured")

    persist(webhook_wait)
    nil
  end

  def webhook_wait
    { "status" => "waiting_webhook", "reason" => "webhook_not_configured", "protected" => false, "trial_phase" => nil }
  end

  def stop_for_consultation(reason, attrs = {})
    return unless releasable_trial?(reason)

    change = @change.merge("protected" => false, "trial_phase" => nil).merge(attrs)
    persist_changes(consult(change, reason))
    nil
  end

  def approval_binding(change = @change)
    change.slice("kind", "confirmation_message_id", "evidence", "selection", "offer_message_id",
                 "offer_version", "original", "destination")
  end

  def approved_or_delegated?(change = @change)
    keep_original?(change) || change["approval"] == approval_binding(change) ||
      change.values_at("original", "destination").compact.all? { |slot| within_period?(slot) }
  end

  def record_manual_result(outcome, declared_slot)
    case outcome
    when "unchanged"
      verify_manual_slot(@change.fetch("original"))
      if @change["unsent_reason"] == "upstream_rejected"
        finish("rejected", reason: "upstream_rejected", manual: true)
      else
        finish("unchanged", manual: true)
      end
    when "cancelled"
      verify_manual_slot(nil)
      finish("cancelled", manual: true)
    when "moved", "rescheduled"
      slot = outcome == "moved" ? manually_observed_slot(declared_slot) : @change.fetch("destination")
      finish("rescheduled", actual_slot: slot, result_etag: verify_manual_slot(slot), manual: true)
    end
  end

  def manually_observed_slot(slot)
    period = parse_slot(slot)
    conflict! if period == parse_slot(@change.fetch("original"))

    format_slot(*period)
  rescue ArgumentError
    conflict!
  end

  def verify_manual_slot(slot)
    status, observed, etag = read_calendar { calendar&.current_occurrence(@ticket) }
    return unless status == :present

    raise SchedulingBookingChange::ManualResultMismatch unless slot && observed && observed == parse_slot(slot)

    etag
  end

  def read_calendar
    yield
  rescue StandardError => e
    warn "[SchedulingBookingChange] Google 予定を確認できませんでした: #{e.class}"
    nil
  end
end
