# frozen_string_literal: true

RSpec.describe "管理画面の日程調整専用キー" do
  let(:issue_path) { "/settings/scheduling_api_keys" }
  let(:delete_path) { "/settings/scheduling_api_keys/delete" }
  let(:availability_path) { "/api/v1/scheduling/availability" }
  let(:store) { FileSettingsStore.new(defaults: SettingsStore::DEFAULT) }

  before { allow(SettingsStore).to receive(:backend).and_return(store) }

  def issue_key(label, scope: "write")
    post issue_path, authenticity_token: csrf_token, label: label, scope: scope
  end

  def displayed_key
    last_response.body[/id="new-scheduling-api-key">([0-9a-f]{64})</, 1]
  end

  def revoke_key(label, id)
    post delete_path, authenticity_token: csrf_token, label: label, id: id
  end

  def stored_keys = store.load.fetch("scheduling_api_keys", {})
  def auth(key) = { "HTTP_AUTHORIZATION" => "Bearer #{key}" }

  it "未ログインでは発行・削除できない" do
    [issue_path, delete_path].each do |path|
      post path, authenticity_token: csrf_token, label: "MCP"
      expect(last_response.status).to eq(302)
      expect(last_response.headers["Location"]).to end_with("/admin")
    end
    expect(stored_keys).to be_empty
  end

  describe "ログイン済み" do
    before { login_admin! }

    it "CSRF トークンのない発行・削除を拒否する" do
      post issue_path, label: "MCP"
      expect(last_response.status).to eq(403)
      expect(stored_keys).to be_empty

      issue_key("MCP")
      id = stored_keys.fetch("MCP").fetch("id")
      post delete_path, label: "MCP", id: id
      expect(last_response.status).to eq(403)
      expect(stored_keys.fetch("MCP").fetch("id")).to eq(id)
    end

    it "一度だけコピーできるキーを表示し、従来の API キーと別項目に保存する" do
      label = "<b>MCP"
      legacy_keys = { label => { "digest" => "legacy-entry" } }
      store.save("api_keys" => legacy_keys)

      issue_key(label)
      follow_redirect!
      key = displayed_key
      expect(key).to match(/\A[0-9a-f]{64}\z/)
      expect(last_response.body).to include('data-target="new-scheduling-api-key"', '<script src="/copy.js"></script>')
      expect(last_response.body).to include("&lt;b&gt;MCP")
      expect(last_response.body).not_to include("<b>MCP")
      expect(last_response.headers["Cache-Control"]).to eq("no-store")

      entry = stored_keys.fetch(label)
      expect(entry).to include("digest" => Digest::SHA256.hexdigest(key), "id" => be_a(String))
      expect(entry).not_to have_key("scope")
      expect(store.load["api_keys"]).to eq(legacy_keys)
      expect(store.load.to_s).not_to include(key)

      get "/settings"
      expect(last_response.body).not_to include(key)
      expect(last_response.body).to include(delete_path, %(name="id" value="#{entry.fetch('id')}"))

      get availability_path, {}, auth(key)
      expect(last_response.status).to eq(400)
    end

    it "同じラベルの発行を拒否し、失効後に再発行すると別のキーと ID にする" do
      allow(AuditLog).to receive(:record)
      issue_key("MCP")
      follow_redirect!
      old_key = displayed_key
      original_entry = stored_keys.fetch("MCP")
      original_id = original_entry.fetch("id")

      issue_key("MCP")
      follow_redirect!
      expect(last_response.body).to include("既に発行されています")
      expect(displayed_key).to be_nil
      expect(stored_keys.fetch("MCP")).to eq(original_entry)

      issue_key("別の MCP")
      follow_redirect!
      other_key = displayed_key
      revoke_key("MCP", original_id)
      expect(stored_keys.keys).to eq(["別の MCP"])

      issue_key("MCP")
      follow_redirect!
      new_key = displayed_key
      expect(new_key).not_to eq(old_key)
      expect(stored_keys.fetch("MCP").fetch("id")).not_to eq(original_id)

      revoke_key("MCP", original_id)
      expect(stored_keys.keys).to contain_exactly("別の MCP", "MCP")
      expect(AuditLog).to have_received(:record)
        .with(:api_key_issued, ip: anything, target: "MCP scope=scheduling").twice
      expect(AuditLog).to have_received(:record)
        .with(:api_key_revoked, ip: anything, target: "MCP scope=scheduling").once
      expect(AuditLog).not_to have_received(:record)
        .with(anything, hash_including(target: a_string_including(old_key)))

      get availability_path, {}, auth(old_key)
      expect(last_response.status).to eq(401)
      [new_key, other_key].each do |key|
        get availability_path, {}, auth(key)
        expect(last_response.status).to eq(400)
      end
    end
  end
end
