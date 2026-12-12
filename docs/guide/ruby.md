# Where it runs

Which versions of Ruby the SDK runs on, how its API reads, how it reaches the network, and what
to know when a program runs as several processes.

## Ruby versions

- **Ruby 3.3 or newer.** The tests of the SDK run on Ruby 3.3, 3.4 and 4.0.
- **No runtime dependencies.** The gem uses only Ruby's standard library (`net/http`, `json`,
  `uri`, `openssl`, `securerandom`), so it cannot clash with the versions of other gems in your
  project. It does not need `csv`, `base64`, `bigdecimal` or `logger`, which left the default
  gems in newer Rubies.
- **RBS signatures.** The gem carries type signatures for its public API in `sig/`, for type
  checkers and editors that read RBS (Steep, Ruby LSP). A project that uses none loses nothing.

The client names itself in the `User-Agent` header of its calls:
`newsman-sdk-ruby/<version> ruby/<Ruby version>`, followed by your `user_agent_suffix` when you
set one. `Newsman::VERSION` holds the version of the SDK.

## The parts of the gem

`require "newsman/sdk"` loads all of them except the command line tool, which is
`require "newsman/cli"`.

| Name                                                  | What it is                                                         |
| ----------------------------------------------------- | ------------------------------------------------------------------ |
| `Newsman::Client`                                     | The client: one method per namespace, one method per operation     |
| `Newsman::APIError`, `Newsman::Error`, ...            | The errors; see [Errors](errors.md)                                |
| `Newsman::SubscriberImporter`, `Newsman::OrderSync`   | Imports and order history in large calls                           |
| `Newsman::Download`, `Newsman::CSVText`               | CSV downloads and CSV text; see [Data work](data-work.md)          |
| `Newsman::TransactionalMailer`, `Newsman::Email`      | Transactional email; see [Messages](messages.md)                   |
| `Newsman::Order`, `Newsman::TrackingScript`           | Orders and the remarketing script; see [Ecommerce](ecommerce.md)   |
| `Newsman::Webhook`                                    | The events NewsMAN posts to a webhook; a Rack app                  |
| `Newsman::OAuth`                                      | The OAuth flow; see [OAuth](oauth.md)                              |
| `Newsman::Testing`                                    | `MockAPI`; see [Testing your code](testing.md)                     |
| `Newsman::Reference`                                  | `describe`: the texts of the whole API                             |
| `Newsman::Agent`, `Newsman::MCP`                      | The four tools for an AI agent and the MCP server; see [AI agents](ai-agents.md) |
| `Newsman::CLI`                                        | The `newsman` command; see [The command line tool](cli.md)         |

What the YARD comments mark `@api private` (`Newsman::Paging`, `Newsman::Encoding`,
`Newsman::REGISTRY`, `Client#pause`) is not part of the API: it can change in any version.

## How the API reads

- **Keyword arguments named as the API.** `client.subscriber.save_subscribe(list_id: 12345,
  email: "...", ip: "...")`. The namespaces and the methods are the API names in snake_case;
  the parameters keep the API's own names, which are snake_case already.
- **Required parameters are required keywords.** Leaving one out is Ruby's `ArgumentError`
  ("missing keyword"); `nil` for one is a `Newsman::InvalidArgumentError`.
- **`Newsman::NOT_GIVEN` and `nil`.** An optional keyword defaults to `Newsman::NOT_GIVEN`: the
  parameter is not sent. `nil` is sent as null. Pass `Newsman::NOT_GIVEN` yourself to leave a
  parameter out from code that always passes the keyword:

  ```ruby
  def update(client, id, firstname = nil)
    client.subscriber.update(subscriber_id: id, firstname: firstname || Newsman::NOT_GIVEN)
  end
  ```

- **Answers are plain Ruby values**, from `JSON.parse`: `Hash` with String keys, `Array`,
  `String`, `Integer`, `Float`, `true`, `false`, `nil`. There are no answer classes, because
  NewsMAN sends the same field as `123` in one answer and `"123"` in another. A Hash or an
  Array you get is yours to change.
- **Errors are exceptions.** Every failure raises a class that includes `Newsman::Error`:
  `rescue Newsman::Error` catches all of them, a subclass rescues one kind
  (`Newsman::RateLimitError`). See [Errors](errors.md).
- **Paging is an `Enumerator`.** `client.paginate(...)` returns one; read it with `each`,
  `first(n)`, `lazy`, `each_slice`. Nothing is sent until it is read.

  ```ruby
  ours = client.paginate("subscriber.search", list_id: 12345, keywords: "", status: "subscribed")
                .lazy
                .select { |row| row["email"].end_with?("@example.org") }
                .first(100)
  ```

- **Readers of rows take a block or give an Enumerator.** `Newsman::Download.read_csv_rows` and
  `Newsman::CSVText.each_record` call the block for each row, or return an Enumerator without
  one. `SubscriberImporter#import` and `OrderSync#save_orders` take anything with `each`: an
  Array, an Enumerator, an Active Record `find_each`.
- **Times are seconds**, as any `Numeric`: `timeout: 10`, `retry_delay: 0.5`.
- **Dates.** A `Time` parameter is sent as `YYYY-MM-DD HH:MM:SS` from its own wall clock, a
  `Date` as `YYYY-MM-DD`. A Symbol value is sent as its text.
- **Hash keys.** Parameters given as a Hash may have String or Symbol keys.

## How the client reaches the network

The client uses Ruby's Net::HTTP, through `Newsman::NetHTTPTransport`. What it does:

- **It checks the certificate of the server, always**, against the certificate store of the
  system, as Net::HTTP does.
- **It never follows a redirect.** NewsMAN does not redirect, and a followed redirect could
  carry the token to another host.
- **It opens a connection for each call** and closes it when the answer has been read, so no
  connection is shared between threads or processes.
- **The timeout is set for each step**: connecting, each write and each read.
- **It takes a proxy from the environment** (below).
- **It does not let Net::HTTP repeat a request.** The client alone decides what is tried again.

To change any of this, give the transport a block that sets up each `Net::HTTP`:

```ruby
# A company network that re-signs TLS traffic with a certificate authority of its own:
transport = Newsman::NetHTTPTransport.new(configure: ->(http) { http.ca_file = "/etc/ssl/company-ca.pem" })
client = Newsman::Client.new(ENV.fetch("NEWSMAN_API_TOKEN"), transport: transport)
```

## Proxies

A proxy is a server your calls are sent through, usual on company networks.

- **From the environment.** The client reads `https_proxy` (`http_proxy` for an http
  endpoint), `all_proxy` and `no_proxy`, as most command line programs do. Nothing to write in
  code. The computer itself (`127.0.0.1`, `::1`) is never reached through a proxy.
- **In code**, when the environment must not decide: set `proxy_address` and `proxy_port` in
  the `configure:` block of the transport (see [Configuration](configuration.md)).
- The CSV downloads and the OAuth client make calls of their own. Each takes a `transport:`
  setting: `Newsman::Download::NetHTTPTransport.new(proxy: "http://proxy.example.org:3128")`
  (`proxy: false` for none) and `Newsman::OAuth::Client.new(..., transport: ...)`. A
  `download.*` link works only from the IP address that asked for it, so download through the
  proxy the API calls went through.

## Processes

A process is one running copy of your program, with its own memory. Puma in cluster mode,
Unicorn and Sidekiq with several processes run several.

- **Make the client in the process that uses it.** Do not put it in the arguments of a job:
  pass the data, and make the client where the work runs. This also keeps the API key out of
  queues and logs.
- **Forking is safe.** Servers that copy a running process into their workers ("fork": Puma
  with `preload_app!`, Unicorn) may copy a client made before the copy. The client keeps no
  connection open between calls, so each worker opens its own.
- **`Newsman::MemoryRateLimiter` counts the calls of its own process only.** Give each process
  a share of the limits (`share:` below 1), or write a limiter over a shared store. See
  [Configuration](configuration.md).
- **A `download.*` link works only from the IP address that asked for it.** Open it from the
  same machine that made the API call.

## Short-lived hosts

On a host that starts your code for each event (AWS Lambda, a cloud function), make the client
outside the function that handles the event. The host keeps the process for a while, and the
next event finds the client ready:

```ruby
require "newsman/sdk"

NEWSMAN = Newsman::Client.new(ENV.fetch("NEWSMAN_API_TOKEN"), timeout: 10)

def handler(event:, context:)
  NEWSMAN.list.count(list_id: event["list_id"])
end
```

Give such code a timeout shorter than the time the host allows it, so that a slow call ends as
a `Newsman::TransportError` you can handle, not as a function the host stopped.

Back to the [documentation index](../README.md).
