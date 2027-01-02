# frozen_string_literal: true

require "spec_helper"

describe DecisionModels::Client do
  let(:adapter) { instance_double(Proc) }
  let(:client) do
    described_class.new(
      api_key: "test-key",
      model: "typesafe/jev-1.16",
      http_adapter: ->(**kwargs) { adapter.call(**kwargs) },
    )
  end

  describe "question builders" do
    it "builds valid noul, choice, and score definitions" do
      expect(described_class.noul("Is spam?")).to eq("type" => "noul", "instructions" => "Is spam?")
      expect(described_class.choice("Pick one", criteria: { a: "Alpha", b: "Beta" })).to eq(
        "type" => "choice",
        "instructions" => "Pick one",
        "criteria" => { "a" => "Alpha", "b" => "Beta" },
      )
      expect(described_class.score("Rate", criteria: %w[Low High])).to eq(
        "type" => "score",
        "instructions" => "Rate",
        "criteria" => %w[Low High],
      )
    end

    it "rejects invalid choice and score criteria shapes and cardinalities" do
      expect { described_class.choice("Pick", criteria: %w[a b]) }.to raise_error(DecisionModels::ConfigurationError)
      expect { described_class.choice("Pick", criteria: { a: "only one" }) }.to raise_error(DecisionModels::ConfigurationError)
      expect { described_class.score("Rate", criteria: { "0" => "Low", "1" => "High" }) }.to raise_error(DecisionModels::ConfigurationError)
      expect { described_class.score("Rate", criteria: ["only one"]) }.to raise_error(DecisionModels::ConfigurationError)
    end
  end

  describe "#decide" do
    it "parses noul, choice, and score responses" do
      body = {
        id: "dec_1",
        model: "typesafe/jev-1.16-20261216",
        provider: "TypeSafe",
        answers: {
          no_refunds: { type: "noul", noul: 0.94 },
          period: { type: "choice", choice: "30", probabilities: { "0" => 0.05, "30" => 0.95 }, confidence: 0.92 },
          severity: { type: "score", score: 1.8, legend: { "0" => "Low", "1" => "Med", "2" => "High" }, probabilities: { "0" => 0.0, "1" => 0.2, "2" => 0.8 }, confidence: 0.85 },
        },
        usage: { input_tokens: 300, output_tokens: 40, cost: 0.0000126 },
      }.to_json

      allow(adapter).to receive(:call).and_return([200, body])

      response = client.decide(
        state: { text: "All sales final" },
        questions: { no_refunds: described_class.noul("No refunds?") },
      )

      expect(response.noul(:no_refunds)).to eq(0.94)
      expect(response.choice(:period).selection).to eq("30")
      expect(response.choice(:period).confidence).to eq(0.92)
      expect(response.score(:severity).value).to eq(1.8)
      expect(response.band(0.94, low: 0.55, high: 0.90)).to eq(:block)
      expect(response.band(0.70, low: 0.55, high: 0.90)).to eq(:review)
      expect(response.band(0.20, low: 0.55, high: 0.90)).to eq(:allow)
      expect(response.input_tokens).to eq(300)
    end

    it "raises TransportError on 200-wrapped upstream error payloads" do
      allow(adapter).to receive(:call).and_return([200, { error: { message: "Upstream unavailable" } }.to_json])

      expect do
        client.decide(state: { text: "x" }, questions: { q: described_class.noul("Q?") })
      end.to raise_error(DecisionModels::TransportError)
    end

    it "raises TransportError on non-JSON 5xx outages and redirects" do
      allow(adapter).to receive(:call).and_return([502, "<html>502 Bad Gateway</html>"])

      expect do
        client.decide(state: { text: "x" }, questions: { q: described_class.noul("Q?") })
      end.to raise_error(DecisionModels::TransportError)

      allow(adapter).to receive(:call).and_return([302, ""])
      expect do
        client.decide(state: { text: "x" }, questions: { q: described_class.noul("Q?") })
      end.to raise_error(DecisionModels::TransportError)
    end

    it "raises ModelUnavailableError on non-JSON 404 and retired models" do
      allow(adapter).to receive(:call).and_return([404, "<html>Not Found</html>"])

      expect do
        client.decide(state: { text: "x" }, questions: { q: described_class.noul("Q?") })
      end.to raise_error(DecisionModels::ModelUnavailableError)

      allow(adapter).to receive(:call).and_return([400, { error: { message: "Model typesafe/jev-9.99 does not exist" } }.to_json])

      expect do
        client.decide(state: { text: "x" }, questions: { q: described_class.noul("Q?") })
      end.to raise_error(DecisionModels::ModelUnavailableError)
    end

    it "raises ResponseError on non-numeric choice probabilities or empty 200 error hashes" do
      allow(adapter).to receive(:call).and_return([200, { error: {} }.to_json])
      expect do
        client.decide(state: { text: "x" }, questions: { q: described_class.noul("Q?") })
      end.to raise_error(DecisionModels::ResponseError)

      allow(adapter).to receive(:call).and_return([200, { answers: { c: { type: "choice", choice: "a", probabilities: { a: nil } } } }.to_json])
      response = client.decide(state: { text: "x" }, questions: { c: described_class.choice("Pick", criteria: { a: "A", b: "B" }) })
      expect { response.choice(:c) }.to raise_error(DecisionModels::ResponseError)
    end

    it "raises RequestError with invalid_image_error? on bad image dimensions" do
      allow(adapter).to receive(:call).and_return([400, { error: { message: "Invalid image dimensions." } }.to_json])

      expect do
        client.decide(
          state: { cover: "img_0" },
          assets: { img_0: { format: "png", data_base64: "AAAA" } },
          questions: { q: described_class.noul("Safe?") },
        )
      end.to raise_error(DecisionModels::RequestError) do |err|
        expect(err.invalid_image_error?).to be(true)
      end
    end
  end
end
