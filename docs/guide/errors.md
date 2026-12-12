# Errors

A call that returns has an answer that NewsMAN sent and the SDK read. Every failure raises an
exception. Each kind has a class, and every class of the SDK includes the module
`Newsman::Error`, so `rescue Newsman::Error` catches them all.

| Exception                         | When                                                              | What to do                                    |
| --------------------------------- | ----------------------------------------------------------------- | --------------------------------------------- |
| `Newsman::APIError`               | NewsMAN answered with an error. Subclasses say which kind (below). | Read `code` and `message`.                   |
| `Newsman::TransportError`         | No answer arrived: DNS, connection, TLS, timeout.                 | Retry later. The call may have gone through.  |
| `Newsman::InvalidResponseError`   | The answer is not one the API documents.                          | Retry later; report it if it persists.        |
| `Newsman::InvalidArgumentError`   | The SDK refused a value before sending anything.                  | Fix the call.                                 |
| `Newsman::OAuthError`             | The OAuth flow failed; see [OAuth](oauth.md).                     | Read `error`.                                 |
| `Newsman::ImportInterruptedError` | An import stopped part-way; see [Subscribers](subscribers.md).    | Keep `import_ids`; resend the rest only.      |

`Newsman::InvalidArgumentError` is also an `::ArgumentError`, so code that rescues Ruby's own
argument errors catches it too.

A `Newsman::APIError` is raised as one of its subclasses when NewsMAN's code and message say
which kind it is:

| Class                            | When                                                        | What to do                           |
| -------------------------------- | ----------------------------------------------------------- | ------------------------------------ |
| `Newsman::AuthenticationError`   | The token is malformed, the key is wrong, or no such user.  | Check the credentials. Do not retry. |
| `Newsman::AccessDeniedError`     | The key is valid but may not call this operation.           | Use a key with the right rights.     |
| `Newsman::RateLimitError`        | A rate limit was reached.                                   | Wait and retry; see below.           |
| `Newsman::MissingParameterError` | A required parameter was not sent (`parameter` names it).   | Fix the call.                        |
| `Newsman::UnknownOperationError` | NewsMAN does not know the operation.                        | Check the name; update the SDK.      |
| `Newsman::ServerError`           | NewsMAN failed (an internal error, code 500).               | Retry later.                         |
| `Newsman::APIError` itself       | Any other error of an operation.                            | Read `code` and `message`.           |

```ruby
begin
  client.subscriber.save_subscribe(list_id: 12345, email: "john@example.org", ip: "203.0.113.10")
  # subscribed
rescue Newsman::RateLimitError
  # try again in a minute
rescue Newsman::APIError => e
  logger.warn("NewsMAN refused the subscription: #{e.message} " \
              "(code #{e.code}, #{e.operation})") # e.operation is "subscriber.saveSubscribe"
rescue Newsman::Error
  # no usable answer: queue the subscription and try later
end
```

Put the specific classes first: a rate limit is also a `Newsman::APIError`, and Ruby takes the
first `rescue` that matches. An exception that is not from the SDK (from your own code) passes
through as it is.

## What an error carries

Every exception has its `message`; the messages never hold the API key.

| Exception                         | Readers                                                                      |
| --------------------------------- | ---------------------------------------------------------------------------- |
| `APIError` and its subclasses     | `code` (NewsMAN's code), `operation`, `status` (the HTTP status)             |
| `RateLimitError`                  | also `method_limit?`, `client_side?`                                         |
| `MissingParameterError`           | also `parameter`: the missing name, or `nil` when the message does not say  |
| `TransportError`                  | `reason_code`, `timed_out?`, `connection_failed?`, `original` (the error underneath) |
| `InvalidResponseError`            | `operation`, `status`, `body_excerpt` (the first 500 bytes of the answer)    |
| `OAuthError`                      | `error`, `error_description`, `declined_by_user?`                            |
| `ImportInterruptedError`          | `import_ids`, `subscribers_sent`, `cause` (what stopped it)                  |

A `Newsman::TransportError` says what it knows about the failure:

- `timed_out?` is true when the call took longer than the timeout.
- `connection_failed?` is true when the connection could not be made at all, so nothing was
  sent. When it is false the request may have reached NewsMAN: a write may have been done.
- `reason_code` is a short name of the reason: `"DNS"`, `"CONNECT"`, `"TLS"`, `"TIMEOUT"`, or
  `nil` when there is none.

The error underneath (a `SocketError`, a `Net::ReadTimeout`) is kept as `original`, and as
Ruby's `cause`.

```ruby
begin
  client.list.all
rescue Newsman::TransportError => e
  puts e.message, e.reason_code, e.timed_out?, e.connection_failed?
end
```

This one runs as it is, against the testing kit:

```ruby run
require "newsman/sdk"

api = Newsman::Testing::MockAPI.new
api.reply_error(407, "Missing required param email")
api.fail("The request to api.newsman.app failed: no answer within 30 seconds.", timed_out: true)
client = api.client(max_retries: 0)

begin
  client.call("subscriber.getByEmail", list_id: 12345)
rescue Newsman::MissingParameterError => e
  puts e.parameter # email
end

begin
  client.list.all
rescue Newsman::TransportError => e
  puts "#{e.reason_code} #{e.timed_out?}" # TIMEOUT true
end
```

## Error codes

NewsMAN answers every error with HTTP status 400 and a code of its own, so rescue by class or
branch on `code`, not on the HTTP status. The codes of an operation are listed in the comment
of its method, in [the reference](../reference/README.md), by `newsman describe <operation>`,
and in code by `Newsman::Reference.describe(operation)["errors"]`.

```ruby
begin
  client.subscriber.save_subscribe(list_id: 12345, email: "john@example.org", ip: "203.0.113.10")
rescue Newsman::APIError => e
  raise unless e.code == 123

  # 123 on this operation: an email address NewsMAN does not accept
end
```

The same number can mean different things in different operations (403, 404 and 501 are used
both for general errors and for errors of one operation). Read the code together with the
operation. The SDK tells the general ones apart for you: a general error is raised as one of
the subclasses above, anything else as `Newsman::APIError` itself.

The codes that mean the same on every operation are constants of `Newsman::ErrorCode`:
`RATE_LIMIT` (15), `INVALID_AUTHORIZATION_HEADER` (21), `FORBIDDEN` (403), `NOT_FOUND` (404),
`MISSING_PARAM` (407), `INTERNAL_ERROR` (500), `NO_SUCH_USER` (501).

## Rate limits

NewsMAN answers a call past a limit with error code 15. After the account-wide limit is hit,
NewsMAN refuses the account for the next 60 seconds.

The SDK does not repeat such a call by itself. Either rescue `Newsman::RateLimitError` and try
later, or let the SDK wait for the account limit to clear with `wait_on_rate_limit: true` (it
waits 61 seconds, once), or stay under the limits with a rate limiter. Both are in
[Configuration](configuration.md).

`method_limit?` is true when NewsMAN says the limit of one operation was reached (for example
`import.*`), false for the limit of the whole account. `client_side?` is true when the SDK's
own rate limiter refused the call because the wait would have been too long; nothing was sent
in that case, and `status` is 0.

## Never break the page

A subscription form, a checkout or an account page must keep working when NewsMAN does not
answer. Log the error of calls made while a page is built, and carry on. For anything that can
wait, call NewsMAN from a background job (Active Job, Sidekiq) or a scheduled task.

```ruby
def subscribe_quietly(client, email, ip)
  client.with(timeout: 3, max_retries: 0).subscriber.save_subscribe(list_id: 12345, email: email, ip: ip)
rescue Newsman::Error => e
  Rails.logger.error("NewsMAN subscription failed: #{e.message}")
  nil
end
```

The short timeout keeps a slow answer from holding the page.

Next: [Subscribers](subscribers.md)
