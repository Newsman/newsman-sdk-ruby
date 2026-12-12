# frozen_string_literal: true

require_relative "core_support"

# The settings of a client: what is accepted, the defaults, and where the token never shows.
class ConfigTest < Minitest::Test
  include CoreClient

  TOKEN = "12345-abcdef0123456789abcdef0123456789"
  SECRET = TOKEN.split("-", 2).last

  def make(token = TOKEN, **) = Newsman::Client.new(token, **)

  def refused(**settings, &)
    assert_raises(Newsman::InvalidArgumentError) { block_given? ? yield : make(**settings) }.message
  end

  # -- the token ------------------------------------------------------------------------------

  test "refuses the bad token" do
    ["", "abc", "12345", "12345-", "-abc", "12345-ab cd", "x12345-abc", "12345-abc-def!", "12345-ab\ncd",
     "١٢٣٤٥-abc", "12345-clé"].each do |token|
      assert_match "numeric user id and the API key", refused { make(token) }, token.inspect
    end
  end

  test "trims the token" do
    assert_equal "12345", make("  #{TOKEN}\n").user_id
  end

  test "builds the token from the user id and the api key" do
    assert_equal "12", Newsman::Client.new(user_id: 12, api_key: " abc ").user_id
    assert_equal "12", Newsman::Client.new(user_id: " 12 ", api_key: "abc").user_id
  end

  test "refuses the token together with the user id and the api key" do
    assert_match("not both", refused { Newsman::Client.new(TOKEN, user_id: 7, api_key: "other") })
  end

  test "asks for a token or for the user id and the key" do
    [[nil, {}], [nil, { user_id: 1 }], [nil, { api_key: "abc" }], [12_345, {}],
     [:"12345-abc", {}]].each do |token, rest|
      assert_match("Give the NewsMAN authorization token", refused { Newsman::Client.new(token, **rest) })
    end
  end

  test "takes the user id from the token" do
    assert_equal "12345", make.user_id
  end

  # -- the endpoint ---------------------------------------------------------------------------

  test "gives the endpoint a trailing slash" do
    assert_equal "https://api.example.test/v2/", make(endpoint: "https://api.example.test/v2").endpoint
    assert_equal "https://api.example.test/v2/", make(endpoint: "https://api.example.test/v2///").endpoint
    assert_equal "https://api.example.test/v2/", make(endpoint: "  https://api.example.test/v2/\n").endpoint
    assert_equal "https://api.newsman.app/v2/", make.endpoint
  end

  test "allows the http endpoint on a loopback host" do
    ["http://localhost:8080/v2", "http://127.0.0.1/v2/", "http://[::1]:9000/"].each do |endpoint|
      assert_match %r{\Ahttp://}, make(endpoint: endpoint).endpoint
    end
  end

  test "refuses the bad endpoint" do
    ["api.newsman.app/v2", "ftp://api.newsman.app/v2", "http://api.newsman.app/v2", "http://localhost.example.test/v2",
     "https://user:secret@api.newsman.app/v2", "https://user@api.newsman.app/v2", "https://api.newsman.app/v2?x=1",
     "https://api.newsman.app/v2#top", "https://api.newsman.app:99999/v2", "https://api.newsman.app/v 2",
     "https://api.newsman.app/v2\x00", "https:///v2", "", 5, nil].each do |endpoint|
      assert_match "The NewsMAN API endpoint must", refused(endpoint: endpoint), endpoint.inspect
    end
  end

  test "says why an http endpoint is refused" do
    assert_match "would travel unencrypted over http", refused(endpoint: "http://api.newsman.app/v2")
  end

  # -- the other settings ---------------------------------------------------------------------

  test "checks the numbers" do
    assert_match "The timeout must be greater than zero", refused(timeout: 0)
    assert_match "The timeout must be greater than zero", refused(timeout: -5)
    assert_match "zero or more", refused(max_retries: -1)
    assert_match "zero or more", refused(max_retries: 1.5)
    assert_match "The retry delay cannot be negative", refused(retry_delay: -1)
    assert_match "must not contain control characters", refused(user_agent_suffix: "a\nb")
  end

  test "refuses a setting of the wrong kind and does not convert it" do
    [{ timeout: "5" }, { timeout: true }, { timeout: Float::NAN }, { timeout: Float::INFINITY },
     { retry_delay: "100" }, { retry_delay: true }, { retry_delay: Float::NAN }, { retry_delay: Float::INFINITY },
     { max_retries: "2" }, { max_retries: true }, { max_retries: 2.0 },
     { user_agent_suffix: 5 }, { user_agent_suffix: "Magazin/2.1 (București)" }].each do |settings|
      assert_raises(Newsman::InvalidArgumentError, settings.inspect) { make(**settings) }
    end
  end

  test "has the documented defaults" do
    client = make

    # Seconds, not milliseconds.
    assert_equal 30, client.timeout
    assert_equal 2, client.max_retries
    assert_in_delta 0.5, client.retry_delay
    assert_predicate client, :text_protection?
    refute_predicate client, :wait_on_rate_limit?
    assert_nil client.rate_limiter
    assert_nil client.user_agent_suffix
  end

  test "keeps the switches as booleans" do
    client = make(text_protection: nil, wait_on_rate_limit: 1)

    assert_same false, client.text_protection?
    assert_same true, client.wait_on_rate_limit?
  end

  test "cannot be changed but gives a copy with some settings changed" do
    limiter = Newsman::MemoryRateLimiter.new
    client = make(endpoint: "http://localhost:8377/v2", user_agent_suffix: "MyShop/2.1", timeout: 7)

    refute_respond_to client, :timeout=
    changed = client.with(timeout: 120, max_retries: 0, rate_limiter: limiter)

    refute_same client, changed
    assert_equal [120, 0, limiter], [changed.timeout, changed.max_retries, changed.rate_limiter]
    assert_equal ["12345", "http://localhost:8377/v2/", "MyShop/2.1"],
                 [changed.user_id, changed.endpoint, changed.user_agent_suffix]
    assert_equal [7, 2, nil], [client.timeout, client.max_retries, client.rate_limiter]
  end

  test "checks the settings of a copy" do
    assert_match("greater than zero", refused { make.with(timeout: 0) })
    error = assert_raises(::ArgumentError) { make.with(color: "red") }
    assert_equal "unknown keyword: :color", error.message
  end

  test "keeps the token out of what is printed and of json" do
    client = make
    require "pp"

    [client.inspect, client.to_s, client.pretty_inspect, JSON.generate([client.to_s]),
     client.with(timeout: 5).inspect].each do |text|
      refute_includes text, SECRET
    end
    # The client still has it for the Authorization header.
    assert_equal "Bearer #{TOKEN}", client.build_request("list.all").headers["Authorization"]
    refute_includes client.build_request("list.all").inspect, SECRET
  end

  test "cannot be marshalled with the key" do
    error = assert_raises(TypeError) { Marshal.dump(make) }
    refute_includes error.message, SECRET
  end

  test "keeps the token out of the error of a bad token" do
    error = assert_raises(Newsman::InvalidArgumentError) { make("12345-secret key") }

    refute_includes error.message, "secret"
    refute_includes error.inspect, "secret"
  end

  test "a refused setting is also an argument error" do
    assert_raises(::ArgumentError) { make("abc") }
    assert_kind_of Newsman::Error, assert_raises(::ArgumentError) { make("abc") }
  end

  test "names the sdk ruby and the suffix in the user agent" do
    client = make(user_agent_suffix: " MyShop/2.1 ")

    assert_equal "MyShop/2.1", client.user_agent_suffix
    assert_equal "newsman-sdk-ruby/#{Newsman::VERSION} ruby/#{RUBY_VERSION} MyShop/2.1", client.user_agent
    assert_match %r{\Anewsman-sdk-ruby/\S+ ruby/\d+\.\d+\.\d+\z}, make.user_agent
    assert_nil make(user_agent_suffix: "  ").user_agent_suffix
  end

  test "has the version of the gem" do
    assert_match(/\A\d+\.\d+\.\d+(\.(alpha|beta|rc|pre|dev)\d*)?\z/, Newsman::VERSION)
  end

  # -- the client constructor -----------------------------------------------------------------

  test "takes the token alone the token with settings or the user id and the key" do
    assert_equal "12345", make.user_id
    assert_equal 5, make(timeout: 5).timeout
    assert_equal "7", Newsman::Client.new(user_id: "7", api_key: "k").user_id
    assert_raises(Newsman::InvalidArgumentError) { Newsman::Client.new }
  end

  test "hands every setting to the client" do
    limiter = Newsman::MemoryRateLimiter.new
    client = make(endpoint: "http://localhost:8377/v2", timeout: 7, user_agent_suffix: "MyShop/2.1",
                  text_protection: false, max_retries: 5, retry_delay: 1.5, wait_on_rate_limit: true,
                  rate_limiter: limiter)

    assert_equal ["http://localhost:8377/v2/", 7, "MyShop/2.1", false, 5, 1.5, true],
                 [client.endpoint, client.timeout, client.user_agent_suffix, client.text_protection?,
                  client.max_retries, client.retry_delay, client.wait_on_rate_limit?]
    assert_same limiter, client.rate_limiter
  end

  test "refuses an unknown setting" do
    error = assert_raises(::ArgumentError) { make(colour: "red", size: 2) }
    assert_equal "unknown keywords: :colour, :size", error.message
  end

  test "refuses a logger that is not a logger" do
    assert_match "debug, info, warn and error", refused(logger: method(:puts))
    assert_match "debug, info, warn and error", refused(logger: "log.txt")
    assert_equal "12345", make(logger: KeptLog.new).user_id
  end
end
