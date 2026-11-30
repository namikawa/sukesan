# frozen_string_literal: true

require_relative "../lib/scheduling_booking_service"
require_relative "../helpers/scheduling_booking_params"

helpers SchedulingBookingParams
helpers do
  def scheduling_date_param!(name)
    return api_date_param!(name) if /\A[0-9]{4}-[0-9]{2}-[0-9]{2}\z/.match?(params[name].to_s)

    api_error!(400, "invalid_params", "#{name} は YYYY-MM-DD 形式で指定してください。")
  end

  # キーや所有者の設定の変更が先に完了した場合は、ロック待ちのリクエストにも適用する。
  def with_scheduling_request
    BOOKING_LOCK.synchronize do
      current = SettingsStore.load
      _, entry = authenticate_api_key(stored_api_keys(current, field: ApiHelpers::SCHEDULING_API_KEY_FIELD))
      api_error!(401, "unauthorized", "日程調整専用キーが失効しました。") unless entry && entry["id"] == @scheduling_api_key_id
      connection_id, admin_email = scheduling_google_connection
      calendar = -> { scheduling_calendar(connection_id) }
      service = SchedulingBookingService.new(
        key_id: @scheduling_api_key_id, settings: current, calendar_client: calendar,
        connection_id: connection_id, admin_email: admin_email,
        on_confirmation: method(:audit_scheduling_booking)
      )
      yield service, current, calendar
    end
  rescue SchedulingBookingService::NotFound
    halt 404
  end

  def scheduling_calendar(connection_id)
    return unless connection_id.is_a?(String)

    access = google_token
    GoogleCalendarClient.new(access) if access
  rescue StandardError => e
    warn "[api] 日程調整のGoogle連携を取得できませんでした: #{e.class}"
    nil
  end

  def scheduling_query_reason(request_id, settings, duration)
    policy = SchedulingPolicy.new(settings)
    return "booking_unavailable" unless SchedulingBookingService.stored_request_id?(request_id) && policy.auto_confirm?
    return "duration_not_allowed" unless policy.duration_allowed?(duration)

    nil
  end

  def scheduling_search(settings, calendar, pending_events, **period)
    begin
      search = SchedulingAvailabilitySearch.new(settings: settings, calendar_client: calendar,
                                                pending_events: pending_events)
      [search.search(**period), true]
    rescue PendingSchedulingSlots::Unavailable
      # 未確認枠を除けない場合は、Google で確認できた候補だけを照会専用で返す。
      search = SchedulingAvailabilitySearch.new(settings: settings, calendar_client: calendar)
      [search.search(**period), false]
    end
  rescue StandardError => e
    warn "[api] 日程調整候補の取得失敗: #{e.class}"
    api_error!(502, "upstream_error", "日程調整候補の取得に失敗しました。")
  end

  def audit_scheduling_booking(booking_id, result_status = "confirmed")
    target = "#{booking_id} via=api:#{@api_label} status=#{result_status}"
    AuditLog.record(:scheduling_booking, ip: remote_addr, target: target)
  end
end

get "/api/v1/scheduling/availability" do
  start_date = scheduling_date_param!(:start_date)
  end_date = scheduling_date_param!(:end_date)
  duration = api_duration_param!(:duration_minutes)
  api_error!(400, "invalid_params", "end_date は start_date 以降の日付で指定してください。") if end_date < start_date

  with_scheduling_request do |service, current, calendar_provider|
    calendar = calendar_provider.call
    api_error!(503, "provider_not_connected", "Google カレンダーとの連携を確認してください。") unless calendar
    period_params = { start_date: start_date, end_date: end_date, duration_minutes: duration }
    result, booking_available = scheduling_search(current, calendar, service.method(:pending_events), **period_params)
    id = service.issue(**period_params, slots: result.slots, booking_available: booking_available)
    reason = scheduling_query_reason(id, current, duration)
    period = if result.unsearched_start_date
               { "start_date" => result.unsearched_start_date.iso8601,
                 "end_date" => result.unsearched_end_date.iso8601 }
             end
    slots = result.slots.map.with_index(1) do |slot, priority|
      { "starts_at" => api_time(slot.starts_at), "ends_at" => api_time(slot.ends_at), "priority" => priority }
    end
    api_json("request_id" => id, "query_only" => !reason.nil?, "reason" => reason, "duration_minutes" => duration,
             "slots" => slots, "unsearched_period" => period)
  end
end

get "/api/v1/scheduling/requests/:id" do
  with_scheduling_request do |service|
    api_json(service.lookup(request_id: params[:id]).merge("request_id" => params[:id]))
  end
end

post "/api/v1/scheduling/bookings" do
  body = api_json_body!
  intent = scheduling_intent!(body)
  created = nil
  result = with_scheduling_request do |service|
    service.book(request_id: body["request_id"], intent: intent) { |ticket| created = ticket }
  end
  result_status = result.fetch("status")
  unless result_status == "confirmed"
    audit_id = result["booking_id"] || SchedulingBookingService.booking_id(body["request_id"])
    audit_scheduling_booking(audit_id, result_status)
  end
  if created
    notify_booking_created(requester: created.fetch("requester"), title: created.fetch("title"), via: @api_label,
                           slot_label: slack_slot_label(created.fetch("slot_start"), created.fetch("slot_end")))
    status 201
  end
  api_json(result.merge("request_id" => body["request_id"]))
end
