# frozen_string_literal: true

RSpec.describe DurableFile do
  let(:path) { File.join(@directory, "stored.json") }
  let(:darwin) { false }

  around do |example|
    Dir.mktmpdir("sukesan-durable-file-") do |directory|
      @directory = directory
      example.run
    end
  end

  before do
    allow(described_class).to receive(:darwin?).and_return(darwin)
    allow(TestEnvironment::FastDirectorySync).to receive(:enabled?).and_return(false)
  end

  let(:recorded_replace_steps) do
    steps = []
    allow_any_instance_of(File).to receive(:fsync).and_wrap_original do |sync|
      sync.call.tap do
        file = sync.receiver
        stat = file.stat
        steps << if stat.directory?
                   [:directory_fsync, file.path]
                 else
                   [:file_fsync, file.path, File.binread(file.path), stat.mode & 0o777]
                 end
      end
    end
    allow(File).to receive(:rename).and_wrap_original do |rename, source, target|
      steps << [:rename, source, target]
      rename.call(source, target)
    end
    allow_any_instance_of(File).to receive(:fcntl).with(51, 0).and_wrap_original do |fcntl, command, arg|
      steps << [:fcntl, fcntl.receiver.path, command, arg]
      0
    end
    steps
  end

  describe ".replace" do
    it "一時ファイルとディレクトリを順に同期し、0600 で内容を置き換える" do
      File.write(path, "元の内容")
      steps = recorded_replace_steps

      described_class.replace(path, "新しい内容")

      tmp = steps.first.fetch(1)
      expect(File.dirname(tmp)).to eq(@directory)
      expect(steps).to eq([[:file_fsync, tmp, "新しい内容".b, 0o600], [:rename, tmp, path], [:directory_fsync, @directory]])
      expect(File.read(path, encoding: "UTF-8")).to eq("新しい内容")
      expect(File.stat(path).mode & 0o777).to eq(0o600)
      expect(Dir.children(@directory)).to eq([File.basename(path)])
    end

    it "一時ファイルを同期できなければ例外を返し、元のファイルを保って一時ファイルを片付ける" do
      File.write(path, "before")
      expect_any_instance_of(File).to receive(:fsync).once.and_raise(Errno::EIO)
      expect(File).not_to receive(:rename)

      expect { described_class.replace(path, "after", require_sync: false) }.to raise_error(Errno::EIO)
      expect(File.read(path)).to eq("before")
      expect(Dir.children(@directory)).to eq([File.basename(path)])
    end

    context "macOS" do
      let(:darwin) { true }

      it "一時ファイルを fsync して置き換えた後、ディレクトリにだけ F_FULLFSYNC を掛ける" do
        steps = recorded_replace_steps

        described_class.replace(path, "after")

        tmp = steps.first.fetch(1)
        expect(steps).to eq([[:file_fsync, tmp, "after".b, 0o600], [:rename, tmp, path], [:fcntl, @directory, 51, 0]])
      end

      %i[ENOTSUP EOPNOTSUPP].each do |unsupported|
        it "#{unsupported} なら警告してディレクトリに fsync を掛ける" do
          error = Errno.const_get(unsupported)
          steps = []
          allow_any_instance_of(File).to receive(:fsync).and_wrap_original do |sync|
            steps << sync.receiver.path if sync.receiver.stat.directory?
            sync.call
          end
          expect_any_instance_of(File).to receive(:fcntl).with(51, 0).once.and_raise(error, "非公開の内容")

          expect { described_class.replace(path, "after") }
            .to output("[DurableFile] F_FULLFSYNC を利用できないため fsync に切り替えます: #{error}\n").to_stderr
          expect(steps).to eq([@directory])
        end
      end

      it "F_FULLFSYNC から切り替えた fsync の失敗を伝え、同期をやり直さない" do
        error = Errno::EIO.new("非公開の内容")
        attempts = []
        expect_any_instance_of(File).to receive(:fcntl).with(51, 0).once.and_raise(Errno::ENOTSUP)
        allow_any_instance_of(File).to receive(:fsync).and_wrap_original do |sync|
          if sync.receiver.path == @directory
            attempts << sync.receiver.path
            raise error
          end
          sync.call
        end

        expect do
          expect { described_class.replace(path, "after") }.to raise_error(Errno::EIO) do |raised|
            expect(raised).to equal(error)
          end
        end.to output(/F_FULLFSYNC を利用できないため fsync に切り替えます/).to_stderr
        expect(attempts).to eq([@directory])
      end

      [Errno::EINVAL, Errno::EIO, Errno::ENOSPC, Errno::EACCES].each do |error|
        it "#{error} ならディレクトリに fsync を掛けず例外を返す" do
          expect_any_instance_of(File).to receive(:fcntl).with(51, 0).once.and_raise(error)
          expect_any_instance_of(File).to receive(:fsync).once.and_wrap_original do |sync|
            expect(sync.receiver.stat).to be_file
            sync.call
          end

          expect { described_class.replace(path, "after") }.to raise_error(error)
          expect(File.read(path)).to eq("after")
        end
      end
    end

    context "置き換え後の同期に失敗した場合" do
      let(:error) { IOError.new("非公開の内容") }
      let(:attempts) { [] }

      before do
        allow_any_instance_of(File).to receive(:fsync).and_wrap_original do |sync|
          if sync.receiver.path == @directory
            attempts << sync.receiver.path
            raise error
          end
          sync.call
        end
      end

      it "同期をやり直さず元の例外を返す" do
        expect { described_class.replace(path, "after") }.to raise_error(IOError) do |raised|
          expect(raised).to equal(error)
        end
        expect(attempts).to eq([@directory])
        expect(File.read(path)).to eq("after")
      end

      it "同期をやり直さず例外のクラス名だけを警告して続ける" do
        expect { described_class.replace(path, "after", require_sync: false) }
          .to output("[DurableFile] ディレクトリ同期に失敗: IOError\n").to_stderr
        expect(attempts).to eq([@directory])
        expect(File.read(path)).to eq("after")
      end
    end
  end

  describe ".delete" do
    { "ある" => true, "ない" => false }.each do |state, present|
      it "ファイルが#{state}場合に削除先のディレクトリを同期する" do
        File.write(path, "before") if present
        expect_any_instance_of(File).to receive(:fsync).once.and_wrap_original do |sync|
          expect(sync.receiver.path).to eq(@directory)
          expect(File).not_to exist(path)
          sync.call
        end

        described_class.delete(path)
      end
    end

    context "macOS" do
      let(:darwin) { true }

      { "ある" => true, "ない" => false }.each do |state, present|
        it "ファイルが#{state}場合に削除先のディレクトリに F_FULLFSYNC を掛ける" do
          File.write(path, "before") if present
          expect_any_instance_of(File).to receive(:fcntl).with(51, 0).once.and_wrap_original do |fcntl, *_args|
            expect(fcntl.receiver.path).to eq(@directory)
            expect(File).not_to exist(path)
            0
          end

          described_class.delete(path)
        end
      end
    end

    it "格納先のディレクトリが無ければ元の例外を返す" do
      expect { described_class.delete(File.join(@directory, "missing", "stored.json")) }.to raise_error(Errno::ENOENT)
    end

    it "削除後の同期に失敗したら元の例外を返す" do
      File.write(path, "before")
      expect_any_instance_of(File).to receive(:fsync).once.and_raise(Errno::EIO)

      expect { described_class.delete(path) }.to raise_error(Errno::EIO)
      expect(File).not_to exist(path)
    end
  end
end
