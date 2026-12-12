# frozen_string_literal: true

require_relative "core_support"

# When a failed call is tried again, how long the client waits, and how a call is stopped.
class RetryTest < Minitest::Test
  include CoreClient

  ACCOUNT_LIMIT = "Api usage limit exceeded. Max 1000 calls / 60 seconds allowed."
  METHOD_LIMIT = "Api usage limit exceeded. For method segment.all max 20 calls / minute are allowed."

  # A client whose spread of the retries is the largest one (random gives 1.0).
  def spread_client(**)
    sleeps = []
    api = CoreAPI.new
    client = Newsman::Client.new(TEST_TOKEN, transport: api, sleep: ->(seconds) { sleeps << seconds },
                                             random: -> { 0.999 }, **)
    [client, api, sleeps]
  end

  # -- the public rule --------------------------------------------------------------------------

  test "Newsman.retryable? follows the rule of the client" do
    refused = Newsman::TransportError.new("refused", reason_code: "CONNECT", connection_failed: true)
    timeout = Newsman::TransportError.new("timeout", reason_code: "TIMEOUT", timed_out: true)
    server = Newsman::ServerError.new("Internal ERROR", 500, "list.all")
    bad_gateway = Newsman::InvalidResponseError.new("Not JSON", operation: "list.all", status: 502, body: "")
    not_found = Newsman::InvalidResponseError.new("Not JSON", operation: "list.all", status: 404, body: "")
    limit = Newsman::RateLimitError.new(ACCOUNT_LIMIT, 15, "list.all")
    refusal = Newsman::APIError.new("Invalid list", 2, "list.all")

    {
      refused => [true, true], timeout => [true, false], server => [true, false], bad_gateway => [true, false],
      not_found => [false, false], limit => [false, false], refusal => [false, false],
      RuntimeError.new("other") => [false, false],
      Newsman::InvalidArgumentError.new("bad") => [false, false]
    }.each do |error, expected|
      assert_equal expected, [true, false].map { |repeatable| Newsman.retryable?(error, repeatable: repeatable) },
                   error.inspect
    end
  end

  # -- retries --------------------------------------------------------------------------------

  test "tries a read again twice then succeeds waiting longer each time" do
    client, api, sleeps = spread_client
    api.fail.reply_error(500, "Internal ERROR").reply([1])

    assert_equal [1], client.call("list.all")
    assert_equal 3, api.count
    assert_equal 2, sleeps.length
    # Half a second, then a second, each with up to a quarter more.
    assert_includes 0.5..0.625, sleeps[0]
    assert_includes 1.0..1.25, sleeps[1]
    assert_operator sleeps[0], :>, 0.6
  end

  test "starts from the retry delay of the configuration" do
    client, api, sleeps = core_client(retry_delay: 2, max_retries: 3)
    api.fail.fail.fail.reply([1])

    assert_equal [1], client.call("list.all")
    assert_equal [2.0, 4.0, 8.0], sleeps
  end

  test "gives up a read after the maximum of retries" do
    client, api, = core_client
    api.fail.fail.fail

    assert_kind_of(Newsman::TransportError, raised { client.call("list.all") })
    assert_equal 3, api.count
    assert_equal 0, api.queued
  end

  test "raises the last failure when it gives up" do
    client, api, = core_client
    api.fail("first").fail("second").reply_error(500, "Internal ERROR")

    assert_instance_of(Newsman::ServerError, raised { client.call("list.all") })
    assert_equal 3, api.count
  end

  test "tries as many times as the configuration says" do
    client, api, = core_client(max_retries: 5)
    5.times { api.fail }
    api.reply(["sixth"])

    assert_equal ["sixth"], client.call("list.all")
    assert_equal 6, api.count
  end

  test "tries a read again after a 5xx answer that is not json" do
    client, api, = core_client
    api.reply_raw(503, "Service Unavailable").reply([2])

    assert_equal [2], client.call("list.all")
  end

  test "tries a read again after a timeout" do
    client, api, = core_client
    api.fail(timed_out: true).reply([3])

    assert_equal [3], client.call("list.all")
    assert_equal 2, api.count
  end

  test "sends the same request again" do
    client, api, = core_client
    api.fail.reply(7)

    client.call("list.count", list_id: 1000)

    first, second = api.requests

    assert_equal [first.http_method, first.url, first.headers], [second.http_method, second.url, second.headers]
  end

  test "does not try a write again after the connection broke" do
    client, api, sleeps = core_client
    api.fail

    assert_kind_of(Newsman::TransportError, raised { client.call("subscriber.saveSubscribe", list_id: 1) })
    assert_equal 1, api.count
    assert_empty sleeps
  end

  test "does not try a write again after a timeout" do
    client, api, = core_client
    # The request left: NewsMAN may have done it.
    api.fail(timed_out: true)

    error = raised { client.call("subscriber.saveSubscribe", list_id: 1) }

    assert_predicate error, :timed_out?
    assert_equal 1, api.count
  end

  test "does not try a write again after a server error" do
    client, api, = core_client
    api.reply_error(500, "Internal ERROR")

    assert_instance_of(Newsman::ServerError, raised { client.call("subscriber.saveSubscribe", list_id: 1) })
    assert_equal 1, api.count
  end

  test "tries a write again when nothing was sent" do
    client, api, = core_client
    api.fail(connection_failed: true, reason_code: "CONNECT").reply(5)

    assert_equal 5, client.call("subscriber.saveSubscribe", list_id: 1)
    assert_equal 2, api.count
  end

  test "tries a write again when the connection was not made in time" do
    client, api, = core_client
    api.fail(connection_failed: true, timed_out: true).reply(5)

    assert_equal 5, client.call("subscriber.saveSubscribe", list_id: 1)
    assert_equal 2, api.count
  end

  test "does not try an operation it does not know again" do
    client, api, = core_client
    # Not known to read only: it is treated as a write.
    api.fail

    assert_kind_of(Newsman::TransportError, raised { client.call("future.newThing") })
    assert_equal 1, api.count
  end

  test "can have the retries switched off" do
    client, api, = core_client(max_retries: 0)
    api.fail

    assert_kind_of(Newsman::TransportError, raised { client.call("list.all") })
    assert_equal 1, api.count
  end

  test "does not wait for a rate limit unless asked" do
    client, api, sleeps = core_client
    api.reply_error(15, ACCOUNT_LIMIT)

    error = raised { client.call("list.all") }

    assert_instance_of Newsman::RateLimitError, error
    refute_predicate error, :method_limit?
    refute_predicate error, :client_side?
    assert_empty sleeps
    assert_equal 1, api.count
  end

  test "waits 61 seconds for the account rate limit when asked once" do
    client, api, sleeps = core_client(wait_on_rate_limit: true)
    api.reply_error(15, ACCOUNT_LIMIT).reply(true)
    api.reply_error(15, ACCOUNT_LIMIT).reply_error(15, ACCOUNT_LIMIT)

    # Also for a write: NewsMAN refused the call, so nothing was done.
    assert_same true, client.call("subscriber.saveSubscribe", list_id: 1)
    assert_equal [61], sleeps

    assert_instance_of(Newsman::RateLimitError, raised { client.call("list.all") })
    assert_equal [61, 61], sleeps
    assert_equal 0, api.queued
  end

  test "the wait for the rate limit does not use up the retries" do
    client, api, sleeps = core_client(wait_on_rate_limit: true)
    api.reply_error(15, ACCOUNT_LIMIT).fail.fail.reply(["ok"])

    assert_equal ["ok"], client.call("list.all")
    assert_equal 4, api.count
    assert_equal 61, sleeps[0]
    assert_equal 3, sleeps.length
  end

  test "never waits for the limit of one method" do
    client, api, sleeps = core_client(wait_on_rate_limit: true)
    api.reply_error(15, METHOD_LIMIT)

    error = raised { client.call("segment.all", list_id: 1) }

    assert_predicate error, :method_limit?
    assert_empty sleeps
  end

  test "never waits for a call its own rate limiter refused" do
    full = Object.new
    def full.acquire(operation)
      raise Newsman::RateLimitError.new("Client-side rate limit", Newsman::ErrorCode::RATE_LIMIT, operation, 0)
    end
    client, api, sleeps = core_client(wait_on_rate_limit: true, rate_limiter: full)

    error = raised { client.call("list.all") }

    assert_predicate error, :client_side?
    assert_empty sleeps
    assert_equal 0, api.count
  end

  test "does not try again after an error of the caller" do
    client, api, = core_client
    api.reply_error(407, "Missing required param list_id")

    assert_instance_of(Newsman::MissingParameterError, raised { client.call("list.count") })
    assert_equal 1, api.count
  end

  test "does not try a read again after a 4xx answer that is not json" do
    client, api, = core_client
    api.reply_raw(404, "<html>Not Found</html>", { "content-type" => "text/html" })

    assert_instance_of(Newsman::InvalidResponseError, raised { client.call("list.all") })
    assert_equal 1, api.count
  end

  test "does not catch an error that is not its own" do
    client, api, sleeps = core_client
    api.reply_with { raise "a bug in the transport" }.reply(["never asked"])

    error = raised { client.call("list.all") }

    assert_instance_of RuntimeError, error
    assert_equal "a bug in the transport", error.message
    assert_equal 1, api.count
    assert_empty sleeps
  end

  test "tries a csv read again" do
    client, api, = core_client
    api.fail.reply_csv("a,b\n")

    assert_equal "a,b\n", client.call_csv("newsletter.all", list_id: 1)
    assert_equal 2, api.count
  end

  # -- stopping a call ------------------------------------------------------------------------

  test "fails with a transport error when the answer takes longer than the timeout" do
    # What the transport raises for a slow answer; transport_test.rb has it do it for real.
    client, api, = core_client(max_retries: 0, timeout: 0.02)
    api.fail("The request to api.newsman.app failed: no answer within 0.02 seconds.", timed_out: true)

    error = raised { client.call("list.all") }

    assert_instance_of Newsman::TransportError, error
    assert_predicate error, :timed_out?
    refute_predicate error, :connection_failed?
    assert_equal "TIMEOUT", error.reason_code
    assert_equal "The request to api.newsman.app failed: no answer within 0.02 seconds.", error.message
    assert_in_delta 0.02, api.last.timeout
  end

  test "takes a timeout for one call" do
    client, api, = core_client
    api.reply([]).reply([])

    client.with(timeout: 0.01).list.all
    one_call = api.last.timeout
    client.list.all

    assert_in_delta 0.01, one_call
    assert_equal 30, api.last.timeout
  end
end
