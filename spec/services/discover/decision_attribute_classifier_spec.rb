# frozen_string_literal: true

require "spec_helper"

describe Discover::DecisionAttributeClassifier do
  def build_client(&handler)
    DecisionModels::Client.new(api_key: "sk-test", http_adapter: handler)
  end

  describe "16-path facet schema coverage" do
    it "builds valid choice and noul questions for all 16 paths in TaxonomyAttributeDefinitions::DEFINITIONS" do
      expect(described_class.supported_taxonomy_paths.size).to eq(16)

      described_class.supported_taxonomy_paths.each do |path|
        questions = described_class.new(
          { taxonomy_path: path, name: "Sample product", description: "Sample description" },
          client: build_client { |**| raise "unexpected call" },
        ).build_questions_for_current_taxonomy

        expect(questions).not_to be_empty
        questions.each_value do |q|
          expect(%w[choice noul]).to include(q["type"])
          if q["type"] == "choice"
            expect(q["criteria"]).to have_key(described_class::UNKNOWN_OPTION)
            expect(q["criteria"].size).to be_between(2, 255)
          end
        end
      end
    end
  end

  describe "#evaluate and #classify!" do
    let(:design_taxonomy) { Taxonomy.find_or_create_by!(slug: "design") }
    let(:fonts_taxonomy) { Taxonomy.find_or_create_by!(slug: "fonts", parent: design_taxonomy) }

    before do
      TaxonomyAttribute.where(taxonomy: fonts_taxonomy).delete_all
      TaxonomyAttributeDefinitions::DEFINITIONS["design/fonts"].each do |defn|
        TaxonomyAttribute.create!(
          taxonomy: fonts_taxonomy,
          name: defn[:name],
          label: defn[:label],
          value_type: defn[:value_type],
          values: defn[:values],
          position: defn[:position],
        )
      end
    end

    it "runs deterministic FontsAttributeClassifier first and only asks Decision model for remaining enum/boolean facets" do
      product = create(:product, taxonomy: fonts_taxonomy, name: "Inter Variable Sans", description: "Modern sans serif typeface with 9 weights. Commercial license included.")
      create(:product_file, link: product, url: "#{S3_BASE_URL}specs/Inter-Variable.otf")

      asked_keys = nil
      client = build_client do |payload:, **|
        asked_keys = payload["questions"].keys
        [200, {
          id: "dec_attr_1",
          answers: {
            classification: { type: "choice", choice: "Sans serif", probabilities: { "Sans serif" => 0.94, "unknown" => 0.02 }, confidence: 0.92 },
            license: { type: "choice", choice: "Commercial", probabilities: { "Commercial" => 0.91, "unknown" => 0.04 }, confidence: 0.89 },
            has_multiple_weights: { type: "noul", noul: 0.95 },
          },
        }.to_json]
      end

      result = described_class.new(product.reload, client:).classify!

      expect(asked_keys).to contain_exactly("classification", "license", "has_multiple_weights")
      expect(asked_keys).not_to include("format", "variable_font", "styles")
      expect(result.deterministic_values).to eq("format" => "OTF", "variable_font" => true)
      expect(result.decision_values).to eq("classification" => "Sans serif", "license" => "Commercial", "has_multiple_weights" => true)
      expect(result.skipped_attributes).to eq(["styles"])
      expect(result.persisted?).to eq(true)

      product.reload
      expect(product.inferred_taxonomy_attribute_values).to eq(
        "format" => "OTF",
        "variable_font" => "true",
        "classification" => "Sans serif",
        "license" => "Commercial",
        "has_multiple_weights" => "true",
      )
      expect(product.seller_taxonomy_attribute_values).to eq({})
    end

    it "skips format when a font product bundles multiple distinct font extensions" do
      product = create(:product, taxonomy: fonts_taxonomy, name: "Multi-Format Font", description: "Includes OTF and TTF.")
      create(:product_file, link: product, url: "#{S3_BASE_URL}specs/font.otf")
      create(:product_file, link: product, url: "#{S3_BASE_URL}specs/font.ttf")

      asked_keys = nil
      client = build_client do |payload:, **|
        asked_keys = payload["questions"].keys
        [200, {
          id: "dec_multi",
          answers: {
            classification: { type: "choice", choice: "Serif", probabilities: { "Serif" => 0.92 }, confidence: 0.91 },
            license: { type: "choice", choice: "unknown", probabilities: { "unknown" => 0.95 }, confidence: 0.95 },
            variable_font: { type: "noul", noul: 0.50 },
            has_multiple_weights: { type: "noul", noul: 0.50 },
          },
        }.to_json]
      end

      result = described_class.new(product.reload, client:).classify!

      expect(asked_keys).not_to include("format")
      expect(result.skipped_attributes).to include("format", "styles")
      expect(product.reload.inferred_taxonomy_attribute_values).to eq("classification" => "Serif")
    end

    it "leaves enum unknown/low-confidence and uncertain boolean probabilities unset and never overwrites seller answers" do
      product = create(:product, taxonomy: fonts_taxonomy, name: "Mystery Font", description: "A nice font.")
      product.save_taxonomy_attribute_values("classification" => "Serif", "license" => "Personal")

      client = build_client do |**|
        [200, {
          id: "dec_attr_2",
          answers: {
            classification: { type: "choice", choice: "Display", probabilities: { "Display" => 0.72 }, confidence: 0.70 },
            format: { type: "choice", choice: "unknown", probabilities: { "unknown" => 0.95 }, confidence: 0.95 },
            license: { type: "choice", choice: "Commercial", probabilities: { "Commercial" => 0.93 }, confidence: 0.91 },
            variable_font: { type: "noul", noul: 0.52 },
            has_multiple_weights: { type: "noul", noul: 0.08 },
          },
        }.to_json]
      end

      result = described_class.new(product.reload, client:).classify!

      expect(result.decision_values).to eq("license" => "Commercial", "has_multiple_weights" => false)
      expect(result.uncertain_attributes).to contain_exactly("classification", "format", "variable_font")

      product.reload
      expect(product.seller_taxonomy_attribute_values).to eq("classification" => "Serif", "license" => "Personal")
      expect(product.inferred_taxonomy_attribute_values).to eq("license" => "Commercial", "has_multiple_weights" => "false")
      expect(product.taxonomy_attribute_values).to eq("classification" => "Serif", "license" => "Personal", "has_multiple_weights" => "false")
    end

    it "makes zero API calls in classify! when a DB taxonomy has no seeded TaxonomyAttribute rows" do
      sw_taxonomy = Taxonomy.find_or_create_by!(slug: "software-development")
      TaxonomyAttribute.where(taxonomy: sw_taxonomy).delete_all
      product = create(:product, taxonomy: sw_taxonomy)

      called = false
      client = build_client do |**|
        called = true
        [500, "{}"]
      end

      result = described_class.new(product, client:).classify!

      expect(called).to eq(false)
      expect(result.persisted?).to eq(false)
    end

    it "refuses to persist when taxonomy_path override does not match the product's actual taxonomy" do
      product = create(:product, taxonomy: fonts_taxonomy, name: "CLI Tool")
      client = build_client do |**|
        [200, {
          id: "ovr",
          answers: {
            product_type: { type: "choice", choice: "CLI tool", probabilities: { "CLI tool" => 0.95 }, confidence: 0.94 },
            language: { type: "choice", choice: "Ruby", probabilities: { "Ruby" => 0.95 }, confidence: 0.94 },
            framework: { type: "choice", choice: "unknown", probabilities: { "unknown" => 0.95 }, confidence: 0.95 },
            includes_source: { type: "noul", noul: 0.92 },
            license: { type: "choice", choice: "Commercial", probabilities: { "Commercial" => 0.91 }, confidence: 0.90 },
          },
        }.to_json]
      end

      result = described_class.new(product, client:, taxonomy_path: "software-development").classify!

      expect(result.persisted?).to eq(false)
      expect(result.merged_values["product_type"]).to eq("CLI tool")
      expect(product.reload.inferred_taxonomy_attribute_values).to eq({})
    end

    it "makes zero API calls for taxonomies without facet definitions" do
      other = Taxonomy.find_or_create_by!(slug: "other")
      product = create(:product, taxonomy: other)
      called = false
      client = build_client do |**|
        called = true
        [500, "{}"]
      end

      result = described_class.new(product, client:).classify!

      expect(called).to eq(false)
      expect(result.merged_values).to eq({})
      expect(result.persisted?).to eq(false)
    end
  end
end
