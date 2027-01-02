# frozen_string_literal: true

module Product::Taxonomies
  extend ActiveSupport::Concern
  include Purchase::Searchable::ProductCallbacks

  included do
    belongs_to :taxonomy, optional: true

    # Stage dirty flags in after_save so multi-save transactions (e.g. LinksController#update)
    # do not lose earlier changes before after_commit runs.
    after_save :stage_taxonomy_classification_callbacks
    after_rollback :reset_taxonomy_classification_callbacks
    # One after_commit guarantees synchronous deterministic classification runs before async
    # enqueueing even with run_after_transaction_callbacks_in_order_defined = false.
    after_commit :run_taxonomy_classification_callbacks, on: %i[create update]
  end

  private
    def stage_taxonomy_classification_callbacks
      @taxonomy_id_changed_for_classification ||= saved_change_to_taxonomy_id?
      @decision_taxonomy_classification_pending ||=
        saved_change_to_taxonomy_id? ||
        saved_change_to_name? ||
        saved_change_to_description? ||
        saved_change_to_purchase_disabled_at?(to: nil) ||
        saved_change_to_draft?(from: true, to: false) ||
        previously_new_record?
    end

    def reset_taxonomy_classification_callbacks
      @taxonomy_id_changed_for_classification = false
      @decision_taxonomy_classification_pending = false
    end

    def run_taxonomy_classification_callbacks
      taxonomy_changed = !!@taxonomy_id_changed_for_classification
      decision_pending = !!@decision_taxonomy_classification_pending
      reset_taxonomy_classification_callbacks

      return unless persisted?

      if taxonomy_changed
        Discover::TaxonomyAttributeClassifier.classify!(self, taxonomy_changed: true)
      end

      return unless decision_pending && alive? && published?
      return unless Feature.active?(ClassifyProductTaxonomyAndAttributesJob::FEATURE_FLAG)

      enqueue_decision_taxonomy_and_attributes_classification
    end

    def enqueue_decision_taxonomy_and_attributes_classification
      ClassifyProductTaxonomyAndAttributesJob.perform_async(id)
    rescue *(defined?(REDIS_TRANSPORT_ERRORS) ? REDIS_TRANSPORT_ERRORS : []) => e
      begin
        ErrorNotifier.notify(e, context: { product_id: id, source: "decision_taxonomy_classification_enqueue" })
      rescue StandardError => reporting_error
        Rails.logger.warn("Decision taxonomy enqueue reporting failed: #{reporting_error.class}") if defined?(Rails) && Rails.respond_to?(:logger)
      end
    end
end
