# frozen_string_literal: true

require "json"
require "uri"

module Newsman
  # The value of a parameter that is not sent. The generated methods use it as the default of
  # their optional parameters; +nil+ is sent as null.
  NotGiven = Class.new do
    def inspect = "Newsman::NOT_GIVEN"
    alias_method :to_s, :inspect
  end
  NOT_GIVEN = NotGiven.new.freeze

  # Calls the NewsMAN API V2. Make one and share it: it is safe for use by many threads at once.
  #
  #   client = Newsman::Client.new(ENV.fetch("NEWSMAN_API_TOKEN")) # "<user id>-<api key>"
  #   lists = client.list.all
  #   client.subscriber.save_subscribe(list_id: 12345, email: "ana@example.org", ip: "203.0.113.7")
  #
  # Every API namespace is a method (+client.subscriber+, +client.transactional+, ...) with one
  # method per operation. #call, #call_csv and #paginate take the API's own operation names.
  class Client
    DEFAULT_ENDPOINT = "https://api.newsman.app/v2/"
    DEFAULT_TIMEOUT = 30
    DEFAULT_MAX_RETRIES = 2
    DEFAULT_RETRY_DELAY = 0.5
    # How long NewsMAN refuses an account after its rate limit was hit, plus a margin.
    RATE_LIMIT_WAIT = 61
    # A GET operation whose query string would be longer is sent as POST with a JSON body, which
    # NewsMAN accepts for every GET operation.
    MAX_QUERY_STRING_LENGTH = 4096
    TOKEN_PATTERN = /\A[0-9]+-[A-Za-z0-9]+\z/
    OPERATION_PATTERN = /\A([a-z][a-z0-9]*)\.([A-Za-z][A-Za-z0-9_]*)\z/
    SETTINGS = %i[endpoint timeout user_agent_suffix text_protection max_retries retry_delay
                  wait_on_rate_limit rate_limiter transport logger sleep random].freeze
    private_constant :TOKEN_PATTERN, :OPERATION_PATTERN, :SETTINGS

    # @return [String] the API endpoint the client calls
    attr_reader :endpoint
    # @return [Numeric] the timeout of one HTTP call, in seconds
    attr_reader :timeout
    # @return [Integer] how many times a failed call that is safe to repeat is tried again
    attr_reader :max_retries
    # @return [Numeric] the wait before the first retry, in seconds
    attr_reader :retry_delay
    # @return [#acquire, nil] the client-side rate limiter
    attr_reader :rate_limiter
    # @return [String, nil] the text added to the User-Agent
    attr_reader :user_agent_suffix

    # @param token [String, nil] the authorization token, "<user_id>-<api_key>"; or give
    #   user_id and api_key
    # @param user_id [String, Integer, nil] the numeric user id
    # @param api_key [String, nil] the API key
    # @param endpoint [String] the API endpoint; https, or http for localhost only
    # @param timeout [Numeric] seconds for connecting, and for each read and write
    # @param user_agent_suffix [String, nil] text added to the User-Agent, "my-shop/2.1"
    # @param text_protection [Boolean] protects text values NewsMAN would read as JSON ("1e3",
    #   "true", "null"); leave it on unless the API changes
    # @param max_retries [Integer] how many times a failed call that is safe to repeat is tried
    #   again (0 turns retries off). Reads are retried after a network failure, a server error
    #   or an unreadable 5xx answer; writes only when the connection could not be made at all
    # @param retry_delay [Numeric] the wait before the first retry, in seconds; it doubles for
    #   each next one, plus up to a quarter at random
    # @param wait_on_rate_limit [Boolean] a call that hit the account-wide rate limit waits 61
    #   seconds (the time NewsMAN refuses the account) and is tried once more
    # @param rate_limiter [#acquire, nil] a client-side rate limiter (MemoryRateLimiter)
    # @param transport [#call, nil] sends the requests (default NetHTTPTransport; the mock of
    #   Newsman::Testing in tests)
    # @param logger [Logger, nil] logs every call (operation, HTTP method and status, duration,
    #   error code; never the token, the parameters or the answer)
    # @param sleep [#call, nil] waits a number of seconds between retries (tests)
    # @param random [#call, nil] returns a Float in [0, 1) for the spread of the retries (tests)
    # @raise [InvalidArgumentError] when a setting cannot be used
    def initialize(token = nil, user_id: nil, api_key: nil, **settings)
      unknown = settings.keys - SETTINGS
      if unknown.any?
        raise ::ArgumentError,
              "unknown keyword#{"s" if unknown.length > 1}: #{unknown.map(&:inspect).join(", ")}"
      end

      @token = read_token(token, user_id, api_key).freeze
      @namespaces = {}
      configure(
        endpoint: DEFAULT_ENDPOINT, timeout: DEFAULT_TIMEOUT, user_agent_suffix: nil,
        text_protection: true, max_retries: DEFAULT_MAX_RETRIES, retry_delay: DEFAULT_RETRY_DELAY,
        wait_on_rate_limit: false, rate_limiter: nil, transport: nil, logger: nil, sleep: nil, random: nil
      )
      configure(**settings)
      @transport ||= NetHTTPTransport.new
    end

    # A copy of the client with some settings changed; the copy shares the transport, the rate
    # limiter and the logger unless the settings replace them. The client itself is not changed.
    #
    #   no_retry = client.with(max_retries: 0)
    #
    # @return [Client]
    def with(**settings)
      unknown = settings.keys - SETTINGS
      if unknown.any?
        raise ::ArgumentError,
              "unknown keyword#{"s" if unknown.length > 1}: #{unknown.map(&:inspect).join(", ")}"
      end

      copy = clone
      copy.instance_variable_set(:@namespaces, {})
      copy.send(:configure, **settings)
      copy
    end

    # @return [String] the numeric user id, the part of the token before the dash
    def user_id = @token.split("-", 2).first

    # @return [String] the User-Agent header the client sends
    def user_agent
      ua = "newsman-sdk-ruby/#{VERSION} ruby/#{RUBY_VERSION}"
      @user_agent_suffix ? "#{ua} #{@user_agent_suffix}" : ua
    end

    # @return [Boolean] whether text values are protected (see #initialize)
    def text_protection? = @text_protection

    # Waits a number of seconds with the client's own wait (the one given as +sleep:+), so the
    # parts of the SDK built on a client (the importer) never wait for real in tests.
    #
    # @api private
    def pause(seconds) = @sleep.call(seconds)

    # @return [Boolean] whether a call that hit the account rate limit waits and is tried again
    def wait_on_rate_limit? = @wait_on_rate_limit

    def inspect = "#<Newsman::Client user_id=#{user_id} endpoint=#{@endpoint}>"
    alias to_s inspect

    # Calls an operation by its API name, with the parameters by their API names, and returns
    # the decoded answer.
    #
    #   client.call("list.count", list_id: 12345)
    #   client.call("list.count", { "list_id" => 12345 })
    #
    # The HTTP verb is the one NewsMAN documents for the operation: GET with the parameters in
    # the query string, or POST with a JSON body. An operation the SDK does not know yet is sent
    # as POST. A parameter whose value is nil is sent as null; one whose value is NOT_GIVEN is
    # not sent. A parameter NewsMAN requires but accepts as null is sent as null when left out.
    #
    # @param operation [String] "namespace.method", for example "subscriber.saveSubscribe"
    # @param params [Hash] the parameters (String or Symbol keys)
    # @return [Object] the answer: Hash, Array, String, Integer, Float, true, false or nil
    # @raise [APIError] when NewsMAN refuses the call
    # @raise [Newsman::Error] for every other failure (network, unexpected answer, bad input)
    def call(operation, params = nil, **named)
      body = execute(operation, merge(params, named), csv: false)
      JSON.parse(body, allow_nan: false)
    end

    # Calls one of the operations that can answer with CSV text (+operation_info(id).csv?+)
    # and returns the text. The others answer with error code 405.
    #
    # @return [String]
    def call_csv(operation, params = nil, **named)
      execute(operation, merge(params, named), csv: true)
    end

    # What a call sends, without sending it (the dry run of the command line tool, tests).
    #
    # @return [HTTPRequest]
    def build_request(operation, params = nil, csv: false, **named)
      request_for(operation, Encoding.normalize(operation, merge(params, named)), csv)
    end

    private

    def merge(params, named)
      return named if params.nil?
      raise InvalidArgumentError, "The parameters must be a Hash of parameter name => value." unless params.is_a?(Hash)

      named.empty? ? params : params.merge(named)
    end

    def read_token(token, user_id, api_key)
      give = "Give the NewsMAN authorization token, or the user id and the API key."
      if token.nil?
        raise InvalidArgumentError, give if user_id.nil? || api_key.nil?

        token = "#{user_id.to_s.strip}-#{api_key.to_s.strip}"
      elsif !token.is_a?(String)
        raise InvalidArgumentError, give
      elsif !user_id.nil? || !api_key.nil?
        raise InvalidArgumentError, "Give the authorization token or the user id and the API key, not both."
      end
      token = token.to_s.strip
      unless TOKEN_PATTERN.match?(token)
        raise InvalidArgumentError, "The NewsMAN authorization token must be the numeric user id and the " \
                                    "API key joined by a dash: \"<user_id>-<api_key>\"."
      end
      token
    end

    def configure(**settings)
      settings.each do |name, value|
        case name
        when :endpoint then @endpoint = read_endpoint(value)
        when :timeout
          unless value.is_a?(Numeric) && value.positive? && value.finite?
            raise InvalidArgumentError,
                  "The timeout must be greater than zero."
          end

          @timeout = value
        when :user_agent_suffix then @user_agent_suffix = read_suffix(value)
        when :text_protection then @text_protection = value ? true : false
        when :max_retries
          unless value.is_a?(Integer) && value >= 0
            raise InvalidArgumentError,
                  "The number of retries must be zero or more."
          end

          @max_retries = value
        when :retry_delay
          unless value.is_a?(Numeric) && value >= 0 && value.finite?
            raise InvalidArgumentError, "The retry delay cannot be negative."
          end

          @retry_delay = value
        when :wait_on_rate_limit then @wait_on_rate_limit = value ? true : false
        when :rate_limiter
          if value && !value.respond_to?(:acquire)
            raise InvalidArgumentError, "The rate limiter must have an acquire(operation) method."
          end

          @rate_limiter = value
        when :transport
          if value && !value.respond_to?(:call)
            raise InvalidArgumentError, "The transport must have a call(request, timeout) method."
          end

          @transport = value || (@transport.nil? ? nil : NetHTTPTransport.new)
        when :logger
          if value && !%i[debug info warn error].all? { |level| value.respond_to?(level) }
            raise InvalidArgumentError, "The logger must have debug, info, warn and error methods."
          end

          @logger = value
        when :sleep then @sleep = value || ->(seconds) { Kernel.sleep(seconds) }
        when :random then @random = value || -> { Kernel.rand }
        end
      end
    end

    def read_endpoint(value)
      bad = "The NewsMAN API endpoint must be an absolute https URL."
      # Not String#strip, which also takes a NUL away.
      endpoint = value.to_s.gsub(/\A\s+|\s+\z/, "")
      raise InvalidArgumentError, bad if endpoint.empty? || endpoint.match?(/[\x00-\x20\x7f]/)

      uri = begin
        URI.parse(endpoint)
      rescue URI::Error
        raise InvalidArgumentError, bad
      end
      raise InvalidArgumentError, bad unless %w[http https].include?(uri.scheme) && uri.host && !uri.host.empty?
      raise InvalidArgumentError, bad unless uri.port.between?(1, 65_535)

      host = uri.host.delete_prefix("[").delete_suffix("]")
      if uri.scheme == "http" && !%w[localhost 127.0.0.1 ::1].include?(host)
        raise InvalidArgumentError, "The NewsMAN API endpoint must use https: the authorization token would " \
                                    "travel unencrypted over http."
      end
      if uri.userinfo || endpoint.include?("?") || endpoint.include?("#")
        raise InvalidArgumentError, "The NewsMAN API endpoint must not carry credentials, a query string or a fragment."
      end

      "#{endpoint.sub(%r{/+\z}, "")}/"
    end

    def read_suffix(value)
      return nil if value.nil?
      raise InvalidArgumentError, "The User-Agent suffix must be text." unless value.is_a?(String)

      suffix = value.strip
      if suffix.match?(/[\x00-\x1f\x7f]/)
        raise InvalidArgumentError,
              "The User-Agent suffix must not contain control characters."
      end
      raise InvalidArgumentError, "The User-Agent suffix must be plain ASCII text." unless suffix.ascii_only?

      suffix.empty? ? nil : suffix
    end

    def request_for(operation, params, csv)
      m = OPERATION_PATTERN.match(operation.to_s)
      unless m
        raise InvalidArgumentError,
              "The operation must be \"namespace.method\", for example \"subscriber.saveSubscribe\"."
      end

      entry = REGISTRY[operation]
      types = {}
      entry&.params&.each_with_index do |(name, type), i|
        types[name] = type
        # NewsMAN requires some parameters even when they are null.
        params[name] = nil if i < entry.required && !params.key?(name) && type.split("|").include?("null")
      end
      pairs = Encoding.order(entry, params)
      pairs = Encoding.protect_text(pairs, types) if @text_protection

      url = "#{@endpoint}#{m[1]}/#{m[2]}#{".csv" if csv}"
      headers = {
        "Authorization" => "Bearer #{@token}",
        "Accept" => csv ? "text/csv, application/json" : "application/json",
        "User-Agent" => user_agent
      }
      if entry&.http == "GET"
        query = Encoding.query_string(pairs)
        if query.length <= MAX_QUERY_STRING_LENGTH
          return HTTPRequest.new(http_method: "GET", url: query.empty? ? url : "#{url}?#{query}", headers: headers,
                                 body: nil)
        end
      end
      headers["Content-Type"] = "application/json"
      HTTPRequest.new(http_method: "POST", url: url, headers: headers, body: Encoding.json_object(pairs))
    end

    # One API call, with the rate limiter and the retries around it. Returns the body.
    def execute(operation, params, csv:)
      request = request_for(operation, Encoding.normalize(operation, params), csv)
      retries = 0
      waited_on_rate_limit = false
      loop do
        @rate_limiter&.acquire(operation)
        begin
          return attempt(operation, request, csv)
        rescue RateLimitError => e
          raise if waited_on_rate_limit || !@wait_on_rate_limit || e.method_limit? || e.client_side?

          waited_on_rate_limit = true
          delay = RATE_LIMIT_WAIT
        rescue APIError, TransportError, InvalidResponseError => e
          raise unless retries < @max_retries && retryable?(operation, e)

          base = @retry_delay * (2**retries)
          # Spreads the retries of many clients apart.
          delay = base + (base * @random.call * 0.25)
          retries += 1
        end
        log(:info, "NewsMAN API call #{operation} is tried again in #{(delay * 1000).round} ms")
        @sleep.call(delay)
      end
    end

    # A failure is tried again only when repeating the call cannot do a thing twice.
    def retryable?(operation, error) = Newsman.retryable?(error, repeatable: Newsman.read?(operation))

    # One try. The log never holds the token, the parameters or the answer.
    def attempt(operation, request, csv)
      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      took = -> { "#{((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round} ms" }
      begin
        response = @transport.call(request, @timeout)
      rescue TransportError => e
        log(:error,
            "NewsMAN API call #{operation} got no response: #{e.message} (#{request.http_method}, #{took.call})")
        raise
      end
      begin
        body = csv ? read_csv(operation, response) : read_json(operation, response)
      rescue APIError => e
        log(:warn, "NewsMAN API call #{operation} failed with code #{e.code}: #{e.message} " \
                   "(#{request.http_method}, HTTP #{response.status}, #{took.call})")
        raise
      rescue InvalidResponseError => e
        log(:error, "NewsMAN API call #{operation} returned an unexpected response: #{e.message} " \
                    "(#{request.http_method}, HTTP #{response.status}, #{took.call})")
        raise
      end
      log(:debug,
          "NewsMAN API call #{operation} succeeded (#{request.http_method}, HTTP #{response.status}, #{took.call})")
      body
    end

    def read_json(operation, response)
      body = response.body.to_s
      data = parse_json(body)
      if data.equal?(INVALID)
        raise InvalidResponseError.new(
          "NewsMAN answered #{operation} with HTTP #{response.status} and a body that is not JSON.",
          operation: operation, status: response.status, body: body
        )
      end
      error = error_from_envelope(operation, response.status, data)
      raise error if error

      if response.status != 200
        raise InvalidResponseError.new(
          "NewsMAN answered #{operation} with HTTP #{response.status} and no error envelope.",
          operation: operation, status: response.status, body: body
        )
      end
      body.strip
    end

    # A CSV call answers HTTP 200 with the file; errors still come as the JSON envelope.
    def read_csv(operation, response)
      body = response.body.to_s
      return body if response.status == 200 && !response.content_type.downcase.include?("json")

      data = parse_json(body)
      error = data.equal?(INVALID) ? nil : error_from_envelope(operation, response.status, data)
      raise error if error

      raise InvalidResponseError.new("NewsMAN answered #{operation} with HTTP #{response.status} and no CSV.",
                                     operation: operation, status: response.status, body: body)
    end

    INVALID = Object.new.freeze
    private_constant :INVALID

    def parse_json(body)
      return INVALID unless Encoding.valid_json?(body)

      JSON.parse(body, allow_nan: false)
    rescue JSON::ParserError, ::EncodingError
      INVALID
    end

    def error_from_envelope(operation, status, data)
      return nil unless data.is_a?(Hash) && data["err"] == true

      code = scalar_text(data["code"])
      message = scalar_text(data["message"])
      return nil if code.nil? || message.nil?

      APIError.build(message, code[/\A\s*([+-]?[0-9]+)/, 1].to_i, operation, status)
    end

    def scalar_text(value)
      case value
      when String then value
      when true, false, Integer then value.to_s
      when Float then value.finite? && value == value.truncate && value.abs < 1e18 ? value.to_i.to_s : value.to_s
      end
    end

    def log(level, message)
      @logger&.public_send(level, message)
    rescue StandardError
      nil
    end
  end

  # The base of the API namespace classes: +client.subscriber+ is a Newsman::API::Subscriber.
  class Namespace
    # @param client [Client]
    def initialize(client)
      @client = client
    end

    def inspect = "#<#{self.class.name}>"

    private

    def invoke(operation, params, non_null)
      @client.call(operation, checked(operation, params, non_null))
    end

    def invoke_csv(operation, params, non_null)
      @client.call_csv(operation, checked(operation, params, non_null))
    end

    def checked(operation, params, non_null)
      non_null.each do |name|
        raise InvalidArgumentError, "#{operation}: the parameter #{name} is required." if params[name].nil?
      end
      params
    end
  end
end
