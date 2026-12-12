# Concurrency

A call of the SDK waits for its answer, and the thread that made it waits with it; other
threads run meanwhile. So the SDK has one client, and no separate "async" one.

## One client for the whole program

Make the client once, when the program starts, and share it. A `Newsman::Client` is safe for
use by many threads at once, and so are the helpers made from it (`TransactionalMailer`,
`SubscriberImporter`, `OrderSync`, `Newsman::MemoryRateLimiter`, `Newsman::Agent::Tools`,
`Newsman::OAuth::Client`). The one exception is `Newsman::TrackingScript`: it is made for one
page view.

```ruby
require "newsman/sdk"

client = Newsman::Client.new(ENV.fetch("NEWSMAN_API_TOKEN"))

list_ids = [12345, 12346]
threads = list_ids.map do |id|
  Thread.new { client.list.count(list_id: id) }
end
counts = threads.map(&:value) # value raises the error of a thread that failed
puts list_ids.zip(counts).to_h
```

- Each call opens its own connection, and closes it when the answer has been read. Threads do
  not wait for each other inside the client.
- Every call counts against the rate limits of the account, whichever thread makes it. Keep the
  number of threads that call NewsMAN small (a handful), or give the client a
  `Newsman::MemoryRateLimiter`, which counts the calls of all of them; see
  [Configuration](configuration.md).
- For many subscribers or many orders, do not start a thread per item: the
  `SubscriberImporter` and the `OrderSync` send them in large calls.
- The SDK starts no thread of its own.

## Web servers and background jobs

Puma runs the requests of each worker process in several threads; Sidekiq runs jobs in several
threads too. In both, one client per process is right. In a Rails application, make it in an
initializer:

```ruby
# config/initializers/newsman.rb
NEWSMAN = Newsman::Client.new(
  Rails.application.credentials.newsman_api_token,
  timeout: 10,
  user_agent_suffix: "my-shop/2.1",
  logger: Rails.logger
)
```

A background job gets the data, not the client: the client is made in the process that runs
the job, and the API key stays out of the queue.

```ruby
class SubscribeJob
  include Sidekiq::Job

  def perform(email, ip)
    NEWSMAN.subscriber.save_subscribe(list_id: 12345, email: email, ip: ip)
  rescue Newsman::RateLimitError
    self.class.perform_in(60, email, ip) # the limit clears within a minute
  end
end
```

Let other errors of the SDK raise: the job system then tries the job again later. A
`Newsman::InvalidArgumentError` or most `Newsman::APIError`s will fail the same way each time,
so rescue those you know will not get better and log them.

Puma and Unicorn start their workers by copying a process that is already running ("fork").
The client keeps no connection open between calls, so a client made before the copy works in
every worker. A `Newsman::MemoryRateLimiter` made before the copy is copied too, and each
worker counts its own calls from there: give each a share of the limits. See
[Where it runs](ruby.md).

## A time limit for a call

The timeout of the client is given to Net::HTTP for each step of a call (connecting, each read,
each write). A copy of the client with a short timeout and no retries is the way to bound a
call in a web request:

```ruby
quick = client.with(timeout: 3, max_retries: 0)

begin
  count = quick.list.count(list_id: 12345)
rescue Newsman::TransportError => e
  count = nil # NewsMAN did not answer in time: show the page without it
  Rails.logger.warn("NewsMAN: #{e.message}")
end
```

Do not wrap calls in Ruby's `Timeout.timeout`: it can stop a call at any point, also halfway
through writing the request, and leave the connection in an unknown state. If you do it
anyway, know that a write that reached NewsMAN before the stop may be done.

A long job made of many calls (an import, the pages of a `paginate` walk, a CSV download)
stops between two calls when you leave the loop: `break` out of the `each`, or raise.

## Stopping a program cleanly

Ctrl+C raises `Interrupt` in the main thread. It is not a `StandardError`, so the SDK lets it
through, and so does `rescue Newsman::Error`:

```ruby
require "newsman/sdk"

client = Newsman::Client.new(ENV.fetch("NEWSMAN_API_TOKEN"))
n = 0
begin
  client.paginate("subscriber.search", list_id: 12345, keywords: "", status: "subscribed").each do
    n += 1
  end
rescue Interrupt
  puts "stopped"
end
puts "#{n} subscribers"
```

A call that was under way when the program stopped may have reached NewsMAN.

## Fibers

The SDK has no async client. A program built on a fiber scheduler (the `async` gem, Falcon)
can use the same client: Net::HTTP waits for the network through Ruby's IO, which the
scheduler hands to other fibers meanwhile.

Next: [Data work](data-work.md)
