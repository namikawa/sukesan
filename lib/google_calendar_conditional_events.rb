# frozen_string_literal: true

module GoogleCalendarConditionalEvents
  # 変更・取消の照合では、不在と不正な応答を区別する。
  def get_scheduling_event(event_id)
    scheduling_event_body(@token.get(scheduling_event_url(event_id), **single_request_options))
  rescue OAuth2::Error => e
    return nil if [404, 410].include?(e.response&.status)

    raise
  end

  def reschedule_event(event_id, etag:, starts_at:, ends_at:, operation_id:)
    response = @token.patch(
      scheduling_event_url(event_id), **single_request_options,
      headers: { "Content-Type" => "application/json", "If-Match" => etag },
      params: { sendUpdates: "none", conferenceDataVersion: 1, supportsAttachments: true },
      body: JSON.generate(reschedule_payload(starts_at, ends_at, operation_id))
    )
    scheduling_event_body(response)
  end

  # 条件付き削除の成功応答だけを成立とし、404・410 は呼び出し側へ伝える。
  def delete_event_if_match(event_id, etag:)
    response = @token.delete(scheduling_event_url(event_id), **single_request_options,
                             headers: { "If-Match" => etag }, params: { sendUpdates: "none" })
    :deleted if [200, 204].include?(response.status) && response.body.to_s.empty?
  end

  private

  def scheduling_event_url(event_id)
    raise ArgumentError unless event_id.is_a?(String) && /\A[a-zA-Z0-9_-]+\z/.match?(event_id)

    "#{GoogleCalendarClient::BASE}/calendars/#{GoogleCalendarClient::CALENDAR_ID}/events/#{event_id}"
  end

  # oauth2 のリダイレクト追従で送信先を変えたり、同じ操作を再送したりしない。
  def single_request_options = { redirect_count: @token.client.options.fetch(:max_redirects) }

  def scheduling_event_body(response)
    raise GoogleSchedulingEvents::Incomplete unless response.status == 200

    event = JSON.parse(response.body)
    raise GoogleSchedulingEvents::Incomplete unless event.is_a?(Hash)

    event
  end

  def reschedule_payload(starts_at, ends_at, operation_id)
    {
      start: { dateTime: starts_at.iso8601 }, end: { dateTime: ends_at.iso8601 },
      extendedProperties: { private: { GoogleSchedulingEvents::CHANGE_OPERATION_PROPERTY => operation_id } }
    }
  end
end
