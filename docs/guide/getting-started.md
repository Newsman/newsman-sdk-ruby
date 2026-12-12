# Getting started

## Requirements

Ruby 3.3 or newer.

The gem has no runtime dependencies: it uses only Ruby's standard library (`net/http`, `json`,
`uri`, `openssl`), so adding it brings in no other gem.

## Install

With Bundler, add the gem to the `Gemfile` of your project:

```ruby
gem "newsman-sdk"
```

Then run `bundle install`. Without Bundler:

```sh
gem install newsman-sdk
```

Until the gem is on RubyGems, take it from GitHub, in a Gemfile:

```ruby
gem "newsman-sdk", git: "https://github.com/Newsman/newsman-sdk-ruby", tag: "1.0.0"
```

The gem is named `newsman-sdk`. Load it with:

```ruby
require "newsman/sdk"
```

This loads the SDK under the module `Newsman`: the client, the helpers, the webhook
reader, the OAuth client, the testing kit. The gem also installs the `newsman` command; see
[The command line tool](cli.md).

## Credentials

Every call is made for one NewsMAN account. You need its **user id** and an **API key**; both
are in the NewsMAN account under Account > API. Together they form the token the API expects:
the user id, a dash, the API key.

```ruby
# The token:
client = Newsman::Client.new(ENV.fetch("NEWSMAN_API_TOKEN"))

# Or the two parts:
same_account = Newsman::Client.new(user_id: ENV.fetch("NEWSMAN_USER_ID"), api_key: ENV.fetch("NEWSMAN_API_KEY"))
```

Keep the key out of the code. The examples read it from an environment variable: a named value
the operating system hands to a program when it starts. Ruby gives them with `ENV`. On Linux
and macOS you can set one for a single run, in the terminal:

```sh
NEWSMAN_API_TOKEN="<user id>-<api key>" ruby lists.rb
```

In a Rails application, the credentials file (`bin/rails credentials:edit`) is another good
place for it.

When the token is missing, or is not the numeric user id, a dash and the key,
`Newsman::Client.new` raises a `Newsman::InvalidArgumentError` at once, before any call.

The SDK does not print the key: `client.inspect` shows the user id and the endpoint only, and
the errors and the log lines of the SDK never hold it.

## The first call

```ruby
require "newsman/sdk"

client = Newsman::Client.new(ENV.fetch("NEWSMAN_API_TOKEN"))

client.list.all.each do |list|
  puts "#{list["list_id"]} #{list["list_name"]} #{list["list_type"]}"
end
```

Save it as `lists.rb` and run it with the command above.

Most operations work on a list, so the list id from this answer is what you pass next. For
example this gives the number of subscribers on one:

```ruby
count = client.list.count(list_id: 12345)
```

There is nothing to close. Make one client when the program starts and share it: it is safe
for use by many threads at once. See [Concurrency](concurrency.md).

## How calls look

The API has 212 operations in 17 namespaces; an operation is named `namespace.method`, for
example `subscriber.saveSubscribe`. Each namespace is a method of the client, with one method
per operation: `client.<namespace>.<method>(<parameter>: value, ...)`.

```ruby
id = client.subscriber.save_subscribe(
  list_id: 12345,
  email: "john@example.org",
  firstname: "John",          # may be left out
  lastname: "Doe",            # may be left out
  ip: "203.0.113.10",         # the IP address the person subscribed from
  props: { "city" => "Cluj" } # properties, may be left out
)
```

- **Method names are the API names in snake_case.** `subscriber.saveSubscribe` is
  `client.subscriber.save_subscribe`, `list.getSubscribers` is `client.list.get_subscribers`.
- **Parameters are keyword arguments with the API's own names** (`list_id:`, `email:`, `ip:`).
- **A required parameter is a required keyword.** Leaving it out is Ruby's own
  `ArgumentError` ("missing keyword"); passing `nil` for it is a `Newsman::InvalidArgumentError`.
  Both happen before anything is sent. When the API takes several types (most ids are "integer
  or string"), `list_id: 12345` and `list_id: "12345"` both work.
- **An optional parameter defaults to `Newsman::NOT_GIVEN`**: left out, it is not sent.
  `nil` sends null. NewsMAN requires a few parameters even when they are empty (`firstname`,
  `lastname` and `props` of `subscriber.saveSubscribe`): they are optional keywords in Ruby, and
  the SDK sends null for the ones you leave out.
- **GET or POST** is chosen by the SDK, as NewsMAN documents the operation. Do not build URLs
  by hand.
- **Settings for some calls only** (a shorter timeout, no retries) are made with
  `client.with(...)`, a copy of the client. See [Configuration](configuration.md).

  ```ruby
  quick = client.with(timeout: 5)
  lists = quick.list.all # 5 seconds for this call
  ```

### Answers

Every method returns the JSON NewsMAN sent, decoded with Ruby's `JSON.parse`: a `Hash` with
String keys, an `Array`, a `String`, an `Integer`, a `Float`, `true`, `false` or `nil`. There
are no answer classes.

```ruby
subscriber = client.subscriber.get_by_email(list_id: 12345, email: "john@example.org")
puts subscriber["email"]
puts subscriber["firstname"]
```

NewsMAN sends some fields as a number in one answer and as text in another (`"list_id": 1` or
`"1"`). Convert such a field when you compare it: `Integer(list["list_id"])` takes both, and so
does `list["list_id"].to_s`.

The reference has the answer of every operation, with an example: see
[Finding an operation](#finding-an-operation).

### A call by name

The same call can be made by the name of the API, which is handy when the operation comes from
configuration. The parameters are given by their API names, as keywords or as a Hash with
String or Symbol keys; a `nil` value is sent as null:

```ruby
subscriber = client.call("subscriber.getByEmail", list_id: 12345, email: "john@example.org")
same = client.call("subscriber.getByEmail", { "list_id" => 12345, "email" => "john@example.org" })
```

`call` also sends an operation this version of the SDK does not know yet; it goes as POST.

### Answers as CSV

Three operations can answer with a CSV text in place of JSON. Each has a second method whose
name ends in `_csv` and returns the text: `client.automation.stats_csv`,
`client.list.subscribers_evolution_csv` and `client.newsletter.all_csv`. By name it is
`client.call_csv(operation, params)`.

```ruby
csv_text = client.newsletter.all_csv(list_id: 12345)
```

[Data work](data-work.md) shows how to read such a text with `Newsman::CSVText`.

## Reading every page

Thirteen operations answer one page at a time, and they do not page the same way.
`client.paginate` hides the difference: it returns an `Enumerator` that asks for the pages as
they are needed and hands the items over one by one.

```ruby
client.paginate("subscriber.search", list_id: 12345, keywords: "", status: "subscribed", page_size: 500)
      .each do |subscriber|
  puts subscriber["email"]
end
```

- The operation is named as the API names it (`"subscriber.search"`), and the parameters by
  their API names.
- Pass the parameters of the operation without the paging ones (`limit`, `count` and the
  like): the SDK sets them. The position parameter (`start`, `before_timestamp`) may be given
  to begin further on.
- `page_size:` is the number of items asked per call. Each operation has its own default and
  its own largest size; a size outside the range raises a `Newsman::InvalidArgumentError` at
  once.
- Nothing is sent until the Enumerator is read. The walk ends at the first page that comes back
  shorter than the page size. `first(10)`, `take_while`, `lazy` and `break` ask for no more
  pages than they need.
- A failed call raises its error while the Enumerator is read.
- `Newsman.paged_operations` lists the paged operations, and `Newsman.paging_info(operation)`
  says how one of them pages. `paginate` with any other operation raises a
  `Newsman::InvalidArgumentError`.

More about reading large amounts of data: [Data work](data-work.md).

## Finding an operation

- Each generated method has a YARD comment with the description of the API, every parameter,
  the answer and the error codes. Editors that read YARD or RBS (Ruby LSP, Solargraph, RubyMine)
  show it, and the gem carries RBS signatures for all of them (`sig/`).
- On the command line, with the `newsman` tool (see [The command line tool](cli.md)):

  ```sh
  newsman list-methods subscriber
  newsman describe subscriber.saveSubscribe
  ```

- In code:

  ```ruby
  puts Newsman.operations # every operation id

  info = Newsman.operation_info("subscriber.saveSubscribe")
  puts info.ruby_name, info.http_method, info.risk # subscriber.save_subscribe, POST, write

  op = Newsman::Reference.describe("subscriber.saveSubscribe") # the texts, as a Hash
  puts op["summary"]
  ```

- [The reference](../reference/README.md) has a page per namespace: every operation with its
  call, its parameters, its answer, its error codes and what was seen in practice.
- [The NewsMAN API documentation](https://api.newsman.app/docs/en) has every operation, by
  namespace.

## When a call fails

A call that fails raises an exception; see [Errors](errors.md). This one runs as it is: the
testing kit stands in for NewsMAN, so nothing leaves the machine.

```ruby run
require "newsman/sdk"

api = Newsman::Testing::MockAPI.new
api.reply({ "email" => "john@example.org", "status" => "subscribed" })
api.reply_error(121, "Could not load subscriber")
client = api.client

begin
  subscriber = client.subscriber.get_by_email(list_id: 12345, email: "john@example.org")
  puts subscriber["status"] # subscribed

  client.subscriber.get_by_email(list_id: 12345, email: "nobody@example.org")
rescue Newsman::APIError => e
  puts "#{e.code} #{e.message}" # NewsMAN answered with an error: 121 Could not load subscriber
rescue Newsman::Error => e
  puts e.message # NewsMAN could not be reached, or its answer could not be read
end
```

Next: [Configuration](configuration.md)
