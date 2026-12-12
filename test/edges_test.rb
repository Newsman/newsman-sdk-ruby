# frozen_string_literal: true

require_relative "core_support"

# Behaviours at the edges that the other files do not reach.
class EdgesTest < Minitest::Test
  include CoreClient

  GATEWAY_PAGE = "<html><body>502 Bad Gateway</body></html>"

  # -- the runtime named in the User-Agent ----------------------------------------------------

  test "the user agent names the ruby that runs" do
    assert Newsman::Client.new(TEST_TOKEN).user_agent.end_with?(" ruby/#{RUBY_VERSION}")
  end

  # -- the waits of the client itself (no sleep function given) -------------------------------

  def real_waits(&)
    waits = []
    replacing(Kernel, :sleep, ->(seconds) { waits << seconds }, &)
    waits
  end

  test "waits half a second then a second between the tries of a read" do
    api = CoreAPI.new.fail.fail.reply(["ok"])
    client = Newsman::Client.new(TEST_TOKEN, transport: api)

    # The wait gets up to a quarter more, by chance; none here.
    waits = replacing(Kernel, :rand, -> { 0.0 }) { real_waits { assert_equal ["ok"], client.call("list.all") } }

    assert_equal [0.5, 1.0], waits
    assert_equal 3, api.count
  end

  test "waits up to a quarter more by chance" do
    api = CoreAPI.new.fail.fail.reply(["ok"])
    client = Newsman::Client.new(TEST_TOKEN, transport: api)

    waits = replacing(Kernel, :rand, -> { 1.0 }) { real_waits { client.call("list.all") } }

    assert_equal [0.625, 1.25], waits
  end

  test "a client of your own waits for real too" do
    api = CoreAPI.new.fail.reply(["ok"])
    client = Newsman::Client.new(TEST_TOKEN, transport: api, retry_delay: 4)

    waits = real_waits { assert_equal ["ok"], client.call("list.all") }

    assert_equal 1, waits.length
    assert_includes 4.0..5.0, waits[0]
  end

  # -- what is refused before anything is sent ------------------------------------------------

  test "refuses parameters that have no json form" do
    circular = {}
    circular["self"] = circular
    client, api, = core_client

    error = raised { client.call("subscriber.saveSubscribe", list_id: 1, email: "a@example.org", props: circular) }

    assert_instance_of Newsman::InvalidArgumentError, error
    assert_includes error.message, "The parameters cannot be encoded as JSON"
    assert_equal 0, api.count
  end

  test "refuses settings given as the wrong kind of value and does not convert them" do
    %i[timeout retry_delay max_retries].each do |name|
      assert_raises(Newsman::InvalidArgumentError, name) { Newsman::Client.new(TEST_TOKEN, name => "5000") }
    end
  end

  test "refuses a timeout or a retry delay that is not a real number" do
    [Float::NAN, Float::INFINITY].each do |value|
      assert_match "must be greater than zero",
                   assert_raises(Newsman::InvalidArgumentError) {
                     Newsman::Client.new(TEST_TOKEN, timeout: value)
                   }.message
      assert_match "The retry delay cannot be negative",
                   assert_raises(Newsman::InvalidArgumentError) {
                     Newsman::Client.new(TEST_TOKEN, retry_delay: value)
                   }.message
    end
  end

  # -- an answer is an error only when it is the error envelope -------------------------------

  test "hands over an object that merely has a code and a message" do
    client, api, = core_client
    coupon = { "code" => "SUMMER", "message" => "Ten percent off" }
    api.reply(coupon).reply({ "err" => false, "code" => 5, "message" => "fine" })

    assert_equal coupon, client.call("coupons.all")
    assert_equal({ "err" => false, "code" => 5, "message" => "fine" }, client.call("coupons.all"))
  end

  test "does not take err true alone for the envelope" do
    [{ "err" => true, "note" => "a field that happens to be called err" },
     { "err" => true, "code" => { "nested" => 1 }, "message" => "not a code" },
     { "err" => true, "code" => 12, "message" => %w[not a text] },
     { "err" => true, "code" => nil, "message" => "no code" },
     { "err" => true, "code" => 12, "message" => nil },
     { "err" => 1, "code" => 12, "message" => "err is not true" },
     { "err" => "true", "code" => 12, "message" => "err is not true" },
     [{ "err" => true, "code" => 12, "message" => "inside a list" }]].each do |answer|
      client, api, = core_client
      api.reply(answer)

      assert_equal answer, client.call("coupons.all")
    end
  end

  # -- an answer that is not from NewsMAN (a gateway page) ------------------------------------

  test "a gateway page is asked for again when the call only reads" do
    client, api, = core_client
    api.reply_raw(502, GATEWAY_PAGE, { "content-type" => "text/html" }).reply(["ok"])

    assert_equal ["ok"], client.call("list.all")
    assert_equal 2, api.count
  end

  test "a gateway page is never asked for again when the call changes something" do
    client, api, = core_client
    # It may have been done.
    api.reply_raw(502, GATEWAY_PAGE, { "content-type" => "text/html" }).reply("never asked")

    error = raised { client.call("subscriber.saveSubscribe", list_id: 1000, email: "a@example.org") }

    assert_instance_of Newsman::InvalidResponseError, error
    assert_equal 502, error.status
    assert_equal 1, api.count
  end

  test "a page of a client mistake is not asked for again even for a read" do
    client, api, = core_client
    api.reply_raw(404, GATEWAY_PAGE, { "content-type" => "text/html" }).reply(["never asked"])

    assert_instance_of(Newsman::InvalidResponseError, raised { client.call("list.all") })
    assert_equal 1, api.count
  end

  test "a json answer of a gateway is asked for again when the call only reads" do
    client, api, = core_client
    api.reply_raw(503, '{"error":"upstream is down"}').reply(["ok"])

    assert_equal ["ok"], client.call("list.all")
  end

  # -- paging ---------------------------------------------------------------------------------

  test "paging reads the items of an answer keyed by id and of nothing else" do
    client, api, = core_client
    api.reply({ "11" => { "id" => 11 }, "12" => { "id" => 12 } }).reply("not a list")

    items = client.paginate("subscriber.search", { list_id: 1000, keywords: "", status: "subscribed" },
                            page_size: 2).to_a

    assert_equal [{ "id" => 11 }, { "id" => 12 }], items
    assert_equal 2, api.count
  end

  test "paging starts from the first page when the given start is not a number" do
    [true, false, {}, "abc", "", nil, [3], "1e400", Float::NAN, Float::INFINITY, Rational(3, 1)].each do |start|
      client, api, = core_client
      api.reply([])

      items = client.paginate("subscriber.search",
                              { list_id: 1000, keywords: "", status: "subscribed", start: start }).to_a

      assert_empty items
      assert_equal "0", api.last.params["start"], start.inspect
    end
  end

  test "paging starts where a start given as a text of digits says" do
    [%w[40 40], [" 40 ", "40"], %w[4e1 40], [40.0, "40"], %w[+7 7], ["7.", "7"], [".5e1", "5"]].each do |start, sent|
      client, api, = core_client
      api.reply([])

      client.paginate("subscriber.search", { list_id: 1000, keywords: "", status: "subscribed", start: start }).to_a

      assert_equal sent, api.last.params["start"], start.inspect
    end
  end

  test "paging goes on in whole pages from a start that is not whole" do
    client, api, = core_client
    api.reply([{ "r" => 1 }, { "r" => 2 }]).reply([])

    client.paginate("subscriber.search", list_id: 1, start: 2.5, page_size: 2).to_a

    assert_equal(%w[2.5 3], api.requests.map { |request| request.params["start"] })
  end

  # -- NOT_GIVEN ------------------------------------------------------------------------------

  test "not given is one value that is not nil" do
    refute_nil Newsman::NOT_GIVEN
    refute_equal Newsman::NOT_GIVEN, nil
    assert_predicate Newsman::NOT_GIVEN, :frozen?
    assert_equal "Newsman::NOT_GIVEN", Newsman::NOT_GIVEN.inspect
  end

  test "not given inside a value is not left out it has no json form" do
    client, api, = core_client

    assert_instance_of(Newsman::InvalidArgumentError, raised do
      client.call("subscriber.saveSubscribe", props: { a: Newsman::NOT_GIVEN })
    end)
    assert_equal 0, api.count
  end
end
