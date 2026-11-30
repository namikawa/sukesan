# frozen_string_literal: true

RSpec.describe "日程調整の委任設定" do
  let(:path) { "/settings/scheduling_policy" }
  let(:policy_params) do
    {
      "auto_confirm" => "1", "allow_attendees" => "1", "prefer_morning" => "1",
      "durations" => "45, 30, 45", "leave_terms" => "  特別休暇\nＰ．Ｔ．Ｏ\n"
    }
  end

  def save_policy(overrides = {})
    post path, policy_params.merge(overrides).merge(authenticity_token: csrf_token)
  end

  def stored_policy = SettingsStore.load[SchedulingPolicy::FIELD]

  it "未ログインでは保存できない" do
    save_policy

    expect(last_response.headers["Location"]).to end_with("/admin")
    expect(stored_policy).to be_nil
  end

  context "ログイン済み" do
    before { login_admin! }

    it "CSRF トークンがない送信を拒否する" do
      post path, policy_params

      expect(last_response.status).to eq(403)
      expect(stored_policy).to be_nil
    end

    it "保存済み設定の欠落には照会のみ、昼休憩を守る既定値を使う" do
      get "/settings"

      expect(last_response.body).to include(path, 'name="protect_lunch" value="1" checked')
      expect(last_response.body).not_to match(/name="auto_confirm" value="1"\s+checked/)
    end

    it "6 項目を厳密な型で保存し、他の設定とは独立して更新する" do
      allow(AuditLog).to receive(:record)
      SettingsStore.save("business_start" => "10:00", "scheduling_api_keys" => { "MCP" => "existing" })

      save_policy("business_start" => "11:00")
      expect(last_response.status).to eq(302)
      expect(stored_policy).to eq(
        "auto_confirm" => true, "allow_attendees" => true, "protect_lunch" => false, "prefer_morning" => true,
        "durations" => [30, 45], "leave_terms" => ["特別休暇", "P.T.O"]
      )
      expect(SettingsStore.load).to include(
        "business_start" => "10:00", "scheduling_api_keys" => { "MCP" => "existing" }
      )
      expect(AuditLog).to have_received(:record).with(:settings_update, ip: anything, target: "scheduling_policy")
    end

    it "予定名の追加語を HTML として解釈させない" do
      save_policy("leave_terms" => "</textarea><b>日程</b>")
      follow_redirect!

      expect(last_response.body).to include("&lt;/textarea&gt;&lt;b&gt;日程&lt;/b&gt;")
      expect(last_response.body).not_to include("</textarea><b>日程</b>")
    end

    it "不正なチェック値、分数、語句の型を拒否し、一部だけを上書きしない" do
      SettingsStore.save(SchedulingPolicy::FIELD => { "protect_lunch" => true })

      [
        { "auto_confirm" => ["1"] }, { "allow_attendees" => "true" }, { "durations" => "30, 17" },
        { "durations" => "30.0" }, { "leave_terms" => ["休暇"] }
      ].each do |invalid|
        save_policy(invalid)
        expect(stored_policy).to eq("protect_lunch" => true)
      end
    end

    it "永続鍵がないときはチェックを無効にし、直接の有効化も拒否する" do
      stub_const("SCHEDULING_BOOKING_ENABLED", false)

      save_policy
      follow_redirect!
      expect(last_response.body).to match(/name="auto_confirm" value="1"\s+disabled/)
      expect(last_response.body).to include("再起動後も使える暗号鍵")
      expect(stored_policy).to be_nil
    end
  end
end
