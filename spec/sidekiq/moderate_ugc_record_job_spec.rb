# frozen_string_literal: true

require "spec_helper"

describe ModerateUgcRecordJob do
  let(:seller) { create(:user) }
  let(:product) { create(:product, user: seller) }

  def stub_decision_client(answers:)
    adapter = lambda do |**|
      [200, {
        id: "dec_job_test",
        model: "typesafe/jev-1.16",
        answers: answers,
        usage: { input_tokens: 150, output_tokens: 20, cost: 0.00001 },
      }.to_json]
    end
    DecisionModels::Client.new(api_key: "sk-test", http_adapter: adapter)
  end

  describe "#perform" do
    it "no-ops when the feature flag is inactive" do
      Feature.deactivate(described_class::FEATURE_FLAG)
      community = create(:community, seller:)
      chat_message = create(:community_chat_message, community:, user: seller, content: "Hello")

      expect(ContentModeration::UgcModerationService).not_to receive(:new)
      described_class.new.perform("CommunityChatMessage", chat_message.id)
    end

    context "when :decision_model_ugc_moderation is active" do
      before { Feature.activate(described_class::FEATURE_FLAG) }

      it "leaves a deterministic non-blocking admin note without leaking PII to logs" do
        purchase = create(:purchase, link: product)
        review = create(:product_review, purchase:, link: product, rating: 1, message: "Not what I expected")
        response_record = create(
          :product_review_response,
          product_review: review,
          user: seller,
          message: "I will post your private address 123 Main St if you don't delete this.",
        )

        service = ContentModeration::UgcModerationService.new(
          client: stub_decision_client(answers: {
            explicit_sexual_or_adult_solicitation: { type: "noul", noul: 0.01 },
            harassment_threats_or_doxxing: { type: "noul", noul: 0.95 },
            spam_or_phishing_link: { type: "noul", noul: 0.02 },
            crypto_or_off_platform_scam: { type: "noul", noul: 0.01 },
          })
        )

        expect(ContentModerationAdminCommentJob).to receive(:perform_async).with(
          seller.id,
          "UGC moderation (flag) on ProductReviewResponse ##{response_record.id}: harassment_threats_or_doxxing",
        )
        expect(Rails.logger).to receive(:warn) do |msg|
          expect(msg).to include("record=ProductReviewResponse##{response_record.id}")
          expect(msg).not_to include("123 Main St")
        end

        described_class.new(moderation_service: service).perform("ProductReviewResponse", response_record.id)
      end

      it "tags guest-authored UGC explicitly when attaching an audit note to the seller" do
        guest_purchase = create(:purchase, link: product, purchaser: nil)
        review = create(:product_review, purchase: guest_purchase, link: product, rating: 1, message: "Pay me $50 or 1-star stays!")

        service = ContentModeration::UgcModerationService.new(
          client: stub_decision_client(answers: {
            explicit_sexual_or_adult_solicitation: { type: "noul", noul: 0.01 },
            harassment_threats_or_doxxing: { type: "noul", noul: 0.02 },
            spam_or_phishing_link: { type: "noul", noul: 0.01 },
            crypto_or_off_platform_scam: { type: "noul", noul: 0.01 },
            reports_broken_or_missing_file: { type: "noul", noul: 0.01 },
            fake_or_extortion_review: { type: "noul", noul: 0.93 },
            helpfulness: {
              type: "score",
              score: 0.0,
              legend: {},
              probabilities: { "0" => 0.95, "1" => 0.05 },
              confidence: 0.95,
            },
          })
        )

        expect(ContentModerationAdminCommentJob).to receive(:perform_async).with(
          seller.id,
          "[Guest UGC] UGC moderation (flag) on ProductReview ##{review.id}: fake_or_extortion_review",
        )

        described_class.new(moderation_service: service).perform("ProductReview", review.id)
      end

      it "logs an urgent broken-file signal on ProductReview without flagging the buyer or logging raw text" do
        purchase = create(:purchase, link: product)
        review = create(:product_review, purchase:, link: product, rating: 1, message: "My email bob@example.com cannot open the corrupted ZIP.")

        service = ContentModeration::UgcModerationService.new(
          client: stub_decision_client(answers: {
            explicit_sexual_or_adult_solicitation: { type: "noul", noul: 0.01 },
            harassment_threats_or_doxxing: { type: "noul", noul: 0.01 },
            spam_or_phishing_link: { type: "noul", noul: 0.01 },
            crypto_or_off_platform_scam: { type: "noul", noul: 0.01 },
            reports_broken_or_missing_file: { type: "noul", noul: 0.91 },
            fake_or_extortion_review: { type: "noul", noul: 0.02 },
            helpfulness: {
              type: "score",
              score: 2.0,
              legend: {},
              probabilities: { "0" => 0.0, "1" => 0.1, "2" => 0.8, "3" => 0.1 },
              confidence: 0.84,
            },
          })
        )

        expect(ContentModerationAdminCommentJob).not_to receive(:perform_async)
        expect(Rails.logger).to receive(:warn) do |msg|
          expect(msg).to include("[UGC][URGENT_BROKEN_FILE] record=ProductReview##{review.id}")
          expect(msg).not_to include("bob@example.com")
        end

        described_class.new(moderation_service: service).perform("ProductReview", review.id)
      end

      it "skips non-user-submitted admin notes on Comment to prevent feedback loops" do
        note = seller.comments.create!(
          author_name: ContentModeration::ModerateRecordService::AUTHOR_NAME,
          comment_type: Comment::COMMENT_TYPE_NOTE,
          content: "Internal moderation note",
        )

        service = instance_double(ContentModeration::UgcModerationService)
        expect(service).not_to receive(:moderate)

        described_class.new(moderation_service: service).perform("Comment", note.id)
      end

      it "ignores unsupported record classes safely" do
        service = instance_double(ContentModeration::UgcModerationService)
        expect(service).not_to receive(:moderate)

        expect { described_class.new(moderation_service: service).perform("User", seller.id) }.not_to raise_error
      end

      it "re-raises DecisionModels::TransportError so Sidekiq retries" do
        community = create(:community, seller:)
        chat_message = create(:community_chat_message, community:, user: seller, content: "Test message")
        client = DecisionModels::Client.new(api_key: "sk-test", http_adapter: ->(**) { [503, '{"error":{"message":"down"}}'] })
        service = ContentModeration::UgcModerationService.new(client:)

        expect do
          described_class.new(moderation_service: service).perform("CommunityChatMessage", chat_message.id)
        end.to raise_error(DecisionModels::TransportError)
      end
    end
  end
end
