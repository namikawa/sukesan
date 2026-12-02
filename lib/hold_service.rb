# frozen_string_literal: true

require "openssl"
require "securerandom"
require "time"
require_relative "ticket_store"
require_relative "ticket_status"
require_relative "ticket_transitions"
require_relative "google_calendar_client"
require_relative "event"
require_relative "event_format"
require_relative "pending_scheduling_slots"

# 複数カレンダー仮押さえの中核トランザクション（作成・決定・個別削除・全取りやめ）を担うサービス。
#
# BookingService と同じく、整合性の核（ロックによる直列化・チケットの状態遷移の順序・
# 失敗時のロールバック）を HTTP 層から分離する。
# Web 関心（params 検証・holder 照合・HTTP ステータス・flash）はルート側に残す。
#
# セキュリティ上の設計制約: 操作対象のイベント ID はチケットに保存した値のみを使う。
# クライアント入力から event id を受け取ってはならない（任意イベント削除への横展開を防ぐ）。
class HoldService # rubocop:disable Metrics/ClassLength
  MAX_HOLDS = 5
  TITLE_PREFIX = "[仮ブロック] "

  # status: :ok / :slot_taken / :ticket_used / :not_held / :api_failure
  #   confirm の :slot_taken は選んだ候補の [仮ブロック] が削除・移動されていた、:api_failure はその確認に
  #   失敗した（いずれも決定していない）。
  # failed_deletes: 削除に失敗した仮押さえイベント数（[仮ブロック] のままカレンダーに残る）
  # patch_failed: 決定イベントの件名更新に失敗した（決定自体は成立している）
  Result = Struct.new(:status, :meet_link, :failed_deletes, :patch_failed, :calendar_mismatch, keyword_init: true)

  def initialize(lock:, availability:, calendar_client:, event_id_key:, connection_id: nil, connection_valid: nil)
    @lock = lock
    @availability = availability
    @calendar_client = calendar_client
    @event_id_key = event_id_key
    @connection_id = connection_id
    @connection_valid = connection_valid
  end

  # 仮押さえを作成する（active → held）。slots は [[Time, Time], ...]（件数・重複はルート側で検証済み）。
  # ロック内で最新の空きを再検証し、チケット遷移 → イベント作成×N の順で行う。
  # private_event: true なら [仮ブロック] イベント全件を visibility=private で作成する（センシティブな
  # 件名は仮押さえの時点で露出するため、作成時に指定する。決定は patch で visibility に触れず維持される）。
  def hold(token:, requester:, title:, slots:, holder_key:, private_event: false, now: Time.now)
    @lock.synchronize do
      return Result.new(status: :connection_changed) unless connection_current?
      return Result.new(status: :slot_taken) unless slots.all? { |s, e| @availability.slot_available?(s, e) }

      reserve_and_hold(token, slots, requester: requester, title: title, holder_key: holder_key,
                                     private_event: private_event, now: now)
    end
  rescue PendingSchedulingSlots::Unavailable
    Result.new(status: :api_failure)
  end

  # 仮押さえから 1 件を決定する（held → used）。決定イベントを確定形へ更新し、他の候補を削除する。
  # 仮押さえイベント自体が枠を専有しているため、空きの再検証は行わない（他チケットと競合しない）。
  # ただしカレンダー上で削除・移動されていることがあるため、決定の前に選んだ候補の [仮ブロック] が
  # 同じ時間帯で残っているかを確かめ、残っていない・確かめられない場合はチケットに触れずに返す。
  # send_invites: true ならゲストのオプトインとして参加者へ Google の標準招待メールを送る（既定は送らない）。
  def confirm(token:, slot_start:, attendees: [], video_url: "", request_meet: false, send_invites: false,
              now: Time.now)
    @lock.synchronize do
      ticket = TicketStore.find(token, now: now)
      chosen = TicketTransitions.find_hold(ticket, slot_start, now: now)
      return Result.new(status: :not_held) if chosen.nil?
      return Result.new(status: :calendar_mismatch) unless calendar_matches?(ticket)

      return Result.new(status: :slot_taken) if protected_change_overlaps?(chosen, now)

      status = check_hold_event(chosen)
      return Result.new(status: status) unless status == :ok

      confirm_chosen(token, chosen, ticket, now: now, video_url: video_url, attendees: attendees,
                                            request_meet: request_meet, send_invites: send_invites)
    end
  rescue PendingSchedulingSlots::Unavailable
    Result.new(status: :api_failure)
  end

  # 仮押さえから 1 件を取り除く（最後の 1 件なら cancelled）。対応するイベントも削除する。
  def remove(token:, slot_start:, now: Time.now)
    @lock.synchronize do
      original_calendar = calendar_matches?(TicketStore.find(token, now: now))
      removed = TicketStore.remove_hold!(token, slot_start: slot_start, now: now)
      return Result.new(status: :not_held) if removed.nil?

      remove_events([removed], original_calendar)
    end
  end

  # 仮押さえをすべて取りやめて終了する（held → cancelled）。イベントもすべて削除する。
  def cancel(token:, now: Time.now)
    @lock.synchronize do
      original_calendar = calendar_matches?(TicketStore.find(token, now: now))
      holds = TicketStore.cancel_hold!(token, now: now)
      return Result.new(status: :not_held) if holds.nil?

      remove_events(holds, original_calendar)
    end
  end

  private

  def protected_change_overlaps?(chosen, now)
    first, last = chosen.fetch_values("slot_start", "slot_end").map { |value| Time.iso8601(value) }
    PendingSchedulingSlots.events(connection_id: @connection_id, now:, changes_only: true).any? do |event|
      event.starts_at < last && first < event.ends_at
    end
  end

  def connection_current?
    @connection_valid.nil? || @connection_valid.call
  end

  def reserve_and_hold(token, slots, requester:, title:, holder_key:, private_event:, now:)
    attempt = SecureRandom.uuid
    holds = slots.map { |s, e| hold_entry(token, attempt, s, e) }
    attrs = { "requester" => requester, "title" => title, "holder_key" => holder_key, "holds" => holds,
              "calendar_connection_id" => @connection_id, "calendar_operation_id" => attempt }
    held = TicketStore.start_calendar_operation(
      token, status: "held", operation_id: attempt, now: now, recovered: true
    ) do
      TicketStore.hold!(token, attrs: attrs, now: now)
    end
    return Result.new(status: :unconfirmed) if held == :unconfirmed
    return Result.new(status: :ticket_used) unless held

    result = create_hold_events(token, requester, title, holds, now, private_event: private_event)
    finish_calendar_operation(token, attempt, result, status: "held", now: now)
  end

  def confirm_chosen(token, chosen, ticket, now:, attendees:, **)
    attempt = SecureRandom.uuid
    holds = reserve_confirmation(token, chosen, ticket, attempt, attendees: attendees, now: now)
    return Result.new(status: :unconfirmed) if holds == :unconfirmed
    return Result.new(status: :not_held) if holds.nil?

    meet_link, patch_failed = patch_chosen(chosen, ticket, attendees: attendees, **)
    failed = delete_events(holds - [chosen])
    result = Result.new(status: :ok, meet_link: meet_link, failed_deletes: failed, patch_failed: patch_failed)
    finish_calendar_operation(token, attempt, result, status: "used", now: now)
  end

  def reserve_confirmation(token, chosen, ticket, attempt, attendees:, now:)
    attrs = { "calendar_operation_id" => attempt, "calendar_operation_confirmed" => false }
    attrs["attendees"] = attendees unless attendees.empty?
    TicketStore.start_calendar_operation(
      token, status: "used", operation_id: attempt, now: now, recovered: ticket.fetch("holds")
    ) do
      TicketStore.confirm_hold!(token, slot_start: chosen.fetch("slot_start"), attrs: attrs, now: now)
    end
  end

  def finish_calendar_operation(token, attempt, result, status:, now:)
    return result unless result.status == :ok
    return result if TicketStore.confirm_calendar_operation!(token, attempt, status: status, now: now)

    Result.new(status: :unconfirmed)
  end

  def calendar_matches?(ticket)
    return true unless @connection_valid

    @connection_id && ticket&.fetch("calendar_connection_id", nil) == @connection_id && connection_current?
  end

  def remove_events(entries, original_calendar)
    return Result.new(status: :ok, failed_deletes: entries.size, calendar_mismatch: true) unless original_calendar

    Result.new(status: :ok, failed_deletes: delete_events(entries))
  end

  # token・試行ごとのランダム値（attempt）・スロットから導くイベント ID を持つ hold エントリ。
  # 同じ token・同じ候補でも試行ごとに ID が変わる。失敗時の後始末で削除した ID は Google で再利用できず、
  # 同じ ID のままだと同じ候補での再試行が 409 になるため。
  def hold_entry(token, attempt, starts_at, ends_at)
    digest = OpenSSL::HMAC.hexdigest("SHA256", @event_id_key, "#{token}:hold:#{attempt}:#{starts_at.iso8601}")
    { "event_id" => "sukesan#{digest[0, 40]}",
      "slot_start" => starts_at.iso8601, "slot_end" => ends_at.iso8601 }
  end

  def create_hold_events(token, requester, title, holds, now, private_event:)
    attempted = []
    holds.each do |entry|
      # 応答を受け取れなくても Google 側では作成されていることがあるため、呼ぶ前に後始末の対象へ積む。
      attempted << entry
      create_hold_event(entry, requester, title, now, private_event: private_event)
    end
    Result.new(status: :ok)
  rescue StandardError => e
    # 途中で失敗したら（409 を含む）、作成を試みたイベントをすべて削除してチケットを active へ戻す
    # （再試行できるようにする）。作られていない ID の削除は delete_event が成功として扱う。
    warn "[HoldService] 仮押さえの作成失敗: #{e.class}（作成を試みたイベントを削除します）"
    Result.new(status: rollback_attempted(token, attempted) ? :api_failure : :unconfirmed)
  end

  def create_hold_event(entry, requester, title, now, private_event:)
    @calendar_client.create_event(hold_event(entry, requester, title, now),
                                  id: entry["event_id"], private_event: private_event)
  end

  def hold_event(entry, requester, title, now)
    deadline = (now + TicketStatus::HOLD_TTL_SECONDS).getlocal.strftime("%Y-%m-%d %H:%M")
    Event.new(
      source: "google",
      title: "#{TITLE_PREFIX}#{EventFormat.summary(title: title, requester: requester)}",
      starts_at: Time.iso8601(entry["slot_start"]),
      ends_at: Time.iso8601(entry["slot_end"]),
      all_day: false,
      description: "#{EventFormat.description(requester: requester)}\n" \
                   "調整ツールの仮押さえです。#{deadline} までに 1 件に決定されます。"
    )
  end

  # 決定する候補の [仮ブロック] が Google 上に同じ時間帯で残っているか。戻り値は :ok / :slot_taken
  # （無い・削除済み・時間帯が違う）/ :api_failure（確認自体が失敗した。曖昧なら決定しない側へ倒す）。
  # 原因調査のため例外クラスのみ記録する（メッセージは API 応答＝秘密を含み得るため出さない）。
  def check_hold_event(entry)
    found = @calendar_client.get_event(entry["event_id"])
    live = GoogleCalendarClient.live_at?(found, Time.iso8601(entry["slot_start"]), Time.iso8601(entry["slot_end"]))
    live ? :ok : :slot_taken
  rescue StandardError => e
    warn "[HoldService] 決定前の仮押さえイベントの確認失敗: #{e.class}（決定しません）"
    :api_failure
  end

  # 決定イベントを確定形（prefix 無しの件名・任意項目）へ更新する。戻り値は [meet_link, patch_failed]。
  # 更新に失敗しても決定（used への遷移）は取り消さない: 予定自体は正しい枠に存在しており、
  # 件名の [仮ブロック] 残りは運用で修正できる。ここで巻き戻すと二重決定の余地が生まれる方が害が大きい。
  def patch_chosen(chosen, ticket, video_url:, attendees:, request_meet:, send_invites:)
    description = EventFormat.description(requester: ticket["requester"], video_url: video_url)
    response = @calendar_client.patch_event(
      chosen["event_id"],
      summary: EventFormat.summary(title: ticket["title"], requester: ticket["requester"]),
      description: description, attendees: attendees, request_meet: request_meet,
      send_updates: send_invites ? "all" : "none"
    )
    [request_meet ? GoogleCalendarClient.meet_link(response) : nil, false]
  rescue StandardError => e
    warn "[HoldService] 決定イベントの更新失敗: #{e.class}（[仮ブロック] の件名のまま残ります）"
    [nil, true]
  end

  # イベントを削除し、失敗した件数を返す（失敗分は [仮ブロック] として残る＝prefix で手動掃除可能）。
  def delete_events(entries)
    entries.count do |entry|
      @calendar_client.delete_event(entry["event_id"])
      false
    rescue StandardError => e
      warn "[HoldService] 仮押さえイベントの削除失敗: #{e.class}"
      true
    end
  end

  def rollback_attempted(token, attempted)
    delete_events(attempted)
    TicketStore.reactivate!(token)
  rescue StandardError => e
    warn "[HoldService] 仮押さえ失敗後の状態確認失敗: #{e.class}"
    false
  end
end # rubocop:enable Metrics/ClassLength
