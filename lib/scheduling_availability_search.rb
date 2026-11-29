# frozen_string_literal: true

require_relative "availability_search"

class SchedulingAvailabilitySearch < AvailabilitySearch
  Result = Struct.new(:slots, :unsearched_start_date, keyword_init: true)

  LEAVE_TERM = /夏休み|休暇|休み|有休|有給|年休|代休|振休|(?<![\p{Latin}\p{N}_])(?:PTO|Vacation)(?![\p{Latin}\p{N}_])/i
  LEAVE_APPLICATION = /(?:#{LEAVE_TERM})+(?:の)?(?:申請締切|申請期限)/

  # Google の取得範囲にはカレンダーのタイムゾーンで解釈された終日予定が含まれる。
  # 両端を 2 日広げて時差を吸収し、候補を塞ぐ日は Google の日付をそのまま使う。
  EVENT_RANGE_MARGIN_DAYS = 2

  # 開始・終了の日付は Date、所要時間は検証済みの分数を受け取る。
  def search(start_date:, end_date:, duration_minutes:, now: Time.now)
    dates, _, unsearched_start_date = business_dates_in_range(start_date, end_date)
    slots = dates.empty? ? [] : slots_by_date(dates, duration_minutes, now).flat_map(&:last)
    Result.new(slots: slots, unsearched_start_date: unsearched_start_date)
  end

  private

  def slots_on_date(date, duration_minutes, events)
    return [] if events.any? { |event| blocks_date?(event, date) }

    super.reject(&:lunch)
  end

  def blocks_date?(event, date)
    return false unless event.all_day && event.starts_at <= date && date < event.ends_at

    !event.transparent || leave_title?(event.title)
  end

  def leave_title?(title)
    normalized = title.to_s.unicode_normalize(:nfkc)
    LEAVE_TERM.match?(normalized.gsub(LEAVE_APPLICATION, " "))
  end

  def fetch_events(first_date, last_date)
    @calendar_client.list_events(
      time_min: local_midnight(first_date - EVENT_RANGE_MARGIN_DAYS),
      time_max: local_midnight(last_date + 1 + EVENT_RANGE_MARGIN_DAYS),
      for_scheduling: true
    )
  end

  def local_midnight(date)
    Time.local(date.year, date.month, date.day)
  end
end
