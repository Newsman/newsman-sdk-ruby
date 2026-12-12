# Subscribers

The examples on this page use `client`, a `Newsman::Client`, and the list id 12345: see
[Getting started](getting-started.md).

## Subscribe

```ruby
id = client.subscriber.save_subscribe(
  list_id: 12345,
  email: "john@example.org",
  firstname: "John",
  lastname: "Doe",
  ip: "203.0.113.7", # the address the person subscribed from
  props: { "city" => "Cluj", "tag_vip" => "1" }
)
puts "subscriber #{id}"
```

- The call subscribes the person directly. For a subscription that waits for a click in a
  confirmation email, see the next section.
- An address that is already on the list is updated: the names and props given replace the
  stored ones, and an address that had unsubscribed is subscribed again. So call it only when
  the person asked for it.
- `firstname:`, `lastname:` and `props:` may be left out. NewsMAN wants them present, so the
  SDK sends null for the ones you leave out.
- `props:` are the custom properties of the subscriber; a key that starts with `tag_` sets a
  tag.
- `ip:` is the address the person subscribed from. In a web application it is the address the
  request of the visitor came from (`request.remote_ip` in Rails). NewsMAN refuses an empty
  value, `127.0.0.1` and text that is not an IP address (error code 122). When the address is
  not known, send `"0.0.0.0"`.
- Addresses at `example.com` are refused (error code 123). For your own tests use a domain you
  own.
- The answer is the id of the subscriber.

### With a confirmation email (double opt-in)

```ruby
client.subscriber.init_subscribe(
  list_id: 12345,
  email: "john@example.org",
  firstname: "John",
  lastname: "Doe",
  ip: "203.0.113.7",
  options: { "segments" => [segment_id] } # may be left out
)
```

NewsMAN sends the confirmation email; the person is subscribed only after the click. `options:`
may hold `form_id` (the NewsMAN form whose confirmation email and settings are used),
`template_id`, `segments` and `check_already_subscribed`. Leave `form_id` out when you have
none: an unknown form id makes the call fail. At most 100 calls an hour.

## Unsubscribe

```ruby
client.subscriber.save_unsubscribe(
  list_id: 12345,
  email: "john@example.org",
  ip: "203.0.113.7" # "0.0.0.0" when the address of the person is not known
)
```

An address that is not on the list is an error (code 121).
`client.subscriber.save_unsubscribe_by_id` does the same from a subscriber id, and
`client.subscriber.init_unsubscribe` sends the person an email with a link that confirms the
unsubscribe.

## Look up

```ruby
def look_up(client, email)
  client.subscriber.get_by_email(list_id: 12345, email: email)
rescue Newsman::APIError => e
  raise unless e.code == 121

  nil # there is no such subscriber on the list
end

subscriber = look_up(client, "john@example.org")
puts subscriber["status"], subscriber["props"]["city"] if subscriber
```

The answer is the Hash NewsMAN returns, with String keys: `subscriber_id`, `list_id`, `email`,
`status`, `subscribe_date`, `firstname`, `lastname`, `ip`, `tags` and `props`. Every value in
`props` comes back as text. `client.subscriber.get(subscriber_id:)` gives the same from a
subscriber id.

The API names the same fields differently from one operation to the next: `subscriber_id` or
`abonat_id`, `status` or `subscription_status`, `subscribe_date` or `subscription_date`. Read
each answer by the names of its own operation.

## Properties, tags, segments

```ruby
client.subscriber.update_prop(subscriber_id: 98765, prop_name: "city", prop_value: "Iasi")
client.subscriber.add_tag(subscriber_id: 98765, tag: "vip")
client.subscriber.add_to_segment(subscriber_id: 98765, segment_id: segment_id)

segments = client.segment.all(list_id: 12345) # at most 20 calls a minute
segments.each { |segment| puts segment["segment_id"], segment["segment_name"] }
```

A segment has `segment_id` and `segment_name`.

## Many subscribers: import

Never loop over `save_subscribe` for more than a handful of people: use an import. NewsMAN does
the work in the background, and the SDK cuts the data into calls that stay under the limits of
the API (100000 lines and 20 MB per call; 30 import calls an hour).

```ruby
importer = Newsman::SubscriberImporter.new(client)
import_ids = importer.import(
  12345,
  [
    { "email" => "john@example.org", "firstname" => "John", "city" => "Cluj" },
    { "email" => "ana@example.org", "firstname" => "Ana", "city" => "Iasi" }
  ],
  segments: [segment_id]
)

statuses = importer.wait_until_done(import_ids) # optional: wait for NewsMAN
puts statuses unless Newsman::SubscriberImporter.all_finished?(statuses) # an import failed, or the time ran out
```

`email` is required in every row; `firstname`, `lastname` and `ip` are the usual others; any
other key is saved as a property. The keys may be Strings or Symbols. A value that is
`Newsman::NOT_GIVEN` is left out.

`import` takes two keywords:

- `segments:` the segments the subscribers are added to, by id. A tag is set with the `tag_`
  prefix, for example `"tag_vip"`.
- `delay_seconds:` NewsMAN starts the imports after this many seconds (a whole number).

By default one call carries at most 50000 rows and 15 MB.
`Newsman::SubscriberImporter.new(client, lines_per_call: n, bytes_per_call: n)` changes that, up
to the limits of NewsMAN (`Newsman::SubscriberImporter::MAX_LINES_PER_CALL`,
`MAX_BYTES_PER_CALL`). For another timeout on the calls of the import, give the importer a copy
of the client: `Newsman::SubscriberImporter.new(client.with(timeout: 120))`.

### Rows that do not fit in memory

`import` takes anything with an `each` method: an Array, an Enumerator, an
`Enumerator::Lazy`, an ActiveRecord relation. It reads the rows one at a time, so the rows of a
large table are never all in memory at once.

```ruby
# Customer is a model of your application: find_each reads the table 1000 rows at a time.
rows = Customer.where(newsletter: true).find_each.lazy.map do |customer|
  { "email" => customer.email, "firstname" => customer.first_name, "city" => customer.city }
end

importer = Newsman::SubscriberImporter.new(client)
import_ids = importer.import(12345, rows)
```

An exception raised while the rows are read stops the import. More ways to feed an import (a CSV
file, a nightly job): [Data work](data-work.md).

### Following the imports

`import` answers with the ids of the imports NewsMAN queued. `wait_until_done` asks NewsMAN for
their status every few seconds, until all of them are finished or failed, or until the time is
up. When the time is up it does not raise: it returns the last status of each import.

```ruby run
require "newsman/sdk"

api = Newsman::Testing::MockAPI.new
api.reply(["imp-1"]) # import.jsonl
api.reply({ "status" => "finished", "total_rows" => 1, "data" => { "added" => 1 } }) # import.status
client = api.client

importer = Newsman::SubscriberImporter.new(client)
import_ids = importer.import(12345, [{ "email" => "john@example.org" }])

statuses = importer.wait_until_done(
  import_ids,
  timeout: 120, # the longest wait, in seconds (default 600)
  interval: 10  # between two rounds of status calls (default 5)
)
statuses.each do |import_id, status|
  puts import_id, status["status"] unless status["status"] == Newsman::ImportState::FINISHED
end
```

A status is the Hash NewsMAN answers: `status` (`Newsman::ImportState::NEW`, `RUNNING`,
`FINISHED` or `ERROR`), the number of rows and NewsMAN's counters. To ask once, without waiting:
`client.import.status(import_id: id)`.

### When an import stops part-way

A large import goes out in several calls. When something fails after the first ones went
through (a row without an email, a rate limit, the source of the rows), `import` raises a
`Newsman::ImportInterruptedError`:

```ruby
importer = Newsman::SubscriberImporter.new(client)
rows = [{ "email" => "john@example.org" }, { "email" => "ana@example.org" }]

begin
  importer.import(12345, rows)
rescue Newsman::ImportInterruptedError => e
  p e.import_ids       # the imports NewsMAN already runs
  p e.subscribers_sent # how many rows, from the start, they cover
  p e.cause            # what went wrong
end
```

Send again only the rows after `subscribers_sent`. A failure before anything was sent comes as
the plain error: a `Newsman::InvalidArgumentError` for a row that has no email, or the error of
the call.

From the command line: `newsman import 12345 subscribers.csv --wait`.

## Reading many subscribers

Paged operations differ in how they page. `client.paginate` hides that and returns an
`Enumerator` of the items; the pages are fetched as the loop needs them.

```ruby
client.paginate("subscriber.search", list_id: 12345, keywords: "example.org", status: "subscribed").each do |row|
  puts row["abonat_id"], row["email"]
end
```

`keywords` may be an empty text (every address). `since` may be left out. The SDK sets the
paging parameters itself; the number of items fetched per call is `page_size:`. A row has
`abonat_id` (the subscriber id), `email`, `firstname`, `lastname`, `subscription_status` and
`subscription_date`.

The API has no "every status" value: `status` is required and takes one of `subscribed`,
`unsubscribed`, `bounced`, `inactivated`. To read a whole list, ask once per status:

```ruby
by_email = {}
%w[subscribed unsubscribed bounced inactivated].each do |status|
  client.paginate("subscriber.search", list_id: 12345, keywords: "", status: status).each do |row|
    email = row["email"]
    email = email.first if email.is_a?(Array) # a subscriber with two records: the values are lists
    by_email[email] = row
  end
end
```

What the API was seen to do here:

- A status it does not know is read as `subscribed`, without an error. Check the spelling.
- `spam` returned the same rows as `unsubscribed`.
- A subscriber that has two records on the list comes back as one row whose values are lists
  (`"email" => ["a@example.org", "a@example.org"]`). The check above is for it.
- With `list.getSubscribers`, the status `inactivated` returned nothing, while
  `subscriber.search` returned the inactive addresses.
- `list.count` is a little behind the number of rows with the status `subscribed`.

For a full copy of a large list an export is the better tool: see below.

## Exports

The `download.*` operations return a link to a CSV file that NewsMAN builds when the link is
opened. The link works only from the IP address that called the API, for one hour and at most
100 downloads; after that it answers 404.

`Newsman::Download.read_csv_rows` reads the file behind the link row by row. The first row of
the file names the columns, and every row comes as a Hash keyed by those names:

```ruby
link = client.download.unsubscribed(list_id: 12345)
Newsman::Download.read_csv_rows(link) do |row|
  puts row["email"]
end
```

The file is read as a stream: in pieces, as they arrive from the network, never whole in
memory. So the rows come while the file is still downloading, and a failure on the network shows
up in the middle of the loop, after some rows were handed over. Without a block it returns an
`Enumerator`; leaving the loop early (`break`, `first(10)`) stops the download.

To keep the file, use `Newsman::Download.save_csv_file`:

```ruby
link = client.download.subscribed(list_id: 12345)
size = Newsman::Download.save_csv_file(link, "subscribed.csv") # the size, in bytes
```

A file already at that path is replaced only when the download succeeded.

- Both take `timeout:`: the longest silence accepted, in seconds; default ten minutes
  (`Newsman::Download::DEFAULT_TIMEOUT`), because NewsMAN builds the file first.
- Both refuse a link that is not an `https` URL (`Newsman::InvalidArgumentError`). A download
  that fails on the network is a `Newsman::TransportError`. A link that answers anything but
  the file is a `Newsman::InvalidResponseError`: it answers 404 once it expired, or when it is
  opened from another IP address.
- Each call opens the link again, and counts as one of its 100 downloads.
- The token is not sent with the download: the link is all it needs.
- `transport:` makes the download another way, for example through a proxy:
  `Newsman::Download::NetHTTPTransport.new(proxy: "http://proxy.example.org:3128")`.

The operations, all on `client.download`:

| File                                   | Method                                  |
| -------------------------------------- | --------------------------------------- |
| Subscribed (active and not bounced)    | `subscribed(list_id:)`                  |
| Subscribed, of one segment             | `segment(segment_id:)`                  |
| Unsubscribed through a newsletter link | `unsubscribed(list_id:)`                |
| Unsubscribed, by any method            | `unsubscribed_all(list_id:)`            |
| Bounced                                | `bounced(list_id:)`                     |
| Reported a newsletter as spam          | `reported_spam(list_id:)`               |
| By your own criteria                   | `search(list_id:, criteria:, options:)` |

There is also one per newsletter: `newsletter_sent`, `newsletter_viewed`, `newsletter_clicked`,
`newsletter_bounced`, `newsletter_unsubscribes` and `newsletter_reported_spam`. The
[reference](../reference/download.md) has the parameters of each. With `download.search` the
link can also work from other IP addresses and for a longer time.

Next: [Messages](messages.md)
