# frozen_string_literal: true

require_relative "cli_support"

# Read-only mode, confirmation, unknown operations and options without their value.
class CLISafetyTest < Minitest::Test
  include CLITestSupport

  SAVE = ["api", "subscriber.saveSubscribe", "--list_id=5", "--email=a@newsman.dev", "--ip=0.0.0.0"].freeze
  DELETE = ["api", "segment.delete", "--segment_id=9"].freeze
  SEND = ["api", "newsletter.confirm", "--newsletter_id=9"].freeze

  # -- read-only mode ------------------------------------------------------------------------------

  test "read-only mode refuses a write operation without sending it" do
    run = cli([*SAVE, "--read-only"])

    assert_equal 7, run.code
    assert_equal "Error: Read-only mode: subscriber.saveSubscribe changes data, so it was not run.\n", run.err
    assert_empty run.api.requests
  end

  test "read-only mode refuses a write operation with the environment variable" do
    %w[1 true YES on].each do |value|
      run = cli(SAVE, env: TOKEN_ENV.merge("NEWSMAN_READ_ONLY" => value))

      assert_equal 7, run.code, value
      assert_empty run.api.requests
    end
  end

  test "read-only mode still allows read operations" do
    api = mock_api.reply([])
    run = cli(["api", "list.all", "--read-only"], api: api)

    assert_equal 0, run.code
    assert_equal 1, api.requests.length
  end

  test "read-only mode refuses a confirmed delete too" do
    run = cli([*DELETE, "--read-only", "--yes"])

    assert_equal 7, run.code
    assert_empty run.api.requests
  end

  test "read-only mode lets a dry run through and it sends nothing" do
    run = cli([*DELETE, "--read-only", "--dry-run"])

    assert_equal 0, run.code
    assert decoded(run.out)["dry_run"]
    assert_equal "delete", decoded(run.out)["effect"]
    assert_empty run.api.requests
  end

  # -- confirmation --------------------------------------------------------------------------------

  test "refuses a delete without yes when nobody is at the keyboard" do
    run = cli(DELETE)

    assert_equal 7, run.code
    assert_includes run.err, "segment.delete removes data, unsubscribes or cancels, and may not be undoable. " \
                             "Nothing was done. Add --yes to run it, or --dry-run to see the request."
    assert_empty run.api.requests
  end

  test "refuses a send without yes and the refusal can be JSON" do
    run = cli([*SEND, "--json"])

    assert_equal 7, run.code
    error = decoded(run.err)["error"]

    assert_equal "refused", error["type"]
    assert_equal 7, error["exit_code"]
    assert_includes error["message"], "makes NewsMAN send messages to people"
    assert_empty run.api.requests
  end

  test "the flag confirms a delete" do
    ["--yes", "-y"].each do |flag|
      api = mock_api.reply(true)
      run = cli([*DELETE, flag], api: api)

      assert_equal 0, run.code, flag
      assert_equal 1, api.requests.length
    end
  end

  test "a person at the keyboard confirms by typing" do
    ["yes\n", "Y\n", " Yes \r\n"].each do |typed|
      api = mock_api.reply(true)
      run = cli(DELETE, api: api, interactive: true, stdin: typed)

      assert_equal 0, run.code, typed
      assert_includes run.err, "segment.delete removes data"
      assert_includes run.err, 'Run it? Type "yes" to go on:'
      assert_equal 1, api.requests.length
    end
  end

  test "a person answering otherwise refuses the operation" do
    ["no\n", "\n", ""].each do |typed|
      run = cli(DELETE, interactive: true, stdin: typed)

      assert_equal 7, run.code, typed
      assert_includes run.err, "Not confirmed. Nothing was done."
      assert_empty run.api.requests
    end
  end

  test "a plain write needs no confirmation" do
    api = mock_api.reply(77)
    run = cli(SAVE, api: api)

    assert_equal 0, run.code
  end

  # -- an operation this version does not know -----------------------------------------------------

  test "an unknown operation is a usage error without force" do
    run = cli(["api", "future.thing"])

    assert_equal 2, run.code
    assert_includes run.err, 'Unknown operation "future.thing".'
    assert_includes run.err, "add --force to call it anyway"
  end

  test "an unknown operation is refused with force but without yes" do
    run = cli(["api", "future.thing", "--force"])

    assert_equal 7, run.code
    assert_includes run.err, "is not an operation this version knows, so what it does is not known"
    assert_empty run.api.requests
  end

  test "an unknown operation is sent as a POST with force and yes, the values as typed" do
    api = mock_api.reply({ "ok" => true })
    run = cli(["api", "future.thing", "--force", "--yes", "--size=3", '--tags:json=["a"]'], api: api)

    assert_equal 0, run.code
    assert_equal "POST", last(api).http_method
    assert_equal "https://api.newsman.app/v2/future/thing", last(api).url
    assert_equal({ "size" => "3", "tags" => ["a"] }, last(api).params)
  end

  # -- an option without its value -----------------------------------------------------------------

  test "an option without its value does not swallow the option that follows" do
    ["--dry-run", "--read-only", "-y", "--yes"].each do |following|
      run = cli(["api", "subscriber.saveSubscribe", "--list_id=5", "--email=a@newsman.dev", "--ip=0.0.0.0",
                 "--firstname", following])

      assert_equal 2, run.code, following
      assert_includes run.err, "The option --firstname needs a value, and \"#{following}\" follows it."
      assert_empty run.api.requests
    end
  end

  test "takes a value that starts with a dash in both forms" do
    api = mock_api.reply(1).reply(1)
    cli([*SAVE, "--firstname=-Ana"], api: api)
    cli([*SAVE, "--firstname", "-Ana"], api: api)

    assert_equal "-Ana", api.requests[0].params["firstname"]
    assert_equal "-Ana", api.requests[1].params["firstname"]
  end

  test "a flag takes no value but may be switched off" do
    refused = cli([*SAVE, "--dry-run=maybe"])

    assert_equal 2, refused.code
    assert_includes refused.err, "The option --dry-run takes no value."

    api = mock_api.reply(1)
    run = cli([*SAVE, "--dry-run=false"], api: api)

    assert_equal 0, run.code
    assert_equal 1, api.requests.length
  end
end
