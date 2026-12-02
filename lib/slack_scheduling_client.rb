# frozen_string_literal: true

require "json"
require "net/http"
require "uri"
require "zlib"

class SlackSchedulingClient # rubocop:disable Metrics/ClassLength
  class ConfigurationError < StandardError; end
  class RequestError < StandardError; end
  class InvalidCursor < RequestError; end

  class AccessDenied < RequestError
    attr_reader :code

    def initialize(code)
      @code = ACCESS_ERRORS.find { |error| error == code }
      super(ACCESS_DENIED)
    end
  end

  class RateLimited < RequestError
    attr_reader :retry_after

    def initialize(retry_after)
      @retry_after = retry_after.to_i if /\A[0-9]{1,10}\z/.match?(retry_after)
      super("Slack API の回数制限に達しました。")
    end
  end

  TEAM_ID = /\AT[A-Z0-9]+\z/
  USER_ID = /\A[UW][A-Z0-9]+\z/
  BOT_ID = /\AB[A-Z0-9]+\z/
  DM_ID = /\AD[A-Z0-9]+\z/
  TIMESTAMP = /\A[0-9]+\.[0-9]{6}\z/
  CURSOR = /\A[!-~]{1,1024}\z/
  BLOCK_ID = /\A[!-~]{1,255}\z/
  BOT_TOKEN = /\Axoxb-[A-Za-z0-9_-]{1,1024}(?:\r?\n)?\z/
  SLACK_ESCAPES = { "&" => "&amp;", "<" => "&lt;", ">" => "&gt;" }.freeze
  PAGE_SIZE = 15
  MAX_PAGES = 100
  INVALID_INPUT = "Slack の送信先・時刻・本文の指定が不正です。"
  INVALID_RESPONSE = "Slack API の応答を確認できませんでした。"
  ACCESS_DENIED = "Slack API の認証情報と権限を確認してください。"
  ACCESS_ERRORS = %w[account_inactive channel_not_found ekm_access_denied invalid_auth missing_scope no_permission
                     not_allowed_token_type not_authed not_in_channel org_login_required restricted_action
                     team_access_not_granted token_expired token_revoked].freeze
  NETWORK_ERRORS = [SystemCallError, IOError, SocketError, Timeout::Error, OpenSSL::SSL::SSLError, Net::ProtocolError,
                    Net::HTTPBadResponse, Net::HTTPHeaderSyntaxError, Zlib::Error].freeze

  def initialize(env: ENV)
    @token = read_token(env["SUKESAN_SLACK_BOT_TOKEN_FILE"])
  end

  def inspect = "#<#{self.class}>"

  def auth_test
    data = post("auth.test", {})
    identity = data.slice("team_id", "user_id", "bot_id")
    unless matches?(TEAM_ID, identity["team_id"]) && matches?(USER_ID, identity["user_id"]) &&
           (!identity.key?("bot_id") || matches?(BOT_ID, identity["bot_id"]))
      raise RequestError, INVALID_RESPONSE
    end

    identity
  end

  def open_dm(peer:)
    raise RequestError, INVALID_INPUT unless matches?(USER_ID, peer)

    channel = post("conversations.open", users: peer)["channel"]
    raise RequestError, INVALID_RESPONSE unless channel.is_a?(Hash) && matches?(DM_ID, channel["id"])

    channel["id"]
  end

  def post_message(channel:, text:, thread_ts: nil, block_id: nil)
    validate_post_arguments(channel, thread_ts, block_id)

    text = message_text(text, block_id)
    arguments = { channel:, text:, thread_ts:, mrkdwn: false, unfurl_links: false, unfurl_media: false }.compact
    arguments[:blocks] = [{ type: "section", block_id:, text: { type: "plain_text", text: } }] if block_id
    data = post("chat.postMessage", arguments)
    raise RequestError, INVALID_RESPONSE unless data["channel"] == channel && valid_post_timestamp?(data, thread_ts)

    data["ts"]
  end

  def replies(channel:, thread_ts:, oldest: nil, latest: nil, cursor: nil, inclusive: false)
    raise RequestError, INVALID_INPUT unless matches?(TIMESTAMP, thread_ts) && [true, false].include?(inclusive)

    arguments = { channel:, ts: thread_ts, oldest:, latest:, cursor: }
    arguments[:inclusive] = true if inclusive
    page = conversation_page("conversations.replies", arguments)
    unless page["messages"].all? { |message| (message["thread_ts"] || message["ts"]) == thread_ts }
      raise RequestError, INVALID_RESPONSE
    end

    page
  end

  def history(channel:, oldest: nil, cursor: nil)
    conversation_page("conversations.history", { channel:, oldest:, cursor: })
  end

  def all_replies(channel:, thread_ts:, oldest: nil, inclusive: false)
    all_messages { |cursor| replies(channel:, thread_ts:, oldest:, cursor:, inclusive:) }
  end

  def all_history(channel:, oldest: nil)
    all_messages { |cursor| history(channel:, oldest:, cursor:) }
  end

  private

  def read_token(path)
    File.open(external_path(path), File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
      validate_token_file(file.stat)
      token = file.binmode.read(1032)
      raise ConfigurationError, "Slack トークンファイルに bot token を保存してください。" unless BOT_TOKEN.match?(token)

      token.chomp
    end
  rescue SystemCallError, IOError, ArgumentError
    raise ConfigurationError, "Slack トークンファイルを開けませんでした。", cause: nil
  end

  def validate_token_file(stat)
    return if stat.file? && stat.uid == Process.euid && (stat.mode & 0o7777) == 0o600

    raise ConfigurationError, "Slack トークンファイルは実行ユーザーが所有し、権限を 600 に設定してください。"
  end

  def external_path(path)
    unless path.is_a?(String) && File.absolute_path?(path)
      raise ConfigurationError, "SUKESAN_SLACK_BOT_TOKEN_FILE を絶対パスで指定してください。"
    end

    resolved = File.realpath(path)
    repository = File.realpath("..", __dir__)
    return resolved unless resolved == repository || resolved.start_with?("#{repository}/")

    raise ConfigurationError, "Slack トークンファイルは SUKESAN のリポジトリ外に保存してください。"
  end

  def validate_post_arguments(channel, thread_ts, block_id)
    return if matches?(DM_ID, channel) && (thread_ts.nil? || matches?(TIMESTAMP, thread_ts)) &&
              (block_id.nil? || matches?(BLOCK_ID, block_id))

    raise RequestError, INVALID_INPUT
  end

  def message_text(text, block_id)
    raise RequestError, INVALID_INPUT unless text.is_a?(String) && text.valid_encoding? && !text.empty?

    escaped = text.encode(Encoding::UTF_8).gsub(/[&<>]/, SLACK_ESCAPES)
    return escaped if escaped.length <= (block_id ? 3000 : 4000)

    raise RequestError, INVALID_INPUT
  rescue EncodingError
    raise RequestError, INVALID_INPUT, cause: nil
  end

  def valid_post_timestamp?(data, thread_ts)
    message = data["message"]
    matches?(TIMESTAMP, data["ts"]) && message.is_a?(Hash) && message["ts"] == data["ts"] &&
      (thread_ts.nil? || message["thread_ts"] == thread_ts)
  end

  def conversation_page(method, arguments)
    raise RequestError, INVALID_INPUT unless valid_page_arguments?(arguments)

    query = URI.encode_www_form(arguments.merge(limit: PAGE_SIZE).compact)
    data = request(Net::HTTP::Get.new("/api/#{method}?#{query}"))
    { "messages" => validated_messages(data["messages"]), "next_cursor" => next_cursor(data) }
  end

  def valid_page_arguments?(arguments)
    matches?(DM_ID, arguments[:channel]) && (arguments[:oldest].nil? || matches?(TIMESTAMP, arguments[:oldest])) &&
      (arguments[:latest].nil? || matches?(TIMESTAMP, arguments[:latest])) &&
      (arguments[:cursor].nil? || matches?(CURSOR, arguments[:cursor]))
  end

  def validated_messages(messages)
    return messages if messages.is_a?(Array) && messages.all? { |message| valid_message?(message) }

    raise RequestError, INVALID_RESPONSE
  end

  def valid_message?(message)
    message.is_a?(Hash) && message["type"] == "message" && matches?(TIMESTAMP, message["ts"]) &&
      (!message.key?("thread_ts") || matches?(TIMESTAMP, message["thread_ts"])) &&
      valid_message_blocks?(message["blocks"])
  end

  def valid_message_blocks?(blocks)
    blocks.nil? || (blocks.is_a?(Array) && blocks.all?(Hash))
  end

  def next_cursor(data)
    metadata = data.fetch("response_metadata", {})
    raise RequestError, INVALID_RESPONSE unless metadata.is_a?(Hash)

    has_more = data.fetch("has_more", false)
    raise RequestError, INVALID_RESPONSE unless [true, false].include?(has_more)

    cursor = metadata.fetch("next_cursor", "")
    return cursor if matches?(CURSOR, cursor)
    return nil if cursor == "" && !has_more

    raise RequestError, INVALID_RESPONSE
  end

  def matches?(pattern, value) = value.is_a?(String) && value.ascii_only? && pattern.match?(value)

  def all_messages
    cursors = Set.new
    messages = []
    cursor = nil
    MAX_PAGES.times do
      page = yield(cursor)
      messages.concat(page.fetch("messages"))
      cursor = page.fetch("next_cursor")
      return messages unless cursor

      raise RequestError, INVALID_RESPONSE unless cursors.add?(cursor)
    end
    raise RequestError, INVALID_RESPONSE
  end

  def post(method, arguments)
    request = Net::HTTP::Post.new("/api/#{method}", "Content-Type" => "application/json; charset=utf-8")
    request.body = JSON.generate(arguments)
    request(request)
  rescue JSON::GeneratorError
    raise RequestError, INVALID_INPUT, cause: nil
  end

  def request(request)
    request["Accept"] = "application/json"
    request["Authorization"] = "Bearer #{@token}"
    response_data(http.request(request), page_request: request.is_a?(Net::HTTP::Get))
  rescue *NETWORK_ERRORS, JSON::ParserError
    raise RequestError, INVALID_RESPONSE, cause: nil
  end

  def response_data(response, page_request:)
    raise RateLimited, response["Retry-After"] if response.is_a?(Net::HTTPTooManyRequests)
    raise RequestError, INVALID_RESPONSE unless %w[200 401 403].include?(response.code)

    data = parse_json(response)
    return data if response.is_a?(Net::HTTPOK) && data.is_a?(Hash) && data["ok"] == true

    raise_response_error(data, page_request:)
  end

  def parse_json(response)
    body = String.new(response.body || "", encoding: Encoding::UTF_8)
    raise RequestError, INVALID_RESPONSE unless body.valid_encoding?

    JSON.parse(body)
  end

  def raise_response_error(data, page_request:)
    if data.is_a?(Hash) && data["ok"] == false
      code = data["error"]
      raise AccessDenied, code if ACCESS_ERRORS.include?(code)
      raise InvalidCursor, "Slack API の履歴取得位置が無効です。" if page_request && code == "invalid_cursor"
    end

    raise RequestError, INVALID_RESPONSE
  end

  def http
    connection = Net::HTTP.new("slack.com", 443, nil)
    connection.use_ssl = true
    connection.verify_mode = OpenSSL::SSL::VERIFY_PEER
    connection.verify_hostname = true
    connection.open_timeout = 3
    connection.write_timeout = 3
    connection.read_timeout = 10
    connection.max_retries = 0
    connection.ignore_eof = false
    connection
  end
end # rubocop:enable Metrics/ClassLength
