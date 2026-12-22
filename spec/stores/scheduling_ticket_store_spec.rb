# frozen_string_literal: true

require "tmpdir"

require "stores/firestore_ticket_store" if ENV["FIRESTORE_EMULATOR_HOST"]

RSpec.shared_examples "秘書の日程調整のチケット保存" do
  let(:issued_at) { Time.iso8601("2026-06-21T23:50:00+09:00") }
  let(:attempted_at) { issued_at + (23 * 3_600) }
  let(:token) { "a" * 64 }
  let(:attrs) { { "scheduling_key_id" => "test-key", "scheduling_generation" => "test-calendar" } }
  let(:pending_attrs) do
    {
      "status" => "scheduling_pending", "requester" => "山田", "title" => "打合せ", "event_id" => "sukesan123",
      "slot_start" => "2026-06-23T10:00:00+09:00", "slot_end" => "2026-06-23T10:30:00+09:00"
    }
  end

  def create_scheduling(ticket_token = token)
    store.create_scheduling!(ticket_token, attrs: attrs, now: issued_at)
  end

  def mark_pending
    store.update_scheduling!(token, from: "scheduling_query", attrs: pending_attrs, now: attempted_at)
  end

  it "照会を一度だけ保存し、通常の一覧やゲストには公開しない" do
    expect(create_scheduling).to be(true)
    expect(store.create_scheduling!(token, attrs: {}, now: attempted_at)).to be(false)
    expect(store.find_scheduling(token, now: attempted_at)).to include(
      attrs.merge("status" => "scheduling_query", "created_at" => issued_at.iso8601, "token" => token)
    )
    expect(store.find(token, now: attempted_at)).to be_nil
    expect(store.all(now: attempted_at)).to be_empty
    expect(store.scheduling_pending(now: attempted_at)).to be_empty
  end

  it "候補照会だけの記録は24時間で失効し、登録の試行を許さない" do
    create_scheduling
    expired_at = issued_at + 86_400
    expect(store.find_scheduling(token, now: expired_at)).to be_nil
    result = store.update_scheduling!(token, from: "scheduling_query", attrs: pending_attrs, now: expired_at)
    expect(result).to be(false)
  end

  it "試行を一度だけ開始でき、最初の試行から30日間読み戻せる" do
    create_scheduling
    expect(mark_pending).to be(true)
    expect(mark_pending).to be(false)
    expires_at = attempted_at + (30 * 86_400)
    store.create(now: expires_at - 1) # file では古いバケットの掃除も走る。

    restarted = new_store
    expect(restarted.find_scheduling(token, now: expires_at - 1)).to include(
      pending_attrs.merge("attempted_at" => attempted_at.iso8601)
    )
    expect(restarted.scheduling_pending(now: expires_at - 1).map { |ticket| ticket["token"] }).to eq([token])
    expect(restarted.all(now: attempted_at).map { |ticket| ticket["token"] }).not_to include(token)
    expect(restarted.find_scheduling(token, now: expires_at)).to be_nil
    expect(restarted.scheduling_pending(now: expires_at)).to be_empty
  end

  it "後からリンクした依頼は元の試行日時と照会期限を引き継ぎ、一覧やゲストに公開しない" do
    create_scheduling
    mark_pending
    linked_token = "b" * 64
    linked_issued_at = attempted_at + (2 * 86_400)
    linked_at = linked_issued_at + 3_600
    expect(store.create_scheduling!(linked_token, attrs: attrs, now: linked_issued_at)).to be(true)

    linked_attrs = {
      "status" => "scheduling_linked", "scheduling_linked_token" => token,
      "scheduling_intent" => { "title" => "打合せ" },
      "attempted_at" => store.find_scheduling(token, now: linked_at).fetch("attempted_at")
    }
    result = store.update_scheduling!(linked_token, from: "scheduling_query", attrs: linked_attrs, now: linked_at)
    expect(result).to be(true)

    expect(store.find(linked_token, now: linked_at)).to be_nil
    expect(store.all(now: linked_at)).to be_empty
    expect(store.scheduling_pending(now: linked_at).map { |ticket| ticket["token"] }).to eq([token])
    allow(TicketStore).to receive(:backend).and_return(store)
    expect(TicketStore.api_id_candidates(now: linked_at).to_h { |ticket, listed| [ticket["token"], listed] })
      .to eq(token => false)

    expires_at = attempted_at + (30 * 86_400)
    restarted = new_store
    expect(restarted.find_scheduling(linked_token, now: expires_at - 1)).to include(
      linked_attrs.merge("created_at" => linked_issued_at.iso8601, "attempted_at" => attempted_at.iso8601)
    )
    expect(restarted.find_scheduling(linked_token, now: expires_at)).to be_nil
  end

  it "未送信の依頼だけに合意の参照を追記でき、試行が失効した後も元の期限でリンクを保存できる" do
    create_scheduling
    mark_pending
    deadline = attempted_at + TicketStatus::SCHEDULING_RESULT_TTL
    linked_token = "b" * 64
    expect(store.create_scheduling!(linked_token, attrs: attrs, now: deadline - 1)).to be(true)
    expect(store.scheduling_queries(now: deadline).map { |ticket| ticket["token"] }).to eq([linked_token])

    reference = { "token" => token, "attempted_at" => attempted_at.iso8601 }
    expect(store.remember_scheduling_reference!(token, fingerprint: "agreement", reference: reference,
                                                       now: deadline - 1)).to be(false)
    2.times do
      expect(store.remember_scheduling_reference!(linked_token, fingerprint: "agreement", reference: reference,
                                                                now: deadline)).to be(true)
    end
    expect(store.find_scheduling(linked_token, now: deadline)).to include(
      "status" => "scheduling_query", "scheduling_pending_references" => { "agreement" => reference }
    )
    expired_original = store.find_scheduling(token, now: deadline, include_expired: true)
    expect(expired_original).to include("status" => "scheduling_pending")

    linked_attrs = { "status" => "scheduling_linked", "scheduling_linked_token" => token,
                     "scheduling_intent" => { "title" => "打合せ" }, "attempted_at" => attempted_at.iso8601 }
    result = store.update_scheduling!(linked_token, from: "scheduling_query", attrs: linked_attrs, now: deadline)
    expect(result).to be(true)
    expect(store.find_scheduling(linked_token, now: deadline)).to be_nil
    expect(new_store.find_scheduling(linked_token, now: deadline, include_expired: true)).to include(linked_attrs)
  end

  it "一覧期間を過ぎても照会可能な原本の短縮 ID を衝突候補に含める" do
    allow(TicketStore).to receive(:backend).and_return(store)
    used_token = "b" * 64
    cancelled_token = "c" * 64
    [token, used_token, cancelled_token].each do |ticket_token|
      create_scheduling(ticket_token)
      store.update_scheduling!(ticket_token, from: "scheduling_query", attrs: pending_attrs, now: attempted_at)
    end
    used = { "status" => "used" }
    [used_token, cancelled_token].each do |ticket_token|
      store.update_scheduling!(ticket_token, from: "scheduling_pending", attrs: used, now: attempted_at)
    end
    store.cancel_booking!(cancelled_token, now: attempted_at)

    expires_at = attempted_at + (30 * 86_400)
    current = store.create(now: expires_at - 3_600)
    expect(store.all(now: expires_at - 1).map { |ticket| ticket["token"] }).to eq([current])
    expect(TicketStore.api_id_candidates(now: expires_at - 1).to_h { |ticket, listed| [ticket["token"], listed] })
      .to eq(current => true, token => false, used_token => false, cancelled_token => false)
    expect(TicketStore.api_id_candidates(now: expires_at).to_h { |ticket, listed| [ticket["token"], listed] })
      .to eq(current => true)
  end

  it "登録の確認後に通常一覧に載せ、取消と Google 側の削除確認を別々に保存する" do
    create_scheduling
    used = { "status" => "used" }
    expect(store.update_scheduling!(token, from: "scheduling_query", attrs: used, now: attempted_at)).to be(false)
    mark_pending
    expect(store.update_scheduling!(token, from: "scheduling_pending", attrs: used, now: attempted_at)).to be(true)
    expect(store.all(now: attempted_at)).to match([a_hash_including("status" => "used", "token" => token)])
    expect(store.find(token, now: attempted_at)).to be_nil
    expect(store.reactivate!(token, now: attempted_at)).to be(false)

    expect(store.cancel_booking!(token, now: attempted_at)).to include("event_id" => "sukesan123")
    expect(store.find_scheduling(token, now: attempted_at)).to include(
      "status" => "cancelled", "google_deleted" => false
    )
    deleted = { "status" => "cancelled", "google_deleted" => true }
    expect(store.update_scheduling!(token, from: "cancelled", attrs: deleted, now: attempted_at)).to be(true)
    expect(store.find_scheduling(token, now: attempted_at)).to include(
      deleted.merge("attempted_at" => attempted_at.iso8601)
    )
    expect(store.all(now: attempted_at)).to match([a_hash_including("status" => "cancelled", "token" => token)])
    expect(store.scheduling_pending(now: attempted_at)).to be_empty
  end

  it "照会時に拒否された記録と送信後に拒否が確認できた記録を通常一覧から除く" do
    rejected = { "status" => "scheduling_rejected", "scheduling_rejection_reason" => "slot_taken" }
    other_token = "b" * 64
    create_scheduling
    create_scheduling(other_token)
    mark_pending
    expect(store.update_scheduling!(token, from: "scheduling_pending", attrs: rejected, now: attempted_at)).to be(true)
    result = store.update_scheduling!(other_token, from: "scheduling_query", attrs: rejected, now: attempted_at)
    expect(result).to be(true)
    expect(store.find_scheduling(token, now: attempted_at)).to include(rejected)
    expect(store.find_scheduling(other_token, now: attempted_at)).to include(rejected)
    expect(store.all(now: attempted_at)).to be_empty
    expect(store.scheduling_pending(now: attempted_at)).to be_empty
  end

  it "未確認の仮押さえと決定前の候補を、同じ連携の空き判定にだけ使う" do
    allow(TicketStore).to receive(:backend).and_return(store)
    ordinary = store.create(now: attempted_at)
    holds = [
      pending_attrs.slice("slot_start", "slot_end", "event_id"),
      { "slot_start" => "2026-06-23T11:00:00+09:00", "slot_end" => "2026-06-23T11:30:00+09:00", "event_id" => "other" }
    ]
    creation = { "holds" => holds, "calendar_connection_id" => "calendar", "calendar_operation_id" => "creating" }
    expect(store.hold!(ordinary, attrs: creation, now: attempted_at)).to be(true)

    expect(pending_starts("calendar")).to eq(holds.map { |hold| hold.fetch("slot_start") })
    expect(pending_starts("other-calendar")).to be_empty
    expect(store.scheduling_pending(now: attempted_at)).to be_empty
    expect(store.confirm_calendar_operation!(ordinary, "creating", now: attempted_at)).to be(true)
    expect(pending_starts("calendar")).to be_empty
    expect(store.find(ordinary, now: attempted_at)).to include("status" => "held", "holds" => holds)

    choosing = { "calendar_operation_id" => "choosing", "calendar_operation_confirmed" => false }
    store.confirm_hold!(ordinary, slot_start: holds.first.fetch("slot_start"), attrs: choosing, now: attempted_at)
    expect(store.find(ordinary, now: attempted_at)).to include("status" => "used")
    expect(pending_starts("calendar")).to eq(holds.map { |hold| hold.fetch("slot_start") })
    expect(store.confirm_calendar_operation!(ordinary, "choosing", now: attempted_at)).to be(true)
    expect(pending_starts("calendar")).to be_empty
    expect(store.find(ordinary, now: attempted_at)).not_to have_key("holds")
  end

  let(:protected_change) do
    {
      "id" => "operation-1", "status" => "unknown", "kind" => "reschedule", "protected" => true,
      "calendar_identity" => "original-google-account",
      "original" => { "starts_at" => pending_attrs.fetch("slot_start"), "ends_at" => pending_attrs.fetch("slot_end") },
      "destination" => { "starts_at" => "2026-06-23T10:15:00+09:00", "ends_at" => "2026-06-23T10:45:00+09:00" }
    }
  end

  def prepare_booking_change
    create_scheduling
    mark_pending
    used = { "status" => "used", "scheduling_connection_id" => "original" }
    store.update_scheduling!(token, from: "scheduling_pending", now: attempted_at, attrs: used)
    attrs = { "booking_change" => protected_change }
    store.update_booking_change!(token, expected: nil, attrs:, now: attempted_at)
  end

  it "解決前は新旧枠を同じ連携先で保護し、再連携したカレンダーの同一性が不明な間も保持する" do
    prepare_booking_change
    allow(TicketStore).to receive(:backend).and_return(store)
    expect(store.cancel_booking!(token, now: attempted_at)).to be_falsey
    starts = protected_change.values_at("original", "destination").map { |slot| slot.fetch("starts_at") }
    expect(pending_starts("original")).to eq(starts)
    [nil, "original-google-account", "different-google-account"].each do |actual|
      allow(TokenStore).to receive(:load).with(:google).and_return(
        { "scheduling_connection_id" => "reconnected", "google_account_id" => actual }
      )
      expect(pending_starts("reconnected")).to eq(actual == "different-google-account" ? [] : starts)
      expect(pending_starts("original")).to eq(starts)
    end
  end

  it "期限後も未解決の試行を再取得し、解決結果と宛先別の配信状態を一度に保存して保護を解除する" do
    prepare_booking_change
    later = attempted_at + (90 * 86_400)
    store.create(now: later)
    restarted = new_store
    expect(restarted.booking_change_tickets).to contain_exactly(a_hash_including("booking_change" => protected_change))
    allow(TicketStore).to receive(:backend).and_return(restarted)
    expect(TicketStore.pending_for_availability(now: later).map { |ticket| ticket.fetch("token") }).to eq([token])
    done = protected_change.merge("status" => "rescheduled", "protected" => false, "peer_delivery" => "pending",
                                  "owner_delivery" => "pending")
    attrs = { "booking_change" => done, "slot_start" => done.fetch("destination").fetch("starts_at") }
    expect(restarted.update_booking_change!(token, expected: nil, attrs:, now: later)).to be_nil
    expect(restarted.update_booking_change!(token, expected: protected_change, attrs:, now: later)).to include(attrs)
    expect(restarted.update_booking_change!(token, expected: protected_change, attrs:, now: later)).to be_nil
    restarted.create(now: later + 1)
    expect(new_store.booking_change_tickets).to contain_exactly(a_hash_including(attrs))
    expect(TicketStore.pending_for_availability(now: later)).to be_empty
  end

  def pending_starts(connection_id)
    events = PendingSchedulingSlots.events(connection_id: connection_id, now: attempted_at)
    events.map { |event| event.starts_at.iso8601 }
  end
end

RSpec.describe FileTicketStore do
  let(:cipher) { TokenCipher.new("0" * 32) }
  let(:dir) { @dir }
  subject(:store) { new_store }

  around do |example|
    Dir.mktmpdir do |path|
      @dir = path
      example.run
    end
  end

  def new_store = described_class.new(cipher: cipher, dir: dir)

  include_examples "秘書の日程調整のチケット保存"

  it "逆引き範囲に重ならない週の破損ファイルは読まない" do
    now = Time.iso8601("2026-06-20T12:00:00+09:00")
    token = store.create(now: now)
    outside = now - (35 * 86_400)
    File.write(File.join(dir, outside.strftime("tickets-%G-W%V.json")), "壊れた記録")

    allow(TicketStore).to receive(:backend).and_return(store)
    expect(TicketStore.api_id_candidates(now: now).to_h { |ticket, listed| [ticket["token"], listed] })
      .to eq(token => true)
  end

  context "空き確認で週ファイルが読めないとき" do
    let(:oldest_kept) { attempted_at - ((described_class::KEEP_WEEKS - 1) * 7 * 86_400) }
    let(:old_path) { File.join(dir, (oldest_kept - (7 * 86_400)).strftime("tickets-%G-W%V.json")) }

    before do
      create_scheduling
      mark_pending
      allow(TicketStore).to receive(:backend).and_return(store)
    end

    it "保持範囲より古い破損ファイルを空として扱い、保持範囲内の未確認の予約を返す" do
      File.write(old_path, "壊れた記録")

      expect do
        expect(TicketStore.pending_for_availability(now: attempted_at))
          .to contain_exactly(a_hash_including("token" => token))
      end.to output(/読み込み失敗 .*（空として扱います）/).to_stderr
    end

    it "保持範囲より古いファイルが I/O エラーで読めなくても、保持範囲内の未確認の予約を返す" do
      File.write(old_path, cipher.encrypt("{}"))
      allow(File).to receive(:read).and_call_original
      allow(File).to receive(:read).with(old_path).and_raise(IOError)

      expect do
        expect(TicketStore.pending_for_availability(now: attempted_at))
          .to contain_exactly(a_hash_including("token" => token))
      end.to output(/古い週ファイルの読み込み失敗 .*IOError/).to_stderr
    end

    it "保持範囲内の最古の週が破損しているときは、空き確認を中止する" do
      File.write(File.join(dir, oldest_kept.strftime("tickets-%G-W%V.json")), "壊れた記録")

      expect do
        expect { PendingSchedulingSlots.events(connection_id: "test-calendar", now: attempted_at) }
          .to raise_error(PendingSchedulingSlots::Unavailable)
      end.to output(/未確認の予約枠の読み込み失敗: FileTicketStore::UnreadableBucket/).to_stderr
    end
  end

  context "夏時間へ切り替わるタイムゾーン" do
    around do |example|
      zone = ENV.fetch("TZ", nil)
      ENV["TZ"] = "America/New_York"
      example.run
    ensure
      ENV["TZ"] = zone
    end

    it "夏時間の切替を挟んで、直前の週も短縮 ID の逆引きに含める" do
      now = Time.local(2026, 3, 9, 0, 30)
      older = store.create(now: Time.local(2026, 3, 4, 12))
      newest = store.create(now: now)

      allow(TicketStore).to receive(:backend).and_return(store)
      expect(TicketStore.api_id_candidates(now: now).to_h { |ticket, listed| [ticket["token"], listed] })
        .to eq(older => true, newest => true)
    end

    it "夏時間への切替の翌週も未確認の依頼を照会・列挙・更新できる" do
      original = Time.local(2026, 3, 8, 13)
      next_week = Time.local(2026, 3, 9, 0, 30)
      store.create_scheduling!(token, attrs: attrs, now: original)
      store.update_scheduling!(token, from: "scheduling_query", attrs: pending_attrs, now: original)

      restarted = new_store
      expect(restarted.find_scheduling(token, now: next_week)).to include("status" => "scheduling_pending")
      expect(restarted.scheduling_pending(now: next_week).map { |ticket| ticket["token"] }).to eq([token])
      used = { "status" => "used" }
      expect(restarted.update_scheduling!(token, from: "scheduling_pending", attrs: used, now: next_week)).to be(true)
      expect(store.find_scheduling(token, now: next_week)).to include(used)
      expect(store.scheduling_pending(now: next_week)).to be_empty
    end

    it "夏時間へ切り替わった週の直後も、24時間以内の未送信の依頼を列挙する" do
      now = Time.local(2026, 3, 9, 0, 30)
      store.create_scheduling!(token, attrs: attrs, now: Time.local(2026, 3, 8, 10))

      expect(store.scheduling_queries(now: now).map { |ticket| ticket["token"] }).to eq([token])
    end
  end

  it "発行した週のファイルが破損すると、別の週からの照会もエラーにする" do
    create_scheduling
    mark_pending
    path = File.join(dir, "tickets-#{issued_at.strftime('%G-W%V')}.json")
    File.write(path, cipher.encrypt("[]"))

    expect do
      expect { new_store.find_scheduling(token, now: attempted_at) }.to raise_error(described_class::UnreadableBucket)
    end.to output(/読み込み失敗/).to_stderr
  end

  it "古い週の変更・取消記録を更新してディレクトリ同期に失敗したら例外を返す" do
    prepare_booking_change
    later = attempted_at + (90 * 86_400)
    store.create(now: later)
    allow_any_instance_of(File).to receive(:fsync).and_wrap_original do |sync|
      raise Errno::EIO if sync.receiver.path == dir

      sync.call
    end
    attrs = { "booking_change" => protected_change.merge("status" => "rescheduled", "protected" => false) }

    expect do
      expect { store.update_booking_change!(token, expected: protected_change, attrs:, now: later) }
        .to raise_error(described_class::UnwritableBucket, "チケットの保存を確認できません")
    end.to output("[FileTicketStore] 書き込み失敗: Errno::EIO\n").to_stderr
  end

  context "予約前のファイル同期" do
    let(:steps) { [] }
    let(:failed_sync) { nil }

    before do
      create_scheduling
      allow_any_instance_of(File).to receive(:fsync).and_wrap_original do |sync|
        step = sync.receiver.path == dir ? :directory_sync : :file_sync
        raise Errno::EIO, "非公開のテスト用データ" if failed_sync == step

        sync.call.tap { steps << step }
      end
      allow(File).to receive(:rename).and_wrap_original do |rename, source, target|
        rename.call(source, target).tap { steps << :rename }
      end
    end

    def expect_write_error
      expect do
        expect { mark_pending }.to raise_error(described_class::UnwritableBucket, "チケットの保存を確認できません") do |e|
          expect(e.cause).to be_nil
        end
      end.to output("[FileTicketStore] 書き込み失敗: Errno::EIO\n").to_stderr
    end

    it "一時ファイルの同期、名前の変更、親ディレクトリの同期が済んでから成功する" do
      expect(mark_pending).to be(true)
      expect(steps).to eq(%i[file_sync rename directory_sync])
      expect(new_store.find_scheduling(token, now: attempted_at)).to include("status" => "scheduling_pending")
    end

    context "一時ファイルの同期に失敗した場合" do
      let(:failed_sync) { :file_sync }

      it "従来のファイルを置き換えず、エラーを返す" do
        expect_write_error
        expect(steps).to be_empty
        expect(Dir.glob(File.join(dir, "*.tmp"))).to be_empty
        expect(new_store.find_scheduling(token, now: attempted_at)).to include("status" => "scheduling_query")
      end
    end

    context "親ディレクトリの同期に失敗した場合" do
      let(:failed_sync) { :directory_sync }

      it "置き換えた記録を保留のまま残し、成功を返さない" do
        expect_write_error
        expect(steps).to eq(%i[file_sync rename])
        expect(new_store.find_scheduling(token, now: attempted_at)).to include("status" => "scheduling_pending")
        expect(mark_pending).to be(false)
      end
    end
  end
end

RSpec.describe "Firestore の秘書の日程調整のチケット保存", :firestore do
  let(:cipher) { TokenCipher.new("0" * 32) }
  let(:firestore) { Google::Cloud::Firestore.new(project_id: "sukesan-sched-ticket-#{SecureRandom.hex(3)}") }
  let(:doc_id_key) { "test-doc-id-key" }
  let(:ref) { firestore.doc("tickets/#{OpenSSL::HMAC.hexdigest('SHA256', doc_id_key, token)}") }
  subject(:store) { new_store }

  def new_store = FirestoreTicketStore.new(cipher: cipher, firestore: firestore, doc_id_key: doc_id_key)

  include_examples "秘書の日程調整のチケット保存"

  it "日時のメタデータがなく暗号化本文も読めない文書があれば、短縮 ID の逆引きを止める" do
    store.create(now: attempted_at)
    ref.set({ enc: cipher.encrypt("[]") })
    allow(TicketStore).to receive(:backend).and_return(store)

    expect { TicketStore.api_id_candidates(now: attempted_at) }.to raise_error(TicketStatus::UnreadableSchedulingTicket)
  end

  it "本文の発行日時が逆引きの範囲外にある文書は候補から除く" do
    store.create(now: attempted_at - (32 * 86_400))
    current = store.create(now: attempted_at)
    allow(TicketStore).to receive(:backend).and_return(store)

    expect(TicketStore.api_id_candidates(now: attempted_at).to_h { |ticket, listed| [ticket["token"], listed] })
      .to eq(current => true)
  end

  it "暗号化した1ドキュメントを更新し、TTL は最後の状態更新で延長しない" do
    create_scheduling
    expect(ref.get[:purge_at].to_i).to eq((issued_at + 86_400).to_i)
    mark_pending
    snapshot = ref.get
    expires_at = attempted_at + (30 * 86_400)
    expect(snapshot[:purge_at].to_i).to eq(expires_at.to_i)
    expect(snapshot.data.keys).to match_array(%i[created_at_ts enc purge_at status])
    expect(snapshot[:enc]).not_to include("山田", token)

    store.update_scheduling!(token, from: "scheduling_pending", attrs: { "status" => "used" }, now: attempted_at + 600)
    expect(ref.get[:purge_at].to_i).to eq(expires_at.to_i)
  end

  it "保存ドキュメントを読めない場合は照会・更新・取消で例外を返す" do
    ref.set({ enc: cipher.encrypt("[]") })
    expect { store.find_scheduling(token, now: attempted_at) }.to raise_error(TicketStatus::UnreadableSchedulingTicket)
    expect { mark_pending }.to raise_error(TicketStatus::UnreadableSchedulingTicket)
    expect { store.cancel_booking!(token, now: attempted_at) }.to raise_error(TicketStatus::UnreadableSchedulingTicket)
  end

  it "SDK がトランザクションの完了を返さなければ成功とみなさない" do
    create_scheduling
    allow(firestore).to receive(:transaction).and_wrap_original do |transaction, &block|
      transaction.call(&block)
      nil
    end

    expect { mark_pending }.to raise_error(RuntimeError, /completion could not be confirmed/)
    expect(store.find_scheduling(token, now: attempted_at)).to include("status" => "scheduling_pending")
  end
end
