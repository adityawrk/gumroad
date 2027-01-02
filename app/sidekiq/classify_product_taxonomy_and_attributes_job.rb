# frozen_string_literal: true

# Runs asynchronous Decision Models taxonomy suggestion, TaxJar SaaS misclassification
# auditing, and 16-path faceted attribute inference for published products.
#
# Non-destructive: never overwrites a seller-selected taxonomy or seller-entered
# `taxonomy_attribute_values`. TaxJar audit notes are recorded on the seller's account
# (`link.user.comments`) so they appear in admin review and stay non-blocking.
class ClassifyProductTaxonomyAndAttributesJob
  include Sidekiq::Job
  sidekiq_options queue: :low, retry: 3, lock: :until_executing

  FEATURE_FLAG = :decision_model_taxonomy_classification
  FALLBACK_AUDIT_AUTHOR_NAME = "ContentModeration"
  TAXJAR_AUDIT_DEDUP_WINDOW = 7.days

  def perform(link_id)
    return unless Feature.active?(FEATURE_FLAG)

    link = find_link_on_writer(link_id)
    return if link.nil? || !link.alive? || !link.published?

    client = DecisionModels::Client.new
    return unless client.configured?

    taxonomy_result = Discover::DecisionTaxonomyClassifier.new(
      client:,
      raise_on_transport_error: true,
    ).classify(link)

    if taxonomy_result.taxjar_mismatch?
      record_taxjar_mismatch_audit_note(link, taxonomy_result)
    end

    if taxonomy_result.eligible_to_auto_suggest?
      Rails.logger.info(
        "[ClassifyProductTaxonomyAndAttributesJob] Auto-suggest candidate " \
        "link_id=#{link.id} current=#{taxonomy_result.current_taxonomy_path || 'none'} " \
        "suggested=#{taxonomy_result.suggested_path} " \
        "root_confidence=#{taxonomy_result.root_confidence} " \
        "leaf_confidence=#{taxonomy_result.leaf_confidence}"
      )
    end

    attribute_result = Discover::DecisionAttributeClassifier.new(
      link,
      client:,
      raise_on_transport_error: true,
    ).classify!

    { taxonomy: taxonomy_result, attributes: attribute_result }
  end

  private
    # Read from primary so freshly published/updated products are not skipped by replica lag,
    # keeping outbound Decision Models HTTP calls outside any DB transaction.
    def find_link_on_writer(link_id)
      if defined?(ApplicationRecord) && ApplicationRecord.respond_to?(:connected_to)
        ApplicationRecord.connected_to(role: :writing) { Link.find_by(id: link_id) }
      else
        Link.find_by(id: link_id)
      end
    end

    def record_taxjar_mismatch_audit_note(link, result)
      user = link.try(:user)
      return if user.nil?

      marker = "TaxJar SaaS audit for Product ##{link.id} "
      return if recent_taxjar_audit_note_exists?(user, marker)

      current_path = result.current_taxonomy_path || "none"
      suggested_path = result.suggested_path || "unknown"
      current_tax_code = link.respond_to?(:taxjar_product_tax_code) ? (link.taxjar_product_tax_code || "none") : "31000"
      probability = format("%.2f", result.taxjar_saas_probability.to_f)

      content = "#{marker}" \
                "(native_type=#{link.native_type}, current_taxonomy=#{current_path}, tax_code=#{current_tax_code}) " \
                "scored #{probability} for software/plugin/SaaS " \
                "(suggested_taxonomy=#{suggested_path}, expected_tax_code=#{Link::TAXJAR_SAAS_TAX_CODE}). " \
                "Review whether this product belongs under software-development/software-and-plugins."

      user.comments.create!(
        author_name: taxjar_audit_author_name,
        comment_type: Comment::COMMENT_TYPE_NOTE,
        content:,
      )
    rescue StandardError => e
      # Non-blocking: audit note failures must never abort attribute classification.
      Rails.logger.warn("[ClassifyProductTaxonomyAndAttributesJob] Failed to record TaxJar audit note for link_id=#{link.id}: #{e.class}: #{e.message}")
      ErrorNotifier.notify(e, context: { product_id: link.id, job: self.class.name })
    end

    # Reuses ContentModeration's system author so internal TaxJar audit notes surface in
    # admin user comments and remain exempt from adult-keyword validation on slugs like `lingerie`.
    def taxjar_audit_author_name
      if defined?(ContentModeration::ModerateRecordService::AUTHOR_NAME)
        ContentModeration::ModerateRecordService::AUTHOR_NAME
      else
        FALLBACK_AUDIT_AUTHOR_NAME
      end
    end

    def recent_taxjar_audit_note_exists?(user, marker)
      sanitized = if defined?(Comment) && Comment.respond_to?(:sanitize_sql_like)
        Comment.sanitize_sql_like(marker)
      else
        marker.gsub(/[\\%_]/) { |char| "\\#{char}" }
      end

      user.comments
          .where(comment_type: Comment::COMMENT_TYPE_NOTE, author_name: taxjar_audit_author_name)
          .where("content LIKE ?", "#{sanitized}%")
          .where("created_at > ?", TAXJAR_AUDIT_DEDUP_WINDOW.ago)
          .exists?
    end
end
