# frozen_string_literal: true

require "json"
require "net/http"
require "openssl"
require "uri"

module DecisionModels
  # Thin HTTP client for OpenRouter's Decisions API (`POST /api/v1/decisions`),
  # targeting non-autoregressive decision models such as `typesafe/jev-1.16`.
  #
  # Wire contract verified against OpenRouter:
  # - `noul`: `{ type: "noul", instructions: "..." }` -> `{ type: "noul", noul: 0.0..1.0 }`
  # - `choice`: `{ type: "choice", instructions: "...", criteria: { key => desc } }` (2..255 options)
  # - `score`: `{ type: "score", instructions: "...", criteria: ["level 0", ...] }` (2..255 levels)
  # - `assets`: `{ asset_id => { format: "png"|"jpg"|"jpeg"|"webp"|"pdf", data_base64: "..." } }`
  class Client
    MIN_CRITERIA_OPTIONS = 2
    MAX_CRITERIA_OPTIONS = 255
    MAX_QUESTIONS_PER_REQUEST = 1_000
    SUPPORTED_ASSET_FORMATS = %w[png jpg jpeg webp pdf].freeze
    MODEL_UNAVAILABLE_PATTERNS = [
      /model .+ does not exist/i,
      /model_not_found/i,
      /no endpoints found for/i,
    ].freeze

    def self.noul(instructions)
      raise ConfigurationError, "noul instructions must be present" if instructions.to_s.strip.empty?

      { "type" => "noul", "instructions" => instructions.to_s }
    end

    def self.choice(instructions, criteria:)
      raise ConfigurationError, "choice instructions must be present" if instructions.to_s.strip.empty?
      raise ConfigurationError, "choice criteria must be a Hash" unless criteria.is_a?(Hash)

      size = criteria.size
      unless size.between?(MIN_CRITERIA_OPTIONS, MAX_CRITERIA_OPTIONS)
        raise ConfigurationError, "choice criteria must have #{MIN_CRITERIA_OPTIONS}..#{MAX_CRITERIA_OPTIONS} options (got #{size})"
      end

      normalized = criteria.each_with_object({}) { |(k, v), acc| acc[k.to_s] = v.to_s }
      { "type" => "choice", "instructions" => instructions.to_s, "criteria" => normalized }
    end

    def self.score(instructions, criteria:)
      raise ConfigurationError, "score instructions must be present" if instructions.to_s.strip.empty?
      raise ConfigurationError, "score criteria must be an Array" unless criteria.is_a?(Array)

      size = criteria.size
      unless size.between?(MIN_CRITERIA_OPTIONS, MAX_CRITERIA_OPTIONS)
        raise ConfigurationError, "score criteria must have #{MIN_CRITERIA_OPTIONS}..#{MAX_CRITERIA_OPTIONS} levels (got #{size})"
      end

      { "type" => "score", "instructions" => instructions.to_s, "criteria" => criteria.map(&:to_s) }
    end

    def initialize(
      api_key: nil,
      model: nil,
      decisions_url: nil,
      timeout: Config::DEFAULT_TIMEOUT_SECONDS,
      open_timeout: nil,
      http_adapter: nil
    )
      @api_key = Config.api_key(override: api_key)
      @model = Config.model(override: model)
      @decisions_url = Config.decisions_url(override: decisions_url)
      @timeout = timeout
      @open_timeout = open_timeout || [timeout, 3].min
      @http_adapter = http_adapter
    end

    def configured?
      !@api_key.to_s.strip.empty?
    end

    def decide(state:, questions:, assets: nil, model: nil)
      raise ConfigurationError, "OPENROUTER_API_KEY is not configured" unless configured?
      raise ConfigurationError, "questions must be a non-empty Hash" unless questions.is_a?(Hash) && !questions.empty?

      if questions.size > MAX_QUESTIONS_PER_REQUEST
        raise ConfigurationError, "Too many questions (#{questions.size} > #{MAX_QUESTIONS_PER_REQUEST})"
      end

      payload = {
        "model" => model || @model,
        "state" => state,
        "questions" => stringify_questions(questions),
      }
      if assets && !assets.empty?
        payload["assets"] = validate_assets(assets)
      end

      started_at = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      status_code, body = post_json(payload)
      latency_ms = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started_at) * 1000.0).round(1)

      parse_response(status_code:, body:, latency_ms:)
    end

    private
      def stringify_questions(questions)
        questions.each_with_object({}) do |(key, definition), acc|
          raise ConfigurationError, "Question #{key} must be a Hash" unless definition.is_a?(Hash)

          acc[key.to_s] = deep_stringify_keys(definition)
        end
      end

      def validate_assets(assets)
        raise ConfigurationError, "assets must be a Hash" unless assets.is_a?(Hash)

        assets.each_with_object({}) do |(key, asset), acc|
          raise ConfigurationError, "Asset #{key} must be a Hash" unless asset.is_a?(Hash)

          normalized = deep_stringify_keys(asset)
          format = normalized["format"].to_s.downcase
          unless SUPPORTED_ASSET_FORMATS.include?(format)
            raise ConfigurationError, "Unsupported asset format #{format.inspect} for #{key}"
          end

          data_b64 = normalized["data_base64"].to_s
          raise ConfigurationError, "Missing data_base64 for asset #{key}" if data_b64.empty?

          acc[key.to_s] = { "format" => format, "data_base64" => data_b64 }
        end
      end

      def deep_stringify_keys(value)
        case value
        when Hash
          value.each_with_object({}) { |(k, v), acc| acc[k.to_s] = deep_stringify_keys(v) }
        when Array
          value.map { |item| deep_stringify_keys(item) }
        else
          value
        end
      end

      def post_json(payload)
        if @http_adapter
          return @http_adapter.call(url: @decisions_url, payload: payload, headers: request_headers, timeout: @timeout)
        end

        uri = URI.parse(@decisions_url)
        http = Net::HTTP.new(uri.host, uri.port)
        http.use_ssl = uri.scheme == "https"
        http.open_timeout = @open_timeout
        http.read_timeout = @timeout

        request = Net::HTTP::Post.new(uri.request_uri)
        request_headers.each { |k, v| request[k] = v }
        request.body = JSON.generate(payload)

        response = http.request(request)
        [response.code.to_i, response.body.to_s]
      rescue Net::OpenTimeout, Net::ReadTimeout, Net::WriteTimeout, Net::ProtocolError,
             Net::HTTPBadResponse, Net::HTTPHeaderSyntaxError, Errno::ECONNREFUSED,
             Errno::ECONNRESET, Errno::EHOSTUNREACH, Errno::ETIMEDOUT, Errno::EPIPE,
             Errno::ENETUNREACH, Errno::ECONNABORTED, SocketError, IOError,
             OpenSSL::OpenSSLError, EOFError => e
        raise TransportError, "#{e.class}: #{e.message}"
      rescue URI::InvalidURIError => e
        raise ConfigurationError, "Invalid Decisions API URL: #{e.message}"
      end

      def request_headers
        {
          "Authorization" => "Bearer #{@api_key}",
          "Content-Type" => "application/json",
          "Accept" => "application/json",
          "Accept-Encoding" => "identity",
        }
      end

      def parse_response(status_code:, body:, latency_ms:)
        if status_code >= 500 || status_code == 429 || status_code == 408
          parsed = safe_parse_json(body)
          raise TransportError, extract_error_message(parsed, body, "HTTP #{status_code}")
        end

        if status_code == 404
          parsed = safe_parse_json(body)
          raise ModelUnavailableError, extract_error_message(parsed, body, "HTTP 404")
        end

        if status_code >= 400
          parsed = safe_parse_json(body)
          message = extract_error_message(parsed, body, "HTTP #{status_code}")
          raise ModelUnavailableError, message if model_unavailable_message?(message)

          raise RequestError.new(message, status_code: status_code, error_body: body.to_s[0, 1000])
        end

        unless (200..299).cover?(status_code)
          raise TransportError, "Unexpected HTTP #{status_code} from Decisions API"
        end

        parsed = parse_json(body)
        raise ResponseError, "Unexpected non-Hash JSON response" unless parsed.is_a?(Hash)

        # OpenRouter can return an upstream outage wrapped in a 200 JSON body
        # with a non-empty `"error"` and no `"answers"`.
        if parsed["answers"].nil? && parsed["error"].is_a?(Hash) && !parsed["error"].empty?
          message = extract_error_message(parsed, body, "Upstream error in 200 body")
          raise ModelUnavailableError, message if model_unavailable_message?(message)

          raise TransportError, message
        end

        Response.new(raw: parsed, latency_ms: latency_ms)
      end

      def safe_parse_json(body)
        JSON.parse(body)
      rescue JSON::ParserError
        nil
      end

      def parse_json(body)
        JSON.parse(body)
      rescue JSON::ParserError => e
        raise ResponseError, "Invalid JSON from Decisions API: #{e.message}"
      end

      def extract_error_message(parsed, body, fallback)
        if parsed.is_a?(Hash)
          err = parsed["error"]
          return err["message"].to_s if err.is_a?(Hash) && !err["message"].to_s.empty?
          return err.to_s if !err.nil? && !err.to_s.empty?
        end

        snippet = body.to_s.strip[0, 500]
        snippet.empty? ? fallback : snippet
      end

      def model_unavailable_message?(message)
        MODEL_UNAVAILABLE_PATTERNS.any? { |pattern| pattern.match?(message.to_s) }
      end
  end
end
