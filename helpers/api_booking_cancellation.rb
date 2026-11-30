# frozen_string_literal: true

# 取消記録と外部カレンダーの結果は個別に確認する。
module ApiBookingCancellation
  def cancellation_calendar!(ticket)
    expected = ticket[TicketStatus.scheduling?(ticket) ? "scheduling_connection_id" : "calendar_connection_id"]
    return if expected.to_s.empty?

    saved = TokenStore.load!(:google)
    api_google_token!(nil) unless saved
    return unless saved["scheduling_connection_id"] == expected

    access = access_from_saved_token(:google, OAuthClients.google, saved, reload: TokenStore.method(:load!))
    api_google_token!(access)
  rescue StandardError => e
    warn "[api] 取消前の Google 連携情報の取得失敗: #{e.class}"
    api_error!(503, "calendar_read_unavailable", "元の Google 連携を確認できません。予定は変更していません。同じ予約 ID で再試行してください。")
  end

  # 呼出元の予約ロック内で、保存結果が不明なら Google 削除の手前で止める。
  def store_booking_cancellation(ticket)
    TicketStore.cancel_booking!(ticket.fetch("token"))
  rescue StandardError => e
    warn "[api] 取消状態の保存確認に失敗: #{e.class}"
    :storage_unconfirmed
  end

  def cancellation_storage_error!(id, target)
    message = "取消状態の保存を確認できません。Google への削除と参加者への取消通知は未実行です。" \
              "予約状態を照会し、確定済みなら同じ ID で再試行、取消済みなら元の Google カレンダーで予定を確認してください。"
    AuditLog.record(:booking_cancellation_unconfirmed, ip: remote_addr, target: target)
    SlackNotifier.notify("予約 #{id} の取消結果を確認してください。#{message}")
    api_error!(503, "cancellation_unconfirmed", message)
  end

  # 取消した予約の予定を Google から削除し、削除できたか（404/410＝既に無い場合も true）を返す。
  # 失敗しても例外を伝播させず false を返す: チケットは cancelled のまま維持し（取消の意思を優先する）、
  # 残った予定は管理者が手動で削除できるようにする（呼び出し側が結果を応答・通知に載せる）。
  # notify_attendees: true なら Google から参加者へキャンセル通知を送る（呼び出し側のオプトイン）。
  def delete_booking_event(google_access, event_id, notify_attendees:)
    GoogleCalendarClient.new(google_access)
                        .delete_event(event_id, send_updates: notify_attendees ? "all" : "none")
  rescue StandardError => e
    warn "[api] 予約イベントの削除失敗: #{e.class}"
    false
  end

  def cancel_calendar_event(ticket, google_access, notify_attendees:)
    return :unconfirmed unless google_access

    deleted = delete_booking_event(google_access, ticket.fetch("event_id"), notify_attendees: notify_attendees)
    return :unconfirmed unless deleted
    return :deleted unless TicketStatus.scheduling?(ticket)

    TicketStore.record_scheduling_deletion(ticket.fetch("token")) ? :deleted : :deleted_unrecorded
  end
end
