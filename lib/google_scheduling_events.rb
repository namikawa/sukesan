# frozen_string_literal: true

require "date"

module GoogleSchedulingEvents
  class Incomplete < StandardError; end

  Event = Struct.new(:title, :all_day, :starts_at, :ends_at, :transparent, keyword_init: true)
  QUERY = { fields: "kind,nextPageToken,items(summary,status,transparency,start,end)", timeZone: "UTC" }.freeze

  module_function

  def page_items(body)
    raise Incomplete unless body.is_a?(Hash)
    raise Incomplete unless body["nextPageToken"].nil? || body["nextPageToken"].is_a?(String)

    items = body["items"]
    return items if items.is_a?(Array)
    return [] if !body.key?("items") && body["kind"] == "calendar#events"

    raise Incomplete
  end

  def parse_items(items, next_page_token)
    raise Incomplete unless next_page_token.nil? || next_page_token.empty?

    items.filter_map { |item| parse(item) }
  end

  def parse(item)
    raise Incomplete unless item.is_a?(Hash)
    return if item["status"] == "cancelled"

    starts_at, ends_at = period(item)
    all_day = !starts_at.is_a?(Time)
    return if starts_at == ends_at && !all_day

    Event.new(title: item["summary"], all_day: all_day, starts_at: starts_at, ends_at: ends_at,
              transparent: item["transparency"] == "transparent")
  end

  def period(item)
    start = item["start"]
    finish = item["end"]
    raise Incomplete unless start.is_a?(Hash) && finish.is_a?(Hash)

    all_day = start.key?("date")
    starts_at = endpoint(start, all_day)
    ends_at = endpoint(finish, all_day)
    raise Incomplete if ends_at < starts_at || (all_day && ends_at == starts_at)

    [starts_at, ends_at]
  rescue ArgumentError, TypeError
    raise Incomplete
  end

  def endpoint(node, all_day)
    value = node.fetch(all_day ? "date" : "dateTime", nil)
    raise Incomplete unless value.is_a?(String)

    return DateTime.rfc3339(value).to_time unless all_day

    date = Date.iso8601(value)
    raise Incomplete unless date.iso8601 == value

    date
  end
end
