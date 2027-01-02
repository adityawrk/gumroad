# frozen_string_literal: true

require "spec_helper"

describe AdultKeywordDetector do
  it "classifies adult text as such" do
    ["nude2screen",
     "PussyStuff",
     "abs punch product",
     "futa123",
     "uncensored",
     "Click here for #HotHentaiComics!",
     "My pin-up art",
     "AB/DL diapers"].each do |text|
      expect(described_class.adult?(text)).to eq(true)
    end
  end

  it "classifies non-adult text as such" do
    ["squirtle is a Pokémon",
     "small fuéta",
     "Yuri Gagarin was a great astronaut",
     "Tentacle Monster Hat",
     "ns fw",
     "Signature Seerie Episode 12 - Saucy",
     "a saucy magic trick",
     "Does not check AHRI matchups or SEER2 ratings",
     "a pin up on the board"].each do |text|
      expect(described_class.adult?(text)).to eq(false)
    end
  end

  describe ".matched_keyword" do
    it "returns the keyword that matched" do
      expect(described_class.matched_keyword("Graphic design, Lingerie Manufacturer/sales, printing")).to eq("lingerie")
      expect(described_class.matched_keyword("My Pin-Up art")).to eq("pin-up")
      expect(described_class.matched_keyword("AB/DL diapers")).to eq("ab/dl")
    end

    it "returns nil when nothing matches or the text is blank" do
      expect(described_class.matched_keyword("Yuri Gagarin was a great astronaut")).to be_nil
      expect(described_class.matched_keyword(nil)).to be_nil
    end
  end

  describe ".matched_keywords" do
    it "returns all unique matched keywords across tokenized and punctuated forms" do
      expect(described_class.matched_keywords("Granblue Fantasy Pin-Up AB/DL dildo granblue")).to eq(
        ["granblue", "dildo", "pin-up", "ab/dl"]
      )
      expect(described_class.matched_keywords("Yuri Gagarin was a great astronaut")).to eq([])
      expect(described_class.matched_keywords(nil)).to eq([])
    end
  end

  describe ".adult? pure-regex guarantee" do
    before { Feature.activate(:decision_model_adult_keyword_gate) }

    it "stays pure regex and never calls AdultKeywordDecisionGate even when the flag is active" do
      expect(ContentModeration::AdultKeywordDecisionGate).not_to receive(:evaluate)
      expect(ContentModeration::AdultKeywordDecisionGate).not_to receive(:adult?)

      expect(described_class.adult?("Granblue Fantasy Relink boss guide")).to eq(true)
      expect(described_class.adult?("Regular pottery workshop guide")).to eq(false)
    end
  end

  describe ".adult_for_submission?" do
    context "when :decision_model_adult_keyword_gate is inactive" do
      it "falls back to pure regex without calling AdultKeywordDecisionGate" do
        expect(ContentModeration::AdultKeywordDecisionGate).not_to receive(:adult?)
        expect(described_class.adult_for_submission?("Granblue Fantasy Relink boss guide")).to eq(true)
        expect(described_class.adult_for_submission?("Regular pottery workshop guide")).to eq(false)
      end
    end

    context "when :decision_model_adult_keyword_gate is active" do
      before { Feature.activate(:decision_model_adult_keyword_gate) }

      it "delegates matched keywords to AdultKeywordDecisionGate with context" do
        expect(ContentModeration::AdultKeywordDecisionGate).to receive(:adult?)
          .with("Granblue Fantasy Relink boss guide", matched_keywords: ["granblue"], context: { surface: "product_review" })
          .and_return(false)

        expect(described_class.adult_for_submission?("Granblue Fantasy Relink boss guide", context: { surface: "product_review" })).to eq(false)
      end

      it "never calls AdultKeywordDecisionGate when no keyword matches" do
        expect(ContentModeration::AdultKeywordDecisionGate).not_to receive(:adult?)
        expect(described_class.adult_for_submission?("Regular pottery workshop guide")).to eq(false)
      end
    end
  end
end
