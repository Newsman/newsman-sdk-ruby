# OAuth: connecting a customer's account

When your application works with the NewsMAN accounts of your customers, do not ask them to
copy an API key. Send them to NewsMAN, where they approve your application and choose the
lists it may use; your application then receives a key for their account.

You need a **client id** (and usually a **client secret**) for your application. NewsMAN issues
them by hand, for each application, together with the callback URL you register: the address of
your application that NewsMAN sends the customer back to.

`Newsman::OAuth::Client` runs the flow:

```ruby
# config/initializers/newsman.rb
NEWSMAN_OAUTH = Newsman::OAuth::Client.new(
  "my-app",
  redirect_uri: "https://my-app.example.org/newsman/callback",
  client_secret: ENV.fetch("NEWSMAN_OAUTH_SECRET")
)
```

`ENV.fetch("NEWSMAN_OAUTH_SECRET")` reads an environment variable: a named value the system
hands to a program when it starts. The client secret is kept there so that it is not written in
the code. All of this runs on your server: the client secret must never reach a browser. The
OAuth client keeps it out of `inspect`, `to_s`, `to_h` and every error message, refuses to be
written with `Marshal`, and is safe for use by many threads at once. Make it once (in a Rails
initializer, for example) and share it.

| Argument          | Meaning                                                                  |
| ----------------- | ------------------------------------------------------------------------ |
| `client_id`       | Required; the first argument                                             |
| `redirect_uri:`   | Required: the callback URL, the same to start the flow and to finish it  |
| `client_secret:`  | Leave it out for a client that was registered without one                |
| `base_url:`       | NewsMAN's OAuth address. Default `https://newsman.app/admin/oauth/`      |
| `timeout:`        | Seconds one HTTP call may take. Default 30                               |
| `transport:`      | What makes the HTTP calls, as for `Newsman::Client` (proxies, certificates, tests) |

A setting that cannot be used raises `Newsman::InvalidArgumentError`.

## 1. Send the customer to NewsMAN

In a Rails controller:

```ruby
def connect
  state = Newsman::OAuth::Client.generate_state
  session[:newsman_state] = state
  redirect_to NEWSMAN_OAUTH.authorization_url(state), allow_other_host: true
end
```

`Newsman::OAuth::Client.generate_state` gives a random value. It travels to NewsMAN and comes
back with the callback, which is how step 2 knows that the callback answers the request you
started. The session is whatever your application keeps on the server for one visitor between
two requests.

`authorization_url` raises `Newsman::InvalidArgumentError` when the state is empty. The second
argument takes more query parameters, when NewsMAN asked you to send some:
`NEWSMAN_OAUTH.authorization_url(state, { "name" => "value" })`.

## 2. The callback

NewsMAN sends the browser of the customer to your callback URL, with the answer in the query
string (the part of the URL after `?`).

```ruby
def callback
  code = NEWSMAN_OAUTH.code_from_callback(params, session.delete(:newsman_state))
  token = NEWSMAN_OAUTH.exchange_code(code)
  current_shop.update!(
    newsman_user_id: token.user_id,
    newsman_api_key: token.access_token, # the API key: store it encrypted
    newsman_endpoint: token.api_endpoint,
    newsman_lists: token.lists # the ids of the lists the key may use
  )
  redirect_to settings_path, notice: "NewsMAN is connected."
rescue Newsman::OAuthError => e
  # The customer pressed "decline": not an error.
  return redirect_to(settings_path) if e.declined_by_user?

  redirect_to settings_path, alert: "NewsMAN could not be connected (#{e.error})."
end
```

The same with Sinatra:

```ruby
get "/newsman/callback" do
  code = settings.newsman_oauth.code_from_callback(request.url, session.delete(:newsman_state))
  token = settings.newsman_oauth.exchange_code(code)
  Shop.connect(token.user_id, token.access_token, token.api_endpoint)
  redirect "/settings"
rescue Newsman::OAuthError => e
  redirect "/settings" if e.declined_by_user?
  halt 400, "NewsMAN could not be connected (#{e.error})."
end
```

- `code_from_callback` takes the full URL of the callback, its query string, a `URI`, or its
  query parameters (a Hash, or any object with `[]` such as Rails' `params`). It checks that
  the callback belongs to the request you started (the `state`); never skip it. An empty
  expected state (the session expired, or the flow was not started here) is refused like a
  wrong one.
- Exchange the code as soon as it arrives, and once: a code lives five hours, and NewsMAN
  answers every exchange of the same code with another new key. `exchange_code` never repeats
  the call. A key your application did not store stays valid in the customer's account, and
  whoever reads a callback URL within those hours can get a key: keep callback URLs out of
  logs (Rails: add `code` to `config.filter_parameters`).
- The key does not expire. It stops working when the customer deletes it in their account or
  your application revokes it.
- `token.client` gives a `Newsman::Client` for the account at once, at the endpoint the
  exchange returned. It takes the other settings of a client: `token.client(timeout: 10)`.

### What the token holds

| Method                              | Meaning                                                      |
| ----------------------------------- | ------------------------------------------------------------ |
| `access_token`                      | The API key of the customer's account                        |
| `user_id`                           | The user id of the account; store it together with the key   |
| `api_endpoint`                      | The API base URL of the account; store it too                |
| `lists`                             | The ids of the lists the key may work with (Strings)         |
| `lists_data`                        | List id => `{"list_id", "name", "type"}`; may be empty       |
| `username`, `firstname`, `lastname` | These fields of NewsMAN's answer; `""` when it sent none     |
| `raw`                               | The whole answer of NewsMAN, the key included (a copy)       |
| `to_options`                        | `user_id:`, `api_key:` and `endpoint:` for `Newsman::Client.new` |
| `client(**settings)`                | A client for the account: `client = token.client`            |

Store the API endpoint because it may differ from the default one. `lists_data` may be empty:
rely on `lists`.

The key is kept out of `inspect`, `to_s`, `to_h` and `to_json`, which show it masked, and a
token cannot be written with `Marshal`. Read `access_token` to store it.

Later, make the client for a customer from what you stored:

```ruby
def newsman_client_for(shop)
  settings = { user_id: shop.newsman_user_id, api_key: shop.newsman_api_key }
  # NewsMAN may have given no endpoint: then the default one.
  settings[:endpoint] = shop.newsman_endpoint if shop.newsman_endpoint.present?
  Newsman::Client.new(**settings)
end
```

The flow can be tried without a network: the authorization URL is made on your side, and a
token can be read from an answer of your own.

```ruby run
require "newsman/sdk"

oauth = Newsman::OAuth::Client.new("my-app", redirect_uri: "https://my-app.example.org/newsman/callback")
url = oauth.authorization_url("abc123")
puts url # https://newsman.app/admin/oauth/authorize?...&state=abc123

token = Newsman::OAuth::Token.new(
  "access_token" => "0123456789abcdef", "user_id" => "54321",
  "api_endpoint" => "https://api.newsman.app/v2/", "lists" => [12345]
)
puts token.lists.inspect # ["12345"]
puts token.inspect       # the key is masked
client = token.client
puts client.user_id      # 54321
```

### When it fails

`code_from_callback`, `exchange_code` and `revoke` raise a `Newsman::OAuthError` when the flow
fails. Its `error` says what went wrong and `error_description` holds the text that came with
it, if any. The constants of `Newsman::OAuthError` hold the values:

| `error`            | Constant                       | Meaning                                                    |
| ------------------ | ------------------------------ | ---------------------------------------------------------- |
| `access_denied`    | `ACCESS_DENIED`                | The customer did not approve, or cannot approve yet        |
| `missing_lists`    | `MISSING_LISTS`                | There is no list the customer can grant access to          |
| `server_error`     | `SERVER_ERROR`                 | NewsMAN could not complete the step; nothing was stored, try it again |
| `invalid_grant`    | `INVALID_GRANT`                | The code is unknown, older than five hours, or its grant is gone |
| `invalid_client`   | `INVALID_CLIENT`               | The client secret is missing or wrong, or the code is another client's |
| `invalid_request`  | `INVALID_REQUEST`              | Also set by the SDK when the callback carries no code      |
| `state_mismatch`   | `STATE_MISMATCH`               | Set by the SDK: the `state` of the callback is not the one you kept |
| `invalid_response` | `INVALID_RESPONSE`             | Set by the SDK: the answer of NewsMAN could not be read    |

After `invalid_grant`, run the flow again from step 1. The constants also name
`UNSUPPORTED_GRANT_TYPE`, `REDIRECT_URI_MISMATCH`, `INVALID_TOKEN` and
`UNSUPPORTED_TOKEN_TYPE`.

`declined_by_user?` is true when the customer pressed the decline button, which is a normal
outcome. When no HTTP answer arrives at all, `exchange_code` and `revoke` raise a
`Newsman::TransportError` instead. Both error classes include `Newsman::Error`, so
`rescue Newsman::Error` catches them all.

## 3. When the customer disconnects

```ruby
def disconnect
  revoked_now = NEWSMAN_OAUTH.revoke(current_shop.newsman_api_key)
  # false: it was revoked already, or is not known: nothing more to do
  Rails.logger.info("NewsMAN key was already revoked") unless revoked_now
  current_shop.update!(newsman_api_key: nil)
  redirect_to settings_path
end
```

`revoke` returns false when the key was already revoked or is not known, which is fine. It
raises a `Newsman::OAuthError` when the key cannot be revoked here, for example with the error
`unsupported_token_type` for a key that belongs to the NewsMAN mobile app.

Next: [The command line tool](cli.md)
