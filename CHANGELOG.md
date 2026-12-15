# Changelog

All notable changes to this gem are written here. The format follows
[Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the versions follow
[Semantic Versioning](https://semver.org/spec/v2.0.0.html); see "Versions" in the
[README](README.md) for what that covers.

## 1.1.0 - 2026-12-15

Follows the current NewsMAN API description (218 operations).

### Added

- `list.getSubscriberTags`: the names of the tags saved for the subscribers of a list. The API
  did not answer it yet when this version came out (see its note in the reference).
- `whatsapp.sendAudio`, `whatsapp.sendDocument`, `whatsapp.sendImage`, `whatsapp.sendSticker`
  and `whatsapp.sendVideo`.
- `webhook.setListWebhook` takes the optional `webhook_whatsapp_url`,
  `webhook_whatsapp_secret` and `webhook_secret` (deprecated by NewsMAN);
  `webhook.getListWebhook` returns them.

### Changed

- `remarketing.saveOrders` and `remarketing.saveOrdersFromXML` now have a rate limit: 30
  calls a minute together. The client-side rate limiter follows it.
- The answers of `integration.getIntegrationMapping` and `integration.getListIntegrationSetup`
  describe the `object` setting type and `metadata`.
- The reference lists the errors NewsMAN added to several operations, such as code 124 for a
  tag name that starts with `tag_`.

## 1.0.0 - 2026-12-12

First version.

### Added

- Client for the NewsMAN API V2 with one method for each of the 212 operations in 17
  namespaces, generated from the API description; GET and POST as the API documents them.
  Runs on Ruby 3.3 and newer; no runtime dependency.
- Keyword arguments named as the API: required parameters are required keywords, optional ones
  left out (`Newsman::NOT_GIVEN`) are not sent, `nil` is sent as null. Answers are plain Ruby
  values from `JSON.parse`. `client.call` and `client.call_csv` by the API names;
  `client.build_request` shows a request without sending it. RBS signatures in `sig/`.
- Settings: timeout, retries that never repeat an action, waiting on the rate limit, a
  client-side rate limiter that threads and clients can share (`MemoryRateLimiter`, and
  `SlidingWindow` and `RateLimitError.client_side` for one over a shared store),
  `Newsman.retryable?` (the retry rule of the client, for job queues), logging to any logger that never gets the
  token or the parameters, your own transport (`NetHTTPTransport` with `configure:`), proxies
  from the environment. `client.with` gives a copy of a client with other settings. A client
  is safe for use by many threads at once.
- Exceptions for each kind of failure, all including `Newsman::Error`: `APIError` with
  NewsMAN's code and its subclasses (`RateLimitError`, `AuthenticationError`,
  `AccessDeniedError`, `MissingParameterError`, `UnknownOperationError`, `ServerError`),
  `TransportError`, `InvalidResponseError`, `InvalidArgumentError` (also an `ArgumentError`),
  `ImportInterruptedError`.
- Protection of text values that the API would otherwise read as JSON. `Time` and `Date`
  values are accepted as parameters and written as NewsMAN's dates.
- Paging over the paged operations, whatever their style (`client.paginate`), as an
  Enumerator; CSV answers of the operations that offer them (`..._csv` methods).
- Helpers: subscriber import in batches from any Enumerable (an import that stops part-way
  reports the imports already queued), order synchronisation, CSV download as rows or to a
  file, a CSV reader and writer (`Newsman::CSVText`).
- Builders: transactional email and mailer (Cc and `Email.to_and_cc`, reply-to with a name,
  attachments, inline images, stored templates, MIME messages and `Mail::Message` objects sent
  as they are), remarketing order with exact amounts (`BigDecimal`) and `Time` dates. The
  mailer also tells what became of a send (`status`: sent, viewed, bounced, rejected).
- `Newsman::OAuth` for connecting a customer's account; `Newsman::Webhook` with a Rack app and
  readers for Rack requests, forms and bodies; `Newsman::TrackingScript` for the remarketing
  script of server-made pages.
- `Newsman::Testing::MockAPI`: a stand-in for the API for the tests of an application.
- `Newsman::Reference`: the texts of every operation as data.
- Command line tool `newsman` with profiles, a read-only mode, a dry run and confirmation
  before operations that send or delete; the same commands, options, exit codes and profile
  file as the tools of the other NewsMAN SDKs.
- For AI agents: an MCP server (`newsman mcp`, `Newsman::MCP::Server`) with four tools (list,
  describe, read, write) and the same safety settings as the command line tool; the same four
  tools for an agent written in Ruby (`Newsman::Agent::Tools`); `AGENTS.md` and `llms.txt` for
  agents that write code with the SDK.
- Documentation: a guide (`docs/guide`) and a reference page per API namespace
  (`docs/reference`).
