# frozen_string_literal: true

require "tempfile"
require "scheduling_availability_client"

RSpec.describe SchedulingAvailabilityClient do
  let(:client) { described_class.new(env: { "SUKESAN_MCP_KEY_FILE" => @key_path }) }
  let(:id) { "conversation_#{'a' * 64}" }
  let(:actions_url) { "http://127.0.0.1:3000/api/v1/scheduling/conversations/#{id}/actions" }
  let(:followup_url) { "http://127.0.0.1:3000/api/v1/scheduling/conversations/followup_cases" }
  let(:account) { "slack:TTEAM:UBOT" }

  around do |example|
    Tempfile.create("sukesan-client-key") do |file|
      file.puts("f" * 64)
      file.flush
      @key_path = file.path
      example.run
    end
  end

  def receive_reply = client.advance_conversation(id:, operation: { action: "receive_reply" })

  it "専用キーで Slack 案件の必要項目を一括照会する" do
    record = { "id" => id, "account" => account, "peer" => "UPEER", "status" => "awaiting_reply", "title" => "相談",
               "thread_id" => "thread", "offer_message_id" => "offer" }
    stub_request(:post, followup_url).with(
      body: { account:, ids: [id] }.to_json,
      headers: { "Authorization" => "Bearer #{'f' * 64}", "Content-Type" => "application/json" }
    ).to_return(status: 200, body: { cases: [record.merge("private" => "詳細")] }.to_json)

    expect(client.followup_cases(account:, ids: [id])).to eq([record])
  end

  it "空の照会を送信して認証し、失敗を空の配列にしない" do
    stub_request(:post, followup_url).with(body: { account:, ids: [] }.to_json).to_return(
      { status: 200, body: { cases: [] }.to_json }, { status: 401, body: "詳細" }
    )

    expect(client.followup_cases(account:, ids: [])).to eq([])
    expect { client.followup_cases(account:, ids: []) }.to raise_error(described_class::ConversationHTTPError, "401")
  end

  it "壊れた応答や指定した案件と Bot に一致しない応答を拒否する" do
    other_id = "conversation_#{'b' * 64}"
    valid = { id:, account:, status: "started", peer: "UPEER", title: "相談" }
    bad_cases = [[valid.merge(account: "slack:TTEAM:UOTHER")], [valid.merge(id: "conversation_#{'c' * 64}")],
                 [valid.except(:title)], [valid.except(:peer)], [valid.except(:status)], [valid, valid],
                 [valid.merge(thread_id: {})]]
    ["{", "{}", *bad_cases.map { |cases| { cases: }.to_json }].each do |body|
      stub_request(:post, followup_url).to_return(status: 200, body:)

      expect { client.followup_cases(account:, ids: [id, other_id]) }.to raise_error(described_class::RequestError)
    end
  end

  it "予約変更の受付判定を明示的に要求した場合だけクエリを付ける" do
    url = "http://127.0.0.1:3000/api/v1/scheduling/conversations/#{id}"
    regular = stub_request(:get, url).to_return(body: '{"status":"completed"}')
    intake = stub_request(:get, "#{url}?booking_change_intake=1")
             .to_return(body: '{"status":"completed","booking_change_intake":{"status":"unavailable"}}')

    expect(client.get_conversation(id:)).to eq("status" => "completed")
    expect(client.get_conversation(id:, booking_change_intake: true))
      .to include("booking_change_intake" => { "status" => "unavailable" })
    expect(regular).to have_been_requested.once
    expect(intake).to have_been_requested.once
  end

  it "確定後の操作を専用の認証付き経路で送る" do
    operation = { "action" => "reconcile", "change_id" => "change_00000000-0000-4000-8000-000000000000" }
    url = "http://127.0.0.1:3000/api/v1/scheduling/conversations/#{id}/booking-change"
    request = stub_request(:post, url).with(body: operation, headers: { "Authorization" => "Bearer #{'f' * 64}" })
                                      .to_return(body: '{"status":"unknown"}')

    expect(client.advance_booking_change(id:, operation:)).to eq("status" => "unknown")
    expect(request).to have_been_requested.once
  end

  it "確定委任がない 409 応答の識別子を保持し、例外文には HTTP ステータスだけを含める" do
    body = { error: { code: "booking_not_delegated", message: "private details" } }.to_json
    stub_request(:post, actions_url).to_return(status: 409, body:)

    expect { receive_reply }.to raise_error(described_class::ConversationHTTPError, "409") do |error|
      expect(error.code).to eq("booking_not_delegated")
      expect(error.cause).to be_nil
    end
  end

  it "未定義の識別子・壊れたエラー本文・409 以外の応答では HTTP ステータスだけを返す" do
    [
      [409, { error: { code: "private details" } }.to_json],
      [409, '{"error":'],
      [503, { error: { code: "booking_not_delegated" } }.to_json]
    ].each do |status, body|
      stub_request(:post, actions_url).to_return(status:, body:)

      expect { receive_reply }.to raise_error(described_class::ConversationHTTPError, status.to_s) do |error|
        expect(error.code).to be_nil
        expect(error.cause).to be_nil
      end
    end
  end
end
