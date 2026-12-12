# API reference

Generated from the NewsMAN API description by `tools/genref.rb` (`rake docs`); do not edit
by hand. 212 operations in 17 namespaces.

Each operation shows its call, its keywords, its answer and the error codes NewsMAN
documents for it.

- The heading is the name of the API (`subscriber.saveSubscribe`); the call under it is
  the Ruby method (`client.subscriber.save_subscribe`).
- The call shows the required keywords only. The keywords have the names of the API
  parameters.
- An optional keyword left out is not sent; `nil` sends null. `Newsman::NOT_GIVEN` is
  the same as leaving the keyword out.
- A parameter the API wants sent even when it is empty is shown as "no, null when left
  out": the SDK sends null for it when the keyword is left out.
- "Type" is what the keyword takes. A `Time` is written as NewsMAN's dates
  (`"2026-01-31 09:30:00"`); Hash keys may be Strings or Symbols.
- "Effect" is how the SDK classifies the operation: `read` changes nothing, `write`
  changes data, `send` makes NewsMAN deliver messages to people, `delete` removes
  something. The command line tool and the MCP server ask for confirmation before `send`
  and `delete`.
- "Seen in practice" is what the API was seen to do where NewsMAN's own reference does
  not say.
- Every method returns the decoded JSON answer: a Hash (String keys), an Array, a
  String, an Integer, a Float, true, false or nil. The `..._csv` methods return the CSV
  text. A refusal raises a `Newsman::APIError`.

The same text is available in a program (`Newsman::Reference.describe("subscriber.saveSubscribe")`),
in the YARD comment of every method and in the terminal (`newsman describe <operation>`).

| Namespace | In Ruby | Operations |
|---|---|---|
| [abtest](abtest.md) | `client.abtest` | 7 |
| [automation](automation.md) | `client.automation` | 4 |
| [coupons](coupons.md) | `client.coupons` | 10 |
| [download](download.md) | `client.download` | 13 |
| [draft](draft.md) | `client.draft` | 2 |
| [feeds](feeds.md) | `client.feeds` | 19 |
| [import](import.md) | `client.import` | 5 |
| [integration](integration.md) | `client.integration` | 3 |
| [list](list.md) | `client.list` | 17 |
| [newsletter](newsletter.md) | `client.newsletter` | 23 |
| [remarketing](remarketing.md) | `client.remarketing` | 6 |
| [segment](segment.md) | `client.segment` | 14 |
| [sms](sms.md) | `client.sms` | 27 |
| [subscriber](subscriber.md) | `client.subscriber` | 24 |
| [transactional](transactional.md) | `client.transactional` | 18 |
| [webhook](webhook.md) | `client.webhook` | 3 |
| [whatsapp](whatsapp.md) | `client.whatsapp` | 17 |

The full API documentation is at <https://api.newsman.app/docs/en>.
