# frozen_string_literal: true

require_relative "test_helper"
require "uri"

# What the tests of the core share: a transport that answers from a queue (then from a fallback)
# and records each request with the parameters as the server reads them.
class CoreAPI
  # One request the client sent: headers by lower-case name, the timeout it was given, the
  # operation and the parameters as NewsMAN reads them (query text, or the decoded JSON body).
  Recorded = Struct.new(:http_method, :url, :headers, :body, :timeout, :operation, :params, keyword_init: true)

  attr_reader :requests

  def initialize
    @queue = []
    @fallback = nil
    @requests = []
  end

  def reply(value, status: 200)
    reply_raw(status, JSON.generate(value))
  end

  def reply_raw(status, body, headers = { "content-type" => "application/json" })
    @queue << ->(_) { Newsman::HTTPResponse.new(status: status, headers: headers, body: body) }
    self
  end

  def reply_error(code, message, status: 400)
    reply({ "err" => true, "code" => code, "message" => message }, status: status)
  end

  def reply_csv(text)
    reply_raw(200, text, { "content-type" => "text/csv; charset=utf-8" })
  end

  # A network failure. By default the request left (connection_failed: false).
  def fail(message = "The request to api.newsman.app failed: connection reset.", connection_failed: false,
           timed_out: false, reason_code: nil)
    error = Newsman::TransportError.new(message, reason_code: timed_out ? "TIMEOUT" : reason_code,
                                                 connection_failed: connection_failed, timed_out: timed_out)
    @queue << ->(_) { raise error }
    self
  end

  # Answers the next request with what the block returns (a value sent as JSON).
  def reply_with(&block)
    @queue << ->(request) { json(block.call(request)) }
    self
  end

  # Answers every request for which nothing is queued.
  def always(&block)
    @fallback = block
    self
  end

  def queued = @queue.length
  def last = @requests.last
  def count = @requests.length

  def call(request, timeout)
    recorded = record(request, timeout)
    @requests << recorded
    return @queue.shift.call(recorded) unless @queue.empty?
    raise Minitest::Assertion, "No answer left for #{request.url}" unless @fallback

    json(@fallback.call(recorded))
  end

  private

  def json(value)
    Newsman::HTTPResponse.new(status: 200, headers: { "content-type" => "application/json" },
                              body: JSON.generate(value))
  end

  def record(request, timeout)
    url, query = request.url.split("?", 2)
    params = if request.body
               JSON.parse(request.body, max_nesting: false)
             else
               (query || "").split("&").to_h do |pair|
                 name, value = pair.split("=", 2)
                 [URI.decode_uri_component(name), URI.decode_uri_component(value.to_s)]
               end
             end
    namespace, method = url.split("/").last(2)
    Recorded.new(http_method: request.http_method, url: request.url, body: request.body, timeout: timeout,
                 headers: request.headers.to_h { |name, value| [name.downcase, value] },
                 operation: "#{namespace}.#{method.delete_suffix(".csv")}", params: params)
  end
end

# A logger that keeps its lines: [[level, message], ...].
class KeptLog
  attr_reader :lines

  def initialize = @lines = []
  def debug(message) = @lines << [:debug, message]
  def info(message) = @lines << [:info, message]
  def warn(message) = @lines << [:warn, message]
  def error(message) = @lines << [:error, message]
  def levels = @lines.map(&:first)
  def text = @lines.map(&:last).join("\n")
end

module CoreClient
  KEY = TEST_TOKEN.split("-", 2).last

  # A client on a CoreAPI that never sleeps; returns [client, api, sleeps].
  def core_client(api = CoreAPI.new, **settings)
    sleeps = []
    client = Newsman::Client.new(TEST_TOKEN, transport: api, sleep: ->(seconds) { sleeps << seconds },
                                             random: -> { 0.0 }, **settings)
    [client, api, sleeps]
  end

  # The error the block raises; fails when it raises none.
  def raised
    yield
  rescue StandardError => e
    e
  else
    flunk "Nothing was raised."
  end

  # Replaces a (public) method of an object for the time of the block.
  def replacing(object, name, replacement)
    original = object.method(name)
    owner = object.singleton_class
    owner.send(:remove_method, name) if owner.method_defined?(name, false)
    object.define_singleton_method(name, &replacement)
    yield
  ensure
    owner.send(:remove_method, name) if owner.method_defined?(name, false)
    object.define_singleton_method(name, original)
  end
end
