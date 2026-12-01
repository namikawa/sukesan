# frozen_string_literal: true

require "tempfile"
require "scheduling_availability_client"

RSpec.describe SchedulingAvailabilityClient do
  let(:client) { described_class.new(env: { "SUKESAN_MCP_KEY_FILE" => @key_path }) }
  let(:id) { "conversation_#{'a' * 64}" }
  let(:actions_url) { "http://127.0.0.1:3000/api/v1/scheduling/conversations/#{id}/actions" }

  around do |example|
    Tempfile.create("sukesan-client-key") do |file|
      file.puts("f" * 64)
      file.flush
      @key_path = file.path
      example.run
    end
  end

  def receive_reply = client.advance_conversation(id:, operation: { action: "receive_reply" })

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
