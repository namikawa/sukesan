# frozen_string_literal: true

require "time"

# 指定日の営業時間内で、指定した所要時間ぶんの空き時間候補を算出する。
# 既存の予定（busy_events）と重ならない開始時刻を STEP_MINUTES 刻みで列挙する。
#
# あわせて、昼休憩（lunch_start〜lunch_end の間に連続 lunch_minutes 分）を確保するため、
# 「その枠を入れると休憩用の連続空きが lunch_minutes 分未満になる」候補には lunch フラグを立てる。
# 候補自体は残す（急ぎの予定のために選択できる）が、UI 側で控えめに表示する想定。
# 休憩時間帯・必要分数は設定から変更できる（lunch_minutes が 0 以下なら警告しない）。
# 件名に「ランチ」「らんち」「lunch」を含む時間指定の予定が当日の 10:00〜16:00 に既にある日は、
# その予定自体を昼休憩とみなし、候補への警告は行わない（確保済みのため）。
class FreeSlotFinder
  Slot = Struct.new(:starts_at, :ends_at, :lunch, keyword_init: true)

  # 候補の開始時刻の刻み（分）。営業開始からこの間隔で候補を並べる。
  STEP_MINUTES = 30

  # カレンダー上の既存ランチ予定とみなす件名のパターン（lunch は大文字小文字を問わない）。
  LUNCH_TITLE_PATTERN = /ランチ|らんち|lunch/i
  # 既存ランチ予定を探す当日の時間レンジ。設定の昼休憩時間帯（lunch_start〜lunch_end）より広い
  # 固定レンジで見る（例: 休憩帯 11:00〜14:00 の外の 14:00〜14:30 のランチ予定でも、
  # 本人がランチを確保済みなら警告は不要なため）。
  LUNCH_EVENT_SCAN_START = "10:00"
  LUNCH_EVENT_SCAN_END = "16:00"

  def initialize(business_start:, business_end:, business_days: (0..6).to_a,
                 lunch_start: "11:00", lunch_end: "14:00", lunch_minutes: 60, step_minutes: STEP_MINUTES)
    raise ArgumentError unless step_minutes.is_a?(Integer) && step_minutes.positive?

    @business_start = business_start
    @business_end = business_end
    @business_days = business_days
    @lunch_start = lunch_start
    @lunch_end = lunch_end
    @lunch_minutes = lunch_minutes.to_i
    @step_seconds = step_minutes * 60
  end

  # date: Date、duration_minutes: Integer、busy_events: Array<Event>
  def find(date:, duration_minutes:, busy_events:)
    return [] if duration_minutes <= 0
    return [] unless @business_days.include?(date.wday)

    busy = busy_intervals(busy_events)
    slots = build_slots(date, duration_minutes * 60, busy)
    flag_lunch(slots, date, busy, busy_events)
    slots
  end

  private

  def build_slots(date, duration, busy)
    window_start = at(date, @business_start)
    window_end = at(date, @business_end)
    slots = []
    start = window_start
    while start + duration <= window_end
      finish = start + duration
      slots << Slot.new(starts_at: start, ends_at: finish, lunch: false) unless overlap?(start, finish, busy)
      start += @step_seconds
    end
    slots
  end

  # 休憩の連続確保ができなくなる候補に lunch フラグを立てる。
  # 設定が無効（分数 0 以下・時間帯未設定・開始>=終了）なら何もしない。
  # 当日の 10:00〜16:00 に既存のランチ予定があれば、それを昼休憩とみなして警告しない（確保済み）。
  def flag_lunch(slots, date, busy, events)
    return unless lunch_enabled?

    lunch_start = at(date, @lunch_start)
    lunch_end = at(date, @lunch_end)
    return if lunch_end <= lunch_start
    return if lunch_reserved?(events, date)

    mark_lunch(slots, lunch_start, lunch_end, busy)
  end

  # 件名が LUNCH_TITLE_PATTERN に一致する時間指定の予定が、当日の 10:00〜16:00 と重なって存在するか。
  # 終日予定は時間を確保しないため対象外（busy_intervals と同じ扱い）。日付の絞り込みも
  # この重なり判定が兼ねる（複数日分のイベントがまとめて渡される経路があるため）。
  def lunch_reserved?(events, date)
    scan_start = at(date, LUNCH_EVENT_SCAN_START)
    scan_end = at(date, LUNCH_EVENT_SCAN_END)
    events.reject(&:all_day).any? do |event|
      LUNCH_TITLE_PATTERN.match?(event.title.to_s) &&
        event.starts_at < scan_end && scan_start < (event.ends_at || event.starts_at)
    end
  end

  def lunch_enabled?
    @lunch_minutes.positive? && !@lunch_start.nil? && !@lunch_end.nil?
  end

  def mark_lunch(slots, lunch_start, lunch_end, busy)
    lunch_seconds = @lunch_minutes * 60
    slots.each do |slot|
      next unless slot.starts_at < lunch_end && lunch_start < slot.ends_at

      with_slot = busy + [[slot.starts_at, slot.ends_at]]
      slot.lunch = max_free_seconds(lunch_start, lunch_end, with_slot) < lunch_seconds
    end
  end

  # 窓 [window_start, window_end) 内で、busy を除いた連続空き時間の最大秒数。
  def max_free_seconds(window_start, window_end, busy)
    intervals = clip_intervals(busy, window_start, window_end)
    longest_gap(intervals, window_start, window_end)
  end

  # busy 区間を窓内にクリップし、開始順に並べる。
  def clip_intervals(busy, window_start, window_end)
    busy.map { |s, e| [[s, window_start].max, [e, window_end].min] }
        .select { |s, e| s < e }
        .sort_by(&:first)
  end

  def longest_gap(intervals, window_start, window_end)
    max = 0
    cursor = window_start
    intervals.each do |s, e|
      max = [max, s - cursor].max
      cursor = e if e > cursor
    end
    [max, window_end - cursor].max
  end

  def at(date, hhmm)
    hour, min = hhmm.split(":").map(&:to_i)
    Time.local(date.year, date.month, date.day, hour, min)
  end

  # 終日予定は Google の既定では「空き時間」扱いのため、時間を専有しない。
  # よって時間指定の予定だけを埋まっている時間帯として扱う。
  def busy_intervals(events)
    events.reject(&:all_day).map do |event|
      [event.starts_at, event.ends_at || event.starts_at]
    end
  end

  def overlap?(start, finish, busy)
    busy.any? { |b_start, b_end| start < b_end && b_start < finish }
  end
end
