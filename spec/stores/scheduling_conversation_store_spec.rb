# frozen_string_literal: true

require "scheduling_conversation_store"
require_relative "../support/firestore_retry_jitter"

RSpec.describe SchedulingConversationStore do
  let(:key) { SecureRandom.random_bytes(32) }
  let(:key_id) { "scheduling-key-1" }
  let(:attributes) { { topic: "打ち合わせ", participant: { email: "guest@example.test", name: "相手" } } }
  let(:message) do
    { account: "owner@example.test", peer: "guest@example.test", thread_id: "thread:1", message_id: "offer/1" }
  end

  after do
    described_class.configure(Digest::SHA256.digest(ENV.fetch("TOKEN_ENCRYPTION_KEY")), backend: "file")
  end

  def start_conversation(attrs = attributes, operation_id: "start/1", scope: key_id)
    described_class.create(key_id: scope, operation_id: operation_id, attributes: attrs)
  end

  def fetch_conversation(id, scope: key_id) = described_class.fetch(key_id: scope, id: id)
  def update_conversation(id, scope: key_id, &) = described_class.update(key_id: scope, id: id, &)
  def bind_message(id, scope: key_id) = described_class.bind_message(key_id: scope, id: id, **message)

  def resolve_message(scope: key_id, **overrides)
    described_class.resolve_message(key_id: scope, **message, **overrides)
  end

  shared_examples "日程調整の会話ストア" do |backend|
    before { described_class.configure(key, backend: backend) }

    it "設定し直しても会話を再開でき、他のキーの発行 ID からはアクセスできない" do
      record = start_conversation(attributes.merge(id: "偽のID", "id" => "別のID"))
      id = record.fetch("id")
      expect(id).to match(described_class::ID_PATTERN)
      expect(record.fetch("participant")).to eq("email" => "guest@example.test", "name" => "相手")

      described_class.configure(key, backend: backend)
      expect(fetch_conversation(id)).to eq(record)
      expect(fetch_conversation(id, scope: "scheduling-key-2")).to be_nil
      expect(update_conversation(id, scope: "scheduling-key-2") { raise "別キーのブロックを実行した" }).to be_nil
      expect(start_conversation(scope: "scheduling-key-2").fetch("id")).not_to eq(id)
    end

    it "開始 ID の再送では現在値を返し、開始内容が変わった場合は競合とする" do
      id = start_conversation.fetch("id")
      current = update_conversation(id) { |record| record.merge("status" => "waiting") }

      reordered = { "participant" => { "name" => "相手", "email" => "guest@example.test" }, "topic" => "打ち合わせ" }
      expect(start_conversation(reordered)).to eq(current)
      expect { start_conversation(attributes.merge(topic: "別件")) }.to raise_error(described_class::Conflict)
      expect(fetch_conversation(id)).to eq(current)
    end

    it "ブロックが nil を返すか例外になった場合は保存の内容を変えない" do
      original = start_conversation
      id = original.fetch("id")
      unchanged = update_conversation(id) do |record|
        record.fetch("participant").clear
        nil
      end
      expect(unchanged).to eq(original)

      expect do
        update_conversation(id) do |record|
          record.clear
          raise ArgumentError, "中断"
        end
      end.to raise_error(ArgumentError, "中断")
      expect(fetch_conversation(id)).to eq(original)
    end

    it "更新した属性を返し、会話 ID は変更させない" do
      id = start_conversation.fetch("id")
      replaced = update_conversation(id) { { id: "別ID", version: 2 } }

      expect(replaced).to eq("id" => id, "version" => 2)
      expect(fetch_conversation(id)).to eq(replaced)
    end

    it "未保存か形式外の会話 ID は取得・更新できない" do
      ["conversation_#{'a' * 64}", "../outside", nil].each do |id|
        expect(fetch_conversation(id)).to be_nil
        expect(update_conversation(id) { raise "不明な会話のブロックを実行した" }).to be_nil
      end
      expect { start_conversation(operation_id: "改行\n") }.to raise_error(ArgumentError, "invalid operation ID")
      expect { start_conversation(scope: "../key") }.to raise_error(ArgumentError, "invalid key ID")
    end
  end

  shared_examples "送信メッセージからの会話の逆引き" do |backend|
    before { described_class.configure(key, backend: backend) }

    it "同じアカウント・相手・スレッドの送信メッセージから、再構成後も会話を逆引きできる" do
      id = start_conversation.fetch("id")
      expect(resolve_message).to be_nil
      expect(bind_message(id)).to eq(id)

      described_class.configure(key, backend: backend)
      expect(resolve_message).to eq(id)
      expect(bind_message(id)).to eq(id)
      message.each_key do |field|
        expect(resolve_message(**{ field => "different" })).to be_nil
      end
    end

    it "別のキー発行 ID の名前空間から読み書きできない" do
      id = start_conversation.fetch("id")
      bind_message(id)
      other_scope = "scheduling-key-2"
      expect(resolve_message(scope: other_scope)).to be_nil
      expect { bind_message(id, scope: other_scope) }.to raise_error(ArgumentError)

      other_id = start_conversation(scope: other_scope).fetch("id")
      expect(bind_message(other_id, scope: other_scope)).to eq(other_id)
      expect(resolve_message(scope: other_scope)).to eq(other_id)
      expect(resolve_message).to eq(id)
    end

    it "形式外の会話 ID やメッセージの識別子を登録しない" do
      id = start_conversation.fetch("id")
      expect { bind_message("../outside") }.to raise_error(ArgumentError)

      [nil, "", "line\nbreak", "x" * 513].each do |invalid|
        expect(resolve_message(message_id: invalid)).to be_nil
        expect do
          described_class.bind_message(key_id: key_id, id: id, **message, message_id: invalid)
        end.to raise_error(ArgumentError)
      end
      expect(resolve_message).to be_nil
    end

    it "同じ送信メッセージに複数の会話が並行して登録された場合は1件だけ受理する" do
      ids = %w[first second].map { |operation_id| start_conversation(operation_id: operation_id).fetch("id") }
      add_firestore_retry_jitter(firestore) if backend == "firestore"
      ready = Queue.new
      start = Queue.new
      attempts = ids.map do |id|
        Thread.new do
          ready << true
          start.pop
          bind_message(id)
        rescue described_class::Conflict
          :conflict
        end
      end
      ids.size.times { ready.pop }
      ids.size.times { start << true }
      results = attempts.map(&:value)

      expect(results).to contain_exactly(:conflict, resolve_message)
      expect(ids).to include(resolve_message)
    end
  end

  context "ローカルファイル" do
    let(:directory) { TestEnvironment::SCHEDULING_CONVERSATIONS_DIR }

    after { FileUtils.rm_rf(directory) }

    include_examples "日程調整の会話ストア", "file"
    include_examples "送信メッセージからの会話の逆引き", "file"

    it "キーが 32 バイトより短い場合は設定時に拒否する" do
      expect { described_class.configure("short", backend: "file") }.to raise_error(ArgumentError, /32-byte key/)
    end

    it "会話の置き換え後にディレクトリ同期に失敗したら例外を返す" do
      id = start_conversation.fetch("id")
      expect(DurableFile).to receive(:replace).and_call_original
      allow_any_instance_of(File).to receive(:fsync).and_wrap_original do |sync|
        raise Errno::EIO if sync.receiver.path == directory

        sync.call
      end

      expect { update_conversation(id) { |record| record.merge("status" => "waiting") } }.to raise_error(Errno::EIO)
      expect(fetch_conversation(id)).to include("status" => "waiting")
    end

    it "0700 のディレクトリに 0600 のファイルで保存し、パスにも値にも生の識別子や PII を出さない" do
      record = start_conversation
      files = Dir.glob(File.join(directory, "*.enc"))
      expect(files.size).to eq(1)
      path = files.fetch(0)

      expect(File.stat(directory).mode & 0o777).to eq(0o700)
      expect(File.stat(File.join(directory, ".lock")).mode & 0o777).to eq(0o600)
      expect(File.stat(path).mode & 0o777).to eq(0o600)
      expect(File.basename(path)).to match(/\A[0-9a-f]{64}\.enc\z/)
      expect(File.binread(path)).not_to include("guest@example.test", key_id, record.fetch("id"))
    end

    it "破損した会話を不在とせず、同じ開始 ID で上書きしない" do
      id = start_conversation.fetch("id")
      path = Dir.glob(File.join(directory, "*.enc")).fetch(0)
      File.binwrite(path, "corrupt")

      expect { fetch_conversation(id) }.to raise_error(described_class::UnreadableRecord)
      expect { update_conversation(id) { {} } }.to raise_error(described_class::UnreadableRecord)
      expect { start_conversation }.to raise_error(described_class::UnreadableRecord)
      expect(File.binread(path)).to eq("corrupt")
    end

    it "送信メッセージの対応先を暗号化し、破損した場合は上書きしない" do
      id = start_conversation.fetch("id")
      paths = Dir.glob(File.join(directory, "*.enc"))
      bind_message(id)
      path = (Dir.glob(File.join(directory, "*.enc")) - paths).fetch(0)
      expect(File.basename(path)).to match(/\A[0-9a-f]{64}\.enc\z/)
      expect(File.binread(path)).not_to include(id, *message.values)

      File.binwrite(path, "corrupt")
      expect { resolve_message }.to raise_error(described_class::UnreadableRecord)
      expect { bind_message(id) }.to raise_error(described_class::UnreadableRecord)
      expect(File.binread(path)).to eq("corrupt")
    end

    it "並行する読み取りと更新で変更を取りこぼさない" do
      id = start_conversation(attributes.merge(version: 0)).fetch("id")
      threads = Array.new(6) do
        Thread.new { update_conversation(id) { |record| record.merge("version" => record.fetch("version") + 1) } }
      end

      expect(threads.map { |thread| thread.value.fetch("version") }.sort).to eq((1..6).to_a)
      expect(fetch_conversation(id).fetch("version")).to eq(6)
    end
  end

  context "Firestore", :firestore do
    include FirestoreRetryJitter

    let(:firestore) { FirestoreClient.build }
    let(:collection) { "test_scheduling_conversations_#{SecureRandom.hex(8)}" }

    before do
      require "stores/firestore_scheduling_conversation_store"
      stub_const("FirestoreSchedulingConversationStore::COLLECTION", collection)
    end
    after { firestore.col(collection).get.each { |snapshot| snapshot.ref.delete } }

    include_examples "日程調整の会話ストア", "firestore"
    include_examples "送信メッセージからの会話の逆引き", "firestore"

    it "暗号文のみを保存し、既存ドキュメントに暗号文がない場合は異常として扱う" do
      id = start_conversation.fetch("id")
      snapshots = firestore.col(collection).get.to_a
      expect(snapshots.size).to eq(1)
      snapshot = snapshots.fetch(0)
      expect(snapshot.data.keys).to eq([:enc])
      expect(snapshot[:enc]).not_to include("guest@example.test", key_id, id)
      expect(snapshot.ref.document_id).to match(/\A[0-9a-f]{64}\z/)

      snapshot.ref.set({ invalid: true })
      expect { fetch_conversation(id) }.to raise_error(IOError, "invalid Firestore scheduling conversation record")
      expect { start_conversation }.to raise_error(IOError, "invalid Firestore scheduling conversation record")
    end

    it "暗号化した逆引きを無関係なメッセージの保存先にコピーしても照合に失敗する" do
      id = start_conversation.fetch("id")
      records = firestore.col(collection).get.to_a.map { |snapshot| snapshot.ref.document_id }
      bind_message(id)
      message_doc = firestore.col(collection).get.find { |snapshot| !records.include?(snapshot.ref.document_id) }
      expect(message_doc.ref.document_id).to match(/\A[0-9a-f]{64}\z/)
      expect(message_doc.data.keys).to eq([:enc])
      expect(message_doc[:enc]).not_to include(id, *message.values)

      other_message = message.merge(message_id: "offer/2")
      described_class.bind_message(key_id: key_id, id: id, **other_message)
      copied = firestore.col(collection).get.find do |snapshot|
        !records.include?(snapshot.ref.document_id) && snapshot.ref.document_id != message_doc.ref.document_id
      end
      copied.ref.set({ enc: message_doc[:enc] })
      expect { resolve_message(message_id: "offer/2") }.to raise_error(described_class::UnreadableRecord)
    end
  end
end
