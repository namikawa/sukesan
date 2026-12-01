# frozen_string_literal: true

require_relative "../lib/slack_scheduling_reply"

RSpec.describe SlackSchedulingReply do
  let(:sent_at) { Time.iso8601("2026-12-01T01:00:00Z") }

  def parse(text, now: sent_at, slot_count: 3, offset: 0)
    described_class.parse(text, now:, slot_count:, offset:)
  end

  def window(start, finish)
    { "starts_at" => start, "ends_at" => finish }
  end

  describe ".parse" do
    ["2つ目で", "②でお願いします", "２番でお願いします。", "第2候補でお願いします"].each do |text|
      it "「#{text}」を候補2として解釈する" do
        expect(parse(text)).to eq("selected_position" => 2)
      end
    end

    it "候補を出し直した後は案内した番号を現在の候補の位置に変換する" do
      expect(parse("ありがとうございます。④でお願いします！", offset: 3)).to eq("selected_position" => 1)
      expect(parse("候補5番でお願いします。ありがとうございます。", offset: 3)).to eq("selected_position" => 2)
    end

    it "過去の番号、現在の一覧にない番号、候補を出し直した後の序数を聞き返す" do
      ["②で", "4つ目で", "第4候補で", "第4番で", "7番で"].each do |text|
        expect(parse(text, offset: 3)).to eq("reply_kind" => "clarification")
      end
      expect(parse("③で", slot_count: 2)).to eq("reply_kind" => "clarification")
    end

    it "空きの問い合わせに予約の委任を含めない" do
      expect(parse("木曜午後は空いていますか？")).to eq(
        "reply_kind" => "inquiry",
        "windows" => [window("2026-12-03T03:00:00Z", "2026-12-03T15:00:00Z")]
      )
    end

    it "明示的に予約を任せた時間帯を渡す" do
      expect(parse("どちらも難しいので、木曜午後の空いているところでお願いします")).to eq(
        "windows" => [window("2026-12-03T03:00:00Z", "2026-12-03T15:00:00Z")]
      )
    end

    it "別日と同じ日の複数の時間帯を扱う" do
      expect(parse("木曜午前10時から11時か13時半から15時まで、または金曜午前ならどこでも取ってください")).to eq(
        "windows" => [
          window("2026-12-03T01:00:00Z", "2026-12-03T02:00:00Z"),
          window("2026-12-03T04:30:00Z", "2026-12-03T06:00:00Z"),
          window("2026-12-03T15:00:00Z", "2026-12-04T03:00:00Z")
        ]
      )
    end

    it "日付に添えられた曜日と全角の時刻範囲を解釈する" do
      expect(parse("１２月３日（木）１３：３０〜１５：００の空きを教えてください")).to eq(
        "reply_kind" => "inquiry",
        "windows" => [window("2026-12-03T04:30:00Z", "2026-12-03T06:00:00Z")]
      )
    end

    it "週は月曜日から始まり、時刻範囲の午後指定を解釈する" do
      sunday = Time.iso8601("2026-12-06T02:00:00Z")
      expect(parse("来週の木曜の午後1時から3時まで（JST）に予約してください", now: sunday)).to eq(
        "windows" => [window("2026-12-10T04:00:00Z", "2026-12-10T06:00:00Z")]
      )
    end

    it "曜日の列挙では、省略された週指定を直前の曜日から引き継ぐ" do
      monday = Time.iso8601("2026-12-07T01:00:00Z")
      expect(parse("来週の火曜か水曜の空いているところでお願いします", now: monday)).to eq(
        "windows" => [window("2026-12-14T15:00:00Z", "2026-12-15T15:00:00Z"),
                      window("2026-12-15T15:00:00Z", "2026-12-16T15:00:00Z")]
      )
    end

    it "後から週を明示した場合、以降の曜日は新しい指定に従う" do
      expect(parse("来週の火曜か再来週の水曜か木曜は空いていますか？")).to eq(
        "reply_kind" => "inquiry",
        "windows" => [window("2026-12-07T15:00:00Z", "2026-12-08T15:00:00Z"),
                      window("2026-12-15T15:00:00Z", "2026-12-16T15:00:00Z"),
                      window("2026-12-16T15:00:00Z", "2026-12-17T15:00:00Z")]
      )
    end

    it "午前・午後の指定および HH:MM の時刻範囲を解釈する" do
      morning = [window("2026-12-02T18:00:00Z", "2026-12-02T20:00:00Z")]
      afternoon = [window("2026-12-03T06:00:00Z", "2026-12-03T08:00:00Z")]
      expect(parse("木曜午前3時から5時で予約してください")).to eq("windows" => morning)
      expect(parse("木曜03:00〜05:00で予約してください")).to eq("windows" => morning)
      expect(parse("木曜午後3時から5時で予約してください")).to eq("windows" => afternoon)
      expect(parse("木曜15:00〜17:00で予約してください")).to eq("windows" => afternoon)
    end

    it "受信時刻の日本での日付を使って相対日付を解釈する" do
      received = Time.iso8601("2026-12-01T15:00:01Z")
      expect(parse("明日午前は？", now: received)).to eq(
        "reply_kind" => "inquiry",
        "windows" => [window("2026-12-02T15:00:00Z", "2026-12-03T03:00:00Z")]
      )
    end

    it "明確な辞退を扱う" do
      expect(parse("すみませんが、今回は辞退します。")).to eq("reply_kind" => "declined")
      expect(parse("今回は見送らせてください！")).to eq("reply_kind" => "declined")
    end

    [
      nil, "", "承知しました", "2番は難しいです", "1番か2番でお願いします", "2番でお願いしますか？",
      "2番でお願いします。やっぱり待ってください", "> 2番でお願いします", "12/3（木）14:00でお願いします",
      "木曜午後でお願いします", "木曜午後の空いている時間でお願いします。でも14時以降は不可です",
      "12/3（水）午後は空いていますか？", "2月30日午後に予約してください", "先週の木曜午後に予約してください",
      "木曜の14:60〜16:00で予約してください", "木曜の15:30〜15:00で予約してください",
      "木曜3時から17時で予約してください", "木曜3時から5時で予約してください",
      "木曜の3時から午後5時で予約してください", "木曜3:00〜17:00で予約してください",
      "木曜の14:00〜16:00（PST）で予約してください", "木曜か金曜の午後は空いていますか？",
      "木曜午前か金曜の夕方ならどこでも取ってください", "木曜午後は空いていないので予約しないでください",
      "今回は辞退します。もし木曜なら行けます"
    ].each do |text|
      it "#{text.inspect} からは予約・辞退・再検索を決めず聞き返す" do
        expect(parse(text)).to eq("reply_kind" => "clarification")
      end
    end
  end

  describe "送信する本文" do
    let(:first) { window("2026-12-04T06:00:00Z", "2026-12-04T06:30:00Z") }
    let(:second) { window("2026-12-03T05:00:00Z", "2026-12-03T05:30:00Z") }
    let(:conversation) do
      {
        "title" => "計画 & 進捗", "duration_minutes" => 30, "offer" => { "slots" => [first, second] },
        "booking" => second.merge("status" => "confirmed")
      }
    end

    it "提示順で番号を付け、件名、所要時間、日本時間、返信先を案内する" do
      message = described_class.offer(conversation, offset: 3)
      expect(message).to include("「計画 & 進捗」（30分）", "日本時間", "このスレッド")
      expect(message.lines[2..3].map(&:chomp)).to eq(["4. 12/4（金）15:00〜15:30", "5. 12/3（木）14:00〜14:30"])
    end

    it "実際に予約された時刻を日本時間で伝える" do
      expect(described_class.confirmation(conversation))
        .to eq("「計画 & 進捗」を 12/3（木）14:00〜14:30（日本時間）で確定しました。")
    end

    it "確認できていない予約の確定文を作らない" do
      pending = conversation.merge("booking" => second.merge("status" => "unknown"))
      expect { described_class.confirmation(pending) }.to raise_error(ArgumentError)
    end

    it "候補番号での返信と別の日時の尋ね方を案内する" do
      expect(described_class.clarification).to include("候補の番号", "このスレッド", "木曜午後は空いていますか？")
    end
  end
end
