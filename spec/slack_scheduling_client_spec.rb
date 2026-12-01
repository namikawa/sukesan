# frozen_string_literal: true

require "tempfile"
require "tmpdir"
require "slack_scheduling_client"

RSpec.describe SlackSchedulingClient do
  let(:token) { "xoxb-test-token" }
  let(:client) { described_class.new(env: { "SUKESAN_SLACK_BOT_TOKEN_FILE" => @token_path }) }
  let(:channel) { "D123ABC" }
  let(:thread_ts) { "1760000000.000001" }
  let(:reply_ts) { "1760000000.000002" }
  let(:block_id) { "sukesan-slack-request-01234" }

  around do |example|
    Tempfile.create("sukesan-slack-test", "/tmp") do |file|
      file.write("#{token}\n")
      file.flush
      @token_path = file.path
      example.run
    end
  end

  def endpoint(method) = "https://slack.com/api/#{method}"

  def json_response(**data) = { status: 200, body: { ok: true }.merge(data).to_json }

  describe "トークンファイル" do
    it "絶対パスの指定を求める" do
      expect { described_class.new(env: {}) }.to raise_error(described_class::ConfigurationError)
      expect do
        described_class.new(env: { "SUKESAN_SLACK_BOT_TOKEN_FILE" => "token.txt" })
      end.to raise_error(described_class::ConfigurationError)
    end

    it "リポジトリ内を指すシンボリックリンクは開かない" do
      Dir.mktmpdir("sukesan-slack-test", "/tmp") do |dir|
        linked = File.join(dir, "linked-token")
        File.symlink(File.expand_path(__FILE__), linked)
        expect do
          described_class.new(env: { "SUKESAN_SLACK_BOT_TOKEN_FILE" => linked })
        end.to raise_error(described_class::ConfigurationError, /リポジトリ外/)
      end
    end

    it "所有者以外も読めるファイルを拒否する" do
      File.chmod(0o640, @token_path)
      expect { client }.to raise_error(described_class::ConfigurationError, /権限を 600/)
    end

    it "別の種類のトークンや複数行のファイルを拒否する" do
      File.write(@token_path, "xoxp-test-token\n")
      expect { client }.to raise_error(described_class::ConfigurationError, /bot token/)
      File.write(@token_path, "#{token}\n#{token}\n")
      expect { client }.to raise_error(described_class::ConfigurationError, /bot token/)
    end
  end

  describe "#auth_test" do
    it "Bearer ヘッダーで認証し、ID を返す" do
      stub = stub_request(:post, endpoint("auth.test"))
             .with(headers: { "Authorization" => "Bearer #{token}" }, body: "{}")
             .to_return(json_response(team_id: "T123ABC", user_id: "W123ABC", bot_id: "B123ABC", user: "tester"))
      expect(client.auth_test).to eq("team_id" => "T123ABC", "user_id" => "W123ABC", "bot_id" => "B123ABC")
      expect(stub).to have_been_requested.once
      expect(client.inspect).not_to include(token)
    end

    it "応答の ID が不正な型なら RequestError にする" do
      stub_request(:post, endpoint("auth.test")).to_return(json_response(team_id: 123, user_id: "U123ABC"))
      expect { client.auth_test }.to raise_error(described_class::RequestError)
    end

    it "Slack のエラー本文を例外に含めない" do
      stub_request(:post, endpoint("auth.test")).to_return(json_response(ok: false, error: token))
      expect { client.auth_test }.to raise_error(described_class::RequestError) do |error|
        expect(error.message).not_to include(token)
        expect(error.cause).to be_nil
      end
    end

    it "認証の失敗を固定のエラーと許可されたコードで返す" do
      stub_request(:post, endpoint("auth.test"))
        .to_return(json_response(ok: false, error: "invalid_auth", warning: token))
      expect { client.auth_test }.to raise_error(described_class::AccessDenied) do |error|
        expect(error.code).to eq("invalid_auth")
        expect(error.message).not_to include(token)
        expect(error.cause).to be_nil
      end
    end
  end

  describe "#open_dm" do
    it "相手の ID を 1 件だけ送り、取得した DM の ID を返す" do
      stub = stub_request(:post, endpoint("conversations.open"))
             .with(body: { users: "U123ABC" }.to_json).to_return(json_response(channel: { id: channel }))
      expect(client.open_dm(peer: "U123ABC")).to eq(channel)
      expect(stub).to have_been_requested.once
    end

    it "DM 以外の ID を拒否する" do
      stub_request(:post, endpoint("conversations.open")).to_return(json_response(channel: { id: "C123ABC" }))
      expect { client.open_dm(peer: "U123ABC") }.to raise_error(described_class::RequestError)
    end

    it "相手に複数の ID や ID 以外を受け付けない" do
      expect { client.open_dm(peer: "U123ABC,U234DEF") }.to raise_error(described_class::RequestError)
      expect { client.open_dm(peer: ["U123ABC"]) }.to raise_error(described_class::RequestError)
      expect(a_request(:post, endpoint("conversations.open"))).not_to have_been_made
    end
  end

  describe "#post_message" do
    it "指定したスレッドに本文を送り、照合した ts を返す" do
      escaped = "候補 &amp; &lt;!channel&gt;"
      payload = {
        channel:, text: escaped, thread_ts:, mrkdwn: false, unfurl_links: false, unfurl_media: false,
        blocks: [{ type: "section", block_id:, text: { type: "plain_text", text: escaped } }]
      }
      response = json_response(channel:, ts: reply_ts, message: { ts: reply_ts, thread_ts: })
      stub = stub_request(:post, endpoint("chat.postMessage")).with(body: payload.to_json).to_return(response)
      expect(client.post_message(channel:, text: "候補 & <!channel>", thread_ts:, block_id:)).to eq(reply_ts)
      expect(stub).to have_been_requested.once
    end

    it "初回投稿で thread_ts と blocks を省く" do
      payload = { channel:, text: "候補", mrkdwn: false, unfurl_links: false, unfurl_media: false }
      response = json_response(channel:, ts: thread_ts, message: { ts: thread_ts })
      stub = stub_request(:post, endpoint("chat.postMessage")).with(body: payload.to_json).to_return(response)
      expect(client.post_message(channel:, text: "候補")).to eq(thread_ts)
      expect(stub).to have_been_requested.once
    end

    it "送信先、メッセージ時刻、スレッドの不一致に成功を返さない" do
      stub_request(:post, endpoint("chat.postMessage"))
        .to_return(json_response(channel: "D999", ts: reply_ts, message: { ts: reply_ts, thread_ts: }),
                   json_response(channel:, ts: reply_ts, message: { ts: thread_ts, thread_ts: }),
                   json_response(channel:, ts: { "ts" => reply_ts }, message: { ts: reply_ts, thread_ts: }),
                   json_response(channel:, ts: reply_ts, message: { ts: reply_ts, thread_ts: "1760000000.000010" }))
      4.times do
        expect { client.post_message(channel:, text: "候補", thread_ts:) }.to raise_error(described_class::RequestError)
      end
    end

    it "エスケープ後に Slack のブロック上限を超える本文と不正な ID を送信前に拒否する" do
      expect { client.post_message(channel:, text: "&" * 601, block_id:) }.to raise_error(described_class::RequestError)
      expect do
        client.post_message(channel:, text: "候補", block_id: "a" * 256)
      end.to raise_error(described_class::RequestError)
      expect(a_request(:post, endpoint("chat.postMessage"))).not_to have_been_made
    end

    it "リダイレクトに従わず、元のリクエストも再送しない" do
      destination = "https://example.net/api/chat.postMessage"
      stub = stub_request(:post, endpoint("chat.postMessage"))
             .to_return(status: 307, headers: { "Location" => destination })
      expect { client.post_message(channel:, text: "候補") }.to raise_error(described_class::RequestError)
      expect(stub).to have_been_requested.once
      expect(a_request(:any, destination)).not_to have_been_made
    end

    it "タイムアウトで再送せず、通信エラーの詳細を例外に含めない" do
      stub = stub_request(:post, endpoint("chat.postMessage")).to_raise(Net::ReadTimeout.new(token))
      expect { client.post_message(channel:, text: "候補") }.to raise_error(described_class::RequestError) do |error|
        expect(error.message).not_to include(token)
        expect(error.cause).to be_nil
      end
      expect(stub).to have_been_requested.once
    end

    it "429 の Retry-After を秒として返す" do
      stub = stub_request(:post, endpoint("chat.postMessage"))
             .to_return(status: 429, headers: { "Retry-After" => "30" })
      expect { client.post_message(channel:, text: "候補") }.to raise_error(described_class::RateLimited) do |error|
        expect(error.retry_after).to eq(30)
      end
      expect(stub).to have_been_requested.once
    end

    it "権限拒否と成否不明な応答を型で分ける" do
      stub_request(:post, endpoint("chat.postMessage"))
        .to_return(json_response(ok: false, error: "missing_scope", needed: token),
                   json_response(ok: false, error: "internal_error"),
                   { status: 500, body: '{"ok":false,"error":"missing_scope"}' })

      expect { client.post_message(channel:, text: "候補") }.to raise_error(described_class::AccessDenied) do |error|
        expect(error.code).to eq("missing_scope")
        expect(error.message).not_to include(token)
      end
      2.times do
        expect { client.post_message(channel:, text: "候補") }.to raise_error(described_class::RequestError) do |error|
          expect(error.class).to eq(described_class::RequestError)
        end
      end
    end
  end

  describe "スレッドと DM の読み取り" do
    let(:message) do
      { "type" => "message", "ts" => reply_ts, "thread_ts" => thread_ts, "user" => "U123ABC",
        "text" => "この候補でお願いします", "blocks" => [{ "type" => "section", "block_id" => block_id }] }
    end

    it "最古時刻を固定し、空のページを越えて残りの返信も取得する" do
      args = { channel:, ts: thread_ts, oldest: thread_ts, limit: 15 }
      first = stub_request(:get, endpoint("conversations.replies"))
              .with(query: args).to_return(json_response(messages: [], response_metadata: { next_cursor: "next+=" }))
      second = stub_request(:get, endpoint("conversations.replies"))
               .with(query: args.merge(cursor: "next+="))
               .to_return(json_response(messages: [message], response_metadata: { next_cursor: "" }))
      expect(client.all_replies(channel:, thread_ts:, oldest: thread_ts)).to eq([message])
      expect(first).to have_been_requested.once
      expect(second).to have_been_requested.once
    end

    it "返信の日時を最古・最新に指定して、同じ時刻の返信を読む" do
      args = { channel:, ts: thread_ts, oldest: reply_ts, latest: reply_ts, limit: 15, inclusive: true }
      stub = stub_request(:get, endpoint("conversations.replies"))
             .with(query: args)
             .to_return(json_response(messages: [message]))

      expect(client.replies(channel:, thread_ts:, oldest: reply_ts, latest: reply_ts, inclusive: true)).to eq(
        "messages" => [message], "next_cursor" => nil
      )
      expect(stub).to have_been_requested.once
    end

    it "初回投稿の突合に使う DM 履歴でもブロックと投稿者を取得する" do
      root = message.merge("ts" => thread_ts).except("thread_ts")
      history = stub_request(:get, endpoint("conversations.history")).with(query: { channel:, limit: 15 })
                                                                     .to_return(json_response(messages: [root]))
      expect(client.all_history(channel:)).to eq([root])
      expect(history).to have_been_requested.once
    end

    it "別のスレッドの返信や不正な型のメッセージ時刻を拒否する" do
      stub_request(:get, endpoint("conversations.replies"))
        .with(query: { channel:, ts: thread_ts, limit: 15 })
        .to_return(json_response(messages: [message.merge("thread_ts" => reply_ts)]),
                   json_response(messages: [message.merge("ts" => 1)]))
      2.times { expect { client.replies(channel:, thread_ts:) }.to raise_error(described_class::RequestError) }
    end

    it "続きがあるのにカーソルが欠落または不正なら部分結果を返さない" do
      stub_request(:get, endpoint("conversations.history"))
        .with(query: { channel:, limit: 15 })
        .to_return(json_response(messages: [], has_more: true),
                   json_response(messages: [], response_metadata: { next_cursor: 1 }))
      2.times { expect { client.all_history(channel:) }.to raise_error(described_class::RequestError) }
    end

    it "カーソルが巡回する場合は部分結果を返さない" do
      response = json_response(messages: [], response_metadata: { next_cursor: "next" })
      stub_request(:get, endpoint("conversations.history")).with(query: { channel:, limit: 15 }).to_return(response)
      stub_request(:get, endpoint("conversations.history"))
        .with(query: { channel:, limit: 15, cursor: "next" }).to_return(response)
      expect { client.all_history(channel:) }.to raise_error(described_class::RequestError)
    end

    it "保存済みの取得位置が無効な場合は取得位置の値を含めずに知らせる" do
      stub_request(:get, endpoint("conversations.history"))
        .with(query: { channel:, limit: 15, cursor: "previous" })
        .to_return(json_response(ok: false, error: "invalid_cursor", detail: "previous"))

      expect { client.history(channel:, cursor: "previous") }.to raise_error(described_class::InvalidCursor) do |error|
        expect(error.message).not_to include("previous")
      end
    end
  end
end
