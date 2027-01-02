# frozen_string_literal: true

class ProductReviewResponse < ApplicationRecord
  belongs_to :user
  belongs_to :product_review

  validates :message, presence: true

  after_create_commit :notify_reviewer_via_email
  after_create_commit :enqueue_ugc_moderation
  # Distinct method name from `enqueue_ugc_moderation` so Rails does not replace the create callback.
  after_update_commit :enqueue_ugc_moderation_on_message_change, if: -> { saved_change_to_message? && message.present? }

  private
    def notify_reviewer_via_email
      CustomerMailer.review_response(self).deliver_later
    end

    def enqueue_ugc_moderation
      return unless Feature.active?(ModerateUgcRecordJob::FEATURE_FLAG)

      ModerateUgcRecordJob.perform_async(self.class.name, id)
    end

    def enqueue_ugc_moderation_on_message_change
      return unless Feature.active?(ModerateUgcRecordJob::FEATURE_FLAG)

      ModerateUgcRecordJob.perform_async(self.class.name, id)
    end
end
