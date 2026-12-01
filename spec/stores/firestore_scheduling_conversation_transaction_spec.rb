# frozen_string_literal: true

require "stores/firestore_scheduling_conversation_store"
require_relative "../support/firestore_sdk_transaction_context"

RSpec.describe FirestoreSchedulingConversationStore do
  include_context "Firestore SDKのオフライントランザクション"

  let(:store) { described_class.new(firestore: firestore) }
  let(:initial_settings) { { enc: "initial" } }
  let(:document) { "a" * 64 }

  it "初回の更新を保存し結果を返す" do
    expect(store.update(document) { |blob| ["#{blob}-updated", :changed] }).to eq(:changed)
    expect(store.read(document)).to eq("initial-updated")
  end

  context "競合後の再試行に成功する場合" do
    let(:retry_failure) { :retry_success }
    let(:retry_settings) { { enc: "concurrent" } }

    it "最新の内容から更新を組み立て、終わった試行の結果を返す" do
      result = store.update(document) { |blob| ["#{blob}-updated", blob] }

      expect(result).to eq("concurrent")
      expect(store.read(document)).to eq("concurrent-updated")
      expect(successful_commits).to eq(["offline-tx-2"])
    end
  end

  context "競合後の再試行の完了を確認できない場合" do
    let(:retry_failure) { :invalid_commit }

    it "完了した業務結果として返さない" do
      expect { store.update(document) { ["updated", :changed] } }.to raise_error(RuntimeError, /could not be confirmed/)
      expect(store.read(document)).to eq("initial")
      expect(successful_commits).to be_empty
    end
  end
end
