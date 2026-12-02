# frozen_string_literal: true

require "json"
require "net/http"
require "uri"

# ゲスト操作（予約・仮押さえ・決定・全取りやめ）を管理者の Slack へ知らせる通知。
# Incoming Webhook に {"text": "..."} を JSON POST するだけの薄いクライアント。
#
# 設計は AuditLog と揃える: 起動時に configure（webhook URL を保持）し、テスト環境では
# configure を呼ばないため no-op のままになる。ENV が未設定・空なら configure しない＝通知無効
# （deny-by-default）。
#
# 通知はあくまでベストエフォート。送信失敗（HTTP エラー・タイムアウト・接続不可）は絶対に
# 呼び出し元（予約・仮押さえ処理）へ伝播させない。webhook URL は秘密情報なので、ログ・例外
# メッセージには一切出さない（クラス名だけを残す）。
module SlackNotifier
  module_function

  # 接続・読み取りとも短く切る。ゲストのレスポンス（予約完了画面への遷移）を Slack 送信で
  # 待たせないため。通知が数秒で届かなくても業務影響はなく、遅延より握りつぶしを優先する。
  OPEN_TIMEOUT = 3 # 秒
  READ_TIMEOUT = 3 # 秒

  # Slack メンバー ID の形式（ユーザー U… / ワークスペース間ユーザー W…）。任意文字列を
  # Slack 記法として素通しさせないため、この形式だけをメンションとして受け付ける。
  MEMBER_ID_PATTERN = /\A[UW][A-Z0-9]+\z/i

  # Slack が記法の目印として扱う 3 文字と、その文字参照。通知の本文には依頼者名・件名などの外部入力が入るため、
  # 本文はすべて置き換えて書かれたとおりに表示させ、`<!channel>` やリンクなどの記法として解釈させない。
  SLACK_ESCAPES = { "&" => "&amp;", "<" => "&lt;", ">" => "&gt;" }.freeze

  # 起動時に Incoming Webhook の URL とメンション指定を設定する。nil/空なら configure せず
  # 通知無効のまま。テスト環境では呼ばない（AuditLog と同じく既定 no-op）。
  def configure(webhook_url, mention: nil)
    url = webhook_url.to_s.strip
    @uri = url.empty? ? nil : URI.parse(url)
    @mention = normalize_mention(mention)
  end

  # SLACK_MENTION の値を Slack Incoming Webhook が解釈する記法へ正規化する。
  # 未設定・空・不正値はメンションなし（nil）にフォールバックする（fail-safe）。
  def normalize_mention(mention)
    value = mention.to_s.strip
    return nil if value.empty?

    case value.downcase
    when "channel" then "<!channel>"
    when "here" then "<!here>"
    else
      return "<@#{value.upcase}>" if MEMBER_ID_PATTERN.match?(value)

      # 任意文字列を Slack 記法として送らない。値そのものはログに出さない。
      warn "[SlackNotifier] SLACK_MENTION の値が不正なためメンションなしで通知します"
      nil
    end
  end

  def notify(text)
    post(text) if configured?
    nil
  rescue StandardError => e
    # 通知はベストエフォート。失敗しても呼び出し元の処理は止めない（クラス名だけ残す。
    # webhook URL・レスポンス本文は秘密・不要なので出さない）。
    warn "[SlackNotifier] 通知の送信失敗: #{e.class}"
    nil
  end

  def configured? = @uri.is_a?(URI::HTTP) && !@uri.host.to_s.empty?

  def deliver(text)
    return :rejected unless configured?

    response = post(text)
    return :sent if response.code == "200" && response.body == "ok"
    return :rejected if response.is_a?(Net::HTTPClientError)

    :unknown
  rescue StandardError => e
    warn "[SlackNotifier] 受付結果を確認できません: #{e.class}"
    :unknown
  end

  def post(text)
    escaped = text.to_s.gsub(/[&<>]/, SLACK_ESCAPES)
    body = @mention ? "#{@mention} #{escaped}" : escaped
    request = Net::HTTP::Post.new(@uri.request_uri, "Content-Type" => "application/json")
    request.body = JSON.generate("text" => body)
    http_client.request(request)
  end
  private_class_method :post

  def http_client
    http = Net::HTTP.new(@uri.host, @uri.port)
    http.use_ssl = (@uri.scheme == "https")
    http.open_timeout = OPEN_TIMEOUT
    http.read_timeout = READ_TIMEOUT
    http
  end
end
