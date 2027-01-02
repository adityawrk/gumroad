# frozen_string_literal: true

require "spec_helper"

describe ContentModerationAdminCommentJob do
  let(:seller) { create(:user) }
  let(:content) { "Content moderation blocked publish of Post #123 (Title): spam: repetitive CTAs" }

  describe "#perform" do
    it "creates a moderation note on the user" do
      expect do
        described_class.new.perform(seller.id, content)
      end.to change { seller.reload.comments.count }.by(1)

      comment = seller.comments.last
      expect(comment.comment_type).to eq(Comment::COMMENT_TYPE_NOTE)
      expect(comment.author_name).to eq(ContentModeration::ModerateRecordService::AUTHOR_NAME)
      expect(comment.content).to eq(content)
    end

    it "does not duplicate an identical note within the dedup window" do
      described_class.new.perform(seller.id, content)

      expect do
        described_class.new.perform(seller.id, content)
      end.not_to change { seller.reload.comments.count }
    end

    it "creates a fresh note once the dedup window has elapsed" do
      described_class.new.perform(seller.id, content)

      travel_to(ContentModeration::ModerateRecordService::ADMIN_COMMENT_DEDUP_WINDOW.from_now + 1.second) do
        expect do
          described_class.new.perform(seller.id, content)
        end.to change { seller.reload.comments.count }.by(1)
      end
    end

    it "creates separate notes for different contents within the window" do
      described_class.new.perform(seller.id, content)

      expect do
        described_class.new.perform(seller.id, "#{content} (different)")
      end.to change { seller.reload.comments.count }.by(1)
    end

    it "no-ops when the user no longer exists" do
      expect do
        described_class.new.perform(-1, content)
      end.not_to change { Comment.count }
    end

    context "with async rationale_context from DecisionPromptStrategy" do
      let(:openai_client) { instance_double(OpenAI::Client) }
      let(:rationale_context) do
        {
          "entity_type" => "product",
          "blocked" => true,
          "primary_violation" => "spam",
          "reasons" => ["spam: decision p=0.92"],
          "scores" => { "spam" => 0.92 },
          "text_excerpt" => "BUY NOW BUY NOW BUY NOW",
        }
      end

      before do
        allow(GlobalConfig).to receive(:get).and_call_original
        allow(GlobalConfig).to receive(:get).with("OPENAI_ACCESS_TOKEN").and_return("test-key")
        allow(OpenAI::Client).to receive(:new).with(access_token: "test-key", request_timeout: 10).and_return(openai_client)
      end

      it "appends a 1-2 sentence rationale from gpt-6-luna to the admin note" do
        allow(openai_client).to receive(:chat).and_return(
          { "choices" => [{ "message" => { "content" => "The listing repeats the same call-to-action with no product details." } }] }
        )

        described_class.new.perform(seller.id, content, rationale_context)

        comment = seller.reload.comments.last
        expect(comment.content).to eq(
          "#{content}\nRationale: The listing repeats the same call-to-action with no product details."
        )
        expect(openai_client).to have_received(:chat).with(
          parameters: hash_including(model: "gpt-6-luna", reasoning_effort: "none", temperature: 0.1)
        )
      end

      it "dedups against an earlier enriched note BEFORE calling OpenAI" do
        allow(openai_client).to receive(:chat).and_return(
          { "choices" => [{ "message" => { "content" => "Repeated CTA spam." } }] }
        )

        described_class.new.perform(seller.id, content, rationale_context)

        expect do
          described_class.new.perform(seller.id, content, rationale_context)
        end.not_to change { seller.reload.comments.count }
        expect(openai_client).to have_received(:chat).once
      end

      it "fails open to the original content when OpenAI raises an error" do
        allow(openai_client).to receive(:chat).and_raise(Faraday::TimeoutError, "execution expired")

        expect do
          described_class.new.perform(seller.id, content, rationale_context)
        end.to change { seller.reload.comments.count }.by(1)

        expect(seller.comments.last.content).to eq(content)
      end

      it "skips OpenAI and saves original content when OPENAI_ACCESS_TOKEN is blank" do
        allow(GlobalConfig).to receive(:get).with("OPENAI_ACCESS_TOKEN").and_return(nil)

        expect do
          described_class.new.perform(seller.id, content, rationale_context)
        end.to change { seller.reload.comments.count }.by(1)

        expect(seller.comments.last.content).to eq(content)
        expect(OpenAI::Client).not_to have_received(:new)
      end

      it "scopes Sidekiq unique lock_args to [user_id, content], ignoring rationale_context jitter" do
        expect(described_class.lock_args([seller.id, content, { "scores" => { "spam" => 0.9101 } }]))
          .to eq([seller.id, content])
      end

      it "escapes SQL LIKE wildcards when deduping enriched notes" do
        allow(openai_client).to receive(:chat).and_return(
          { "choices" => [{ "message" => { "content" => "Promotional spam." } }] }
        )

        wildcard_content = "Content moderation blocked publish of Product #1 (100% off): spam: decision p=0.92"
        other_content = "Content moderation blocked publish of Product #1 (1000 off): spam: decision p=0.92"

        described_class.new.perform(seller.id, other_content, rationale_context)
        expect do
          described_class.new.perform(seller.id, wildcard_content, rationale_context)
        end.to change { seller.reload.comments.count }.by(1)
      end

      it "clamps enriched notes to Comment's 10,000-character limit and normalizes extra newlines before dedup" do
        allow(openai_client).to receive(:chat).and_return(
          { "choices" => [{ "message" => { "content" => "R" * 400 } }] }
        )

        long_content = "Content moderation blocked publish: #{"a" * 9_900}"
        described_class.new.perform(seller.id, long_content, rationale_context)
        expect(seller.reload.comments.last.content.length).to be <= 10_000

        multiline = "Content moderation blocked publish:\n\n\n\nspam: decision p=0.92"
        described_class.new.perform(seller.id, multiline, rationale_context)
        expect do
          described_class.new.perform(seller.id, multiline, rationale_context)
        end.not_to change { seller.reload.comments.count }
      end
    end
  end
end
