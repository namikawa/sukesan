# frozen_string_literal: true

require_relative "../lib/booking_change_labels"

helpers do
  def owner_change_tickets
    TicketStore.booking_change_tickets
  rescue StandardError => e
    warn "[admin] 予約変更の記録を読み込めません: #{e.class}"
    halt 503, "予約変更の記録を読み込めません。"
  end

  def owner_change_ticket(id)
    halt 404 unless SchedulingConversationStore::ID_PATTERN.match?(id)

    matches = owner_change_tickets.select do |ticket|
      ticket.dig("scheduling_intent", "conversation_id") == id && ticket.dig("booking_change", "conversation_id") == id
    end
    halt 404 if matches.empty?
    halt 409, "対象の予約を一件に特定できません。" unless matches.one?
    matches.first
  end

  def owner_change_service(ticket)
    current = SettingsStore.load
    key_id = ticket.fetch("scheduling_key_id")
    id = ticket.dig("booking_change", "conversation_id")
    keys = stored_api_keys(current, field: ApiHelpers::SCHEDULING_API_KEY_FIELD)
    record = SchedulingConversationStore.fetch(key_id:, id:) if keys.values.any? { |entry| entry["id"] == key_id }
    connection_id, = scheduling_google_connection
    SchedulingBookingChange.new(record:, ticket:, settings: current, connection_id:,
                                calendar_provider: -> { scheduling_calendar(connection_id) })
  end

  def apply_owner_change(id, action)
    BOOKING_LOCK.synchronize do
      ticket = owner_change_ticket(id)
      version = owner_change_form_version(ticket)
      dispatch_owner_change(owner_change_service(ticket), action, version)
      AuditLog.record(:scheduling_booking_change, ip: client_ip, target: "#{id} action=#{action}")
    end
  rescue SchedulingBookingChange::ManualResultMismatch
    halt 409, "Google カレンダーの今の予定と食い違うため記録できません。元のカレンダーを確認してください。"
  rescue SchedulingBookingChange::Conflict
    halt 409, "依頼の状態が変わりました。予約変更の画面を開き直してください。"
  rescue SchedulingBookingChange::Unavailable, SchedulingConversationStore::UnreadableRecord
    halt 503, "予約変更の記録を確認できません。"
  end

  def owner_change_form_version(ticket)
    halt 409, "表示後に対象の依頼が変わりました。" unless ticket.dig("booking_change", "id") == params["change_id"]
    version = Integer(params["expected_version"].to_s, 10, exception: false)
    halt 400, "表示時の版が必要です。" unless version&.positive?

    version
  end

  def dispatch_owner_change(service, action, version)
    return service.approve(expected_version: version) if action == "approve"

    halt 400, "元のカレンダーで確認した結果を選んでください。" unless params["verified"] == "yes"
    outcome = params["outcome"]
    actual_slot = owner_change_actual_slot if outcome == "moved"
    service.resolve(expected_version: version, outcome:, actual_slot:)
  end

  def owner_change_actual_slot
    slot = %w[starts_at ends_at].to_h do |field|
      [field, owner_change_timestamp(params["actual_#{field}"])]
    end
    SchedulingTimeWindows.parse_window(slot)
    slot
  rescue ArgumentError
    halt 400, "実際の開始と終了を日本時間で入力してください。"
  end

  def owner_change_timestamp(value)
    format = /\A(?<minute>\d{4}-\d{2}-\d{2}T\d{2}:\d{2})(?<second>:\d{2})?\z/
    time = format.match(value) if value.is_a?(String)
    raise ArgumentError unless time

    "#{time[:minute]}#{time[:second] || ':00'}+09:00"
  end

  def owner_change_time(value)
    BookingChangeLabels.date_and_clock(Time.iso8601(value).getlocal("+09:00"))
  end
end

get "/admin/scheduling/booking-changes" do
  require_admin_page!
  @tickets = owner_change_tickets.sort_by { |ticket| ticket.dig("booking_change", "created_at").to_s }.reverse
  erb :booking_changes
end

get "/admin/scheduling/booking-changes/:id" do |id|
  require_admin_page!
  @ticket = owner_change_ticket(id)
  @change = SchedulingBookingChange.view(@ticket.fetch("booking_change"))
  erb :booking_change
end

%w[approve resolve].each do |action|
  post "/admin/scheduling/booking-changes/:id/#{action}" do |id|
    require_admin!
    apply_owner_change(id, action)
    session[:flash] = action == "approve" ? "この依頼を承認しました。秘書が手配前に再確認します。" : "カレンダーで確認した結果を記録しました。"
    redirect "/admin/scheduling/booking-changes/#{id}", 303
  end
end
