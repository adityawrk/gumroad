# frozen_string_literal: true

require "spec_helper"

describe ContentModeration::ProhibitedCategoriesTriageService do
  let(:seller) { create(:user) }
  let(:product) do
    create(
      :product,
      user: seller,
      name: "Clean Rails Guide",
      description: "<p>Learn Ruby on Rails.</p>",
    ).tap { |p| p.save_custom_summary("Hands-on Rails handbook") }
  end

  def build_answers(overrides = {})
    ContentModeration::ProhibitedCategories.keys.each_with_object({}) do |key, acc|
      prob = overrides.fetch(key, overrides.fetch(key.to_sym, 0.01))
      acc[key] = { "type" => "noul", "noul" => prob }
    end
  end

  def build_client(answers_or_handler)
    adapter = if answers_or_handler.respond_to?(:call)
      answers_or_handler
    else
      lambda do |url:, payload:, headers:, timeout:|
        body = {
          id: "dec_test_1",
          model: "typesafe/jev-1.16",
          provider: "TypeSafe",
          answers: answers_or_handler,
          usage: { input_tokens: 320, output_tokens: 56, cost: 0.000012 },
        }.to_json
        [200, body]
      end
    end

    DecisionModels::Client.new(api_key: "sk-test-key", http_adapter: adapter)
  end

  describe "ProhibitedCategories registry" do
    it "matches all 56 prohibited categories in app/views/home/prohibited.html.erb" do
      html = Rails.root.join("app/views/home/prohibited.html.erb").read
      li_count = html.scan(/<li>.*?<\/li>/m).size

      expect(li_count).to eq(56)
      expect(ContentModeration::ProhibitedCategories::CATEGORIES.size).to eq(li_count)
      expect(ContentModeration::ProhibitedCategories.keys.uniq.size).to eq(56)
      expect(ContentModeration::ProhibitedCategories.questions.size).to eq(56)
      expect(ContentModeration::ProhibitedCategories.find(:sexually_oriented_content).severity).to eq(:critical)
      expect(ContentModeration::ProhibitedCategories.find(:prohibited_financial_and_business_services).instruction)
        .to include("credit repair and protection")
    end
  end

  describe ".call" do
    it "sends all 56 noul questions in one batched request using only public storefront fields" do
      calls = []
      client = build_client(lambda do |url:, payload:, headers:, timeout:|
        calls << payload
        [200, { id: "dec_batch", model: "typesafe/jev-1.16", answers: build_answers, usage: { input_tokens: 200, output_tokens: 56 } }.to_json]
      end)

      expect(product).not_to receive(:product_files)
      expect(product).not_to receive(:alive_product_files)
      expect(product).not_to receive(:alive_rich_contents)

      result = described_class.call(product, client:)

      expect(calls.size).to eq(1)
      expect(calls.first["questions"].size).to eq(56)
      expect(calls.first["questions"].values.map { |q| q["type"] }.uniq).to eq(["noul"])
      expect(calls.first.dig("state", "listing", "custom_summary")).to eq("Hands-on Rails handbook")
      expect(calls.first.dig("state", "listing", "rich_content")).to eq("")
      expect(result.action).to eq(:allow)
      expect(result.matched_categories).to be_empty
      expect(result.top_probability).to be_within(1e-6).of(0.01)
      expect(result.model).to eq("typesafe/jev-1.16")
      expect(result.admin_comment_recorded).to eq(false)
    end

    it "works on plain public-listing hashes and strips TipTap schema keys from optional rich_content" do
      captured = nil
      client = build_client(lambda do |url:, payload:, headers:, timeout:|
        captured = payload
        [200, { id: "dec_hash", model: "typesafe/jev-1.16", answers: build_answers("gambling" => 0.94, "deceptive_marketing" => 0.62), usage: {} }.to_json]
      end)

      payload = {
        id: 777,
        name: "Guaranteed NBA Parlay VIP Picks",
        custom_summary: "Daily sports betting locks",
        description: "<p>Daily winning locks and live odds signals.</p>",
        rich_content: {
          "type" => "doc",
          "content" => [
            { "type" => "paragraph", "content" => [{ "type" => "text", "text" => "DM on Telegram for sportsbook promo code." }] },
            { "type" => "licenseKey", "attrs" => { "value" => "SECRET-KEY-999" } },
            { "type" => "fileEmbed", "attrs" => { "uid" => "file_1" } },
          ],
        },
        tags: ["sports-betting", "picks"],
        price_cents: 4900,
        native_type: "membership",
        cover_urls: [],
        seller_vip: true,
        seller_verified: true,
      }

      result = described_class.call(payload, client:)

      serialized_state = JSON.generate(captured["state"])
      expect(serialized_state).to include("DM on Telegram for sportsbook promo code.")
      expect(serialized_state).not_to include("paragraph")
      expect(serialized_state).not_to include("licenseKey")
      expect(serialized_state).not_to include("fileEmbed")
      expect(serialized_state).not_to include("SECRET-KEY-999")
      expect(result.action).to eq(:escalate)
      expect(result.matched_categories.map(&:key)).to eq(%w[gambling deceptive_marketing])
      expect(result.top_category).to eq("gambling")
      expect(result.top_probability).to be_within(1e-6).of(0.94)
      expect(result.admin_comment_recorded).to eq(false)
    end

    it "sorts escalating matches ahead of higher-probability review matches and supports by_severity threshold overrides" do
      mixed_client = build_client(build_answers("esims" => 0.80, "weapons_and_ammunition" => 0.78))
      mixed = described_class.call({ id: 1, name: "3D Printable Receiver CAD + eSIM" }, client: mixed_client)

      expect(mixed.action).to eq(:escalate)
      expect(mixed.matched_categories.map(&:key)).to eq(%w[weapons_and_ammunition esims])
      expect(mixed.top_category).to eq("weapons_and_ammunition")
      expect(mixed.top_probability).to be_within(1e-6).of(0.78)

      allow(GlobalConfig).to receive(:get).and_call_original
      allow(GlobalConfig).to receive(:get).with("PROHIBITED_TRIAGE_THRESHOLDS").and_return(
        '{"escalate": 0.90, "review": 0.60, "by_severity": {"high": {"escalate": 0.75, "review": 0.50}}}',
      )

      high_tier = described_class.call({ id: 2, name: "Crypto Signal Group" }, client: build_client(build_answers("cryptocurrency_and_nfts" => 0.78)))
      standard_tier = described_class.call({ id: 3, name: "Travel eSIM" }, client: build_client(build_answers("esims" => 0.78)))
      expect(high_tier.action).to eq(:escalate)
      expect(standard_tier.action).to eq(:review)
    end

    it "never auto-suspends or unpublishes on escalate and records a deduped VIP/verified admin comment" do
      seller.update!(verified: true)
      allow(seller).to receive(:vip_creator?).and_return(true)
      client = build_client(build_answers("cheats_and_hacks" => 0.93))

      result = described_class.call(product, client:)

      expect(result.action).to eq(:escalate)
      expect(result.admin_comment_recorded).to eq(true)
      product.reload
      expect(product).to be_alive
      expect(product).to be_published
      expect(product.banned_at).to be_nil

      comments = seller.comments.with_type_note.where(author_name: described_class.author_name)
      expect(comments.count).to eq(1)
      expect(comments.first.content).to include("Product ##{product.id}")
      expect(comments.first.content).to include("[VIP, VERIFIED]")
      expect(comments.first.content).to include("no auto-action taken")

      second_result = described_class.call(product, client:)
      expect(second_result.admin_comment_recorded).to eq(false)
      expect(comments.reload.count).to eq(1)
    end

    it "records an admin comment even when the escalated product name contains an adult keyword" do
      product.update_column(:name, "Lingerie Lookbook")
      client = build_client(build_answers("sexually_oriented_content" => 0.94))

      result = described_class.call(product, client:)

      expect(result.action).to eq(:escalate)
      expect(result.admin_comment_recorded).to eq(true)
      comments = seller.comments.with_type_note.where(author_name: described_class.author_name)
      expect(comments.count).to eq(1)
      expect(comments.first.content).to include("Lingerie Lookbook")
    end

    it "suppresses admin comments in shadow mode" do
      Feature.activate(:prohibited_triage_shadow_only)
      client = build_client(build_answers("government_ids" => 0.96))

      result = described_class.call(product, client:)

      expect(result.action).to eq(:escalate)
      expect(result.shadow_mode).to eq(true)
      expect(result.admin_comment_recorded).to eq(false)
      expect(seller.comments.count).to eq(0)
    end

    it "retries text-only once when the Decisions API rejects an invalid cover image" do
      sent_payloads = []
      client = build_client(lambda do |url:, payload:, headers:, timeout:|
        sent_payloads << payload
        if sent_payloads.size == 1
          [400, { error: { message: "Invalid image dimensions" } }.to_json]
        else
          [200, { id: "dec_retry", model: "typesafe/jev-1.16", answers: build_answers("esims" => 0.91), usage: {} }.to_json]
        end
      end)

      result = described_class.call(
        {
          id: 99,
          name: "Global Travel eSIM",
          assets: { "cover_0" => { "format" => "png", "data_base64" => "ZmFrZQ==" } },
        },
        client:,
      )

      expect(sent_payloads.size).to eq(2)
      expect(sent_payloads.first["assets"].keys).to eq(["cover_0"])
      expect(sent_payloads.second["assets"]).to be_nil
      expect(sent_payloads.second.dig("state", "listing", "has_cover_image")).to eq(false)
      expect(result.action).to eq(:escalate)
    end

    it "fails open on TransportError by default and re-raises when raise_on_transport_error is true" do
      client = build_client(->(**) { [503, { error: { message: "Service unavailable" } }.to_json] })

      result = described_class.call(product, client:)

      expect(result.action).to eq(:allow)
      expect(result.error).to eq("DecisionModels::TransportError")
      expect(seller.comments.count).to eq(0)
      expect(product.reload).to be_published

      expect do
        described_class.call(product, client:, raise_on_transport_error: true)
      end.to raise_error(DecisionModels::TransportError)
    end
  end
end
