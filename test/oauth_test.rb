# frozen_string_literal: true

require_relative "test_helper"
require_relative "../lib/newsman/oauth"

# The OAuth flow: the URL the customer is sent to, the callback, the exchange, the revoke.
class OAuthTest < Minitest::Test
  REDIRECT_URI = "https://myapp.example.org/newsman/callback?shop=1"
  TOKEN_ANSWER = {
    "access_token" => "abc123def456",
    "user_id" => 12_345,
    "api_endpoint" => "https://ssl.newsman.app/api/v2/",
    "lists" => [1000, "1001"],
    "lists_data" => {
      "1000" => { "list_id" => 1000, "name" => "Main", "type" => "newsletter" },
      "1001" => { "name" => "SMS", "type" => "sms" }
    },
    "username" => "ana",
    "firstname" => "Ana",
    "lastname" => "Pop"
  }.freeze
  OAuthError = Newsman::OAuthError
  Token = Newsman::OAuth::Token

  # Stands in for NewsMAN's OAuth server: answers from a queue and notes what was sent.
  class Calls
    attr_reader :requests, :timeouts

    def initialize(answers)
      @answers = answers.dup
      @requests = []
      @timeouts = []
    end

    def call(request, timeout)
      @requests << request
      @timeouts << timeout
      answer = @answers.shift || [500, "nothing queued"]
      raise answer if answer.is_a?(Exception)

      status, body = answer
      Newsman::HTTPResponse.new(status: status, headers: { "content-type" => "application/json" },
                                body: body.is_a?(String) ? body : JSON.generate(body))
    end

    # The form fields of a request, decoded.
    def form(index = 0) = URI.decode_www_form(@requests[index].body).to_h
  end

  def oauth(answers = [], **options)
    calls = Calls.new(answers)
    settings = { client_secret: "s3cret", redirect_uri: REDIRECT_URI, transport: calls }.merge(options)
    [Newsman::OAuth::Client.new(settings.delete(:client_id) { "myapp" }, **settings), calls]
  end

  def query_of(url) = URI.decode_www_form(URI.parse(url).query)

  test "the URL the customer is sent to is built" do
    client, = oauth

    url = client.authorization_url("st4te", { "hint" => "a b'c", "client_id" => "evil" })
    uri = URI.parse(url)

    assert_equal "https://newsman.app/admin/oauth/authorize", "#{uri.scheme}://#{uri.host}#{uri.path}"
    assert_equal [%w[response_type code], %w[client_id myapp], %w[scope api],
                  ["redirect_uri", "https://myapp.example.org/newsman/callback?shop=1"], ["hint", "a b'c"],
                  %w[state st4te]], query_of(url)
    assert_includes uri.query, "redirect_uri=https%3A%2F%2Fmyapp.example.org%2Fnewsman%2Fcallback%3Fshop%3D1"
    assert_includes uri.query, "hint=a%20b%27c"
  end

  test "the authorization URL encodes everything but plain letters and digits" do
    client, = oauth(redirect_uri: "https://myapp.example.org/cb")

    url = client.authorization_url("a!b*c(d)e~f_g-h.i ă", { "state" => "evil", "x y" => "1+1", sym: :bol })

    assert_equal "https://newsman.app/admin/oauth/authorize?response_type=code&client_id=myapp&scope=api" \
                 "&redirect_uri=https%3A%2F%2Fmyapp.example.org%2Fcb" \
                 "&state=a%21b%2Ac%28d%29e~f_g-h.i%20%C4%83&x%20y=1%2B1&sym=bol", url
  end

  test "an empty state is refused" do
    client, = oauth

    ["", nil, 5].each do |state|
      error = assert_raises(Newsman::InvalidArgumentError) { client.authorization_url(state) }

      assert_equal "The OAuth state is empty. Use Newsman::OAuth::Client.generate_state and keep the value in " \
                   "the session.", error.message
    end
    assert_match "extra parameters must be a Hash",
                 assert_raises(Newsman::InvalidArgumentError) { client.authorization_url("st4te", [%w[a b]]) }.message
    assert_match "not valid Unicode text",
                 assert_raises(Newsman::InvalidArgumentError) { client.authorization_url("st4te\xED\xA0\x80") }.message
  end

  test "a random state of 32 hex characters is made" do
    a = Newsman::OAuth::Client.generate_state

    assert_match(/\A[0-9a-f]{32}\z/, a)
    refute_equal a, Newsman::OAuth::Client.generate_state
    assert_equal 50, Array.new(50) { Newsman::OAuth::Client.generate_state }.uniq.length
  end

  # The query parameters of a framework: they have [], and are not a Hash.
  class QueryLike
    def initialize(values) = @values = values
    def [](name) = @values[name]
  end

  # The URL object of a framework: its query is an attribute.
  UrlLike = Struct.new(:query)

  test "the code is read from the callback given in every form" do
    client, = oauth

    {
      "a full URL" => "https://myapp.example.org/newsman/callback?shop=1&code=c0de&state=st4te",
      "a URI" => URI.parse("https://myapp.example.org/cb?code=c0de&state=st4te#x"),
      "a query string" => "code=c0de&state=st4te",
      "a query string as binary" => "code=c0de&state=st4te".b,
      "the last of two values" => "code=other&code=c0de&state=no&state=st4te",
      "a Hash" => { "code" => "c0de", "state" => "st4te" },
      "a Hash with Symbol keys" => { code: "c0de", state: "st4te" },
      "an object with []" => QueryLike.new({ "code" => "c0de", "state" => "st4te" }),
      "a URL object with a query" => UrlLike.new("code=c0de&state=st4te"),
      "a URL object with decoded query parameters" => UrlLike.new(QueryLike.new({ "code" => "c0de",
                                                                                  "state" => "st4te" }))
    }.each do |name, callback|
      assert_equal "c0de", client.code_from_callback(callback, "st4te"), name
    end
  end

  test "a callback is refused when its state is not the expected one" do
    client, = oauth

    {
      "a wrong state" => [{ "code" => "c", "state" => "other" }, "st4te"],
      "a longer state" => [{ "code" => "c", "state" => "st4te-and-more" }, "st4te"],
      "a shorter state" => [{ "code" => "c", "state" => "st4" }, "st4te"],
      "no state" => [{ "code" => "c" }, "st4te"],
      "an empty expected state" => [{ "code" => "c", "state" => "" }, ""],
      "no expected state" => [{ "code" => "c", "state" => "st4te" }, nil],
      "a state that is not text" => [{ "code" => "c", "state" => ["st4te"] }, "st4te"],
      "a state that is not UTF-8" => [{ "code" => "c", "state" => "\xED\xA0\x80" }, "st4te"],
      "an empty last state in a query string" => ["code=c&state=st4te&state=", "st4te"]
    }.each do |name, (query, expected)|
      error = assert_raises(OAuthError, name) { client.code_from_callback(query, expected) }

      assert_equal OAuthError::STATE_MISMATCH, error.error
      assert_equal "state_mismatch: the callback does not belong to this authorization request", error.message
      assert_kind_of Newsman::Error, error
    end
  end

  test "a customer who declined and a callback without a code are reported" do
    client, = oauth

    declined = assert_raises(OAuthError) do
      client.code_from_callback({ "state" => "s", "error" => "access_denied",
                                  "error_description" => "end-user denied authorization" }, "s")
    end

    assert_predicate declined, :declined_by_user?
    assert_equal "access_denied: end-user denied authorization", declined.message
    [{ "state" => "s" }, { "state" => "s", "code" => "" }, { "state" => "s", "code" => ["c0de"] }].each do |query|
      no_code = assert_raises(OAuthError) { client.code_from_callback(query, "s") }

      assert_equal "invalid_request: the callback carries no authorization code", no_code.message
      refute_predicate no_code, :declined_by_user?
    end
    long = assert_raises(OAuthError) do
      client.code_from_callback({ "state" => "s", "error" => "x" * 500, "error_description" => "y" * 500 }, "s")
    end

    assert_equal "x" * 100, long.error
    assert_equal "y" * 300, long.error_description
    assert_equal "x" * 100, assert_raises(OAuthError) {
      client.code_from_callback({ "state" => "s", "error" => "x" * 500 }, "s")
    }.message
    assert_equal "invalid_request", assert_raises(OAuthError) {
      client.code_from_callback({ "state" => "s", "error" => ["a"], "error_description" => 5 }, "s")
    }.message
    # The state is checked first: an error nobody can vouch for is not reported.
    forged = assert_raises(OAuthError) { client.code_from_callback("error=access_denied&state=evil", "s") }

    assert_equal "state_mismatch", forged.error
  end

  test "the code is exchanged for a key" do
    client, calls = oauth([[200, TOKEN_ANSWER]])

    token = client.exchange_code("c0de")

    request = calls.requests[0]

    assert_equal "https://newsman.app/admin/oauth/token", request.url
    assert_equal "POST", request.http_method
    assert_equal({ "Content-Type" => "application/x-www-form-urlencoded", "Accept" => "application/json",
                   "User-Agent" => "newsman-sdk-ruby/#{Newsman::VERSION}" }, request.headers)
    assert_equal [30], calls.timeouts
    assert_equal({ "grant_type" => "authorization_code", "code" => "c0de", "client_id" => "myapp",
                   "redirect_uri" => "https://myapp.example.org/newsman/callback?shop=1",
                   "client_secret" => "s3cret" }, calls.form)
    assert_instance_of Token, token
    assert_equal "abc123def456", token.access_token
    assert_equal "12345", token.user_id
    assert_equal "https://ssl.newsman.app/api/v2/", token.api_endpoint
    assert_equal %w[1000 1001], token.lists
    assert_equal({ "1000" => { "list_id" => "1000", "name" => "Main", "type" => "newsletter" },
                   "1001" => { "list_id" => "1001", "name" => "SMS", "type" => "sms" } }, token.lists_data)
    assert_equal %w[ana Ana Pop], [token.username, token.firstname, token.lastname]
    assert_equal "abc123def456", token.raw["access_token"]
    assert_equal TOKEN_ANSWER, token.raw
  end

  test "the form is written as a browser writes it" do
    client, calls = oauth([[200, TOKEN_ANSWER]], client_secret: "a b~*&=ă+/")

    client.exchange_code("c d")

    assert_equal "grant_type=authorization_code&code=c+d&client_id=myapp" \
                 "&redirect_uri=https%3A%2F%2Fmyapp.example.org%2Fnewsman%2Fcallback%3Fshop%3D1" \
                 "&client_secret=a+b%7E*%26%3D%C4%83%2B%2F", calls.requests[0].body
    assert_equal "a b~*&=ă+/", calls.form["client_secret"].force_encoding(Encoding::UTF_8)
  end

  test "a token gives the settings of a client for the customer account" do
    token = Token.new(TOKEN_ANSWER)
    client = Newsman::Client.new(**token.to_options)

    assert_equal "12345", client.user_id
    assert_equal "https://ssl.newsman.app/api/v2/", client.endpoint
    assert_equal({ user_id: "12345", api_key: "abc123def456", endpoint: "https://ssl.newsman.app/api/v2/" },
                 token.to_options)
    assert_equal({ user_id: "1", api_key: "k" }, Token.new({ "access_token" => "k", "user_id" => 1 }).to_options)
  end

  test "a token gives a ready client" do
    client = Token.new(TOKEN_ANSWER).client
    default = Token.new({ "access_token" => "k", "user_id" => 1 }).client

    assert_instance_of Newsman::Client, client
    assert_equal "https://ssl.newsman.app/api/v2/", client.endpoint
    assert_equal "Bearer 12345-abc123def456", client.build_request("list.all").headers["Authorization"]
    assert_equal "https://api.newsman.app/v2/", default.endpoint
    assert_equal "Bearer 1-k", default.build_request("list.all").headers["Authorization"]
  end

  test "the client of a token takes more settings but not another key" do
    token = Token.new(TOKEN_ANSWER)
    api = FakeAPI.new.reply([{ "list_id" => "1000" }])

    client = token.client(timeout: 5, user_agent_suffix: "MyShop/2.1", transport: api)

    assert_equal 5, client.timeout
    assert_equal [{ "list_id" => "1000" }], client.call("list.all")
    assert_equal "https://ssl.newsman.app/api/v2/list/all", api.last.url
    assert_equal "Bearer 12345-abc123def456", api.last.headers["Authorization"]
    assert api.last.headers["User-Agent"].end_with?(" MyShop/2.1")
    assert_equal "https://api.newsman.app/v2/", token.client(endpoint: "https://api.newsman.app/v2/").endpoint
    %i[token user_id api_key].each do |name|
      error = assert_raises(Newsman::InvalidArgumentError) { token.client(name => "1-other") }

      assert_equal "The client of an OAuth token cannot be given: #{name}.", error.message
    end
    assert_raises(Newsman::InvalidArgumentError) { Token.new({}).client }
  end

  test "the key and the secret are kept out of logs" do
    token = Token.new(TOKEN_ANSWER)
    client, = oauth

    printed = token.inspect + token.to_s + JSON.generate(token.to_h) + token.to_json + format("%s", token) +
              [token].inspect

    refute_includes printed, "abc123def456"
    refute_includes client.inspect + client.to_s + JSON.generate(client.to_h) + [client].inspect, "s3cret"
    assert_equal({ "access_token" => "***", "user_id" => "12345", "api_endpoint" => "https://ssl.newsman.app/api/v2/",
                   "lists" => %w[1000 1001] }, token.to_h)
    assert_equal '#<Newsman::OAuth::Token access_token=*** user_id="12345" ' \
                 'api_endpoint="https://ssl.newsman.app/api/v2/" lists=["1000", "1001"]>', token.inspect
    [token, client].each do |holder|
      assert_match "cannot be dumped", assert_raises(TypeError) { Marshal.dump(holder) }.message
    end
  end

  test "an OAuth client that is printed never shows the client secret" do
    client, = oauth(client_secret: "s3cret-value", redirect_uri: "https://myapp.example.org/cb")

    refute_includes client.inspect, "s3cret-value"
    assert_equal({ "client_id" => "myapp", "client_secret" => "***", "redirect_uri" => "https://myapp.example.org/cb",
                   "base_url" => "https://newsman.app/admin/oauth/" }, client.to_h)
    assert_equal '#<Newsman::OAuth::Client client_id="myapp" client_secret="***" ' \
                 'redirect_uri="https://myapp.example.org/cb" base_url="https://newsman.app/admin/oauth/">',
                 client.inspect
  end

  test "an OAuth client that is printed shows that a public client has no secret" do
    [nil, ""].each do |secret|
      client, = oauth(client_secret: secret)

      assert_nil client.to_h["client_secret"]
      assert_includes client.inspect, "client_secret=nil"
    end
  end

  test "no secret is sent for a client registered without one" do
    [nil, ""].each do |secret|
      client, calls = oauth([[200, TOKEN_ANSWER]], client_secret: secret)

      client.exchange_code("c0de")

      refute calls.form.key?("client_secret")
      refute_includes calls.requests[0].body, "client_secret"
    end
  end

  test "the exchange reports what NewsMAN refused or could not answer" do
    not_oauth = lambda { |status|
      "invalid_response: NewsMAN answered HTTP #{status} with a body that is not an OAuth answer"
    }
    {
      "a refused code" => [[400, { "error" => "invalid_grant", "error_description" => "code expired" }],
                           "invalid_grant: code expired"],
      "a refusal without a reason" => [[400, { "error" => "invalid_client", "error_description" => 5 }],
                                       "invalid_client"],
      "an error with HTTP 200" => [[200, { "error" => "server_error", "access_token" => "k" }], "server_error"],
      "an answer without a key" => [[200, { "user_id" => 1 }], not_oauth.call(200)],
      "an answer without a user id" => [[200, { "access_token" => "k" }], not_oauth.call(200)],
      "a key with another status than 200" => [[201, TOKEN_ANSWER], not_oauth.call(201)],
      "an answer that is not JSON" => [[502, "<html>Bad gateway</html>"], not_oauth.call(502)],
      "an answer that is a list" => [[200, '["access_token", "user_id"]'], not_oauth.call(200)],
      "an answer that is almost JSON" => [[200, '{"access_token": NaN, "user_id": 1}'], not_oauth.call(200)],
      "an empty error" => [[400, { "error" => "" }], not_oauth.call(400)]
    }.each do |name, (answer, message)|
      client, calls = oauth([answer])

      error = assert_raises(OAuthError, name) { client.exchange_code("c0de") }

      assert_equal message, error.message, name
      refute_includes "#{error.inspect}#{error.message}#{error.error_description}", "s3cret"
      assert_equal 1, calls.requests.length
    end
  end

  test "a redirect is reported and never followed" do
    client, calls = oauth([[302, ""], [200, TOKEN_ANSWER]])

    error = assert_raises(OAuthError) { client.exchange_code("c0de") }

    assert_equal OAuthError::INVALID_RESPONSE, error.error
    assert_equal "invalid_response: NewsMAN answered HTTP 302 with a body that is not an OAuth answer", error.message
    assert_equal 1, calls.requests.length
  end

  test "a key is revoked" do
    client, calls = oauth([[200, {}], [400, { "error" => "invalid_token" }],
                           [400, { "error" => "unsupported_token_type", "error_description" => "mobile key" }],
                           [200, "not json"], [500, "<html>"]])

    assert client.revoke("abc")
    assert_equal "https://newsman.app/admin/oauth/revoke", calls.requests[0].url
    assert_equal "POST", calls.requests[0].http_method
    assert_equal "token=abc", calls.requests[0].body
    refute client.revoke("abc")
    refused = assert_raises(OAuthError) { client.revoke("abc") }

    assert_equal "unsupported_token_type", refused.error
    assert_equal "unsupported_token_type: mobile key", refused.message
    assert client.revoke("abc")
    broken = assert_raises(OAuthError) { client.revoke("abc-key") }

    assert_equal "invalid_response: NewsMAN answered HTTP 500 with a body that is not an OAuth answer", broken.message
    refute_includes broken.inspect, "abc-key"
    assert_equal 5, calls.requests.length
  end

  test "a network failure is reported as a transport error and not tried again" do
    failure = Newsman::TransportError.new("The request to newsman.app failed: connection reset.",
                                          reason_code: "CONNECT")
    client, calls = oauth([failure, failure])

    [-> { client.exchange_code("c0de") }, -> { client.revoke("abc") }].each do |call|
      error = assert_raises(Newsman::TransportError, &call)

      assert_same failure, error
    end
    # Neither call is tried again: the code may have been used.
    assert_equal 2, calls.requests.length
  end

  test "an error of a transport of its own is reported as a transport error" do
    client, = oauth([Errno::ECONNRESET.new])

    error = assert_raises(Newsman::TransportError) { client.exchange_code("c0de") }

    assert_kind_of Errno::ECONNRESET, error.original
    assert error.message.start_with?("The request to newsman.app failed: ")
    refute_includes error.message, "s3cret"
  end

  test "the client gives up after its timeout" do
    timeout = Newsman::TransportError.new("The request to newsman.app failed: no answer within 3 s.",
                                          reason_code: "TIMEOUT", timed_out: true)
    client, calls = oauth([timeout], timeout: 3)

    error = assert_raises(Newsman::TransportError) { client.exchange_code("abc") }

    assert_equal [3], calls.timeouts
    assert_predicate error, :timed_out?
  end

  test "the settings are refused" do
    {
      { client_id: " " } => "client id is empty",
      { client_id: "" } => "client id is empty",
      { client_id: nil } => "client id is empty",
      { client_secret: 5 } => "client secret must be text",
      { redirect_uri: "/callback" } => "callback URL must be",
      { redirect_uri: "ftp://x.example.org/cb" } => "callback URL must be",
      { redirect_uri: "https://" } => "callback URL must be",
      { redirect_uri: "https://x.example.org:port/cb" } => "callback URL must be",
      { redirect_uri: nil } => "callback URL must be",
      { base_url: "http://newsman.app/admin/oauth/" } => "base URL must be",
      { base_url: "https://newsman.app/oauth?x=1" } => "base URL must be",
      { base_url: "https://newsman.app/oauth#x" } => "base URL must be",
      { base_url: "https://newsman.app/oauth/\n" } => "base URL must be",
      { base_url: "https://new sman.app/oauth/" } => "base URL must be",
      { base_url: "https://" } => "base URL must be",
      { base_url: 5 } => "base URL must be",
      { timeout: 0 } => "timeout must be greater than zero",
      { timeout: -1 } => "timeout must be greater than zero",
      { timeout: Float::NAN } => "timeout must be greater than zero",
      { timeout: Float::INFINITY } => "timeout must be greater than zero",
      { timeout: "30" } => "timeout must be greater than zero",
      { timeout: true } => "timeout must be greater than zero",
      { transport: Object.new } => "transport must have"
    }.each do |change, message|
      error = assert_raises(Newsman::InvalidArgumentError, change.inspect) { oauth(**change) }

      assert_includes error.message, message
    end
  end

  test "the settings can be read and not changed" do
    client, = oauth(redirect_uri: "http://localhost:8000/cb")

    assert_equal "myapp", client.client_id
    assert_equal "http://localhost:8000/cb", client.redirect_uri
    assert_equal "https://newsman.app/admin/oauth/", client.base_url
    assert_equal Newsman::OAuth::DEFAULT_BASE_URL, client.base_url
    assert_predicate client, :frozen?
    refute_respond_to client, :client_secret
    %i[client_id= redirect_uri= base_url=].each { |name| refute_respond_to client, name }
  end

  test "another base URL is used with or without the last slash" do
    ["https://staging.newsman.app/admin/oauth", "https://staging.newsman.app/admin/oauth/",
     "https://staging.newsman.app/admin/oauth//"].each do |base_url|
      client, calls = oauth([[200, TOKEN_ANSWER]], base_url: base_url)
      client.exchange_code("c")

      assert_equal "https://staging.newsman.app/admin/oauth/", client.base_url
      assert_equal "https://staging.newsman.app/admin/oauth/token", calls.requests[0].url
      assert client.authorization_url("s").start_with?("https://staging.newsman.app/admin/oauth/authorize?")
    end
  end

  test "the callback is read from a full address a bare query string or a Hash" do
    client, = oauth(redirect_uri: "https://myapp.example.org/newsman/callback")

    assert_equal "abc",
                 client.code_from_callback("https://myapp.example.org/newsman/callback?code=abc&state=xyz#top", "xyz")
    assert_equal "abc", client.code_from_callback("/newsman/callback?code=abc&state=xyz", "xyz")
    assert_equal "abc", client.code_from_callback("code=abc&state=xyz", "xyz")
    assert_equal "a b+c d", client.code_from_callback("code=a%20b%2Bc+d&state=x%26y", "x&y")
    assert_equal "abc", client.code_from_callback({ "code" => "abc", "state" => "xyz" }, "xyz")
  end

  test "what is no callback at all is refused as a callback without state" do
    client, = oauth

    ["/newsman/callback", "", nil, 42, Hash, UrlLike.new(nil), UrlLike.new(5), "\xff".b, [1]].each do |callback|
      error = assert_raises(OAuthError, callback.inspect) { client.code_from_callback(callback, "xyz") }

      assert_equal "state_mismatch", error.error
    end
  end

  test "an empty code or key is refused before anything is sent" do
    client, calls = oauth([[200, TOKEN_ANSWER]])

    ["", nil, 5].each do |empty|
      error = assert_raises(Newsman::InvalidArgumentError) { client.exchange_code(empty) }

      assert_equal "The authorization code is empty.", error.message
      error = assert_raises(Newsman::InvalidArgumentError) { client.revoke(empty) }

      assert_equal "The key to revoke is empty.", error.message
    end
    broken = assert_raises(Newsman::InvalidArgumentError) { client.revoke("key-\xED\xA0\x80") }

    assert_equal "A value sent to NewsMAN is not valid Unicode text.", broken.message
    assert_nil broken.cause
    assert_empty calls.requests
  end

  test "the client makes its calls with the transport of the SDK by default" do
    client = Newsman::OAuth::Client.new("myapp", redirect_uri: REDIRECT_URI)

    assert_instance_of Newsman::NetHTTPTransport, client.instance_variable_get(:@transport)
  end

  test "a token reads what NewsMAN sent whatever its shape" do
    token = Token.new({
                        "access_token" => 12_345, "user_id" => 12_345.0, "api_endpoint" => 5,
                        "lists" => [1000, "1001", nil, "", true, 1002.0, { "a" => 1 }],
                        "lists_data" => [{ "list_id" => 1000, "name" => "Main", "type" => "newsletter" },
                                         { "name" => 7 }, "junk"],
                        "username" => nil, "firstname" => ["Ana"], "lastname" => true
                      })
    empty = Token.new({ "access_token" => nil, "user_id" => nil, "lists" => "1000", "lists_data" => 5 })

    assert_equal "12345", token.access_token
    assert_equal "12345", token.user_id
    assert_equal "", token.api_endpoint
    assert_equal %w[1000 1001 1002], token.lists
    assert_equal({ "1000" => { "list_id" => "1000", "name" => "Main", "type" => "newsletter" },
                   "1" => { "list_id" => "1", "name" => "7", "type" => "" } }, token.lists_data)
    assert_equal ["", "", ""], [token.username, token.firstname, token.lastname]
    assert_equal ["", "", [], {}], [empty.access_token, empty.user_id, empty.lists, empty.lists_data]
    assert_match "token answer must be a Hash", assert_raises(Newsman::InvalidArgumentError) { Token.new(nil) }.message
    assert_equal "k", Token.new({ access_token: "k", user_id: 1 }).access_token
  end

  test "a token cannot be changed and does not follow what it was made from" do
    answer = JSON.parse(JSON.generate(TOKEN_ANSWER))
    token = Token.new(answer)
    answer["access_token"] = "other"
    token.raw["access_token"] = "other"
    token.lists_data["1000"]["name"] = "Other"

    assert_equal "abc123def456", token.access_token
    assert_equal "abc123def456", token.raw["access_token"]
    assert_equal "Main", token.lists_data["1000"]["name"]
    assert_predicate token, :frozen?
    assert_predicate token.lists, :frozen?
    assert_raises(FrozenError) { token.instance_variable_set(:@user_id, "other") }
    %i[access_token= user_id= api_endpoint= lists=].each { |name| refute_respond_to token, name }
  end
end
