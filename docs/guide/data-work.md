# Data work

Moving a lot of data between your systems and NewsMAN: a whole customer table in, a whole list
out, years of orders, the history of a list. This page is for the programs and the scheduled
jobs that do it.

The rule behind all of it: **never hold everything in memory, and never make one API call per
row.** The SDK reads your rows one at a time, sends them in large calls, and hands the answers
back one row at a time.

The examples use `client`, a `Newsman::Client`: see [Getting started](getting-started.md). The
list id is 12345.

## Large imports

`Newsman::SubscriberImporter` takes any number of rows and cuts them into calls that fit the
limits of NewsMAN. [Subscribers](subscribers.md) has the basics; here are the usual sources.

### From a CSV file

`Newsman::CSVText.each_record` reads a CSV file one record at a time, in pieces, never whole in
memory. The first record names the columns; every other record comes as a Hash keyed by those
names, the shape the importer wants. Without a block it returns an `Enumerator`, which the
importer reads as it goes:

```ruby
importer = Newsman::SubscriberImporter.new(client)
import_ids = File.open("subscribers.csv") do |file|
  importer.import(12345, Newsman::CSVText.each_record(file))
end
```

The column `email` is required. `firstname`, `lastname` and `ip` are the standard ones, and any
other column is saved as a property of the subscriber. A file that cannot be read stops the
import with the error of the file. `separator: ";"` reads a file whose fields are separated by
semicolons. The `csv` gem works too, when your application has it:
`CSV.foreach("subscribers.csv", headers: true).lazy.map(&:to_h)`.

The same, offline, with a mock in place of NewsMAN:

```ruby run
require "newsman/sdk"
require "stringio"

api = Newsman::Testing::MockAPI.new
api.reply(["imp-1"])
client = api.client

file = StringIO.new("email,firstname,city\njohn@example.org,John,Cluj\nana@example.org,Ana,Iasi\n")
importer = Newsman::SubscriberImporter.new(client)
p importer.import(12345, Newsman::CSVText.each_record(file)) # ["imp-1"]

puts api.last_request.params["json_lines"] # one JSON line per subscriber
```

### From a database

An ActiveRecord relation read with `find_each` comes 1000 rows at a time. Turn each row into a
Hash with `lazy.map`, and the table is never whole in memory:

```ruby
rows = Customer.where(newsletter: true).order(:id).find_each.lazy.map do |customer|
  { "email" => customer.email, "firstname" => customer.first_name, "city" => customer.city }
end

importer = Newsman::SubscriberImporter.new(client)
import_ids = importer.import(12345, rows, segments: [segment_id])
```

Anything with an `each` method works the same way: a Sequel dataset (`paged_each`), the rows of
`pg` or `mysql2` read in a stream, an `Enumerator` of your own.

### How much fits, and how fast

- One call carries at most 50000 rows and 15 MB by default; NewsMAN accepts up to 100000 rows
  and 20 MB (`Newsman::SubscriberImporter.new(client, lines_per_call: 100_000)`).
- NewsMAN accepts 30 import calls an hour for an account. So an hour moves 1.5 million rows at
  the default size, 3 million at the largest.
- Past the limit, the call fails with a `Newsman::RateLimitError`, and the import stops with a
  `Newsman::ImportInterruptedError` that says how far it got. To make the SDK wait instead,
  give the client a rate limiter that is allowed to wait that long:

  ```ruby
  limiter = Newsman::MemoryRateLimiter.new(max_wait: 3600) # may wait up to an hour before a call
  importer = Newsman::SubscriberImporter.new(client.with(rate_limiter: limiter))
  ```

- NewsMAN imports in the background: `import` returns when the data is handed over, not when
  it is imported. `wait_until_done` waits for the result.

### Picking up after a failure

When an import stops part-way, the error says how many rows, counted from the start, NewsMAN
already has. Skip that many, and send only the rest again:

```ruby
importer = Newsman::SubscriberImporter.new(client)
rows = [{ "email" => "john@example.org" }, { "email" => "ana@example.org" }]

begin
  import_ids = importer.import(12345, rows)
rescue Newsman::ImportInterruptedError => e
  import_ids = e.import_ids
  # Later, once the cause is gone:
  import_ids += importer.import(12345, rows.drop(e.subscribers_sent))
end
```

The rows must come in the same order both times. With a database, sort the query. With an
Enumerator, `lazy.drop(n)` skips the rows already sent.

### An import that starts later

`delay_seconds:` hands the data over now and lets NewsMAN start the work later, for example at
night:

```ruby
importer = Newsman::SubscriberImporter.new(client)
import_ids = importer.import(12345, [{ "email" => "john@example.org" }], delay_seconds: 6 * 3600)
```

## Exports and CSV downloads

For a full copy of a list, an export is faster and lighter than paging through it. A
`download.*` operation gives a link, and NewsMAN builds the CSV file when the link is opened.
The link works from the IP address that asked for it, for one hour.

Row by row, with nothing kept:

```ruby
link = client.download.subscribed(list_id: 12345)
domains = Hash.new(0)
Newsman::Download.read_csv_rows(link) do |row|
  domains[row["email"].split("@", 2).last] += 1
end
p domains
```

Into a file, for another program:

```ruby
link = client.download.unsubscribed_all(list_id: 12345)
size = Newsman::Download.save_csv_file(link, "unsubscribed.csv")
```

- Every value of a row is text, as it is in the file.
- NewsMAN needs time to build a large file. Both methods accept ten minutes of silence from it;
  `timeout:` changes that, in seconds:
  `Newsman::Download.save_csv_file(link, path, timeout: 1800)`.
- A download that breaks raises in the middle of the loop. `save_csv_file` leaves a file that
  was already at that path as it was.
- Open the link from the machine that made the API call. From another IP address it answers
  404, which comes as a `Newsman::InvalidResponseError`. When your API calls go through a
  proxy, send the download through the same one:
  `transport: Newsman::Download::NetHTTPTransport.new(proxy: "http://proxy.example.org:3128")`.
- Without a block, `read_csv_rows` returns an `Enumerator`: `read_csv_rows(link).first(100)`
  reads the start of the file and stops the download.

The download operations are listed in [Subscribers](subscribers.md#exports).

### Reports as CSV

Three operations can answer with CSV text directly, with no link: the statistics of automations,
the evolution of a list, and the newsletters of a list. The text is small enough to read at
once:

```ruby
csv_text = client.newsletter.all_csv(list_id: 12345)
Newsman::CSVText.parse(csv_text).each do |fields|
  p fields
end
```

The other two are `client.automation.stats_csv` and `client.list.subscribers_evolution_csv`.
`client.call_csv("newsletter.all", list_id: 12345)` does the same by the API's own name.

### Writing CSV

`Newsman::CSVText` also writes CSV, for the files you hand to other programs:

```ruby run
require "newsman/sdk"

text = Newsman::CSVText.generate([%w[email note], ["ana@example.org", 'says "hi", twice']])
print text
p Newsman::CSVText.parse(text) # [["email", "note"], ["ana@example.org", "says \"hi\", twice"]]
```

A field that holds the separator, a quote or a line break is put in double quotes. Rows end with
CR LF unless `line_end:` says otherwise; `generate_line` writes one row.

## Paging

Thirteen operations return one page at a time. `client.paginate` reads them all the same way:
it returns an `Enumerator` of the items, and fetches a page only when the loop reaches it.
`first`, `take_while`, `lazy` and `break` stop it early, and no more pages are asked for.

```ruby run
require "newsman/sdk"

api = Newsman::Testing::MockAPI.new
api.always do |request| # two pages of two rows, then an empty page
  page = request.params["start"].to_i
  page < 2 ? [{ "email" => "p#{page}a@example.org" }, { "email" => "p#{page}b@example.org" }] : []
end
client = api.client

first_three = client.paginate("subscriber.search", list_id: 12345, keywords: "", status: "subscribed",
                                                   page_size: 2).first(3)
p first_three.map { |row| row["email"] }
puts api.requests.length # 2: the second page was enough
```

- Give `page_size:` the largest value the operation takes when you read everything: fewer
  calls. `Newsman.paging_info(operation)` says what it is.

  ```ruby
  info = Newsman.paging_info("subscriber.search")
  puts info.default_size, info.max_size # 1000 1000
  p Newsman.paged_operations # the thirteen paged operations
  ```

- A page that fails after earlier ones were read raises at that point of the loop; the items
  before it were already handed over. A read is retried like any other read first.
- Each item is what NewsMAN sent for it: a Hash with String keys.
- `paginate` checks the operation and the page size at once, and raises
  `Newsman::InvalidArgumentError` before anything is sent.

### Histories

Four operations return a history, newest entry first, and page by time: what happened on a
list (`list.subscribersHistory`), to the recipients of a newsletter
(`newsletter.subscribersHistory`), and to transactional emails (`transactional.emailHistory`,
`transactional.accountHistory`). Their paging has corners (timestamps with decimals, entries
that share a moment), and `paginate` knows them: use it, and do not page by hand.

```ruby
actions = Hash.new(0)
client.paginate("list.subscribersHistory", list_id: 12345, page_size: 5000).each do |entry|
  actions[entry["action"]] += 1
end
p actions # {"subscribe" => 1840, "unsubscribe" => 95, "view" => 22010, ...}
```

- To read only what is new since the last run, stop the loop at the first entry you already
  have: the entries come newest first.

  ```ruby
  last_seen = 1_788_111_915.0 # the newest timestamp of the last run, kept by your job
  fresh = client.paginate("list.subscribersHistory", list_id: 12345)
                .take_while { |entry| entry["timestamp"].to_f > last_seen }
  ```

- NewsMAN keeps the history of a list only for a list that has it switched on, a setting
  NewsMAN sets on request. Without it the answer is empty: do not read an empty history as
  "nothing happened".

## Order history

When a shop is first connected, NewsMAN needs its past orders. `Newsman::OrderSync#save_orders`
takes any number of them, from anything with an `each` method, and sends 1000 in a call:

```ruby
refused = {}
orders = ShopOrder.includes(:lines).order(:id).find_each.lazy.filter_map do |shop_order|
  Newsman::Order.create(
    order_no: shop_order.id,
    email: shop_order.email,
    total: shop_order.total, # a BigDecimal column: the exact decimal of the database
    currency: "EUR",
    created_at: shop_order.created_at,
    products: shop_order.lines.map { |line| { id: line.sku, quantity: line.quantity, price: line.price } }
  )
rescue Newsman::InvalidArgumentError => e
  refused[shop_order.id] = e.message # no email, no products...: go on with the next order
  nil
end

sync = Newsman::OrderSync.new(client, orders_per_call: 5000) # the most NewsMAN takes
results = sync.save_orders(12345, orders) # raises when a call fails; earlier calls are queued
not_saved = results.count { |_order_no, result| !result["saved"] }
puts "#{results.size} orders sent, #{not_saved} not saved, #{refused.size} not sent"
```

- A price column read as a `BigDecimal` goes in as it is: it is sent with its own digits. A
  date column read as a `Time` or as text goes in `created_at` as it is. See
  [Ecommerce](ecommerce.md).
- `Newsman::Order.create` raises `Newsman::InvalidArgumentError` for an order it cannot send
  (no email, no products). In a long load, write the order number down and go on to the next
  order, as above.
- The calls that save orders do not count against the rate limit of the account.
- NewsMAN saves the orders in the background, and knows an order by its order number.

## A scheduled job

A job that runs every night from cron, complete: it reads the token from the environment, logs
what it does, and ends with an exit code the scheduler can read (0 when it worked).

```ruby
#!/usr/bin/env ruby
# newsman_nightly.rb: run from cron, for example "15 3 * * * ruby newsman_nightly.rb"
require "logger"
require "newsman/sdk"

# The customers who signed up since the last run, from your own database.
def new_customers
  [{ "email" => "john@example.org", "firstname" => "John", "city" => "Cluj" }]
end

logger = Logger.new($stderr)
begin
  client = Newsman::Client.new(
    ENV.fetch("NEWSMAN_API_TOKEN"),
    timeout: 120,
    rate_limiter: Newsman::MemoryRateLimiter.new(max_wait: 120),
    user_agent_suffix: "nightly-sync/1.0",
    logger: logger
  )
  importer = Newsman::SubscriberImporter.new(client)
  import_ids = importer.import(12345, new_customers)
  statuses = importer.wait_until_done(import_ids, timeout: 1800)
  raise "not every import finished: #{statuses}" unless Newsman::SubscriberImporter.all_finished?(statuses)

  logger.info("Imported: #{import_ids.join(", ")}")
rescue StandardError => e
  logger.error("The import failed: #{e.class}: #{e.message}")
  exit 1
end
```

- Give a job a longer timeout than a web page would get: nobody is waiting, and a large call
  takes time.
- `user_agent_suffix:` names the job in the calls NewsMAN receives, which helps when you ask
  NewsMAN's support about one.
- The logger gets one line per call: the operation, the HTTP status, the time it took; never
  the token, the parameters or the answer. Any object with `debug`, `info`, `warn` and `error`
  methods will do (`logger` is a gem of its own in recent Ruby versions: add it to the Gemfile).
- In a Rails application the same body fits in a rake task (`task newsman_nightly: :environment`)
  or in a job of Active Job or Sidekiq. Make the client once, in an initializer, and share it:
  see [Concurrency](concurrency.md).
- The same import from the command line, with nothing to write:
  `newsman import 12345 subscribers.csv --wait`. See [The command line tool](cli.md).

Next: [Where it runs](ruby.md)
