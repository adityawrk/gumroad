# frozen_string_literal: true

module Discover
  # Shared payload normalization and cover-image fallback helpers for Decision Models
  # taxonomy and attribute classifiers. Accepts both ActiveRecord `Link` objects and
  # plain Hash payloads for offline evaluation.
  module DecisionListingContext
    MAX_NAME_LENGTH = 300
    MAX_SUMMARY_LENGTH = 600
    MAX_DESCRIPTION_LENGTH = 4_000
    MAX_TAGS = 20
    MAX_FILES = 30
    MAX_TAXONOMY_DEPTH = 10

    module_function

    def extract_listing(product)
      product.is_a?(Hash) ? extract_listing_from_hash(product) : extract_listing_from_link(product)
    end

    def extract_taxonomy_path(product)
      if product.is_a?(Hash)
        normalize_taxonomy_path(fetch_key(product, :current_taxonomy_path) || fetch_key(product, :taxonomy_path))
      elsif product.respond_to?(:taxonomy) && product.taxonomy
        taxonomy = product.taxonomy
        if taxonomy.respond_to?(:ancestry_path) && taxonomy.ancestry_path.present?
          normalize_taxonomy_path(Array(taxonomy.ancestry_path).map(&:to_s).join("/"))
        else
          walk_taxonomy_path(taxonomy)
        end
      elsif product.respond_to?(:taxonomy_path)
        normalize_taxonomy_path(product.taxonomy_path)
      end
    end

    def normalize_taxonomy_path(raw)
      normalized = raw.to_s.strip.gsub(%r{\A/+|/+\z}, "").downcase
      normalized.empty? ? nil : normalized
    end

    def resolve_assets(product, include_image:, image_fetcher:)
      if product.is_a?(Hash)
        explicit_assets = fetch_key(product, :assets)
        return explicit_assets if explicit_assets.is_a?(Hash) && !explicit_assets.empty?
        return nil unless include_image

        url = fetch_key(product, :cover_image_url) || fetch_key(product, :thumbnail_url)
        fetch_cover_asset(url, image_fetcher:)
      else
        return nil unless include_image

        fetch_cover_asset(product.try(:thumbnail_or_cover_url), image_fetcher:)
      end
    end

    # Retries text-only when the Decisions API rejects an attached cover image, returning
    # `[response, remaining_assets]` so callers drop the failing asset on subsequent passes.
    # OpenRouter/TypeSafe requires every key in `assets` to appear as a reference inside `state`.
    def decide_with_image_fallback(client:, state:, questions:, assets:)
      has_assets = assets && !assets.empty?
      request_state = has_assets && state.is_a?(Hash) ? state.merge("cover_images" => assets.keys.map(&:to_s)) : state
      [client.decide(state: request_state, questions:, assets: has_assets ? assets : nil), assets]
    rescue DecisionModels::RequestError => e
      raise unless has_assets && e.invalid_image_error?

      [client.decide(state:, questions:, assets: nil), nil]
    end

    def fetch_key(hash, key)
      return hash[key] if hash.key?(key)

      hash[key.to_s]
    end

    def sanitize_html_text(value, max_length:)
      return "" if value.nil?

      text = value.to_s
        .gsub(%r{<(?:br|/p|/div|/li|/h[1-6]|/tr)\b[^>]*>}i, " ")
        .gsub(/<[^>]+>/, " ")
        .gsub("&nbsp;", " ")
        .gsub("&amp;", "&")
        .gsub("&lt;", "<")
        .gsub("&gt;", ">")
        .gsub("&quot;", '"')
        .gsub("&#39;", "'")
      normalize_plaintext(text, max_length:)
    end

    # Preserves angle-bracket syntax (e.g. `Array<T>`) when the input is already plaintext.
    def normalize_plaintext(value, max_length:)
      return "" if value.nil?

      text = value.to_s.gsub(/[[:space:]]+/, " ").strip
      text.length > max_length ? text[0, max_length] : text
    end

    def extract_listing_from_hash(payload)
      files = Array(fetch_key(payload, :files) || fetch_key(payload, :product_files))
      # Dup caller arrays so frozen inputs never raise FrozenError.
      file_names = Array(fetch_key(payload, :file_names)).dup
      file_types = Array(fetch_key(payload, :file_types)).dup

      files.each do |file|
        if file.is_a?(Hash)
          next if file[:deleted] || file["deleted"]

          name = fetch_key(file, :name) || fetch_key(file, :name_displayable)
          ftype = fetch_key(file, :filetype) || fetch_key(file, :type) || File.extname(name.to_s).delete_prefix(".")
          file_names << name.to_s if name && !name.to_s.empty?
          file_types << ftype.to_s.downcase if ftype && !ftype.to_s.empty?
        else
          name = file.to_s
          next if name.empty?

          file_names << name
          ext = File.extname(name).delete_prefix(".").downcase
          file_types << ext unless ext.empty?
        end
      end

      tags = Array(fetch_key(payload, :tags)).dup

      {
        "title" => normalize_plaintext(fetch_key(payload, :name) || fetch_key(payload, :title), max_length: MAX_NAME_LENGTH),
        "summary" => normalize_plaintext(fetch_key(payload, :custom_summary) || fetch_key(payload, :summary), max_length: MAX_SUMMARY_LENGTH),
        "description" => sanitize_html_text(fetch_key(payload, :description), max_length: MAX_DESCRIPTION_LENGTH),
        "tags" => tags.map { |t| normalize_plaintext(t, max_length: 60) }.reject(&:empty?).first(MAX_TAGS),
        "file_names" => file_names.map { |f| normalize_plaintext(f, max_length: 120) }.reject(&:empty?).first(MAX_FILES),
        "file_types" => file_types.map { |t| t.to_s.downcase.strip }.reject(&:empty?).uniq.first(MAX_FILES),
      }
    end
    private_class_method :extract_listing_from_hash

    def extract_listing_from_link(link)
      description = if link.respond_to?(:plaintext_description)
        normalize_plaintext(link.plaintext_description, max_length: MAX_DESCRIPTION_LENGTH)
      elsif link.respond_to?(:description)
        sanitize_html_text(link.description, max_length: MAX_DESCRIPTION_LENGTH)
      else
        ""
      end

      file_names, file_types = extract_link_files(link)

      {
        "title" => normalize_plaintext(link.try(:name), max_length: MAX_NAME_LENGTH),
        "summary" => normalize_plaintext(link.try(:custom_summary), max_length: MAX_SUMMARY_LENGTH),
        "description" => description,
        "tags" => extract_link_tags(link),
        "file_names" => file_names,
        "file_types" => file_types,
      }
    end
    private_class_method :extract_listing_from_link

    def extract_link_tags(link)
      return [] unless link.respond_to?(:tags)

      raw = link.tags
      names = if raw.respond_to?(:pluck)
        raw.pluck(:name)
      else
        Array(raw).map { |t| t.respond_to?(:name) ? t.name : t.to_s }
      end
      names.map { |n| normalize_plaintext(n, max_length: 60) }.reject(&:empty?).first(MAX_TAGS)
    rescue StandardError
      []
    end
    private_class_method :extract_link_tags

    def extract_link_files(link)
      return [[], []] unless link.respond_to?(:product_files)

      scope = link.product_files
      scope = scope.alive if scope.respond_to?(:alive)
      files = scope.respond_to?(:limit) ? scope.limit(MAX_FILES).to_a : Array(scope).first(MAX_FILES)

      # Never call `name_displayable` on external links: it falls back to the paid destination URL.
      names = files.filter_map do |file|
        raw_name = file.try(:external_link?) ? file.try(:display_name) : (file.try(:name_displayable) || file.try(:display_name))
        normalize_plaintext(raw_name, max_length: 120).presence
      end
      types = files.filter_map { |file| file.try(:filetype)&.to_s&.downcase&.strip&.presence }.uniq
      [names, types]
    rescue StandardError
      [[], []]
    end
    private_class_method :extract_link_files

    def fetch_cover_asset(url, image_fetcher:)
      return nil if url.nil? || url.to_s.strip.empty?

      asset = image_fetcher.fetch_asset(url.to_s)
      asset ? { "cover" => asset } : nil
    end
    private_class_method :fetch_cover_asset

    def walk_taxonomy_path(taxonomy)
      slugs = []
      node = taxonomy
      depth = 0
      while node && depth < MAX_TAXONOMY_DEPTH
        slugs.unshift(node.slug.to_s)
        node = node.respond_to?(:parent) ? node.parent : nil
        depth += 1
      end
      slugs.empty? ? nil : normalize_taxonomy_path(slugs.join("/"))
    end
    private_class_method :walk_taxonomy_path
  end
end
