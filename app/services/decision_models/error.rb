# frozen_string_literal: true

module DecisionModels
  class Error < StandardError; end

  class ConfigurationError < Error; end
  class TransportError < Error; end
  class ModelUnavailableError < Error; end
  class ResponseError < Error; end

  class RequestError < Error
    attr_reader :status_code, :error_body

    def initialize(message, status_code: nil, error_body: nil)
      @status_code = status_code
      @error_body = error_body
      super(message)
    end

    def invalid_image_error?
      text = [message, error_body].compact.join(" ").downcase
      text.include?("invalid image") || text.include?("invalid_image") || text.include?("image dimension")
    end
  end
end
