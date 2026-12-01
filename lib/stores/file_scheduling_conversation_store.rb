# frozen_string_literal: true

require "tempfile"
require_relative "../cross_process_lock"

class FileSchedulingConversationStore
  DEFAULT_TICKETS_DIR = File.expand_path("../../data/tickets", __dir__)

  def initialize
    @directory = File.expand_path(ENV.fetch("SCHEDULING_CONVERSATIONS_DIR") do
      File.join(File.dirname(ENV.fetch("TICKETS_DIR", DEFAULT_TICKETS_DIR)), "scheduling_conversations")
    end)
    @lock = CrossProcessLock.new(File.join(@directory, ".lock"))
  end

  def read(key)
    File.binread(path(key))
  rescue Errno::ENOENT
    nil
  end

  def update(key)
    @lock.synchronize do
      replacement, result = yield read(key)
      write(key, replacement) unless replacement.nil?
      result
    end
  end

  private

  def path(key) = File.join(@directory, "#{key}.enc")

  def write(key, blob)
    directory = File.lstat(@directory)
    unless directory.directory? && directory.mode & 0o777 == 0o700
      raise IOError, "scheduling conversation directory must have mode 0700"
    end

    Tempfile.create(["conversation-", ".tmp"], @directory) do |tmp|
      tmp.chmod(0o600)
      tmp.write(blob)
      tmp.fsync
      File.rename(tmp.path, path(key))
    end
    File.open(@directory, &:fsync)
  end
end
