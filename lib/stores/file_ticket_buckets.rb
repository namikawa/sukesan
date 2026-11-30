# frozen_string_literal: true

require "fileutils"
require "json"
require "openssl"
require "tempfile"

# 発行週ごとに暗号化したチケットファイルを読み書きする。
module FileTicketBuckets
  private

  # 発行と秘書の予約処理では、読み込み失敗を不在と区別するため strict を使う。
  def load_bucket(key, strict: false)
    path = File.join(dir, "tickets-#{key}.json")
    return {} unless strict || File.exist?(path)

    data = JSON.parse(@cipher.decrypt(File.read(path)))
    raise ArgumentError, "invalid bucket" unless data.is_a?(Hash)

    data
  rescue Errno::ENOENT
    {}
  rescue JSON::ParserError, OpenSSL::Cipher::CipherError, ArgumentError => e
    # 復号・パースできないデータ（破損・改ざん・鍵不一致）は空として扱う（fail-closed）。
    # 原因調査用に種別とパスだけ残す（内容・例外メッセージは秘密を含み得るため出さない）。
    if strict
      warn "[FileTicketStore] 読み込み失敗 #{path}: #{e.class}（書き込みを中止します）"
      # 元の例外は cause に残さない（JSON::ParserError のメッセージは復号後の内容の一部を含むため）。
      raise FileTicketStore::UnreadableBucket, "チケットの保存ファイルを読み込めないため、書き込みを中止しました", cause: nil
    end
    warn "[FileTicketStore] 読み込み失敗 #{path}: #{e.class}（空として扱います）"
    {}
  end

  def write_bucket(key, data, require_sync:)
    directory = dir
    FileUtils.mkdir_p(directory, mode: 0o700)
    path = File.join(directory, "tickets-#{key}.json")
    Tempfile.create(["tickets-#{key}-", ".tmp"], directory) do |tmp|
      tmp.chmod(0o600)
      tmp.write(@cipher.encrypt(JSON.generate(data)))
      tmp.fsync
      File.rename(tmp.path, path)
    end
    sync_bucket_directory(directory, required: require_sync)
  rescue SystemCallError, IOError => e
    warn "[FileTicketStore] 書き込み失敗: #{e.class}"
    raise FileTicketStore::UnwritableBucket, "チケットの保存を確認できません", cause: nil
  end

  # rename 後は置き換え済みなので、同期だけを再試行する。秘書の記録と予約取消では
  # 同期完了を Google 操作の条件にし、それ以外は従来の rename 成功時の扱いを保つ。
  def sync_bucket_directory(directory, required:)
    retried = false
    begin
      File.open(directory, &:fsync)
    rescue SystemCallError, IOError => e
      unless retried
        retried = true
        retry
      end
      raise if required

      warn "[FileTicketStore] 置き換え済みファイルのディレクトリ同期に失敗: #{e.class}"
    end
  end
end
