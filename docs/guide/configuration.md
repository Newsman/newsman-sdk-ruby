# Configuration

The settings of a client are keyword arguments of `Newsman::Client.new`, after the token. Only
the token is needed; every setting has a default.

```ruby
client = Newsman::Client.new(
  ENV.fetch("NEWSMAN_API_TOKEN"),
  timeout: 15,
  max_retries: 3,
  user_agent_suffix: "my-app/2.1"
)
```

`ENV.fetch("NEWSMAN_API_TOKEN")` reads the token from an environment variable: a named value
the operating system hands to the program when it starts.

The token can also be given in two parts:
`Newsman::Client.new(user_id: "...", api_key: "...", timeout: 15)`.

| Setting              | Default                       | What it does                                              |
| -------------------- | ----------------------------- | --------------------------------------------------------- |
| `endpoint:`          | `https://api.newsman.app/v2/` | The API base URL (below).                                 |
| `timeout:`           | 30                            | Seconds for connecting, and for each read and write.      |
| `max_retries:`       | 2                             | How many times a failed call is tried again. 0: never.    |
| `retry_delay:`       | 0.5                           | Seconds before the first retry; it doubles after each.    |
| `wait_on_rate_limit:` | `false`                      | On the account-wide rate limit, wait and try once more.   |
| `rate_limiter:`      | `nil`                         | Stay under the rate limits on your side (below).          |
| `text_protection:`   | `true`                        | Keep text values that look like JSON as text (below).     |
| `user_agent_suffix:` | `nil`                         | Adds the name of your application to the User-Agent.      |
| `transport:`         | `Newsman::NetHTTPTransport`   | What sends the requests (below).                          |
| `logger:`            | `nil`                         | A logger that gets a line about every call (below).       |
| `sleep:`             | `Kernel.sleep`                | The wait between retries; for tests.                      |
| `random:`            | `Kernel.rand`                 | The spread of the retries; for tests.                     |

Times are seconds, as any `Numeric`: `30`, `0.5`, `2.5`.

`Newsman::Client.new` checks the settings and raises a `Newsman::InvalidArgumentError` for a
value it cannot use (a timeout of zero, a negative number of retries, an endpoint that is not
https). A setting it does not know is Ruby's own `ArgumentError` ("unknown keyword"). The
defaults are constants: `Newsman::Client::DEFAULT_ENDPOINT`, `DEFAULT_TIMEOUT`,
`DEFAULT_MAX_RETRIES`, `DEFAULT_RETRY_DELAY`.

A client has no setters: its settings stay as they were made. `client.endpoint`,
`client.timeout`, `client.max_retries`, `client.user_id` and `client.user_agent` say what it
uses; the API key is not shown anywhere.

## Settings for some calls

`client.with(...)` gives a copy of the client with other settings. The copy is cheap: it
shares the transport, the rate limiter and the logger of the client it was made from, unless
the settings replace them. The client itself is not changed.

```ruby
quick = client.with(timeout: 5, max_retries: 0)
lists = quick.list.all # a part of the program that must not wait long
```

The generated methods take the parameters of the API only; settings go through `with`.

## Timeout

The timeout is given to Net::HTTP for each step of one call: connecting (TLS included), each
write and each read. It is 30 seconds unless you say otherwise. A call that is tried again gets
the full time again. An answer that keeps arriving, slowly, can take longer than the timeout
in all; for a hard limit on the whole call, see [Concurrency](concurrency.md).

A call that runs out of time raises a `Newsman::TransportError` whose `timed_out?` is true and
whose `reason_code` is `"TIMEOUT"`.

## Retries

A call is tried again only when doing so cannot repeat an action:

- an operation that **reads** (one NewsMAN documents as GET) is retried after a network
  failure, a timeout, the internal error of NewsMAN (code 500) or an HTTP answer of 500 and
  above that is not a NewsMAN error;
- an operation that **writes** is retried only when the connection could not be made at all
  (the host was not found or refused the connection), so NewsMAN cannot have received it.

Any other error NewsMAN answers with (a wrong parameter, a missing subscriber) is never retried.

The same rule is public, for a job queue that retries jobs itself:
`Newsman.retryable?(error, repeatable: true)` when doing the job twice does no more than once (a
subscribe, an import, an order sync), `repeatable: false` for a send. It is false for a rate
limit: wait before trying again.

The wait before the first retry is the retry delay; it doubles with each retry, and up to a
quarter is added by chance, so that many clients do not all come back in the same instant.

## Rate limits

NewsMAN allows 1000 calls a minute per account, and less for a few operations (`import.*`: 30
an hour together; `segment.all`: 20 a minute; `subscriber.initSubscribe`: 100 an hour;
`remarketing.saveOrders` and `remarketing.saveOrdersFromXML`: 30 a minute together). Past a
limit the call raises a `Newsman::RateLimitError`. Such a call is not retried.

With `wait_on_rate_limit: true` the client waits 61 seconds when the account-wide limit is hit
(NewsMAN refuses the account for 60), then tries once more. It is meant for scripts and
background jobs, not for code that answers a web request. The limit of one operation is never
waited for.

For a long-running job, let the SDK pace the calls so the limit is never reached:

```ruby
limiter = Newsman::MemoryRateLimiter.new(share: 1, max_wait: 120)
client = Newsman::Client.new(ENV.fetch("NEWSMAN_API_TOKEN"), rate_limiter: limiter)
```

The limiter knows the limits above and waits before a call that would pass one of them. It can
be shared by several clients and by all the threads of a process. Its two settings:

- `share:` the part of every limit this process may use, above 0 and up to 1 (default 1). The
  limiter counts the calls of the current process only. When several processes share the
  account (several servers, the workers of Puma or Sidekiq), give each a share:
  `Newsman::MemoryRateLimiter.new(share: 0.25)` uses a quarter of every limit.
- `max_wait:` the longest it waits before one call, in seconds (default 120). When the wait
  would be longer, the call raises a `Newsman::RateLimitError` whose `client_side?` is true,
  and nothing is sent. The hourly limit of `import.*` can ask for such a wait.

For a limit shared through Redis or a database, write a limiter of your own: any object with an
`acquire(operation)` method. The client calls it before every HTTP call, retries included. It
returns when the call may go, and may wait first; to refuse the call, it raises.

```ruby
# Keeps its counts in a store all the processes see.
class SharedLimiter
  def initialize(store)
    @store = store # your own: a list of moments per key, changed under a lock
    @window = Newsman::SlidingWindow.new(share: 1, max_wait: 120)
  end

  def acquire(operation)
    limit = Newsman.operation_rate_limit(operation) or return # bucket, calls, seconds

    wait = @store.locked(limit.bucket) do |calls|
      # Returns the moments to keep and the wait; raises Newsman::RateLimitError past max_wait.
      @window.reserve(calls, limit, operation, Time.now.to_f)
    end
    sleep(wait) if wait.positive?
  end
end
```

`Newsman.operation_rate_limit(operation)` gives the limit a call counts against
(`Newsman::RateLimit`: `bucket`, `calls`, `seconds`). Operations that share a limit have the
same `bucket`. It gives `nil` for the few operations that count against none.
`Newsman::SlidingWindow` is the arithmetic of the built-in limiter (`allowed`, `reserve`), for
a limiter that keeps its counts somewhere else. A limiter that works out the wait itself (a
script in Redis, for instance) refuses a call with
`raise Newsman::RateLimitError.client_side(operation, limit, allowed, wait)`: the same error,
and message, as the built-in limiter.

## Logging

The SDK logs nothing until you give it a logger: Ruby's `Logger`, `Rails.logger`, or any object
with `debug`, `info`, `warn` and `error` methods that take a message.

```ruby
require "logger" # on Ruby 4.0, add gem "logger" to the Gemfile

client = Newsman::Client.new(ENV.fetch("NEWSMAN_API_TOKEN"), logger: Logger.new($stderr, level: :debug))
```

| Level   | When                                                           |
| ------- | -------------------------------------------------------------- |
| `debug` | A call succeeded.                                              |
| `info`  | A call is about to be tried again.                             |
| `warn`  | NewsMAN answered with an error.                                |
| `error` | No answer arrived, or the answer is not one the API documents. |

Each line names the operation, the HTTP method and status, and the time the call took, for
example `NewsMAN API call list.all succeeded (GET, HTTP 200, 84 ms)`. A failure adds the error
code of NewsMAN and its message.

The token, the parameters and the answers are never logged. One thing to know: the error
message of NewsMAN is logged, and NewsMAN may quote in it a value you sent (an email address it
refused). A logger that raises does not break the call.

## Net::HTTP settings

The client sends its calls with `Newsman::NetHTTPTransport`, built on Ruby's Net::HTTP. A proxy
is taken from the environment (`https_proxy`, `no_proxy`). To change something of Net::HTTP
(a proxy in code, other certificates, debugging), give the transport a block that gets each
`Net::HTTP` before it connects:

```ruby
transport = Newsman::NetHTTPTransport.new(
  configure: lambda do |http|
    http.proxy_address = "proxy.example.org"
    http.proxy_port = 3128
    http.ca_file = "/etc/ssl/company-ca.pem"
  end
)
client = Newsman::Client.new(ENV.fetch("NEWSMAN_API_TOKEN"), transport: transport)
```

The transport never follows a redirect, because a followed redirect could hand the API key to
another host. More about the network: [Where it runs](ruby.md).

## Your own transport

To send the calls another way (with your own measuring, through another HTTP library) give the
client any object with a `call(request, timeout)` method.

```ruby
# Prints the time of every call made through the transport it wraps.
class Measured
  def initialize(inner = Newsman::NetHTTPTransport.new)
    @inner = inner
  end

  def call(request, timeout)
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    response = @inner.call(request, timeout)
    took = ((Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000).round
    puts "#{request.inspect} #{response.status} #{took} ms" # inspect hides the token and the query
    response
  end
end

client = Newsman::Client.new(ENV.fetch("NEWSMAN_API_TOKEN"), transport: Measured.new)
```

- `request` is a `Newsman::HTTPRequest`: `http_method` (`"GET"` or `"POST"`), `url`, `headers`
  (a Hash) and `body` (`nil` for a GET). `timeout` is the timeout of the client, in seconds.
- Return a `Newsman::HTTPResponse` (`status:`, `headers:` with lower-case names, `body:`)
  whatever its status; the SDK reads the errors of NewsMAN from it.
- Do not follow redirects. NewsMAN never redirects, and a followed redirect could hand the
  token to another host.
- The token is in the `Authorization` header. Do not log `request.headers`.
- When the call cannot be made, raise a `Newsman::TransportError`. Pass
  `connection_failed: true` only when nothing was sent, and `timed_out: true` (with
  `reason_code: "TIMEOUT"`) when the time ran out: the retries depend on them.

For tests there is a ready-made transport: [Testing your code](testing.md).

## Endpoint

`endpoint:` sets the base URL of the API. Leave it alone unless NewsMAN gave you another one,
for example the API endpoint an OAuth exchange returns; see [OAuth](oauth.md).

It must be an https URL. Plain http is accepted only for the computer itself (`localhost`,
`127.0.0.1`, `::1`), because the token would travel unencrypted.

## Several accounts

A client is made for one account and cannot change it. For several NewsMAN accounts (a shop
platform that runs several stores, each with its own account) make one client per account and
keep them, for example in a Hash keyed by the store.

## Text protection

NewsMAN reads a text parameter as JSON when it can: the text `1e3` would be saved as `1000`, and
the text `null` as nothing. So that what you send is what is saved, the SDK sends such values in
a form that survives that step, for the parameters the API types as text only. You do not need
to do anything, and you must not add your own escaping. Switch it off with
`text_protection: false` only if you rely on the API's own behaviour.

## Dates

Where the API wants a date and a time as text, you may pass a `Time`: it is written as
`YYYY-MM-DD HH:MM:SS`, from its own wall clock, with no change of time zone. A `Date` is
written as `YYYY-MM-DD`.

```ruby
since = Time.new(2026, 12, 1)
sent = client.newsletter.all(list_id: 12345, start_date: since) # sent as "2026-12-01 00:00:00"
```

Next: [Errors](errors.md)
