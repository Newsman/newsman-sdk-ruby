# frozen_string_literal: true

require_relative "agent_support"
require "stringio"

# The MCP server: the protocol, the four tools and what an agent may do with them.
class MCPTest < Minitest::Test
  include AgentTestClient

  DELETE = { "operation" => "segment.delete", "params" => { "segment_id" => 9 } }.freeze
  Answer = Struct.new(:value, :error, :response)

  def setup
    @client, @api = agent_client
  end

  def server(**) = Newsman::MCP::Server.new(@client, **)

  # Sends one JSON-RPC request and gives the decoded response.
  def rpc(mcp, method, params = nil, id = 1)
    message = { "jsonrpc" => "2.0", "id" => id, "method" => method }
    message["params"] = params unless params.nil?
    JSON.parse(mcp.handle(JSON.generate(message)) || "null")
  end

  def tool(mcp, name, arguments = nil)
    response = rpc(mcp, "tools/call", { "name" => name, "arguments" => arguments || {} })
    result = response["result"]
    Answer.new(JSON.parse(result["content"][0]["text"]), result["isError"] == true, response)
  end

  def decoded(line) = JSON.parse(line || "null")

  # -- the protocol --------------------------------------------------------------------------------

  test "answers initialize with the requested protocol version and the server info" do
    response = rpc(server, "initialize", { "protocolVersion" => "2025-03-26" }, "a1")

    assert_equal "2.0", response["jsonrpc"]
    assert_equal "a1", response["id"]
    assert_equal "2025-03-26", response["result"]["protocolVersion"]
    assert_equal({ "tools" => { "listChanged" => false } }, response["result"]["capabilities"])
    assert_equal({ "name" => "newsman", "title" => "NewsMAN", "version" => Newsman::VERSION },
                 response["result"]["serverInfo"])
  end

  test "says so when it is read only" do
    instructions = rpc(server, "initialize", {})["result"]["instructions"]

    assert_includes instructions, "This server is read-only"
    refute_includes instructions, "newsman_write"
  end

  test "asks for confirmation when it may write and falls back to a version it knows" do
    result = rpc(server(allow_writes: true), "initialize", { "protocolVersion" => "1999-01-01" })["result"]

    assert_equal "2025-06-18", result["protocolVersion"]
    assert_equal Newsman::MCP::PROTOCOL_VERSIONS.first, result["protocolVersion"]
    assert_includes result["instructions"], 'they need "confirm": true'
    assert_includes result["instructions"], '"dry_run": true'
  end

  test "points at list all only when it is offered" do
    assert_includes rpc(server, "initialize", {})["result"]["instructions"],
                    'get the lists with newsman_read {"operation": "list.all"}'
    narrowed = rpc(server(allow: ["subscriber.*"]), "initialize", {})["result"]["instructions"]

    assert_includes narrowed, "ask the user for it."
    assert_includes narrowed, "offers only a part of the API"
  end

  test "gives no answer to a notification known or not" do
    mcp = server

    assert_nil mcp.handle('{"jsonrpc":"2.0","method":"notifications/initialized"}')
    assert_nil mcp.handle('{"jsonrpc":"2.0","method":"notifications/whatever"}')
    assert_nil mcp.handle('{"jsonrpc":"2.0","method":"nope/nope"}')
  end

  test "answers a ping with an empty result and the same id" do
    assert_equal '{"jsonrpc":"2.0","id":7,"result":{}}', server.handle('{"jsonrpc":"2.0","id":7,"method":"ping"}')
  end

  test "is a JSON RPC error" do
    {
      "{not json" => -32_700,
      "[1,2]" => -32_600,
      '{"jsonrpc":"2.0","id":1}' => -32_600,
      '{"jsonrpc":"2.0","id":{},"method":"ping"}' => -32_600,
      '{"jsonrpc":"2.0","id":1,"method":"nope/nope"}' => -32_601,
      '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{}}' => -32_602,
      '{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"nope"}}' => -32_602
    }.each do |message, code|
      response = decoded(server.handle(message))

      assert_equal code, response["error"]["code"], message
      refute response.key?("result")
    end
  end

  test "serves a stream of messages line by line on one line each" do
    @api.reply([{ "list_id" => 5, "list_name" => "Line\nbreak" }])
    source = StringIO.new([
      '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}',
      '{"jsonrpc":"2.0","method":"notifications/initialized"}',
      "",
      '{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"newsman_read",' \
      '"arguments":{"operation":"list.all"}}}',
      '{"jsonrpc":"2.0","id":3,"method":"ping"}'
    ].join("\n"))
    out = StringIO.new

    server.run(source, out)
    lines = out.string.chomp.split("\n")

    assert_equal 3, lines.length
    assert_equal([1, 2, 3], lines.map { JSON.parse(_1)["id"] })
    assert_equal [{ "list_id" => 5, "list_name" => "Line\nbreak" }],
                 JSON.parse(JSON.parse(lines[1])["result"]["content"][0]["text"])
  end

  # -- the protocol: the same text as the other SDKs -----------------------------------------------

  test "the same answers byte for byte as the other SDKs" do
    mcp = server

    assert_equal '{"jsonrpc":"2.0","id":null,"error":{"code":-32700,"message":"Parse error"}}',
                 mcp.handle("{not json")
    assert_equal '{"jsonrpc":"2.0","id":"a","error":{"code":-32601,"message":"Method not found: nope/nope"}}',
                 mcp.handle('{"jsonrpc":"2.0","id":"a","method":"nope/nope"}')
    assert_equal '{"jsonrpc":"2.0","id":1,"error":{"code":-32602,' \
                 '"message":"Invalid params: the tool name is missing"}}',
                 mcp.handle('{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{}}')
    assert_equal '{"jsonrpc":"2.0","id":1,"error":{"code":-32602,"message":"Unknown tool: nope"}}',
                 mcp.handle('{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"nope"}}')
    assert_equal '{"jsonrpc":"2.0","id":2,"result":{"content":[{"type":"text","text":' \
                 '"{\\"error\\":\\"Unknown operation \\\\\\"list.al\\\\\\". Did you mean \\\\\\"list.all\\\\\\"? ' \
                 'Find operations with newsman_list_operations.\\"}"}],"isError":true}}',
                 mcp.handle('{"jsonrpc":"2.0","id":2,"method":"tools/call","params":' \
                            '{"name":"newsman_read","arguments":{"operation":"list.al"}}}')
  end

  test "writes text as it is not as escapes" do
    @api.reply({ "name" => "Ștefan Țăran" })

    line = server.handle('{"jsonrpc":"2.0","id":"é","method":"tools/call","params":' \
                         '{"name":"newsman_read","arguments":{"operation":"list.all"}}}')

    assert_includes line, '"id":"é"'
    assert_includes line, "Ștefan Țăran"
  end

  test "takes an id that is null a text or a whole number" do
    { "null" => "null", "7.0" => "7", "1e2" => "100", '"7"' => '"7"', "-3" => "-3" }.each do |id, echoed|
      assert_equal "{\"jsonrpc\":\"2.0\",\"id\":#{echoed},\"result\":{}}",
                   server.handle("{\"jsonrpc\":\"2.0\",\"id\":#{id},\"method\":\"ping\"}")
    end
  end

  test "refuses an id of another kind" do
    %w[7.5 true false [1] {}].each do |id|
      assert_equal({ "jsonrpc" => "2.0", "id" => nil,
                     "error" => { "code" => -32_600, "message" => "Invalid request" } },
                   decoded(server.handle("{\"jsonrpc\":\"2.0\",\"id\":#{id},\"method\":\"ping\"}")))
    end
  end

  test "text that is not JSON is a parse error" do
    ["NaN", '{"jsonrpc":"2.0","id":1,"method":"ping","params":{"x":Infinity}}', "", "[" * 100_000,
     "{\"jsonrpc\":\"2.0\",\"id\":\"\xff\",\"method\":\"ping\"}".b].each do |message|
      response = decoded(server.handle(message))

      assert_equal({ "code" => -32_700, "message" => "Parse error" }, response["error"])
      assert_nil response["id"]
    end
  end

  test "half a surrogate pair is a parse error and the answer is valid UTF-8" do
    # Ruby's JSON refuses half a surrogate pair, where other languages read it.
    line = server.handle('{"jsonrpc":"2.0","id":"\\ud83d","method":"tools/call","params":' \
                         '{"name":"newsman_describe_operation","arguments":{"operation":"x\\udc00"}}}')

    assert_predicate line, :valid_encoding?
    assert_equal({ "code" => -32_700, "message" => "Parse error" }, decoded(line)["error"])
  end

  test "a message whose method is not a text is refused" do
    assert_equal(-32_600, decoded(server.handle('{"jsonrpc":"2.0","id":1,"method":5}'))["error"]["code"])
  end

  test "parameters that are not an object are read as none" do
    mcp = server

    assert_equal Newsman::MCP::PROTOCOL_VERSIONS.first, rpc(mcp, "initialize", [1])["result"]["protocolVersion"]
    assert_equal(-32_602, rpc(mcp, "tools/call", [1])["error"]["code"])
    listed = rpc(mcp, "tools/call", { "name" => "newsman_list_operations", "arguments" => [1] })

    assert_operator JSON.parse(listed["result"]["content"][0]["text"])["count"], :>, 100
  end

  test "answers a request under notifications with an empty result" do
    assert_equal({ "jsonrpc" => "2.0", "id" => 1, "result" => {} }, rpc(server, "notifications/whatever"))
  end

  test "a failure that is not of NewsMAN is an internal error that names only its kind" do
    @client, @api = agent_client(rate_limiter: BrokenLimiter.new)
    message = '{"jsonrpc":"2.0","id":4,"method":"tools/call","params":' \
              '{"name":"newsman_read","arguments":{"operation":"list.all"}}}'

    assert_equal '{"jsonrpc":"2.0","id":4,"error":{"code":-32603,"message":"Internal error: RuntimeError"}}',
                 server.handle(message)
    # The same as a notification: nothing is answered.
    assert_nil server.handle(message.sub('"id":4,', ""))
  end

  test "a number that is not finite is written as null" do
    @api.reply_raw(200, '{"rate": 1e999, "rates": [-1e999, 0.5]}')

    assert_equal({ "rate" => nil, "rates" => [nil, 0.5] },
                 tool(server, "newsman_read", { "operation" => "list.all" }).value)
  end

  test "writes text as it is also in an answer with a number that is not finite" do
    @api.reply_raw(200, '{"name": "Ștefan Țăran", "rate": 1e999}')

    line = server.handle('{"jsonrpc":"2.0","id":1,"method":"tools/call","params":' \
                         '{"name":"newsman_read","arguments":{"operation":"list.all"}}}')

    assert_includes line, "Ștefan Țăran"
    assert_includes line, '\\"rate\\":null'
  end

  test "run skips blank lines takes any lines and flushes after each answer" do
    out = Class.new do
      attr_reader :events

      def initialize = @events = []
      def write(text) = @events << text
      def flush = @events << "<flush>"
    end.new
    lines = [
      "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"ping\"}\r\n",
      "   \n",
      "\ufeff\n",
      "{\"jsonrpc\":\"2.0\",\"method\":\"notifications/initialized\"}\n",
      '{"jsonrpc":"2.0","id":2,"method":"ping"}'
    ]

    server.run(lines.each, out)

    assert_equal ["{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n", "<flush>",
                  "{\"jsonrpc\":\"2.0\",\"id\":2,\"result\":{}}\n", "<flush>"], out.events
  end

  test "run writes to an output that has no flush" do
    out = Class.new do
      attr_reader :text

      def initialize = @text = +""
      def write(text) = @text << text
    end.new

    server.run(['{"jsonrpc":"2.0","id":1,"method":"ping"}'], out)

    assert_equal "{\"jsonrpc\":\"2.0\",\"id\":1,\"result\":{}}\n", out.text
  end

  test "run reads lines that are not marked as UTF-8" do
    out = StringIO.new

    server.run(StringIO.new("{\"jsonrpc\":\"2.0\",\"id\":\"é\",\"method\":\"ping\"}\n".b), out)

    assert_equal "{\"jsonrpc\":\"2.0\",\"id\":\"é\",\"result\":{}}\n", out.string
  end

  test "takes only a Newsman client and checked settings" do
    no_client = assert_raises(Newsman::InvalidArgumentError) { Newsman::MCP::Server.new(Object.new) }
    loose = assert_raises(Newsman::InvalidArgumentError) { server(allow_writes: "false") }
    text = assert_raises(Newsman::InvalidArgumentError) { server(allow: "subscriber.*") }

    assert_equal "Newsman::MCP::Server takes a Newsman::Client.", no_client.message
    assert_equal "allow_writes must be true or false.", loose.message
    assert text.message.start_with?("allow must be a list of patterns")
    assert_kind_of Newsman::Agent::Tools, server.tools
  end

  # -- the tools -----------------------------------------------------------------------------------

  test "the tools are three on a read only server" do
    assert_equal(%w[newsman_list_operations newsman_describe_operation newsman_read],
                 rpc(server, "tools/list")["result"]["tools"].map { _1["name"] })
  end

  test "the tools include the write tool on a server that may write" do
    tools = rpc(server(allow_writes: true), "tools/list")["result"]["tools"]

    assert_includes tools.map { _1["name"] }, "newsman_write"
    assert_equal({ "readOnlyHint" => false, "destructiveHint" => true, "idempotentHint" => false,
                   "openWorldHint" => true }, tools[3]["annotations"])
  end

  test "the tools are annotated and have input schemas" do
    tools = rpc(server(allow_writes: true), "tools/list")["result"]["tools"]

    tools.each do |entry|
      assert_equal %w[name title description inputSchema annotations], entry.keys
      refute_empty entry["title"]
      assert_operator entry["description"].length, :>, 40
      assert_equal "object", entry["inputSchema"]["type"]
      assert_kind_of Hash, entry["inputSchema"]["properties"]
      refute entry["inputSchema"]["additionalProperties"]
    end
    assert tools[0]["annotations"]["readOnlyHint"]
    assert_equal ["operation"], tools[2]["inputSchema"]["required"]
  end

  test "the tools say what they do to an agent" do
    tools = rpc(server, "tools/list")["result"]["tools"]

    # The three read tools change nothing, and only "read" calls NewsMAN.
    assert_equal({ "readOnlyHint" => true, "openWorldHint" => false }, tools[0]["annotations"])
    assert_equal({ "readOnlyHint" => true, "openWorldHint" => false }, tools[1]["annotations"])
    assert_equal({ "readOnlyHint" => true, "openWorldHint" => true }, tools[2]["annotations"])
    # The parameters of an operation are its own: any name must pass the schema.
    assert tools[2]["inputSchema"]["properties"]["params"]["additionalProperties"]
  end

  test "the write tool does not exist on a read only server" do
    response = rpc(server, "tools/call", { "name" => "newsman_write",
                                           "arguments" => DELETE.merge("confirm" => true) })

    assert_equal(-32_602, response["error"]["code"])
    assert_equal 0, @api.count
  end

  # -- newsman_list_operations ---------------------------------------------------------------------

  test "list operations lists a namespace" do
    value = tool(server, "newsman_list_operations", { "namespace" => "segment" }).value

    assert_equal value["operations"].length, value["count"]
    assert(value["operations"].all? { _1["operation"].start_with?("segment.") })
    assert_includes value["operations"], { "operation" => "segment.delete", "effect" => "delete",
                                           "summary" => "Removes a segment from the database" }
  end

  test "list operations filters by effect and by search text" do
    value = tool(server, "newsman_list_operations", { "effect" => "send", "search" => "SMS" }).value

    assert_operator value["count"], :>, 0
    assert(value["operations"].all? { _1["effect"] == "send" })
  end

  test "list operations keeps only the operations whose name or summary has the search text" do
    everything = tool(server, "newsman_list_operations", {}).value
    value = tool(server, "newsman_list_operations", { "search" => "SMS" }).value

    assert_operator value["count"], :>, 0
    assert_operator value["count"], :<, everything["count"]
    value["operations"].each { assert_includes "#{_1["operation"]} #{_1["summary"]}".downcase, "sms" }
  end

  test "list operations an unknown namespace is a tool error" do
    answer = tool(server, "newsman_list_operations", { "namespace" => "nope" })

    assert answer.error
    assert_includes answer.value["error"], 'Unknown namespace "nope".'
  end

  test "list operations shows only the operations an allow list offers" do
    value = tool(server(allow: ["list.all", " subscriber.* ", ""]), "newsman_list_operations").value
    names = value["operations"].map { _1["operation"] }

    assert_includes names, "list.all"
    assert_includes names, "subscriber.getByEmail"
    assert(names.all? { |name| name == "list.all" || name.start_with?("subscriber.") })
  end

  # -- newsman_describe_operation ------------------------------------------------------------------

  test "describe operation says a delete operation needs confirmation" do
    value = tool(server(allow_writes: true), "newsman_describe_operation", { "operation" => "segment.delete" }).value

    assert_equal "segment.delete", value["operation"]
    assert_equal "delete", value["effect"]
    assert_equal "newsman_write", value["call_with"]
    assert value["needs_confirm"]
    assert value["params"]["segment_id"]["required"]
    assert_equal %w[operation effect call_with needs_confirm summary description notes params returns errors
                    rate_limit paged deprecated], value.keys
  end

  test "describe operation says a write is not available on a read only server" do
    assert_equal "not available: this server is read-only",
                 tool(server, "newsman_describe_operation", { "operation" => "segment.delete" }).value["call_with"]
  end

  test "describe operation points a paged read operation to the read tool" do
    value = tool(server, "newsman_describe_operation", { "operation" => "subscriber.search" }).value

    assert_equal "read", value["effect"]
    assert_equal "newsman_read", value["call_with"]
    refute value["needs_confirm"]
    assert value["paged"]
  end

  test "describe operation gives the notes from practice" do
    value = tool(server, "newsman_describe_operation", { "operation" => "subscriber.saveSubscribe" }).value

    assert_includes value["notes"].join(" "), "127.0.0.1"
  end

  test "describe operation suggests the operation for a mistyped one" do
    answer = tool(server, "newsman_describe_operation", { "operation" => "list.al" })

    assert answer.error
    assert_equal 'Unknown operation "list.al". Did you mean "list.all"? Find operations with newsman_list_operations.',
                 answer.value["error"]
  end

  # -- newsman_read --------------------------------------------------------------------------------

  test "read calls a read operation and returns the result" do
    @api.reply({ "email" => "a@example.org", "status" => "subscribed" })

    answer = tool(server, "newsman_read", { "operation" => "subscriber.getByEmail",
                                            "params" => { "list_id" => 5, "email" => "a@example.org" } })

    refute answer.error
    refute answer.response["result"].key?("isError")
    assert_equal({ "email" => "a@example.org", "status" => "subscribed" }, answer.value)
    assert_equal "subscriber.getByEmail", @api.last_operation
    assert_equal({ "list_id" => "5", "email" => "a@example.org" }, @api.last_params)
  end

  test "read refuses without calling the API" do
    {
      { "operation" => "subscriber.saveSubscribe", "params" => {} } =>
        'changes data (effect "write"), so newsman_read does not run it. This server is read-only.',
      { "operation" => "subscriber.getByEmail", "params" => { "list_id" => 5 } } =>
        "subscriber.getByEmail needs: email. See newsman_describe_operation.",
      { "operation" => "subscriber.getByEmail", "params" => { "list_id" => 5, "emial" => "a@example.org" } } =>
        'subscriber.getByEmail has no parameter "emial". Its parameters: list_id, email.',
      { "operation" => "list.all", "all" => true } => 'list.all is not a paged operation: call it without "all".',
      { "operation" => "list.all", "params" => [1] } => '"params" must be an object',
      {} => 'Give the operation, as "namespace.method".',
      { "operation" => "future.thing" } => 'Unknown operation "future.thing".'
    }.each do |arguments, message|
      answer = tool(server, "newsman_read", arguments)

      assert answer.error
      assert_includes answer.value["error"], message
    end
    assert_equal 0, @api.count
  end

  test "read points to the write tool on a server that may write" do
    value = tool(server(allow_writes: true), "newsman_read", { "operation" => "segment.delete" }).value

    assert_includes value["error"], "Use newsman_write."
  end

  test "read cuts a long list and says how many items it had" do
    @api.reply(Array.new(250) { |n| { "n" => n } })

    value = tool(server, "newsman_read", { "operation" => "list.all" }).value

    assert_equal 100, value["items"].length
    assert_equal 100, value["returned"]
    assert_equal 250, value["in_answer"]
    assert_includes value["note"], "Raise max_items (up to 1000)"
  end

  test "read takes max items within its limits and written as a text too" do
    @api.reply((0...1500).to_a)

    three = tool(server, "newsman_read", { "operation" => "list.all", "max_items" => 3 })
    most = tool(server, "newsman_read", { "operation" => "list.all", "max_items" => 99_999 })
    # Some clients send every argument as text.
    text = tool(server, "newsman_read", { "operation" => "list.all", "max_items" => "3" })

    assert_equal [0, 1, 2], three.value["items"]
    assert_equal 1000, most.value["items"].length
    assert_equal [0, 1, 2], text.value["items"]
  end

  test "read cuts a list too large for one result by size and still says how many it had" do
    @api.reply(Array.new(50) { |n| { "n" => n, "text" => "x" * 5000 } })

    value = tool(server, "newsman_read", { "operation" => "list.all" }).value

    assert_operator value["items"].length, :>, 5
    assert_operator value["items"].length, :<, 15
    assert_equal value["items"].length, value["returned"]
    assert_equal 50, value["in_answer"]
    assert_includes value["note"], "cut to fit about 60,000 characters"
  end

  test "read still returns one huge item" do
    @api.reply([{ "text" => "x" * 200_000 }, { "text" => "y" }])

    value = tool(server, "newsman_read", { "operation" => "list.all" }).value

    assert_equal 1, value["items"].length
    assert_equal 2, value["in_answer"]
  end

  test "read returns a short list an empty list and an object as they are" do
    @api.reply([{ "n" => 1 }]).reply([]).reply({ "items" => 3 })
    mcp = server

    assert_equal [{ "n" => 1 }], tool(mcp, "newsman_read", { "operation" => "list.all" }).value
    assert_equal [], tool(mcp, "newsman_read", { "operation" => "list.all" }).value
    assert_equal({ "items" => 3 }, tool(mcp, "newsman_read", { "operation" => "list.all" }).value)
  end

  test "a paged read stops at the item limit and says more is available" do
    # It asks for one item more than the limit, so one call tells whether there is more.
    @api.always { |params| Array.new(Integer(params["limit"])) { |n| { "n" => n } } }

    value = tool(server, "newsman_read", { "operation" => "newsletter.all", "params" => { "list_id" => 5 },
                                           "all" => true, "max_items" => 4 }).value

    assert_equal 4, value["returned"]
    assert value["more_available"]
    assert_equal 4, value["items"].length
    assert_equal 1, @api.count
    assert_equal "5", @api.last_params["limit"]
  end

  test "a paged read says when there is no more" do
    @api.reply([{ "n" => 1 }, { "n" => 2 }])

    value = tool(server, "newsman_read", { "operation" => "newsletter.all", "params" => { "list_id" => 5 },
                                           "all" => true }).value

    assert_equal({ "items" => [{ "n" => 1 }, { "n" => 2 }], "returned" => 2, "more_available" => false }, value)
  end

  test "a paged read too large for one result is cut by size and says more is available" do
    @api.reply(Array.new(50) { |n| { "n" => n, "text" => "x" * 5000 } })

    value = tool(server, "newsman_read", { "operation" => "newsletter.all", "params" => { "list_id" => 5 },
                                           "all" => true }).value

    assert_operator value["items"].length, :<, 15
    assert value["more_available"]
    assert_includes value["note"], "cut to fit"
  end

  test "a paged read never asks for less than the smallest page the operation takes" do
    @api.reply([])

    tool(server, "newsman_read", { "operation" => "transactional.emailHistory",
                                   "params" => { "list_id" => 5, "email" => "a@example.org" },
                                   "all" => true, "max_items" => 3 })

    assert_equal "50", @api.last_params["count"].to_s
  end

  test "read reports an API error as a tool error with the code" do
    @api.reply_error(121, "Could not load subscriber")

    answer = tool(server, "newsman_read", { "operation" => "subscriber.getByEmail",
                                            "params" => { "list_id" => 5, "email" => "a@example.org" } })

    assert answer.error
    assert_equal({ "error" => "Could not load subscriber", "code" => 121, "operation" => "subscriber.getByEmail" },
                 answer.value)
  end

  test "read reports a failure to reach NewsMAN as a tool error" do
    @client, @api = agent_client(max_retries: 0)
    @api.fail(Newsman::TransportError.new("connect ECONNREFUSED", connection_failed: true))

    answer = tool(server, "newsman_read", { "operation" => "list.all" })

    assert answer.error
    assert_equal({ "error" => "connect ECONNREFUSED" }, answer.value)
  end

  test "read refuses an operation outside the allow list" do
    answer = tool(server(allow: ["subscriber.*"]), "newsman_read", { "operation" => "list.all" })

    assert answer.error
    assert_equal "list.all is not among the operations this server offers.", answer.value["error"]
    assert_equal 0, @api.count
  end

  # -- newsman_write -------------------------------------------------------------------------------

  test "write refuses a delete without confirm and explains how to confirm" do
    answer = tool(server(allow_writes: true), "newsman_write", DELETE)

    assert answer.error
    assert_equal 'Not run: segment.delete has the effect "delete" (it removes data, unsubscribes or cancels). ' \
                 'Call again with "confirm": true only if the user asked for exactly this.', answer.value["error"]
    assert_equal 0, @api.count
  end

  test "a dry run sends nothing and shows what would be sent" do
    answer = tool(server(allow_writes: true), "newsman_write",
                  { "operation" => "subscriber.saveSubscribe",
                    "params" => { "list_id" => 5, "email" => "a@example.org", "ip" => "0.0.0.0" }, "dry_run" => true })

    refute answer.error
    assert_equal({ "dry_run" => true, "sent" => false, "operation" => "subscriber.saveSubscribe", "effect" => "write",
                   "needs_confirm" => false,
                   "params" => { "list_id" => 5, "email" => "a@example.org", "ip" => "0.0.0.0", "firstname" => nil,
                                 "lastname" => nil, "props" => nil } }, answer.value)
    assert_equal 0, @api.count
  end

  test "write refuses a read operation" do
    answer = tool(server(allow_writes: true), "newsman_write", { "operation" => "list.all" })

    assert answer.error
    assert_equal "list.all only reads: use newsman_read.", answer.value["error"]
  end

  test "write with a flag that is not a boolean sends nothing" do
    [
      %w[confirm true string], ["confirm", 1, "number"], ["confirm", nil, "null"],
      %w[dry_run true string], ["dry_run", 1, "number"], %w[dry_run false string],
      ["dry_run", [true], "object"]
    ].each do |flag, value, kind|
      answer = tool(server(allow_writes: true), "newsman_write", DELETE.merge(flag => value))

      assert answer.error
      assert_equal "\"#{flag}\" must be the JSON value true or false, not #{kind}. Nothing was sent.",
                   answer.value["error"]
    end
    assert_equal 0, @api.count
  end

  test "write sends a confirmed delete" do
    @api.reply(true)

    answer = tool(server(allow_writes: true), "newsman_write", DELETE.merge("confirm" => true))

    refute answer.error
    assert_equal({ "operation" => "segment.delete", "result" => true }, answer.value)
    assert_equal "9", @api.last_params["segment_id"].to_s
  end

  test "a plain write needs no confirmation and fills the parameters that may be null" do
    @api.reply(77)

    value = tool(server(allow_writes: true), "newsman_write",
                 { "operation" => "subscriber.saveSubscribe",
                   "params" => { "list_id" => 5, "email" => "a@example.org", "ip" => "0.0.0.0" } }).value

    assert_equal({ "operation" => "subscriber.saveSubscribe", "result" => 77 }, value)
    assert_equal({ "list_id" => 5, "email" => "a@example.org", "ip" => "0.0.0.0", "firstname" => nil,
                   "lastname" => nil, "props" => nil }, @api.last_params)
  end

  test "write refuses a write outside the allow list" do
    answer = tool(server(allow_writes: true, allow: ["subscriber.*"]), "newsman_write", DELETE.merge("confirm" => true))

    assert answer.error
    assert_includes answer.value["error"], "is not among the operations this server offers"
    assert_equal 0, @api.count
  end
end
