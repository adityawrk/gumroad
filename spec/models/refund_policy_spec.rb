# frozen_string_literal: true

require "spec_helper"

describe RefundPolicy do
  let(:seller) { create(:named_seller) }
  let(:refund_policy) { RefundPolicy.new(seller:, max_refund_period_in_days: 30) }

  describe "fine print no-refunds moderation with decision_model_refund_policy flag" do
    before do
      enable_fine_print_no_refunds_moderation!
      Feature.activate(RefundPolicy::DECISION_MODEL_FEATURE)
    end

    def decision_response(claims_no_refunds:, nullifies: 0.02, injection: 0.01)
      DecisionModels::Response.new(
        raw: {
          "id" => "dec_rp_1",
          "model" => "typesafe/jev-1.16",
          "answers" => {
            "claims_no_refunds" => { "type" => "noul", "noul" => claims_no_refunds },
            "nullifies_guarantee_via_barriers" => { "type" => "noul", "noul" => nullifies },
            "prompt_injection_attempt" => { "type" => "noul", "noul" => injection },
          },
          "usage" => { "input_tokens" => 250, "output_tokens" => 20 },
        },
        latency_ms: 42.0,
      )
    end

    it "routes fine print moderation through DecisionModels::Client instead of OpenAI::Client" do
      expect(OpenAI::Client).not_to receive(:new)
      client = instance_double(DecisionModels::Client)
      expect(DecisionModels::Client).to receive(:new).with(timeout: 3, open_timeout: 2).and_return(client)
      expect(client).to receive(:decide).once.and_return(decision_response(claims_no_refunds: 0.96))

      refund_policy.fine_print = "All sales are final. No refunds."

      expect(refund_policy.valid?).to be(false)
      expect(refund_policy.errors.full_messages).to include("Fine print cannot state that refunds are not allowed")
    end

    it "skips calling the classifier when fine_print exceeds the 3,000-character limit" do
      expect(DecisionModels::Client).not_to receive(:new)
      expect(OpenAI::Client).not_to receive(:new)

      refund_policy.fine_print = "a" * (RefundPolicy::MAX_FINE_PRINT_LENGTH + 1)

      expect(refund_policy.valid?).to be(false)
      expect(refund_policy.errors.details[:fine_print].first[:error]).to eq(:too_long)
    end

    it "allows conditional fine print when probability is below block threshold" do
      client = instance_double(DecisionModels::Client)
      allow(DecisionModels::Client).to receive(:new).with(timeout: 3, open_timeout: 2).and_return(client)
      allow(client).to receive(:decide).and_return(decision_response(claims_no_refunds: 0.05))

      refund_policy.fine_print = "Refunds are only issued for duplicate purchases."

      expect(refund_policy.valid?).to be(true)
    end

    it "logs a structured warning without blocking on review-band or sneaky-barrier signals" do
      client = instance_double(DecisionModels::Client)
      allow(DecisionModels::Client).to receive(:new).with(timeout: 3, open_timeout: 2).and_return(client)
      allow(client).to receive(:decide).and_return(decision_response(claims_no_refunds: 0.25, nullifies: 0.88))

      logged = []
      allow(Rails.logger).to receive(:warn) { |msg| logged << msg }

      refund_policy.fine_print = "Store credit only. 50% restocking fee applies."

      expect(refund_policy.valid?).to be(true)
      expect(logged.any? { |line| line.include?("fine_print_audit") && line.include?("nullifies_guarantee_via_barriers") }).to be(true)
    end

    it "fails open after 2 transport attempts" do
      client = instance_double(DecisionModels::Client)
      allow(DecisionModels::Client).to receive(:new).with(timeout: 3, open_timeout: 2).and_return(client)
      expect(client).to receive(:decide).twice.and_raise(DecisionModels::TransportError, "timeout")

      refund_policy.fine_print = "All sales are final."

      expect(refund_policy.valid?).to be(true)
    end

    it "fails closed when the Decisions API returns an unreadable response" do
      client = instance_double(DecisionModels::Client)
      allow(DecisionModels::Client).to receive(:new).with(timeout: 3, open_timeout: 2).and_return(client)
      expect(client).to receive(:decide).twice.and_raise(DecisionModels::ResponseError, "invalid json")

      refund_policy.fine_print = "Refunds only for duplicate purchases."

      expect(refund_policy.valid?).to be(false)
      expect(refund_policy.errors.full_messages).to include("Fine print cannot state that refunds are not allowed")
    end

    it "notifies ErrorNotifier and fails open without retrying on ModelUnavailableError" do
      client = instance_double(DecisionModels::Client)
      allow(DecisionModels::Client).to receive(:new).with(timeout: 3, open_timeout: 2).and_return(client)
      expect(client).to receive(:decide).once.and_raise(DecisionModels::ModelUnavailableError, "model not found")
      expect(ErrorNotifier).to receive(:notify).with(
        instance_of(DecisionModels::ModelUnavailableError),
        source: "refund_policy_decision_classifier",
        operation: "classify_fine_print",
        policy_id: nil,
      )

      refund_policy.fine_print = "All sales are final."

      expect(refund_policy.valid?).to be(true)
    end

    it "handles seller: nil cleanly when the flag is globally enabled" do
      client = instance_double(DecisionModels::Client)
      allow(DecisionModels::Client).to receive(:new).with(timeout: 3, open_timeout: 2).and_return(client)
      allow(client).to receive(:decide).and_return(decision_response(claims_no_refunds: 0.95))

      policy_without_seller = RefundPolicy.new(seller: nil, max_refund_period_in_days: 30, fine_print: "No refunds.")

      expect(policy_without_seller.valid?).to be(false)
      expect(policy_without_seller.errors.details[:seller].first[:error]).to eq(:blank)
      expect(policy_without_seller.errors.full_messages).to include("Fine print cannot state that refunds are not allowed")
    end

    it "supports per-seller Flipper actor rollout without affecting other sellers" do
      Feature.deactivate(RefundPolicy::DECISION_MODEL_FEATURE)
      other_seller = create(:named_seller)
      Feature.activate_user(RefundPolicy::DECISION_MODEL_FEATURE, seller)

      decision_client = instance_double(DecisionModels::Client)
      expect(DecisionModels::Client).to receive(:new).with(timeout: 3, open_timeout: 2).once.and_return(decision_client)
      expect(decision_client).to receive(:decide).once.and_return(decision_response(claims_no_refunds: 0.96))

      refund_policy.fine_print = "All sales are final."
      expect(refund_policy.valid?).to be(false)

      legacy_client = instance_double(OpenAI::Client)
      expect(OpenAI::Client).to receive(:new).once.and_return(legacy_client)
      expect(legacy_client).to receive(:chat).once.and_return(
        { "choices" => [{ "message" => { "content" => '{"no_refunds": false}' } }] }
      )

      other_policy = RefundPolicy.new(seller: other_seller, max_refund_period_in_days: 30, fine_print: "Refunds for duplicates.")
      expect(other_policy.valid?).to be(true)
    end
  end
end
