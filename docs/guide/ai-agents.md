# AI agents

There are four ways for an AI agent to work with NewsMAN through this gem.

## 1. An agent that writes Ruby

[`AGENTS.md`](../../AGENTS.md) at the root of the repository is written for coding agents: how
to find an operation, how calls are shaped, the traps, the safety rules. Copy it, or the parts
you need, into your project's own agent notes. [`llms.txt`](../../llms.txt) is the index of the
documentation in the format agents expect.

Every generated method carries, in its YARD comment, the API's description, each parameter,
the answer and the error codes, and the RBS signatures in `sig/` give the types. So an agent
that reads the gem's source, or runs `ri` or `yard`, needs no other reference. The
[reference pages](../reference/README.md) have the same, one page per namespace.

The same data can be read in code, from `Newsman::Reference`:

```ruby run
require "newsman/sdk"

op = Newsman::Reference.describe("subscriber.saveSubscribe")
puts op["effect"]             # write
puts op["ruby"]               # subscriber.save_subscribe
puts op["params"].keys.inspect # ["list_id", "email", "firstname", "lastname", "ip", "props"]
puts op["notes"]              # what the API was seen to do where NewsMAN's reference is silent

puts Newsman.operation_risk("newsletter.confirm") # send
```

`Newsman::Reference.describe` gives `nil` for an operation that does not exist.
`Newsman::Reference.notes(id)` gives the notes alone, and `Newsman.operation_info(id)` the
Ruby name, the HTTP method, the parameters, the effect and the rate limit.

## 2. An agent with a terminal

The [command line tool](cli.md) was built with agents in mind:

- `newsman list-methods`, `newsman list-methods --search=TEXT` and
  `newsman describe <operation>` answer "what can I call and how", without a token;
- results are JSON on the standard output, errors are JSON with `--json`, and the exit code
  (the number a command hands back when it ends) tells the kind of failure;
- `newsman api <operation> ... --dry-run` shows a request without sending it;
- an operation that sends messages or deletes is refused when no person is at the keyboard,
  unless the command carries `--yes`;
- `NEWSMAN_READ_ONLY=1` in the agent's environment (the named values a program is started
  with) makes every change impossible.

## 3. An MCP server

The [Model Context Protocol](https://modelcontextprotocol.io) (MCP) is the way an AI
application starts a helper program and calls the tools it offers. `newsman mcp` is such a
program. It talks on its standard input and output, the two channels a program has for what is
sent into it and for what it prints: the AI application (the "MCP client") starts the command
and writes to it. Nothing listens on the network.

Install the gem (see [The command line tool](cli.md)), then give the full path of the command
to the MCP client:

```json
{
    "mcpServers": {
        "newsman": {
            "command": "/home/me/.rbenv/shims/newsman",
            "args": ["mcp"],
            "env": { "NEWSMAN_API_TOKEN": "<user id>-<api key>" }
        }
    }
}
```

`command -v newsman` says where the command is. An MCP client starts the server with an almost
empty environment: a token exported in your shell is not seen. Give it in `"env"` as above, or
save a profile once with `newsman login` (then no token is needed in the configuration). Without
a token the server does not start: it ends with exit code 3 and says so on the standard error.
In a project that pins the gem with Bundler, the command can be `bundle` with the arguments
`["exec", "newsman", "mcp"]` and `"cwd"` set to the project.

The server offers four tools instead of 212, so it does not fill the agent's context:

| Tool                         | What it does                                          |
| ---------------------------- | ----------------------------------------------------- |
| `newsman_list_operations`    | The operations, by namespace, search word or effect   |
| `newsman_describe_operation` | Parameters, answer, errors and notes of one operation |
| `newsman_read`               | Runs an operation that only reads                     |
| `newsman_write`              | Runs an operation that changes something              |

When it starts, the server also tells the agent how to work: list the operations, describe the
one it needs, then call it. The answer of `newsman_describe_operation` names the tool to call
the operation with (`call_with`) and says whether it needs a confirmation (`needs_confirm`).

### What the agent may do

- **By default the server is read-only**: `newsman_write` is not offered at all.
- `newsman mcp --allow-writes` adds `newsman_write`. An operation that sends messages or deletes
  still runs only when the agent passes `"confirm": true`, which gives the MCP client a moment
  to ask you. `"dry_run": true` checks the call and shows what would be sent, without sending
  it.
- `--read-only`, `NEWSMAN_READ_ONLY=1` or a profile saved as read-only keeps the server
  read-only even with `--allow-writes`.
- `--allow=PATTERN` (may be repeated) narrows what is offered: `--allow=subscriber.*`,
  `--allow=list.all`. The agent neither sees nor can call the other operations. A pattern that
  matches no operation is taken for a typing mistake: the server does not start (exit code 2).
- Long lists are cut to `max_items` (100 unless the agent asks for more, 1000 at most) and to
  about 60,000 characters, the size MCP clients take in one result. A cut list comes as
  `{"items", "returned", "in_answer", "note"}`, where `in_answer` is the number of items
  NewsMAN returned. For a paged operation `"all": true` follows the pages until `max_items`
  items are read; the answer is then `{"items", "returned", "more_available"}`.
- The parameters are checked before the call: one the operation does not have, or a required
  one that is missing, is refused with the names the operation takes. A required parameter that
  may be null is sent as null when it is left out.
- An error of NewsMAN is given to the agent as the result of the tool, with its message, its
  code and the operation.

Give an agent the smallest set that does its job, and a key of a test account while you try
things out: an email sent to a list cannot be taken back.

The same options on the command line:

```sh
newsman mcp
newsman mcp --allow-writes --allow='subscriber.*' --allow=list.all
```

### The server inside a program of your own

`Newsman::MCP::Server` is the server, for a program that wants to run it on its own streams.
`allow_writes:` and `allow:` are the two settings above:

```ruby
require "newsman/sdk"

client = Newsman::Client.new(ENV.fetch("NEWSMAN_API_TOKEN"))
server = Newsman::MCP::Server.new(client, allow: ["list.all", "subscriber.*"])
# Serves until the input ends: one JSON message per line in, one per line out.
server.run($stdin, $stdout)
```

`server.handle(message)` answers one JSON-RPC message and returns the answer as text (`nil` for
a notification), for a program that carries the messages another way. It raises nothing: a bad
message or a failed call is an answer too.

```ruby run
require "newsman/sdk"

api = Newsman::Testing::MockAPI.new
server = Newsman::MCP::Server.new(api.client)
puts server.handle('{"jsonrpc":"2.0","id":7,"method":"ping"}') # {"jsonrpc":"2.0","id":7,"result":{}}
```

## 4. The same four tools, for an agent written in Ruby

When your own program runs the agent (it calls a model, and the model asks for tools), no MCP
server is needed. `Newsman::Agent::Tools` gives the four tools as plain Ruby: their definitions
for the model, and one method that runs what the model asked for.

```ruby
tools = Newsman::Agent::Tools.new(client) # read-only; allow_writes: true adds newsman_write

definitions = tools.definitions   # for the model: name, description, input_schema of each tool
instructions = tools.instructions # for the system prompt: how to work with them

# When the model asks for a tool, run it and hand the result back as text:
run_tool = lambda do |name, arguments|
  JSON.generate(tools.call(name, arguments))
rescue Newsman::Agent::ToolError => e
  "Error: #{e.message}" # the model reads it and corrects its call
end

text = run_tool.call(Newsman::Agent::READ, { "operation" => "list.all" })
```

The same, offline, against a stand-in for the API:

```ruby run
require "newsman/sdk"
require "json"

api = Newsman::Testing::MockAPI.new
api.reply([{ "list_id" => "12345", "list_name" => "Main", "list_type" => "newsletter" }])
api.reply_error(15, "Too many requests")
tools = Newsman::Agent::Tools.new(api.client, allow: ["list.all", "subscriber.*"])

puts tools.definitions.map { |d| d["name"] }.inspect
# ["newsman_list_operations", "newsman_describe_operation", "newsman_read"]
puts JSON.generate(tools.call(Newsman::Agent::READ, { "operation" => "list.all" }))

# An error of NewsMAN is the result of the tool, for the model to read.
puts tools.call("newsman_read", { "operation" => "list.all" }).inspect
# {"error" => "Too many requests", "code" => 15, "operation" => "list.all"}

begin
  tools.call("newsman_read", { "operation" => "segment.delete" })
rescue Newsman::Agent::ToolError => e
  puts e.message # segment.delete is not among the operations this server offers.
end
```

- `definitions` gives an Array of Hashes with the keys `"name"`, `"description"` and
  `"input_schema"`: the names the Anthropic API takes. For an API that wants the schema under
  another key (OpenAI: `"parameters"`), build its entries from these. `specs` gives the tools
  the way MCP lists them.
- `call(name, arguments)` takes the name of the tool and the arguments as the model sent them
  (a Hash, or JSON text). It checks them the way the MCP server does, with the same limits and
  the same answers. The answer is a plain Ruby value with String keys, ready for
  `JSON.generate`.
- A `Newsman::Agent::ToolError` is a refusal the model can act on: an unknown tool or
  operation, a wrong parameter, a send or a delete without `confirm`. Nothing was sent. It
  includes `Newsman::Error`.
- An error NewsMAN answers with is not raised: it is the result of the tool,
  `{"error", "code", "operation"}`, for the model to read. When NewsMAN cannot be reached the
  result is `{"error"}`.
- `Newsman::Agent::Tools.new(client, allow_writes: true, allow: ["subscriber.*"])` takes the
  two settings of the server. `allow_writes:` must be a real `true` or `false`.
- The tools are also methods, for code that calls them itself: `list_operations`,
  `describe_operation`, `read` and `write`:

```ruby
tools.list_operations(namespace: "subscriber", effect: "read")
tools.read("newsletter.all", { "list_id" => 12345 }, all: true, max_items: 300)
tools.write("segment.delete", { "segment_id" => 12345 }, dry_run: true) # sends nothing
```

The constants `Newsman::Agent::LIST_OPERATIONS`, `DESCRIBE_OPERATION`, `READ` and `WRITE` hold
the names of the tools.

Next: [Testing your code](testing.md)
