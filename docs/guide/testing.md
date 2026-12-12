# Testing your code

Code that calls NewsMAN should be tested without the network. `Newsman::Testing::MockAPI` is a
stand-in for the API: it answers from a queue and records what was sent. Nothing leaves the
computer. It comes with the gem; no other gem is needed.

With Minitest:

```ruby
require "minitest/autorun"
require "newsman/sdk"

# Your code. It takes the client, so a test can give it another one.
class SignUp
  def initialize(client)
    @client = client
  end

  def call(email)
    @client.subscriber.save_subscribe(list_id: 12345, email: email, ip: "0.0.0.0")
  end
end

class SignUpTest < Minitest::Test
  def test_subscribes_the_address
    api = Newsman::Testing::MockAPI.new
    client = api.client # a real client that talks to the mock, never to the network

    api.reply("98765") # what the next call returns

    assert_equal "98765", SignUp.new(client).call("john@example.org")
    sent = api.last_request
    assert_equal "POST", sent.http_method
    assert_equal "subscriber.saveSubscribe", sent.operation
    assert_equal "john@example.org", sent.params["email"]
    assert_equal 0, api.queued # every prepared answer was used
  end
end
```

The same with RSpec:

```ruby
require "newsman/sdk"

RSpec.describe SignUp do
  let(:api) { Newsman::Testing::MockAPI.new }

  it "subscribes the address" do
    api.reply("98765")

    expect(SignUp.new(api.client).call("john@example.org")).to eq("98765")
    expect(api.last_request.operation).to eq("subscriber.saveSubscribe")
    expect(api.last_request.params).to include("list_id" => 12345, "email" => "john@example.org")
    expect(api.queued).to eq(0)
  end
end
```

`api.client` gives a real `Newsman::Client` with the test token `"1-testkey"`
(`Newsman::Testing::MockAPI::DEFAULT_TOKEN`). Only its transport is replaced, so everything else
of the SDK runs as in production: the parameters are checked and encoded, the answers decoded,
the errors built, the calls retried. It takes the same settings as `Newsman::Client.new`:
`api.client(max_retries: 0)`.

## Preparing answers

| Method                                     | The next call...                                              |
| ------------------------------------------ | ------------------------------------------------------------- |
| `reply(result)`                            | returns `result`, written as JSON                             |
| `reply_error(code, message)`               | raises the `Newsman::APIError` NewsMAN's error code maps to   |
| `reply_error(code, message, status: 500)`  | the same, with another HTTP status than 400                   |
| `fail`                                     | raises a `Newsman::TransportError` (no answer arrived)        |
| `fail(message, connection_failed: true)`   | the same, for a connection that was never made; also `timed_out:` and `reason_code:` |
| `reply_csv(text)`                          | returns this CSV text (for the `..._csv` methods and `call_csv`) |
| `reply_raw(status, body, headers)`         | gets this exact HTTP response                                 |
| `reply_with { \|request\| ... }`           | gets what the block works out from the request                |

`always { |request| ... }` is not queued: its block answers every call that finds the queue
empty.

Each method returns the mock itself, so they can be chained: `api.reply([]).reply(3)`.

- Answers are handed out in the order they were queued, one per HTTP call. A paged read takes
  one per page, and a call that is retried takes one per try.
- An answer nobody asked for stays in the queue and goes to the NEXT call. `api.queued` says
  how many are left: check it is 0 when a step is done.
- A call that finds the queue empty, with no `always` block set, raises
  `Newsman::Testing::UnexpectedRequestError` with the message "MockAPI has no queued response
  left for the request to ...", which names the request. It is not a `StandardError`, so
  neither the client nor a `rescue => e` of the code under test hides it: the test fails, and it
  cannot reach the network by accident.

`always` suits code that makes many calls in an order the test does not care about:

```ruby run
require "newsman/sdk"

api = Newsman::Testing::MockAPI.new
api.always do |request|
  request.operation == "list.count" ? 42 : []
end
client = api.client

puts client.list.count(list_id: 12345) # 42
puts client.list.all.inspect           # []
```

A block of `reply_with` or `always` may also return a `Newsman::HTTPResponse`, to answer with
it as it is, or raise a `Newsman::TransportError`, for the call to fail with it. The block may
be any object with a `call(request)` method, given as the argument: `api.always(handler)`.

## What was sent

`api.requests` holds every request, oldest first; `api.last_request` is the last one (`nil` when
nothing was sent). A `Newsman::Testing::RecordedRequest` cannot be changed and has:

| Method        | What it holds                                                      |
| ------------- | ------------------------------------------------------------------ |
| `http_method` | `"GET"` or `"POST"`                                                |
| `url`         | the whole URL, with the query string of a GET                      |
| `operation`   | the operation id worked out from the URL, for example `"list.all"` |
| `headers`     | the headers, by lower-case name                                    |
| `body`        | the JSON text of a POST; `nil` for a GET                           |
| `params`      | the parameters as the server would read them                       |
| `timeout`     | the seconds the call was allowed to take                           |

Three things to know about `params`:

- For a POST it is the decoded JSON body. For a GET it is the query string, where every value
  is text: `"12345"`, not `12345`, and `"null"` for a null.
- Parameters NewsMAN requires but accepts empty are there as `nil` even when your code left
  them out (`firstname`, `lastname` and `props` of `subscriber.saveSubscribe`).
- A text that looks like a number, `true`, `false` or `null` shows inside double quotes: the
  first name `1e3` is recorded as `"\"1e3\""`, with the quotes in the text. That is the text
  protection of the SDK at work; see [Configuration](configuration.md).

```ruby run
require "newsman/sdk"

api = Newsman::Testing::MockAPI.new
client = api.client

api.reply(3)
client.list.count(list_id: 12345)
sent = api.last_request
puts sent.http_method              # GET
puts sent.url                      # https://api.newsman.app/v2/list/count?list_id=12345
puts sent.params.inspect           # {"list_id" => "12345"}
puts sent.headers["authorization"] # Bearer 1-testkey: the test token

api.reply("98765")
client.subscriber.save_subscribe(list_id: 12345, email: "john@example.org", ip: "0.0.0.0", firstname: "1e3")
puts api.last_request.params.inspect
# {"list_id" => 12345, "email" => "john@example.org", "firstname" => "\"1e3\"", "lastname" => nil, ...}
```

## Failures

```ruby run
require "newsman/sdk"

api = Newsman::Testing::MockAPI.new
client = api.client(max_retries: 0)

api.reply_error(15, "Too many requests")
begin
  client.list.all
rescue Newsman::RateLimitError => e
  puts e.code # 15
end

api.fail
begin
  client.list.all
rescue Newsman::TransportError => e
  puts e.message # The request to api.newsman.app failed: connection reset.
end
```

`reply_error` answers the way NewsMAN does: HTTP 400 with the code and the message. The SDK
then raises the same error as in production (see [Errors](errors.md)). With Minitest,
`assert_raises(Newsman::RateLimitError) { ... }`; with RSpec,
`expect { ... }.to raise_error(Newsman::RateLimitError)`.

The kind of network failure decides whether a write is tried again:

- `fail`: the connection broke after the request left. A read is retried, a write is not.
- `fail("No route.", connection_failed: true)`: the connection was never made, nothing was sent.
  Reads and writes are both retried.
- `fail("Too slow.", timed_out: true)`: the call ran out of time (its `reason_code` is
  `"TIMEOUT"`). A read is retried, a write is not.

By default a read that got no answer or the internal error of NewsMAN (code 500) is retried
twice, and each retry takes one more queued answer. An error NewsMAN answers with - a rate limit
included - is not retried. In tests either queue the answers of the retries too, or switch
retries off with `api.client(max_retries: 0)`.

```ruby run
require "newsman/sdk"

api = Newsman::Testing::MockAPI.new
client = api.client

api.fail.fail.reply([{ "list_id" => "12345", "list_name" => "Main", "list_type" => "newsletter" }])

lists = client.list.all # two failures, then the answer
puts lists.length, api.requests.length # 1, 3
```

The client of `api.client` does not wait between retries, so such a test is fast.

## Paged reads

`client.paginate` makes one call per page: queue one answer per page. The walk ends at the
first page shorter than the page size.

```ruby run
require "newsman/sdk"

api = Newsman::Testing::MockAPI.new
client = api.client

api.reply([{ "email" => "a@example.org" }, { "email" => "b@example.org" }]) # a full page
api.reply([{ "email" => "c@example.org" }])                                 # a shorter one: the last

emails = client.paginate(
  "subscriber.search", { "list_id" => 12345, "keywords" => "", "status" => "subscribed" }, page_size: 2
).map { |row| row["email"] }
puts emails.inspect, api.requests.length # ["a@example.org", "b@example.org", "c@example.org"], 2
```

## A client you make yourself

When your code makes its own client, give it the mock as its transport:

```ruby
api = Newsman::Testing::MockAPI.new
client = Newsman::Client.new(Newsman::Testing::MockAPI::DEFAULT_TOKEN, transport: api, max_retries: 0)
```

Such a client waits between retries as in production (half a second, then a second). Switch the
retries off as above, set `retry_delay: 0`, or give it `sleep: ->(_seconds) {}`.

A client takes its transport when it is made, so pass the mock in, as above. Code that makes
its client deep inside, where a test cannot reach, is easier to test once it takes the client
as an argument. In Rails, keep one client in an initializer and let the tests replace it.

## The other helpers

What to queue for them:

- `Newsman::SubscriberImporter#import` takes one answer per call, the import id as text
  (`api.reply("imp-1")`); `wait_until_done` one answer per status call
  (`api.reply({ "status" => "finished" })`).
- `Newsman::OrderSync#save_order` takes the purchase id as text; `save_orders` takes a Hash,
  order number to `{ "saved" => true, "errors" => [] }`.
- `Newsman::TransactionalMailer#send_email` takes a list with one
  `{ "email", "send_id", "status" }` for every recipient.
- `newsman describe <operation>` shows the answer of any operation.

```ruby run
require "newsman/sdk"

api = Newsman::Testing::MockAPI.new
client = api.client

importer = Newsman::SubscriberImporter.new(client)
api.reply("imp-1").reply({ "status" => "finished" })
ids = importer.import(12345, [{ "email" => "john@example.org", "firstname" => "John" }])
puts importer.wait_until_done(ids).inspect # {"imp-1" => {"status" => "finished"}}

mailer = Newsman::TransactionalMailer.new(client, list_id: 12345)
api.reply([{ "email" => "john@example.org", "send_id" => "abc-1", "status" => "queued" }])
results = mailer.send_email(
  from: { email: "shop@example.org", name: "My Shop" },
  to: "john@example.org",
  subject: "Your order",
  html: "<p>Thank you for your order.</p>"
)
puts results.first["send_id"] # abc-1
raise "an answer was not used" unless api.queued.zero?
```

`Newsman::Download.read_csv_rows` and `save_csv_file` do not go through the client: give them
`transport:`, an object of your own with an `open(url, timeout)` method that returns a stream
with `status`, `read` (the next piece of the file, `""` at the end) and `close`:

```ruby run
require "newsman/sdk"

download = Object.new
def download.open(_url, _timeout)
  pieces = ["email,firstname\n", "john@example.org,John\n"]
  stream = Object.new
  stream.define_singleton_method(:status) { 200 }
  stream.define_singleton_method(:read) { pieces.shift || "" }
  stream.define_singleton_method(:close) { nil }
  stream
end

Newsman::Download.read_csv_rows("https://example.org/export.csv", transport: download) do |row|
  puts row["email"] # john@example.org
end
```

## A dry run on the command line

The command line tool can show a request without sending it:

```sh
newsman api subscriber.getByEmail --list_id=12345 --email=john@example.org --dry-run
```

It prints the request the SDK would send (HTTP method, URL, body) and sends nothing. It is a
quick way to see what a call looks like. In Ruby, `client.build_request(operation, params)`
gives the same `Newsman::HTTPRequest` without sending it. See
[The command line tool](cli.md).

Next: [Concurrency](concurrency.md)
