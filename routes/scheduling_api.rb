# frozen_string_literal: true

require_relative "../lib/scheduling_booking_service"
require_relative "../helpers/scheduling_booking_params"

helpers SchedulingBookingParams
helpers do
  def scheduling_date_param!(name, value)
    return Date.iso8601(value) if value.is_a?(String) && /\A[0-9]{4}-[0-9]{2}-[0-9]{2}\z/.match?(value)

    raise ArgumentError
  rescue ArgumentError
    api_error!(400, "invalid_params", "#{name} は YYYY-MM-DD 形式で指定してください。")
  end

  def scheduling_search_windows!(body)
    unless (body.keys - %w[start_date end_date duration_minutes windows]).empty?
      api_error!(400, "invalid_params", "検索に指定できる項目は start_date、end_date、duration_minutes、windows です。")
    end

    duration = body["duration_minutes"]
    step = AvailabilitySearch::DURATION_STEP_MINUTES
    unless duration.is_a?(Integer) && duration.positive? && (duration % step).zero?
      api_error!(400, "invalid_params", "duration_minutes は #{step} 分単位の正の整数で指定してください。")
    end

    SchedulingTimeWindows.parse(body["windows"])
  rescue ArgumentError
    api_error!(400, "invalid_params", "windows は終了が開始より後の時差付き日時の組を1〜100件指定してください。")
  end

  # キーや所有者の設定の変更が先に完了した場合は、ロック待ちのリクエストにも適用する。
  def with_scheduling_request
    confirmed = nil
    BOOKING_LOCK.synchronize do
      current = SettingsStore.load
      _, entry = authenticate_api_key(stored_api_keys(current, field: ApiHelpers::SCHEDULING_API_KEY_FIELD))
      api_error!(401, "unauthorized", "日程調整専用キーが失効しました。") unless entry && entry["id"] == @scheduling_api_key_id
      service, calendar = scheduling_booking_service(current, @scheduling_api_key_id,
                                                     on_confirmation: method(:audit_scheduling_booking)) do |ticket|
        confirmed = ticket if ticket.dig("scheduling_intent", "conversation_id")
      end
      yield service, current, calendar
    end
  rescue SchedulingBookingService::NotFound
    halt 404
  ensure
    notify_scheduling_booking(confirmed) if confirmed
  end

  def scheduling_booking_service(current, key_id, on_confirmation: nil, &on_confirmed_ticket)
    connection_id, admin_email = scheduling_google_connection
    calendar = -> { scheduling_calendar(connection_id) }
    service = SchedulingBookingService.new(
      key_id:, settings: current, calendar_client: calendar, connection_id:, admin_email:,
      on_confirmation:, on_confirmed_ticket:
    )
    [service, calendar]
  end

  def notify_scheduling_booking(ticket)
    notify_booking_created(requester: ticket.fetch("requester"), title: ticket.fetch("title"), via: @api_label,
                           slot_label: slack_slot_label(ticket.fetch("slot_start"), ticket.fetch("slot_end")))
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

  def scheduling_search(settings, calendar, pending_events, windows:, **period)
    begin
      search = SchedulingAvailabilitySearch.new(settings:, calendar_client: calendar, pending_events:)
      [scheduling_candidates(search, period, windows), true]
    rescue PendingSchedulingSlots::Unavailable
      # 未確認枠を除けない場合は、Google で確認できた候補だけを照会専用で返す。
      search = SchedulingAvailabilitySearch.new(settings:, calendar_client: calendar)
      [scheduling_candidates(search, period, windows), false]
    end
  rescue StandardError => e
    warn "[api] 日程調整候補の取得失敗: #{e.class}"
    api_error!(502, "upstream_error", "日程調整候補の取得に失敗しました。")
  end

  def scheduling_candidates(search, period, allowed_windows)
    return search.search(**period) unless allowed_windows

    search.search_allowed(**period, allowed_windows:)
  end

  def respond_with_scheduling_availability(start_date, end_date, duration, windows: nil)
    api_error!(400, "invalid_params", "end_date は start_date 以降の日付で指定してください。") if end_date < start_date

    with_scheduling_request do |service, current, calendar_provider|
      calendar = calendar_provider.call
      api_error!(503, "provider_not_connected", "Google カレンダーとの連携を確認してください。") unless calendar
      period_params = { start_date:, end_date:, duration_minutes: duration }
      result, booking_available = scheduling_search(
        current, calendar, service.method(:pending_events), windows:, **period_params
      )
      id = service.issue(**period_params, slots: result.slots, booking_available:, windows:)
      reason = scheduling_query_reason(id, current, duration)
      scheduling_availability_json(result, id, reason, duration)
    end
  end

  def scheduling_availability_json(result, id, reason, duration)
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

  def audit_scheduling_booking(booking_id, result_status = "confirmed")
    target = "#{booking_id} via=api:#{@api_label} status=#{result_status}"
    AuditLog.record(:scheduling_booking, ip: remote_addr, target: target)
  end
end

get "/api/v1/scheduling/availability" do
  api_error!(400, "invalid_params", "windows は POST の JSON ボディで指定してください。") if params.key?("windows")
  start_date = scheduling_date_param!(:start_date, params[:start_date])
  end_date = scheduling_date_param!(:end_date, params[:end_date])
  duration = api_duration_param!(:duration_minutes)
  respond_with_scheduling_availability(start_date, end_date, duration)
end

post "/api/v1/scheduling/availability" do
  body = api_json_body!
  windows = scheduling_search_windows!(body)
  start_date = scheduling_date_param!("start_date", body["start_date"])
  end_date = scheduling_date_param!("end_date", body["end_date"])
  respond_with_scheduling_availability(start_date, end_date, body["duration_minutes"], windows:)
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
    notify_scheduling_booking(created)
    status 201
  end
  api_json(result.merge("request_id" => body["request_id"]))
end
