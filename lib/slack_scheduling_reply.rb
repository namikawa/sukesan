# frozen_string_literal: true

require_relative "scheduling_time_windows"

module SlackSchedulingReply
  JAPAN_OFFSET = "+09:00"
  WEEKDAYS = %w[日 月 火 水 木 金 土].freeze
  CIRCLED_NUMBERS = "①②③④⑤⑥⑦⑧⑨⑩⑪⑫⑬⑭⑮⑯⑰⑱⑲⑳"
  CLARIFICATION = { "reply_kind" => "clarification" }.freeze

  SELECTION = /
    \A(?:(?:候補|番号|(?<ordinal>第))\s*)?(?<number>[1-9][0-9]*)\s*(?:(?<ordinal>番目|つ目|個目|候補)|番)?
    \s*(?:(?:で|に)\s*(?:お願い(?:します|いたします)?|大丈夫です|決定|してください)?)?\z
  /x
  DECLINE = /
    \A(?:今回は\s*[,、]?\s*)?(?:(?:参加を)?(?:辞退(?:します|いたします)|見送(?:ります|らせてください)))\z
  /x
  GREETING = /\A(?:(?:ご提案|ご連絡)?ありがとうございます|お世話になっております|すみませんが|恐れ入りますが)[、,。!] */
  THANKS = /[。!]\s*ありがとうござい(?:ます|ました)\z/
  NO_CANDIDATE = /
    \A(?:(?:どちら|どれ|いずれ)も|候補(?:の日時)?は(?:いずれも|すべて)?)
    \s*(?:難しい|都合がつかない|都合が合わない|空いていない)
    (?:ので|のですが|です。)\s*[,、]?\s*
  /x
  QUESTION = /
    \s*(?:は|には|で|なら|に|の|って)?\s*
    (?:空いてい?ますか|空き(?:は|が)?ありますか|空きを教えてください|ご?都合(?:は)?いかが(?:ですか|でしょうか)|
       いかが(?:ですか|でしょうか)|どう(?:ですか|でしょうか)|可能(?:ですか|でしょうか))\s*\??\z
  /x
  BOOK = /(?:予約(?:を)?(?:して|入れて)|予約を?取って|取って|入れて|決めて)ください/
  REQUEST = /(?:お願い(?:します|いたします)|お任せします|#{BOOK})/
  DELEGATION = /
    (?:
      \s*(?:の|なら|であれば)?\s*[,、]?\s*
        (?:空いてい?る|空きのある)(?:時間(?:帯)?|枠|ところ)(?:で|に)\s*#{REQUEST}
      |\s*(?:なら|であれば|の(?:範囲|間)(?:なら|で)|の|で)\s*[,、]?\s*
        (?:どこでも|どこか|いつでも|どの(?:時間(?:帯)?|枠)でも)(?:で|に)?\s*#{REQUEST}
      |\s*(?:で|に|なら|でしたら|の(?:範囲|間)で)\s*(?:#{BOOK}|お任せします)
    )\z
  /x
  JAPAN_TIME = /\s*(?:日本時間|JST|\((?:日本時間|JST)\))\z/i

  module_function

  def parse(text, now:, slot_count:, offset: 0)
    return CLARIFICATION.dup unless text.is_a?(String) && text.valid_encoding?

    normalized = normalize(text)
    return { "reply_kind" => "declined" } if DECLINE.match?(normalized)

    position = selected_position(normalized, slot_count, offset)
    return { "selected_position" => position } if position

    parse_window_reply(normalized, now) || CLARIFICATION.dup
  rescue ArgumentError, Encoding::CompatibilityError
    CLARIFICATION.dup
  end

  def offer(conversation, offset: 0)
    title = conversation.fetch("title")
    duration = conversation.fetch("duration_minutes")
    lines = conversation.fetch("offer").fetch("slots").map.with_index(offset + 1) do |slot, number|
      "#{number}. #{slot_label(slot)}"
    end
    [
      "「#{title}」（#{duration}分）の日程候補です（日本時間）。",
      lines.join("\n"),
      "ご都合のよい候補の番号をこのスレッドでお知らせください。\n" \
      "別の時間帯でしたら、「木曜午後は空いていますか？」のようにお尋ねください。"
    ].join("\n\n")
  end

  def confirmation(conversation)
    booking = conversation.fetch("booking")
    raise ArgumentError, "予約の確定を確認できません。" unless booking["status"] == "confirmed"

    "「#{conversation.fetch('title')}」を #{slot_label(booking)}（日本時間）で確定しました。"
  end

  def clarification
    "候補の番号をこのスレッドで教えていただけますか？\n" \
      "別の時間帯でしたら、「木曜午後は空いていますか？」のようにお尋ねください。\n" \
      "時刻は「午後3時から5時」や「15:00〜17:00」のようにお知らせください。"
  end

  def normalize(text)
    text.gsub(/[①-⑳]/) { |number| "#{CIRCLED_NUMBERS.index(number) + 1}番" }
        .unicode_normalize(:nfkc).gsub(/[[:space:]]+/, " ").strip
        .sub(/(?:[。!] *)+\z/, "")
        .sub(THANKS, "")
        .sub(GREETING, "")
  end
  private_class_method :normalize

  def selected_position(text, slot_count, offset)
    selection = SELECTION.match(text)
    return unless selection
    return if offset.positive? && selection[:ordinal]

    position = selection[:number].to_i - offset
    position if position.between?(1, slot_count)
  end
  private_class_method :selected_position

  def parse_window_reply(text, now)
    kind, subject = window_request(text.sub(NO_CANDIDATE, ""))
    return unless subject

    windows = ReplyWindows.new(now).parse(subject.sub(JAPAN_TIME, ""))
    return unless windows

    reply = { "windows" => windows }
    reply["reply_kind"] = "inquiry" if kind == :inquiry
    reply
  end
  private_class_method :parse_window_reply

  def window_request(text)
    return [:inquiry, text.sub(QUESTION, "")] if QUESTION.match?(text)
    return [:inquiry, text.sub(/\s*は\s*\?\z/, "")] if /は\s*\?\z/.match?(text)
    return [:delegation, text.sub(DELEGATION, "")] if DELEGATION.match?(text)

    nil
  end
  private_class_method :window_request

  def slot_label(slot)
    starts_at, ends_at = slot.fetch_values("starts_at", "ends_at").map do |value|
      SchedulingTimeWindows.parse_timestamp(value).getlocal(JAPAN_OFFSET)
    end
    from = date_and_time(starts_at)
    to = starts_at.to_date == ends_at.to_date ? ends_at.strftime("%H:%M") : date_and_time(ends_at)
    "#{from}〜#{to}"
  end
  private_class_method :slot_label

  def date_and_time(time)
    "#{time.month}/#{time.day}（#{WEEKDAYS.fetch(time.wday)}）#{time.strftime('%H:%M')}"
  end
  private_class_method :date_and_time

  class ReplyWindows
    CALENDAR_DATE = %r{
      \A(?:(?:(?<year>[0-9]{4})年)?(?<month>[0-9]{1,2})月(?<day>[0-9]{1,2})日
       |(?:(?<year>[0-9]{4})/)?(?<month>[0-9]{1,2})/(?<day>[0-9]{1,2})(?![0-9])
       |(?<year>[0-9]{4})-(?<month>[0-9]{2})-(?<day>[0-9]{2})(?![0-9]))
      (?:\s*\((?<weekday>[日月火水木金土])(?:曜(?:日)?)?\)|\s*(?<weekday>[日月火水木金土])曜(?:日)?)?
    }x
    WEEKDAY_DATE = /\A(?:(?<week>今週|来週|再来週)\s*(?:の)?\s*)?(?<day>[日月火水木金土])曜(?:日)?/
    RELATIVE_DATE = /\A(?:今日|本日|明日|あした|明後日)/
    RELATIVE_DAYS = { "今日" => 0, "本日" => 0, "明日" => 1, "あした" => 1, "明後日" => 2 }.freeze
    WEEK_OFFSETS = { "今週" => 0, "来週" => 7, "再来週" => 14 }.freeze
    ALTERNATIVES = /\s*(?:[,、]\s*)?(?:または|もしくは|あるいは|か(?!ら)|と|[,、・])\s*[,、]?\s*/
    ALL_DAY = [0, 24 * 60].freeze
    PERIODS = { "終日" => ALL_DAY, "午前" => [0, 12 * 60].freeze, "午後" => [12 * 60, 24 * 60].freeze }.freeze
    CLOCK = /
      \A(?<period>午前|午後)?\s*(?<hour>[0-9]{1,2})
      (?::(?<minute>[0-9]{2})|時(?:(?<minute>[0-9]{1,2})分|(?<half>半))?)?\z
    /x
    SHORTHAND_HOUR = /\A(?:[1-9]|1[01])\z/
    RANGE = /\A(?=.*[時:])(?<from>.+?)\s*(?:から|[〜~–—−-])\s*(?<to>.+?)(?:\s*まで)?\z/

    def initialize(now)
      @now = now.getlocal(JAPAN_OFFSET)
      @today = @now.to_date
    end

    def parse(subject)
      segments = subject.split(ALTERNATIVES, -1)
      return unless segments.length.between?(1, SchedulingTimeWindows::MAX_WINDOWS)

      dates, times = split_segments(segments)
      return unless dates
      # 「木曜か金曜の午後」では午後が木曜にも掛かるか分からない。
      return unless times.map(&:empty?).uniq.length == 1

      windows = dates.zip(times).map { |date, time| bounds(date, time) }
      SchedulingTimeWindows.dump(windows) if windows.all?
    end

    private

    def split_segments(segments)
      date = nil
      week = nil
      segments.map do |segment|
        parsed_date, time, parsed_week = split_date(segment, week)
        if parsed_date
          date = parsed_date
          week = parsed_week
        end
        return nil unless date && (parsed_date || !time.empty?)

        [date, time]
      end.transpose
    end

    def split_date(segment, inherited_week)
      if (calendar = CALENDAR_DATE.match(segment))
        return [calendar_day(calendar), after_date(calendar)]
      end

      if (weekday = WEEKDAY_DATE.match(segment))
        week = weekday[:week] || inherited_week
        return [weekday_date(weekday[:day], week), after_date(weekday), week]
      end

      if (relative = RELATIVE_DATE.match(segment))
        return [@today + RELATIVE_DAYS.fetch(relative[0]), after_date(relative)]
      end

      [nil, segment]
    end

    def calendar_day(parts)
      day = Date.new(parts[:year]&.to_i || @today.year, parts[:month].to_i, parts[:day].to_i, Date::GREGORIAN)
      raise ArgumentError if parts[:weekday] && parts[:weekday] != WEEKDAYS.fetch(day.wday)

      day
    end

    def weekday_date(day, week)
      weekday = WEEKDAYS.index(day)
      return @today + ((weekday - @today.wday) % 7) unless week

      monday = @today - (@today.cwday - 1)
      monday + WEEK_OFFSETS.fetch(week) + ((weekday - 1) % 7)
    end

    def after_date(match)
      match.post_match.strip.sub(/\Aの\s*/, "")
    end

    def bounds(date, time)
      minutes = time.empty? ? ALL_DAY : PERIODS[time] || clock_range(time)
      return unless minutes

      midnight = Time.new(date.year, date.month, date.day, 0, 0, 0, JAPAN_OFFSET)
      start, finish = minutes.map { |offset| midnight + (60 * offset) }
      [start, finish] if start < finish && @now < finish
    end

    def clock_range(time)
      range = RANGE.match(time)
      return unless range

      from = CLOCK.match(range[:from])
      to = CLOCK.match(range[:to])
      unambiguous_range(from, to) if from && to
    end

    def unambiguous_range(from, to)
      starts = clock_options(from)
      finishes = clock_options(to, default_period: from[:period])
      return if starts.empty? || finishes.empty? || starts.first >= finishes.first

      pairs = starts.product(finishes).select { |start, finish| start < finish }
      pairs.first if pairs.one?
    end

    def clock_options(clock, default_period: nil)
      shorthand = shorthand_hour?(clock)
      period = clock[:period] || (default_period if shorthand)
      value = minutes(clock, period)
      return [] unless value
      return [value, value + (12 * 60)] if shorthand && !period

      [value]
    end

    def shorthand_hour?(clock)
      # 2桁の HH:MM は24時間表記として扱う。
      SHORTHAND_HOUR.match?(clock[:hour]) && !(clock[:hour].length == 2 && clock[0].include?(":"))
    end

    def minutes(clock, period)
      hour = hour_of_day(clock[:hour].to_i, period)
      minute = clock[:half] ? 30 : clock[:minute].to_i
      return unless hour && minute < 60

      total = (hour * 60) + minute
      total if total <= ALL_DAY.last
    end

    def hour_of_day(hour, period)
      return hour unless period
      return unless hour.between?(1, 12)

      (hour % 12) + (period == "午後" ? 12 : 0)
    end
  end
  private_constant :ReplyWindows
end
