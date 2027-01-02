# frozen_string_literal: true

class CommunityChatMessage < ApplicationRecord
  include Deletable
  include ExternalId

  belongs_to :community
  belongs_to :user

  has_many :last_read_community_chat_messages, dependent: :destroy

  validates :content, presence: true, length: { minimum: 1, maximum: 20_000 }

  after_create_commit :enqueue_ugc_moderation
  # Distinct method name from `enqueue_ugc_moderation` so Rails does not replace the create callback.
  after_update_commit :enqueue_ugc_moderation_on_content_change, if: -> { saved_change_to_content? && content.present? && !deleted? }

  scope :recent_first, -> { order(created_at: :desc) }

  private
    def enqueue_ugc_moderation
      return unless Feature.active?(ModerateUgcRecordJob::FEATURE_FLAG)

      ModerateUgcRecordJob.perform_async(self.class.name, id)
    end

    def enqueue_ugc_moderation_on_content_change
      return unless Feature.active?(ModerateUgcRecordJob::FEATURE_FLAG)

      ModerateUgcRecordJob.perform_async(self.class.name, id)
    end
end
