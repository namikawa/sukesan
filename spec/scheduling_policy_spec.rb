# frozen_string_literal: true

RSpec.describe SchedulingPolicy do
  def policy(values = {})
    described_class.new(described_class::FIELD => values)
  end

  it "追加の委任設定がないときは照会のみで、昼休憩を守る" do
    defaults = described_class.new({})

    expect(defaults.auto_confirm?).to be(false)
    expect(defaults.allow_attendees?).to be(false)
    expect(defaults.protect_lunch?).to be(true)
    expect(defaults.prefer_morning?).to be(false)
    expect(defaults.duration_allowed?(30)).to be(true)
    expect(defaults.leave_terms).to be_empty
  end

  it "15 の正の倍数だけを扱い、設定した分数に絞る" do
    configured = policy("auto_confirm" => true, "durations" => [15, 45])

    expect(configured.auto_confirm?).to be(true)
    expect(configured.duration_allowed?(45)).to be(true)
    [30, "45", 45.0, 0, -15].each { |minutes| expect(configured.duration_allowed?(minutes)).to be(false) }
  end

  it "無効な保存値から委任の権限を広げない" do
    configured = policy("auto_confirm" => true, "allow_attendees" => "true", "protect_lunch" => "false",
                        "durations" => ["30"])

    expect(configured.auto_confirm?).to be(false)
    expect(configured.allow_attendees?).to be(false)
    expect(configured.protect_lunch?).to be(true)
    expect(configured.duration_allowed?(30)).to be(false)
  end
end
