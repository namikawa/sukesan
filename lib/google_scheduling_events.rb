# frozen_string_literal: true

require "date"

module GoogleSchedulingEvents
  class Incomplete < StandardError; end
  class OriginalUnverified < Incomplete; end

  Event = Struct.new(:title, :all_day, :starts_at, :ends_at, :transparent, keyword_init: true)
  QUERY = { fields: "kind,nextPageToken,items(summary,status,transparency,start,end)", timeZone: "UTC" }.freeze
  IDENTIFIED_QUERY = QUERY.merge(
    fields: "kind,nextPageToken,items(id,etag,summary,status,transparency,start,end)"
  ).freeze
  STRONG_ETAG_PATTERN = /\A"[\x21\x23-\x7E]+"\z/
  CHANGE_OPERATION_PROPERTY = "sukesanBookingChangeOperationId"

  module_function

  def query(exclude_original:) = exclude_original ? IDENTIFIED_QUERY : QUERY

  def page_items(body)
    raise Incomplete unless body.is_a?(Hash)
    raise Incomplete unless body["nextPageToken"].nil? || body["nextPageToken"].is_a?(String)

    items = body["items"]
    return items if items.is_a?(Array)
    return [] if !body.key?("items") && body["kind"] == "calendar#events"

    raise Incomplete
  end

  def parse_items(items, next_page_token, exclude_original:, time_min:, time_max:)
    raise Incomplete unless next_page_token.nil? || next_page_token.empty?

    items = without_original(items, exclude_original, time_min:, time_max:) if exclude_original
    items.filter_map { |item| parse(item) }
  end

  # 一覧の期間内にあるべき元予定を、個別に確認した ID・版・時刻で特定する。
  def without_original(items, original, time_min:, time_max:)
    indices = indices_with_id(items, original.fetch("id"))
    starts_at, ends_at = period(original)
    return items if indices.empty? && (time_max <= starts_at || ends_at <= time_min)
    raise OriginalUnverified unless indices.one?

    index = indices.first
    raise OriginalUnverified unless same_list_entry?(items[index], original, [starts_at, ends_at])

    items.dup.tap { |remaining| remaining.delete_at(index) }
  rescue Incomplete
    raise OriginalUnverified
  end

  def indices_with_id(items, id)
    items.each_index.select { |index| items[index].is_a?(Hash) && items[index]["id"] == id }
  end

  def same_list_entry?(item, original, expected)
    item["etag"] == original["etag"] && item["status"] == "confirmed" && timed_period(item) == expected
  end

  def strong_etag(etag)
    etag if etag.is_a?(String) && etag.ascii_only? && STRONG_ETAG_PATTERN.match?(etag)
  end

  def single_organized_at?(event, id, expected)
    actual = single_organized_period(event, id)
    !actual.nil? && actual == expected
  end

  def single_organized_period(event, id)
    return unless event.is_a?(Hash) && event["id"] == id && event["status"] == "confirmed"
    return unless organized_by_self?(event["organizer"]) && single_occurrence?(event)

    timed_period(event)
  end

  def organized_by_self?(organizer) = organizer.is_a?(Hash) && organizer["self"] == true

  def single_occurrence?(event)
    event["recurringEventId"].nil? && event["originalStartTime"].nil? &&
      (event["recurrence"].nil? || event["recurrence"] == [])
  end

  def timed_period(event)
    return if event["endTimeUnspecified"]
    return unless event.values_at("start", "end").all? { |node| node.is_a?(Hash) && !node.key?("date") }

    starts_at, ends_at = period(event)
    [starts_at, ends_at] if starts_at < ends_at
  rescue Incomplete
    nil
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
