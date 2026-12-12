# frozen_string_literal: true

require "json"
require "uri"
require_relative "errors"
require_relative "transport"
require_relative "client"

module Newsman
  # Helpers for the tests of an application that uses the SDK. Nothing leaves the machine.
  #
  #   require "newsman/sdk"
  #
  #   api = Newsman::Testing::MockAPI.new
  #   api.reply([{ "list_id" => "1", "list_name" => "Main", "list_type" => "newsletter" }])
  #   client = api.client
  #
  #   client.list.all
  #   api.last_request.operation # => "list.all"
  module Testing
    # One request the client made. It cannot be changed.
    #
    # - http_method: "GET" or "POST"
    # - url: the whole address, query string included
    # - operation: the operation worked out from the address, for example "list.all"
    # - headers: header name (lower case) => value
    # - body: the JSON body of a POST; nil for a GET
    # - params: the parameters as the server would read them: the decoded JSON body of a POST,
    #   or the query string of a GET with every value still text
    # - timeout: the seconds the call was allowed to take
    RecordedRequest = Data.define(:http_method, :url, :operation, :headers, :body, :params, :timeout)

    # Raised by MockAPI for a request nobody prepared an answer for. It is not a StandardError, so
    # neither the client nor a +rescue => e+ of the code under test hides it: the test itself is
    # wrong.
    class UnexpectedRequestError < Exception # rubocop:disable Lint/InheritException
    end

    # Stands in for the NewsMAN API: answers with queued responses and records what was sent.
    # It is a transport: give it to +Newsman::Client.new(token, transport: api)+, or ask it for a
    # client with #client.
    #
    # Every method that queues an answer returns the mock, so the calls can be chained:
    #
    #   api.reply(["i1"]).reply_error(15, "Too many calls").fail
    #
    # It is safe for use by many threads at once.
    class MockAPI
      DEFAULT_TOKEN = "1-testkey"

      # @return [Array<RecordedRequest>] every request sent, oldest first
      def requests
        @lock.synchronize { @requests.dup }
      end

      def initialize
        @requests = []
        @queue = []
        @fallback = nil
        @lock = Mutex.new
      end

      # Queues a successful answer: HTTP 200 with the JSON-encoded result.
      #
      # @param result [Object] what the call returns (Hash, Array, String, Integer, ..., nil)
      # @return [MockAPI]
      def reply(result)
        reply_raw(200, JSON.generate(result))
      end

      # Queues an API error, the way NewsMAN refuses a call: HTTP 400 with the error envelope.
      #
      # @param code [Integer] the API error code
      # @param message [String] the message of the envelope
      # @param status [Integer] the HTTP status
      # @return [MockAPI]
      def reply_error(code, message, status: 400)
        reply_raw(status, JSON.generate({ "err" => true, "message" => message, "code" => code }))
      end

      # Queues a CSV answer.
      #
      # @param text [String] the file
      # @return [MockAPI]
      def reply_csv(text)
        reply_raw(200, text, { "content-type" => "text/csv;charset=UTF-8" })
      end

      # Queues a raw HTTP answer.
      #
      # @param status [Integer] the HTTP status
      # @param body [String] the body
      # @param headers [Hash{String => String}, nil] the headers (kept under lower-case names);
      #   Content-Type application/json when nil
      # @return [MockAPI]
      def reply_raw(status, body, headers = nil)
        names = headers.nil? ? { "content-type" => "application/json" } : headers
        response = HTTPResponse.new(status: status, headers: names.to_h { |name, value| [name.to_s.downcase, value] },
                                    body: body)
        push(response)
      end

      # Queues a network failure: the call raises a Newsman::TransportError.
      #
      # @param message [String] the message of the error
      # @param connection_failed [Boolean] true for a failure to connect, when nothing was sent
      #   (the only failure after which the client tries a write again)
      # @param timed_out [Boolean] true for a call stopped by the timeout
      # @param reason_code [String, nil] the reason_code of the error ("TIMEOUT" when timed_out)
      # @return [MockAPI]
      def fail(message = "The request to api.newsman.app failed: connection reset.", connection_failed: false,
               timed_out: false, reason_code: nil)
        push(TransportError.new(message, reason_code: timed_out ? "TIMEOUT" : reason_code,
                                         connection_failed: connection_failed, timed_out: timed_out))
      end

      # Queues a handler that works out the answer of the next request. It gets the
      # RecordedRequest and returns the result (JSON-encoded into an HTTP 200 answer) or a whole
      # Newsman::HTTPResponse.
      #
      #   api.reply_with { |request| request.params["list_id"].to_i * 2 }
      #
      # @return [MockAPI]
      def reply_with(handler = nil, &block)
        push(handler_of(handler, block))
      end

      # Answers every request for which nothing is queued, the same way as #reply_with. Without
      # it such a request raises UnexpectedRequestError. The last one given is the one used.
      #
      # @return [MockAPI]
      def always(handler = nil, &block)
        found = handler_of(handler, block)
        @lock.synchronize { @fallback = found }
        self
      end

      # @return [RecordedRequest, nil] the last request sent, nil when nothing was sent
      def last_request
        @lock.synchronize { @requests.last }
      end

      # @return [Integer] how many queued answers were not used yet
      def queued
        @lock.synchronize { @queue.length }
      end

      # The transport: answers a request of the client.
      #
      # @param request [Newsman::HTTPRequest]
      # @param timeout [Numeric]
      # @return [Newsman::HTTPResponse]
      # @raise [Newsman::TransportError] for a queued failure
      # @raise [UnexpectedRequestError] when nothing is queued and no handler stands by
      def call(request, timeout)
        recorded = record(request, timeout)
        queued = @lock.synchronize do
          @requests << recorded
          @queue.empty? ? nil : @queue.shift
        end
        if queued.nil?
          fallback = @lock.synchronize { @fallback }
          unless fallback
            raise UnexpectedRequestError,
                  "MockAPI has no queued response left for the request to #{request.url}."
          end

          return response_of(fallback.call(recorded))
        end
        raise queued if queued.is_a?(TransportError)
        return queued if queued.is_a?(HTTPResponse)

        response_of(queued.call(recorded))
      end

      # A client that talks to this mock, with no wait between retries.
      #
      # @param token [String] the authorization token; "1-testkey" when not given
      # @param settings [Hash] any setting of Newsman::Client.new
      # @return [Newsman::Client]
      def client(token: DEFAULT_TOKEN, **settings)
        Client.new(token, sleep: ->(_seconds) {}, **settings, transport: self)
      end

      def inspect = "#<Newsman::Testing::MockAPI requests=#{@requests.length} queued=#{queued}>"

      private

      def push(item)
        @lock.synchronize { @queue << item }
        self
      end

      def handler_of(handler, block)
        found = handler || block
        unless found.respond_to?(:call)
          raise InvalidArgumentError,
                "Give the handler as a block or as an object with a call method."
        end

        found
      end

      def response_of(result)
        return result if result.is_a?(HTTPResponse)

        HTTPResponse.new(status: 200, headers: { "content-type" => "application/json" }, body: JSON.generate(result))
      end

      def record(request, timeout)
        url = request.url.to_s
        body = request.body&.dup&.force_encoding(::Encoding::UTF_8)
        path, _, query = url.sub(%r{\A[a-z][a-z0-9+.-]*://[^/?#]*}i, "").partition("?")
        params = body.nil? ? query_params(query.sub(/#.*/m, "")) : body_params(body)
        segments = path.split("/").reject(&:empty?)
        method = (segments.pop || "").delete_suffix(".csv")
        namespace = segments.pop || ""
        headers = request.headers.to_h { |name, value| [name.to_s.downcase.freeze, value.to_s.freeze] }
        RecordedRequest.new(http_method: request.http_method.to_s.upcase.freeze, url: url.dup.freeze,
                            operation: "#{namespace}.#{method}".freeze, headers: headers.freeze,
                            body: body.freeze, params: deep_freeze(params), timeout: timeout)
      end

      def body_params(body)
        decoded = JSON.parse(body)
        decoded.is_a?(Hash) ? decoded : {}
      rescue JSON::ParserError, ::EncodingError
        {} # Not JSON: no parameters.
      end

      def query_params(query)
        query.split("&").each_with_object({}) do |pair, out|
          next if pair.empty?

          name, value = pair.split("=", 2)
          out[decode(name)] = decode(value.to_s)
        end
      end

      def decode(text)
        URI.decode_www_form_component(text)
      rescue ArgumentError
        text
      end

      def deep_freeze(value)
        case value
        when Hash then value.each_value { |item| deep_freeze(item) }
        when Array then value.each { |item| deep_freeze(item) }
        end
        value.freeze
      end
    end
  end
end
