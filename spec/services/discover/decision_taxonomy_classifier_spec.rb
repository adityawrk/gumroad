# frozen_string_literal: true

require "spec_helper"

describe Discover::DecisionTaxonomyClassifier do
  let(:seed_tree) { described_class.load_seed_taxonomy_tree }

  def build_client(&handler)
    DecisionModels::Client.new(api_key: "sk-test", http_adapter: handler)
  end

  describe "TaxonomyTree seed loader" do
    it "loads all 365 taxonomy nodes into 18 roots with every root subtree within the 255-option choice cap" do
      expect(seed_tree.size).to eq(365)
      expect(seed_tree.roots.size).to eq(18)

      seed_tree.roots.each do |root|
        expect(seed_tree.subtree(root.path).size).to be <= DecisionModels::Client::MAX_CRITERIA_OPTIONS
      end
      expect(seed_tree.subtree("3d").size).to eq(100)
    end
  end

  describe "#classify" do
    it "runs a 2-step cascade and disambiguates duplicate slugs via full ancestry paths" do
      calls = []
      client = build_client do |payload:, **|
        calls << payload
        if calls.size == 1
          expect(payload["questions"].keys).to contain_exactly("root_taxonomy", "is_taxjar_saas_or_plugin")
          expect(payload["questions"]["root_taxonomy"]["criteria"].size).to eq(18)
          expect(payload["state"].keys).not_to include("current_taxonomy_path")

          [200, {
            id: "dec_1",
            answers: {
              root_taxonomy: { type: "choice", choice: "design", probabilities: { "design" => 0.94 }, confidence: 0.93 },
              is_taxjar_saas_or_plugin: { type: "noul", noul: 0.08 },
            },
            usage: { input_tokens: 320, output_tokens: 18, cost: 0.0001 },
          }.to_json]
        else
          criteria = payload["questions"]["leaf_taxonomy"]["criteria"]
          expect(criteria).to have_key("design/graphics/mockups/photoshop")
          expect(criteria).not_to have_key("drawing-and-painting/digital-illustration/illustration-brushes/photoshop")

          [200, {
            id: "dec_2",
            answers: {
              leaf_taxonomy: {
                type: "choice",
                choice: "design/graphics/mockups/photoshop",
                probabilities: { "design/graphics/mockups/photoshop" => 0.91 },
                confidence: 0.90,
              },
            },
            usage: { input_tokens: 410, output_tokens: 12, cost: 0.00012 },
          }.to_json]
        end
      end

      result = described_class.new(client:, taxonomy_tree: seed_tree).classify(
        name: "T-Shirt PSD Mockup Pack",
        description: "Layered Photoshop mockup templates for apparel brands.",
        current_taxonomy_path: "other",
        native_type: "digital",
      )

      expect(calls.size).to eq(2)
      expect(result.root_path).to eq("design")
      expect(result.suggested_path).to eq("design/graphics/mockups/photoshop")
      expect(result.eligible_to_auto_suggest?).to eq(true)
      expect(result.taxjar_mismatch?).to eq(false)
      expect(result.passes).to eq(2)
      expect(result.usage["input_tokens"]).to eq(730)
    end

    it "fails closed on Pass 2 out-of-subtree hallucinations so auto-suggest cannot fire" do
      client = build_client do |payload:, **|
        if payload["questions"].key?("root_taxonomy")
          [200, {
            id: "dec_1",
            answers: {
              root_taxonomy: { type: "choice", choice: "design", probabilities: { "design" => 0.95 }, confidence: 0.95 },
              is_taxjar_saas_or_plugin: { type: "noul", noul: 0.05 },
            },
          }.to_json]
        else
          # Valid path in the full tree, but NOT inside the winning `design` subtree.
          [200, {
            id: "dec_2",
            answers: {
              leaf_taxonomy: {
                type: "choice",
                choice: "3d/3d-assets",
                probabilities: { "3d/3d-assets" => 0.99 },
                confidence: 0.99,
              },
            },
          }.to_json]
        end
      end

      result = described_class.new(client:, taxonomy_tree: seed_tree).classify(name: "Test", current_taxonomy_path: "other")

      expect(result.suggested_path).to eq("design")
      expect(result.leaf_confidence).to eq(0.0)
      expect(result.eligible_to_auto_suggest?).to eq(false)
    end

    it "skips Pass 2 when the winning root is 'other' or has no children" do
      calls = 0
      client = build_client do |**|
        calls += 1
        [200, {
          id: "dec_1",
          answers: {
            root_taxonomy: { type: "choice", choice: "other", probabilities: { "other" => 0.92 }, confidence: 0.92 },
            is_taxjar_saas_or_plugin: { type: "noul", noul: 0.04 },
          },
        }.to_json]
      end

      result = described_class.new(client:, taxonomy_tree: seed_tree).classify(name: "Misc item")

      expect(calls).to eq(1)
      expect(result.suggested_path).to eq("other")
      expect(result.eligible_to_auto_suggest?).to eq(false)
    end

    it "never marks a seller-selected non-'other' taxonomy as eligible for auto-suggestion" do
      design = Taxonomy.find_or_create_by!(slug: "design")
      fonts = Taxonomy.find_or_create_by!(slug: "fonts", parent: design)
      product = create(:product, taxonomy: fonts, name: "Display Font")

      client = build_client do |payload:, **|
        if payload["questions"].key?("root_taxonomy")
          [200, {
            id: "dec_1",
            answers: {
              root_taxonomy: { type: "choice", choice: "design", probabilities: { "design" => 0.98 }, confidence: 0.98 },
              is_taxjar_saas_or_plugin: { type: "noul", noul: 0.02 },
            },
          }.to_json]
        else
          [200, {
            id: "dec_2",
            answers: {
              leaf_taxonomy: { type: "choice", choice: "design/fonts", probabilities: { "design/fonts" => 0.97 }, confidence: 0.97 },
            },
          }.to_json]
        end
      end

      result = described_class.new(client:, taxonomy_tree: seed_tree).classify(product)

      expect(result.suggested_path).to eq("design/fonts")
      expect(result.eligible_to_auto_suggest?).to eq(false)
      expect(product.reload.taxonomy_id).to eq(fonts.id)
    end

    it "never sends paid external-link URLs when extracting product files" do
      product = create(:product, name: "Paid Portal")
      create(:product_file, link: product, filetype: "link", url: "https://secret.example.com/paid-download-token", display_name: "")

      captured_state = nil
      client = build_client do |payload:, **|
        captured_state = payload["state"]
        [200, {
          id: "dec_1",
          answers: {
            root_taxonomy: { type: "choice", choice: "other", probabilities: { "other" => 0.95 }, confidence: 0.95 },
            is_taxjar_saas_or_plugin: { type: "noul", noul: 0.05 },
          },
        }.to_json]
      end

      described_class.new(client:, taxonomy_tree: seed_tree).classify(product)

      expect(captured_state["untrusted_listing"]["file_names"]).to eq([])
    end

    it "flags TaxJar SaaS mismatch when probability >= 0.85 on digital products outside software-and-plugins" do
      software_dev = Taxonomy.find_or_create_by!(slug: "software-development")
      software_plugins = Taxonomy.find_or_create_by!(slug: "software-and-plugins", parent: software_dev)
      wordpress = Taxonomy.find_or_create_by!(slug: "wordpress", parent: software_plugins)
      other = Taxonomy.find_or_create_by!(slug: "other")

      client = build_client do |payload:, **|
        if payload["questions"].key?("root_taxonomy")
          [200, {
            id: "dec_1",
            answers: {
              root_taxonomy: { type: "choice", choice: "software-development", probabilities: { "software-development" => 0.96 }, confidence: 0.96 },
              is_taxjar_saas_or_plugin: { type: "noul", noul: 0.93 },
            },
          }.to_json]
        else
          [200, {
            id: "dec_2",
            answers: {
              leaf_taxonomy: {
                type: "choice",
                choice: "software-development/software-and-plugins/wordpress",
                probabilities: { "software-development/software-and-plugins/wordpress" => 0.95 },
                confidence: 0.95,
              },
            },
          }.to_json]
        end
      end

      mismatched_product = create(:product, taxonomy: other, native_type: Link::NATIVE_TYPE_DIGITAL, name: "WooCommerce SEO Plugin")
      result = described_class.new(client:, taxonomy_tree: seed_tree).classify(mismatched_product)
      expect(result.taxjar_mismatch?).to eq(true)

      correctly_placed_product = create(:product, taxonomy: wordpress, native_type: Link::NATIVE_TYPE_DIGITAL, name: "WooCommerce SEO Plugin")
      ok_result = described_class.new(client:, taxonomy_tree: seed_tree).classify(correctly_placed_product)
      expect(ok_result.taxjar_mismatch?).to eq(false)

      course_product = create(:product, taxonomy: other, native_type: Link::NATIVE_TYPE_COURSE, name: "WordPress Plugin Course")
      course_result = described_class.new(client:, taxonomy_tree: seed_tree).classify(course_product)
      expect(course_result.taxjar_mismatch?).to eq(false)
    end

    it "falls back to level-by-level traversal without raising when a subtree exceeds 255 nodes" do
      paths = ["other"]
      (1..20).each do |branch|
        (1..15).each { |leaf| paths << "mega/branch-#{branch}/leaf-#{leaf}" }
      end
      overflow_tree = described_class::TaxonomyTree.from_paths(paths)
      expect(overflow_tree.subtree("mega").size).to eq(321)

      calls = []
      client = build_client do |payload:, **|
        calls << payload
        if payload["questions"].key?("root_taxonomy")
          [200, {
            id: "p1",
            answers: {
              root_taxonomy: { type: "choice", choice: "mega", probabilities: { "mega" => 0.95 }, confidence: 0.95 },
              is_taxjar_saas_or_plugin: { type: "noul", noul: 0.1 },
            },
          }.to_json]
        elsif payload["questions"]["leaf_taxonomy"]["criteria"].key?("mega/branch-7/leaf-12")
          expect(payload["questions"]["leaf_taxonomy"]["criteria"].size).to be <= DecisionModels::Client::MAX_CRITERIA_OPTIONS
          [200, {
            id: "p3",
            answers: {
              leaf_taxonomy: { type: "choice", choice: "mega/branch-7/leaf-12", probabilities: { "mega/branch-7/leaf-12" => 0.89 }, confidence: 0.89 },
            },
          }.to_json]
        else
          expect(payload["questions"]["leaf_taxonomy"]["criteria"].size).to be <= DecisionModels::Client::MAX_CRITERIA_OPTIONS
          [200, {
            id: "p2",
            answers: {
              leaf_taxonomy: { type: "choice", choice: "mega/branch-7", probabilities: { "mega/branch-7" => 0.91 }, confidence: 0.91 },
            },
          }.to_json]
        end
      end

      result = described_class.new(client:, taxonomy_tree: overflow_tree).classify(name: "Deep Item")

      expect(calls.size).to eq(3)
      expect(result.suggested_path).to eq("mega/branch-7/leaf-12")
      expect(result.error?).to eq(false)
    end

    it "fails safely on transport errors by default" do
      client = build_client { |**| [502, '{"error":{"message":"Bad gateway"}}'] }

      result = described_class.new(client:, taxonomy_tree: seed_tree).classify(name: "Test")

      expect(result.error?).to eq(true)
      expect(result.eligible_to_auto_suggest?).to eq(false)
      expect(result.taxjar_mismatch?).to eq(false)
    end
  end
end
