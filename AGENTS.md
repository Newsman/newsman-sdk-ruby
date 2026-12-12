# NewsMAN Ruby SDK - notes for AI agents

This file is for an AI agent that writes Ruby code with this SDK, runs its command line tool, or
changes the SDK itself. NewsMAN is an email, SMS and WhatsApp marketing service; the SDK calls
its API V2 (212 operations in 17 namespaces). Gem: `newsman-sdk`, loaded with
`require "newsman/sdk"`, top module `Newsman`. (The gem named `newsman` is another project: do
not install it.)

## The four ways in

| You want to                             | Use                                                   |
| --------------------------------------- | ----------------------------------------------------- |
| Write Ruby that calls NewsMAN           | `Newsman::Client.new(token)` (below)                  |
| Look something up or run one call       | the `newsman` command (`exe/newsman`)                 |
| Work as an agent with tools             | the MCP server: `newsman mcp`                         |
| Give tools to an agent you write        | `Newsman::Agent::Tools.new(client)`                   |

## Find an operation before you write a call

Do not guess operation names, method names or keywords. Look them up:

```sh
newsman list-methods subscriber             # the operations of a namespace
newsman list-methods --search=unsubscribe
newsman describe subscriber.saveSubscribe   # parameters, answer, errors; add --json
```

`describe` also prints notes on what the API was seen to do where NewsMAN's reference is silent
or wrong. Read them: they are the traps others already hit.

The same data is available in code: `Newsman.operations`, `Newsman.operation_info(id)` (Ruby
name, HTTP method, parameters, risk, rate limit), `Newsman.operation_risk(id)`,
`Newsman.paged_operations`, and `Newsman::Reference.describe(id)` (texts, examples, errors,
notes).

The same reference as pages, one per namespace: `docs/reference/<namespace>.md`. The guide, one
page per subject (subscribers, messages, ecommerce, webhooks, OAuth, concurrency, data work,
testing...), is in `docs/guide/`. The signatures of every method are in `sig/` (RBS).

## Calling the API from Ruby

```ruby
require "newsman/sdk"

client = Newsman::Client.new(ENV.fetch("NEWSMAN_API_TOKEN")) # "<user id>-<api key>"

# Generated methods: client.<namespace>.<method>(keyword: value, ...)
lists = client.list.all
id = client.subscriber.save_subscribe(
  list_id: 12345,
  email: "john@example.org",
  firstname: "John",
  lastname: "Doe",
  ip: "203.0.113.7", # the address of the visitor who subscribed
  props: { "city" => "Cluj" }
)
sent = client.newsletter.all(list_id: 12345, status: 5, limit: 5) # 5: sent

# The same call by the name of the API:
same_id = client.call("subscriber.saveSubscribe", list_id: 12345, email: "john@example.org", ip: "203.0.113.7")
```

- **Names**: the API calls an operation `subscriber.saveSubscribe`; the Ruby method is
  `client.subscriber.save_subscribe`. The namespace is a method of the client
  (`client.sms`, `client.whatsapp`, `client.import`) and the method is the API name in
  snake_case (`getByEmail` is `get_by_email`, `saveUnsubscribeById` is
  `save_unsubscribe_by_id`). The keywords are the API's parameter names, unchanged
  (`list_id`, `ip`). `client.call`, `client.call_csv`, `client.paginate`, the command line tool
  and the MCP tools take the API names.
- **Required parameters are required keywords.** Leaving one out is an `::ArgumentError` from
  Ruby itself; passing `nil` for one is a `Newsman::InvalidArgumentError`. Nothing is sent.
- **Optional keywords default to `Newsman::NOT_GIVEN`**: left out, they are not sent. `nil` is
  sent as null. A parameter NewsMAN requires but accepts as null is an optional keyword, and is
  sent as null when it is left out. With `client.call` a missing key is not sent and a `nil`
  value is sent as null.
- **Ruby 3.3 or above. No runtime dependency.**
- **Answers are plain Ruby values** from `JSON.parse`: Hashes with String keys
  (`list["list_name"]`, never `list[:list_name]`), Arrays, Strings, Integers, Floats, true,
  false, nil. NewsMAN sends ids as numbers in one answer and as text in another: compare them
  with `.to_s`, or convert with `Integer(id)`.
- **Times are Numeric seconds** (`timeout: 30`, `retry_delay: 0.5`). A `Time` given as a
  parameter is written as NewsMAN's date text (`"2026-01-31 09:30:00"`, no zone). There are no
  settings per call: `client.with(timeout: 5)` gives a copy of the client with other settings.
- A transactional send answers "queued", which is not "delivered". Ask
  `mailer.status(send_id, email)` (or `mailer.status_of(result)`) a moment later: it reads the
  history and gives a `Newsman::SendStatus` (`state`: pending, sent, viewed, clicked, bounced,
  rejected, with `reason`).
- **Errors are exceptions.** Every exception of the SDK includes the module `Newsman::Error`,
  so `rescue Newsman::Error` catches them all. `Newsman::APIError` carries `code` (NewsMAN's
  code), `operation`, `message` and `status`; its subclasses name the kind:
  `RateLimitError`, `AuthenticationError`, `AccessDeniedError`, `MissingParameterError`,
  `UnknownOperationError`, `ServerError`. No HTTP answer at all is a
  `Newsman::TransportError` (`timed_out?`, `connection_failed?`, `reason_code`). An answer
  that cannot be read is a `Newsman::InvalidResponseError`. A value the SDK refuses before any
  call is a `Newsman::InvalidArgumentError` (also an `::ArgumentError`).
- A client is safe for use by many threads: make one and share it.

### Helpers worth knowing

| Job                                  | Use                                                                         |
| ------------------------------------ | --------------------------------------------------------------------------- |
| Read every page of a paged operation | `client.paginate("subscriber.search", params).each { \|item\| ... }`        |
| Import many subscribers              | `Newsman::SubscriberImporter.new(client)`: `import`, `wait_until_done`      |
| Send shop orders                     | `Newsman::OrderSync.new(client)` with `Newsman::Order.create(...)`          |
| Read a `download.*` CSV              | `Newsman::Download.read_csv_rows(link)`; to a file: `Newsman::Download.save_csv_file(link, path)` |
| Read CSV text                        | `Newsman::CSVText.each_record(io)`, `Newsman::CSVText.parse(text)`          |
| Send a transactional email           | `Newsman::TransactionalMailer.new(client, list_id: id)`, `send_email(...)`  |
| Send a message that is already MIME  | `mailer.send_raw(mime, recipients)`; a `Mail::Message`: `mailer.send_message(message)` |
| Connect a customer account (OAuth)   | `Newsman::OAuth::Client.new(client_id, redirect_uri: ..., client_secret: ...)` |
| Read the events NewsMAN posts to you | `Newsman::Webhook::RackApp.new(secret: ...) { \|event\| ... }`; or `Newsman::Webhook.from_rack(env)` |
| Print the tracking script on a page  | `Newsman::TrackingScript.new(remarketing_id)` (server side)                 |
| Stay under the rate limits           | `Newsman::Client.new(token, rate_limiter: Newsman::MemoryRateLimiter.new)`  |
| Use a proxy or other certificates    | `https_proxy` in the environment; `Newsman::NetHTTPTransport.new(configure: ->(http) { ... })` |
| Give API tools to a model            | `Newsman::Agent::Tools.new(client)`: `definitions`, `call(name, arguments)` |
| Test code without the network        | `Newsman::Testing::MockAPI.new`, `api.client`                               |

### Sending a transactional email

```ruby
mailer = Newsman::TransactionalMailer.new(client, list_id: 12345) # account_id: "..." is optional
results = mailer.send_email(
  from: { email: "news@example.org", name: "News" },
  to: [{ email: "anna@example.org", params: { "name" => "Anna" } }],
  subject: "Hello",
  html: "<p>Hello</p>" # and / or text:; attachments: [{ name: "a.pdf", content: bytes }]
)
# One result per recipient: "email", "status" ("queued"), "send_id", "reason"
status = mailer.status_of(results.first) # status.state, status.reason
```

The keys of an email (Symbol or String keys): `from`, `to`, `subject`, `html`, `text`,
`template`, `html_template`, `text_template`, `template_engine`, `params`, `headers`,
`reply_to`, `cc`, `bcc`, `attachments`, `images`. `Newsman::Email.build(email)` checks it and
shows what would be sent, without sending.

### Orders

```ruby
require "bigdecimal"

order = Newsman::Order.create(
  order_no: 1042,
  email: "john@example.org",
  products: [{ id: "S-003", quantity: 3, price: BigDecimal("24.99") }],
  total: BigDecimal("74.97"), # BigDecimal (exact), Integer, Float or String
  currency: "EUR"
)
sync = Newsman::OrderSync.new(client)
purchase_id = sync.save_order(12345, order) # many: sync.save_orders(12345, orders)
```

### Bulk imports

```ruby
importer = Newsman::SubscriberImporter.new(client)
ids = importer.import(12345, [
  { "email" => "ana@example.org", "firstname" => "Ana", "city" => "Cluj" }, # other keys: properties
  { "email" => "ion@example.org" }
], segments: [7])
```

It sends the rows in as many `import.jsonl` calls as their size needs and returns the import
ids. Any Enumerable works (an Enumerator, `find_each` of a model), read one row at a time.
NewsMAN imports in the background: `importer.wait_until_done(ids)` waits for the end, and
`Newsman::SubscriberImporter.all_finished?(statuses)` says whether all finished. An import
that stops part-way raises `Newsman::ImportInterruptedError` with the `import_ids` already
queued and `subscribers_sent`.

### The tracking script

```ruby
script = Newsman::TrackingScript.new("12345-12345-000000000000000000000000-0123456789abcdef")
script.identify("john@example.org", "John", "Doe")
script.purchase(
  { "id" => "1042", "revenue" => "74.97" },
  [{ "id" => "S-003", "name" => "Shirt", "price" => "24.99", "quantity" => 3 }]
)
html = script.render # a <script> element, for the page shown right after the purchase
```

The remarketing id has four parts joined by dashes;
`Newsman::TrackingScript.from_settings(client.remarketing.get_settings(list_id: 12345))` makes
the script from the settings of the list. Other events: `view_product`, `view_list`,
`add_to_cart`, `remove_from_cart`, `track`, `run`; `nonce` for a page with a Content Security
Policy. Every method returns the script, so the calls can be chained. A script is for one page
view; do not share it between threads.

### Webhooks

```ruby
events = Newsman::Webhook.parse('[{"type":"unsub","data":{"email":"john@example.org"}}]')
events.each do |event|
  puts "#{event.type} #{event.email}" if event.should_stop_sending? # unsubscribe, spam complaint, hard bounce
end
```

NewsMAN posts a form with one field, `newsman_events`, holding JSON; a JSON body is read too.
`Newsman::Webhook::RackApp` is a ready Rack app (mount it in Rails routes, Sinatra or
`config.ru`); `Newsman::Webhook.from_rack(env)`, `from_form(params)` and
`from_body(body, content_type)` read a request in an action of your own. NewsMAN does not sign
its calls: put a long random secret in the URL and check it (`RackApp.new(secret: ...)`, or
`Newsman::Webhook.secret_valid?(expected, given)`).

### Testing code that uses the SDK

```ruby
api = Newsman::Testing::MockAPI.new
client = api.client # a Newsman::Client that talks to the mock, never to the network

api.reply([{ "list_id" => "1", "list_name" => "Main", "list_type" => "newsletter" }]) # the next answer
api.reply_error(123, "Invalid email address")                                         # then an API error
api.reply_csv("email\na@example.org\n")                                                # a CSV answer
api.fail("No route.", connection_failed: true)                                         # a network failure
api.always { |request| [] }                                                            # when the queue is empty
```

Answers are handed out in the order they were queued, one per HTTP call (a paged read takes
one per page, a retried call one per try), and a queued answer nobody asked for goes to the
NEXT call: check `api.queued` is 0 when a step is done. `api.requests` holds every request,
`api.last_request` the last one, with `http_method`, `url`, `operation`, `headers`, `body`,
`params` and `timeout`, where `params` is what the server would read (for a GET every value is
text: `"12345"`, `"null"`). A call that finds the queue empty raises
`Newsman::Testing::UnexpectedRequestError`, which is not a `StandardError`, so a
`rescue => e` of the code under test does not hide it. `Newsman::Client.new(token, transport:
api)` puts the mock in a client you make yourself.

What to queue for the helpers: `SubscriberImporter#import` takes one answer per call, the
import id as text (`api.reply("imp-1")`); `OrderSync#save_order` takes the purchase id as text;
`save_orders` takes a Hash, order number to `{"saved" => true, "errors" => []}`;
`TransactionalMailer#send_email` takes an Array with one `{"email", "send_id", "status"}` for
every recipient. `newsman describe <operation>` shows the answer of any operation.

## Traps

- **A required parameter that may be null**: `subscriber.saveSubscribe` needs `firstname`,
  `lastname` and `props` even when they are null. The SDK sends null for the ones you leave
  out (generated methods, `client.call`, the command line tool and the agent tools all do).
- **Symbols are not String keys**: answers have String keys. Parameters may use Symbol or
  String keys; a Symbol value is sent as its text.
- **Every API error is HTTP 400** with `{"err": true, "message": ..., "code": ...}`. Rescue by
  class or branch on `e.code`, never on the HTTP status.
- **Subscriber IP**: an empty value and `127.0.0.1` are refused (code 122). When the person's
  address is not known, send `0.0.0.0`.
- **Test addresses**: addresses at `example.com` are refused (code 123). Use a domain you own.
- **Text that looks like JSON**: NewsMAN decodes top-level text values once (`"1e3"` would become
  `1000`, `"null"` would become empty). The SDK protects such values by default; do not add your
  own escaping.
- **Rate limits**: 1000 calls a minute per account; `import.*` 30 calls an hour together;
  `segment.all` 20 a minute; `subscriber.initSubscribe` 100 an hour. For many subscribers use
  `SubscriberImporter`, never a loop of `save_subscribe`, and never one thread per row.
- **Imports and order batches run in the background.** The call returns an id; follow it with
  `client.import.status(import_id: id)` or `importer.wait_until_done`.
- **Paging differs per operation** (page from 0, page from 1, offset, cursor). Use
  `client.paginate(operation, params, page_size: n)`: it sets the size parameter itself (a
  `limit` or `count` you pass is replaced) and stops at the first page that comes back shorter
  than the page size. A failure in the middle raises from the loop.
- **Subscriber status when reading** (`subscriber.search`, `list.getSubscribers`): required, one
  of `subscribed`, `unsubscribed`, `bounced`, `inactivated`. There is no "all", and a misspelt
  status is silently read as `subscribed`. To read a whole list, loop over the statuses.
- **Webhook events** are `{"type": ..., "data": {"email": ...}}` inside the form field
  `newsman_events`; build test payloads in that shape.
- **To see a request without sending it**: `newsman api <operation> ... --dry-run`, or in code
  `client.build_request(operation, params)`, or a `Newsman::Testing::MockAPI` and its
  `last_request`.
- **GET and POST are chosen for you** from the API description. Do not build URLs by hand.
- **Forking servers** (Puma in cluster mode, Unicorn, Passenger): a client may be made before the
  fork; each call opens its own connection, so nothing is shared across processes. A
  `MemoryRateLimiter` counts for one process only.
- **Never log or print the token.** The client keeps it out of `inspect`, `to_s`, the log and
  the error messages.

## Safety: this acts on real people

`Newsman.operation_risk(id)` gives the effect of an operation: `:read`, `:write`, `:send`
(NewsMAN delivers email, SMS or WhatsApp messages) or `:delete` (removes data, unsubscribes,
anonymises, cancels a send).

- Run a `send` or `delete` operation only when the user asked for exactly that action, on
  exactly that list. Never "to test".
- Prefer a dry run first: `newsman api <operation> ... --dry-run` prints the request and sends
  nothing.
- Never change the webhook of a list (`webhook.setListWebhook`) or the settings of an
  integration without being asked: a live shop may depend on them.

## The command line tool

```sh
newsman api subscriber.getByEmail --list_id=12345 --email=john@example.org
newsman api subscriber.search --list_id=12345 --keywords=example.org --status=subscribed --all --jsonl
newsman api subscriber.saveSubscribe --list_id=12345 --email=john@example.org --ip=203.0.113.10 \
    --props:json='{"city":"Cluj"}'
```

- `gem install newsman-sdk` installs it; in a project with a Gemfile, `bundle exec newsman`.
- Parameters are `--name=value` with the API names. `--name:json=VALUE` passes exact JSON
  (`--firstname:json=null`), `--name:file=PATH` passes the content of a file, `--data=JSON` (or
  `--data=@file`, `--data=-`) passes all parameters as one object.
- The answer is JSON on the standard output. Add `--json` to get errors as JSON on the standard
  error: `{"error": {"type", "message", "exit_code", "code", "operation"}}`.
- The token comes from `--token`, then `--profile`, then `NEWSMAN_API_TOKEN` (or
  `NEWSMAN_USER_ID` with `NEWSMAN_API_KEY`), then the saved default profile (`newsman login`).
- `--read-only` (or `NEWSMAN_READ_ONLY=1`) refuses every operation that is not a read.
- `--dry-run` prints what would be sent and sends nothing. It needs no token and no `--yes`.
- A `send` or `delete` operation needs `--yes` when no person is at the keyboard. Do not add
  `--yes` on your own initiative.

Exit codes: 0 done, 1 unexpected failure, 2 wrong command line, 3 token missing or refused,
4 NewsMAN answered with an error, 5 rate limit, 6 NewsMAN not reachable, 7 refused (read-only
mode, or not confirmed).

The tool, its options, its exit codes and its profile file are the same as in the other NewsMAN
SDKs: what you know of one holds for the others.

## The MCP server

`newsman mcp` speaks the Model Context Protocol on the standard input and output, one JSON-RPC
message per line. Example client configuration, with the full path of the installed command
(`which newsman` shows it):

```json
{
    "mcpServers": {
        "newsman": {
            "command": "/usr/local/bin/newsman",
            "args": ["mcp"],
            "env": { "NEWSMAN_API_TOKEN": "<user id>-<api key>" }
        }
    }
}
```

An MCP client starts the server with an almost empty environment: a token exported in your
shell is not seen, and neither is a Ruby version manager set up in your shell profile. Give the
full path of the command and the token in `"env"` as above, or save a profile once with
`newsman login` (then no token is needed in the configuration).

Tools: `newsman_list_operations`, `newsman_describe_operation`, `newsman_read`, and
`newsman_write` only when the server is started with `--allow-writes`. `newsman_write` runs a
`send` or `delete` operation only with `"confirm": true`, and has `"dry_run": true`.
`--allow='subscriber.*'` narrows the operations offered; it may be repeated. A program can run
the same server on its own streams:
`Newsman::MCP::Server.new(client, allow_writes: false).run($stdin, $stdout)`.

## The same tools in Ruby

For an agent written in Ruby, with no MCP client in between:

```ruby
tools = Newsman::Agent::Tools.new(client) # allow_writes: true adds newsman_write; allow: ["subscriber.*"]
definitions = tools.definitions # [{"name", "description", "input_schema"}, ...] for the model

answer = begin
  tools.call(Newsman::Agent::READ, { "operation" => "list.all" })
rescue Newsman::Agent::ToolError => e
  { "error" => e.message } # a refusal the model can read and correct
end
text = JSON.generate(answer) # hand it back to the model
```

An error of NewsMAN is not raised: the answer is a Hash with `"error"`, `"code"` and
`"operation"` for the model to read. `tools.instructions` is the text for the system prompt.

## Changing the SDK itself

- Ruby 3.3 is the floor: nothing newer from the language or the standard library.
  `# frozen_string_literal: true` in every file.
- No runtime dependency. Do not add one: only net/http, json, uri, openssl and securerandom
  from the standard library (not `csv`, `base64`, `bigdecimal` or `logger`, which left the
  default gems).
- Times are Numeric seconds. Bad input raises `Newsman::InvalidArgumentError` before anything
  is sent. The API key never appears in `inspect`, `to_s`, an error message or a log.
- Do not edit `lib/newsman/generated/*` or `sig/newsman/generated/*`: they are made from the
  API description by `rake generate` (`tools/generate.rb`).
- Do not edit `docs/reference/*`: it is made by `rake docs` (`tools/genref.rb`).
- The `ruby` examples of `README.md`, of this file and of `docs/guide/` are parsed and their
  names checked against the SDK by `test/docs_test.rb`; a block marked "ruby run" also runs,
  offline. Mark a block that cannot be checked as "ruby no-check".
- Before finishing: `tools/check.sh` (generated files and reference up to date, RuboCop, RBS,
  the tests). Every change in behaviour comes with a test.
