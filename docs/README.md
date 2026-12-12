# NewsMAN SDK for Ruby - documentation

## Guide

1. [Getting started](guide/getting-started.md): install, credentials, the first call, answers
2. [Configuration](guide/configuration.md): timeouts, retries, rate limits, logging, your own transport
3. [Errors](guide/errors.md): the exception classes, `rescue Newsman::Error`, what to do with each
4. [Subscribers](guide/subscribers.md): subscribe, confirm, unsubscribe, look up, import, export
5. [Messages](guide/messages.md): transactional email, SMS, WhatsApp
6. [Ecommerce](guide/ecommerce.md): orders, order status, the tracking script
7. [Webhooks](guide/webhooks.md): receive what NewsMAN reports, with a Rack app
8. [OAuth](guide/oauth.md): connect a customer's account without asking for a key
9. [Command line](guide/cli.md): the `newsman` tool
10. [AI agents](guide/ai-agents.md): the MCP server, the agent tools and the notes for agents
11. [Testing your code](guide/testing.md): without the network, with `Newsman::Testing::MockAPI`
12. [Concurrency](guide/concurrency.md): one client for all the threads, Puma, Sidekiq, forking servers
13. [Data work](guide/data-work.md): large imports, exports and CSV downloads, paging, order history, scheduled jobs
14. [Where it runs](guide/ruby.md): Ruby versions, how the API reads in Ruby, the network, proxies, processes

## Reference

[One page per API namespace](reference/README.md), generated from the API description: every
operation with its call, its keywords, its answer and its errors.

The same text is in the YARD comments of the generated methods, and in the terminal with
`newsman describe <operation>`.

The full API documentation is at <https://api.newsman.app/docs/en>.
