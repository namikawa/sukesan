# frozen_string_literal: true

require "scheduling_conversation_mcp"

RSpec.describe SchedulingConversationMcp do
  let(:client) { instance_double(SchedulingAvailabilityClient) }
  let(:id) { "conversation_#{'a' * 64}" }
  let(:request_id) { "availability_87d6579d-d4ec-455c-aa97-51e50f8f67b6" }
  let(:starts_at) { "2027-02-02T10:00:00+09:00" }
  let(:ends_at) { "2027-02-02T10:30:00+09:00" }
  let(:contact) { { account: "mail:owner@example.test", peer: "peer@example.test" } }
  let(:details) { contact.merge(requester_name: "依頼者", title: "相談", duration_minutes: 30) }
  let(:initial) { details.merge(operation_id: "start-1") }
  let(:record) { details.transform_keys(&:to_s).merge("id" => id, "status" => "started", "version" => 1) }
  let(:offer) do
    { "request_id" => request_id, "expires_at" => "2027-02-02T00:00:00Z",
      "slots" => [{ "starts_at" => starts_at, "ends_at" => ends_at }] }
  end
  let(:waiting) do
    record.merge("status" => "awaiting_reply", "version" => 4, "thread_id" => "thread-1",
                 "offer" => offer.merge("message_id" => "message-1"), "send_operation_id" => nil)
  end
  let(:target) { contact.merge(thread_id: "thread-1", in_reply_to: "message-1") }
  let(:begin_send) { { action: "begin_send", operation_id: "send-1", expected_version: 2 } }
  let(:sending) do
    record.merge("status" => "offer_sending", "version" => 3, "offer" => offer, "send_operation_id" => "send-1")
  end
  let(:reply) { target.merge(message_id: "reply-1", selected_position: 1) }

  def call(name, arguments)
    tool = described_class.new(client).tools.find { |entry| entry.to_h[:name] == "#{name}_scheduling_conversation" }
    tool.call(arguments).to_h
  end

  def advance(operation, **fields)
    action = { action: operation, operation_id: "#{operation}-1", expected_version: 4 }.merge(fields)
    call("advance", { id:, operation: action })
  end

  def instruction(result) = result.fetch(:content).last.fetch(:text)

  def expect_send_blocked(snapshot)
    allow(client).to receive(:advance_conversation).with(id:, operation: begin_send).and_return(snapshot)
    result = call("advance", { id:, operation: begin_send })
    expect(result.values_at(:isError, :structuredContent)).to eq([true, nil])
  end

  it "Slack の案件を停止したときに行き違いでフォローが届く可能性を案内する" do
    operation = { action: "stop", operation_id: "stop-1", expected_version: 4 }
    stopped = waiting.merge("status" => "closed", "close_reason" => "stopped", "version" => 5, "applied" => true)
    allow(client).to receive(:advance_conversation).with(id:, operation:).and_return(
      stopped.merge("account" => "slack:TTEAM:UBOT", "peer" => "UPEER"), stopped
    )

    expect(instruction(advance("stop"))).to include("停止の完了後に1通届く")
    expect(advance("stop").fetch(:content).size).to eq(1)
  end

  it "開始時の相手と会議条件が一致した会話 ID を返す" do
    allow(client).to receive(:start_conversation).with(initial).and_return(record)
    result = call("start", initial)
    expect(result.fetch(:structuredContent)).to eq(record)

    wrong_contact = record.merge("peer" => "different@example.test")
    allow(client).to receive(:start_conversation).with(initial).and_return(wrong_contact)
    error = call("start", initial)
    expect(error.fetch(:isError)).to be(true)
    expect(instruction(error)).to include("同じ operation_id")
    expect(instruction(error)).not_to include("different@example.test")
  end

  it "自動確定を任せる期間の開始日と終了日を組にして渡す" do
    period = { start_date: "2027-02-01", end_date: "2027-02-03" }
    started = record.merge(period.transform_keys(&:to_s))
    allow(client).to receive(:start_conversation).with(initial.merge(period)).and_return(started)
    expect(call("start", initial.merge(period)).fetch(:structuredContent)).to eq(started)
    expect(call("start", initial.merge(start_date: period.fetch(:start_date))).fetch(:isError)).to be(true)
    expect(call("start", initial.merge(period, end_date: "2027-01-31")).fetch(:isError)).to be(true)
  end

  it "会話 ID の照会と着信メタデータによる解決を排他的に受け付ける" do
    allow(client).to receive(:get_conversation).with(id:).and_return(waiting)
    allow(client).to receive(:resolve_conversation).with(target).and_return(waiting)

    expect(call("get", { id: }).fetch(:structuredContent)).to eq(waiting)
    expect(call("get", target).fetch(:structuredContent)).to eq(waiting)
    expect(call("get", target.merge(id:)).fetch(:isError)).to be(true)
    expect(call("get", target.except(:in_reply_to)).fetch(:isError)).to be(true)
    expect(call("get", { id: "#{id}/actions" }).fetch(:isError)).to be(true)

    wrong_reply = waiting.merge("offer" => offer.merge("message_id" => "old-message"))
    allow(client).to receive(:resolve_conversation).with(target).and_return(wrong_reply)
    expect(call("get", target).fetch(:isError)).to be(true)
  end

  it "初回送信は今回適用され、操作 ID と version が一致した begin_send で案内する" do
    allow(client).to receive(:advance_conversation).with(id:, operation: begin_send)
                                                   .and_return(sending.merge("applied" => true),
                                                               sending.merge("applied" => false),
                                                               sending.merge("applied" => true,
                                                                             "send_operation_id" => "different"))
    allow(client).to receive(:get_conversation).with(id:).and_return(sending)

    fresh = call("advance", { id:, operation: begin_send })
    expect(fresh.fetch(:structuredContent)).to include("applied" => true)
    expect(instruction(fresh)).to include("相手に送信")
    expect(instruction(call("advance", { id:, operation: begin_send }))).to include("再送を止め")
    expect(instruction(call("get", { id: }))).to include("再送を止め")
    expect(call("advance", { id:, operation: begin_send }).fetch(:isError)).to be(true)
  end

  it "再送は未投稿の証明があり check_send で版と操作 ID が変化しなかった場合だけ案内する" do
    operation = { action: "check_send", operation_id: "check-1", expected_version: 3, send_operation_id: "send-1" }
    unchanged = sending.merge("applied" => false)
    allow(client).to receive(:advance_conversation).with(id:, operation:).and_return(
      unchanged, unchanged.merge("version" => 4), unchanged.merge("send_operation_id" => "another"),
      unchanged.merge("applied" => true, "version" => 4)
    )
    expect(instruction(call("advance", { id:, operation: }))).to include("未投稿", "同じ操作")
    3.times { expect(instruction(call("advance", { id:, operation: }))).to include("再送を止め") }
  end

  it "候補と送信 ID がそろい、候補の所要時間と開始時刻が整合するときだけ提示を許可する" do
    response = sending.merge("applied" => true)
    short_slot = { "starts_at" => starts_at, "ends_at" => "2027-02-02T10:15:00+09:00" }
    repeated_slot = offer.fetch("slots") + [{ "starts_at" => "2027-02-02T01:00:00Z", "ends_at" => ends_at }]
    [
      response.except("offer"), response.except("send_operation_id"), response.merge("send_operation_id" => nil),
      response.merge("offer" => offer.merge("slots" => [])),
      response.merge("offer" => offer.merge("slots" => [short_slot])),
      response.merge("offer" => offer.merge("slots" => repeated_slot))
    ].each { |snapshot| expect_send_blocked(snapshot) }
  end

  it "確認できた予約だけを確定連絡の送信に使う" do
    booking = { "status" => "confirmed", "request_id" => request_id, "booking_id" => "~abcdef12",
                "starts_at" => starts_at, "ends_at" => ends_at }
    response = sending.merge("status" => "confirmation_sending", "applied" => true, "booking" => booking,
                             "thread_id" => "thread-1")
    allow(client).to receive(:advance_conversation).with(id:, operation: begin_send).and_return(response)
    expect(instruction(call("advance", { id:, operation: begin_send }))).to include("相手に送信")

    [
      response.except("booking"), response.except("thread_id"), response.except("send_operation_id"),
      response.merge("booking" => { "request_id" => request_id, "status" => "unknown" }),
      response.merge("booking" => booking.except("ends_at")),
      response.merge("booking" => booking.merge("ends_at" => starts_at))
    ].each { |snapshot| expect_send_blocked(snapshot) }
  end

  it "返信待ちの状態では送信済みの提示 ID とスレッドが必要になる" do
    [
      waiting.except("thread_id"), waiting.merge("offer" => offer)
    ].each do |incomplete|
      allow(client).to receive(:get_conversation).with(id:).and_return(incomplete)
      expect(call("get", { id: }).fetch(:isError)).to be(true)
    end
  end

  it "再提示でも以前の提示と予約結果を保持できる" do
    previous = { "status" => "rejected", "reason" => "no_available_slot" }
    needs_offer = waiting.merge("status" => "needs_offer", "booking" => previous)
    allow(client).to receive(:get_conversation).with(id:).and_return(needs_offer)
    expect(call("get", { id: }).fetch(:structuredContent)).to eq(needs_offer)

    response = sending.merge("applied" => true, "booking" => previous)
    allow(client).to receive(:advance_conversation).with(id:, operation: begin_send).and_return(response)
    expect(instruction(call("advance", { id:, operation: begin_send }))).to include("相手に送信")
  end

  it "着信の識別子と合意条件を検証してから送る" do
    [
      reply.except(:message_id), reply.merge(thread_id: "thread\n2"), reply.merge(trusted: true),
      reply.merge(selected_position: 1.0), reply.merge(reply_kind: "inquiry"),
      reply.merge(windows: [{ starts_at:, ends_at: }]), reply.except(:selected_position),
      reply.except(:selected_position).merge(windows: [{ starts_at: ends_at, ends_at: starts_at }])
    ].each do |invalid|
      expect(advance("receive_reply", **invalid).fetch(:isError)).to be(true)
    end

    inquiry = reply.except(:selected_position).merge(reply_kind: "inquiry", windows: [{ starts_at:, ends_at: }])
    result = waiting.merge("status" => "needs_offer", "version" => 5, "applied" => true)
    allow(client).to receive(:advance_conversation).with(id:, operation: hash_including(inquiry)).and_return(result)
    expect(advance("receive_reply", **inquiry).fetch(:structuredContent)).to eq(result)
  end

  it "未投稿の再提案を取り下げる場合に送信操作 ID を先方の追伸とともに渡せる" do
    fields = reply.except(:selected_position).merge(reply_kind: "clarification", send_operation_id: "send-2")
    result = waiting.merge("version" => 5, "applied" => true)
    allow(client).to receive(:advance_conversation).with(id:, operation: hash_including(fields)).and_return(result)
    expect(advance("supersede_reply", **fields).fetch(:structuredContent)).to eq(result)
    expect(advance("supersede_reply", **fields, selected_position: 1).fetch(:isError)).to be(true)
    expect(advance("supersede_reply", **fields, send_operation_id: "a\nb").fetch(:isError)).to be(true)
  end

  it "自動確定の委任範囲外は所有者への確認を案内する" do
    denied = SchedulingAvailabilityClient::ConversationHTTPError.new("409", code: "booking_not_delegated")
    allow(client).to receive(:advance_conversation).and_raise(denied)
    response = advance("receive_reply", **reply)
    expect(response.fetch(:isError)).to be(true)
    expect(instruction(response)).to include("自動確定の委任範囲", "所有者")
  end

  it "予約結果が未確認の場合と元の依頼が未試行の場合を区別する" do
    result = waiting.merge("status" => "booking_pending", "version" => 5, "applied" => true)
    unknown = result.merge("booking" => { "status" => "unknown", "request_id" => request_id })
    no_record = result.merge("booking" => { "status" => "no_record", "request_id" => request_id })
    allow(client).to receive(:advance_conversation).with(id:, operation: hash_including(action: "lookup_booking"))
                                                   .and_return(unknown, no_record)
    expect(instruction(advance("lookup_booking"))).to include("lookup_booking", "自動予約を止め")
    expect(instruction(advance("lookup_booking"))).to include("未試行", "resume_booking")
  end

  it "期間外の対象日時と承認ページは表示し、承認操作は会話ツールで受け付けない" do
    approval = { "starts_at" => starts_at, "ends_at" => ends_at }
    pending = waiting.merge("status" => "owner_approval_pending", "start_date" => "2027-02-01",
                            "end_date" => "2027-02-01", "approval" => approval,
                            "reply" => reply.except(:account, :peer, :thread_id).transform_keys(&:to_s))
    allow(client).to receive(:get_conversation).with(id:).and_return(pending)

    response = call("get", { id: })
    expect(response.fetch(:structuredContent)).to eq(pending)
    expect(instruction(response)).to include("/admin/scheduling/conversations/#{id}/approval")
    expect(advance("approve").fetch(:isError)).to be(true)
    pending.fetch("approval")["ends_at"] = "2027-02-02T10:45:00+09:00"
    expect(call("get", { id: }).fetch(:isError)).to be(true)
  end

  it "応答の別会話 ID や内部情報を返さず、送信と予約を止める" do
    wrong_id = "conversation_#{'b' * 64}"
    allow(client).to receive(:advance_conversation).with(id:, operation: begin_send)
                                                   .and_return(sending.merge("id" => wrong_id, "applied" => true),
                                                               sending.merge("applied" => true,
                                                                             "token" => "api-secret"))
    2.times do
      error = call("advance", { id:, operation: begin_send })
      expect(error.fetch(:isError)).to be(true)
      expect(instruction(error)).to include("連絡の再送や新規予約を止め")
      expect(error.to_json).not_to include(wrong_id, "api-secret")
    end
  end
end
