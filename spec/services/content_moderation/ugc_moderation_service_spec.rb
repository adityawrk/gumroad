# frozen_string_literal: true

require "spec_helper"

describe ContentModeration::UgcModerationService do
  def build_client(answers: nil, status: 200, body: nil, &block)
    adapter = block || lambda do |**|
      response_body = body || {
        id: "dec_ugc_test",
        model: "typesafe/jev-1.16",
        provider: "TypeSafe",
        answers: answers,
        usage: { input_tokens: 240, output_tokens: 32, cost: 0.000012 },
      }.to_json
      [status, response_body]
    end

    DecisionModels::Client.new(api_key: "sk-test", http_adapter: adapter)
  end

  describe ".moderate" do
    it "screens product_review_response harassment/doxxing in one batched call" do
      captured_payload = nil
      client = build_client do |payload:, **|
        captured_payload = payload
        [200, {
          answers: {
            explicit_sexual_or_adult_solicitation: { type: "noul", noul: 0.01 },
            harassment_threats_or_doxxing: { type: "noul", noul: 0.94 },
            spam_or_phishing_link: { type: "noul", noul: 0.02 },
            crypto_or_off_platform_scam: { type: "noul", noul: 0.01 },
          },
          usage: { input_tokens: 190, output_tokens: 20, cost: 0.00001 },
        }.to_json]
      end

      result = described_class.moderate(
        {
          surface: :product_review_response,
          text: "",
          message: "Take down your 1-star review or I will post your home address and phone number everywhere.",
          product_name: "Notion OS",
          review_rating: 1,
        },
        client:,
      )

      expect(result.action).to eq(:flag)
      expect(result.flagged?).to eq(true)
      expect(result.flags).to eq(["harassment_threats_or_doxxing"])
      expect(result.reports_broken_file?).to eq(false)
      expect(result.helpfulness_score).to be_nil
      expect(captured_payload["questions"].keys).to contain_exactly(
        "explicit_sexual_or_adult_solicitation",
        "harassment_threats_or_doxxing",
        "spam_or_phishing_link",
        "crypto_or_off_platform_scam",
      )
      expect(captured_payload["questions"]["harassment_threats_or_doxxing"]["instructions"]).to include("EVERY field in `state`")
    end

    it "batches broken-file detection, fake review detection, and helpfulness score for product_review" do
      captured_payload = nil
      client = build_client do |payload:, **|
        captured_payload = payload
        [200, {
          answers: {
            explicit_sexual_or_adult_solicitation: { type: "noul", noul: 0.01 },
            harassment_threats_or_doxxing: { type: "noul", noul: 0.02 },
            spam_or_phishing_link: { type: "noul", noul: 0.01 },
            crypto_or_off_platform_scam: { type: "noul", noul: 0.01 },
            reports_broken_or_missing_file: { type: "noul", noul: 0.93 },
            fake_or_extortion_review: { type: "noul", noul: 0.03 },
            helpfulness: {
              type: "score",
              score: 2.0,
              legend: {
                "0" => "Not helpful",
                "1" => "Somewhat helpful",
                "2" => "Detailed and helpful",
                "3" => "Exceptional buyer guidance",
              },
              probabilities: { "0" => 0.02, "1" => 0.10, "2" => 0.78, "3" => 0.10 },
              confidence: 0.85,
            },
          },
          usage: { input_tokens: 310, output_tokens: 45, cost: 0.000018 },
        }.to_json]
      end

      result = described_class.moderate(
        {
          surface: :product_review,
          message: "Bought the pack today but the ZIP download is 0 bytes and fails to extract on macOS.",
          rating: 1,
          product_name: "Pro LUT Bundle",
        },
        client:,
      )

      expect(result.action).to eq(:allow)
      expect(result.flags).to be_empty
      expect(result.reports_broken_file?).to eq(true)
      expect(result.helpfulness_score.value).to eq(2.0)
      expect(captured_payload["questions"]["helpfulness"]["criteria"]).to eq(described_class::REVIEW_HELPFULNESS_CRITERIA)
    end

    it "returns :review for borderline moderation probabilities" do
      client = build_client(answers: {
        explicit_sexual_or_adult_solicitation: { type: "noul", noul: 0.02 },
        harassment_threats_or_doxxing: { type: "noul", noul: 0.03 },
        spam_or_phishing_link: { type: "noul", noul: 0.68 },
        crypto_or_off_platform_scam: { type: "noul", noul: 0.10 },
      })

      result = described_class.moderate(
        { surface: :community_chat_message, content: "Check out my new mirror link for free downloads!" },
        client:,
      )

      expect(result.action).to eq(:review)
      expect(result.review?).to eq(true)
      expect(result.flags).to eq(["spam_or_phishing_link"])
    end

    it "short-circuits blank text without calling the API" do
      called = false
      client = build_client { called = true; [200, "{}"] }

      result = described_class.moderate_text(surface: :comment, text: "   ", client:)

      expect(called).to eq(false)
      expect(result.action).to eq(:allow)
      expect(result.flags).to be_empty
    end
  end

  describe ".filter_chat_messages_for_recap" do
    it "chunks by count and character budget, supports skipping unanswered questions, and preserves partial batches" do
      calls = []
      client = build_client do |payload:, **|
        calls << payload
        messages = payload["state"]["messages"]
        answers = {}
        messages.each do |msg|
          idx = msg["index"]
          text = msg["text"]
          if text.include?("FREE CRYPTO")
            answers["substantive_#{idx}"] = { type: "noul", noul: 0.10 }
            answers["unanswered_question_#{idx}"] = { type: "noul", noul: 0.02 }
            answers["toxic_or_spam_#{idx}"] = { type: "noul", noul: 0.96 }
          elsif text.include?("?")
            answers["substantive_#{idx}"] = { type: "noul", noul: 0.85 }
            answers["unanswered_question_#{idx}"] = { type: "noul", noul: 0.88 }
            answers["toxic_or_spam_#{idx}"] = { type: "noul", noul: 0.01 }
          elsif text == "lol"
            answers["substantive_#{idx}"] = { type: "noul", noul: 0.05 }
            answers["unanswered_question_#{idx}"] = { type: "noul", noul: 0.01 }
            answers["toxic_or_spam_#{idx}"] = { type: "noul", noul: 0.02 }
          else
            answers["substantive_#{idx}"] = { type: "noul", noul: 0.82 }
            answers["unanswered_question_#{idx}"] = { type: "noul", noul: 0.05 }
            answers["toxic_or_spam_#{idx}"] = { type: "noul", noul: 0.01 }
          end
        end

        [200, {
          answers: answers,
          usage: { input_tokens: 100, output_tokens: 15, cost: 0.00001 },
        }.to_json]
      end

      messages = [
        { id: 1, content: "lol" },
        { id: 2, content: "Shipped v2.1 with dark mode support!" },
        { id: 3, content: "How do I export my presets to Figma?" },
        { id: 4, content: "CLICK HERE FOR FREE CRYPTO AIRDROP" },
        { id: 5, content: "Thanks for the update, the new brushes work great." },
      ]

      result = described_class.filter_chat_messages_for_recap(messages, client:, batch_size: 2)

      expect(calls.size).to eq(3)
      expect(result[:substantive_messages].map { |m| m[:id] }).to eq([2, 3, 5])
      expect(result[:unanswered_questions].map { |m| m[:id] }).to eq([3])
      expect(result[:flagged_messages].map { |m| m[:id] }).to eq([4])
      expect(result[:usage][:calls]).to eq(3)
      expect(result[:partial_failure]).to eq(false)

      # Skipping unanswered_question_i cuts question count by 33%
      calls.clear
      slim = described_class.filter_chat_messages_for_recap(messages, client:, batch_size: 2, include_unanswered_questions: false)
      expect(calls.first["questions"].keys).not_to include("unanswered_question_0")
      expect(calls.first["questions"].size).to eq(4)
      expect(slim[:unanswered_questions]).to eq([])

      # Late batch failure preserves batch 1 results rather than discarding them
      attempt = 0
      partial_client = build_client do |**|
        attempt += 1
        if attempt == 1
          [200, {
            answers: {
              substantive_0: { type: "noul", noul: 0.90 },
              toxic_or_spam_0: { type: "noul", noul: 0.01 },
              substantive_1: { type: "noul", noul: 0.10 },
              toxic_or_spam_1: { type: "noul", noul: 0.95 },
            },
            usage: { input_tokens: 100, output_tokens: 10, cost: 0.00001 },
          }.to_json]
        else
          [503, '{"error":{"message":"timeout"}}']
        end
      end

      partial = described_class.filter_chat_messages_for_recap(
        messages,
        client: partial_client,
        batch_size: 2,
        include_unanswered_questions: false,
      )
      expect(partial[:partial_failure]).to eq(true)
      expect(partial[:usage][:failed_batches]).to eq(1)
      expect(partial[:substantive_messages].map { |m| m[:id] }).to eq([1])
      expect(partial[:flagged_messages].map { |m| m[:id] }).to eq([2])
      expect(partial[:unscreened_messages].map { |m| m[:id] }).to eq([3, 4, 5])
    end
  end

  describe ".screen_review_video" do
    let(:png_asset) do
      {
        "format" => "png",
        "data_base64" => "iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mP8z8BQDwAEhQGAhKmMIQAAAABJRU5ErkJggg==",
      }
    end

    it "short-circuits with zero API calls when both review text and thumbnail are missing" do
      called = false
      client = build_client { called = true; [200, "{}"] }

      result = described_class.screen_review_video(product_name: "UI Kit", review_text: "", client:)

      expect(called).to eq(false)
      expect(result.verdict).to eq(:review)
      expect(result.flags).to eq(["no_screenable_content"])
    end

    it "screens review video metadata and thumbnail asset" do
      captured_payload = nil
      client = build_client do |payload:, **|
        captured_payload = payload
        [200, {
          answers: {
            unsafe_or_nsfw_visual: { type: "noul", noul: 0.02 },
            scam_or_phishing_overlay: { type: "noul", noul: 0.01 },
            spam_or_off_topic: { type: "noul", noul: 0.04 },
            authenticity: {
              type: "score",
              score: 3.0,
              legend: {
                "0" => "Clearly fake, spam, or unsafe",
                "1" => "Low-effort or questionable authenticity",
                "2" => "Plausible genuine buyer review",
                "3" => "Clearly authentic product review",
              },
              probabilities: { "0" => 0.01, "1" => 0.04, "2" => 0.25, "3" => 0.70 },
              confidence: 0.89,
            },
          },
          usage: { input_tokens: 340, output_tokens: 30, cost: 0.00002 },
        }.to_json]
      end

      result = described_class.screen_review_video(
        product_name: "Blender Rigging Course",
        review_text: "Walkthrough of the character rig I built after module 4.",
        thumbnail_asset: png_asset,
        client:,
      )

      expect(result.verdict).to eq(:allow)
      expect(result.thumbnail_screened?).to eq(true)
      expect(result.authenticity_score.value).to eq(3.0)
      expect(captured_payload["assets"]["thumbnail"]).to eq(png_asset)
    end

    it "escalates :allow to :review when a GIF or unfetchable thumbnail_url cannot be screened" do
      client = build_client(answers: {
        unsafe_or_nsfw_visual: { type: "noul", noul: 0.01 },
        scam_or_phishing_overlay: { type: "noul", noul: 0.01 },
        spam_or_off_topic: { type: "noul", noul: 0.01 },
        authenticity: {
          type: "score",
          score: 3.0,
          legend: {},
          probabilities: { "0" => 0.0, "1" => 0.05, "2" => 0.20, "3" => 0.75 },
          confidence: 0.90,
        },
      })

      result = described_class.screen_review_video(
        product_name: "Icon Set",
        review_text: "Looks great!",
        thumbnail_url: "data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7",
        client:,
      )

      expect(result.verdict).to eq(:review)
      expect(result.thumbnail_screened?).to eq(false)
      expect(result.flags).to include("unscreenable_thumbnail")
    end

    it "skips the API call for video-only reviews when thumbnail is unfetchable or rejected as invalid image" do
      called = false
      no_call_client = build_client { called = true; [200, "{}"] }

      gif_only = described_class.screen_review_video(
        product_name: "Icon Set",
        review_text: "",
        thumbnail_url: "data:image/gif;base64,R0lGODlhAQABAIAAAAAAAP///yH5BAEAAAAALAAAAAABAAEAAAIBRAA7",
        client: no_call_client,
      )
      expect(called).to eq(false)
      expect(gif_only.verdict).to eq(:review)
      expect(gif_only.flags).to eq(["unscreenable_thumbnail"])

      attempts = 0
      invalid_img_client = build_client do |**|
        attempts += 1
        [400, '{"error":{"message":"Invalid image dimensions"}}']
      end

      video_only_invalid = described_class.screen_review_video(
        product_name: "Icon Set",
        review_text: "   ",
        thumbnail_asset: png_asset,
        client: invalid_img_client,
      )
      expect(attempts).to eq(1)
      expect(video_only_invalid.verdict).to eq(:review)
      expect(video_only_invalid.flags).to eq(["unscreenable_thumbnail"])
    end

    it "rejects review videos with scam overlays and preserves co-occurring review-band flags" do
      client = build_client(answers: {
        unsafe_or_nsfw_visual: { type: "noul", noul: 0.02 },
        scam_or_phishing_overlay: { type: "noul", noul: 0.94 },
        spam_or_off_topic: { type: "noul", noul: 0.70 },
        authenticity: {
          type: "score",
          score: 0.0,
          legend: {},
          probabilities: { "0" => 0.92, "1" => 0.06, "2" => 0.02, "3" => 0.0 },
          confidence: 0.94,
        },
      })

      result = described_class.screen_review_video(
        product_name: "UI Kit",
        review_text: "DM on WhatsApp for doubled Bitcoin returns",
        thumbnail_asset: png_asset,
        client:,
      )

      expect(result.verdict).to eq(:reject)
      expect(result.rejected?).to eq(true)
      expect(result.flags).to contain_exactly("scam_or_phishing_overlay", "spam_or_off_topic")
    end

    it "falls back to text-only screening and escalates to :review when thumbnail fails image validation" do
      attempts = 0
      client = build_client do |payload:, **|
        attempts += 1
        if attempts == 1
          [400, '{"error":{"message":"Invalid image dimensions"}}']
        else
          expect(payload["assets"]).to be_nil
          [200, {
            answers: {
              unsafe_or_nsfw_visual: { type: "noul", noul: 0.01 },
              scam_or_phishing_overlay: { type: "noul", noul: 0.01 },
              spam_or_off_topic: { type: "noul", noul: 0.01 },
              authenticity: {
                type: "score",
                score: 2.5,
                legend: {},
                probabilities: { "0" => 0.0, "1" => 0.05, "2" => 0.45, "3" => 0.50 },
                confidence: 0.80,
              },
            },
          }.to_json]
        end
      end

      result = described_class.screen_review_video(
        product_name: "Procreate Brush Set",
        review_text: "Loving these brushes so far!",
        thumbnail_asset: png_asset,
        client:,
      )

      expect(attempts).to eq(2)
      expect(result.verdict).to eq(:review)
      expect(result.thumbnail_screened?).to eq(false)
      expect(result.flags).to include("unscreenable_thumbnail")
    end
  end
end
