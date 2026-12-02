# frozen_string_literal: true

module BookingChangeLabels
  KINDS = { "reschedule" => "日程変更", "cancel" => "予約取消", "clarify" => "返信の確認" }.freeze
  STATUSES = {
    "needs_clarification" => "相手の意向を要確認", "waiting_webhook" => "所有者向けSlack通知の設定待ち",
    "owner_review" => "所有者に相談中", "offer_ready" => "変更候補の連絡待ち", "awaiting_selection" => "相手の候補選択待ち",
    "ready" => "手配前の再確認待ち", "unknown" => "カレンダーへの反映を要確認", "rescheduled" => "日程変更済み",
    "cancelled" => "取消済み", "unchanged" => "元の予約を維持", "rejected" => "手配不成立"
  }.freeze
  DELIVERIES = {
    "pending" => "送信待ち", "sending" => "送信の確認中", "sent" => "受付済み", "unknown" => "送信結果不明",
    "rejected" => "拒否・要対応", "held" => "保留", "not_required" => "対象外", nil => "対象外"
  }.freeze
  REASONS = {
    "original_unverified" => "元の予定の日時・主催者・版を確認できません。",
    "clarification_required" => "相手の返信から操作を一つに特定できません。",
    "history_unavailable" => "元のDMスレッドの履歴を照合できません。",
    "webhook_not_configured" => "所有者向けSlack Webhookの設定を待っています。",
    "owner_approval_required" => "委任期間外の日時を含むため、この依頼への承認が必要です。",
    "owner_period_unavailable" => "この予約の委任期間を確認できません。", "calendar_changed" => "Google連携が変わっています。",
    "booking_disabled" => "自動確定が無効になっています。", "duration_not_allowed" => "元の所要時間が現在の設定で許可されていません。",
    "no_available_slot" => "提示できる空き枠がありません。", "slot_taken" => "選ばれた枠に空きがありません。",
    "upstream_error" => "カレンダーの空き状況を取得できません。", "request_expired" => "新しい手配の受付期限を過ぎました。",
    "upstream_rejected" => "Googleが今回の操作を拒否しました。", "result_unconfirmed" => "Googleへの反映結果を確定できません。",
    "booking_cancelled" => "この予約は通常の取消手続きで既に取り消されています。",
    "upstream_rejected_original_unverified" => "Googleが今回の操作を拒否し、元の予定が残っているかを確認できません。",
    "result_changed" => "現在の予約状態が連絡予定の内容と一致しません。",
    "result_unavailable" => "連絡の前に現在のGoogle予定を取得できません。",
    "result_unverifiable" => "記録した予定の版を確認できないため、相手への連絡を保留します。",
    "denied" => "相手への投稿が拒否されました。", "send_unknown" => "相手への投稿が届いたか確認できません。"
  }.freeze

  def self.reason(value) = REASONS.fetch(value, "依頼の内容を確認してください。")

  def self.clock(time) = time.strftime(time.sec.zero? ? "%H:%M" : "%H:%M:%S")

  def self.date_and_clock(time) = "#{time.strftime('%Y/%m/%d')} #{clock(time)}"
end
