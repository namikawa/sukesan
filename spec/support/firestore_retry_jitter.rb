# frozen_string_literal: true

module FirestoreRetryJitter
  # 競合したトランザクションの再試行がそろうのを避ける。SDK がクライアント自身の sleep で待つ実装に依存する。
  # 詳細は docs/BACKLOG.md の CQ-06 を参照。
  def add_firestore_retry_jitter(firestore)
    allow(firestore).to receive(:sleep) { |seconds| Kernel.sleep(rand * seconds) }
  end
end
