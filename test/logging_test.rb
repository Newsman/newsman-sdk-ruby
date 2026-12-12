# frozen_string_literal: true

require_relative "core_support"

# What the client writes to the logger it is given: never the token, the parameters or the answer.
class LoggingTest < Minitest::Test
  include CoreClient

  # A logger that cannot write, the way a full disk or a lost connection makes one.
  class Failing
    attr_reader :asked

    def initialize = @asked = 0

    %i[debug info warn error].each do |level|
      define_method(level) do |_message|
        @asked += 1
        raise IOError, "disk full"
      end
    end
  end

  # The line, then "(<details>, <n> ms)".
  def timed(line, details) = /\A#{Regexp.escape(line)} \(#{details}, \d+ ms\)\z/

  test "writes a debug entry for a call that succeeds" do
    log = KeptLog.new
    client, api, = core_client(logger: log)
    api.reply([])

    client.call("list.all")

    assert_equal [:debug], log.levels
    assert_match(/\ANewsMAN API call list\.all succeeded \(GET, HTTP 200, \d+ ms\)\z/, log.lines[0][1])
  end

  test "measures the duration in whole milliseconds on a clock that only goes forward" do
    log = KeptLog.new
    client, api, = core_client(logger: log)
    api.reply([])
    # Not the time of day: that one jumps when the clock of the machine is set.
    moments = [100.0, 100.2504]
    clock = Process.method(:clock_gettime)

    replacing(Process, :clock_gettime, lambda { |id, *rest|
      id == Process::CLOCK_MONOTONIC && !moments.empty? ? moments.shift : clock.call(id, *rest)
    }) do
      client.call("list.all")
    end

    assert_equal "NewsMAN API call list.all succeeded (GET, HTTP 200, 250 ms)", log.lines[0][1]
  end

  test "writes a warning for an api error an error for no answer an info for a retry" do
    log = KeptLog.new
    client, api, = core_client(logger: log)
    api.reply_error(122, "Invalid IP received").fail.reply([])

    raised { client.call("subscriber.saveSubscribe", list_id: 1) }
    client.call("list.all")

    assert_equal %i[warn error info debug], log.levels
    refused, no_answer, again, = log.lines.map(&:last)

    assert_match timed("NewsMAN API call subscriber.saveSubscribe failed with code 122: Invalid IP received",
                       "POST, HTTP 400"), refused
    assert_match timed("NewsMAN API call list.all got no response: " \
                       "The request to api.newsman.app failed: connection reset.", "GET"), no_answer
    assert_equal "NewsMAN API call list.all is tried again in 500 ms", again
  end

  test "writes an error for an answer that is not one of the api" do
    log = KeptLog.new
    client, api, = core_client(logger: log, max_retries: 0)
    api.reply_raw(502, "<html>Bad Gateway</html>", { "content-type" => "text/html" })

    raised { client.call("list.all") }

    assert_equal [:error], log.levels
    assert_match timed("NewsMAN API call list.all returned an unexpected response: " \
                       "NewsMAN answered list.all with HTTP 502 and a body that is not JSON.", "GET, HTTP 502"),
                 log.lines[0][1]
  end

  test "says the wait of each retry and of the rate limit" do
    log = KeptLog.new
    client, api, = core_client(logger: log, wait_on_rate_limit: true)
    api.fail.fail.reply_error(15, "Api usage limit exceeded. Max 1000 calls").reply([])

    client.call("list.all")

    retries = log.lines.filter_map { |level, message| message if level == :info }

    assert_equal(%w[500 1000 61000].map { |ms| "NewsMAN API call list.all is tried again in #{ms} ms" }, retries)
  end

  test "never writes the token the parameters or the answer" do
    log = KeptLog.new
    client, api, = core_client(logger: log)
    api.reply({ "secret_answer" => "zzz" }).reply_error(403, "Invalid API Key")

    client.call("subscriber.getByEmail", list_id: 1, email: "private@newsman.dev")
    raised { client.call("list.all") }

    assert_equal 2, log.lines.length
    text = log.lines.inspect

    refute_includes text, KEY
    refute_includes text, "private@newsman.dev"
    refute_includes text, "zzz"
  end

  test "a copy made by with writes to the same logger" do
    log = KeptLog.new
    client, api, = core_client(logger: log)
    api.reply([])

    client.with(timeout: 5).call("list.all")

    assert_equal [:debug], log.levels
  end

  test "writes to a standard library logger" do
    require "logger"
    require "stringio"
    out = StringIO.new
    client, api, = core_client(logger: Logger.new(out, level: Logger::WARN))
    api.reply([]).reply_error(403, "Invalid API Key")

    client.call("list.all")
    raised { client.call("list.all") }

    # The logger leaves out the lines below its level.
    assert_equal 1, out.string.lines.length
    assert_includes out.string, "WARN -- : NewsMAN API call list.all failed with code 403: Invalid API Key"
  rescue LoadError
    skip "The logger gem is not installed."
  end

  test "is not broken by a logger that raises" do
    log = Failing.new
    client, api, = core_client(logger: log)
    api.reply([1])

    assert_equal [1], client.call("list.all")
    assert_equal 1, log.asked
  end

  test "raises the error of the call not the one of a logger that raises" do
    log = Failing.new
    client, api, = core_client(logger: log)
    api.reply_error(403, "Invalid API Key").fail.fail.fail

    refused = raised { client.call("list.all") }
    no_answer = raised { client.call("list.all") }

    assert_kind_of Newsman::APIError, refused
    assert_kind_of Newsman::TransportError, no_answer
    # One line for the API error; three failures and two retries for the other call.
    assert_equal 6, log.asked
    assert_equal 0, api.queued
  end

  test "writes nothing anywhere without a logger" do
    client, api, = core_client
    api.reply_error(403, "Invalid API Key").fail.fail.fail

    assert_silent do
      raised { client.call("list.all") }
      raised { client.call("list.all") }
    end
  end
end
