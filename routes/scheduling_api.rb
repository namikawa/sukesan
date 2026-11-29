# frozen_string_literal: true

require "securerandom"
require_relative "../lib/scheduling_availability_search"

helpers do
  def scheduling_date_param!(name)
    return api_date_param!(name) if /\A[0-9]{4}-[0-9]{2}-[0-9]{2}\z/.match?(params[name].to_s)

    api_error!(400, "invalid_params", "#{name} は YYYY-MM-DD 形式で指定してください。")
  end
end

get "/api/v1/scheduling/availability" do
  start_date = scheduling_date_param!(:start_date)
  end_date = scheduling_date_param!(:end_date)
  duration_minutes = api_duration_param!(:duration_minutes)
  api_error!(400, "invalid_params", "end_date は start_date 以降の日付で指定してください。") if end_date < start_date

  client = GoogleCalendarClient.new(api_google_token!)
  search = SchedulingAvailabilitySearch.new(settings: SettingsStore.load, calendar_client: client)
  begin
    result = search.search(start_date: start_date, end_date: end_date, duration_minutes: duration_minutes)
  rescue StandardError => e
    warn "[api] 日程調整候補の取得失敗: #{e.class}"
    api_error!(502, "upstream_error", "日程調整候補の取得に失敗しました。")
  end

  unsearched_period = if result.unsearched_start_date
                        { "start_date" => result.unsearched_start_date.iso8601, "end_date" => end_date.iso8601 }
                      end
  slots = result.slots.map.with_index(1) do |slot, priority|
    { "starts_at" => api_time(slot.starts_at), "ends_at" => api_time(slot.ends_at), "priority" => priority }
  end
  api_json(
    "request_id" => "availability_#{SecureRandom.uuid}",
    "query_only" => true,
    "reason" => "booking_unavailable",
    "duration_minutes" => duration_minutes,
    "slots" => slots,
    "unsearched_period" => unsearched_period
  )
end
