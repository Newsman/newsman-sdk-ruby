# frozen_string_literal: true

module Newsman
  # API error codes that mean the same on every operation.
  module ErrorCode
    RATE_LIMIT = 15
    INVALID_AUTHORIZATION_HEADER = 21
    FORBIDDEN = 403
    NOT_FOUND = 404
    MISSING_PARAM = 407
    INTERNAL_ERROR = 500
    NO_SUCH_USER = 501
  end

  # Included by every error the SDK raises: +rescue Newsman::Error+ catches them all.
  module Error; end

  # NewsMAN refused the call and returned its error envelope
  # +{"err": true, "message": ..., "code": ...}+.
  #
  # The code is an API code, not an HTTP status: NewsMAN answers HTTP 400 for every error. The
  # same number can mean different things on different operations, so read the code together
  # with the operation. The subclasses are the errors that mean the same everywhere.
  class APIError < StandardError
    include Error

    # @return [Integer] the API error code of the envelope
    attr_reader :code
    # @return [String] the operation that failed, for example "subscriber.saveSubscribe"
    attr_reader :operation
    # @return [Integer] the HTTP status of the answer (400 for almost every error); 0 when the
    #   SDK's own rate limiter refused the call before it was sent
    attr_reader :status

    # Builds the most specific error for an error envelope. The account-level errors are told
    # apart by code and message, because operations reuse some of their codes (403, 404, 501)
    # with other meanings.
    #
    # @param message [String] the message of the envelope
    # @param code [Integer] the code of the envelope
    # @param operation [String] the operation that failed
    # @param status [Integer] the HTTP status of the answer
    # @return [APIError]
    def self.build(message, code, operation, status = 400)
      klass = case code
              when ErrorCode::RATE_LIMIT then RateLimitError
              when ErrorCode::INVALID_AUTHORIZATION_HEADER then AuthenticationError
              when ErrorCode::FORBIDDEN
                if message.match?(/\AInvalid API Key/i) then AuthenticationError
                elsif message.match?(/\AAPI method .+ not allowed for this key/i) then AccessDeniedError
                else APIError
                end
              when ErrorCode::NOT_FOUND
                message.match?(/\AUnknown (namespace|method)\b/i) ? UnknownOperationError : APIError
              when ErrorCode::MISSING_PARAM
                message.match?(/\AMissing required param/i) ? MissingParameterError : APIError
              when ErrorCode::INTERNAL_ERROR then ServerError
              when ErrorCode::NO_SUCH_USER
                message.match?(/\ANo such user found/i) ? AuthenticationError : APIError
              else APIError
              end
      klass.new(message, code, operation, status)
    end

    # @param message [String] the message of the envelope
    # @param code [Integer] the code of the envelope
    # @param operation [String] the operation that failed
    # @param status [Integer] the HTTP status of the answer
    def initialize(message, code, operation, status = 400)
      super(message)
      @code = code
      @operation = operation
      @status = status
    end

    def inspect = "#<#{self.class.name}: #{message.inspect} code=#{code} operation=#{operation} status=#{status}>"
  end

  # Code 15: the limit of the account or the limit of the operation was hit.
  class RateLimitError < APIError
    # @return [Boolean] true when the limit of the called operation was hit, false for the
    #   account limit
    def method_limit? = message.downcase.include?("for method")

    # @return [Boolean] true when the SDK's own rate limiter refused the call before it was sent
    def client_side? = status.zero?

    # The error a client-side rate limiter raises when a call would wait longer than it may. A
    # rate limiter of your own (one that keeps the calls in Redis, for instance) raises it too,
    # so its refusals look like the SDK's: same message, +client_side?+ true, the client does
    # not wait and try again.
    #
    #   limit = Newsman.operation_rate_limit("subscriber.saveSubscribe")
    #   raise Newsman::RateLimitError.client_side("subscriber.saveSubscribe", limit, 30, 12.5)
    #
    # @param operation [String] the operation that was refused
    # @param limit [Newsman::RateLimit] its limit, from Newsman.operation_rate_limit
    # @param allowed [Integer] the calls allowed here per window (Newsman::SlidingWindow#allowed)
    # @param wait [Numeric] the seconds until the next call is possible
    # @return [RateLimitError] with the code of the rate limit and the status 0
    def self.client_side(operation, limit, allowed, wait)
      who = limit.bucket == "account" ? "the account" : operation
      new("Client-side rate limit: #{who} allows #{allowed} calls per #{limit.seconds} seconds here; " \
          "the next call is possible in #{wait.ceil} seconds.", ErrorCode::RATE_LIMIT, operation, 0)
    end
  end

  # The token is wrong, unknown, or not "<user_id>-<api_key>".
  class AuthenticationError < APIError; end

  # The API key is a limited one and may not call this operation.
  class AccessDeniedError < APIError; end

  # Code 407: a required parameter was not sent.
  class MissingParameterError < APIError
    # @return [String, nil] the name of the missing parameter, nil when the message does not name it
    def parameter = message[/\AMissing required param\s+(\S+)/i, 1]
  end

  # NewsMAN does not know the namespace or the method.
  class UnknownOperationError < APIError; end

  # Code 500: NewsMAN reported an internal error.
  class ServerError < APIError; end

  # No HTTP answer was received: the host was not found, the connection failed, the call took
  # longer than the timeout, or the connection broke while the answer was read.
  class TransportError < StandardError
    include Error

    # @return [String, nil] a short name of the reason: "DNS", "CONNECT", "TLS", "TIMEOUT", or nil
    attr_reader :reason_code
    # @return [Exception, nil] the error of the HTTP library
    attr_reader :original

    # @param message [String]
    # @param reason_code [String, nil] "DNS", "CONNECT", "TLS", "TIMEOUT" or nil
    # @param connection_failed [Boolean] true when the connection could not be made at all
    # @param timed_out [Boolean] true when the timeout of the SDK stopped the call
    # @param original [Exception, nil] the error of the HTTP library
    def initialize(message, reason_code: nil, connection_failed: false, timed_out: false, original: nil)
      super(message)
      @reason_code = reason_code
      @connection_failed = connection_failed
      @timed_out = timed_out
      @original = original
    end

    # @return [Boolean] true when the connection could not be made at all, so nothing was sent
    def connection_failed? = @connection_failed

    # @return [Boolean] true when the timeout of the SDK stopped the call
    def timed_out? = @timed_out
  end

  # NewsMAN (or something between it and us) answered with a response the API does not
  # document: a body that is not JSON, or a status other than 200 without the error envelope.
  class InvalidResponseError < StandardError
    include Error

    # @return [String] the operation called
    attr_reader :operation
    # @return [Integer] the HTTP status
    attr_reader :status
    # @return [String] the first 500 bytes of the body
    attr_reader :body_excerpt

    def initialize(message, operation:, status:, body:)
      super(message)
      @operation = operation
      @status = status
      @body_excerpt = Newsman.excerpt(body)
    end
  end

  # The SDK was given something it cannot use: a bad token, a bad operation id, bad parameters.
  # Nothing was sent. It is also an ::ArgumentError.
  class InvalidArgumentError < ::ArgumentError
    include Error
  end

  # Whether a call that failed with this error may be sent again without doing a thing twice.
  # The client tries again by this rule (a read is repeatable); a job queue can use it for its own
  # retries, telling whether the job is repeatable.
  #
  #   rescue Newsman::Error => e
  #     retry if Newsman.retryable?(e, repeatable: true) && (tries += 1) < 3
  #
  # - The connection could not be made: nothing was sent, always true.
  # - A timeout, a broken connection, an internal error of NewsMAN, an HTTP 5xx answer: NewsMAN
  #   may have done the call, so only when it is repeatable.
  # - The rate limit: false. Nothing was done, but the call has to wait first (the client
  #   waits on its own); see RateLimitError.
  # - Any other refusal, bad input: false, the answer would be the same.
  #
  # @param error [Exception] what the call raised
  # @param repeatable [Boolean] true when doing the call twice does no more than doing it once
  #   (a read, a subscribe, an import); false for a send
  # @return [Boolean]
  def self.retryable?(error, repeatable:)
    case error
    when TransportError then repeatable || error.connection_failed?
    when ServerError then repeatable
    when InvalidResponseError then repeatable && error.status >= 500
    else false
    end
  end

  # @api private
  def self.excerpt(body)
    text = body.to_s.byteslice(0, 500).dup.force_encoding(::Encoding::UTF_8)
    text.valid_encoding? ? text : text.scrub("�")
  end
end
