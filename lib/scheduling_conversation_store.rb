# frozen_string_literal: true

require "digest"
require "json"
require "openssl"
require_relative "token_cipher"
require_relative "stores/file_scheduling_conversation_store"

# 日をまたいで再開する日程調整の会話を、日程調整専用キーの発行 ID ごとに保存する。
module SchedulingConversationStore
  class Conflict < StandardError; end
  class UnreadableRecord < StandardError; end

  ID_PATTERN = /\Aconversation_[0-9a-f]{64}\z/
  KEY_ID_PATTERN = /\A[A-Za-z0-9_-]{1,128}\z/
  OPERATION_ID_PATTERN = /\A[!-~]{1,128}\z/
  MESSAGE_ID_PATTERN = /\A[!-~]{1,512}\z/

  module_function

  def configure(key, backend: ENV.fetch("STORE_BACKEND", "file"))
    raise ArgumentError, "conversation store requires a 32-byte key" unless key.is_a?(String) && key.bytesize == 32

    store = build_backend(backend)
    @id_key = OpenSSL::HMAC.digest("SHA256", key, "sukesan-scheduling-conversation-id")
    @storage_key = OpenSSL::HMAC.digest("SHA256", key, "sukesan-scheduling-conversation-storage")
    @message_key = OpenSSL::HMAC.digest("SHA256", key, "sukesan-scheduling-conversation-message")
    @cipher = TokenCipher.new(OpenSSL::HMAC.digest("SHA256", key, "sukesan-scheduling-conversation-encryption"))
    @backend = store
  end

  def create(key_id:, operation_id:, attributes:, derived_attributes: {})
    raise ArgumentError, "invalid key ID" unless valid_key_id?(key_id)
    raise ArgumentError, "invalid operation ID" unless valid_identifier?(operation_id, OPERATION_ID_PATTERN)

    store = backend
    id = "conversation_#{hmac(@id_key, key_id, operation_id)}"
    record = normalize_record(attributes, id)
    # サーバーの時刻設定を変更しても、同じ開始入力を再送できるようにする。
    digest = start_digest(record)
    store.update(hmac(@storage_key, key_id, id)) do |blob|
      next [nil, existing_record(blob, key_id, id, digest)] if blob

      stored = normalize_record(record.merge(derived_attributes), id)
      [encode({ "key_id" => key_id, "start_digest" => digest, "record" => stored }), stored]
    end
  end

  def fetch(key_id:, id:)
    return unless valid_lookup?(key_id, id)

    blob = backend.read(hmac(@storage_key, key_id, id))
    decode(blob, key_id, id).fetch("record") if blob
  end

  # Firestore は競合時にこのブロックを再実行する。外部への書き込みや通知はブロックの外で行う。
  def update(key_id:, id:)
    return unless valid_lookup?(key_id, id)

    backend.update(hmac(@storage_key, key_id, id)) do |blob|
      next [nil, nil] unless blob

      saved = decode(blob, key_id, id)
      current = saved.fetch("record")
      replacement = yield JSON.parse(JSON.generate(current))
      next [nil, current] if replacement.nil?

      record = normalize_record(replacement, id)
      [encode(saved.merge("record" => record)), record]
    end
  end

  # 送信を記録できる状態かの判定と、逆引き後の現行の提示との照合は呼び出し元が行う。
  def bind_message(key_id:, id:, account:, peer:, thread_id:, message_id:)
    lookup = message_lookup(key_id, account, peer, thread_id, message_id)
    raise ArgumentError, "invalid scheduling conversation message binding" unless lookup && fetch(key_id:, id:)

    backend.update(lookup) do |blob|
      next [encode({ "lookup" => lookup, "id" => id }), id] unless blob

      raise Conflict, "同じ送信メッセージが別の会話に登録されています。" unless decode_message(blob, lookup) == id

      [nil, id]
    end
  end

  def resolve_message(key_id:, account:, peer:, thread_id:, message_id:)
    lookup = message_lookup(key_id, account, peer, thread_id, message_id)
    return unless lookup

    blob = backend.read(lookup)
    decode_message(blob, lookup) if blob
  end

  def backend
    @backend || raise("SchedulingConversationStore.configure が未実行です")
  end

  def build_backend(name)
    case name
    when "file" then FileSchedulingConversationStore.new
    when "firestore"
      require_relative "stores/firestore_client"
      require_relative "stores/firestore_scheduling_conversation_store"
      FirestoreSchedulingConversationStore.new(firestore: FirestoreClient.build)
    else raise "未対応の STORE_BACKEND: #{name}"
    end
  end

  def valid_key_id?(key_id)
    valid_identifier?(key_id, KEY_ID_PATTERN)
  end

  def valid_identifier?(value, pattern)
    value.is_a?(String) && value.ascii_only? && pattern.match?(value)
  end

  def valid_lookup?(key_id, id)
    valid_key_id?(key_id) && valid_identifier?(id, ID_PATTERN)
  end

  def message_lookup(key_id, *identifiers)
    return unless valid_key_id?(key_id) && identifiers.all? { |value| valid_identifier?(value, MESSAGE_ID_PATTERN) }

    hmac(@message_key, key_id, *identifiers)
  end

  def hmac(key, *values)
    OpenSSL::HMAC.hexdigest("SHA256", key, JSON.generate(values))
  end

  def normalize_record(attributes, id)
    raise ArgumentError, "conversation attributes must be a hash" unless attributes.is_a?(Hash)

    attributes = attributes.reject { |key, _| key.to_s == "id" }
    JSON.parse(JSON.generate(attributes)).merge("id" => id)
  end

  def sort_keys(value)
    case value
    when Hash then value.keys.sort.to_h { |key| [key, sort_keys(value.fetch(key))] }
    when Array then value.map { |item| sort_keys(item) }
    else value
    end
  end

  def start_digest(record) = Digest::SHA256.hexdigest(JSON.generate(sort_keys(record)))

  def encode(saved) = @cipher.encrypt(JSON.generate(saved))

  def existing_record(blob, key_id, id, digest)
    saved = decode(blob, key_id, id)
    raise Conflict, "同じ開始操作 ID が別の会話内容に使われています。" unless saved.fetch("start_digest") == digest

    saved.fetch("record")
  end

  def decode(blob, key_id, id)
    saved = decode_json(blob)
    return saved if saved.is_a?(Hash) && saved["key_id"] == key_id && saved["start_digest"].is_a?(String) &&
                    saved["record"].is_a?(Hash) && saved["record"]["id"] == id

    raise UnreadableRecord, "invalid scheduling conversation record"
  end

  def decode_message(blob, lookup)
    saved = decode_json(blob)
    if saved.is_a?(Hash) && saved["lookup"] == lookup && valid_identifier?(saved["id"], ID_PATTERN)
      return saved.fetch("id")
    end

    raise UnreadableRecord, "invalid scheduling conversation message binding"
  end

  def decode_json(blob)
    JSON.parse(@cipher.decrypt(blob))
  rescue ArgumentError, TypeError, JSON::ParserError, OpenSSL::Cipher::CipherError
    # JSON の例外をそのまま返すと復号した内容がエラーメッセージに残り得る。
    raise UnreadableRecord, "invalid scheduling conversation data", cause: nil
  end

  private_class_method :backend, :build_backend, :valid_key_id?, :valid_identifier?, :valid_lookup?, :message_lookup,
                       :hmac, :normalize_record, :sort_keys, :start_digest, :encode, :existing_record, :decode,
                       :decode_message, :decode_json
end
