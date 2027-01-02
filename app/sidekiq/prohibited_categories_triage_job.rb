# frozen_string_literal: true

# Asynchronous 56-category prohibited-product triage using DecisionModels.
#
# Deliberately evaluates ALL live published products — including `vip_creator?`
# and `verified?` sellers bypassed by synchronous publish-time moderation — so
# compromised high-trust accounts are still surfaced for human T&S review.
# Never auto-suspends or unpublishes products, retries transient transport
# failures via Sidekiq, and fails open once retries are exhausted.
class ProhibitedCategoriesTriageJob
  include Sidekiq::Job
  # :until_executing (not :until_executed) releases the lock as soon as a run
  # begins so a bait-and-switch edit committed during an in-flight triage still
  # enqueues one follow-up check.
  sidekiq_options queue: :low, retry: 3, lock: :until_executing

  sidekiq_retries_exhausted do |job, exception|
    product_id = Array(job["args"]).first
    Rails.logger.warn(
      "ProhibitedCategoriesTriageJob: retries exhausted (fail-open) for product ##{product_id}: " \
      "#{exception&.class}: #{exception&.message}",
    )
  end

  def perform(product_id)
    return unless Feature.active?(:decision_model_prohibited_triage)

    # Read from primary so replica lag (USE_DB_WORKER_REPLICAS=true) never hides
    # a freshly published product or stale draft/name/description fields.
    product = with_writing_role { Link.find_by(id: product_id) }
    return if product.nil?
    return unless product.alive? && product.published?

    ContentModeration::ProhibitedCategoriesTriageService.call(product, raise_on_transport_error: true)
  end

  private
    def with_writing_role(&block)
      if defined?(ApplicationRecord) && ApplicationRecord.respond_to?(:connected_to)
        ApplicationRecord.connected_to(role: :writing, &block)
      else
        yield
      end
    end
end
