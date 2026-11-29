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
end
