# frozen_string_literal: true

require_relative "availability_search"
require_relative "scheduling_policy"
require_relative "scheduling_time_windows"

class SchedulingAvailabilitySearch < AvailabilitySearch
  Result = Struct.new(:slots, :unsearched_start_date, :unsearched_end_date, keyword_init: true)

  LEAVE_TERMS = %w[夏休み 休暇 休み 有休 有給 年休 代休 振休 PTO Vacation].freeze

  # Google の取得範囲にはカレンダーのタイムゾーンで解釈された終日予定が含まれる。
  # 両端を 2 日広げて時差を吸収し、候補を塞ぐ日は Google の日付をそのまま使う。
  EVENT_RANGE_MARGIN_DAYS = 2

  def initialize(settings:, calendar_client:, pending_events: nil, step_minutes: FreeSlotFinder::STEP_MINUTES,
                 exclude_original: nil)
    @exclude_original = exclude_original
    super(settings:, calendar_client:, pending_events:, step_minutes:)
    @policy = SchedulingPolicy.new(settings)
  end

  # 開始・終了の日付は Date、所要時間は検証済みの分数を受け取る。
  def search(start_date:, end_date:, duration_minutes:, now: Time.now)
    dates, _, unsearched_start_date = business_dates(start_date..end_date)
    slots = dates.empty? ? [] : slots_by_date(dates, duration_minutes, now).flat_map(&:last)
    build_result(slots, unsearched_start_date, end_date)
  end

  # 許可された開始時刻（Time）、または許可された時間帯（Time の組）のどちらか一方を受け取る。
  def search_allowed(start_date:, end_date:, duration_minutes:, allowed_starts: nil, allowed_windows: nil,
                     now: Time.now)
    raise ArgumentError, "one allowed time constraint is required" if allowed_starts.nil? == allowed_windows.nil?

    permitted, permitted_end_date = permitted_dates(start_date..end_date, allowed_starts, allowed_windows)
    dates, _, unsearched_start_date = business_dates(permitted)
    slots = slots_on_permitted_dates(dates, duration_minutes, now)
            .select { |slot| permitted_slot?(slot, allowed_starts, allowed_windows) }
    build_result(slots, unsearched_start_date, permitted_end_date)
  end

  private

  def build_result(slots, unsearched_start_date, end_date)
    Result.new(
      slots: prioritized(slots),
      unsearched_start_date: unsearched_start_date,
      unsearched_end_date: unsearched_start_date && end_date
    )
  end

  def permitted_dates(period, starts, windows)
    return permitted_start_dates(period, starts) if starts

    ranges = windows.filter_map { |start, finish| intersect_dates(period, start, finish) }.uniq
    dates = ranges.sort_by(&:begin).lazy.flat_map(&:lazy).uniq
    [dates, ranges.map(&:end).max]
  end

  def permitted_start_dates(period, starts)
    dates = starts.map { |start| start.getlocal.to_date }.select { |date| period.cover?(date) }.uniq.sort
    [dates, dates.last]
  end

  def intersect_dates(period, start, finish)
    return if finish <= start

    last_day = finish.getlocal.to_date
    last_day -= 1 if finish == local_midnight(last_day)
    first = [period.begin, start.getlocal.to_date].max
    last = [period.end, last_day].min
    first..last if first <= last
  end

  # 離れた許可日を一つの取得範囲にまとめると、間の予定で Google の取得上限に達し得る。
  def slots_on_permitted_dates(dates, duration_minutes, now)
    return [] if dates.empty?

    pending_events = pending_busy_events(now)
    dates.slice_when { |previous, date| date > previous + 1 }.flat_map do |consecutive|
      slots_by_date(consecutive, duration_minutes, now, pending_events: pending_events).flat_map(&:last)
    end
  end

  def permitted_slot?(slot, starts, windows)
    return starts.include?(slot.starts_at) if starts

    SchedulingTimeWindows.cover?(windows, slot.starts_at, slot.ends_at)
  end

  def prioritized(slots)
    return slots unless @policy.prefer_morning?

    morning, afternoon = slots.partition do |slot|
      date = slot.starts_at.to_date
      slot.ends_at <= Time.local(date.year, date.month, date.day, 12)
    end
    morning + afternoon
  end

  def slots_on_date(date, duration_minutes, events)
    return [] if events.any? { |event| blocks_date?(event, date) }

    slots = super
    @policy.protect_lunch? ? slots.reject(&:lunch) : slots
  end

  def blocks_date?(event, date)
    return false unless event.all_day && event.starts_at <= date && date < event.ends_at

    !event.transparent || leave_title?(event.title)
  end

  def leave_title?(title)
    normalized = title.to_s.unicode_normalize(:nfkc)
    leave_term, leave_application = leave_patterns
    leave_term.match?(normalized.gsub(leave_application, " "))
  end

  def leave_patterns
    @leave_patterns ||= begin
      terms = (LEAVE_TERMS + @policy.leave_terms).map { |term| term.unicode_normalize(:nfkc).strip }.uniq
      alternatives = terms.sort_by { |term| -term.length }.map { |term| leave_term_pattern(term) }.join("|")
      [
        Regexp.new(alternatives, Regexp::IGNORECASE),
        Regexp.new("(?>#{alternatives})+(?:の)?(?:申請締切|申請期限)", Regexp::IGNORECASE)
      ]
    end
  end

  def leave_term_pattern(term)
    boundary = "[\\p{Latin}\\p{N}_]"
    prefix = "(?<!#{boundary})" if /\A\p{Latin}/.match?(term)
    suffix = "(?!#{boundary})" if /\p{Latin}\z/.match?(term)
    "#{prefix}#{Regexp.escape(term)}#{suffix}"
  end

  def fetch_events(first_date, last_date)
    options = {
      time_min: local_midnight(first_date - EVENT_RANGE_MARGIN_DAYS),
      time_max: local_midnight(last_date + 1 + EVENT_RANGE_MARGIN_DAYS),
      for_scheduling: true
    }
    options[:exclude_original] = @exclude_original if @exclude_original
    @calendar_client.list_events(**options)
  end

  def local_midnight(date)
    Time.local(date.year, date.month, date.day)
  end
end
