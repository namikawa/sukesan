# frozen_string_literal: true

require "securerandom"
require "time"

class SlackSchedulingWorker
  module Followup # rubocop:disable Metrics/ModuleLength
    INITIAL_PENDING = "initial_post_pending"
    WAITING_KINDS = %w[initial_offer counteroffer clarification].freeze
    POST_STATUSES = %w[posting sent unconfirmed].freeze
    ACCESS_DENIED = "access_denied"
    OWNER_LOOKUP_FAILED = "Slack の日程調整案件の照会ができませんでした。接続と認証の設定を確認してください。"
    UPDATE_CONFLICT = "期限を更新できませんでした。案件を再照会してください。"
    PAST_DEADLINE = "期限は未来の日時を指定してください。"

    def waiting_cases
      incomplete = false
      cases = authorized_cases(case_ids, waiting_only: true).filter_map do |state, record|
        next unless record["status"] == "awaiting_reply"

        wait = current_wait(state, record, checked_only: true)
        incomplete = true if incomplete_wait?(state, record, wait)
        followup_detail_snapshot(state, record, followup_fields(state, wait)) if wait
      end
      { "cases" => cases, "incomplete" => incomplete }
    rescue SystemCallError, IOError
      raise Error, INVALID_STORAGE, cause: nil
    end

    def followup_detail(id:)
      state, record = authorized_case(id)
      wait = followup_wait(state, record)
      fields = followup_fields(state, wait)
      fields["incomplete"] = true if incomplete_wait?(state, record, wait)
      followup_detail_snapshot(state, record, fields)
    end

    def set_followup(id:, version:, followup_at:)
      validate_case_id!(id)
      with_lock(id) do
        state, record = authorized_case(id)
        wait = followup_wait(state, record)
        raise FollowupConflict, UPDATE_CONFLICT if wait.nil? || POST_STATUSES.include?(state["followup_status"])

        deadline = normalize_followup_at(followup_at)
        update_followup(state, record, wait, version, deadline)
      end
    rescue SystemCallError, IOError
      raise Error, INVALID_STORAGE, cause: nil
    end

    private

    def authorized_case(id)
      validate_case_id!(id)
      state, record = authorized_cases([id]).first
      raise Error, INVALID_CASE unless state

      [state, record]
    end

    def authorized_cases(ids, waiting_only: false)
      candidates = {}
      records = @workflow.followup_cases do |account|
        candidates = owner_candidates(ids, account, waiting_only)
        candidates.keys
      end
      records.filter_map { |record| authorized_local_case(record, candidates) }
    rescue SlackSchedulingClient::RateLimited, SlackSchedulingClient::AccessDenied
      raise
    rescue SlackSchedulingClient::RequestError, SchedulingAvailabilityClient::RequestError, SlackSchedulingWorkflow::Error
      raise Error, OWNER_LOOKUP_FAILED, cause: nil
    end

    def owner_candidates(ids, account, waiting_only)
      ids.each_with_object({}) do |id, candidates|
        state = read_owner_case(id)
        next if state && (state["account"] != account || (waiting_only && !active_case?(state)))

        candidates[id] = state
      end
    end

    def authorized_local_case(record, candidates)
      id = record["id"]
      return unless candidates.key?(id)

      state = candidates[id]
      [state, record] if state.nil? || state.values_at("account", "peer") == record.values_at("account", "peer")
    end

    def read_owner_case(id)
      read_case(id)
    rescue Error, SystemCallError, IOError, JSON::ParserError
      nil
    end

    def followup_wait(state, record)
      return { "kind" => INITIAL_PENDING } if initial_post_pending?(state, record)

      current_wait(state, record) || recorded_sent_offer_wait(state, record)
    end

    def initial_post_pending?(state, record)
      active_case?(state) && SlackSchedulingFollowup::INITIAL_OFFER_STATES.include?(record["status"]) &&
        state.values_at("thread_ts", "offer_ts").all?(&:nil?) &&
        record.values_at("thread_id", "offer_message_id").all?(&:nil?) &&
        [nil, "ready", "rate_limited"].include?(state.dig("delivery", "stage"))
    end

    def current_wait(state, record, checked_only: false)
      return if !active_reply_wait?(state, record) || answered_wait?(state)

      confirmed = state["waiting"]
      return confirmed if confirmed_wait?(state, confirmed)
      return if checked_only || !state["followup_version"]

      pending = state["followup_wait"]
      pending.slice("kind", "message_ts") if matching_wait?(state, pending)
    end

    def active_case?(state) = state && %w[active needs_attention].include?(state["status"])

    def active_reply_wait?(state, record)
      active_case?(state) && record["status"] == "awaiting_reply" && same_offer?(state, record)
    end

    def same_offer?(state, record)
      matching_offer_ids?(record, *state.values_at("thread_ts", "offer_ts"))
    end

    def matching_offer_ids?(record, thread, offer)
      [thread, offer].all? { |value| ascii_match?(SlackSchedulingClient::TIMESTAMP, value) } &&
        [thread, offer] == record.values_at("thread_id", "offer_message_id")
    end

    def recorded_sent_offer_wait(state, record)
      return unless active_case?(state) && record["status"] == "awaiting_reply" && !answered_wait?(state)

      wait = state["followup_wait"]
      return unless state["followup_version"] && wait.is_a?(Hash) && recorded_sent_offer?(state, record, wait)

      wait.slice("kind", "message_ts")
    end

    def recorded_sent_offer?(state, record, wait)
      delivery = state["delivery"]
      return false unless delivery.is_a?(Hash)

      kind = state["offer_ts"] ? "counteroffer" : "initial_offer"
      sent = wait["message_ts"]
      delivery.values_at("kind", "stage", "message_ts") == ["offer", "sent", sent] &&
        wait["kind"] == kind && ascii_match?(SlackSchedulingClient::DM_ID, state["channel"]) &&
        matching_offer_ids?(record, state["thread_ts"] || sent, sent)
    end

    def matching_wait?(state, wait)
      return false unless wait.is_a?(Hash) && WAITING_KINDS.include?(wait["kind"])

      message = wait["kind"] == "clarification" ? state["clarification_ts"] : state["offer_ts"]
      wait["message_ts"] == message && ascii_match?(SlackSchedulingClient::TIMESTAMP, message)
    end

    def confirmed_wait?(state, wait)
      return false unless matching_wait?(state, wait)

      SchedulingTimeWindows.parse_timestamp(wait["checked_at"])
    rescue ArgumentError
      false
    end

    def incomplete_wait?(state, record, wait)
      return false unless record["status"] == "awaiting_reply"
      return true unless state && same_offer?(state, record)
      return false if answered_wait?(state)

      followup_check_failed?(state) || !wait&.key?("checked_at")
    end

    def followup_check_failed?(state)
      state["notice"] == "slack_access_denied" || state["followup_unchecked"] == true
    end

    def answered_wait?(state)
      wait = state["followup_wait"]
      wait.is_a?(Hash) && wait["answered"] == true
    end

    def followup_detail_snapshot(state, record, fields)
      detail = snapshot(state, include_booking_change: completed_thread_matches?(state, record))
      detail.compact.merge(record.slice("title", "peer")).merge(fields)
    end

    def completed_thread_matches?(state, record)
      thread = state["thread_ts"]
      record["status"] == "completed" && ascii_match?(SlackSchedulingClient::TIMESTAMP, thread) &&
        thread == record["thread_id"]
    end

    def followup_fields(state, wait)
      return {} unless wait

      kind = wait.fetch("kind")
      fields = { "waiting_kind" => kind, "followup_at" => state["followup_at"],
                 "followup_status" => public_followup_status(state), "version" => followup_version(state, wait) }
      return fields if kind == INITIAL_PENDING

      since = Time.at(Rational(wait.fetch("message_ts"))).utc.iso8601
      fields.merge("waiting_since" => since).merge(wait.slice("checked_at"))
    end

    def public_followup_status(state)
      status = state["followup_status"]
      return status if status == ACCESS_DENIED || POST_STATUSES.include?(status)

      state["followup_at"] ? "scheduled" : "unset"
    end

    def followup_version(state, wait)
      state["followup_version"] ||
        Digest::SHA256.hexdigest(JSON.generate([state.fetch("id"), *wait.values_at("kind", "message_ts")]))
    end

    def normalize_followup_at(value)
      return if value.nil?

      SchedulingTimeWindows.normalized_timestamp(SchedulingTimeWindows.parse_timestamp(value))
    rescue ArgumentError
      raise Error, "期限はタイムゾーン付きの日時（秒まで）で指定してください。", cause: nil
    end

    def validate_future_followup!(deadline)
      return if deadline.nil? || SchedulingTimeWindows.parse_timestamp(deadline) > Time.now

      raise PastFollowupDeadline, PAST_DEADLINE
    end

    def update_followup(state, record, wait, version, deadline)
      current = followup_version(state, wait)
      previous = state["followup_update"]
      if same_followup_update?(previous, version, deadline, current)
        return followup_detail_snapshot(state, record, previous.fetch("result"))
      end
      raise FollowupConflict, UPDATE_CONFLICT unless version == current

      validate_future_followup!(deadline)
      result = persist_followup_update(state, record, wait, version, deadline)
      followup_detail_snapshot(state, record, result)
    end

    def persist_followup_update(state, record, wait, version, deadline)
      updated = state.merge("followup_at" => deadline, "followup_version" => SecureRandom.hex(16))
      updated["followup_status"] = nil if state["followup_status"] == ACCESS_DENIED
      result = followup_fields(updated, wait)
      result["incomplete"] = true if incomplete_wait?(updated, record, wait)
      updated["followup_update"] = { "version" => version, "followup_at" => deadline,
                                     "result_version" => result.fetch("version"), "result" => result }
      write_case(state.fetch("id"), updated)
      result
    end

    def same_followup_update?(previous, version, deadline, current)
      previous.is_a?(Hash) &&
        previous.values_at("version", "followup_at", "result_version") == [version, deadline, current]
    end
  end # rubocop:enable Metrics/ModuleLength
end
