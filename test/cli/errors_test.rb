# frozen_string_literal: true

require_relative "cli_support"
require "open3"
require "rbconfig"

# The exit codes, the errors of a command, where the settings come from, and the program people
# run.
class CLIErrorsTest < Minitest::Test
  include CLITestSupport

  ROOT = File.expand_path("../..", __dir__)

  # -- exit codes ----------------------------------------------------------------------------------

  test "exit codes keep their documented values" do
    codes = Newsman::CLI::ExitCode.constants.to_h { |name| [name, Newsman::CLI::ExitCode.const_get(name)] }

    assert_equal({ OK: 0, FAILURE: 1, USAGE: 2, AUTH: 3, API: 4, RATE_LIMIT: 5, NETWORK: 6, REFUSED: 7 }, codes)
    assert_equal 130, Newsman::CLI::INTERRUPTED
  end

  # -- errors of a command -------------------------------------------------------------------------

  test "an API error gives its exit code and a JSON error of its type" do
    [
      [15, "Too many requests", 400, 5, "rate_limit"],
      [403, "Invalid API Key", 400, 3, "auth"],
      [21, "Invalid Authorization header", 400, 3, "auth"],
      [403, "API method list.all not allowed for this key", 400, 3, "auth"],
      [404, "List not found", 400, 4, "api"],
      [500, "Internal error", 400, 4, "api"],
      [500, "Internal error", 503, 6, "server"]
    ].each do |code, message, status, exit_code, kind|
      api = mock_api.reply_error(code, message, status: status)
      run = cli(["api", "list.all", "--json", "--no-retry"], api: api)

      assert_equal exit_code, run.code, message
      assert_equal "", run.out
      assert_equal({ "error" => { "type" => kind, "message" => message, "exit_code" => exit_code, "code" => code,
                                  "operation" => "list.all" } }, decoded(run.err))
    end
  end

  test "prints an API error for people with the operation and the code" do
    api = mock_api.reply_error(404, "List not found")
    run = cli(["api", "list.all"], api: api)

    assert_equal "Error: List not found (list.all, code 404)\n", run.err
  end

  test "gives the network exit code for a failure to reach NewsMAN" do
    api = mock_api.fail("connect ECONNREFUSED", connection_failed: true)
    run = cli(["api", "list.all", "--no-retry", "--json"], api: api)

    assert_equal 6, run.code
    assert_equal "network", decoded(run.err)["error"]["type"]
  end

  test "gives the network exit code for an answer that is not from the API" do
    api = mock_api.reply_raw(502, "<html>Bad gateway</html>", { "content-type" => "text/html" })
    run = cli(["api", "list.all", "--no-retry"], api: api)

    assert_equal 6, run.code
    assert run.err.start_with?("Error: ")
  end

  test "fails without a token, names the variable and sends nothing" do
    run = cli(["api", "list.all"], env: {})

    assert_equal 3, run.code
    assert_includes run.err, "No NewsMAN token is configured. Set NEWSMAN_API_TOKEN"
    assert_empty run.api.requests
  end

  test "builds no token from half of the pair, a user id without a key or the key alone" do
    [{ "NEWSMAN_USER_ID" => "77" }, { "NEWSMAN_API_KEY" => "abc123" }].each do |env|
      run = cli(["api", "list.all"], env: env)

      assert_equal 3, run.code
      assert_includes run.err, "No NewsMAN token is configured."
      refute_includes run.err, "nil"
      assert_empty run.api.requests
    end
  end

  test "prints an error as one line of JSON with json" do
    run = cli(["api", "list.all", "--json"], env: {})

    assert_equal 3, run.code
    assert_equal 1, run.err.rstrip.split("\n").length
    assert_equal 3, JSON.parse(run.err)["error"]["exit_code"]
  end

  test "fails the same way with a place for profiles where none is saved yet" do
    run = cli(["api", "list.all"], env: { "NEWSMAN_CONFIG" => File.join(tmp_path, "home", "config.json") })

    assert_equal 3, run.code
    assert_includes run.err, "No NewsMAN token is configured."
    assert_empty run.api.requests
  end

  test "fails on a malformed token without sending and without showing it" do
    run = cli(["api", "list.all", "--json"], env: { "NEWSMAN_API_TOKEN" => "not a token!" })

    assert_equal 3, run.code
    assert_equal "configuration", decoded(run.err)["error"]["type"]
    assert_includes run.err, "The settings from the environment (NEWSMAN_API_TOKEN) cannot be used"
    refute_includes run.err, "not a token!"
    assert_empty run.api.requests
  end

  test "fails on an endpoint that is not https naming where it comes from" do
    run = cli(["api", "list.all", "--token=#{TOKEN}", "--endpoint=http://api.example.org/"])

    assert_equal 3, run.code
    assert_includes run.err, "The settings from --token cannot be used"
  end

  test "reports an error nobody expected as a failure" do
    api = mock_api.reply_with { |_request| raise ArgumentError, "boom" }
    run = cli(["api", "list.all", "--no-retry"], api: api)

    assert_includes [1, 6], run.code
    assert_includes run.err, "boom"
  end

  test "names the kind of an error nobody expected, also as JSON" do
    api = mock_api.reply_with { |_request| raise ZeroDivisionError, "boom" }
    run = cli(["api", "list.all", "--no-retry", "--json"], api: api)

    assert_equal 1, run.code
    assert_equal({ "error" => { "type" => "failure", "message" => "ZeroDivisionError: boom", "exit_code" => 1 } },
                 decoded(run.err))
  end

  # -- where the settings come from ----------------------------------------------------------------

  test "an option beats the environment" do
    api = mock_api.reply([])
    cli(["api", "list.all", "--token=7-fromoption", "--endpoint=https://eu.example.org/v2"],
        api: api, env: { "NEWSMAN_API_TOKEN" => TOKEN, "NEWSMAN_API_ENDPOINT" => "https://env.example.org/v2/" })

    assert_equal "Bearer 7-fromoption", last(api).headers["authorization"]
    assert_equal "https://eu.example.org/v2/list/all", last(api).url
  end

  test "the token can be built from a user id and an API key in the environment" do
    api = mock_api.reply([])
    cli(["api", "list.all"], api: api, env: { "NEWSMAN_USER_ID" => "77", "NEWSMAN_API_KEY" => "abc123",
                                              "NEWSMAN_API_ENDPOINT" => "https://env.example.org/v2/" })

    assert_equal "Bearer 77-abc123", last(api).headers["authorization"]
    assert_equal "https://env.example.org/v2/list/all", last(api).url
  end

  test "a timeout that is not a whole number above zero is a usage error" do
    run = cli(["api", "list.all", "--timeout=0"])

    assert_equal 2, run.code
    assert_includes run.err, "--timeout takes a whole number above 0."
  end

  test "the timeout is given to the client in seconds and no-retry stops the retries" do
    api = mock_api.reply([])
    cli(["api", "list.all", "--timeout=7"], api: api)

    assert_equal 7, last(api).timeout

    failing = mock_api.fail("down", connection_failed: true).reply([])

    assert_equal 0, cli(["api", "list.all"], api: failing).code
    assert_equal 2, failing.requests.length

    once = mock_api.fail("down", connection_failed: true).reply([])

    assert_equal 6, cli(["api", "list.all", "--no-retry"], api: once).code
    assert_equal 1, once.requests.length
  end

  # -- the program people run ----------------------------------------------------------------------

  # Runs Newsman::CLI.main on the real streams of this process, with the tool replaced by one whose
  # run ends the way the test says.
  def main_with(error)
    stopped = Class.new { define_method(:run) { |_argv| raise error } }
    real = Newsman::CLI::Application
    Newsman::CLI.send(:remove_const, :Application)
    Newsman::CLI.const_set(:Application, stopped)
    capture_io { return Newsman::CLI.main(["lists"]) }
  ensure
    Newsman::CLI.send(:remove_const, :Application)
    Newsman::CLI.const_set(:Application, real)
  end

  test "Ctrl+C ends the program with 130 and no backtrace" do
    code = nil
    out, err = capture_io { code = main_with(Interrupt.new) }

    assert_equal 130, code
    assert_equal "", out
    assert_equal "", err
  end

  # The program, in its own small environment: no token, and no profile file of the person running
  # the tests.
  def program(*args, **)
    env = { "PATH" => ENV.fetch("PATH", ""), "NEWSMAN_CONFIG" => File.join(tmp_path, "config.json") }
    [env, RbConfig.ruby, "-I", File.join(ROOT, "lib"), File.join(ROOT, "exe", "newsman"), *args,
     { unsetenv_others: true, ** }]
  end

  test "runs as the newsman program and returns the exit code of the tool" do
    out, err, status = Open3.capture3(*program("version"))

    assert_equal 0, status.exitstatus
    assert_equal "newsman-sdk-ruby #{Newsman::VERSION}\n", out
    assert_equal "", err

    out, err, status = Open3.capture3(*program("nope"))

    assert_equal 2, status.exitstatus
    assert_equal "", out
    assert err.start_with?('Error: Unknown command "nope".')

    _, err, status = Open3.capture3(*program("help", "nope"))

    assert_equal 2, status.exitstatus
    assert_equal "Error: There is no command \"nope\". Run \"newsman help\".\n", err
  end

  test "ends quietly when the reader of its output leaves" do
    # "newsman list-methods | head": the pipe is closed before everything is written.
    Open3.popen3(*program("list-methods", "--json")) do |stdin, stdout, stderr, thread|
      stdin.close
      stdout.close

      assert_equal "", stderr.read
      assert_equal 0, thread.value.exitstatus
    end
  end

  test "takes the null device as input for no person at the keyboard" do
    # "newsman unsubscribe ... < /dev/null" asks nothing: it is refused, as with a pipe.
    env, *command, options = program("unsubscribe", "5", "a@newsman.dev", "--token=#{TOKEN}")
    out = IO.popen(env, command, in: File::NULL, err: %i[child out], **options, &:read)

    assert_equal 7, Process.last_status.exitstatus
    assert_includes out, "Add --yes to run it"
  end
end
