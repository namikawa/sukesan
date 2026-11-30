# frozen_string_literal: true

# 同じ合意の再送は、配列の順番や時差表記が違っても同じ値で照合する。
module SchedulingBookingParams
  FIELDS = %w[request_id requester_name title selected_starts windows attendees send_invites].freeze
  TIMESTAMP = /\A\d{4}-\d{2}-\d{2}T(?:[01]\d|2[0-3]):[0-5]\d:[0-5]\d(?:Z|[+-](?:[01]\d|2[0-3]):[0-5]\d)\z/
  MAX_CHOICES = 100

  def scheduling_intent!(body)
    invalid_agreement! unless (body.keys - FIELDS).empty?
    attendees = scheduling_attendees!(body)
    send_invites = api_boolean_param!(body, "send_invites")
    invalid_agreement! if send_invites && attendees.empty?

    scheduling_choices!(body).merge(
      "requester_name" => api_text_param!(body, "requester_name"), "title" => api_text_param!(body, "title"),
      "attendees" => attendees, "send_invites" => send_invites
    )
  end

  def scheduling_attendees!(body)
    addresses = api_attendees_param!(body).uniq(&:downcase).sort_by(&:downcase)
    error = optional_event_error(attendees: addresses, video_url: "", request_meet: false)
    api_error!(400, "invalid_params", error) if error
    addresses
  end

  def scheduling_choices!(body)
    invalid_agreement! if body.key?("selected_starts") == body.key?("windows")
    if body.key?("selected_starts")
      choices = choice_array!(body["selected_starts"])
      return { "selected_starts" => choices.map { |value| scheduling_timestamp!(value) }.uniq.sort }
    end

    scheduling_windows!(body["windows"])
  end

  def scheduling_windows!(choices)
    windows = choice_array!(choices).map { |choice| scheduling_window!(choice) }
    { "windows" => windows.uniq.sort_by { |window| window.values_at("starts_at", "ends_at") } }
  end

  def choice_array!(choices)
    invalid_agreement! unless choices.is_a?(Array) && choices.size.between?(1, MAX_CHOICES)
    choices
  end

  def scheduling_window!(window)
    invalid_agreement! unless window.is_a?(Hash) && window.keys.sort == %w[ends_at starts_at]
    first = scheduling_timestamp!(window["starts_at"])
    last = scheduling_timestamp!(window["ends_at"])
    invalid_agreement! unless first < last
    { "starts_at" => first, "ends_at" => last }
  end

  def scheduling_timestamp!(value)
    invalid_agreement! unless value.is_a?(String) && TIMESTAMP.match?(value)
    Date.iso8601(value[0, 10], Date::GREGORIAN)
    Time.iso8601(value).utc.iso8601
  rescue ArgumentError
    invalid_agreement!
  end

  def invalid_agreement!
    api_error!(400, "invalid_params", "選んだ候補か許容時間帯のどちらか一方と、合意した参加者・招待の指定を確認してください。")
  end
end
