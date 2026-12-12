# NewsMAN SDK for Ruby

The Ruby SDK of the [NewsMAN API V2](https://api.newsman.app/docs/en): email, SMS and WhatsApp
marketing - lists, subscribers, segments, newsletters, transactional messages, imports,
ecommerce remarketing and webhooks.

- One method per API operation (212 operations, 17 namespaces), generated from the API
  description. The YARD comment of each has the parameters, the answer and the error codes.
- No runtime dependency: only Ruby's standard library. Ruby 3.3 or newer.
- Keyword arguments named as the API, answers as plain Hashes and Arrays, an exception class
  for each kind of failure, Enumerators for the paged reads, RBS signatures.
- Safe retries, a client-side rate limiter, logging that never shows the API key. One client
  is safe for use by many threads at once.
- Helpers for the larger jobs: bulk imports, exports, order history, transactional email,
  webhooks (a Rack app), OAuth, the remarketing script.
- A command line tool (`newsman`) and an MCP server for AI agents.

## Install

```sh
gem install newsman-sdk
```

Or in a Gemfile:

```ruby
gem "newsman-sdk"
```

Until the gem is on RubyGems, take it from GitHub, in a Gemfile:

```ruby
gem "newsman-sdk", git: "https://github.com/Newsman/newsman-sdk-ruby", tag: "1.0.0"
```

The gem is `newsman-sdk`, and it is loaded with `require "newsman/sdk"`. The gem installs the
`newsman` command line tool too.

## First call

The token is on the NewsMAN account page, under API: the user id and the API key joined by a
dash.

```ruby
require "newsman/sdk"

client = Newsman::Client.new(ENV.fetch("NEWSMAN_API_TOKEN")) # "<user id>-<api key>"

client.list.all.each { |list| puts "#{list["list_id"]} #{list["list_name"]}" }

begin
  id = client.subscriber.save_subscribe(
    list_id: 12345,
    email: "ana@example.org",
    firstname: "Ana",
    ip: "203.0.113.7" # the address of the visitor who subscribed
  )
  puts "subscriber #{id}"
rescue Newsman::APIError => e
  puts "NewsMAN refused: #{e.code} #{e.message}"
end
```

Every call is `client.<namespace>.<method>(...)`, with the API's names in snake_case:
`subscriber.saveSubscribe` is `client.subscriber.save_subscribe`. The keywords are the API's
parameter names. A required parameter is a required keyword; an optional one that is left out
is not sent, and `nil` sends null. The same call by the API's own names:

```ruby
client.call("subscriber.saveSubscribe", list_id: 12345, email: "ana@example.org", ip: "203.0.113.7")
```

Every answer is the decoded JSON: a Hash with String keys, an Array, a String, an Integer, a
Float, true, false or nil.

## What is in it

The examples below use `client`, a `Newsman::Client`.

### Paged operations

```ruby
client.paginate("subscriber.search", list_id: 12345, keywords: "", status: "subscribed").each do |subscriber|
  puts subscriber["email"]
end
```

`paginate` returns an `Enumerator`: nothing is sent until it is read, and `.lazy`, `.first(n)`
and `.each_slice(n)` work as usual.

### Errors

Every failure raises an exception, and each kind has a class. All of them include
`Newsman::Error`.

```ruby
begin
  client.subscriber.get_by_email(list_id: 12345, email: "nobody@example.org")
rescue Newsman::RateLimitError
  # too many calls: try again in a minute
rescue Newsman::APIError => e
  puts e.code, e.message, e.operation
rescue Newsman::TransportError
  # no answer: network, DNS, timeout
end
```

### Settings

```ruby
require "logger"

client = Newsman::Client.new(
  ENV.fetch("NEWSMAN_API_TOKEN"),
  timeout: 10,                        # seconds for one HTTP call (default 30)
  max_retries: 2,                     # safe calls are tried again (default 2)
  user_agent_suffix: "MyShop/2.1",
  logger: Logger.new($stderr)
)
```

One client is safe for use by many threads at once: make it once and share it.

### Transactional email

```ruby
mailer = Newsman::TransactionalMailer.new(client, list_id: 12345)
results = mailer.send_email(
  from: { email: "shop@example.org", name: "My Shop" },
  to: "john@example.org",
  subject: "Your order",
  html: "<p>Thank you for your order.</p>"
)
status = mailer.status_of(results.first) # later: sent, viewed, bounced, rejected...
puts status.state
```

A message that is already MIME is sent as it is with `mailer.send_raw(mime, recipients)`, and a
`Mail::Message` (what Action Mailer builds) with `mailer.send_message(message)`.

### Many subscribers at once

```ruby
importer = Newsman::SubscriberImporter.new(client)
ids = importer.import(12345, [
  { "email" => "john@example.org", "firstname" => "John", "city" => "Cluj" },
  { "email" => "ana@example.org", "firstname" => "Ana", "city" => "Iasi" }
]) # any Enumerable: a file read line by line, find_each of a model
statuses = importer.wait_until_done(ids)
```

### Exports

```ruby
link = client.download.subscribed(list_id: 12345)
Newsman::Download.read_csv_rows(link).each do |row| # never the whole file in memory
  puts row["email"]
end
```

### Orders

```ruby
require "bigdecimal"

order = Newsman::Order.create(
  order_no: 1042,
  email: "john@example.org",
  products: [{ id: "S-003", quantity: 3, price: BigDecimal("24.99") }],
  total: BigDecimal("74.97"),
  currency: "EUR"
)
purchase_id = Newsman::OrderSync.new(client).save_order(12345, order)
```

### Webhooks

```ruby
# config/routes.rb (Rails); the webhook URL carries ?secret=...
mount Newsman::Webhook::RackApp.new(secret: ENV.fetch("NEWSMAN_WEBHOOK_SECRET")) { |event|
  puts "stop writing to #{event.email}" if event.should_stop_sending?
}, at: "/newsman/webhook"
```

### Tests of your own code

```ruby run
require "newsman/sdk"

api = Newsman::Testing::MockAPI.new
api.reply([{ "list_id" => "12345", "list_name" => "Main", "list_type" => "newsletter" }])
client = api.client

lists = client.list.all
puts api.last_request.operation, lists.length # list.all, 1
```

## Command line tool

The `newsman` command has the same commands, options and exit codes as the tools of the other
NewsMAN SDKs, and the same profile file, so a login made with one works in the others:

```sh
newsman help
newsman login                      # checks a token and saves it as a profile on this computer
newsman lists
newsman list-methods subscriber    # the operations of a namespace
newsman describe subscriber.saveSubscribe
newsman api subscriber.getByEmail --list_id=12345 --email=john@example.org
newsman api subscriber.search --list_id=12345 --keywords= --status=subscribed --all --jsonl
newsman import 12345 subscribers.csv --wait
```

It reads the token from `NEWSMAN_API_TOKEN` or from a saved profile. `--read-only` refuses
every change, `--dry-run` shows the request and sends nothing, and an operation that sends
messages or deletes asks first (or needs `--yes`). The exit code says how a command ended:
0 done, 1 unexpected failure, 2 wrong command line, 3 token missing or refused, 4 NewsMAN
answered with an error, 5 rate limit, 6 NewsMAN not reachable, 7 refused.

## AI agents

`newsman mcp` is an MCP server: an AI application starts it and gets four tools (list the
operations, describe one, read, write), read-only unless you allow more.
`Newsman::Agent::Tools` gives the same four tools to an agent written in Ruby, and
`Newsman::MCP::Server` runs the server in a program of your own. [AGENTS.md](AGENTS.md) has
the notes for agents that write code with the SDK.

## Rails, Sidekiq, Sinatra, Solidus, Spree

Gems that connect the SDK to them (configuration, Action Mailer delivery, jobs, webhook
endpoints, the tracking script, store orders) are in
[newsman-bridges-ruby](https://github.com/Newsman/newsman-bridges-ruby).

## Documentation

- [The guide](docs/README.md): subscribers, messages, ecommerce, webhooks, OAuth, concurrency,
  data work, the command line tool, AI agents, testing.
- [The reference](docs/reference/README.md): one page per API namespace, every operation with
  its call, keywords, answer and errors.
- The YARD comments of the code, and the RBS signatures in `sig/`.
- [Notes for AI agents](AGENTS.md) that write code with the SDK.

## Versions

The gem follows [Semantic Versioning](https://semver.org). What counts as its public
interface: the classes, modules and methods that are not marked `@api private`; the commands,
options and exit codes of the `newsman` tool; the names and inputs of the MCP tools. The first
release is 1.0.0; the [changelog](CHANGELOG.md) says what each version changes.

The methods are generated from NewsMAN's API description. When NewsMAN adds an optional
parameter, a method gets a new optional keyword; when it adds an operation, a method appears.

Security: see [SECURITY.md](SECURITY.md).

## License

MIT
