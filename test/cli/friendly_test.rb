# frozen_string_literal: true

require_relative "cli_support"

# The commands for common jobs: lists, subscriber, subscribe, unsubscribe, send-status, mcp.
class CLIFriendlyTest < Minitest::Test
  include CLITestSupport

  SEND_ID = "0f2c6a4e-d2b1-11f0-8f3a-5b7d6c9e1a2b"

  # -- newsman lists -------------------------------------------------------------------------------

  test "lists prints a table and makes control characters harmless" do
    api = mock_api.reply([{ "list_id" => 5, "list_name" => "Main", "list_type" => "newsletter" },
                          { "list_id" => 16, "list_name" => "Evil\e[31m\nname", "list_type" => "sms" }])
    run = cli(["lists"], api: api)

    assert_equal 0, run.code
    assert_equal "ID  TYPE        NAME\n5   newsletter  Main\n16  sms         Evil [31m name\n", run.out
  end

  test "lists prints the answer as it is with json" do
    api = mock_api.reply([{ "list_id" => 5 }])
    run = cli(["lists", "--json", "--compact"], api: api)

    assert_equal "[{\"list_id\":5}]\n", run.out
  end

  # -- newsman subscriber --------------------------------------------------------------------------

  test "subscriber prints the fields of the subscriber" do
    api = mock_api.reply({ "subscriber_id" => 9, "email" => "a@x.ro", "props" => { "city" => "Cluj" },
                           "active" => true })
    run = cli(["subscriber", "5", "a@x.ro"], api: api)

    assert_equal 0, run.code
    assert_equal "FIELD          VALUE\nsubscriber_id  9\nemail          a@x.ro\n" \
                 "props          {\"city\":\"Cluj\"}\nactive         true\n", run.out
    assert_equal "subscriber.getByEmail", last(api).operation
    assert_equal({ "list_id" => "5", "email" => "a@x.ro" }, last(api).params)
  end

  test "subscriber leaves the cell of a field without a value empty" do
    api = mock_api.reply({ "email" => "a@x.ro", "phone" => nil, "city" => "Cluj" })
    run = cli(["subscriber", "5", "a@x.ro"], api: api)

    assert_equal "FIELD  VALUE\nemail  a@x.ro\nphone\ncity   Cluj\n", run.out
  end

  test "subscriber prints a number as the other tools do" do
    api = mock_api.reply({ "score" => 4.0, "rate" => 0.25, "id" => 12_345_678_901_234_567_890 })
    run = cli(["subscriber", "5", "a@x.ro"], api: api)

    assert_equal "FIELD  VALUE\nscore  4\nrate   0.25\nid     12345678901234567890\n", run.out
  end

  test "subscriber prints the subscriber as it is with json" do
    api = mock_api.reply({ "subscriber_id" => 9, "email" => "a@x.ro" })
    run = cli(["subscriber", "5", "a@x.ro", "--json", "--compact"], api: api)

    assert_equal "{\"subscriber_id\":9,\"email\":\"a@x.ro\"}\n", run.out
  end

  # -- newsman subscribe ---------------------------------------------------------------------------

  test "subscribe saves the subscriber and prints its id" do
    api = mock_api.reply(4455)
    run = cli(["subscribe", "5", "a@newsman.dev"], api: api)

    assert_equal 0, run.code
    assert_equal "a@newsman.dev is subscribed to list 5 (subscriber id 4455).\n", run.out
  end

  test "subscribe calls saveSubscribe with the given values" do
    api = mock_api.reply(4455)
    cli(["subscribe", "5", "a@newsman.dev", "--firstname=Ana", "--lastname", "Pop", "--ip=10.1.2.3", "--prop",
         "city=Cluj", "--prop=note=a=b"], api: api)

    assert_equal "subscriber.saveSubscribe", last(api).operation
    assert_equal({ "list_id" => 5, "email" => "a@newsman.dev", "firstname" => "Ana", "lastname" => "Pop",
                   "ip" => "10.1.2.3", "props" => { "city" => "Cluj", "note" => "a=b" } }, last(api).params)
  end

  test "subscribe sends 0.0.0.0 when the IP address is not known" do
    api = mock_api.reply(1)
    cli(["subscribe", "5", "a@newsman.dev"], api: api)

    params = last(api).params

    assert_equal "0.0.0.0", params["ip"]
    assert_nil params["firstname"]
    assert_nil params["props"]
  end

  test "subscribe with a confirmation email is refused without yes" do
    run = cli(["subscribe", "5", "a@newsman.dev", "--double-opt-in"])

    assert_equal 7, run.code
    assert_includes run.err, "subscriber.initSubscribe makes NewsMAN send messages to people."
    assert_empty run.api.requests
  end

  test "subscribe with a confirmation email calls initSubscribe" do
    api = mock_api.reply(true)
    run = cli(["subscribe", "5", "a@newsman.dev", "--double-opt-in", "--form-id=f1", "--yes"], api: api)

    assert_equal 0, run.code
    assert_includes run.out, "A confirmation email is on its way to a@newsman.dev."
    assert_equal "subscriber.initSubscribe", last(api).operation
    assert_equal 5, last(api).params["list_id"]
    assert_equal({ "form_id" => "f1" }, last(api).params["options"])
  end

  test "subscribe with a confirmation email and no form sends no form, never an empty one" do
    [[], ["--form-id="]].each do |form|
      api = mock_api.reply(true)
      run = cli(["subscribe", "5", "a@newsman.dev", "--double-opt-in", *form, "--yes"], api: api)

      assert_equal 0, run.code
      assert_equal "subscriber.initSubscribe", last(api).operation
      assert_nil last(api).params["options"]
    end
  end

  test "subscribe says which operation ran with json" do
    api = mock_api.reply(4455)
    run = cli(["subscribe", "5", "a@newsman.dev", "--json"], api: api)

    assert_equal({ "operation" => "subscriber.saveSubscribe", "result" => 4455 }, decoded(run.out))
  end

  SUBSCRIBE_USAGE_ERRORS = {
    "the arguments in the wrong order" => [["subscribe", "a@newsman.dev", "5"],
                                           "is not an email address. The list id comes first"],
    "a form id without a confirmation email" => [["subscribe", "5", "a@newsman.dev", "--form-id=f1"],
                                                 "--form-id is used with --double-opt-in."],
    "an unknown option" => [["subscribe", "5", "a@newsman.dev", "--nope=1"],
                            'Unknown option --nope. Run "newsman help subscribe".'],
    "a property without a name" => [["subscribe", "5", "a@newsman.dev", "--prop", "=x"], "--prop takes name=value"],
    "a missing email" => [%w[subscribe 5], "Usage: newsman subscribe <list_id> <email>."]
  }.freeze

  test "subscribe usage errors" do
    SUBSCRIBE_USAGE_ERRORS.each do |name, (argv, message)|
      run = cli(argv)

      assert_equal 2, run.code, name
      assert_includes run.err, message
      assert_empty run.api.requests
    end
  end

  # -- newsman unsubscribe -------------------------------------------------------------------------

  test "unsubscribe is refused without yes" do
    run = cli(["unsubscribe", "5", "a@newsman.dev"])

    assert_equal 7, run.code
    assert_empty run.api.requests
  end

  test "unsubscribe asks a person naming the address and the list" do
    api = mock_api.reply(true)
    run = cli(["unsubscribe", "5", "a@newsman.dev"], api: api, interactive: true, stdin: "yes\n")

    assert_equal 0, run.code
    assert_includes run.err, 'Unsubscribe a@newsman.dev from list 5? Type "yes" to go on:'
  end

  test "unsubscribe unsubscribes the address with yes" do
    api = mock_api.reply(true)
    run = cli(["unsubscribe", "5", "a@newsman.dev", "--yes"], api: api)

    assert_equal 0, run.code
    assert_equal "a@newsman.dev is unsubscribed from list 5.\n", run.out
    assert_equal "subscriber.saveUnsubscribe", last(api).operation
    assert_equal({ "list_id" => 5, "email" => "a@newsman.dev", "ip" => "0.0.0.0" }, last(api).params)
  end

  # -- newsman send-status -------------------------------------------------------------------------

  HISTORY = [
    { "action" => "view", "timestamp" => 1_765_100_100,
      "data" => { "email" => "a@x.ro", "send_id" => SEND_ID, "meta" => { "subject" => "Hi" } } },
    { "action" => "send", "timestamp" => 1_765_100_000,
      "data" => { "email" => "a@x.ro", "send_id" => SEND_ID, "meta" => { "subject" => "Hi" } } }
  ].freeze

  def history = ->(_request) { HISTORY }

  test "send-status says what became of an email" do
    api = mock_api.always(history)
    run = cli(["send-status", "5", SEND_ID, "a@x.ro"], api: api)

    assert_equal 0, run.code
    assert_includes run.out, "#{SEND_ID} to a@x.ro: viewed\n"
    assert_includes run.out, "TIME                     EVENT  REASON\n" \
                             "2025-12-07 09:35:00 UTC  view\n" \
                             "2025-12-07 09:33:20 UTC  send\n"
    assert_equal "transactional.emailHistory", api.requests[0].operation
    assert_equal "5", api.requests[0].params["list_id"]
    assert_equal "a@x.ro", api.requests[0].params["email"]
  end

  test "send-status prints JSON for scripts and passes the account id" do
    api = mock_api.always(history)
    run = cli(["send-status", "5", SEND_ID, "a@x.ro", "--account-id=acc1", "--json"], api: api)
    status = decoded(run.out)

    assert_equal SEND_ID, status["send_id"]
    assert_equal "a@x.ro", status["email"]
    assert_equal "viewed", status["state"]
    assert_equal "", status["reason"]
    assert_equal({ "action" => "send", "timestamp" => 1_765_100_000, "time" => "2025-12-07 09:33:20 UTC",
                   "reason" => "", "subject" => "Hi" }, status["events"][1])
    assert_equal "acc1", api.requests[0].params["account_id"]
  end

  test "send-status gives the reason of a bounce and asks for no account unless named" do
    api = mock_api.always do |_request|
      [{ "action" => "bounce", "timestamp" => 1_765_100_100,
         "data" => { "email" => "a@x.ro", "send_id" => SEND_ID,
                     "meta" => { "bounce_error_message" => "550 No such user" } } }]
    end
    run = cli(["send-status", "5", SEND_ID, "a@x.ro", "--json"], api: api)

    event = decoded(run.out)["events"][0]

    assert_equal "bounce", event["action"]
    assert_equal "550 No such user", event["reason"]
    refute api.requests[0].params.key?("account_id")

    empty = cli(["send-status", "5", SEND_ID, "a@x.ro", "--account-id="], api: api)

    assert_equal 0, empty.code
    refute last(api).params.key?("account_id")
  end

  test "send-status prints the reason of a rejected message and no reason line without one" do
    rejected = cli(["send-status", "5", SEND_ID, "a@x.ro"], api: mock_api.always do |_request|
      [{ "action" => "reject", "timestamp" => 1_765_100_000,
         "data" => { "email" => "a@x.ro", "send_id" => SEND_ID,
                     "meta" => { "reason" => "notallowed_from_domain example.org" } } }]
    end)

    assert_includes rejected.out, "#{SEND_ID} to a@x.ro: rejected\nReason: notallowed_from_domain example.org\n"

    viewed = cli(["send-status", "5", SEND_ID, "a@x.ro"], api: mock_api.always(history))

    refute_includes viewed.out, "Reason:"
  end

  test "send-status says so when the history has nothing yet, with exit code 0" do
    api = mock_api.always { |_request| [] }
    run = cli(["send-status", "5", SEND_ID, "a@x.ro"], api: api)

    assert_equal 0, run.code
    assert_includes run.out, ": pending\n"
    assert_includes run.out, "The history has nothing about this message yet."
  end

  test "send-status leaves the time empty for an entry without a moment" do
    api = mock_api.always do |_request|
      [{ "action" => "send", "timestamp" => "soon", "data" => { "email" => "a@x.ro", "send_id" => SEND_ID } }]
    end
    run = cli(["send-status", "5", SEND_ID, "a@x.ro", "--json"], api: api)

    assert_equal 0, run.code
    assert_equal "", decoded(run.out)["events"][0]["time"]
  end

  test "send-status: the arguments in the wrong order are a usage error" do
    run = cli(["send-status", "5", "a@x.ro", SEND_ID])

    assert_equal 2, run.code
    assert_includes run.err, "The order is: newsman send-status <list_id> <send_id> <email>."
  end

  test "send-status needs exactly three arguments" do
    [[], ["5"], ["5", SEND_ID], ["5", SEND_ID, "a@x.ro", "more"]].each do |arguments|
      api = mock_api
      run = cli(["send-status", *arguments], api: api)

      assert_equal 2, run.code, arguments.inspect
      assert_includes run.err, "Usage: newsman send-status <list_id> <send_id> <email>."
      assert_empty api.requests
    end
  end

  # -- newsman mcp ---------------------------------------------------------------------------------

  INIT = "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{}}\n"
  LIST = "{\"jsonrpc\":\"2.0\",\"id\":2,\"method\":\"tools/list\"}\n"

  def tool_names(out)
    JSON.parse(out.strip.split("\n")[1])["result"]["tools"].map { |tool| tool["name"] }
  end

  test "mcp serves the standard input and output, read-only unless writes are allowed" do
    run = cli(["mcp"], stdin: INIT + LIST)

    assert_equal 0, run.code
    assert_equal "", run.err
    assert_equal "newsman", JSON.parse(run.out.split("\n")[0])["result"]["serverInfo"]["name"]
    assert_equal %w[newsman_list_operations newsman_describe_operation newsman_read], tool_names(run.out)
  end

  test "mcp offers the write tool with allow-writes but not in read-only mode" do
    assert_includes tool_names(cli(["mcp", "--allow-writes"], stdin: INIT + LIST).out), "newsman_write"
    refute_includes tool_names(cli(["mcp", "--allow-writes", "--read-only"], stdin: INIT + LIST).out), "newsman_write"
  end

  test "mcp calls the API with the account of the command line" do
    api = mock_api.reply([{ "list_id" => 5 }])
    call = { "jsonrpc" => "2.0", "id" => 1, "method" => "tools/call",
             "params" => { "name" => "newsman_read", "arguments" => { "operation" => "list.all" } } }
    run = cli(["mcp", "--allow=list.*"], api: api, stdin: "#{JSON.generate(call)}\n")

    assert_equal [{ "list_id" => 5 }], JSON.parse(JSON.parse(run.out)["result"]["content"][0]["text"])
    assert last(api).headers["authorization"].start_with?("Bearer 12345-")
  end

  test "mcp does not start with an allow pattern that matches nothing" do
    run = cli(["mcp", "--allow=subscriber.*", "--allow=lists.*"], stdin: INIT)

    assert_equal 2, run.code
    assert_equal "", run.out
    assert_includes run.err, "--allow=lists.* matches no operation."
    assert_includes run.err, "A pattern is an operation (list.all) or a namespace with a star (subscriber.*)."
  end

  test "mcp suggests the operation an allow pattern that matches nothing was meant to be" do
    near = cli(["mcp", "--allow=subscriber.saveSubscrib"], stdin: INIT)
    far = cli(["mcp", "--allow=zzzz"], stdin: INIT)

    assert_equal 2, near.code
    assert_includes near.err, "matches no operation. Did you mean subscriber.saveSubscribe? A pattern"
    assert_equal 2, far.code
    assert_includes far.err, "--allow=zzzz matches no operation. A pattern is"
  end

  test "mcp does not start without a token" do
    run = cli(["mcp"], env: {}, stdin: INIT)

    assert_equal 3, run.code
    assert_equal "", run.out
  end
end
