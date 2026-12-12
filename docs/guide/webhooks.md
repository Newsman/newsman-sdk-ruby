# Webhooks

NewsMAN can call a URL of yours when something happens on a list: a subscription, an
unsubscribe, a bounce, a spam complaint. That is how your own database stays in step.

Such a URL is called a webhook. The program that answers it runs on your server.
`Newsman::Webhook` reads the events, with a Rack app that Rails, Sinatra, Hanami or any Rack
server can mount, or inside an action of your own.

## Setting the URL

In the NewsMAN account (list settings), or through the API:

```ruby
require "cgi"

secret = ENV.fetch("NEWSMAN_WEBHOOK_SECRET")

client.webhook.set_list_webhook(
  list_id: 12345,
  webhook_url: "https://example.org/newsman/webhook?secret=#{CGI.escape(secret)}",
  events: [
    Newsman::Webhook::EventType::SUBSCRIBE,
    Newsman::Webhook::EventType::UNSUBSCRIBE,
    Newsman::Webhook::EventType::BOUNCE,
    Newsman::Webhook::EventType::SPAM
  ]
)
```

`ENV.fetch("NEWSMAN_WEBHOOK_SECRET")` reads an environment variable: a named value the system
hands to a program when it starts. Secrets are kept there so that they are not written in the
code. `ENV.fetch` raises `KeyError` when the variable is not set, so a missing secret is noticed
at once.

A list has one webhook: setting it replaces the one it had. `client.webhook.get_list_webhook`
reads the current one and `client.webhook.remove_list_webhook` removes it.

`events:` takes the names NewsMAN accepts for this operation: `import`, `subscribe`,
`newsletter_status`, `unsub`, `spam`, `bounce`, `view`, `click`, `whatsapp`.
`Newsman::Webhook::LIST_EVENTS` holds this list, and the constants of
`Newsman::Webhook::EventType` hold each name.

NewsMAN does not sign these calls, so put a long random secret in the URL and check it before
you trust what arrives. You can also let only NewsMAN's own addresses reach that URL, in your
web server or firewall: ask NewsMAN for the IP addresses its webhooks come from. This prints a
secret you can use:

```sh
ruby -rsecurerandom -e 'puts SecureRandom.hex(24)'
```

## Receiving the events

NewsMAN sends a form POST with one field, `newsman_events`, that holds a JSON list of events.
Each event has a `type` and its fields under `data`:

```json
[
    { "type": "subscribe", "data": { "email": "john@example.org" } },
    { "type": "unsub", "data": { "email": "mary@example.org" } },
    { "type": "bounce", "data": { "email": "old@example.org", "hard_bounce": true } }
]
```

### With the Rack app

`Newsman::Webhook::RackApp` is a Rack app for the webhook URL: it checks the secret, reads the
events and calls your block for each, in their order. The webhook is registered at NewsMAN as
`https://example.org/newsman/webhook?secret=...`.

In Rails, make the app once, in an initializer, and mount it in the routes:

```ruby
# config/initializers/newsman.rb
NEWSMAN_WEBHOOK = Newsman::Webhook::RackApp.new(secret: ENV.fetch("NEWSMAN_WEBHOOK_SECRET")) do |event|
  if event.should_stop_sending?
    # an unsubscribe, a spam complaint or a hard bounce: stop writing to event.email
    Customer.where(email: event.email).update_all(newsletter: false)
  elsif event.subscribe?
    Customer.where(email: event.email).update_all(newsletter: true)
  end
end

# config/routes.rb
Rails.application.routes.draw do
  mount NEWSMAN_WEBHOOK, at: "/newsman/webhook"
end
```

With Sinatra, or any Rack server, in `config.ru`:

```ruby
require "newsman/sdk"

webhook = Newsman::Webhook::RackApp.new(secret: ENV.fetch("NEWSMAN_WEBHOOK_SECRET")) do |event|
  warn "stop writing to #{event.email}" if event.should_stop_sending?
end

map("/newsman/webhook") { run webhook }
run MyApp # the rest of the application
```

The app answers:

- 200 when every event was handled;
- 403 when the secret is wrong or missing;
- 413 when the body is larger than `max_bytes:` (5 MB, `Newsman::Webhook::DEFAULT_MAX_BYTES`,
  unless you give another);
- 400 when the body does not hold a list of events.

An exception raised by your block is not caught: the events after it are not handled, and the
framework answers 500 and reports it as it does for any other error, so NewsMAN can send the
call again.

`secret_param:` names another query parameter for the secret (default `secret`). Leave
`secret:` out only when the URL is checked another way. Instead of a block you can give
`handler:`, any object with a `call(event)` method.

### In an action of your own

Inside a controller or a Sinatra route, check the secret and read the events yourself:

```ruby
class NewsmanWebhooksController < ActionController::API
  def create
    unless Newsman::Webhook.secret_valid?(ENV.fetch("NEWSMAN_WEBHOOK_SECRET"), params[:secret])
      return head :not_found
    end

    Newsman::Webhook.from_form(params).each do |event|
      Customer.where(email: event.email).update_all(newsletter: false) if event.should_stop_sending?
    end
    head :ok
  rescue Newsman::InvalidArgumentError
    # The field does not hold a list of events.
    head :bad_request
  end
end
```

```ruby
post "/newsman/webhook" do
  halt 404 unless Newsman::Webhook.secret_valid?(ENV.fetch("NEWSMAN_WEBHOOK_SECRET"), params["secret"])

  Newsman::Webhook.from_rack(request.env).each do |event|
    warn "stop writing to #{event.email}" if event.should_stop_sending?
  end
  200
end
```

### The functions

| Function                                         | Give it                                                        |
| ------------------------------------------------ | -------------------------------------------------------------- |
| `Webhook.from_rack(env, max_bytes:)`             | The Rack env of the request (`request.env`); it reads the body |
| `Webhook.from_form(form)`                        | The form fields, already read (`params`, `request.POST`), or the raw body text |
| `Webhook.from_body(body, content_type, max_bytes:)` | The body of the request and its Content-Type header         |
| `Webhook.parse(events)`                          | The value of `newsman_events`: JSON text, or already decoded (an Array or a Hash) |
| `Webhook.secret_valid?(expected, given)`         | The secret you registered and the one the request carries      |

- Each of the first four gives an `Array` of `Newsman::Webhook::Event`. An item of the list that
  has no `type` is left out.
- A request without the field `newsman_events` gives no events: it is not a NewsMAN webhook
  call.
- They raise `Newsman::InvalidArgumentError` when the field does not hold a list of events.
- The ones that take a body also raise it when the body is larger than `max_bytes:` (5 MB unless
  you give another). `from_rack` refuses a body unread when its declared size is already too
  large, and takes the events from the form a framework already read
  (`rack.request.form_hash`).
- A JSON body is read too, for who forwards the events that way: the list itself, or
  `{"newsman_events": [...]}`.
- `secret_valid?` compares in constant time, so the time it takes does not give the secret
  away. It is false when the expected secret is empty.

## The event

| Method                      | Meaning                                                                  |
| --------------------------- | ------------------------------------------------------------------------ |
| `type`                      | The type as NewsMAN names it: `subscribe`, `unsub`, `bounce`, `spam`...  |
| `email`                     | The address the event is about; `""` when it carries none                |
| `subscribe?`                | A direct subscription or a confirmed one                                 |
| `unsubscribe?`              | The person unsubscribed                                                  |
| `hard_bounce?`              | A bounce NewsMAN marks as hard, or gives a reason for that is not soft   |
| `should_stop_sending?`      | Unsubscribe, spam complaint or hard bounce                               |
| `send_id`                   | On transactional mail: the send id the send answered with                |
| `timestamp`, `date`         | When it happened: seconds since 1970, and the same as a `Time` in UTC; `nil` without one |
| `newsletter_id`             | On view, click and newsletter_status: the id of the newsletter           |
| `subscriber_id`             | On view and click: the id of the subscriber                              |
| `subject`                   | The subject of the newsletter, or of the transactional message           |
| `link`                      | On click: the link that was clicked                                      |
| `view_online_url`           | On view and click: the newsletter's "view online" page                   |
| `firstname`, `lastname`     | The name of the subscriber, on view and click                            |
| `newsletter_status`         | On newsletter_status: the new status, a number (5 is sent)               |
| `meta(name)`                | One value of the `meta` part of the data: `"subject"`, `"reason"`, `"ip"` |
| `event["name"]`, `get(name)`, `data` | Any other field of the event                                    |
| `raw`, `to_h`, `to_json`    | The whole event as it was received                                       |

The types are `subscribe`, `subscribe_confirm`, `unsub`, `import`, `bounce`, `spam`, `view`,
`click`, `newsletter_status`, `whatsapp` and `reject`; the constants of
`Newsman::Webhook::EventType` hold these names (`EventType::UNSUBSCRIBE` is `"unsub"`).

The payloads are not part of the published API reference. The methods above cover the fields
NewsMAN's own plugins and other integrations read, and the view, click and newsletter_status
events as NewsMAN describes them:

```json
[
    {
        "type": "view",
        "timestamp": 1765195320,
        "data": {
            "newsletter_id": 512345,
            "subject": "Winter sale",
            "view_online_url": "https://<short link domain>/aB3xY",
            "subscriber_id": 98765432,
            "email": "ana@example.org",
            "firstname": "Ana",
            "lastname": "Popescu"
        }
    },
    {
        "type": "click",
        "timestamp": 1765195377,
        "data": {
            "newsletter_id": 512345,
            "subject": "Winter sale",
            "view_online_url": "https://<short link domain>/aB3xY",
            "subscriber_id": 98765432,
            "email": "ana@example.org",
            "firstname": "Ana",
            "lastname": "Popescu",
            "link": "https://shop.example.org/promo?utm_source=newsman"
        }
    },
    { "type": "newsletter_status", "timestamp": 1765190400, "data": { "newsletter_id": 512345, "status": 5 } }
]
```

The status of a newsletter is the number `newsletter.all` gives (5 is sent). NewsMAN does not
send `whatsapp` events for now, though the event can be chosen. For anything else read the data
with `event["name"]` or `data` and log a few real events before you build on them. `to_json`
writes the event as it was received. The type `reject` was seen on transactional mail: the
message was refused before it was sent.

An event without the field a method reads gives an empty value, not an error: the texts
(`email`, `send_id`, `newsletter_id`, `subject`, `link`...) are `""`, `event["name"]` and
`meta` give `nil`, and `timestamp`, `date` and `newsletter_status` give `nil`. An event cannot
be changed: it is frozen, and its data too. `to_h` gives a copy you can change.

Answer with a 2xx status as soon as you can, and do slow work after the answer, for example in
a background job (Active Job, Sidekiq).

## Trying the endpoint

Post the same form NewsMAN would, with events of your own. `curl` is a command line program
that makes HTTP requests; `--data-urlencode` makes it send a form POST:

```sh
curl 'http://localhost:3000/newsman/webhook?secret=SECRET' \
    --data-urlencode 'newsman_events=[{"type":"unsub","data":{"email":"mary@example.org"}}]'
```

In a test of your own code no server is needed. Read the events from text, or call the Rack app
with a Rack env:

```ruby run
require "newsman/sdk"
require "stringio"
require "uri"

events = Newsman::Webhook.parse('[{"type": "unsub", "data": {"email": "mary@example.org"}}]')
event = events.first
puts event.type, event.email, event.should_stop_sending? # unsub, mary@example.org, true

stopped = []
app = Newsman::Webhook::RackApp.new(secret: "SECRET") { |e| stopped << e.email if e.should_stop_sending? }

body = URI.encode_www_form(Newsman::Webhook::FIELD => '[{"type": "unsub", "data": {"email": "mary@example.org"}}]')
env = {
  "REQUEST_METHOD" => "POST",
  "QUERY_STRING" => "secret=SECRET",
  "CONTENT_TYPE" => "application/x-www-form-urlencoded",
  "CONTENT_LENGTH" => body.bytesize.to_s,
  "rack.input" => StringIO.new(body)
}
status, _headers, _body = app.call(env)
puts status # 200
raise "not handled" unless status == 200 && stopped == ["mary@example.org"]

status, = app.call(env.merge("QUERY_STRING" => "secret=wrong", "rack.input" => StringIO.new(body)))
puts status # 403
```

With `Rack::MockRequest` (from the `rack` gem) the env is made for you:
`Rack::MockRequest.new(app).post("/newsman/webhook?secret=SECRET", params: { "newsman_events" => "[...]" })`.

Next: [OAuth: connecting a customer's account](oauth.md)
