# frozen_string_literal: true

require "json"

module DecisionModels
  class Config
    DEFAULT_MODEL = "typesafe/jev-1.16"
    DEFAULT_DECISIONS_URL = "https://openrouter.ai/api/v1/decisions"
    DEFAULT_TIMEOUT_SECONDS = 5

    def self.model(override: nil, config_key: "DECISION_MODEL_NAME")
      return override if override && !override.to_s.empty?

      configured = fetch_global_config(config_key)
      configured && !configured.to_s.empty? ? configured.to_s : DEFAULT_MODEL
    end

    def self.decisions_url(override: nil)
      return override if override && !override.to_s.empty?

      configured = fetch_global_config("OPENROUTER_DECISIONS_URL")
      configured && !configured.to_s.empty? ? configured.to_s : DEFAULT_DECISIONS_URL
    end

    def self.api_key(override: nil)
      return override if override && !override.to_s.empty?

      configured = fetch_global_config("OPENROUTER_API_KEY")
      return configured.to_s if configured && !configured.to_s.empty?

      ENV["OPENROUTER_API_KEY"].to_s
    end

    def self.thresholds(config_key, defaults:)
      raw = fetch_global_config(config_key)
      return defaults if raw.nil? || raw.to_s.strip.empty?

      parsed = JSON.parse(raw.to_s)
      return defaults unless parsed.is_a?(Hash)

      merged = defaults.dup
      parsed.each do |key, value|
        next unless value.is_a?(Numeric) || value.is_a?(Hash)

        merged[key.to_s] = value
      end
      merged
    rescue JSON::ParserError
      defaults
    end

    def self.fetch_global_config(key)
      return nil unless defined?(GlobalConfig) && GlobalConfig.respond_to?(:get)

      GlobalConfig.get(key)
    end
  end
end
