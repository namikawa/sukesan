# frozen_string_literal: true

RSpec.describe SchedulingAvailabilitySearch do
  subject(:search) { described_class.new(settings: settings, calendar_client: calendar) }

  let(:date) { Date.new(2026, 6, 22) } # 月曜
  let(:settings) { SettingsStore::DEFAULT }
  let(:calendar) { instance_double(GoogleCalendarClient, list_events: events) }
  let(:events) { [] }

  def search_dates(start_date: date, end_date: date, now: Time.local(2026, 6, 22, 8))
    search.search(start_date: start_date, end_date: end_date, duration_minutes: 30, now: now)
  end

  def all_day(title, starts_at: date, ends_at: date + 1, transparent: true)
    GoogleSchedulingEvents::Event.new(title: title, all_day: true, starts_at: starts_at, ends_at: ends_at,
                                      transparent: transparent)
  end

  ["お休み", "有給休暇を取得", "【ＰＴＯ】", "vacationを取得", "夏休み"].each do |title|
    it "透明な終日予定「#{title}」の全枠を除く" do
      events << all_day(title)
      expect(search_dates.slots).to be_empty
    end
  end

  %w[休暇申請締切 有休の申請期限 有給休暇の申請締切 ＰＴＯ申請期限 PTOps staycation].each do |title|
    it "空き表示の終日予定「#{title}」は候補を塞がない" do
      events << all_day(title)
      expect(search_dates.slots).not_to be_empty
    end
  end

  it "同じ件名に手続きの表記と別の休暇表記があれば、その日を除く" do
    events << all_day("休暇申請締切／代休")
    expect(search_dates.slots).to be_empty
  end

  it "予定ありの複数日の終日予定は開始日を含み終了日を含まない" do
    events << all_day("終日予定", ends_at: date + 2, transparent: false)
    dates = search_dates(end_date: date + 2).slots.map { |slot| slot.starts_at.to_date }.uniq

    expect(dates).to eq([date + 2])
  end

  it "6営業日目からを未検索とし、Google の取得範囲は時差を見込んで広げる" do
    result = search_dates(end_date: date + 9)

    expect(result.unsearched_start_date).to eq(date + 7)
    expect(result.slots.map { |slot| slot.starts_at.to_date }.uniq).to eq((date..(date + 4)).to_a)
    expect(calendar).to have_received(:list_events).with(
      time_min: Time.local(2026, 6, 20), time_max: Time.local(2026, 6, 29), for_scheduling: true
    )
  end

  it "祝日には候補を出さず、検索上限にも数えない" do
    # 月曜は海の日。火・水・木・金・翌月が最初の5営業日。
    result = search_dates(start_date: Date.new(2026, 7, 20), end_date: Date.new(2026, 7, 28))
    expect(result.slots.first.starts_at.to_date).to eq(Date.new(2026, 7, 21))
    expect(result.unsearched_start_date).to eq(Date.new(2026, 7, 28))
  end

  it "非営業日だけを指定すると全範囲の候補が空になる" do
    result = search_dates(start_date: date + 5, end_date: date + 6)

    expect(result.slots).to be_empty
    expect(result.unsearched_start_date).to be_nil
    expect(calendar).not_to have_received(:list_events)
  end

  context "営業日が設定されていない場合" do
    let(:settings) { super().merge("business_days" => []) }

    it "366日の走査上限に達したら以降の未走査期間を示す" do
      result = search_dates(end_date: date + 400)

      expect(result.slots).to be_empty
      expect(result.unsearched_start_date).to eq(date + 366)
    end
  end

  context "候補が昼休憩に重なる場合" do
    let(:settings) { super().merge("lunch_start" => "12:00", "lunch_end" => "13:00") }

    it "昼休憩を短くする候補と直前枠を除き、開始が早い候補を先にする" do
      starts = search_dates(now: Time.local(2026, 6, 22, 9, 25)).slots.map { |slot| slot.starts_at.strftime("%H:%M") }

      expect(starts.first).to eq("09:30")
      expect(starts).to eq(starts.sort)
      expect(starts).not_to include("12:00", "12:30")
      expect(starts).to include("11:30", "13:00")
    end
  end

  context "委任条件を設定した場合" do
    let(:settings) do
      super().merge(
        "lunch_start" => "12:00", "lunch_end" => "13:00",
        "scheduling_policy" => { "protect_lunch" => false, "prefer_morning" => true, "leave_terms" => ["Ｒ．Ｄ．Ｏ"] }
      )
    end

    it "正午までに終了する枠を日をまたいで優先し、昼休憩の枠も残す" do
      slots = search_dates(end_date: date + 1).slots
      expect(slots.take(12).map { |slot| slot.starts_at.to_date }.uniq).to eq([date, date + 1])
      expect(slots.take(12).last.ends_at).to eq(Time.local(2026, 6, 23, 12))
      expect(slots.fetch(12).starts_at).to eq(Time.local(2026, 6, 22, 12))
      expect(slots.fetch(12).lunch).to be(true)
    end

    it "追加の英字語を全角半角・大小文字をそろえて単語単位で照合する" do
      events.push(
        all_day("【r.d.o】"),
        all_day("AR.D.O", starts_at: date + 1, ends_at: date + 2),
        all_day("Ｒ．Ｄ．Ｏ申請期限", starts_at: date + 2, ends_at: date + 3),
        all_day("【rx dx o】", starts_at: date + 3, ends_at: date + 4)
      )
      dates = search_dates(end_date: date + 3).slots.map { |slot| slot.starts_at.to_date }.uniq

      expect(dates).to eq([date + 1, date + 2, date + 3])
    end
  end

  describe "#search_allowed" do
    def search_allowed(**constraints)
      search.search_allowed(
        start_date: date, end_date: date + 60, duration_minutes: 30, now: Time.local(2026, 6, 22, 8), **constraints
      )
    end

    it "離れた日にも検索を広げ、選択された開始日時だけを候補にする" do
      early = Time.local(2026, 6, 22, 10)
      late = Time.local(2026, 7, 6, 11)
      events << all_day("有休")
      result = search_allowed(allowed_starts: [late.getutc, early, Time.local(2026, 6, 19, 11)])

      expect(result.slots.map(&:starts_at)).to eq([late])
      expect(result.unsearched_start_date).to be_nil
      expect(calendar).to have_received(:list_events).twice
    end

    it "どれか一つの許容時間帯に全体が収まる枠だけを候補にする" do
      morning = Time.local(2026, 6, 22, 9)
      late = Time.local(2026, 7, 6, 14)
      result = search_allowed(allowed_windows: [
                                [late, late + (30 * 60)], [morning + (15 * 60), morning + (60 * 60)],
                                [morning + (105 * 60), morning + (120 * 60)],
                                [morning + (120 * 60), morning + (135 * 60)]
                              ])

      expect(result.slots.map(&:starts_at)).to eq([morning + (30 * 60), late])
      expect(result.unsearched_start_date).to be_nil
    end

    it "許可された日を 5 営業日まで調べ、6 日目を未検索とする" do
      selected_days = [date, date + 2, date + 7, date + 9, date + 14, date + 15, date + 21]
      starts = selected_days.map { |day| Time.local(day.year, day.month, day.day, 10) }
      result = search_allowed(allowed_starts: starts)

      expect(result.slots.map(&:starts_at)).to eq(starts.take(5))
      expect(result.unsearched_start_date).to eq(selected_days.fetch(5))
      expect(result.unsearched_end_date).to eq(selected_days.last)
    end
  end
end
