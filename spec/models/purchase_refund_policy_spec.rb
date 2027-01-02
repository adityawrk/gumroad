# frozen_string_literal: true

require "spec_helper"

describe PurchaseRefundPolicy do
  it { is_expected.to have_one(:link).through(:purchase) }
  it { is_expected.to have_one(:product_refund_policy).through(:link) }

  describe "validations" do
    it "validates presence" do
      refund_policy = PurchaseRefundPolicy.new

      expect(refund_policy.valid?).to be false
      expect(refund_policy.errors.details[:purchase].first[:error]).to eq :blank
      expect(refund_policy.errors.details[:title].first[:error]).to eq :blank
    end

    describe "max_refund_period_in_days validation" do
      let(:purchase) { create(:purchase) }

      context "when created after MAX_REFUND_PERIOD_IN_DAYS_INTRODUCED_ON" do
        before do
          travel_to PurchaseRefundPolicy::MAX_REFUND_PERIOD_IN_DAYS_INTRODUCED_ON + 1.day
        end

        after do
          travel_back
        end

        it "requires max_refund_period_in_days to be present" do
          refund_policy = build(:purchase_refund_policy, purchase:, title: "30-day money back guarantee", max_refund_period_in_days: nil)

          expect(refund_policy.valid?).to be false
          expect(refund_policy.errors.details[:max_refund_period_in_days].first[:error]).to eq :blank
        end

        it "allows valid max_refund_period_in_days values" do
          refund_policy = build(:purchase_refund_policy, purchase:, title: "30-day money back guarantee", max_refund_period_in_days: 30)

          expect(refund_policy.valid?).to be true
        end
      end

      context "when created before MAX_REFUND_PERIOD_IN_DAYS_INTRODUCED_ON" do
        before do
          travel_to PurchaseRefundPolicy::MAX_REFUND_PERIOD_IN_DAYS_INTRODUCED_ON - 1.day
        end

        after do
          travel_back
        end

        it "does not require max_refund_period_in_days to be present" do
          refund_policy = build(:purchase_refund_policy, purchase:, title: "30-day money back guarantee", max_refund_period_in_days: nil)

          expect(refund_policy.valid?).to be true
        end

        it "allows max_refund_period_in_days to be nil" do
          refund_policy = build(:purchase_refund_policy, purchase:, title: "30-day money back guarantee", max_refund_period_in_days: nil)

          expect(refund_policy.valid?).to be true
        end
      end

      context "when created_at is nil (new record)" do
        it "requires max_refund_period_in_days to be present" do
          refund_policy = build(:purchase_refund_policy, purchase:, title: "30-day money back guarantee", max_refund_period_in_days: nil)

          expect(refund_policy.valid?).to be false
          expect(refund_policy.errors.details[:max_refund_period_in_days].first[:error]).to eq :blank
        end
      end
    end
  end

  describe "stripped_fields" do
    let(:purchase) { create(:purchase) }

    it "strips leading and trailing spaces for title and fine_print" do
      refund_policy = PurchaseRefundPolicy.new(purchase:, title: "  Refund policy  ", fine_print: "  This is a product-level refund policy  ")
      refund_policy.validate

      expect(refund_policy.title).to eq "Refund policy"
      expect(refund_policy.fine_print).to eq "This is a product-level refund policy"
    end

    it "nullifies fine_print" do
      refund_policy = create(:product_refund_policy, fine_print: "")

      expect(refund_policy.fine_print).to be_nil
    end
  end

  describe "product_refund_policy helper methods" do
    let(:product) { create(:product) }
    let(:product_refund_policy) { create(:product_refund_policy, product:) }
    let(:purchase) { create(:purchase, link: product) }


    describe "#different_than_product_refund_policy?" do
      context "when no product refund policy exists" do
        let(:refund_policy) do
          purchase.create_purchase_refund_policy!(
            title: "30-day money back guarantee",
            fine_print: "This is a purchase-level refund policy",
            max_refund_period_in_days: 30
          )
        end

        it "returns true" do
          expect(refund_policy.different_than_product_refund_policy?).to be true
        end
      end

      context "when max_refund_period_in_days is present" do
        let(:product_refund_policy) { create(:product_refund_policy, product:, max_refund_period_in_days: 30) }

        before do
          product.update!(product_refund_policy:)
        end

        context "when max_refund_period_in_days matches product refund policy" do
          let(:refund_policy) do
            purchase.create_purchase_refund_policy!(
              title: "Different title",
              fine_print: "Different fine print",
              max_refund_period_in_days: 30
            )
          end

          it "returns false" do
            expect(refund_policy.different_than_product_refund_policy?).to be false
          end
        end

        context "when max_refund_period_in_days differs from product refund policy" do
          let(:refund_policy) do
            purchase.create_purchase_refund_policy!(
              title: "Same title",
              fine_print: "Same fine print",
              max_refund_period_in_days: 14
            )
          end

          it "returns true" do
            expect(refund_policy.different_than_product_refund_policy?).to be true
          end
        end
      end

      context "when max_refund_period_in_days is not present" do
        let(:product_refund_policy) { create(:product_refund_policy, product:, title: "30-day money back guarantee") }

        before do
          product.update!(product_refund_policy:)
        end

        context "when title matches product refund policy title" do
          let(:refund_policy) do
            build(
              :purchase_refund_policy,
              purchase:,
              title: "30-day money back guarantee",
              fine_print: "Different fine print",
              max_refund_period_in_days: nil
            )
          end

          it "returns false" do
            expect(refund_policy.different_than_product_refund_policy?).to be false
          end
        end

        context "when title differs from product refund policy title" do
          let(:refund_policy) do
            build(
              :purchase_refund_policy,
              purchase:,
              title: "Custom Refund Policy",
              fine_print: "Same fine print",
              max_refund_period_in_days: nil
            )
          end

          it "returns true" do
            expect(refund_policy.different_than_product_refund_policy?).to be true
          end
        end
      end
    end
  end

  describe "#determine_max_refund_period_in_days" do
    it "routes fallback classification through OpenRouter with the Luna model" do
      refund_policy = build(:purchase_refund_policy, title: "Refunds within fourteen days", max_refund_period_in_days: nil)
      allow(GlobalConfig).to receive(:get).with("OPENROUTER_API_KEY").and_return("sk-or-test")
      client = instance_double(OpenAI::Client)
      expect(OpenAI::Client).to receive(:new).with(
        access_token: "sk-or-test",
        uri_base: RefundPolicy::OPENROUTER_URI_BASE,
      ).and_return(client)
      expect(client).to receive(:chat).with(
        parameters: hash_including(model: RefundPolicy::FINE_PRINT_CLASSIFICATION_MODEL)
      ).and_return({ "choices" => [{ "message" => { "content" => "14" } }] })

      expect(refund_policy.determine_max_refund_period_in_days).to eq(14)
    end

    context "when decision_model_refund_policy feature flag is enabled" do
      let(:decision_client) { instance_double(DecisionModels::Client) }

      before do
        Feature.activate(RefundPolicy::DECISION_MODEL_FEATURE)
        allow(DecisionModels::Client).to receive(:new).with(timeout: 3, open_timeout: 2).and_return(decision_client)
      end

      def decision_period_response(selection:, confidence:)
        DecisionModels::Response.new(
          raw: {
            "id" => "dec_pur_1",
            "model" => "typesafe/jev-1.16",
            "answers" => {
              "implied_max_refund_period_days" => {
                "type" => "choice",
                "choice" => selection,
                "probabilities" => { selection => confidence },
                "confidence" => confidence,
              },
            },
          },
          latency_ms: 40.0,
        )
      end

      it "routes fallback classification through DecisionClassifier and returns integer periods including 0" do
        refund_policy = build(:purchase_refund_policy, title: "Refunds within fourteen days", max_refund_period_in_days: nil)
        expect(OpenAI::Client).not_to receive(:new)
        expect(decision_client).to receive(:decide).once.and_return(decision_period_response(selection: "14", confidence: 0.94))

        expect(refund_policy.determine_max_refund_period_in_days).to eq(14)

        no_refunds_policy = build(:purchase_refund_policy, title: "Custom digital policy", fine_print: "All sales are final.", max_refund_period_in_days: nil)
        expect(decision_client).to receive(:decide).once.and_return(decision_period_response(selection: "0", confidence: 0.96))

        expect(no_refunds_policy.determine_max_refund_period_in_days).to eq(0)
      end

      it "returns nil when DecisionClassifier returns uncertain or low confidence" do
        refund_policy = build(:purchase_refund_policy, title: "Custom flexible returns", max_refund_period_in_days: nil)
        allow(decision_client).to receive(:decide).and_return(decision_period_response(selection: "30", confidence: 0.60))

        expect(refund_policy.determine_max_refund_period_in_days).to be_nil
      end

      it "short-circuits via previous policy, title regex, and exact title match without calling DecisionClassifier" do
        expect(decision_client).not_to receive(:decide)

        product = create(:product)
        create(:product_refund_policy, product:, max_refund_period_in_days: 7)
        purchase = create(:purchase, link: product)
        from_product = build(:purchase_refund_policy, purchase:, title: "7-day money back guarantee", max_refund_period_in_days: nil)
        expect(from_product.determine_max_refund_period_in_days).to eq(7)

        regex_policy = build(:purchase_refund_policy, title: "No refunds on this item", max_refund_period_in_days: nil)
        expect(regex_policy.determine_max_refund_period_in_days).to eq(0)

        exact_policy = build(:purchase_refund_policy, title: "30-day money back guarantee", max_refund_period_in_days: nil)
        expect(exact_policy.determine_max_refund_period_in_days).to eq(30)
      end

      it "handles nil title and rescues unexpected Flipper or runtime errors safely to nil" do
        nil_title_policy = build(:purchase_refund_policy, title: nil, fine_print: "Two weeks money back", max_refund_period_in_days: nil)
        allow(decision_client).to receive(:decide).and_return(decision_period_response(selection: "14", confidence: 0.92))
        expect(nil_title_policy.determine_max_refund_period_in_days).to eq(14)

        failing_policy = build(:purchase_refund_policy, title: "Custom flexible policy", max_refund_period_in_days: nil)
        allow(Feature).to receive(:active?).with(RefundPolicy::DECISION_MODEL_FEATURE, failing_policy.purchase.seller).and_raise(RuntimeError, "redis timeout")
        expect(failing_policy.determine_max_refund_period_in_days).to be_nil
      end

      it "supports per-seller Flipper actor rollout and handles purchase: nil cleanly" do
        Feature.deactivate(RefundPolicy::DECISION_MODEL_FEATURE)
        enabled_policy = build(:purchase_refund_policy, title: "Refunds within fourteen days", max_refund_period_in_days: nil)
        other_policy = build(:purchase_refund_policy, title: "Refunds within fourteen days", max_refund_period_in_days: nil)
        Feature.activate_user(RefundPolicy::DECISION_MODEL_FEATURE, enabled_policy.purchase.seller)

        expect(decision_client).to receive(:decide).once.and_return(decision_period_response(selection: "14", confidence: 0.95))
        expect(enabled_policy.determine_max_refund_period_in_days).to eq(14)

        legacy_client = instance_double(OpenAI::Client)
        expect(OpenAI::Client).to receive(:new).once.and_return(legacy_client)
        expect(legacy_client).to receive(:chat).once.and_return({ "choices" => [{ "message" => { "content" => "7" } }] })
        expect(other_policy.determine_max_refund_period_in_days).to eq(7)

        Feature.activate(RefundPolicy::DECISION_MODEL_FEATURE)
        orphan_policy = PurchaseRefundPolicy.new(purchase: nil, title: "Refunds within seven days", max_refund_period_in_days: nil)
        expect(decision_client).to receive(:decide).once.and_return(decision_period_response(selection: "7", confidence: 0.91))
        expect(orphan_policy.determine_max_refund_period_in_days).to eq(7)
      end
    end
  end
end
