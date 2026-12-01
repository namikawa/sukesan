# frozen_string_literal: true

require "date"
require "time"

module SchedulingTimeWindows
  CLOCK_PATTERN = "(?:[01][0-9]|2[0-3]):[0-5][0-9]"
  TIMESTAMP_PATTERN = "[0-9]{4}-[0-9]{2}-[0-9]{2}T#{CLOCK_PATTERN}:[0-5][0-9](?:Z|[+-]#{CLOCK_PATTERN})".freeze
  MAX_WINDOWS = 100

  module_function

  def parse_timestamp(value)
    raise ArgumentError unless value.is_a?(String) && /\A#{TIMESTAMP_PATTERN}\z/.match?(value)

    Date.iso8601(value[0, 10], Date::GREGORIAN)
    Time.iso8601(value)
  end

  def parse(windows)
    raise ArgumentError unless windows.is_a?(Array) && windows.size.between?(1, MAX_WINDOWS)

    windows.map { |window| parse_window(window) }
  end

  def parse_window(window)
    raise ArgumentError unless window.is_a?(Hash) && window.size == 2

    start, finish = window.values_at("starts_at", "ends_at").map { |value| parse_timestamp(value) }
    raise ArgumentError unless start < finish

    [start, finish]
  end

  def dump(windows)
    windows.uniq.sort.map do |start, finish|
      { "starts_at" => normalized_timestamp(start), "ends_at" => normalized_timestamp(finish) }
    end
  end

  def normalized_timestamp(time)
    utc = time.getutc
    # UTC に変換して年が 4 桁を外れる場合も、同じ瞬間を 4 桁で保存する。
    return utc.getlocal("+23:59").iso8601 if utc.year.negative?
    return utc.getlocal("-23:59").iso8601 if utc.year > 9999

    utc.iso8601
  end

  def cover?(windows, starts_at, ends_at)
    windows.any? { |start, finish| start <= starts_at && ends_at <= finish }
  end

  def intersect(windows, constraints)
    windows.flat_map do |start, finish|
      constraints.filter_map do |other_start, other_finish|
        first = [start, other_start].max
        last = [finish, other_finish].min
        [first, last] if first < last
      end
    end.uniq
  end
end
