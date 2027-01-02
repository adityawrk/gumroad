# frozen_string_literal: true

module Product
  # Enqueues async 56-category prohibited-product triage whenever a product is
  # newly published or its public `name` or `description` changes while live.
  # Runs for all sellers (including VIP and verified accounts) so compromised
  # trusted accounts cannot bypass Trust & Safety visibility.
  module ProhibitedTriage
    extend ActiveSupport::Concern

    included do
      # Noted at save time because a later save inside the same transaction
      # (such as publish! updating flags) overwrites saved_changes before commit.
      after_save :note_prohibited_triage_needed, if: :prohibited_triage_change_detected?
      after_commit :enqueue_prohibited_categories_triage, on: %i[create update]
      after_rollback :clear_prohibited_triage_pending
    end

    private
      def note_prohibited_triage_needed
        @prohibited_triage_enqueue_pending = true
      end

      def clear_prohibited_triage_pending
        @prohibited_triage_enqueue_pending = false
      end

      def prohibited_triage_change_detected?
        return false unless alive? && published?

        newly_published_for_prohibited_triage? || saved_change_to_name? || saved_change_to_description?
      end

      def newly_published_for_prohibited_triage?
        return true if previously_new_record?
        return true if saved_change_to_draft?(from: true, to: false)
        return true if saved_change_to_purchase_disabled_at?(to: nil)
        return true if saved_change_to_deleted_at?(to: nil)
        return true if saved_change_to_banned_at?(to: nil)

        false
      end

      def enqueue_prohibited_categories_triage
        pending = @prohibited_triage_enqueue_pending
        @prohibited_triage_enqueue_pending = false
        return unless pending || prohibited_triage_change_detected?
        return unless alive? && published?
        return unless Feature.active?(:decision_model_prohibited_triage)

        ProhibitedCategoriesTriageJob.perform_async(id)
      rescue *(defined?(REDIS_TRANSPORT_ERRORS) ? REDIS_TRANSPORT_ERRORS : [StandardError]) => e
        # The product save has already committed; a Redis blip must neither 500
        # the seller request nor abort later Link after_commit callbacks.
        Rails.logger.warn("[ProhibitedTriage] Failed to enqueue triage for product ##{id}: #{e.class}: #{e.message}")
        begin
          ErrorNotifier.notify(e, product_id: id) if defined?(ErrorNotifier)
        rescue StandardError => notify_error
          Rails.logger.error("[ProhibitedTriage] Could not report enqueue failure for product ##{id}: #{notify_error.class}")
        end
      end
  end
end
