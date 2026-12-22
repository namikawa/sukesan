# frozen_string_literal: true

require "tempfile"

# 置き換え前にファイルを fsync し、置き換え・削除後は格納先を同期する。
# macOS では装置への書き込み完了を待つため、ディレクトリに F_FULLFSYNC を使う。
module DurableFile
  F_FULLFSYNC = 51 # Darwin の <sys/fcntl.h> の値。Ruby の Fcntl には定数が無い。
  private_constant :F_FULLFSYNC

  class << self
    def replace(path, content, require_sync: true)
      directory = File.dirname(path)
      Tempfile.create(["sukesan-", ".tmp"], directory, binmode: true) do |file|
        file.chmod(0o600)
        file.write(content)
        file.fsync
        File.rename(file.path, path)
      end
      sync_directory(directory, require_sync:)
    end

    def delete(path)
      begin
        File.unlink(path)
      rescue Errno::ENOENT
        # 前回は削除だけが済み、同期に失敗していることがある。
      end
      sync_directory(File.dirname(path))
    end

    private

    def sync_directory(directory, require_sync: true)
      File.open(directory) { |file| darwin? ? sync_darwin_directory(file) : file.fsync }
    rescue SystemCallError, IOError => e
      raise if require_sync

      warn "[DurableFile] ディレクトリ同期に失敗: #{e.class}"
    end

    def darwin? = RUBY_PLATFORM.include?("darwin")

    def sync_darwin_directory(file)
      full_fsync(file)
    rescue Errno::ENOTSUP, Errno::EOPNOTSUPP => e
      warn "[DurableFile] F_FULLFSYNC を利用できないため fsync に切り替えます: #{e.class}"
      file.fsync
    end

    def full_fsync(file) = file.fcntl(F_FULLFSYNC, 0)
  end
end
