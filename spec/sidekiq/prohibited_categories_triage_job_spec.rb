# frozen_string_literal: true

require "spec_helper"

describe ProhibitedCategoriesTriageJob do
  let(:seller) { create(:user) }
  let(:product) { create(:product, user: seller, name: "Published Digital Guide", description: "Clean guide") }
  let(:allow_result) do
    ContentModeration::ProhibitedCategoriesTriageService::TriageResult.new(
      action: :allow,
      matched_categories: [],
      top_category: nil,
      top_probability: 0.01,
      model: "typesafe/jev-1.16",
      latency_ms: 42.0,
      usage: {},
      shadow_mode: false,
      admin_comment_recorded: false,
      error: nil,
    )
  end

  before do
    Feature.activate(:decision_model_prohibited_triage)
    allow(ContentModeration::ProhibitedCategoriesTriageService).to receive(:call).and_return(allow_result)
  end

  it "configures low queue, retry 3, and until_executing lock" do
    expect(described_class.sidekiq_options["queue"]).to eq(:low)
    expect(described_class.sidekiq_options["retry"]).to eq(3)
    expect(described_class.sidekiq_options["lock"]).to eq(:until_executing)
  end

  it "does nothing when the feature flag is inactive" do
    Feature.deactivate(:decision_model_prohibited_triage)

    described_class.new.perform(product.id)

    expect(ContentModeration::ProhibitedCategoriesTriageService).not_to have_received(:call)
  end

  it "runs triage for published products including VIP and verified sellers using primary role" do
    seller.update!(verified: true)
    allow_any_instance_of(User).to receive(:vip_creator?).and_return(true)
    expect(ApplicationRecord).to receive(:connected_to).with(role: :writing).and_call_original

    described_class.new.perform(product.id)

    expect(ContentModeration::ProhibitedCategoriesTriageService)
      .to have_received(:call)
      .with(have_attributes(id: product.id), raise_on_transport_error: true)
  end

  it "skips deleted, draft, and unpublished products" do
    deleted_product = create(:product, user: seller, deleted_at: Time.current)
    draft_product = create(:product, user: seller, draft: true)
    unpublished_product = create(:product, user: seller, purchase_disabled_at: Time.current)

    [deleted_product, draft_product, unpublished_product].each do |skipped|
      described_class.new.perform(skipped.id)
    end

    expect(ContentModeration::ProhibitedCategoriesTriageService).not_to have_received(:call)
  end

  it "skips missing product ids cleanly" do
    missing_id = Link.maximum(:id).to_i + 10_000

    expect { described_class.new.perform(missing_id) }.not_to raise_error
    expect(ContentModeration::ProhibitedCategoriesTriageService).not_to have_received(:call)
  end

  it "lets DecisionModels::TransportError propagate for Sidekiq retry" do
    allow(ContentModeration::ProhibitedCategoriesTriageService).to receive(:call)
      .and_raise(DecisionModels::TransportError, "Net::ReadTimeout")

    expect { described_class.new.perform(product.id) }.to raise_error(DecisionModels::TransportError)
  end

  describe "Product::ProhibitedTriage callbacks" do
    before do
      product
      ProhibitedCategoriesTriageJob.jobs.clear
    end

    it "enqueues when a published product's name or description changes, including for verified sellers" do
      seller.update!(verified: true)
      ProhibitedCategoriesTriageJob.jobs.clear

      product.update!(name: "Updated Published Title")

      expect(ProhibitedCategoriesTriageJob).to have_enqueued_sidekiq_job(product.id)
    end

    it "enqueues when a draft product is published" do
      draft = create(:product, user: seller, draft: true)
      ProhibitedCategoriesTriageJob.jobs.clear

      draft.update!(draft: false)

      expect(ProhibitedCategoriesTriageJob).to have_enqueued_sidekiq_job(draft.id)
    end

    it "does not enqueue when editing a draft product or changing non-content Link columns" do
      draft = create(:product, user: seller, draft: true)
      ProhibitedCategoriesTriageJob.jobs.clear

      draft.update!(name: "Still a draft")
      product.update!(max_purchase_count: 50)

      expect(ProhibitedCategoriesTriageJob.jobs).to be_empty
    end

    it "rescues Redis transport errors after commit without failing the product save" do
      allow(ProhibitedCategoriesTriageJob).to receive(:perform_async).and_raise(Redis::CannotConnectError, "Redis down")
      allow(ErrorNotifier).to receive(:notify)

      expect { product.update!(name: "Still Saves Cleanly") }.not_to raise_error
      expect(product.reload.name).to eq("Still Saves Cleanly")
      expect(ErrorNotifier).to have_received(:notify).with(instance_of(Redis::CannotConnectError), product_id: product.id)
    end
  end
end
