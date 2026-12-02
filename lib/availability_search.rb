# frozen_string_literal: true

require "date"
require "time"
require "holiday_jp"
require_relative "free_slot_finder"
require_relative "pending_scheduling_slots"

# 管理者カレンダーの空き時間検索ロジック。
#
# Web レイヤから切り離した素の Ruby クラスとして、設定（settings ハッシュ）と
# カレンダークライアント（list_events(time_min:, time_max:) に応答するもの）を受け取り、
# 期間内の空き候補の算出と、送信された枠の実在チェックを行う。
class AvailabilitySearch
  # 一度に表示する最大営業日数。
  MAX_BUSINESS_DAYS = 5
  # 営業日探索の最大走査日数（DoS 防止）。
  MAX_SCAN_DAYS = 366
  # 所要時間の刻み（分）。許可するのは「正の値かつこの倍数」のみ（UI の min/step と一致）。
  DURATION_STEP_MINUTES = 15
  # 予約の最低リードタイム（分）。これより手前の開始時刻は過去/直前として弾く。
  MIN_LEAD_MINUTES = 5

  # 検索結果。days = [[Date, [slots]], ...]
  Result = Struct.new(:capped, :days, keyword_init: true)

  # 開始時刻が現在＋リードタイムより手前か（過去・直前すぎる予約か）。表示・予約の両方で弾く。
  def self.too_soon?(starts_at, now: Time.now)
    starts_at < now + (MIN_LEAD_MINUTES * 60)
  end

  # 調整可能な営業日か（設定曜日に一致 かつ 祝日でない）。日本の祝日は土日と同様に休日扱いにし、
  # 月曜祝日などが空き候補に混ざらないようにする。表示・予約再検証の両方でこの述語を使う。
  # 祝日は holiday_jp 同梱データ（ネットワーク不要）で判定する。gem のデータに未収録の遠い将来日は
  # 祝日と見なされず平日扱いになる（実運用の予約範囲には十分なデータ年数が収録されている）。
  def self.business_day?(date, business_days)
    business_days.include?(date.wday) && !HolidayJp.holiday?(date)
  end

  # calendar_client は list_events(time_min:, time_max:) に応答するもの（例: GoogleCalendarClient）。
  def initialize(settings:, calendar_client:, pending_events: nil, step_minutes: FreeSlotFinder::STEP_MINUTES)
    @settings = settings
    @calendar_client = calendar_client
    @pending_events = pending_events
    @step_minutes = step_minutes
  end

  # 期間（YYYY-MM-DD 文字列）と必要分数から、日付ごとの空き候補を返す。
  # 日付が不正（非 ISO8601）・所要時間が不正な場合は空の結果（候補 0 件）を返す。
  def search(start_date:, end_date:, duration_minutes:, now: Time.now)
    return empty_result unless valid_duration?(duration_minutes)

    start = Date.iso8601(start_date.to_s)
    finish = Date.iso8601(end_date.to_s)
    dates, capped = business_dates(start..finish)
    days = dates.empty? ? [] : slots_by_date(dates, duration_minutes, now)
    Result.new(capped: capped, days: days)
  rescue ArgumentError
    empty_result
  end

  # 送信された時間帯が、サーバ側で再計算した当日の空き候補に実在するか。
  # クライアント値を信用せず、営業時間・曜日・空き・刻み・所要時間・リードタイムの整合をここで担保する。
  def slot_available?(starts_at, ends_at, now: Time.now)
    return false if ends_at <= starts_at || self.class.too_soon?(starts_at, now: now)

    minutes = ((ends_at - starts_at) / 60).to_i
    valid_duration?(minutes) && matches_candidate?(starts_at, ends_at, minutes, now)
  end

  private

  # 送信枠が、サーバ側で再計算した当日の候補に（開始・終了が一致する形で）実在するか。
  # UI を迂回した祝日・非営業日の POST もここで弾く（予約・仮押さえの再検証で共有）。
  def matches_candidate?(starts_at, ends_at, minutes, now)
    date = starts_at.getlocal.to_date
    return false unless self.class.business_day?(date, @settings["business_days"])

    candidate_slots(date, minutes, now).any? do |slot|
      slot.starts_at.to_i == starts_at.to_i && slot.ends_at.to_i == ends_at.to_i
    end
  end

  # 所要時間（分）が許可ポリシー内か。正かつ DURATION_STEP_MINUTES の倍数のみ許可。
  # 過大な長さは営業時間内に候補が存在しないため自然に弾かれる。
  def valid_duration?(minutes)
    minutes.is_a?(Integer) && minutes.positive? && (minutes % DURATION_STEP_MINUTES).zero?
  end

  def empty_result
    Result.new(capped: false, days: [])
  end

  # 開始日から営業日を最大 MAX_BUSINESS_DAYS 件まで集める。
  # 全範囲を走査せず、上限件数 +1 を見つけた時点で打ち切る（DoS 防止）。
  # 上限件数を超えた最初の営業日か、走査上限に達した次の日を未検索の初日として返す。
  def business_dates(candidate_dates)
    dates = []
    candidate_dates.each_with_index do |date, index|
      return [dates, false, date] if index == MAX_SCAN_DAYS
      next unless self.class.business_day?(date, @settings["business_days"])
      return [dates, true, date] if dates.size == MAX_BUSINESS_DAYS

      dates << date
    end
    [dates, false, nil]
  end

  # 範囲全体のイベントを 1 回で取得し、各日の空き候補を算出する（日ごとの API 呼び出しを避ける）。
  # 過去・直前すぎる枠（now + リードタイムより手前）は表示候補から除外する。
  def slots_by_date(dates, duration_minutes, now, pending_events: pending_busy_events(now))
    events = pending_events + fetch_events(dates.first, dates.last)
    dates.map do |date|
      slots = slots_on_date(date, duration_minutes, events)
      [date, slots.reject { |slot| self.class.too_soon?(slot.starts_at, now: now) }]
    end
  end

  def slots_on_date(date, duration_minutes, events)
    finder.find(date: date, duration_minutes: duration_minutes, busy_events: events)
  end

  def candidate_slots(date, duration_minutes, now)
    slots_on_date(date, duration_minutes, pending_busy_events(now) + fetch_events(date, date))
  end

  def pending_busy_events(now) = @pending_events ? @pending_events.call(now: now) : []

  def finder
    @finder ||= FreeSlotFinder.new(
      business_start: @settings["business_start"],
      business_end: @settings["business_end"],
      business_days: @settings["business_days"],
      lunch_start: @settings["lunch_start"],
      lunch_end: @settings["lunch_end"],
      lunch_minutes: @settings["lunch_minutes"], step_minutes: @step_minutes
    )
  end

  def fetch_events(first_date, last_date)
    span_start = Time.local(first_date.year, first_date.month, first_date.day, 0, 0)
    span_end = Time.local(last_date.year, last_date.month, last_date.day, 0, 0) + 86_400
    @calendar_client.list_events(time_min: span_start, time_max: span_end)
  end
end
