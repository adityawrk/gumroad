# frozen_string_literal: true

require "base64"
require "ipaddr"
require "net/http"
require "resolv"
require "uri"

module DecisionModels
  # Fetches public image URLs into OpenRouter Decisions `assets` objects
  # (`{ format:, data_base64: }`) with strict size, format, timeout, and SSRF guards.
  class ImageFetcher
    SUPPORTED_FORMATS = %w[png jpg jpeg webp].freeze
    CONTENT_TYPE_TO_FORMAT = {
      "image/png" => "png",
      "image/jpeg" => "jpeg",
      "image/jpg" => "jpg",
      "image/webp" => "webp",
    }.freeze

    DEFAULT_MAX_BYTES = 5 * 1024 * 1024
    DEFAULT_TIMEOUT_SECONDS = 5
    MAX_REDIRECTS = 2

    PRIVATE_RANGES = [
      IPAddr.new("0.0.0.0/8"),
      IPAddr.new("10.0.0.0/8"),
      IPAddr.new("100.64.0.0/10"),
      IPAddr.new("127.0.0.0/8"),
      IPAddr.new("169.254.0.0/16"),
      IPAddr.new("172.16.0.0/12"),
      IPAddr.new("192.168.0.0/16"),
      IPAddr.new("::1/128"),
      IPAddr.new("fc00::/7"),
      IPAddr.new("fe80::/10"),
    ].freeze

    def self.fetch_asset(url, max_bytes: DEFAULT_MAX_BYTES, timeout: DEFAULT_TIMEOUT_SECONDS)
      new(max_bytes:, timeout:).fetch_asset(url)
    end

    def self.asset_from_bytes(bytes, format:)
      normalized = normalize_format(format)
      return nil if normalized.nil? || bytes.nil? || bytes.empty? || bytes.bytesize > DEFAULT_MAX_BYTES

      { "format" => normalized, "data_base64" => Base64.strict_encode64(bytes) }
    end

    def self.normalize_format(ext_or_mime)
      raw = ext_or_mime.to_s.downcase.strip.split(";").first.to_s
      return CONTENT_TYPE_TO_FORMAT[raw] if CONTENT_TYPE_TO_FORMAT.key?(raw)

      ext = raw.delete_prefix(".")
      SUPPORTED_FORMATS.include?(ext) ? ext : nil
    end

    def initialize(max_bytes: DEFAULT_MAX_BYTES, timeout: DEFAULT_TIMEOUT_SECONDS)
      @max_bytes = max_bytes
      @timeout = timeout
    end

    def fetch_asset(url)
      return decode_data_uri(url) if url.to_s.downcase.start_with?("data:image/")

      fetch_remote_url(url, redirects_left: MAX_REDIRECTS, deadline: Process.clock_gettime(Process::CLOCK_MONOTONIC) + @timeout)
    rescue StandardError
      nil
    end

    private
      def decode_data_uri(uri_string)
        match = /\Adata:(image\/[a-z0-9.+-]+);base64,(.+)\z/i.match(uri_string.to_s)
        return nil unless match

        format = self.class.normalize_format(match[1])
        return nil unless format

        raw_bytes = Base64.decode64(match[2])
        return nil if raw_bytes.empty? || raw_bytes.bytesize > @max_bytes

        detected_format = sniff_format(raw_bytes)
        return nil unless detected_format && SUPPORTED_FORMATS.include?(detected_format)

        { "format" => detected_format, "data_base64" => Base64.strict_encode64(raw_bytes) }
      end

      def fetch_remote_url(url, redirects_left:, deadline:)
        remaining = deadline - Process.clock_gettime(Process::CLOCK_MONOTONIC)
        return nil if remaining <= 0

        uri = URI.parse(url.to_s)
        return nil unless uri.is_a?(URI::HTTP) || uri.is_a?(URI::HTTPS)
        return nil if uri.host.nil? || uri.host.empty?

        resolved_ip = resolve_public_ip(uri.host)
        return nil if resolved_ip.nil?

        http = Net::HTTP.new(uri.host, uri.port)
        http.ipaddr = resolved_ip if http.respond_to?(:ipaddr=)
        http.use_ssl = uri.scheme == "https"
        http.open_timeout = [remaining, @timeout].min
        http.read_timeout = [remaining, @timeout].min

        request = Net::HTTP::Get.new(uri.request_uri)
        request["Accept-Encoding"] = "identity"

        body = +""
        redirect_location = nil

        http.request(request) do |response|
          if response.is_a?(Net::HTTPRedirection) && redirects_left.positive?
            redirect_location = response["location"]
            break
          end

          return nil unless response.is_a?(Net::HTTPSuccess)

          content_length = response["content-length"]&.to_i
          return nil if content_length && content_length > @max_bytes

          response.read_body do |chunk|
            return nil if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline

            body << chunk
            return nil if body.bytesize > @max_bytes
          end
        end

        if redirect_location
          next_uri = URI.join(uri, redirect_location).to_s
          return fetch_remote_url(next_uri, redirects_left: redirects_left - 1, deadline: deadline)
        end

        return nil if body.empty?

        detected_format = sniff_format(body)
        return nil unless detected_format && SUPPORTED_FORMATS.include?(detected_format)

        { "format" => detected_format, "data_base64" => Base64.strict_encode64(body) }
      end

      def resolve_public_ip(host)
        addresses = Resolv.getaddresses(host)
        return nil if addresses.empty?

        parsed = addresses.filter_map do |addr|
          IPAddr.new(addr)
        rescue IPAddr::InvalidAddressError
          nil
        end
        return nil if parsed.empty?
        return nil if parsed.any? { |ip| PRIVATE_RANGES.any? { |range| range.include?(ip) } }

        parsed.first.to_s
      end

      def sniff_format(bytes)
        return "png" if bytes.start_with?("\x89PNG\r\n\x1a\n".b)
        return "jpeg" if bytes.start_with?("\xFF\xD8\xFF".b)
        return "webp" if bytes.bytesize >= 12 && bytes[0, 4] == "RIFF".b && bytes[8, 4] == "WEBP".b

        nil
      end
  end
end
