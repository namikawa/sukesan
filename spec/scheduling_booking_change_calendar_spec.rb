# frozen_string_literal: true

require "scheduling_booking_change_calendar"

RSpec.describe SchedulingBookingChangeCalendar do
  let(:date) { Date.new(2026, 12, 8) }
  let(:now) { at("09:00") }
  let(:destination) { [at("10:15"), at("10:45")] }
  let(:event_id) { "sukesan001" }
  let(:operation_id) { "change-001" }
  let(:etag) { '"original"' }
  let(:new_etag) { '"new-version"' }
  let(:connection_id) { "original-connection" }
  let(:ticket) do
    { "event_id" => event_id, "scheduling_event_etag" => etag, "scheduling_connection_id" => connection_id,
      "slot_start" => at("10:00").iso8601, "slot_end" => at("10:30").iso8601,
      "attempted_at" => (now - 86_400).iso8601 }
  end
  let(:original) { event(event_id, at("10:00"), at("10:30"), etag:) }
  let(:changed) do
    event(event_id, *destination, etag: new_etag).merge(
      "extendedProperties" => { "private" => { GoogleSchedulingEvents::CHANGE_OPERATION_PROPERTY => operation_id } }
    )
  end
  let(:settings) do
    { "business_days" => [1, 2, 3, 4, 5], "business_start" => "09:45", "business_end" => "15:00",
      "lunch_start" => "12:00", "lunch_end" => "13:00", "lunch_minutes" => 60,
      "scheduling_policy" => { "auto_confirm" => true, "durations" => [30] } }
  end
  let(:pending) { [] }
  let(:calendar) do
    oauth = OAuth2::Client.new("calendar-client", "calendar-secret", site: "https://oauth2.googleapis.com")
    GoogleCalendarClient.new(OAuth2::AccessToken.new(oauth, "calendar-token"))
  end
  let(:engine) do
    described_class.new(settings:, calendar_client: calendar, connection_id:, pending_events: ->(**) { pending })
  end
  let(:list_url) { "#{GoogleCalendarClient::BASE}/calendars/primary/events" }
  let(:item_url) { "#{list_url}/#{event_id}" }
  let(:patch_query) { { "sendUpdates" => "none", "conferenceDataVersion" => "1", "supportsAttachments" => "true" } }

  def at(clock) = Time.iso8601("#{date.iso8601}T#{clock}:00+09:00")

  def event(id, start, finish, etag: '"list-version"')
    { "id" => id, "etag" => etag, "organizer" => { "self" => true }, "status" => "confirmed", "summary" => "会議",
      "start" => { "dateTime" => start.getutc.iso8601 }, "end" => { "dateTime" => finish.getutc.iso8601 } }
  end

  def get_item(data, status: 200)
    stub_request(:get, item_url).to_return(status:, body: JSON.generate(data))
  end

  def list(items, next_token: nil, page_token: nil)
    query = { "fields" => GoogleSchedulingEvents::IDENTIFIED_QUERY.fetch(:fields), "singleEvents" => "true" }
    query["pageToken"] = page_token if page_token
    body = { "kind" => "calendar#events", "items" => items }
    body["nextPageToken"] = next_token if next_token
    stub_request(:get, list_url).with(query: hash_including(query)).to_return(body: body.to_json)
  end

  def candidate_starts(**)
    engine.candidates(ticket, original_event: original, start_date: date, end_date: date, now:, **)
          .slots.map(&:starts_at)
  end

  def available?(start, finish)
    engine.available?(ticket, original_event: original, starts_at: start, ends_at: finish, now:)
  end

  def apply(destination: nil)
    engine.apply(ticket, original_event: original, operation_id:, destination:)
  end

  def patch_request
    stub_request(:patch, item_url).with(query: patch_query, headers: { "If-Match" => etag })
  end

  def delete_request
    stub_request(:delete, item_url).with(query: { "sendUpdates" => "none" }, headers: { "If-Match" => etag })
  end

  describe "元の予定の照合" do
    it "同じ連携、予定ID、版、主催、開始終了日時を確かめる" do
      get_item(original)

      expect(engine.original_event(ticket)).to eq(original)
      expect(engine.original_at?(ticket)).to be(true)
    end

    it "連携が変わったら元の予定を取得しない" do
      other = ticket.merge("scheduling_connection_id" => "other-connection")

      expect(engine.original_event(other)).to be_nil
      expect(engine.original_at?(other)).to be(false)
      expect(engine.result_check(other, operation_id:)).to eq([:unavailable])
      expect(engine.current_occurrence(other)).to eq([:unavailable])
    end

    it "別版でも同じ予定が元枠に残っているかは確認できる" do
      get_item(original.merge("etag" => new_etag))

      expect(engine.original_event(ticket)).to be_nil
      expect(engine.original_at?(ticket)).to be(true)
    end

    it "元の予定を主催する単発の時間指定イベントだけに限定する" do
      variants = [
        { "id" => "other" }, { "status" => "cancelled" }, { "organizer" => { "self" => false } },
        { "recurrence" => ["RRULE:FREQ=WEEKLY"] }, { "recurringEventId" => "recurring" },
        { "originalStartTime" => original.fetch("start") }, { "endTimeUnspecified" => true },
        { "end" => { "date" => date.iso8601 } }, { "start" => { "dateTime" => at("09:45").iso8601 } }
      ]
      variants.each do |variant|
        get_item(original.merge(variant))
        expect(engine.original_event(ticket)).to be_nil
        expect(engine.original_at?(ticket)).to be(false)
      end
    end

    it "未記録、弱い版、ワイルドカードでは操作を許可しない" do
      [nil, 'W/"original"', "*"].each do |version|
        get_item(original.merge("etag" => version))
        expect(engine.original_event(ticket.merge("scheduling_event_etag" => version))).to be_nil
      end
    end
  end

  describe "変更候補と空きの再確認" do
    it "元枠と部分的に重なる15分刻みの枠を、全ページを確認したうえで出す" do
      list([event("busy", at("11:00"), at("12:00"))], next_token: "more")
      list([original], page_token: "more")

      expect(candidate_starts).to include(at("09:45"), at("10:15"), at("10:30"))
      expect(candidate_starts).not_to include(at("10:00"), at("10:45"), at("12:00"))
      expect(available?(*destination)).to be(true)
      expect(available?(at("10:05"), at("10:35"))).to be(false)
      expect(available?(at("10:15"), at("10:30"))).to be(false)
      expect(available?(at("10:00"), at("10:30"))).to be(false)
    end

    it "件名も日時も同じ別予定と、Googleにまだ出ていない保護枠があれば空きにしない" do
      same_period = original.merge("id" => "other-id")
      list([original, same_period])
      pending << Event.new(starts_at: at("14:00"), ends_at: at("14:30"), all_day: false)

      expect(candidate_starts).not_to include(at("10:15"), at("14:00"))
      expect(available?(*destination)).to be(false)
      expect(available?(at("14:00"), at("14:30"))).to be(false)
    end

    it "終日休暇で塞がる日には候補も確定も許可しない" do
      leave = { "id" => "leave", "summary" => "有給休暇", "transparency" => "transparent",
                "start" => { "date" => date.iso8601 }, "end" => { "date" => (date + 1).iso8601 } }
      list([original, leave])

      expect(candidate_starts).to be_empty
      expect(available?(*destination)).to be(false)
    end

    it "許可された期間に全体が入る開始時刻に絞る" do
      list([original])

      expect(candidate_starts(allowed_windows: [[at("10:15"), at("10:45")]])).to eq([at("10:15")])
    end

    it "一覧内でID・版・日時が一致する元予定を1件に絞れなければ停止する" do
      [[], [original, original], [original.merge("etag" => new_etag)],
       [original.merge("end" => { "dateTime" => at("10:45").iso8601 })]].each do |rows|
        list(rows)
        expect { available?(*destination) }.to raise_error(described_class::OriginalUnverified)
      end
    end

    it "元予定が取得期間の外にあれば一覧に無くても候補を出す" do
      list([])
      other_date = date + 7
      result = engine.candidates(ticket, original_event: original, start_date: other_date, end_date: other_date, now:)

      expect(result.slots.first.starts_at.to_date).to eq(other_date)
    end

    it "変更先が最低リードタイム、元枠の開始、初回試行から30日の境界を過ぎると送れない" do
      earlier = [at("09:45"), at("10:15")]
      expect(engine.sendable?(ticket, destination: earlier, now: at("09:40"))).to be(true)
      expect(engine.sendable?(ticket, destination: earlier, now: at("09:40") + 1)).to be(false)
      expect(engine.sendable?(ticket, destination:, now: at("10:00"))).to be(false)

      expiring = ticket.merge("attempted_at" => (now - (30 * 86_400)).iso8601)
      expect(engine.sendable?(expiring, now: now - 1)).to be(true)
      expect(engine.sendable?(expiring, now:)).to be(false)
    end
  end

  describe "同じGoogle予定への条件付き反映" do
    it "日時と非公開の操作識別子だけをPATCHする" do
      before = original.merge("extendedProperties" => { "private" => { "keep" => "untouched" } },
                              "attendees" => [{ "email" => "guest@example.test" }], "visibility" => "private")
      payload = {
        "start" => { "dateTime" => destination.first.iso8601 }, "end" => { "dateTime" => destination.last.iso8601 },
        "extendedProperties" => { "private" => { GoogleSchedulingEvents::CHANGE_OPERATION_PROPERTY => operation_id } }
      }
      request = patch_request.with(body: payload).to_return(body: changed.to_json)

      expect(engine.apply(ticket, original_event: before, operation_id:, destination:)).to eq([:confirmed, new_etag])
      expect(request).to have_been_requested.once
    end

    it "同じ予定と操作と新日時を確認できたら、版が無くても変更の成立を返す" do
      patch_request.to_return(body: changed.reject { |key| key == "etag" }.to_json)

      expect(apply(destination:)).to eq([:confirmed, nil])
    end

    it "タイムアウトまたは対応する識別子のない成功応答を結果不明にする" do
      request = patch_request.to_timeout.then.to_return(body: changed.merge("extendedProperties" => {}).to_json)

      expect(apply(destination:)).to eq([:unknown])
      expect(request).to have_been_requested.once
      expect(apply(destination:)).to eq([:unknown])
    end

    it "変更応答の喪失後もGETで同じ主催者単発予定、識別子、新日時がそろったときだけ成立する" do
      get_item(original)
      expect(engine.reconcile(ticket, operation_id:, destination:)).to eq([:unknown])

      get_item(changed)
      expect(engine.reconcile(ticket, operation_id:, destination:)).to eq([:confirmed, new_etag])
      expect(engine.reconcile(ticket, operation_id: "other", destination:)).to eq([:unknown])
      expect(engine.reconcile(ticket, operation_id:, destination: nil)).to eq([:unknown])
    end

    it "条件付き削除の空の成功応答で取消成立を返す" do
      request = delete_request.to_return(status: 204)

      expect(apply).to eq([:confirmed])
      expect(request).to have_been_requested.once
    end

    it "404、410、202、応答切断から取消成立を推測しない" do
      request = delete_request.to_return(status: 404).then.to_return(status: 410).then.to_return(status: 202)
                              .then.to_timeout

      4.times { expect(apply).to eq([:unknown]) }
      expect(request).to have_been_requested.times(4)
    end

    it "最初の条件付き操作に対する412を明確な不成立として返す" do
      patch_request.to_return(status: 412)
      delete_request.to_return(status: 412)

      expect(apply(destination:)).to eq([:rejected])
      expect(apply).to eq([:rejected])
    end

    it "Googleからリダイレクトされても別の宛先で送信をやり直さない" do
      moved_url = "#{item_url}-other"
      delete_request.to_return(status: 307, headers: { "Location" => moved_url })
      redirected = stub_request(:delete, moved_url).with(query: hash_including("sendUpdates" => "none"))

      expect(apply).to eq([:unknown])
      expect(redirected).not_to have_been_requested
    end
  end

  describe "配信直前の再照合" do
    it "自動変更の日時・操作識別子・版を照合し、移動後の実日時を返す" do
      get_item(changed)
      expect(engine.result_check(ticket, operation_id:, destination:, etag: new_etag)).to eq([:current, nil, new_etag])
      expect(engine.result_check(ticket, operation_id:, destination:, etag:)).to eq([:different, destination])

      actual = [at("11:00"), at("11:30")]
      get_item(event(event_id, *actual, etag: '"later"'))
      expect(engine.result_check(ticket, operation_id:, destination:, etag: new_etag)).to eq([:different, actual])
    end

    it "手動記録時に同じ予定から取得した強ETagと実日時が一致すれば、操作識別子なしで照合できる" do
      get_item(event(event_id, *destination, etag: new_etag))
      expect(engine.current_occurrence(ticket)).to eq([:present, destination, new_etag])
      expect(engine.result_check(ticket, operation_id:, destination:, etag: new_etag)).to eq([:different, destination])

      expect(engine.result_check(ticket, operation_id:, destination:, etag: new_etag, manual: true))
        .to eq([:current, nil, new_etag])
      expect(engine.result_check(ticket, operation_id:, destination:, etag:, manual: true))
        .to eq([:different, destination])
    end

    it "手動記録時の版が無い場合は、後から同じ日時と強ETagを取得できても配信を許可しない" do
      response = get_item(event(event_id, *destination, etag: new_etag))
      expect(engine.result_check(ticket, operation_id:, destination:, manual: true)).to eq([:unverifiable])
      expect(response).not_to have_been_requested

      ['W/"weak"', nil].each do |unusable_etag|
        get_item(event(event_id, *destination, etag: unusable_etag))
        expect(engine.current_occurrence(ticket)).to eq([:present, destination, nil])
      end
    end

    it "元枠を照合し、他の予定や主催を確認できない予定の日時は返さない" do
      get_item(original)
      expect(engine.result_check(ticket, operation_id:, original: true)).to eq([:current, nil, etag])

      get_item(changed.merge("id" => "other"))
      expect(engine.result_check(ticket, operation_id:, original: true)).to eq([:different, nil])
      expect(engine.current_occurrence(ticket)).to eq([:unavailable])

      get_item(changed.merge("organizer" => { "self" => false }))
      expect(engine.result_check(ticket, operation_id:, original: true)).to eq([:different, nil])
      expect(engine.current_occurrence(ticket)).to eq([:present])
    end

    it "成立を保存済みの取消について、復元と照会不能を検知する" do
      get_item({ "id" => event_id, "status" => "cancelled" })
      expect(engine.result_check(ticket, operation_id:)).to eq([:current])
      expect(engine.current_occurrence(ticket)).to eq([:missing])
      [404, 410].each do |status|
        get_item({}, status:)
        expect(engine.result_check(ticket, operation_id:)).to eq([:current])
        expect(engine.current_occurrence(ticket)).to eq([:missing])
      end

      get_item(original)
      expect(engine.result_check(ticket, operation_id:)).to eq([:different, [at("10:00"), at("10:30")]])
      get_item(nil)
      expect(engine.result_check(ticket, operation_id:)).to eq([:unavailable])

      get_item({}, status: 503)
      expect(engine.result_check(ticket, operation_id:)).to eq([:unavailable])
      expect(engine.current_occurrence(ticket)).to eq([:unavailable])
      get_item({ "id" => event_id, "status" => "cancelled" })
      expect(engine.result_check(ticket, operation_id:)).to eq([:current])
    end
  end
end
