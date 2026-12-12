# frozen_string_literal: true

require_relative "test_helper"
require_relative "../lib/newsman/testing"
require "minitest/mock"

# The kit for the tests of an application that uses the SDK: Newsman::Testing::MockAPI.
class TestingTest < Minitest::Test
  MockAPI = Newsman::Testing::MockAPI

  def setup
    @api = MockAPI.new
    @client = @api.client
  end

  def raised(&)
    yield

    flunk "Nothing was raised."
  rescue Minitest::Assertion
    raise
  rescue Exception => e # rubocop:disable Lint/RescueException
    e
  end

  # -- the answers --------------------------------------------------------------------------

  test "answers with the queued results in order" do
    @api.reply([{ "list_id" => "1" }]).reply(5).reply(nil).reply("text").reply({ "a" => [true] })

    answers = Array.new(5) { @client.call("list.all") }

    assert_equal [[{ "list_id" => "1" }], 5, nil, "text", { "a" => [true] }], answers
    assert_equal 0, @api.queued
  end

  test "every method that queues gives the mock back" do
    api = MockAPI.new

    assert_same api, api.reply(1)
    assert_same api, api.reply_error(403, "Invalid API Key")
    assert_same api, api.reply_csv("a\n")
    assert_same api, api.reply_raw(200, "[]")
    assert_same api, api.fail
    assert_same(api, api.reply_with { 1 })
    assert_same(api, api.always { 1 })
    assert_equal 6, api.queued
  end

  test "reply error answers the way newsman refuses a call" do
    @api.reply_error(403, "Invalid API Key").reply_error(15, "Too many", status: 429)

    first = raised { @client.call("list.all") }
    second = raised { @client.call("list.all") }

    assert_kind_of Newsman::APIError, first
    assert_equal [403, "Invalid API Key", 400], [first.code, first.message, first.status]
    assert_kind_of Newsman::APIError, second
    assert_equal [15, 429], [second.code, second.status]
  end

  test "reply csv answers a csv call" do
    @api.reply_csv("id,subject\n1,Hello\n")

    assert_equal "id,subject\n1,Hello\n", @client.call_csv("newsletter.all", list_id: 1)
  end

  test "reply raw answers with any status body and headers" do
    @api.reply_raw(503, "<html>Down</html>", { "Content-Type" => "text/html", "Retry-After" => "5" })
    @api.reply_raw(200, "[1]")

    error = raised { @api.client(max_retries: 0).call("list.all") }

    assert_kind_of Newsman::InvalidResponseError, error
    assert_equal [503, "<html>Down</html>"], [error.status, error.body_excerpt]
    # The headers are kept under lower-case names; JSON is the content type when none is given.
    direct = MockAPI.new.reply_raw(204, "", { "X-Trace" => "abc" }).reply_raw(200, "[]")
    request = Newsman::HTTPRequest.new(http_method: "GET", url: "https://api.newsman.app/v2/list/all", headers: {},
                                       body: nil)
    first = direct.call(request, 1.0)

    assert_equal [204, { "x-trace" => "abc" }, ""], [first.status, first.headers, first.body]
    assert_equal "application/json", direct.call(request, 1.0).content_type
  end

  test "fail makes the call raise a transport error" do
    client = @api.client(max_retries: 0)
    @api.fail.fail("No route.", connection_failed: true, reason_code: "CONNECT").fail(timed_out: true)

    broken = raised { client.call("list.all") }
    unreachable = raised { client.call("list.all") }
    slow = raised { client.call("list.all") }

    assert_kind_of Newsman::TransportError, broken
    assert_equal "The request to api.newsman.app failed: connection reset.", broken.message
    assert_equal [nil, false, false], [broken.reason_code, broken.connection_failed?, broken.timed_out?]
    assert_kind_of Newsman::TransportError, unreachable
    assert_equal ["No route.", "CONNECT", true],
                 [unreachable.message, unreachable.reason_code, unreachable.connection_failed?]
    assert_kind_of Newsman::TransportError, slow
    assert_equal ["TIMEOUT", false, true], [slow.reason_code, slow.connection_failed?, slow.timed_out?]
    assert_equal 3, @api.requests.length
  end

  test "reply with works the answer out from the request" do
    seen = []
    @api.reply_with do |request|
      seen << request
      Integer(request.params["list_id"]) * 2
    end
    @api.reply("next in the queue")

    assert_equal 42, @client.call("list.count", list_id: 21)
    assert_equal "next in the queue", @client.call("list.count", list_id: 21)
    assert_equal [@api.requests[0]], seen
  end

  test "reply with takes any object with a call method" do
    @api.reply_with(:operation.to_proc)

    assert_equal "list.all", @client.call("list.all")
  end

  test "refuses a handler that cannot be called" do
    error = raised { @api.reply_with(5) }

    assert_kind_of Newsman::InvalidArgumentError, error
    assert_kind_of(Newsman::InvalidArgumentError, raised { @api.always })
  end

  test "a handler may answer with a whole http response" do
    envelope = '{"err":true,"code":9,"message":"No"}'
    refused = Newsman::HTTPResponse.new(status: 400, headers: { "content-type" => "application/json" }, body: envelope)
    @api.reply_with { refused }
    @api.always { Newsman::HTTPResponse.new(status: 200, headers: { "content-type" => "text/csv" }, body: "a\n") }

    error = raised { @client.call("list.all") }

    assert_kind_of Newsman::APIError, error
    assert_equal 9, error.code
    assert_equal "a\n", @client.call_csv("newsletter.all", list_id: 1)
  end

  test "fails a request nobody prepared an answer for naming the address" do
    error = raised { @api.client(max_retries: 0).call("list.count", list_id: 1) }

    # Not an error of the SDK: the test itself is wrong, and no "rescue Newsman::Error" or
    # "rescue => e" hides it.
    assert_instance_of Newsman::Testing::UnexpectedRequestError, error
    refute_kind_of StandardError, error
    assert_equal "MockAPI has no queued response left for the request to " \
                 "https://api.newsman.app/v2/list/count?list_id=1.", error.message
    assert_equal 1, @api.requests.length
  end

  test "answers with the standing handler once the queue is used up" do
    @api.reply(["first"]).always { |request| [request.operation] }

    assert_equal ["first"], @client.call("list.all")
    assert_equal ["list.all"], @client.call("list.all")
    assert_equal ["segment.all"], @client.call("segment.all", list_id: 1)
    assert_equal 0, @api.queued
  end

  test "the last standing handler given is the one that answers" do
    @api.always { "old" }.always { "new" }

    assert_equal "new", @client.call("list.all")
  end

  test "counts the answers still queued" do
    @api.reply(1).reply(2).fail

    assert_equal 3, @api.queued

    @client.call("list.all")

    assert_equal 2, @api.queued
  end

  # -- what it records ------------------------------------------------------------------------

  test "has no last request before anything was sent" do
    api = MockAPI.new

    assert_nil api.last_request
    assert_empty api.requests
    assert_equal 0, api.queued
  end

  test "records a get with its query string as text" do
    @api.reply([])
    @client.call("subscriber.getByEmail", list_id: 1000, email: "ana+x@newsman.dev", empty: "", flag: true)

    request = @api.last_request

    assert_equal "GET", request.http_method
    assert_equal "subscriber.getByEmail", request.operation
    assert_equal "https://api.newsman.app/v2/subscriber/getByEmail" \
                 "?list_id=1000&email=ana%2Bx%40newsman.dev&empty=&flag=true", request.url
    assert_nil request.body
    # As the server would read them: every value still text, an empty one kept.
    assert_equal({ "list_id" => "1000", "email" => "ana+x@newsman.dev", "empty" => "", "flag" => "true" },
                 request.params)
    assert_equal 30, request.timeout
  end

  test "records a post with its json body decoded" do
    @api.reply(1)
    @client.call("subscriber.saveSubscribe", list_id: 1, email: "a@newsman.dev", props: { "city" => "Iași" })

    request = @api.last_request

    assert_equal "POST", request.http_method
    assert_equal "subscriber.saveSubscribe", request.operation
    assert_equal "https://api.newsman.app/v2/subscriber/saveSubscribe", request.url
    assert_equal '{"list_id":1,"email":"a@newsman.dev","firstname":null,"lastname":null,"props":{"city":"Iași"}}',
                 request.body
    assert_equal({ "list_id" => 1, "email" => "a@newsman.dev", "props" => { "city" => "Iași" },
                   "firstname" => nil, "lastname" => nil }, request.params)
  end

  test "records the headers under lower case names" do
    @api.reply(1)
    @client.call("future.newThing")

    assert_equal %w[accept authorization content-type user-agent], @api.last_request.headers.keys.sort
    assert_equal "Bearer 1-testkey", @api.last_request.headers["authorization"]
  end

  test "works the operation out from the address" do
    client = @api.client(endpoint: "http://localhost:8377/base/v2")
    @api.always { Newsman::HTTPResponse.new(status: 200, headers: { "content-type" => "text/csv" }, body: "a\n") }

    client.call_csv("newsletter.all", list_id: 1)
    client.call_csv("download.reported_spam", list_id: 1)

    assert_equal %w[newsletter.all download.reported_spam], @api.requests.map(&:operation)
    assert_equal "http://localhost:8377/base/v2/newsletter/all.csv?list_id=1", @api.requests[0].url
  end

  test "records every attempt of a call that is tried again" do
    @api.fail.reply([])

    @client.call("list.all")

    assert_equal %w[list.all list.all], @api.requests.map(&:operation)
    assert_same @api.requests[-1], @api.last_request
  end

  test "a recorded request cannot be changed" do
    @api.reply([])
    @client.call("list.count", list_id: 1, tags: ["a"])
    request = @api.last_request

    refute_respond_to request, :url=
    assert_predicate request, :frozen?
    assert_raises(FrozenError) { request.headers["x"] = "1" }
    assert_raises(FrozenError) { request.params["list_id"] = "2" }
    assert_raises(FrozenError) { request.url << "x" }
  end

  test "records what is sent straight to the transport" do
    api = MockAPI.new.always { nil }

    api.call(Newsman::HTTPRequest.new(http_method: "post", url: "https://api.newsman.app/", headers: { "X-Odd" => "1" },
                                      body: "not json"), 2.5)
    api.call(Newsman::HTTPRequest.new(http_method: "POST", url: "https://api.newsman.app/v2/a/b", headers: {},
                                      body: "[1, 2]"), 2.5)

    odd, a_list = api.requests

    assert_equal ["POST", ".", "not json", {}], [odd.http_method, odd.operation, odd.body, odd.params]
    assert_equal [{ "x-odd" => "1" }, 2.5], [odd.headers, odd.timeout]
    # A JSON body that is not an object carries no parameters.
    assert_equal ["a.b", "[1, 2]", {}], [a_list.operation, a_list.body, a_list.params]
  end

  # -- the client -----------------------------------------------------------------------------

  test "gives a client that talks to it" do
    api = MockAPI.new.reply(["first"]).reply(["second"])
    client = api.client

    assert_instance_of Newsman::Client, client
    assert_equal "1", client.user_id
    assert_equal ["first"], client.call("list.all")
    # A second client goes on with the same queue and the same record.
    assert_equal ["second"], api.client.call("list.all")
    assert_equal %w[list.all list.all], api.requests.map(&:operation)
    assert_equal 0, api.queued
  end

  test "the client does not wait between two tries" do
    @api.fail.fail.reply(["third"])

    Kernel.stub(:sleep, ->(seconds) { flunk "waited #{seconds} s for real" }) do
      assert_equal ["third"], @client.call("list.all")
    end
  end

  test "the client takes the settings of a client" do
    client = @api.client(token: "12345-abc", endpoint: "http://localhost:8377/v2", timeout: 5, max_retries: 0,
                         user_agent_suffix: "MyShop/2.1")
    @api.fail

    raised { client.call("list.all") }

    request = @api.last_request

    assert_equal "12345", client.user_id
    assert_equal "http://localhost:8377/v2/list/all", request.url
    assert_equal "Bearer 12345-abc", request.headers["authorization"]
    assert request.headers["user-agent"].end_with?(" MyShop/2.1")
    assert_equal 5, request.timeout
    assert_equal 1, @api.requests.length
  end

  test "is a transport to give to a client of your own" do
    api = MockAPI.new.reply(["mine"])

    assert_equal ["mine"], Newsman::Client.new("12345-abc", transport: api).call("list.all")
    assert_equal "Bearer 12345-abc", api.last_request.headers["authorization"]
  end

  test "hides nothing of the token in its inspect because it holds none" do
    refute_includes MockAPI.new.client.inspect, "testkey"
    assert_match(/requests=0 queued=0/, MockAPI.new.inspect)
  end
end
