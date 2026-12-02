# frozen_string_literal: true

require "json"
require "time"
require "securerandom"
require "oauth2"
require_relative "event"
require_relative "google_calendar_conditional_events"
require_relative "google_scheduling_events"

# Google Calendar API (v3) を呼び出すクライアント。
# OAuth2::AccessToken を受け取り、その認可で API を実行する。
class GoogleCalendarClient
  include GoogleCalendarConditionalEvents

  # 同じ event id が既に存在する（409）ことを呼び出し側へ伝える例外（扱いは呼び出し側が決める）。
  class Conflict < StandardError; end

  CALENDAR_ID = "primary"
  BASE = "https://www.googleapis.com/calendar/v3"
  PAGE_SIZE = 2500
  MAX_PAGES = 50 # 暴走防止の backstop（現実的なデータでは到達前に完了する）

  # sendUpdates として Google API へ渡してよい値（サーバ側で統制）。
  # none = 招待メールを送らない（既定）/ all = 参加者全員へ Google の標準招待メールを送る。
  # 許可値以外（externalOnly や不正な文字列）は none に落とす（fail-closed）。
  SEND_UPDATES_MODES = %w[none all].freeze

  def initialize(access_token)
    @token = access_token
  end

  # 指定期間のイベント一覧を取得する。繰り返し予定は singleEvents で展開する。
  # 日程調整用の取得では、全ページを確認できなければ候補を返さないよう例外にする。
  def list_events(time_min:, time_max:, for_scheduling: false, exclude_original: nil)
    items = []
    page_token = nil
    query = for_scheduling ? GoogleSchedulingEvents.query(exclude_original:) : {}
    MAX_PAGES.times do
      body = fetch_events_page(time_min, time_max, page_token, query)
      items.concat(event_page_items(body, for_scheduling))
      page_token = body["nextPageToken"]
      break if page_token.nil? || page_token.empty?
    end
    return items.map { |item| build_event(item) } unless for_scheduling

    GoogleSchedulingEvents.parse_items(items, page_token, exclude_original:, time_min:, time_max:)
  end

  # Google カレンダーへイベントを作成する。
  # attendees: 参加者メールアドレスの配列（参加者として登録する）。
  # request_meet: true なら Google Meet のリンクを発行する。
  # send_updates: 招待メールの送信モード（SEND_UPDATES_MODES 参照。既定 none＝送らない）。
  # private_event: true のときだけ visibility=private を付ける（カレンダー共有相手には「予定あり」とだけ
  #   表示される）。false ならフィールド自体を送らず Google の既定に委ねる。
  # 戻り値は作成された API レスポンス（JSON をパースしたハッシュ。Meet リンク取得に使う）。
  # id: を渡すとクライアント指定のイベント ID で作成する。
  # 既に同じ ID が存在する場合（409）は Conflict を送出する。
  def create_event(event, attendees: [], request_meet: false, id: nil, send_updates: "none", private_event: false)
    response = @token.post(
      "#{BASE}/calendars/#{CALENDAR_ID}/events",
      headers: { "Content-Type" => "application/json" },
      params: insert_params(request_meet, send_updates),
      body: JSON.generate(create_payload(event, attendees, request_meet, id, private_event))
    )
    JSON.parse(response.body)
  rescue OAuth2::Error => e
    raise Conflict if e.response&.status == 409

    raise
  end

  # イベントを 1 件取得する（作成の応答を受け取れなかったときの存在確認に使う）。
  # 戻り値は API レスポンス（JSON をパースしたハッシュ）。存在しない（404）・削除済み（410）は nil。
  # それ以外の失敗は例外をそのまま送出する（「無い」と「確認できない」を呼び出し側が区別できるように）。
  def get_event(event_id)
    JSON.parse(@token.get("#{BASE}/calendars/#{CALENDAR_ID}/events/#{event_id}").body)
  rescue OAuth2::Error => e
    return nil if [404, 410].include?(e.response&.status)

    raise
  end

  # イベントを削除する。既に存在しない（404）・削除済み（410）の場合は成功扱いにする（冪等）。
  # send_updates: キャンセル通知の送信モード（SEND_UPDATES_MODES 参照。既定 none＝通知を送らない）。
  # 招待メールを送った予定を取り消す場合だけ all を指定する（呼び出し側のオプトイン）。
  def delete_event(event_id, send_updates: "none")
    @token.delete("#{BASE}/calendars/#{CALENDAR_ID}/events/#{event_id}",
                  params: { sendUpdates: send_updates_mode(send_updates) })
    true
  rescue OAuth2::Error => e
    return true if [404, 410].include?(e.response&.status)

    raise
  end

  # イベントの一部項目を更新する（仮押さえの確定で使用: 件名の prefix 除去・説明の差し替え・
  # 参加者/Google Meet の追加）。指定した項目だけを送る。send_updates は create_event と同じ
  # 送信モード（既定 none）。戻り値は更新後の API レスポンス
  # （JSON をパースしたハッシュ。Meet リンク取得に使う）。
  def patch_event(event_id, summary: nil, description: nil, attendees: [], request_meet: false,
                  send_updates: "none")
    response = @token.patch(
      "#{BASE}/calendars/#{CALENDAR_ID}/events/#{event_id}",
      headers: { "Content-Type" => "application/json" },
      params: insert_params(request_meet, send_updates),
      body: JSON.generate(patch_payload(summary, description, attendees, request_meet))
    )
    JSON.parse(response.body)
  end

  # 作成レスポンスから Google Meet のリンクを取り出す（無ければ nil）。
  def self.meet_link(response)
    response["hangoutLink"] ||
      response.dig("conferenceData", "entryPoints")
              &.find { |entry| entry["entryPointType"] == "video" }&.dig("uri")
  end

  # get_event の応答が生きていて（削除済みでない）、時間帯が starts_at〜ends_at（Time）と一致するか。
  # オフセット表記の違いを吸収するため Time に変換し、エポック秒（to_i）で比較する。
  # 存在しない（nil）・dateTime を持たない＝終日予定・パースできない値は不一致として扱う。
  def self.live_at?(event, starts_at, ends_at)
    return false unless event.is_a?(Hash) && event["status"] != "cancelled"

    Time.iso8601(event.dig("start", "dateTime").to_s).to_i == starts_at.to_i &&
      Time.iso8601(event.dig("end", "dateTime").to_s).to_i == ends_at.to_i
  rescue ArgumentError
    false
  end

  private

  def event_page_items(body, for_scheduling)
    for_scheduling ? GoogleSchedulingEvents.page_items(body) : (body["items"] || [])
  end

  def fetch_events_page(time_min, time_max, page_token, query)
    params = {
      timeMin: time_min.getutc.iso8601,
      timeMax: time_max.getutc.iso8601,
      singleEvents: true, orderBy: "startTime", maxResults: PAGE_SIZE
    }.merge(query)
    params[:pageToken] = page_token if page_token
    JSON.parse(@token.get("#{BASE}/calendars/#{CALENDAR_ID}/events", params: params).body)
  end

  def meet_create_request
    { createRequest: { requestId: SecureRandom.uuid, conferenceSolutionKey: { type: "hangoutsMeet" } } }
  end

  def build_event(item)
    Event.new(
      source: "google",
      external_id: item["id"],
      title: item["summary"],
      starts_at: parse_time(item["start"]),
      ends_at: parse_time(item["end"]),
      location: item["location"],
      all_day: !item.dig("start", "date").nil?
    )
  end

  def parse_time(node)
    return nil if node.nil?

    value = node["dateTime"] || node["date"]
    value && Time.parse(value)
  end

  # events.insert / events.patch のクエリパラメータ。sendUpdates は既定 none（招待メールを送らない）で、
  # ゲストが明示的にオプトインしたときのみ all。
  def insert_params(request_meet, send_updates)
    params = { sendUpdates: send_updates_mode(send_updates) }
    params[:conferenceDataVersion] = 1 if request_meet
    params
  end

  # sendUpdates として Google API へ渡す値。許可値以外は none に落とし、Google API へ渡す値を
  # サーバ側で統制する（クライアント提示値をそのまま流さない）。
  def send_updates_mode(send_updates)
    SEND_UPDATES_MODES.include?(send_updates) ? send_updates : "none"
  end

  # events.patch に送る JSON ボディ（指定された項目のみ）。
  def patch_payload(summary, description, attendees, request_meet)
    payload = {}
    payload[:summary] = summary if summary
    payload[:description] = description if description
    payload[:attendees] = attendees.map { |email| { email: email } } unless attendees.empty?
    payload[:conferenceData] = meet_create_request if request_meet
    payload
  end

  # events.insert に送る JSON ボディを組み立てる（任意項目は指定があるときだけ含める）。
  # visibility は private_event のときだけ送る（patch_event は visibility に触れないため、
  # 作成時の指定が決定（patch）後も維持される）。
  def create_payload(event, attendees, request_meet, id, private_event)
    payload = event_payload(event)
    payload[:id] = id if id
    payload[:attendees] = attendees.map { |email| { email: email } } unless attendees.empty?
    payload[:conferenceData] = meet_create_request if request_meet
    payload[:visibility] = "private" if private_event
    payload
  end

  def event_payload(event)
    payload = { summary: event.title, location: event.location }.merge(period(event))
    payload[:description] = event.description if event.description
    payload
  end

  def period(event)
    ends_at = event.ends_at || event.starts_at

    if event.all_day
      { start: { date: event.starts_at.getutc.strftime("%F") }, end: { date: ends_at.getutc.strftime("%F") } }
    else
      { start: { dateTime: event.starts_at.iso8601 }, end: { dateTime: ends_at.iso8601 } }
    end
  end
end
