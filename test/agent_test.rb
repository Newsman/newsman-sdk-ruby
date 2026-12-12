# frozen_string_literal: true

require_relative "agent_support"

# The four tools for an AI agent as plain Ruby.
class AgentTest < Minitest::Test
  include AgentTestClient

  READ_TOOLS = %w[newsman_list_operations newsman_describe_operation newsman_read].freeze
  DELETE = { "operation" => "segment.delete", "params" => { "segment_id" => 9 } }.freeze

  def setup
    @client, @api = agent_client
  end

  def tools(**) = Newsman::Agent::Tools.new(@client, **)

  def call(name, arguments = nil, **) = tools(**).call(name, arguments)

  # The message of the ToolError one tool call raises.
  def refused(name, arguments = nil, **options)
    assert_raises(Newsman::Agent::ToolError) { call(name, arguments, **options) }.message
  end

  def numbered(count) = Array.new(count) { |n| { "n" => n } }

  # -- what the model is given ---------------------------------------------------------------------

  test "defines three tools when read only and four when it may write" do
    read_only = tools.definitions
    writing = tools(allow_writes: true).definitions

    assert_equal(READ_TOOLS, read_only.map { _1["name"] })
    assert_equal(READ_TOOLS + ["newsman_write"], writing.map { _1["name"] })
    writing.each do |tool|
      assert_equal %w[name description input_schema], tool.keys
      assert_operator tool["description"].length, :>, 40
      assert_equal "object", tool["input_schema"]["type"]
      refute tool["input_schema"]["additionalProperties"]
    end
    JSON.generate(writing)
  end

  test "defines the tools of the MCP server word for word" do
    mcp = Newsman::MCP::Server.new(@client, allow_writes: true)
    listed = JSON.parse(mcp.handle('{"jsonrpc":"2.0","id":1,"method":"tools/list"}'))["result"]["tools"]
    expected = listed.map do |tool|
      { "name" => tool["name"], "description" => tool["description"], "input_schema" => tool["inputSchema"] }
    end

    assert_equal expected, tools(allow_writes: true).definitions
  end

  test "the definitions say what each tool takes" do
    listing, describing, reading, writing = tools(allow_writes: true).definitions

    assert_includes listing["description"], "Namespaces: "
    assert_includes listing["description"], ", subscriber, "
    assert_equal %w[namespace search effect], listing["input_schema"]["properties"].keys
    assert_equal %w[read write send delete], listing["input_schema"]["properties"]["effect"]["enum"]
    refute listing["input_schema"].key?("required")
    assert_equal ["operation"], describing["input_schema"]["properties"].keys
    assert_equal ["operation"], describing["input_schema"]["required"]
    assert_equal %w[operation params all max_items], reading["input_schema"]["properties"].keys
    assert_equal({ "type" => "integer", "minimum" => 1, "maximum" => 1000,
                   "description" => "The most items of a list to return. Default 100." },
                 reading["input_schema"]["properties"]["max_items"])
    assert reading["input_schema"]["properties"]["params"]["additionalProperties"]
    assert_includes reading["description"], "about 60,000 characters"
    assert_equal %w[operation params confirm dry_run], writing["input_schema"]["properties"].keys
    assert_equal ["operation"], writing["input_schema"]["required"]
  end

  test "a change to a definition does not reach the next ones" do
    agent = tools(allow_writes: true)
    first = agent.definitions
    first[2]["input_schema"]["properties"]["operation"]["description"] = "changed"
    first[2]["input_schema"]["properties"]["params"]["additionalProperties"] = false

    again = agent.definitions

    refute_equal "changed", first[3]["input_schema"]["properties"]["operation"]["description"]
    refute_equal "changed", again[2]["input_schema"]["properties"]["operation"]["description"]
    assert again[2]["input_schema"]["properties"]["params"]["additionalProperties"]
  end

  test "the instructions say how to work and what is allowed" do
    read_only = tools.instructions
    writing = tools(allow_writes: true).instructions
    narrowed = tools(allow: ["subscriber.*"]).instructions

    assert read_only.start_with?("NewsMAN is an email, SMS and WhatsApp marketing service.")
    assert_includes read_only, 'get the lists with newsman_read {"operation": "list.all"}.'
    assert read_only.end_with?(" This server is read-only: operations that change something are not available.")
    refute_includes read_only, "newsman_write"
    refute_includes read_only, "offers only a part of the API"
    assert_includes writing, 'they need "confirm": true'
    assert writing.end_with?(' Use "dry_run": true to see a request without sending it.')
    assert_includes narrowed, "ask the user for it."
    assert_includes narrowed,
                    " This server offers only a part of the API: newsman_list_operations shows which operations."
  end

  # -- the two tools that make no call -------------------------------------------------------------

  test "lists the operations by namespace effect and search text" do
    agent = tools
    everything = agent.list_operations
    segments = agent.list_operations(namespace: "segment")
    sms_sends = agent.list_operations(effect: "send", search: "SMS")

    assert_equal everything["operations"].length, everything["count"]
    assert_operator everything["count"], :>, 200
    assert_includes segments["operations"],
                    { "operation" => "segment.delete", "effect" => "delete",
                      "summary" => "Removes a segment from the database" }
    assert(segments["operations"].all? { _1["operation"].start_with?("segment.") })
    assert_operator sms_sends["count"], :>, 0
    assert_operator sms_sends["count"], :<, everything["count"]
    sms_sends["operations"].each do |entry|
      assert_equal "send", entry["effect"]
      assert_includes "#{entry["operation"]} #{entry["summary"]}".downcase, "sms"
    end
    assert_equal segments, call("newsman_list_operations", { "namespace" => "segment" })
    assert_equal 0, @api.count
  end

  test "lists only the operations the allow patterns offer" do
    names = tools(allow: ["list.all", " subscriber.* ", ""]).list_operations["operations"].map { _1["operation"] }

    assert_includes names, "list.all"
    assert_includes names, "subscriber.getByEmail"
    assert(names.all? { |name| name == "list.all" || name.start_with?("subscriber.") })
  end

  test "an unknown namespace raises a tool error that names the namespaces" do
    error = assert_raises(Newsman::Agent::ToolError) { tools.list_operations(namespace: "nope") }

    assert error.message.start_with?('Unknown namespace "nope". The namespaces: ')
    assert_includes error.message, ", subscriber, "
    assert_equal error.message, refused("newsman_list_operations", { "namespace" => "nope" })
  end

  test "a filter that is not a text is left out" do
    assert_equal tools.list_operations,
                 call("newsman_list_operations", { "namespace" => 5, "search" => nil, "effect" => [] })
  end

  test "describes an operation and names the tool to call it with" do
    writing = tools(allow_writes: true).describe_operation("segment.delete")
    read_only = tools.describe_operation("segment.delete")
    paged = tools.describe_operation("subscriber.search")
    noted = tools.describe_operation("subscriber.saveSubscribe")

    assert_equal "segment.delete", writing["operation"]
    assert_equal "delete", writing["effect"]
    assert_equal "newsman_write", writing["call_with"]
    assert writing["needs_confirm"]
    assert writing["params"]["segment_id"]["required"]
    refute writing["paged"]
    assert_equal "not available: this server is read-only", read_only["call_with"]
    assert_equal ["read", "newsman_read", false, true],
                 [paged["effect"], paged["call_with"], paged["needs_confirm"], paged["paged"]]
    assert_includes noted["notes"].join(" "), "127.0.0.1"
    assert_equal read_only, call("newsman_describe_operation", { "operation" => "segment.delete" })
    assert_equal %w[operation effect call_with needs_confirm summary description notes params returns errors
                    rate_limit paged deprecated], writing.keys
    JSON.generate(writing)

    assert_equal 0, @api.count
  end

  test "describing an operation that is unknown or not offered raises" do
    agent = tools(allow: ["subscriber.*"])

    mistyped = assert_raises(Newsman::Agent::ToolError) { agent.describe_operation("list.al") }
    hidden = assert_raises(Newsman::Agent::ToolError) { agent.describe_operation("list.all") }
    far = assert_raises(Newsman::Agent::ToolError) { agent.describe_operation("x" * 300) }

    assert_equal 'Unknown operation "list.al". Did you mean "list.all"? Find operations with newsman_list_operations.',
                 mistyped.message
    assert_equal "list.all is not among the operations this server offers.", hidden.message
    refute_includes far.message, "Did you mean"
    assert_equal 'Give the operation, as "namespace.method".', refused("newsman_describe_operation")
  end

  # -- call ----------------------------------------------------------------------------------------

  test "a tool error is an error of the SDK" do
    error = assert_raises(Newsman::Agent::ToolError) { tools.call("newsman_read", {}) }

    assert_kind_of Newsman::Error, error
    assert_kind_of StandardError, error
    assert_equal 'Give the operation, as "namespace.method".', error.message
  end

  test "an unknown tool and the write tool when read only raise" do
    { "nope" => "nope", "" => "", "newsman_write" => "newsman_write", nil => "nil", 5 => "5" }.each do |name, shown|
      assert_equal "Unknown tool: #{shown}", refused(name, DELETE.merge("confirm" => true))
    end
    assert_equal 0, @api.count
  end

  test "arguments that are not a hash are read as none" do
    [nil, [1], "text", 5, "[1]"].each do |arguments|
      assert_operator call("newsman_list_operations", arguments)["count"], :>, 200
      assert_equal 'Give the operation, as "namespace.method".', refused("newsman_read", arguments)
    end
  end

  test "arguments given as JSON text or with symbol keys are read" do
    @api.reply([{ "list_id" => 12_345 }])

    assert_equal [{ "list_id" => 12_345 }], call("newsman_read", '{"operation": "list.all"}')
    assert_equal({ "count" => 1, "operations" => [{ "operation" => "list.all", "effect" => "read",
                                                    "summary" => Newsman::Reference.summary("list.all") }] },
                 call("newsman_list_operations", { namespace: "list", search: "list.all" }))
  end

  # -- newsman_read --------------------------------------------------------------------------------

  test "reads an operation and returns its answer" do
    @api.reply({ "email" => "a@example.org", "status" => "subscribed" })

    answer = call("newsman_read", { "operation" => "subscriber.getByEmail",
                                    "params" => { "list_id" => 5, "email" => "a@example.org" } })

    assert_equal({ "email" => "a@example.org", "status" => "subscribed" }, answer)
    assert_equal "subscriber.getByEmail", @api.last_operation
    assert_equal({ "list_id" => "5", "email" => "a@example.org" }, @api.last_params)
  end

  test "a read that cannot be run raises without calling the API" do
    {
      { "operation" => "subscriber.saveSubscribe", "params" => {} } =>
        'subscriber.saveSubscribe changes data (effect "write"), so newsman_read does not run it. ' \
        "This server is read-only.",
      { "operation" => "subscriber.getByEmail", "params" => { "list_id" => 5 } } =>
        "subscriber.getByEmail needs: email. See newsman_describe_operation.",
      { "operation" => "subscriber.getByEmail", "params" => { "list_id" => 5, "emial" => "a@example.org" } } =>
        'subscriber.getByEmail has no parameter "emial". Its parameters: list_id, email.',
      { "operation" => "list.all", "params" => { "x" => 1 } } => 'list.all has no parameter "x". Its parameters: none.',
      { "operation" => "list.all", "all" => true } => 'list.all is not a paged operation: call it without "all".',
      { "operation" => "list.all", "params" => [1] } => '"params" must be an object: {"name": value, ...}.',
      {} => 'Give the operation, as "namespace.method".',
      { "operation" => "future.thing" } =>
        'Unknown operation "future.thing". Find operations with newsman_list_operations.'
    }.each do |arguments, message|
      assert_equal message, refused("newsman_read", arguments)
    end
    assert_equal 0, @api.count
  end

  test "a read of an operation that changes data points to the write tool" do
    assert_equal 'segment.delete changes data (effect "delete"), so newsman_read does not run it. Use newsman_write.',
                 refused("newsman_read", { "operation" => "segment.delete" }, allow_writes: true)
  end

  test "cuts a long list to the item limit and says how many items it had" do
    @api.reply(numbered(250))

    cut = call("newsman_read", { "operation" => "list.all" })
    three = call("newsman_read", { "operation" => "list.all", "max_items" => 3 })
    whole = call("newsman_read", { "operation" => "list.all", "max_items" => 250 })

    assert_equal({ "items" => numbered(100), "returned" => 100, "in_answer" => 250,
                   "note" => "The list was cut to max_items. Raise max_items (up to 1000) or narrow the call." }, cut)
    assert_equal numbered(3), three["items"]
    assert_equal 3, three["returned"]
    assert_equal numbered(250), whole
  end

  test "takes the item limit as a number or a text within its limits" do
    @api.reply((0...1500).to_a)
    [
      [3, 3], ["3", 3], [" 0x10 ", 16], [2.9, 2], ["2.9", 2], [0, 1], [-4, 1], [99_999, 1000], [1e300, 1000],
      [10**400, 1000], ["+7", 7], ["0b11", 3], [".5e1", 5],
      # Not a number: the default.
      [nil, 100], [true, 100], ["abc", 100], ["", 100], [Float::NAN, 100],
      [Float::INFINITY, 100], [[3], 100]
    ].each do |asked, returned|
      answer = call("newsman_read", { "operation" => "list.all", "max_items" => asked })

      assert_equal (0...returned).to_a, answer["items"], asked.inspect
      assert_equal returned, answer["returned"]
      assert_equal 1500, answer["in_answer"]
    end
  end

  test "cuts a list too large for one result by size" do
    @api.reply(Array.new(50) { |n| { "n" => n, "text" => "x" * 5000 } })
    @api.reply([{ "text" => "x" * 200_000 }, { "text" => "y" }])
    # The size is counted in bytes: "ț" takes two, so three of these five items fit.
    @api.reply(["ț" * 9996] * 5)

    cut = call("newsman_read", { "operation" => "list.all" })
    huge = call("newsman_read", { "operation" => "list.all" })
    wide = call("newsman_read", { "operation" => "list.all" })

    assert_equal 11, cut["items"].length
    assert_equal 11, cut["returned"]
    assert_equal 50, cut["in_answer"]
    assert_equal "The list was cut to fit about 60,000 characters in one result. Narrow the call (a filter, a date, " \
                 "a smaller page) or read the rest page by page with the paging parameters of the operation.",
                 cut["note"]
    assert_equal 1, huge["items"].length
    assert_equal 2, huge["in_answer"]
    assert_equal 3, wide["returned"]
    assert_equal 5, wide["in_answer"]
  end

  test "counts each item with the comma after it against the size of one result" do
    # An item of n characters is n + 2 bytes of JSON (its quotes), and one more for the comma:
    # 30,003 + 29,997 is exactly the 60,000 bytes one result takes, one byte more is too many.
    @api.reply(["x" * 30_000, "y" * 29_994]).reply(["x" * 30_000, "y" * 29_995])

    fits = call("newsman_read", { "operation" => "list.all" })
    over = call("newsman_read", { "operation" => "list.all" })

    assert_equal ["x" * 30_000, "y" * 29_994], fits
    assert_equal ["x" * 30_000], over["items"]
    assert_equal 2, over["in_answer"]
  end

  test "returns a text or an object longer than the item limit as it is" do
    text = "x" * 150
    keys = (0...150).to_h { |n| ["k#{n}", n] }
    @api.reply(text).reply(keys)

    assert_equal text, call("newsman_read", { "operation" => "list.all" })
    assert_equal keys, call("newsman_read", { "operation" => "list.all" })
  end

  test "returns a short list an empty list and what is not a list as they are" do
    @api.reply([{ "n" => 1 }]).reply([]).reply({ "items" => 3 }).reply("text").reply(nil)

    answers = Array.new(5) { call("newsman_read", { "operation" => "list.all" }) }

    assert_equal [[{ "n" => 1 }], [], { "items" => 3 }, "text", nil], answers
  end

  def pages_of(total)
    @api.always do |params|
      start = Integer(params["start"])
      limit = Integer(params["limit"])
      ((start * limit)...[total, (start + 1) * limit].min).map { |n| { "n" => n } }
    end
  end

  test "a paged read follows the pages up to the item limit" do
    pages_of(12)
    arguments = { "operation" => "newsletter.all", "params" => { "list_id" => 5 }, "all" => true }

    some = call("newsman_read", arguments.merge("max_items" => 4))
    sent = @api.count
    first = AgentFakeAPI.params_of(@api.requests.first)
    everything = call("newsman_read", arguments.merge("max_items" => 12))
    one_less = call("newsman_read", arguments.merge("max_items" => 11))

    # One item more than the limit is asked for, so one call tells whether there is more.
    assert_equal({ "items" => numbered(4), "returned" => 4, "more_available" => true }, some)
    assert_equal 1, sent
    assert_equal({ "list_id" => "5", "limit" => "5", "start" => "0" }, first)
    assert_equal({ "items" => numbered(12), "returned" => 12, "more_available" => false }, everything)
    assert_equal 11, one_less["returned"]
    assert one_less["more_available"]
  end

  test "a paged read walks several pages when the largest page is smaller than the limit" do
    @api.always do |params|
      start = Integer(params["start"])
      limit = Integer(params["limit"])
      ((start * limit)...[1500, (start + 1) * limit].min).to_a
    end

    answer = call("newsman_read", { "operation" => "subscriber.search",
                                    "params" => { "list_id" => 5, "keywords" => "", "status" => "subscribed" },
                                    "all" => true, "max_items" => 1000 })

    assert_equal (0...1000).to_a, answer["items"]
    assert answer["more_available"]
    sent = @api.requests.map { AgentFakeAPI.params_of(_1) }

    assert_equal(%w[0 1], sent.map { _1["start"] })
    assert_equal ["1000"], sent.map { _1["limit"] }.uniq
  end

  test "a paged read is cut by size and keeps to the smallest page of the operation" do
    @api.reply(Array.new(50) { |n| { "n" => n, "text" => "x" * 5000 } })
    @api.reply([])

    large = call("newsman_read", { "operation" => "newsletter.all", "params" => { "list_id" => 5 }, "all" => true })
    call("newsman_read", { "operation" => "transactional.emailHistory",
                           "params" => { "list_id" => 5, "email" => "a@example.org" },
                           "all" => true, "max_items" => 3 })

    assert_equal 11, large["items"].length
    assert_equal 11, large["returned"]
    assert large["more_available"]
    assert_includes large["note"], "cut to fit"
    assert_equal "50", @api.last_params["count"].to_s
  end

  test "an error of NewsMAN is the answer of the tool not a raise" do
    @api.reply_error(121, "Could not load subscriber")
    @api.reply_error(403, "Invalid API Key")

    plain = call("newsman_read", { "operation" => "subscriber.getByEmail",
                                   "params" => { "list_id" => 5, "email" => "a@example.org" } })
    paged = call("newsman_read", { "operation" => "newsletter.all", "params" => { "list_id" => 5 }, "all" => true })

    assert_equal({ "error" => "Could not load subscriber", "code" => 121, "operation" => "subscriber.getByEmail" },
                 plain)
    assert_equal({ "error" => "Invalid API Key", "code" => 403, "operation" => "newsletter.all" }, paged)
  end

  test "a failure to reach NewsMAN is the answer of the tool too" do
    @client, @api = agent_client(max_retries: 0)
    @api.fail(Newsman::TransportError.new("connect ECONNREFUSED", connection_failed: true))
    @api.reply_raw(200, "<html>not JSON</html>")

    unreachable = call("newsman_read", { "operation" => "list.all" })
    unreadable = call("newsman_read", { "operation" => "list.all" })

    assert_equal({ "error" => "connect ECONNREFUSED" }, unreachable)
    assert_equal ["error"], unreadable.keys
    refute_empty unreadable["error"]
  end

  test "a failure that is not of the SDK is raised as it is" do
    @client, @api = agent_client(rate_limiter: BrokenLimiter.new)

    error = assert_raises(RuntimeError) { call("newsman_read", { "operation" => "list.all" }) }

    assert_equal "not ours", error.message
  end

  test "refuses an operation outside the allow patterns" do
    assert_equal "list.all is not among the operations this server offers.",
                 refused("newsman_read", { "operation" => "list.all" }, allow: ["subscriber.*"])
    assert_equal 0, @api.count
  end

  # -- newsman_write -------------------------------------------------------------------------------

  test "a delete without confirm raises and explains how to confirm" do
    assert_equal 'Not run: segment.delete has the effect "delete" (it removes data, unsubscribes or cancels). ' \
                 'Call again with "confirm": true only if the user asked for exactly this.',
                 refused("newsman_write", DELETE, allow_writes: true)
    refute_empty refused("newsman_write", DELETE.merge("confirm" => false), allow_writes: true)
    assert_equal 0, @api.count
  end

  test "a send without confirm raises and says it sends messages" do
    arguments = { "operation" => "newsletter.confirm", "params" => { "newsletter_id" => 7 } }

    assert_equal 'Not run: newsletter.confirm has the effect "send" (it makes NewsMAN send messages to people). ' \
                 'Call again with "confirm": true only if the user asked for exactly this.',
                 refused("newsman_write", arguments, allow_writes: true)
    assert_equal 0, @api.count
  end

  test "a dry run sends nothing and shows what would be sent" do
    plain = call("newsman_write", { "operation" => "subscriber.saveSubscribe",
                                    "params" => { "list_id" => 5, "email" => "a@example.org", "ip" => "0.0.0.0" },
                                    "dry_run" => true }, allow_writes: true)
    delete = call("newsman_write", DELETE.merge("dry_run" => true, "confirm" => true), allow_writes: true)

    assert_equal({ "dry_run" => true, "sent" => false, "operation" => "subscriber.saveSubscribe",
                   "effect" => "write", "needs_confirm" => false,
                   "params" => { "list_id" => 5, "email" => "a@example.org", "ip" => "0.0.0.0",
                                 "firstname" => nil, "lastname" => nil, "props" => nil } }, plain)
    assert_equal({ "dry_run" => true, "sent" => false, "operation" => "segment.delete", "effect" => "delete",
                   "needs_confirm" => true, "params" => { "segment_id" => 9 } }, delete)
    assert_equal 0, @api.count
  end

  test "a write of an operation that only reads raises" do
    assert_equal "list.all only reads: use newsman_read.",
                 refused("newsman_write", { "operation" => "list.all" }, allow_writes: true)
  end

  test "a flag that is not a boolean raises and nothing is sent" do
    [
      %w[confirm true string], ["confirm", 1, "number"], ["confirm", nil, "null"],
      %w[dry_run true string], ["dry_run", 1, "number"], ["dry_run", 1.0, "number"],
      %w[dry_run false string], ["dry_run", nil, "null"], ["dry_run", [true], "object"],
      ["dry_run", { "a" => 1 }, "object"]
    ].each do |flag, value, kind|
      assert_equal "\"#{flag}\" must be the JSON value true or false, not #{kind}. Nothing was sent.",
                   refused("newsman_write", DELETE.merge("confirm" => true, flag => value), allow_writes: true)
    end
    assert_equal 0, @api.count
  end

  test "sends a confirmed delete" do
    @api.reply(true)

    answer = call("newsman_write", DELETE.merge("confirm" => true), allow_writes: true)

    assert_equal({ "operation" => "segment.delete", "result" => true }, answer)
    assert_equal "segment.delete", @api.last_operation
    assert_equal "9", @api.last_params["segment_id"].to_s
  end

  test "a plain write needs no confirmation and fills the parameters that may be null" do
    @api.reply(77)

    answer = call("newsman_write", { "operation" => "subscriber.saveSubscribe",
                                     "params" => { "list_id" => 5, "email" => "a@example.org", "ip" => "0.0.0.0" } },
                  allow_writes: true)

    assert_equal({ "operation" => "subscriber.saveSubscribe", "result" => 77 }, answer)
    assert_equal({ "list_id" => 5, "email" => "a@example.org", "ip" => "0.0.0.0", "firstname" => nil,
                   "lastname" => nil, "props" => nil }, @api.last_params)
  end

  test "an error of NewsMAN on a write is the answer of the tool" do
    @api.reply_error(404, "Segment not found")

    answer = call("newsman_write", DELETE.merge("confirm" => true), allow_writes: true)

    assert_equal({ "error" => "Segment not found", "code" => 404, "operation" => "segment.delete" }, answer)
    assert_equal 1, @api.count
  end

  test "refuses a write outside the allow patterns" do
    assert_equal "segment.delete is not among the operations this server offers.",
                 refused("newsman_write", DELETE.merge("confirm" => true), allow_writes: true, allow: ["subscriber.*"])
    assert_equal 0, @api.count
  end

  # -- the tools as methods ------------------------------------------------------------------------

  test "read as a method takes the arguments by name" do
    @api.reply({ "email" => "a@example.org" })
    @api.reply((0...250).to_a)
    @api.reply([{ "n" => 1 }, { "n" => 2 }, { "n" => 3 }])
    agent = tools

    one = agent.read("subscriber.getByEmail", { list_id: 5, email: "a@example.org" })
    cut = agent.read("list.all", max_items: 2)
    paged = agent.read("newsletter.all", { "list_id" => 5 }, all: true, max_items: 2)

    assert_equal({ "email" => "a@example.org" }, one)
    assert_equal [0, 1], cut["items"]
    assert_equal 250, cut["in_answer"]
    assert_equal({ "items" => [{ "n" => 1 }, { "n" => 2 }], "returned" => 2, "more_available" => true }, paged)
    assert_equal "3", @api.last_params["limit"]
  end

  test "write as a method asks for the confirmation by name" do
    @api.reply(true)
    agent = tools(allow_writes: true)

    unconfirmed = assert_raises(Newsman::Agent::ToolError) { agent.write("segment.delete", { "segment_id" => 9 }) }
    loose = assert_raises(Newsman::Agent::ToolError) do
      agent.write("segment.delete", { "segment_id" => 9 }, confirm: "yes")
    end
    dry = agent.write("segment.delete", { segment_id: 9 }, dry_run: true)
    sent_before = @api.count
    done = agent.write("segment.delete", { "segment_id" => 9 }, confirm: true)

    assert unconfirmed.message.start_with?('Not run: segment.delete has the effect "delete"')
    assert_equal '"confirm" must be the JSON value true or false, not string. Nothing was sent.', loose.message
    assert dry["dry_run"]
    assert_equal({ "segment_id" => 9 }, dry["params"])
    assert_equal 0, sent_before
    assert_equal({ "operation" => "segment.delete", "result" => true }, done)
  end

  test "the methods refuse what call refuses" do
    read_only = tools
    narrowed = tools(allow_writes: true, allow: ["subscriber.*"])

    no_write_tool = assert_raises(Newsman::Agent::ToolError) do
      read_only.write("segment.delete", { "segment_id" => 9 }, confirm: true)
    end
    hidden = assert_raises(Newsman::Agent::ToolError) { narrowed.read("list.all") }
    wrong_tool = assert_raises(Newsman::Agent::ToolError) { narrowed.read("subscriber.saveSubscribe") }

    assert_equal "Unknown tool: newsman_write", no_write_tool.message
    assert_equal "list.all is not among the operations this server offers.", hidden.message
    assert wrong_tool.message.end_with?(" Use newsman_write.")
    assert_equal 0, @api.count
  end

  # -- the settings --------------------------------------------------------------------------------

  test "the tools take only a Newsman client" do
    error = assert_raises(Newsman::InvalidArgumentError) { Newsman::Agent::Tools.new("12345-abc") }

    assert_equal "Newsman::Agent::Tools takes a Newsman::Client.", error.message
  end

  test "allow_writes must be a real boolean" do
    ["true", "false", 1, 0, nil].each do |allow_writes|
      error = assert_raises(Newsman::InvalidArgumentError) { tools(allow_writes: allow_writes) }

      assert_equal "allow_writes must be true or false.", error.message
    end
  end

  test "allow must be a list of texts" do
    ["subscriber.*", ["list.all", 5], { "a" => 1 }, 5, nil, [:list]].each do |allow|
      error = assert_raises(Newsman::InvalidArgumentError) { tools(allow: allow) }

      assert_match(/\Aallow must be a list of patterns/, error.message, allow.inspect)
    end
  end

  test "allow takes any enumerable and leaves out blank patterns" do
    from_enumerator = tools(allow: [" list.all ", "", "  "].each)
    from_set = tools(allow: Set["*"])
    blank = tools(allow: ["", " ", "　"])

    assert_equal(["list.all"], from_enumerator.list_operations["operations"].map { _1["operation"] })
    assert_equal blank.list_operations["count"], from_set.list_operations["count"]
    assert_operator blank.list_operations["count"], :>, 200
    # Only blank patterns: nothing was narrowed.
    refute_includes blank.instructions, "offers only a part of the API"
  end

  test "the tools say what they offer and show no secret" do
    agent = tools(allow_writes: true, allow: ["subscriber.*"])

    assert_predicate agent, :allow_writes?
    assert agent.offers?("subscriber.saveSubscribe")
    refute agent.offers?("list.all")
    assert agent.tool?("newsman_write")
    refute tools.tool?("newsman_write")
    refute_includes agent.inspect, TEST_TOKEN.split("-").last
  end

  test "pattern matches" do
    [
      ["list.all", "list.all", true], ["list.*", "list.all", true], ["*", "list.all", true],
      ["list.*", "newsletter.all", false], ["list", "list.all", false], ["lis.*", "list.all", false],
      ["list.a*", "list.all", false], [".*", "list.all", false], ["", "list.all", false]
    ].each do |pattern, operation, expected|
      assert_equal expected, Newsman::Agent.pattern_matches?(pattern, operation), [pattern, operation].inspect
    end
  end
end
