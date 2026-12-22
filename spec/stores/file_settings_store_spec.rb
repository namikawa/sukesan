# frozen_string_literal: true

require "json"
require "tmpdir"
require "stores/file_settings_store"
require_relative "../support/settings_update_examples"

RSpec.describe FileSettingsStore do
  let(:defaults) { { "business_start" => "09:00", "business_end" => "18:00" } }
  let(:path) { File.join(TestEnvironment::ROOT, "adapter-#{SecureRandom.hex(8)}.json") }
  let(:store) { described_class.new(defaults: defaults, path: path) }

  def persisted_revision = [File.binread(path), File.stat(path).mtime]

  include_examples "設定の排他更新"

  it "置き換え後のディレクトリ同期に失敗したら例外を返す" do
    allow_any_instance_of(File).to receive(:fsync).and_wrap_original do |sync|
      raise Errno::EIO if sync.receiver.path == File.dirname(path)

      sync.call
    end

    expect { store.save(business_start: "10:00") }.to raise_error(Errno::EIO)
    expect(store.load).to include("business_start" => "10:00")
  end

  # ロケール未設定（LANG を渡さない launchd / systemd 配下）を再現する。
  # Encoding.default_external= は $VERBOSE 時に警告を出すため抑止し、ensure で必ず元に戻す。
  def with_default_external(encoding)
    prev = Encoding.default_external
    verbose = $VERBOSE
    $VERBOSE = nil
    Encoding.default_external = encoding
    yield
  ensure
    Encoding.default_external = prev
    $VERBOSE = verbose
  end

  it "既定外部エンコーディングが US-ASCII でも日本語を含む設定を読める" do
    Dir.mktmpdir do |dir|
      path = File.join(dir, "settings.json")
      File.write(path, JSON.generate({ "api_keys" => { "社内ツール" => { "digest" => "abc" } } }))
      store = described_class.new(defaults: { "api_keys" => {} }, path: path)

      loaded = with_default_external(Encoding::US_ASCII) { store.load }

      expect(loaded["api_keys"]).to eq("社内ツール" => { "digest" => "abc" })
    end
  end
end
