# Messages: transactional email, SMS, WhatsApp

These operations deliver messages to real people. Test with addresses and numbers of your own.

The examples use `client`, a `Newsman::Client`, and the list id 12345: see
[Getting started](getting-started.md).

## Transactional email

A transactional email (order confirmation, password reset) is sent through the SMTP account of
a list. The message is a plain Hash, and a `Newsman::TransactionalMailer` sends it:

```ruby
mailer = Newsman::TransactionalMailer.new(client, list_id: 12345)
results = mailer.send_email(
  from: { email: "shop@example.org", name: "My Shop" },
  to: [{ email: "john@example.org", name: "John", params: { order: "1042" } }],
  subject: "Your order {{order}}",
  html: "<p>Thank you for order {{order}}.</p>",
  text: "Thank you for order {{order}}.",
  template_engine: "handlebars",
  reply_to: { email: "support@example.org", name: "Support" }
)
results.each do |result|
  puts "#{result["email"]} was refused: #{result["reason"]}" unless result["status"] == "queued"
  # result["send_id"] identifies the send in the history and in webhook events
end
```

`send_email` takes the email as keywords or as one Hash, with String or Symbol keys:

- `from:` the sender: an address, or a Hash with `email` and, when you want one, `name`.
- `to:` the recipients: one or an Array, each an address or a Hash with `email`, `name` and
  `params`. Each recipient gets their own copy, and the answer has one result per recipient.
- `params:` of the email sets values shared by all recipients; `params` of a recipient sets
  values for that recipient only. `template_engine:` names the engine that fills them in the
  placeholders of the message.
- The body is `html:`, `text:` or both. A template stored in NewsMAN replaces the body:
  `template: "id"`, or `html_template:` and `text_template:`. An email with both a body and a
  stored template is refused.
- `bcc:` are addresses that get a hidden copy. `headers:` are extra headers, a Hash of name =>
  value.
- `reply_to:` is the address the answers go to; it replaces a `Reply-To` header given in
  `headers:`.
- `cc:` are people in Cc (at most `Newsman::Email::MAX_CC`, 50). Every copy shows them in its
  Cc header, and each copy goes to them too: with two recipients they get two copies. For a
  message written for an ordinary mail server, `Newsman::Email.to_and_cc(to, cc)` makes a real
  Cc when there is one recipient and adds the people in Cc as recipients when there are several,
  so that nobody gets the message twice:
  `mailer.send_email(from: sender, subject: "Hi", text: "Hi", **Newsman::Email.to_and_cc(to, cc))`.
- An address may also be a `Mail::Address` of the mail gem.
- Subject, names and header values must be single lines.
- An email that is incomplete or not valid (no sender, no recipient, no subject, no body, an
  address that is not one) raises `Newsman::InvalidArgumentError`, and nothing is sent.
- The timeout and the retries are those of the client; for other ones give the mailer a copy:
  `Newsman::TransactionalMailer.new(client.with(timeout: 120), list_id: 12345)`.
- A mailer can be shared by many threads.

### Which SMTP account sends

NewsMAN picks the SMTP account from the sender address of the list. When it finds none, the API
answers error 17003 "Could not find the SMTP account"; name the account then. Its id is shown
with the SMTP settings of the NewsMAN account:

```ruby
mailer = Newsman::TransactionalMailer.new(client, list_id: 12345, account_id: "my_smtp_account_id")
```

### "queued" is not "sent"

The answer to a send says only that NewsMAN took the message. What happened next is in the
history, and in the webhook events of the list. A sender address on a domain the SMTP account
may not use is the usual surprise: the answer is "queued", nothing is delivered, and the history
gets a "reject" entry with the reason `notallowed_from_domain example.org`. Send from a domain
that is set up for the SMTP account in NewsMAN.

```ruby
history = client.transactional.email_history(
  list_id: 12345,
  email: "john@example.org",
  account_id: "my_smtp_account_id" # leave it out when the list leads to the account
)
# [{"action" => "send", "timestamp" => 1788111915, "data" => {"email", "send_id", "meta" => {"subject"}}}, ...]
# actions seen: send, view, bounce, reject
```

The entries come newest first. `transactional.accountHistory` gives the same for the whole
account. Both take `count` between 50 and 10000 (50 when left out);
`client.paginate("transactional.accountHistory", list_id: 12345)` reads all of it.

### What became of a send

The mailer reads the history for you and answers for one message and one recipient:

```ruby run
require "newsman/sdk"

api = Newsman::Testing::MockAPI.new
api.reply([{ "email" => "john@example.org", "send_id" => "test-1", "status" => "queued" }]) # the send
api.reply([{ "action" => "send", "timestamp" => 1_788_111_915, # the history, a little later
             "data" => { "email" => "john@example.org", "send_id" => "test-1", "meta" => {} } }])
client = api.client

mailer = Newsman::TransactionalMailer.new(client, list_id: 12345)
results = mailer.send_email(
  from: "shop@example.org",
  to: "john@example.org",
  subject: "Your order",
  text: "Thank you for your order."
)

# Keep the send ids, for example with the order.
send_ids = results.select { |result| result["status"] == "queued" }
                  .to_h { |result| [result["email"], result["send_id"]] }

# A little later:
status = mailer.status(send_ids["john@example.org"], "john@example.org")
puts status.state   # "pending", "sent", "viewed", "clicked", "bounced" or "rejected"
puts status.failed? # rejected by NewsMAN, or given back by the recipient's mail server
puts status.reason  # why, for example "notallowed_from_domain example.org"
p status.events     # the history entries of this message, newest first
```

NewsMAN writes the history a moment after the send (about a second, in what was seen), so a
status asked at once is usually `pending`.

| State                          | Meaning                                                                    |
| ------------------------------ | -------------------------------------------------------------------------- |
| `Newsman::SendState::PENDING`  | The history has nothing about the message (yet): ask again a little later. |
| `Newsman::SendState::SENT`     | NewsMAN handed it to the recipient's mail server.                          |
| `Newsman::SendState::VIEWED`   | The recipient opened it.                                                   |
| `Newsman::SendState::CLICKED`  | The recipient clicked a link.                                              |
| `Newsman::SendState::BOUNCED`  | The recipient's mail server gave it back.                                  |
| `Newsman::SendState::REJECTED` | NewsMAN did not send it.                                                   |

- The state is the furthest point the message reached. `sent?` and `viewed?` stay true after
  it; there are also `pending?`, `bounced?`, `rejected?` and
  `has?(Newsman::TransactionalAction::VIEW)`.
- `mailer.status_of(result)` does the same from one result of `send_email`. It raises
  `Newsman::InvalidArgumentError` for a result without a send id (a recipient that was
  refused).
- `status.to_h` and `status.to_json` give `send_id`, `email`, `state`, `reason` and `events`,
  ready for a log or an answer of your own.
- Each call reads the history of that recipient (one request, more when the address has a long
  history since the send). To follow many messages, take the events from a
  [webhook](webhooks.md) instead.
- NewsMAN records a rejected message without its send id. The mailer recognises it by the
  recipient and the moment of the send (NewsMAN's send ids carry their time), so two messages
  to one address within half a minute, both rejected, are not told apart.
- No "click" entry was seen in the history of the real API yet; the `clicked` state follows the
  name of the other actions.

### Templates stored in NewsMAN

A template lives in the SMTP account under an id you choose, one for HTML and one for text.

```ruby
# Leave account_id out, here and in the mailer, when the list leads to the account.
account = "my_smtp_account_id"

client.transactional.template_save(list_id: 12345, account_id: account, template_id: "order_html", type: "html",
                                   content: "<p>Hello {{name}}, order {{order}}</p>")
client.transactional.template_save(list_id: 12345, account_id: account, template_id: "order_text", type: "text",
                                   content: "Hello {{name}}, order {{order}}")

rendered = client.transactional.template_render(
  list_id: 12345, account_id: account, template_id: "order_html", template_engine: "handlebars",
  params: { "name" => "Ana", "order" => "1042" }
)
puts rendered["content"] # "<p>Hello Ana, order 1042</p>"

mailer = Newsman::TransactionalMailer.new(client, list_id: 12345, account_id: account)
mailer.send_email(
  from: { email: "shop@example.org", name: "My Shop" },
  to: { email: "ana@example.org", name: "Ana", params: { name: "Ana" } },
  subject: "Your order",
  html_template: "order_html",
  text_template: "order_text",
  template_engine: "handlebars",
  params: { order: "1042" }
)

every = client.transactional.template_all(list_id: 12345, account_id: account)
# {"order_html" => {"content", "type", "props"}, ...}
client.transactional.template_delete(list_id: 12345, account_id: account, template_id: "order_html")
```

`transactional.templateRender` answers with `content`, `engine`, `type` and `props`, and
`transactional.templateGet` gives one template as `content`, `type` and `props`. Handlebars
escapes HTML in the values it fills in. A send that names a template the account does not have
is refused (error 17005, "No template found"); a render of an unknown id is error 17006.

### See what would be sent

A send is a send: the mailer has no test mode. To look at a message before it goes, build it
without sending it, or send it into the mock API of `Newsman::Testing`, which records the
request and reaches no network:

```ruby run
require "newsman/sdk"

email = {
  from: { email: "shop@example.org", name: "My Shop" },
  to: [{ email: "john@example.org", name: "John", params: { order: "1042" } }],
  subject: "Your order {{order}}",
  html: "<p>Thank you for order {{order}}.</p>",
  template_engine: "handlebars"
}

built = Newsman::Email.build(email) # checks the email, as send_email does
puts built.operation # "transactional.messageSend"
p built.message      # sender, subject, bodies, headers, attachments
p built.recipients   # one entry per recipient, with their own values

api = Newsman::Testing::MockAPI.new
api.reply([{ "email" => "john@example.org", "send_id" => "test-1", "status" => "queued" }])

mailer = Newsman::TransactionalMailer.new(api.client, list_id: 12345)
mailer.send_email(email)
sent = api.last_request
puts sent.http_method, sent.url
puts sent.body
```

The queued answer above is the shape NewsMAN gives back: one item per recipient with `email`,
`send_id` and `status` ("queued", or a refusal with a `reason`). More about the mock API:
[Testing your code](testing.md).

### Attachments and images inside the body

```ruby
mailer = Newsman::TransactionalMailer.new(client, list_id: 12345)
mailer.send_email(
  from: "shop@example.org",
  to: "john@example.org",
  subject: "Your invoice",
  # An image shown inside the HTML: give it an id and refer to it as "cid:" and the id.
  html: '<p><img src="cid:logo" alt="My Shop"> Your invoice is attached.</p>',
  images: [{ cid: "logo", content: File.binread("logo.png"), content_type: "image/png", name: "logo.png" }],
  attachments: [
    Newsman::Email.attachment_from_file("invoice-1042.pdf", name: "invoice.pdf", content_type: "application/pdf"),
    { name: "notes.txt", content: "Thank you.", content_type: "text/plain" }
  ]
)
```

- You hand over the content as it is (`content`, a String: binary, or text sent as UTF-8), and
  the mailer encodes it. When you already have the file in base64, give `base64` in place of
  `content`.
- An attachment has `name`, the file name the recipient sees, and `content_type`
  (`application/octet-stream` when left out).
- An image has `cid`, the id the HTML refers to (letters, digits, dots, dashes and
  underscores), and `content_type`. Its file name is the id when `name` is left out.
- `Newsman::Email.attachment_from_file(path, name:, content_type:)` reads a file from disk into
  an attachment named after the file; `name:` and `content_type:` are optional.
- In the request an attachment is `{name, content_type, content}` and an image
  `{name, cid, content_type, content}`, with `content` in base64, and the headers are a list
  of `{name, value}`: the API refuses other shapes (error 17005). The mailer builds all of
  them.

### A message that is already MIME

When you already have a MIME message (the full text of an email: its headers, an empty line,
its body), `mailer.send_raw` hands it over unchanged:

```ruby
mailer = Newsman::TransactionalMailer.new(client, list_id: 12345)
results = mailer.send_raw(File.binread("message.eml"), ["john@example.org"])
```

- Name the recipients: one address, or an Array of addresses (Hashes with `email` are reduced
  to their address). NewsMAN takes them as plain addresses.
- The message goes through `transactional.messageSendRaw`, which hands it over as it is: the
  placeholders and stored templates of `send_email` do not apply.

A message made with the mail gem (a `Mail::Message`, what Action Mailer builds) goes with
`mailer.send_message`:

```ruby
require "mail"

message = Mail.new do
  from "My Shop <shop@example.org>"
  to "John <john@example.org>"
  subject "Your order"
  body "Thank you."
end
mailer = Newsman::TransactionalMailer.new(client, list_id: 12345)
mailer.send_message(message) # to the To, Cc and Bcc of the message
```

- Without `recipients:` the message goes to the addresses of its To, Cc and Bcc headers, each
  once. `mailer.send_message(message, recipients: ["john@example.org"])` sends it to other
  addresses.
- The Bcc header is left out of what is sent, so the hidden recipients stay hidden.
- Any object with an `encoded` method that gives the MIME text is taken. The SDK does not need
  the mail gem; your application brings it.

## SMS

```ruby
lists = client.sms.lists # the SMS lists of the account
sms_list = lists.first
if sms_list
  sent = client.sms.sendone(list_id: sms_list["list_id"], text: "Your code is 1234", to: "40700000000")
  puts sent["send_id"], sent["status"]
end
```

The list must be an SMS list: `list_type` is `sms` in `list.all`, and `sms.lists` returns only
those. A number written with the country code and without "+" (as above) is the form that was
delivered in a real send. `sms.sendone` is not counted against the rate limit of the account.
The SMS credits left: `client.sms.get_current_credits_number`.

The people of an SMS list are subscribed and unsubscribed by phone number:

```ruby
client.sms.save_subscribe(
  list_id: 12346,
  telephone: "40700000000",
  firstname: "John",
  ip: "203.0.113.7" # the address the person subscribed from
)
client.sms.save_unsubscribe(list_id: 12346, telephone: "40700000000", ip: "203.0.113.7")
```

The `sms` namespace also has the operations of SMS campaigns. `newsman list-methods sms` lists
them, and so does the [reference](../reference/sms.md).

## WhatsApp

```ruby
client.whatsapp.send_template(
  list_id: 12345,
  to: "40700000000",
  template_name: "order_shipped",
  template_language: "en",
  body_params: %w[John 1042]
)
client.whatsapp.send_message(list_id: 12345, to: "40700000000", body: "Thank you!")
```

`list_id` is a list with WhatsApp configured. `template_name` is the name of a template
approved in Meta, and `body_params` are the values of its variables, in order. A free text
message is allowed only inside the 24-hour window that opens with the last message of the
customer; outside it the call is refused with error 21001: send an approved template instead.

Next: [Ecommerce](ecommerce.md)
