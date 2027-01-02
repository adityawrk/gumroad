# frozen_string_literal: true

# Auto-classifies a product's taxonomy attribute values from signals sellers already provide
# (deterministic file-extension classifiers run synchronously; Decision Models fill remaining
# facets across all 16 taxonomy paths asynchronously when enabled), so Discover facets have
# coverage without requiring every seller to fill in the Share tab.
#
# One deterministic classifier per taxonomy slug path, mirroring `TaxonomyAttributeDefinitions`'s
# registry so adding a category is a data-only change. Absence from `CLASSIFIERS` is normal —
# categories without a deterministic signal rely on `Discover::DecisionAttributeClassifier` when
# `:decision_model_taxonomy_classification` is active, and synchronous `classify!` is then a no-op.
module Discover
  class TaxonomyAttributeClassifier
    CLASSIFIERS = {
      "design/fonts" => Discover::FontsAttributeClassifier,
    }.freeze

    def self.classify!(link, taxonomy_changed: false)
      classifier = classifier_for(link)
      if classifier.nil?
        # Keep asynchronously inferred Decision attributes intact when a non-taxonomy update
        # (such as a ProductFile commit) fires on a Decision-classified taxonomy.
        return false if !taxonomy_changed && decision_classification_active? && supports_decision_attributes?(link)

        return clear_inferred_values(link)
      end

      if !taxonomy_changed && decision_classification_active? && classifier.const_defined?(:DETERMINISTIC_ATTRIBUTES)
        # Preserve Decision-inferred facets (e.g. classification, license) when a ProductFile
        # commit refreshes only the deterministic keys owned by this classifier.
        preserved = link.inferred_taxonomy_attribute_values.to_h.dup
        classifier::DETERMINISTIC_ATTRIBUTES.each { |key| preserved.delete(key) }
        deterministic_values = classifier.new(link).inferred_values
        return link.save_inferred_taxonomy_attribute_values(preserved.merge(deterministic_values))
      end

      classifier.new(link).classify!
    end

    # dry_run: computes the deterministic values a real run would write, without persisting
    # them — the backfill's distribution report and the per-product preview both read this.
    def self.inferred_values_for(link)
      classifier = classifier_for(link)
      return {} if classifier.nil?

      classifier.new(link).inferred_values
    end

    def self.classify_with_decision_model!(link, client: nil, **options)
      Discover::DecisionAttributeClassifier.new(link, client:, **options).classify!
    end

    def self.decision_inferred_values_for(link, client: nil, **options)
      Discover::DecisionAttributeClassifier.new(link, client:, **options).inferred_values
    end

    def self.classifier_for(link)
      path = taxonomy_path_for(link)
      return nil if path.nil?

      CLASSIFIERS[path]
    end

    def self.taxonomy_path_for(link)
      taxonomy = link.taxonomy
      return nil if taxonomy.nil?

      taxonomy.ancestry_path.join("/")
    end

    def self.supports_decision_attributes?(link)
      path = taxonomy_path_for(link)
      return false if path.nil?

      TaxonomyAttributeDefinitions::DEFINITIONS.key?(path)
    end

    def self.decision_classification_active?
      defined?(Feature) && Feature.active?(:decision_model_taxonomy_classification)
    end

    # A product moved off a classified taxonomy (or has none) must not keep a prior
    # classifier's inferred values — nothing re-runs classify! for it again to clear them.
    def self.clear_inferred_values(link)
      link.inferred_taxonomy_attribute_values.present? ? link.save_inferred_taxonomy_attribute_values({}) : false
    end
  end
end
