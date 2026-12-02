# frozen_string_literal: true

require_relative "../helpers/scheduling_conversation_params"
require_relative "../helpers/scheduling_booking_change_params"
require_relative "../lib/scheduling_booking_change"

helpers SchedulingConversationParams, SchedulingBookingChangeParams
helpers do
  def with_scheduling_conversation
    yield
  rescue SchedulingConversation::NotFound
    halt 404
  rescue SchedulingConversation::Conflict => e
    api_error!(409, "conversation_conflict", e.message)
  rescue SchedulingConversationBooking::BookingNotDelegated => e
    api_error!(409, "booking_not_delegated", e.message)
  rescue SchedulingConversationBooking::InvalidOffer => e
    api_error!(409, "invalid_offer", e.message)
  rescue SchedulingConversation::Unavailable
    api_error!(503, "conversation_unavailable", "日程調整の会話または予約を確認できません。")
  end

  def audit_scheduling_conversation(record, action)
    target = "#{record.fetch('id')} via=api:#{@api_label} action=#{action} status=#{record.fetch('status')}"
    AuditLog.record(:scheduling_conversation, ip: remote_addr, target: target)
  end

  def apply_scheduling_conversation_action(id, input)
    record, applied = with_scheduling_request do |service, current, calendar_provider|
      booking = SchedulingConversationBooking.new(service:, settings: current, calendar_provider:)
      conversation = SchedulingConversation.new(key_id: @scheduling_api_key_id, id:, booking:)
      conversation.apply(input)
    end
    audit_scheduling_conversation(record, input.fetch("action")) if applied
    SchedulingConversation.view(record).merge("applied" => applied)
  end

  def scheduling_booking_change_view(record, view)
    connection_id = TokenStore.load(:google)&.fetch("scheduling_connection_id", nil)
    service = SchedulingBookingService.new(key_id: @scheduling_api_key_id, settings: {}, calendar_client: nil,
                                           connection_id:, admin_email: nil)
    ticket = service.booking_change_original_for(record)
    view.merge!("booking_change_intake" => service.booking_change_intake(record, original: ticket),
                "booking_change" => nil)
    return view unless ticket

    anchor = ticket["booking_change_anchor"]
    view.merge(
      "initial_booking" => record["booking"], "initial_confirmation_message_id" => record["confirmation_message_id"],
      "booking" => current_scheduling_booking(record, ticket),
      "confirmation_message_id" => (anchor ? anchor["message_id"] : record["confirmation_message_id"]),
      "booking_change_anchor" => anchor, "booking_change" => SchedulingBookingChange.view(ticket["booking_change"])
    )
  rescue SchedulingBookingService::StorageUnavailable, KeyError, ArgumentError, TypeError
    view.merge("booking_change_intake" => { "status" => "unavailable" }, "booking_change" => nil)
  end

  def current_scheduling_booking(record, ticket)
    booking = record.fetch("booking").merge("starts_at" => ticket["slot_start"], "ends_at" => ticket["slot_end"])
    return booking unless ticket["status"] == "cancelled"

    booking.merge("status" => "cancelled", "google_deleted" => ticket["google_deleted"] == true)
  end

  def apply_scheduling_booking_change(id, input)
    with_scheduling_request do |service, current, calendar_provider|
      record = SchedulingConversation.fetch(key_id: @scheduling_api_key_id, id:)
      ticket = service.booking_change_original_for(record)
      halt 404 unless ticket

      change = scheduling_booking_change_service(record, ticket, current, calendar_provider)
      result = change.apply(input)
      audit_scheduling_booking_change(id, input.fetch("action"), ticket, result)
      result
    end
  rescue SchedulingBookingChange::Conflict => e
    api_error!(409, "booking_change_conflict", e.message)
  rescue SchedulingBookingService::StorageUnavailable, SchedulingBookingChange::Unavailable
    api_error!(503, "booking_change_unavailable", "予約変更・取消の保存状態を確認できません。")
  end

  def scheduling_booking_change_service(record, ticket, settings, calendar_provider)
    google = TokenStore.load(:google) || {}
    SchedulingBookingChange.new(
      record:, ticket:, settings:, calendar_provider:, connection_id: google["scheduling_connection_id"],
      calendar_identity: google["google_account_id"]
    )
  end

  def audit_scheduling_booking_change(id, action, before, result)
    prior_change = before["booking_change"] || {}
    return unless result && (action == "observe" || result["id"] == prior_change["id"])
    return if result["version"] == prior_change["version"]

    target = "#{id} via=api:#{@api_label} action=#{action} status=#{result.fetch('status')}"
    AuditLog.record(:scheduling_booking_change, ip: remote_addr, target:)
  end

  def scheduling_approval_conversation(settings, id)
    halt 404 unless SchedulingConversationStore::ID_PATTERN.match?(id)

    keys = stored_api_keys(settings, field: ApiHelpers::SCHEDULING_API_KEY_FIELD)
    keys.each_value do |entry|
      next unless entry.is_a?(Hash) && entry["id"].is_a?(String)

      key_id = entry.fetch("id")
      record = SchedulingConversation.with_store { SchedulingConversationStore.fetch(key_id:, id:) }
      return [key_id, record] if record
    end
    halt 404
  end

  def approve_scheduling_conversation(id, version, reply_message_id)
    BOOKING_LOCK.synchronize do
      current = SettingsStore.load
      key_id, = scheduling_approval_conversation(current, id)
      service, calendar_provider = scheduling_booking_service(current, key_id)
      booking = SchedulingConversationBooking.new(service:, settings: current, calendar_provider:)
      SchedulingConversation.new(key_id:, id:, booking:).approve(expected_version: version, reply_message_id:)
    end
  end

  def with_scheduling_approval
    yield
  rescue SchedulingConversation::NotFound
    halt 404
  rescue SchedulingConversation::Conflict, SchedulingConversationBooking::InvalidOffer => e
    halt 409, e.message
  rescue SchedulingConversation::Unavailable
    halt 503, "日程調整の会話または予約を確認できません。"
  end

  def scheduling_approval_time(value)
    Time.iso8601(value).getlocal("+09:00").strftime("%Y/%m/%d %H:%M")
  end
end

post "/api/v1/scheduling/conversations" do
  body = scheduling_conversation_start!(api_json_body!)
  with_scheduling_conversation do
    record = with_scheduling_request do
      SchedulingConversation.create(key_id: @scheduling_api_key_id, operation_id: body.fetch("operation_id"),
                                    attributes: body.except("operation_id"))
    end
    audit_scheduling_conversation(record, "start")
    api_json(SchedulingConversation.view(record))
  end
end

get "/api/v1/scheduling/conversations/:id" do
  with_scheduling_conversation do
    record = SchedulingConversation.fetch(key_id: @scheduling_api_key_id, id: params[:id])
    view = SchedulingConversation.view(record)
    view = scheduling_booking_change_view(record, view) if params["booking_change_intake"] == "1"
    api_json(view)
  end
end

post "/api/v1/scheduling/conversations/resolve" do
  input = scheduling_conversation_resolve!(api_json_body!)
  with_scheduling_conversation do
    record = SchedulingConversation.resolve(key_id: @scheduling_api_key_id, input:)
    api_json(SchedulingConversation.view(record))
  end
end

post "/api/v1/scheduling/conversations/followup_cases" do
  body = api_json_body!
  ids = scheduling_followup_case_ids!(body)
  with_scheduling_conversation do
    cases = SchedulingConversation.followup_cases(key_id: @scheduling_api_key_id, account: body.fetch("account"), ids:)
    api_json("cases" => cases)
  end
end

post "/api/v1/scheduling/conversations/:id/actions" do
  input = scheduling_conversation_action!(api_json_body!)
  with_scheduling_conversation { api_json(apply_scheduling_conversation_action(params[:id], input)) }
end

post "/api/v1/scheduling/conversations/:id/booking-change" do
  input = scheduling_booking_change_action!(api_json_body!)
  with_scheduling_conversation { api_json(apply_scheduling_booking_change(params[:id], input)) }
end

get "/admin/scheduling/conversations/:id/approval" do
  require_admin_page!
  with_scheduling_approval do
    _, record = scheduling_approval_conversation(SettingsStore.load, params[:id])
    @conversation = SchedulingConversation.view(record)
    @owner_period = record["owner_period"]
    erb :scheduling_approval
  end
end

post "/admin/scheduling/conversations/:id/approval" do
  require_admin!
  version = params[:expected_version]
  reply_message_id = params[:reply_message_id]
  unless version.is_a?(String) && /\A[1-9][0-9]{0,14}\z/.match?(version) && reply_message_id.is_a?(String) &&
         SchedulingConversationStore::MESSAGE_ID_PATTERN.match?(reply_message_id)
    halt 400, "承認する会話と返信を指定してください。"
  end

  with_scheduling_approval do
    approve_scheduling_conversation(params[:id], version.to_i, reply_message_id)
    AuditLog.record(:scheduling_conversation, ip: client_ip, target: "#{params[:id]} action=approve")
    redirect request.path_info, 303
  end
end
