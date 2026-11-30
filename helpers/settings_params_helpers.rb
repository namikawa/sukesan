# frozen_string_literal: true

require_relative "../lib/scheduling_policy"

# 設定フォームの入力整形・検証ヘルパ。
module SettingsParamsHelpers
  def valid_hhmm?(value)
    value.to_s.match?(/\A([01]\d|2[0-3]):[0-5]\d\z/)
  end

  # スケジュール設定フォーム（/settings）の入力を SettingsStore.save の引数形に整える。
  def settings_params
    {
      business_start: params[:business_start].to_s,
      business_end: params[:business_end].to_s,
      business_days: business_days_param,
      lunch_start: params[:lunch_start].to_s,
      lunch_end: params[:lunch_end].to_s,
      lunch_minutes: params[:lunch_minutes].to_i
    }
  end

  def business_days_param
    Array(params[:business_days]).map(&:to_i).grep(0..6).uniq.sort
  end

  def settings_valid?(values)
    business_hours_valid?(values) && lunch_valid?(values)
  end

  def business_hours_valid?(values)
    valid_hhmm?(values[:business_start]) && valid_hhmm?(values[:business_end]) &&
      values[:business_start] < values[:business_end]
  end

  def lunch_valid?(values)
    valid_hhmm?(values[:lunch_start]) && valid_hhmm?(values[:lunch_end]) &&
      values[:lunch_start] < values[:lunch_end] && values[:lunch_minutes] >= 0
  end

  def scheduling_policy_params
    fields = SchedulingPolicy::BOOLEAN_FIELDS
    switches = params.slice(*fields)
    return unless switches.values.all?("1")

    booleans = fields.to_h { |field| [field, switches.key?(field)] }
    durations = scheduling_durations_param
    terms = scheduling_leave_terms_param
    return unless durations && terms

    values = booleans.merge("durations" => durations, "leave_terms" => terms)
    values if SchedulingPolicy.new(SchedulingPolicy::FIELD => values).valid?
  end

  def scheduling_durations_param
    input = params["durations"]
    return unless input.is_a?(String) && input.valid_encoding?

    minutes = input.strip.split(/[[:space:],、]+/)
    return unless minutes.all? { |value| /\A[0-9]+\z/.match?(value) }

    minutes.map(&:to_i).uniq.sort
  end

  def scheduling_leave_terms_param
    input = params["leave_terms"]
    return unless input.is_a?(String) && input.valid_encoding?

    input.lines.map { |line| line.unicode_normalize(:nfkc).strip }.reject(&:empty?).uniq
  end
end
