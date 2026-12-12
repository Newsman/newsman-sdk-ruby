# frozen_string_literal: true

require_relative "core_support"
require "date"

# What a call sends, what it gives back, and how a client is made and copied.
class ClientTest < Minitest::Test
  include CoreClient

  # -- what a call sends ----------------------------------------------------------------------

  test "returns the decoded result" do
    client, api, = core_client
    api.reply([{ "list_id" => "1" }])

    assert_equal [{ "list_id" => "1" }], client.call("list.all")
  end

  test "sends a get operation with get without body or content type" do
    client, api, = core_client
    api.reply([])
    client.call("list.all")

    assert_equal "GET", api.last.http_method
    assert_equal "https://api.newsman.app/v2/list/all", api.last.url
    assert_nil api.last.body
    refute api.last.headers.key?("content-type")
    assert_equal "application/json", api.last.headers["accept"]
  end

  test "sends an unknown operation with post and an empty json object" do
    client, api, = core_client
    api.reply(true)
    client.call("future.newThing")

    assert_equal "POST", api.last.http_method
    assert_equal "https://api.newsman.app/v2/future/newThing", api.last.url
    assert_equal "{}", api.last.body
    assert_equal "application/json", api.last.headers["content-type"]
  end

  test "puts the parameters of a get operation in the query string" do
    client, api, = core_client
    api.reply(5)
    client.call("list.count", list_id: 1000)

    assert_equal "https://api.newsman.app/v2/list/count?list_id=1000", api.last.url
  end

  test "takes the parameters as one hash with text or symbol keys" do
    client, api, = core_client
    api.reply(5).reply(5)
    client.call("list.count", { "list_id" => 1000 })
    by_text = api.last.url
    client.call("list.count", { list_id: 1000 })

    assert_equal "https://api.newsman.app/v2/list/count?list_id=1000", by_text
    assert_equal by_text, api.last.url
  end

  test "takes a hash and names together and the name wins" do
    client, api, = core_client
    api.reply(5)
    given = { "list_id" => 1000, "a" => 1 }
    client.call("list.count", given, a: 2, b: 3)

    assert_equal "https://api.newsman.app/v2/list/count?list_id=1000&a=2&b=3", api.last.url
    # The hash of the caller is left as it was.
    assert_equal({ "list_id" => 1000, "a" => 1 }, given)
  end

  test "encodes a structured value in a get query as json" do
    client, api, = core_client
    api.reply([])
    client.call("subscriber.getByEmail", list_id: 1, email: ["a@b.ro", "c@d.ro"])

    assert_includes api.last.url, "email=%5B%22a%40b.ro%22%2C%22c%40d.ro%22%5D"
    assert_equal '["a@b.ro","c@d.ro"]', api.last.params["email"]
  end

  test "encodes scalars in a get query as text" do
    client, api, = core_client
    api.reply([])
    client.call("list.count", { "list_id" => 12, "a" => nil, "b" => true, "c" => false, "d" => 1.5 }, e: "it's (a) *!")

    assert_equal "https://api.newsman.app/v2/list/count?list_id=12&a=null&b=true&c=false&d=1.5&e=it%27s%20%28a%29%20%2A%21",
                 api.last.url
  end

  test "sends text that is not ascii as utf8" do
    client, api, = core_client
    api.reply([]).reply(1)
    client.call("list.count", list_id: 1, name: "Ștefan ăîâț €")
    query = api.last
    client.call("subscriber.saveSubscribe", list_id: 1, firstname: "Ștefan €")

    assert_includes query.url, "name=%C8%98tefan%20%C4%83%C3%AE%C3%A2%C8%9B%20%E2%82%AC"
    assert_equal "Ștefan ăîâț €", query.params["name"]
    # Not escaped as \u....: the same bytes the other NewsMAN SDKs send.
    assert_includes api.last.body, '"firstname":"Ștefan €"'
  end

  test "falls back to post for a get that would be too long" do
    client, api, = core_client
    api.reply([])
    keywords = "k" * 5000
    client.call("subscriber.search", list_id: 1, keywords: keywords, status: "subscribed")

    assert_equal "POST", api.last.http_method
    assert_equal "https://api.newsman.app/v2/subscriber/search", api.last.url
    assert_equal({ "list_id" => 1, "keywords" => keywords, "status" => "subscribed", "since" => nil, "start" => nil,
                   "limit" => nil }, api.last.params)
  end

  test "keeps get for a query string of exactly the longest length" do
    client, api, = core_client
    api.reply(1).reply(1)
    # "list_id=" is 8 characters: 4088 more make 4096.
    client.call("list.count", list_id: "9" * 4088)
    fits = api.last
    client.call("list.count", list_id: "9" * 4089)

    assert_equal "GET", fits.http_method
    assert_equal 4096, fits.url.split("?", 2).last.length
    assert_equal "POST", api.last.http_method
  end

  test "carries the token in the authorization header" do
    client, api, = core_client
    api.reply([])
    client.call("list.all")

    assert_equal "Bearer #{TEST_TOKEN}", api.last.headers["authorization"]
  end

  test "sends the user agent with the suffix" do
    client, api, = core_client(user_agent_suffix: "MyShop/2.1")
    api.reply([])
    client.call("list.all")

    assert_match %r{\Anewsman-sdk-ruby/\S+ ruby/\d+\.\d+\.\d+ MyShop/2\.1\z}, api.last.headers["user-agent"]
  end

  test "returns a number a text and a json null as they are" do
    client, api, = core_client
    api.reply(42).reply("abc").reply(nil)

    assert_equal 42, client.call("list.count", list_id: 1)
    assert_equal "abc", client.call("list.count", list_id: 1)
    assert_nil client.call("list.count", list_id: 1)
  end

  test "sends nil as null in a post body and leaves not given out" do
    client, api, = core_client
    api.reply(1)
    client.call("subscriber.saveSubscribe", list_id: 1, email: "a@newsman.dev", firstname: nil,
                                            lastname: Newsman::NOT_GIVEN, ip: "0.0.0.0", extra: Newsman::NOT_GIVEN)

    assert_equal '{"list_id":1,"email":"a@newsman.dev","firstname":null,"lastname":null,"ip":"0.0.0.0","props":null}',
                 api.last.body
  end

  test "sends nil as null in a query string and leaves not given out" do
    client, api, = core_client
    api.reply(1)
    client.call("list.count", list_id: 1, a: nil, b: Newsman::NOT_GIVEN)

    assert_equal "https://api.newsman.app/v2/list/count?list_id=1&a=null", api.last.url
  end

  test "writes times dates whole rationals symbols and hashes the way json has them" do
    client, api, = core_client
    api.reply(1)
    client.call("future.newThing", at: Time.new(2026, 12, 8, 9, 5, 7), day: Date.new(2026, 12, 8),
                                   moment: DateTime.new(2026, 12, 8, 9, 5, 7), whole: Rational(12, 1),
                                   kind: :vip, pair: ["a", 1], props: { k: "v" })

    assert_equal '{"at":"2026-12-08 09:05:07","day":"2026-12-08","kind":"vip","moment":"2026-12-08 09:05:07",' \
                 '"pair":["a",1],"props":{"k":"v"},"whole":12}', api.last.body
  end

  test "a date parameter of a method takes a date and sends it as text" do
    client, api, = core_client
    api.reply([])
    client.subscriber.search(list_id: 1, keywords: "", status: "subscribed", since: Date.new(2026, 12, 8))

    assert_includes api.last.url, "&since=2026-12-08&"
  end

  test "a date and time in the query string is text without quotes" do
    client, api, = core_client
    api.reply([])
    client.subscriber.search(list_id: 1, keywords: "", status: "subscribed", since: Time.new(2026, 12, 8, 9, 5, 7))

    assert_includes api.last.url, "&since=2026-12-08%2009%3A05%3A07&"
  end

  test "uses the endpoint of the configuration" do
    client, api, = core_client(endpoint: "http://localhost:8377/v2")
    api.reply([])
    client.call("list.all")

    assert_equal "http://localhost:8377/v2/list/all", api.last.url
  end

  test "hands the timeout of the configuration to the transport" do
    api = CoreAPI.new.reply([]).reply([])
    core_client(api).first.call("list.all")
    default = api.last.timeout
    core_client(api, timeout: 2.5).first.call("list.all")

    assert_equal 30, default
    assert_in_delta 2.5, api.last.timeout
  end

  # -- the generated namespaces ---------------------------------------------------------------

  test "calls list all" do
    client, api, = core_client
    api.reply([{ "list_id" => "1" }])

    assert_equal [{ "list_id" => "1" }], client.list.all
    assert_equal "https://api.newsman.app/v2/list/all", api.last.url
  end

  test "gives the same namespace object every time" do
    client, = core_client

    assert_same client.subscriber, client.subscriber
    assert_respond_to client.import, :jsonl
  end

  test "sends the nulls newsman requires when save subscribe leaves them out" do
    client, api, = core_client
    api.reply(65_002)

    assert_equal 65_002, client.subscriber.save_subscribe(list_id: 1, email: "a@newsman.dev", ip: "0.0.0.0")
    assert_equal({ "list_id" => 1, "email" => "a@newsman.dev", "firstname" => nil, "lastname" => nil,
                   "ip" => "0.0.0.0", "props" => nil }, api.last.params)
  end

  test "sends optional parameters in the query string" do
    client, api, = core_client
    api.reply([])
    client.newsletter.all(list_id: 1, status: 5)

    assert_equal "https://api.newsman.app/v2/newsletter/all?list_id=1&status=5", api.last.url
  end

  test "keeps an underscore of the method name in the url" do
    client, api, = core_client
    api.reply({})
    client.download.reported_spam(list_id: 1)

    assert_equal "https://api.newsman.app/v2/download/reported_spam", api.last.url.split("?").first
  end

  # -- a client with other settings for some calls --------------------------------------------

  test "with gives a client with the settings changed" do
    client, = core_client
    twin = client.with(timeout: 120, max_retries: 0, retry_delay: 3, wait_on_rate_limit: true, text_protection: false)

    assert_instance_of Newsman::Client, twin
    refute_same client, twin
    assert_equal [120, 0, 3, true, false],
                 [twin.timeout, twin.max_retries, twin.retry_delay, twin.wait_on_rate_limit?, twin.text_protection?]
    assert_equal [client.user_id, client.endpoint], [twin.user_id, twin.endpoint]
    # The client it was made from keeps its settings.
    assert_equal [30, 2, false, true],
                 [client.timeout, client.max_retries, client.wait_on_rate_limit?, client.text_protection?]
  end

  test "with applies to the calls made through the copy only" do
    client, api, = core_client
    api.reply({ "status" => "running" }).reply(5).reply([])

    client.with(timeout: 120).import.status(import_id: "i1")
    through_namespace = api.last.timeout
    client.with(timeout: 60).call("list.count", list_id: 1)
    through_call = api.last.timeout
    client.list.all

    assert_equal [120, 60], [through_namespace, through_call]
    assert_equal 30, api.last.timeout
    assert_equal 3, api.count
  end

  test "with can switch the retries off for one call" do
    client, api, = core_client
    api.fail.reply(["second"])

    assert_kind_of(Newsman::TransportError, raised { client.with(max_retries: 0).list.all })
    assert_equal 1, api.count
  end

  test "with checks the values like the constructor" do
    client, = core_client

    assert_match "greater than zero", assert_raises(Newsman::InvalidArgumentError) { client.with(timeout: 0) }.message
    assert_match "zero or more", assert_raises(Newsman::InvalidArgumentError) { client.with(max_retries: -1) }.message
    error = assert_raises(::ArgumentError) { client.with(token: "1-x", color: "red") }
    assert_equal "unknown keywords: :token, :color", error.message
  end

  # -- making a client ------------------------------------------------------------------------

  test "uses the transport of the standard library by default" do
    assert_instance_of Newsman::NetHTTPTransport, Newsman::Client.new(TEST_TOKEN).instance_variable_get(:@transport)
  end

  test "calls through any object with a call method" do
    transport = ->(_request, _timeout) { Newsman::HTTPResponse.new(status: 200, headers: {}, body: '["own"]') }

    assert_equal ["own"], Newsman::Client.new(TEST_TOKEN, transport: transport).call("list.all")
  end

  test "refuses a transport without a call method" do
    error = assert_raises(Newsman::InvalidArgumentError) { Newsman::Client.new(TEST_TOKEN, transport: Object.new) }
    assert_includes error.message, "must have a call(request, timeout) method"
  end

  test "refuses a rate limiter without an acquire method" do
    error = assert_raises(Newsman::InvalidArgumentError) { Newsman::Client.new(TEST_TOKEN, rate_limiter: Object.new) }
    assert_includes error.message, "must have an acquire(operation) method"
    limiter = Object.new
    def limiter.acquire(_operation) = nil

    assert_same limiter, Newsman::Client.new(TEST_TOKEN, rate_limiter: limiter).rate_limiter
  end

  test "shows the user id and the endpoint when printed never the key" do
    client = Newsman::Client.new("12345-secretkey")

    assert_equal "#<Newsman::Client user_id=12345 endpoint=https://api.newsman.app/v2/>", client.inspect
    assert_equal client.inspect, client.to_s
    refute_includes "#{client} #{[client].inspect} #{{ c: client }}", "secretkey"
  end
end
