# frozen_string_literal: true

RSpec.describe FileTokenStore do
  it "置き換え後のディレクトリ同期に失敗しても警告だけを出し、新しい連携情報を読み込める" do
    Dir.mktmpdir("sukesan-file-token-") do |directory|
      stub_const("FileTokenStore::PATHS", { google: File.join(directory, "token.json") })
      store = described_class.new(cipher: TokenCipher.new("0" * 32))
      store.save("access_token" => "old-token")
      allow_any_instance_of(File).to receive(:fsync).and_wrap_original do |sync|
        raise Errno::EIO, "非公開の内容" if sync.receiver.path == directory

        sync.call
      end

      expect { store.save("access_token" => "new-token") }
        .to output("[DurableFile] ディレクトリ同期に失敗: Errno::EIO\n").to_stderr
      expect(store.load).to eq("access_token" => "new-token")
    end
  end
end
