# frozen_string_literal: true

require "date"
require "json"
require "net/http"
require "openssl"
require "uri"
require "zlib"

class SchedulingAvailabilityClient # rubocop:disable Metrics/ClassLength
  class ConfigurationError < StandardError; end
  class RequestError < StandardError; end
  class RedirectError < RequestError; end
  class BookingHTTPError < RequestError; end

  class ConversationHTTPError < RequestError
    CONFLICT_CODES = %w[booking_not_delegated].freeze

    attr_reader :code

    def initialize(status = nil, code: nil)
      @code = CONFLICT_CODES.find { |allowed| allowed == code } if status == "409"
      super(status)
    end
  end

  HOST = "127.0.0.1"
  API_PATH = "/api/v1/scheduling"
  DATE_PATTERN = "[0-9]{4}-[0-9]{2}-[0-9]{2}"
  REQUEST_ID_PATTERN = "availability_[0-9a-f]{8}(?:-[0-9a-f]{4}){3}-[0-9a-f]{12}"
  STORED_REQUEST_ID_PATTERN = "availability_[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[0-9a-f]{4}-[0-9a-f]{12}"
  CONVERSATION_ID_PATTERN = "conversation_[0-9a-f]{64}"
  CONVERSATION_STATUSES = %w[started offer_ready offer_sending awaiting_reply needs_offer owner_approval_pending
                             booking_pending confirmed confirmation_sending completed closed].freeze
  FOLLOWUP_REQUIRED_FIELDS = %w[id account peer title status].freeze
  FOLLOWUP_OPTIONAL_FIELDS = %w[thread_id offer_message_id].freeze
  KEY_PATTERN = /\A[0-9a-f]{64}(?:\r?\n)?\z/
  INVALID_RESPONSE = "SUKESAN API の空き検索結果を読み取れませんでした。"
  REDIRECT_MESSAGE = "SUKESAN API がリダイレクトを返しました。接続方式とポートを確認してください。"
  NETWORK_ERRORS = [SystemCallError, IOError, SocketError, Timeout::Error, OpenSSL::SSL::SSLError, Net::ProtocolError,
                    Net::HTTPBadResponse, Net::HTTPHeaderSyntaxError, Zlib::Error].freeze
  HTTP_ERRORS = {
    "401" => "日程調整専用キーを認証できませんでした。キーファイルと管理画面での発行状態を確認してください。",
    "403" => "日程調整の空き検索 API を利用できません。SUKESAN の版とローカル接続の設定を確認してください。",
    "404" => "日程調整の空き検索 API を利用できません。SUKESAN の版と日程調整専用キーの発行を確認してください。",
    "429" => "空き検索の回数制限に達しました。1 分ほど待ってから再試行してください。",
    "502" => "Google カレンダーから予定を取得できませんでした。時間をおいて再試行してください。",
    "503" => "Google カレンダーとの連携を利用できません。SUKESAN の管理画面で Google 連携を確認してください。"
  }.freeze

  def initialize(env: ENV)
    @scheme = env.fetch("SUKESAN_MCP_API_SCHEME", "http")
    unless %w[http https].include?(@scheme)
      raise ConfigurationError, "SUKESAN_MCP_API_SCHEME に http または https を指定してください。"
    end

    @port = api_port(env.fetch("SUKESAN_MCP_API_PORT", "3000"))
    @read_timeout = api_read_timeout(env.fetch("SUKESAN_MCP_READ_TIMEOUT", "30"))
    @key = read_key(env["SUKESAN_MCP_KEY_FILE"])
  end

  def search(start_date:, end_date:, duration_minutes:, windows: nil)
    validate_query(start_date, end_date, duration_minutes)
    period = { start_date:, end_date:, duration_minutes: }
    request = if windows
                json_post("#{API_PATH}/availability", period.merge(windows:))
              else
                Net::HTTP::Get.new("#{API_PATH}/availability?#{URI.encode_www_form(period)}", request_headers)
              end
    send_request(request) { |response| handle_search_response(response) }
  end

  def lookup(request_id:)
    raise RequestError unless request_id.match?(/\A#{REQUEST_ID_PATTERN}\z/)

    request = Net::HTTP::Get.new("#{API_PATH}/requests/#{request_id}", request_headers)
    send_request(request) { |response| handle_booking_response(response, %w[200]) }
  end

  def book(arguments)
    request = json_post("#{API_PATH}/bookings", arguments)
    send_request(request) { |response| handle_booking_response(response, %w[200 201]) }
  end

  def start_conversation(arguments)
    conversation_response(json_post("#{API_PATH}/conversations", arguments))
  end

  def start_key_binding(operation_id)
    OpenSSL::HMAC.hexdigest("SHA256", @key, "sukesan-slack-start/v1:#{operation_id}")
  end

  def get_conversation(id:, booking_change_intake: false)
    path = conversation_path(id)
    path += "?booking_change_intake=1" if booking_change_intake == true
    request = Net::HTTP::Get.new(path, request_headers)
    conversation_response(request)
  end

  def resolve_conversation(arguments)
    conversation_response(json_post("#{API_PATH}/conversations/resolve", arguments))
  end

  def followup_cases(account:, ids:)
    request = json_post("#{API_PATH}/conversations/followup_cases", { account:, ids: })
    project_followup_cases(conversation_response(request), account:, ids:)
  end

  def advance_conversation(id:, operation:)
    conversation_response(json_post("#{conversation_path(id)}/actions", operation))
  end

  def advance_booking_change(id:, operation:)
    conversation_response(json_post("#{conversation_path(id)}/booking-change", operation))
  end

  private

  def project_followup_cases(data, account:, ids:)
    rows = project_object(data, "cases")["cases"]
    raise RequestError unless rows.is_a?(Array)

    cases = rows.map { |row| project_followup_case(row, account) }
    returned_ids = cases.map { |row| row.fetch("id") }
    raise RequestError unless ids.intersection(returned_ids).size == returned_ids.size

    cases
  rescue TypeError
    raise RequestError, cause: nil
  end

  def project_followup_case(row, account)
    result = project_object(row, *FOLLOWUP_REQUIRED_FIELDS, *FOLLOWUP_OPTIONAL_FIELDS)
    raise RequestError unless result["account"] == account && CONVERSATION_STATUSES.include?(result["status"])
    raise RequestError unless result.values_at(*FOLLOWUP_REQUIRED_FIELDS).all? { |value| nonempty_string?(value) }

    optional_values = result.values_at(*FOLLOWUP_OPTIONAL_FIELDS).compact
    raise RequestError unless optional_values.all? { |value| nonempty_string?(value) }

    result
  end

  def nonempty_string?(value) = value.is_a?(String) && !value.empty?

  def conversation_path(id)
    raise RequestError unless id.is_a?(String) && /\A#{CONVERSATION_ID_PATTERN}\z/.match?(id)

    "#{API_PATH}/conversations/#{id}"
  end

  def conversation_response(request)
    send_request(request) do |response|
      raise ConversationHTTPError.new(response.code, code: conflict_code(response)) unless response.is_a?(Net::HTTPOK)

      parse_json(response)
    end
  rescue JSON::ParserError
    raise RequestError, cause: nil
  end

  def conflict_code(response)
    return unless response.code == "409"

    data = parse_json(response)
    error = data["error"] if data.is_a?(Hash)
    error["code"] if error.is_a?(Hash)
  rescue JSON::ParserError, *NETWORK_ERRORS
    nil
  end

  def request_headers = { "Accept" => "application/json", "Authorization" => "Bearer #{@key}" }

  def json_post(path, arguments)
    request = Net::HTTP::Post.new(path, request_headers.merge("Content-Type" => "application/json"))
    request.body = JSON.generate(arguments)
    request
  end

  def send_request(request)
    http.request(request) do |response|
      raise RedirectError, REDIRECT_MESSAGE if response.is_a?(Net::HTTPRedirection)

      return yield(response)
    end
  rescue Net::ReadTimeout
    raise RequestError, "ローカルの SUKESAN API の応答待ちがタイムアウトしました。", cause: nil
  rescue *NETWORK_ERRORS
    raise RequestError, "ローカルの SUKESAN API に接続できませんでした。", cause: nil
  end

  def api_port(value)
    port = value.to_i if /\A[0-9]{1,5}\z/.match?(value)
    return port if port&.between?(1, 65_535)

    raise ConfigurationError, "SUKESAN_MCP_API_PORT に 1〜65535 の整数を指定してください。"
  end

  def api_read_timeout(value)
    timeout = value.to_i if /\A[0-9]+\z/.match?(value)
    return timeout if timeout&.between?(1, 3600)

    raise ConfigurationError, "SUKESAN_MCP_READ_TIMEOUT に 1〜3600 の整数（秒）を指定してください。"
  end

  def read_key(path)
    File.open(external_key_path(path), File::RDONLY | File::NOFOLLOW | File::NONBLOCK) do |file|
      validate_key_file(file.stat)
      key = file.read(67)
      raise ConfigurationError, "キーファイルに発行した日程調整専用キーを保存してください。" unless KEY_PATTERN.match?(key)

      key.chomp
    end
  rescue SystemCallError, IOError, ArgumentError
    raise ConfigurationError, "SUKESAN_MCP_KEY_FILE のキーファイルを開けませんでした。"
  end

  def external_key_path(path)
    raise ConfigurationError, "SUKESAN_MCP_KEY_FILE を絶対パスで指定してください。" unless path && File.absolute_path?(path)

    resolved = File.realpath(path)
    repository = File.realpath("..", __dir__)
    return resolved unless resolved.start_with?("#{repository}/")

    raise ConfigurationError, "キーファイルは SUKESAN のリポジトリ外に保存してください。"
  end

  def validate_key_file(stat)
    return if stat.file? && stat.uid == Process.euid && (stat.mode & 0o477) == 0o400

    raise ConfigurationError, "キーファイルは実行ユーザーが所有し、権限を 600 に設定してください。"
  end

  def validate_query(start_date, end_date, duration_minutes)
    raise RequestError, "終了日は開始日以降の日付を指定してください。" if parse_date(start_date) > parse_date(end_date)

    return if duration_minutes.is_a?(Integer) && duration_minutes.positive? && (duration_minutes % 15).zero?

    raise RequestError, "所要時間は15分の正の倍数で指定してください。"
  end

  def parse_date(value)
    return Date.iso8601(value, Date::GREGORIAN) if /\A#{DATE_PATTERN}\z/.match?(value)

    raise Date::Error
  rescue Date::Error
    raise RequestError, "開始日と終了日を YYYY-MM-DD 形式の有効な日付で指定してください。"
  end

  def http
    # 第3引数の nil で環境変数由来のプロキシを無効にする。
    connection = Net::HTTP.new(HOST, @port, nil)
    connection.open_timeout = 3
    connection.write_timeout = 3
    connection.read_timeout = @read_timeout
    connection.max_retries = 0
    connection.ignore_eof = false
    connection.use_ssl = @scheme == "https"
    connection.verify_mode = OpenSSL::SSL::VERIFY_PEER
    connection.verify_hostname = true
    connection
  end

  def handle_search_response(response)
    return project_result(parse_json(response)) if response.is_a?(Net::HTTPOK)

    raise RequestError, HTTP_ERRORS.fetch(response.code, "SUKESAN API で空き時間を確認できませんでした。")
  rescue JSON::ParserError, KeyError, TypeError
    raise RequestError, INVALID_RESPONSE, cause: nil
  end

  def project_result(data)
    raise TypeError unless data.is_a?(Hash) && data["slots"].is_a?(Array)

    result = data.slice("request_id", "query_only", "reason", "duration_minutes")
    result["slots"] = data["slots"].map { |slot| project_object(slot, "starts_at", "ends_at", "priority") }
    result["unsearched_period"] = project_period(data.fetch("unsearched_period"))
    result
  end

  def handle_booking_response(response, codes)
    raise BookingHTTPError, response.code unless codes.include?(response.code)

    result = project_object(parse_json(response), "request_id", "status", "booking_id", "starts_at", "ends_at",
                            "reason", "google_deleted", "unsearched_period")
    raise RequestError if response.code == "201" && result["status"] != "confirmed"

    result.merge(result.slice("unsearched_period").transform_values { |period| project_period(period) })
  rescue JSON::ParserError, TypeError
    raise RequestError, cause: nil
  end

  def parse_json(response)
    body = String.new(response.body || "", encoding: Encoding::UTF_8)
    raise JSON::ParserError unless body.valid_encoding?

    JSON.parse(body)
  end

  def project_period(period) = period.nil? ? nil : project_object(period, "start_date", "end_date")

  def project_object(object, *keys)
    raise TypeError unless object.is_a?(Hash)

    object.slice(*keys)
  end
end # rubocop:enable Metrics/ClassLength
