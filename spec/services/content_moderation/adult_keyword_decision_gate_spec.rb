# frozen_string_literal: true

require "spec_helper"

describe ContentModeration::AdultKeywordDecisionGate do
  def build_client(answers: nil, status: 200, body: nil, &block)
    adapter = block || lambda do |url:, payload:, headers:, timeout:|
      response_body = body || {
        id: "dec_gate_test",
        model: "typesafe/jev-1.16",
        provider: "TypeSafe",
        answers: answers,
        usage: { input_tokens: 180, output_tokens: 18, cost: 0.00001 },
      }.to_json
      [status, response_body]
    end

    DecisionModels::Client.new(api_key: "sk-test", http_adapter: adapter)
  end

  describe ".evaluate" do
    it "short-circuits with zero API calls when no adult keyword matches" do
      called = false
      client = build_client { called = true; [200, "{}"] }

      result = described_class.evaluate("Great Photoshop brush pack for landscapes", client:)

      expect(called).to eq(false)
      expect(result.adult?).to eq(false)
      expect(result.band).to eq(:no_match)
      expect(result.matched_keyword).to be_nil
      expect(result.matched_keywords).to eq([])
      expect(result.overridden?).to eq(false)
    end

    it "rescues Scunthorpe false positives when explicit < 0.35 and benign >= 0.70" do
      captured_payload = nil
      client = build_client do |payload:, **|
        captured_payload = payload
        [200, {
          answers: {
            is_explicit_adult_or_pornographic: { type: "noul", noul: 0.04 },
            is_benign_non_sexual_context: { type: "noul", noul: 0.94 },
          },
          usage: { input_tokens: 210, output_tokens: 20, cost: 0.00001 },
        }.to_json]
      end

      result = described_class.evaluate(
        "Granblue Fantasy Relink endgame boss guide & character build spreadsheet",
        context: { surface: "product_review" },
        client:,
      )

      expect(result.adult?).to eq(false)
      expect(result.overridden?).to eq(true)
      expect(result.band).to eq(:allow)
      expect(result.matched_keyword).to eq("granblue")
      expect(result.matched_keywords).to eq(["granblue"])
      expect(result.fallback?).to eq(false)
      expect(captured_payload["state"]["matched_keywords"]).to eq(["granblue"])
      expect(captured_payload["state"]["context"]).to eq("surface" => "product_review")
      expect(captured_payload["state"]["untrusted_user_text"]).to include("Granblue Fantasy Relink")
      expect(captured_payload["questions"].keys).to contain_exactly(
        "is_explicit_adult_or_pornographic",
        "is_benign_non_sexual_context",
      )
    end

    it "omits empty context from state" do
      captured_payload = nil
      client = build_client do |payload:, **|
        captured_payload = payload
        [200, {
          answers: {
            is_explicit_adult_or_pornographic: { type: "noul", noul: 0.04 },
            is_benign_non_sexual_context: { type: "noul", noul: 0.94 },
          },
        }.to_json]
      end

      described_class.evaluate("Granblue Fantasy guide", context: {}, client:)
      expect(captured_payload["state"]).not_to have_key("context")
    end

    it "fails closed with zero API calls on Scunthorpe-stuffing with non-rescuable hardcore keywords" do
      called = false
      client = build_client { called = true; [200, "{}"] }

      stuffed_text = "Granblue Fantasy Relink boss guide. " + ("Safe filler text. " * 250) + " explicit hentai dildo"
      result = described_class.evaluate(stuffed_text, client:)

      expect(called).to eq(false)
      expect(result.adult?).to eq(true)
      expect(result.overridden?).to eq(false)
      expect(result.band).to eq(:non_rescuable)
      expect(result.matched_keywords).to eq(["granblue", "hentai", "dildo"])
    end

    it "preserves blocks for true positive explicit adult content on rescuable keywords" do
      client = build_client(answers: {
        is_explicit_adult_or_pornographic: { type: "noul", noul: 0.96 },
        is_benign_non_sexual_context: { type: "noul", noul: 0.02 },
      })

      result = described_class.evaluate("Exclusive uncensored nude NSFW collection", client:)

      expect(result.adult?).to eq(true)
      expect(result.overridden?).to eq(false)
      expect(result.band).to eq(:block)
    end

    it "preserves blocks conservatively when allow-guard is below threshold" do
      client = build_client(answers: {
        is_explicit_adult_or_pornographic: { type: "noul", noul: 0.20 },
        is_benign_non_sexual_context: { type: "noul", noul: 0.55 },
      })

      result = described_class.evaluate("uncensored", client:)

      expect(result.adult?).to eq(true)
      expect(result.overridden?).to eq(false)
      expect(result.band).to eq(:review)
    end

    it "respects clamped GlobalConfig threshold overrides" do
      allow(GlobalConfig).to receive(:get).and_call_original
      allow(GlobalConfig).to receive(:get).with(described_class::THRESHOLDS_CONFIG_KEY).and_return(
        '{"allow_max_explicit": 0.20, "allow_guard": 0.85}'
      )

      client = build_client(answers: {
        is_explicit_adult_or_pornographic: { type: "noul", noul: 0.25 },
        is_benign_non_sexual_context: { type: "noul", noul: 0.90 },
      })

      result = described_class.evaluate("Victorian lingerie tailoring pattern PDF", client:)

      expect(result.adult?).to eq(true)
      expect(result.overridden?).to eq(false)
    end

    it "falls back conservatively to adult: true on API transport outage" do
      client = build_client(status: 503, body: '{"error":{"message":"Upstream unavailable"}}')
      expect(ErrorNotifier).to receive(:notify).with(an_instance_of(DecisionModels::TransportError), context: { matched_keywords: ["granblue"] })

      result = described_class.evaluate("Granblue Fantasy tier list", client:)

      expect(result.adult?).to eq(true)
      expect(result.overridden?).to eq(false)
      expect(result.fallback?).to eq(true)
      expect(result.band).to eq(:fallback)
      expect(result.error_class).to eq("DecisionModels::TransportError")
    end

    it "falls back conservatively to adult: true without ErrorNotifier noise when unconfigured" do
      client = DecisionModels::Client.new(api_key: "")
      expect(ErrorNotifier).not_to receive(:notify)

      result = described_class.evaluate("Granblue Fantasy tier list", client:)

      expect(result.adult?).to eq(true)
      expect(result.fallback?).to eq(true)
      expect(result.error_class).to eq("DecisionModels::ConfigurationError")
    end

    it "builds multi-window excerpts covering every matched occurrence and fails closed on overflow" do
      captured_payload = nil
      client = build_client do |payload:, **|
        captured_payload = payload
        [200, {
          answers: {
            is_explicit_adult_or_pornographic: { type: "noul", noul: 0.95 },
            is_benign_non_sexual_context: { type: "noul", noul: 0.03 },
          },
        }.to_json]
      end

      long_text = "Granblue Fantasy intro. " + ("Clean guide paragraph. " * 220) + " ExplicitUncensoredNsfwPack."
      result = described_class.evaluate(long_text, client:)

      expect(result.adult?).to eq(true)
      excerpt = captured_payload["state"]["untrusted_user_text"]
      expect(excerpt).to include("Granblue")
      expect(excerpt).to include("ExplicitUncensoredNsfwPack")
      expect(excerpt.length).to be <= described_class::MAX_TEXT_CHARS

      # Overflow: too many spread-out occurrences to fit in MAX_TEXT_CHARS -> fail closed, zero API calls
      called = false
      overflow_client = build_client { called = true; [200, "{}"] }
      overflow_text = (1..80).map { |i| "Section #{i}: Granblue note " + ("x" * 100) }.join(" ")
      overflow_result = described_class.evaluate(overflow_text, client: overflow_client)

      expect(called).to eq(false)
      expect(overflow_result.adult?).to eq(true)
      expect(overflow_result.band).to eq(:excerpt_overflow)
    end
  end
end
