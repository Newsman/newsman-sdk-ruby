# frozen_string_literal: true

require_relative "test_helper"
require "uri"
require "newsman/mcp"

# A FakeAPI that can also answer every request from a block, and reads back what was sent.
class AgentFakeAPI < FakeAPI
  # Every next request is answered by the block, given the parameters sent (as strings for a
  # GET, as decoded JSON for a POST).
  def always(&block)
    @always = block
    self
  end

  def call(request, timeout)
    return super unless @always

    @requests << request
    value = @always.call(AgentFakeAPI.params_of(request))
    Newsman::HTTPResponse.new(status: 200, headers: { "content-type" => "application/json" },
                              body: JSON.generate(value))
  end

  # The operation of a request: "subscriber.getByEmail".
  def self.operation_of(request)
    URI(request.url).path.split("/").last(2).join(".")
  end

  # The parameters of a request.
  def self.params_of(request)
    if request.http_method == "GET"
      query = URI(request.url).query
      query ? URI.decode_www_form(query).to_h : {}
    else
      JSON.parse(request.body)
    end
  end

  def last_params = AgentFakeAPI.params_of(last)
  def last_operation = AgentFakeAPI.operation_of(last)
end

# A rate limiter that fails with an error that is not of the SDK.
class BrokenLimiter
  def acquire(_operation) = raise("not ours")
end

module AgentTestClient
  # A client on an AgentFakeAPI that never sleeps; returns [client, api].
  def agent_client(**settings)
    api = AgentFakeAPI.new
    client = Newsman::Client.new(TEST_TOKEN, transport: api, sleep: ->(_) {}, random: -> { 0.0 }, **settings)
    [client, api]
  end
end
