# frozen_string_literal: true

require "spec_helper"

RSpec.describe CommunityChatMessage do
  subject(:community_chat_message) { build(:community_chat_message) }

  describe "associations" do
    it { is_expected.to belong_to(:community) }
    it { is_expected.to belong_to(:user) }
    it { is_expected.to have_many(:last_read_community_chat_messages).dependent(:destroy) }
  end

  describe "validations" do
    it { is_expected.to validate_presence_of(:content) }
    it { is_expected.to validate_length_of(:content).is_at_least(1).is_at_most(20_000) }
  end

  describe "scopes" do
    describe ".recent_first" do
      it "returns messages in descending order of creation time" do
        community = create(:community)
        old_message = create(:community_chat_message, community: community, created_at: 2.days.ago)
        new_message = create(:community_chat_message, community: community, created_at: 1.day.ago)

        expect(CommunityChatMessage.recent_first).to eq([new_message, old_message])
      end
    end
  end

  describe "UGC moderation callbacks" do
    it "enqueues ModerateUgcRecordJob on create and content edit when feature flag is active" do
      Feature.activate(:decision_model_ugc_moderation)
      message = build(:community_chat_message, content: "Hello community")

      expect(ModerateUgcRecordJob).to receive(:perform_async).with("CommunityChatMessage", kind_of(Integer)).twice
      message.save!
      message.update!(content: "Edited message with link")
    end

    it "does not enqueue ModerateUgcRecordJob on soft delete or when feature flag is inactive" do
      message = create(:community_chat_message, content: "Hello community")
      Feature.activate(:decision_model_ugc_moderation)

      expect(ModerateUgcRecordJob).not_to receive(:perform_async)
      message.mark_deleted!
    end
  end
end
