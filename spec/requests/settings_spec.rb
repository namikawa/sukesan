# frozen_string_literal: true

RSpec.describe "設定保存" do
  before { login_admin! }

  def fail_storage_directory_sync
    allow_any_instance_of(File).to receive(:fsync).and_wrap_original do |sync|
      raise Errno::EIO if sync.receiver.path == TestEnvironment::ROOT

      sync.call
    end
  end

  it "委任設定が発行済みの専用キーにも適用されることを表示する" do
    get "/settings"

    expect(last_response.body).to include("委任設定は、発行済みの日程調整専用キーすべてに適用されます。")
  end

  describe "POST /settings（営業時間・昼休憩）" do
    let(:valid) do
      {
        business_start: "09:00", business_end: "18:00", business_days: ["1"],
        lunch_start: "11:00", lunch_end: "14:00", lunch_minutes: "60"
      }
    end

    it "正しい入力は保存する" do
      allow(SettingsStore).to receive(:save)
      post "/settings", valid.merge(authenticity_token: csrf_token)
      expect(SettingsStore).to have_received(:save)
    end

    it "開始 >= 終了は保存しない" do
      allow(SettingsStore).to receive(:save)
      post "/settings", valid.merge(authenticity_token: csrf_token, business_start: "18:00", business_end: "09:00")
      expect(SettingsStore).not_to have_received(:save)
    end
  end

  context "設定ファイルの置き換え後にディレクトリを同期できない場合" do
    around do |example|
      original_raise_errors = app.raise_errors
      app.set :raise_errors, false
      example.run
    ensure
      app.set :raise_errors, original_raise_errors
    end

    before do
      allow(AuditLog).to receive(:record)
      fail_storage_directory_sync
    end

    it "設定の保存は500を返し、成功を表示・記録しない" do
      post "/settings", authenticity_token: csrf_token, business_start: "10:00", business_end: "18:00",
                        business_days: ["1"], lunch_start: "11:00", lunch_end: "14:00", lunch_minutes: "60"

      expect(last_response.status).to eq(500)
      expect(last_response.body).to include("エラーが発生しました")
      expect(AuditLog).not_to have_received(:record).with(:settings_update, anything)
      get "/settings"
      expect(last_response.body).not_to include("設定を保存しました。")
    end

    { "api_keys" => :new_api_key, "scheduling_api_keys" => :new_scheduling_api_key }.each do |field, session_key|
      it "#{field} の発行は500を返し、成功の記録や生キーの格納・表示を行わない" do
        post "/settings/#{field}", authenticity_token: csrf_token, label: "new-system"

        expect(last_response.status).to eq(500)
        expect(last_response.body).to include("エラーが発生しました")
        expect(last_response.body).not_to match(/id="new-(?:scheduling-)?api-key"/)
        session = last_request.env.fetch("rack.session")
        expect(session[session_key]).to be_nil
        expect(session[:flash]).to be_nil
        expect(AuditLog).not_to have_received(:record).with(:api_key_issued, anything)
        expect(SettingsStore.load.fetch(field)).to have_key("new-system")

        get "/settings"
        expect(last_response.body).not_to match(/id="new-(?:scheduling-)?api-key"|API キーを発行しました/)
      end
    end
  end

  describe "POST /settings/google/disconnect" do
    it "revoke がタイムアウトしてもローカル削除を完了する" do
      allow(TokenStore).to receive(:load)
        .and_return({ "access_token" => "at", "refresh_token" => "rt", "expires_at" => 4_102_444_800 })
      allow(TokenStore).to receive(:clear)
      stub_request(:post, "https://oauth2.googleapis.com/revoke").to_timeout

      post "/settings/google/disconnect", authenticity_token: csrf_token
      expect(last_response.status).to eq(302)
      expect(TokenStore).to have_received(:clear)
      expect(a_request(:post, "https://oauth2.googleapis.com/revoke")).to have_been_made
    end

    it "連携情報がすでになくても解除を完了する" do
      post "/settings/google/disconnect", authenticity_token: csrf_token
      follow_redirect!

      expect(last_response.body).to include("Google 連携を解除しました。")
    end

    it "連携情報を削除できないときは設定画面に警告を返して解除成功を記録しない" do
      TokenStore.save("access_token" => "test-token", "expires_at" => 4_102_444_800)
      stub_request(:post, "https://oauth2.googleapis.com/revoke").to_timeout
      allow(File).to receive(:unlink).and_call_original
      allow(File).to receive(:unlink).with(TestEnvironment::TOKEN_PATHS.fetch(:google)).and_raise(Errno::EACCES)
      allow(AuditLog).to receive(:record)

      post "/settings/google/disconnect", authenticity_token: csrf_token
      follow_redirect!

      expect(last_response.body).to include("Google 連携情報を削除できませんでした。")
      expect(last_response.body).not_to include("Google 連携を解除しました。")
      expect(AuditLog).not_to have_received(:record).with(:oauth_disconnect, ip: anything, target: "google")
      expect(TokenStore.load).to include("access_token" => "test-token")
    end

    { "ある" => true, "ない" => false }.each do |state, present|
      it "連携情報が#{state}場合にディレクトリ同期に失敗すると警告を返し、解除成功を記録しない" do
        if present
          TokenStore.save("access_token" => "test-token", "expires_at" => 4_102_444_800)
          stub_request(:post, "https://oauth2.googleapis.com/revoke").to_return(status: 200)
        end
        fail_storage_directory_sync
        allow(AuditLog).to receive(:record)

        expect { post "/settings/google/disconnect", authenticity_token: csrf_token }
          .to output("[oauth] Google 連携情報の削除失敗: Errno::EIO\n").to_stderr
        follow_redirect!

        expect(last_response.body).to include("Google 連携情報を削除できませんでした。")
        expect(last_response.body).not_to include("Google 連携を解除しました。")
        expect(AuditLog).not_to have_received(:record).with(:oauth_disconnect, ip: anything, target: "google")
        expect(File).not_to exist(TestEnvironment::TOKEN_PATHS.fetch(:google))
      end
    end
  end
end
