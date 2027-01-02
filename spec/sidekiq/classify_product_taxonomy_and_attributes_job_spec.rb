# frozen_string_literal: true

require "spec_helper"

describe ClassifyProductTaxonomyAndAttributesJob do
  let(:software_dev) { Taxonomy.find_or_create_by!(slug: "software-development") }
  let(:other_taxonomy) { Taxonomy.find_or_create_by!(slug: "other") }

  before do
    TaxonomyAttribute.where(taxonomy: software_dev).delete_all
    TaxonomyAttributeDefinitions::DEFINITIONS["software-development"].each do |defn|
      TaxonomyAttribute.create!(
        taxonomy: software_dev,
        name: defn[:name],
        label: defn[:label],
        value_type: defn[:value_type],
        values: defn[:values],
        position: defn[:position],
      )
    end
  end

  describe "#perform" do
    it "no-ops when the feature flag is disabled" do
      product = create(:product, taxonomy: software_dev)
      expect(DecisionModels::Client).not_to receive(:new)

      expect(described_class.new.perform(product.id)).to be_nil
    end

    it "records per-product TaxJar audit notes on link.user.comments and saves inferred attributes without overwriting seller values" do
      Feature.activate(described_class::FEATURE_FLAG)
      seller = create(:user)
      product = create(
        :product,
        user: seller,
        taxonomy: software_dev,
        native_type: Link::NATIVE_TYPE_DIGITAL,
        name: "Stripe CLI Helper Plugin",
        description: "TypeScript VS Code plugin with full source code and commercial license.",
      )
      product.save_taxonomy_attribute_values("license" => "Personal")

      adapter = lambda do |payload:, **|
        if payload["questions"].key?("root_taxonomy")
          [200, {
            id: "t1",
            answers: {
              root_taxonomy: { type: "choice", choice: "software-development", probabilities: { "software-development" => 0.96 }, confidence: 0.96 },
              is_taxjar_saas_or_plugin: { type: "noul", noul: 0.94 },
            },
          }.to_json]
        elsif payload["questions"].key?("leaf_taxonomy")
          [200, {
            id: "t2",
            answers: {
              leaf_taxonomy: {
                type: "choice",
                choice: "software-development/software-and-plugins",
                probabilities: { "software-development/software-and-plugins" => 0.93 },
                confidence: 0.93,
              },
            },
          }.to_json]
        else
          [200, {
            id: "a1",
            answers: {
              product_type: { type: "choice", choice: "Plugin/Extension", probabilities: { "Plugin/Extension" => 0.95 }, confidence: 0.94 },
              language: { type: "choice", choice: "TypeScript", probabilities: { "TypeScript" => 0.96 }, confidence: 0.95 },
              framework: { type: "choice", choice: "unknown", probabilities: { "unknown" => 0.90 }, confidence: 0.90 },
              includes_source: { type: "noul", noul: 0.92 },
              license: { type: "choice", choice: "Commercial", probabilities: { "Commercial" => 0.91 }, confidence: 0.90 },
            },
          }.to_json]
        end
      end

      allow(DecisionModels::Client).to receive(:new).and_return(DecisionModels::Client.new(api_key: "sk-test", http_adapter: adapter))

      expect do
        described_class.new.perform(product.id)
      end.to change { seller.reload.comments.with_type_note.count }.by(1)

      note = seller.comments.with_type_note.last
      expect(note.author_name).to eq(ContentModeration::ModerateRecordService::AUTHOR_NAME)
      expect(note.content).to start_with("TaxJar SaaS audit for Product ##{product.id} ")

      # Deduplicates repeated audit notes for the same product within the dedup window.
      expect do
        described_class.new.perform(product.id)
      end.not_to change { seller.reload.comments.with_type_note.count }

      # Does not suppress audit notes for a second mismatched product of the same seller.
      second_product = create(:product, user: seller, taxonomy: other_taxonomy, native_type: Link::NATIVE_TYPE_DIGITAL, name: "Second SaaS Plugin")
      expect do
        described_class.new.perform(second_product.id)
      end.to change { seller.reload.comments.with_type_note.count }.by(1)

      product.reload
      expect(product.taxonomy_id).to eq(software_dev.id)
      expect(product.seller_taxonomy_attribute_values).to eq("license" => "Personal")
      expect(product.inferred_taxonomy_attribute_values).to eq(
        "product_type" => "Plugin/Extension",
        "language" => "TypeScript",
        "includes_source" => "true",
        "license" => "Commercial",
      )
      expect(product.taxonomy_attribute_values["license"]).to eq("Personal")
    end

    it "skips unpublished/draft products" do
      Feature.activate(described_class::FEATURE_FLAG)
      draft_product = create(:product, draft: true, purchase_disabled_at: Time.current, taxonomy: other_taxonomy)
      expect(DecisionModels::Client).not_to receive(:new)

      expect(described_class.new.perform(draft_product.id)).to be_nil
    end
  end

  describe "Product::Taxonomies lifecycle enqueueing" do
    it "enqueues the job on name/description/taxonomy changes only when the feature flag is active" do
      product = create(:product, taxonomy: other_taxonomy)
      expect(described_class.jobs).to be_empty

      Feature.activate(described_class::FEATURE_FLAG)
      product.update!(name: "Updated Software Tool Name")

      expect(described_class).to have_enqueued_sidekiq_job(product.id)
    end
  end
end
