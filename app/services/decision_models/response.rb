# frozen_string_literal: true

module DecisionModels
  ChoiceAnswer = Data.define(:selection, :probabilities, :confidence)
  ScoreAnswer = Data.define(:value, :legend, :probabilities, :confidence)

  class Response
    attr_reader :id, :model, :provider, :answers, :usage, :raw, :latency_ms

    def initialize(raw:, latency_ms: nil)
      raise ResponseError, "Decision response must be a Hash" unless raw.is_a?(Hash)

      answers = raw["answers"]
      raise ResponseError, "Decision response missing answers Hash" unless answers.is_a?(Hash)

      @raw = raw
      @id = raw["id"]
      @model = raw["model"]
      @provider = raw["provider"]
      @answers = answers
      @usage = raw["usage"].is_a?(Hash) ? raw["usage"] : {}
      @latency_ms = latency_ms
    end

    def noul(key)
      entry = fetch_answer(key, expected_type: "noul")
      value = entry["noul"]
      raise ResponseError, "Missing numeric noul value for #{key}" unless value.is_a?(Numeric)

      value.to_f.clamp(0.0, 1.0)
    end

    def noul_probability(key)
      noul(key)
    rescue ResponseError
      nil
    end

    def choice(key)
      entry = fetch_answer(key, expected_type: "choice")
      selection = entry["choice"]
      probs = entry["probabilities"]
      confidence = entry["confidence"]
      raise ResponseError, "Malformed choice answer for #{key}" if selection.nil? || !probs.is_a?(Hash) || !probs.values.all?(Numeric)

      ChoiceAnswer.new(
        selection: selection.to_s,
        probabilities: probs.transform_keys(&:to_s).transform_values(&:to_f),
        confidence: confidence.is_a?(Numeric) ? confidence.to_f.clamp(0.0, 1.0) : nil,
      )
    end

    def score(key)
      entry = fetch_answer(key, expected_type: "score")
      value = entry["score"]
      probs = entry["probabilities"]
      legend = entry["legend"].is_a?(Hash) ? entry["legend"].transform_keys(&:to_s) : {}
      confidence = entry["confidence"]
      raise ResponseError, "Malformed score answer for #{key}" unless value.is_a?(Numeric) && probs.is_a?(Hash) && probs.values.all?(Numeric)

      ScoreAnswer.new(
        value: value.to_f,
        legend: legend,
        probabilities: probs.transform_keys(&:to_s).transform_values(&:to_f),
        confidence: confidence.is_a?(Numeric) ? confidence.to_f.clamp(0.0, 1.0) : nil,
      )
    end

    def band(probability, low:, high:)
      return :block if probability >= high
      return :review if probability >= low

      :allow
    end

    def input_tokens
      @usage["input_tokens"].to_i
    end

    def output_tokens
      @usage["output_tokens"].to_i
    end

    def cost_usd
      @usage["cost"].to_f
    end

    private
      def fetch_answer(key, expected_type:)
        entry = @answers[key.to_s]
        raise ResponseError, "Missing answer for question #{key}" unless entry.is_a?(Hash)

        actual_type = entry["type"].to_s
        if !actual_type.empty? && actual_type != expected_type
          raise ResponseError, "Expected #{expected_type} answer for #{key}, got #{actual_type}"
        end

        entry
      end
  end
end
