# frozen_string_literal: true

require "date"

# 秘書の依頼記録は発行週のバケットに保存する。確定の試行は発行から最大24時間後で、
# そこから30日間参照するため、検索と更新には KEEP_WEEKS の全バケットを使う。
module FileSchedulingTickets
  def create_scheduling!(token, attrs:, now: Time.now)
    @lock.synchronize do
      next false if scheduling_bucket(token, now: now)

      write_new_ticket(TicketTransitions.create_scheduling(token, attrs: attrs, now: now), now: now)
      true
    end
  end

  def find_scheduling(token, now: Time.now, include_expired: false)
    _, bucket = scheduling_bucket(token, now: now)
    return nil unless bucket

    ticket = bucket[token]
    deadline = TicketStatus.scheduling_expires_at(ticket, token: token)
    ticket if include_expired || now < deadline
  end

  def update_scheduling!(token, from:, attrs:, now: Time.now)
    apply_scheduling_transition(token, now: now) do |ticket|
      TicketTransitions.update_scheduling(ticket, from: from, attrs: attrs, now: now)
    end
  end

  def remember_scheduling_reference!(token, fingerprint:, reference:, now: Time.now)
    apply_scheduling_transition(token, now: now) do |ticket|
      TicketTransitions.remember_scheduling_reference(ticket, fingerprint: fingerprint, reference: reference)
    end
  end

  def scheduling_pending(now: Time.now)
    keys = recent_bucket_keys(now, FileTicketStore::KEEP_WEEKS)
    scheduling_records("scheduling_pending", now: now, keys: keys).sort_by { |ticket| ticket["attempted_at"] }.reverse
  end

  def scheduling_queries(now: Time.now)
    cutoff = now - TicketStatus::SCHEDULING_QUERY_TTL
    scheduling_records("scheduling_query", now: now, keys: bucket_keys_between(now: now, cutoff: cutoff))
  end

  def pending_availability_candidates(now:)
    load_scheduling_buckets(recent_bucket_keys(now, FileTicketStore::KEEP_WEEKS))
  end

  def tickets_for_api_id(now:, cutoff:)
    load_scheduling_buckets(bucket_keys_between(now: now, cutoff: cutoff)).map do |ticket|
      [ticket, Time.iso8601(ticket.fetch("created_at"))]
    end
  end

  private

  def apply_scheduling_transition(token, now:)
    apply_transition(token, now: now, weeks: FileTicketStore::KEEP_WEEKS, strict: true) do |ticket|
      next unless now < TicketStatus.scheduling_expires_at(ticket, token: token)

      yield ticket
    end || false
  end

  def scheduling_records(status, now:, keys:)
    load_scheduling_buckets(keys).select do |ticket|
      ticket["status"] == status && now < TicketStatus.scheduling_expires_at(ticket)
    end
  end

  def load_scheduling_buckets(keys)
    keys.flat_map { |key| load_bucket(key, strict: true).values }
  end

  # 夏時間の切替があっても跨いだ週をすべて読むように、ローカルの日付を週ごとに進める。
  def bucket_keys_between(now:, cutoff:)
    bucket_keys_by_date(cutoff.getlocal.to_date, now.getlocal.to_date)
  end

  def bucket_keys_by_date(first_day, last_day)
    first_monday = first_day - (first_day.cwday - 1)
    first_monday.step(last_day, 7).map { |day| bucket_key(day) }
  end

  def scheduling_bucket(token, now:)
    find_bucket(token, now: now, weeks: FileTicketStore::KEEP_WEEKS, strict: true)
  end
end
