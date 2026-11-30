# frozen_string_literal: true

require_relative "availability_search"

class SchedulingPolicy
  FIELD = "scheduling_policy"
  BOOLEAN_FIELDS = %w[auto_confirm allow_attendees protect_lunch prefer_morning].freeze
  DEFAULTS = {
    "auto_confirm" => false,
    "allow_attendees" => false,
    "durations" => [].freeze,
    "protect_lunch" => true,
    "prefer_morning" => false,
    "leave_terms" => [].freeze
  }.freeze

  def initialize(settings)
    stored = settings.fetch(FIELD, {})
    @valid_map = stored.is_a?(Hash)
    @values = @valid_map ? DEFAULTS.merge(stored) : DEFAULTS
  end

  def valid?
    @valid_map && BOOLEAN_FIELDS.all? { |field| [true, false].include?(@values[field]) } &&
      valid_durations? && valid_leave_terms?
  end

  def auto_confirm? = @values["auto_confirm"] == true && valid?
  def allow_attendees? = @values["allow_attendees"] == true
  def protect_lunch? = @values["protect_lunch"] != false
  def prefer_morning? = @values["prefer_morning"] == true
  def durations = valid_durations? ? @values["durations"] : DEFAULTS["durations"]
  def leave_terms = valid_leave_terms? ? @values["leave_terms"] : DEFAULTS["leave_terms"]

  def duration_allowed?(minutes)
    valid_duration?(minutes) && valid_durations? && (durations.empty? || durations.include?(minutes))
  end

  private

  def valid_durations?
    @values["durations"].is_a?(Array) && @values["durations"].all? { |minutes| valid_duration?(minutes) }
  end

  def valid_duration?(minutes)
    minutes.is_a?(Integer) && minutes.positive? && (minutes % AvailabilitySearch::DURATION_STEP_MINUTES).zero?
  end

  def valid_leave_terms?
    @values["leave_terms"].is_a?(Array) && @values["leave_terms"].all? { |term| valid_leave_term?(term) }
  end

  def valid_leave_term?(term)
    term.is_a?(String) && term.valid_encoding? && !term.unicode_normalize(:nfkc).strip.empty?
  rescue Encoding::CompatibilityError
    false
  end
end
