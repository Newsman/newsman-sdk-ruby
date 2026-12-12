# frozen_string_literal: true

$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))
require "newsman/sdk"
require "json"
require "minitest/autorun"

TEST_TOKEN = "12345-0123456789abcdef0123456789abcdef"

module Minitest
  class Test
    # Test names as sentences: test "stops on an empty page" do ... end
    def self.test(name, &)
      method_name = "test_#{name.gsub(/[^A-Za-z0-9]+/, "_")}"
      raise "Test defined twice: #{name}" if method_defined?(method_name)

      define_method(method_name, &)
    end
  end
end

# A transport that answers from a queue and keeps every request. The last reply repeats.
class FakeAPI
  attr_reader :requests

  def initialize
    @replies = []
    @requests = []
  end

  def reply(value, status: 200)
    @replies << -> { Newsman::HTTPResponse.new(status: status, headers: { "content-type" => "application/json" }, body: JSON.generate(value)) }
    self
  end

  def reply_raw(status, body, headers = { "content-type" => "application/json" })
    @replies << -> { Newsman::HTTPResponse.new(status: status, headers: headers, body: body) }
    self
  end

  def reply_error(code, message, status: 400)
    reply({ "err" => true, "code" => code, "message" => message }, status: status)
  end

  def reply_csv(text)
    reply_raw(200, text, { "content-type" => "text/csv; charset=utf-8" })
  end

  def fail(error = Newsman::TransportError.new("The request to api.newsman.app failed: refused.",
                                               reason_code: "CONNECT", connection_failed: true))
    @replies << -> { raise error }
    self
  end

  def call(request, _timeout)
    @requests << request
    reply = @replies.length > 1 ? @replies.shift : @replies.first
    reply ? reply.call : Newsman::HTTPResponse.new(status: 200, headers: {}, body: "null")
  end

  def last = @requests.last
  def count = @requests.length
end

module TestClient
  # A client on a FakeAPI that never sleeps; returns [client, api, sleeps].
  def new_test_client(**settings)
    api = FakeAPI.new
    sleeps = []
    client = Newsman::Client.new(TEST_TOKEN, transport: api, sleep: ->(s) { sleeps << s }, random: lambda {
      0.0
    }, **settings)
    [client, api, sleeps]
  end

  def contract
    @contract ||= JSON.parse(File.read(File.expand_path("contract/php-sdk.json", __dir__)))
  end
end
