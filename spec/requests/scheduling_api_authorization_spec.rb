# frozen_string_literal: true

RSpec.describe "日程調整 API の認証と権限" do
  let(:path) { "/api/v1/scheduling/availability" }
  let(:scheduling_key) { "s" * 64 }
  let(:second_scheduling_key) { "t" * 64 }
  let(:read_key) { "r" * 64 }
  let(:write_key) { "w" * 64 }
  let(:settings) do
    {
      "api_keys" => {
        "shared-label" => { "digest" => Digest::SHA256.hexdigest(read_key) },
        "writer" => { "digest" => Digest::SHA256.hexdigest(write_key), "scope" => "write" }
      },
      "scheduling_api_keys" => {
        "shared-label" => { "digest" => Digest::SHA256.hexdigest(scheduling_key), "id" => "first-issuance" },
        "other-client" => { "digest" => Digest::SHA256.hexdigest(second_scheduling_key), "id" => "second-issuance" }
      }
    }
  end

  before { allow(SettingsStore).to receive(:load).and_return(SettingsStore::DEFAULT.merge(settings)) }

  def auth(key) = { "HTTP_AUTHORIZATION" => "Bearer #{key}" }
  def error_code = JSON.parse(last_response.body).dig("error", "code")

  it "従来の参照・書き込みキーを日程調整 API で拒否する" do
    [read_key, write_key].each do |key|
      get path, {}, auth(key)
      expect(last_response.status).to eq(401)
      expect(error_code).to eq("unauthorized")

      post path, "{}", auth(key).merge("CONTENT_TYPE" => "application/json")
      expect(last_response.status).to eq(401)
      expect(error_code).to eq("unauthorized")
    end
  end

  it "日程調整パスの一部を URL エンコードしても従来キーを拒否する" do
    get "/api/v1/%73cheduling/availability", {}, auth(write_key)
    expect(last_response.status).to eq(401)

    get "/api/v1/%73cheduling/availability", {}, auth(scheduling_key)
    expect(last_response.status).to eq(400)
    expect(error_code).to eq("invalid_params")
  end

  it "共通のキャッシュ制御が適用されない API 接頭辞では日程調整を提供しない" do
    get "/%61pi/v1/scheduling/availability", {}, auth(scheduling_key)
    expect(last_response.status).to eq(404)
  end

  it "専用キーを従来 API の参照・書き込みで拒否する" do
    get "/api/v1/tickets", {}, auth(scheduling_key)
    expect(last_response.status).to eq(401)

    post "/api/v1/tickets", {}, auth(scheduling_key)
    expect(last_response.status).to eq(401)
    expect(TicketStore.all).to be_empty
  end

  it "専用キーだけで照会を認証し、従来 API は 404 のままにする" do
    settings.delete("api_keys")
    allow(SettingsStore).to receive(:load).and_return(SettingsStore::DEFAULT.merge(settings))

    get path, {}, auth(scheduling_key)
    expect(last_response.status).to eq(400)
    expect(error_code).to eq("invalid_params")
    expect(last_response.headers["Cache-Control"]).to eq("no-store")

    get "/api/v1/tickets", {}, auth(scheduling_key)
    expect(last_response.status).to eq(404)
    expect(error_code).to eq("not_found")
  end

  it "従来キーだけの設定では日程調整 API を 404 にする" do
    settings.delete("scheduling_api_keys")
    allow(SettingsStore).to receive(:load).and_return(SettingsStore::DEFAULT.merge(settings))

    get path, {}, auth(write_key)
    expect(last_response.status).to eq(404)
    expect(error_code).to eq("not_found")
  end

  it "検索パスに PUT する権限は専用キーにもない" do
    put path, {}, auth(scheduling_key)
    expect(last_response.status).to eq(403)
    expect(error_code).to eq("insufficient_scope")
  end

  it "管理者セッションやクエリパラメータで認証できない" do
    login_admin!

    get path, { api_key: scheduling_key }
    expect(last_response.status).to eq(401)
    expect(error_code).to eq("unauthorized")

    post "#{path}?api_key=#{scheduling_key}", "{}", "CONTENT_TYPE" => "application/json"
    expect(last_response.status).to eq(401)
    expect(error_code).to eq("unauthorized")
  end

  it "転送ヘッダにかかわらず接続元をループバックに限定する" do
    get path, {}, auth(scheduling_key).merge("REMOTE_ADDR" => "203.0.113.10", "HTTP_X_FORWARDED_FOR" => "127.0.0.1")
    expect(last_response.status).to eq(403)
    expect(error_code).to eq("forbidden")

    headers = auth(scheduling_key).merge("REMOTE_ADDR" => "203.0.113.10", "HTTP_X_FORWARDED_FOR" => "127.0.0.1",
                                         "CONTENT_TYPE" => "application/json")
    post path, "{}", headers
    expect(last_response.status).to eq(403)
    expect(error_code).to eq("forbidden")
  end

  it "時間帯を指定する POST は GET と照会の回数制限を共有し、書き込みの制限を消費しない" do
    headers = auth(scheduling_key).merge("CONTENT_TYPE" => "application/json")

    59.times do
      post path, "{}", headers
      expect(last_response.status).to eq(400)
    end
    post "/api/v1/scheduling/bookings", "{}", headers
    expect(last_response.status).to eq(400)

    get path, {}, auth(scheduling_key)
    expect(last_response.status).to eq(429)
    expect(error_code).to eq("rate_limited")
  end

  it "専用キーと同じラベルの従来キーには別々の回数制限を適用する" do
    60.times { get path, {}, auth(scheduling_key) }
    get path, {}, auth(scheduling_key)
    expect(last_response.status).to eq(429)
    expect(error_code).to eq("rate_limited")

    get path, {}, auth(second_scheduling_key)
    expect(last_response.status).to eq(400)

    get "/api/v1/tickets", {}, auth(read_key)
    expect(last_response.status).to eq(200)
  end
end
