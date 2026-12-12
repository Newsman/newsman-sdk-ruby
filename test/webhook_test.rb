# frozen_string_literal: true

require "time"
require_relative "test_helper"
require_relative "../lib/newsman/webhook"
require "stringio"

# The events NewsMAN posts to a webhook.
class WebhookTest < Minitest::Test
  Webhook = Newsman::Webhook
  Event = Newsman::Webhook::Event

  EVENTS = [
    { "type" => "unsub", "data" => { "email" => " ana@example.org ", "list_id" => 12_345 } },
    { "type" => "bounce", "data" => { "email" => "ion@example.org", "hard_bounce" => "1" } },
    { "type" => "bounce",
      "data" => { "email" => "soft@example.org", "meta" => { "reason" => "Soft bounce: mailbox full" } } },
    { "type" => "bounce", "data" => { "email" => "hard@example.org", "meta" => { "reason" => "no such user" } } },
    { "type" => "subscribe_confirm", "data" => { "email" => "new@example.org" } },
    { "type" => "view",
      "data" => { "email" => "v@example.org", "send_id" => "d28a6e4a",
                  "meta" => { "subject" => "Hello", "ip" => "203.0.113.7" } } },
    { "no_type" => true },
    "junk"
  ].freeze
  FORM = "application/x-www-form-urlencoded"
  TOO_LARGE = "The webhook request is larger than the accepted size."
  NOT_A_LIST = "The NewsMAN webhook events are not a JSON list."

  # The payloads of the view, click and newsletter_status events as NewsMAN describes them.
  LIST_EVENTS = [
    { "type" => "view", "timestamp" => 1_765_195_320,
      "data" => { "newsletter_id" => 12_345, "subject" => "Reduceri de iarnă -30%",
                  "view_online_url" => "https://short.example/aB3xY", "subscriber_id" => 12_345_678,
                  "email" => "ana.popescu@example.com", "firstname" => "Ana", "lastname" => "Popescu" } },
    { "type" => "click", "timestamp" => 1_765_195_377,
      "data" => { "newsletter_id" => 12_345, "subject" => "Reduceri de iarnă -30%",
                  "view_online_url" => "https://short.example/aB3xY", "subscriber_id" => 12_345_678,
                  "email" => "ana.popescu@example.com", "firstname" => "Ana", "lastname" => "Popescu",
                  "link" => "https://shop.example.com/promo?utm_source=newsman" } },
    { "type" => "newsletter_status", "timestamp" => 1_765_190_400,
      "data" => { "newsletter_id" => 12_345, "status" => 5 } }
  ].freeze

  def self.quote(text) = text.b.gsub(/[^A-Za-z0-9\-_.~]/) { |c| format("%%%02X", c.ord) }
  BODY = "newsman_events=#{quote(JSON.generate(EVENTS))}".freeze

  def quote(text) = self.class.quote(text)

  # The input of a Rack request; it notes every read, and gives at most `step` bytes.
  class Input
    attr_reader :reads

    def initialize(body, step = 65_536)
      @stream = StringIO.new(body.b)
      @step = step
      @reads = []
    end

    def read(size = nil)
      @reads << size
      size.nil? ? @stream.read : @stream.read([size, @step].min)
    end
  end

  def rack(body, **more)
    data = body.b
    { "REQUEST_METHOD" => "POST", "CONTENT_TYPE" => FORM, "CONTENT_LENGTH" => data.bytesize.to_s,
      "QUERY_STRING" => "", "rack.input" => StringIO.new(data) }.merge(more.transform_keys(&:to_s))
  end

  def refused(&)
    assert_raises(Newsman::InvalidArgumentError, &).message
  end

  # -- reading the events --------------------------------------------------------------------

  test "events are read from the JSON text of the field" do
    events = Webhook.parse(JSON.generate(EVENTS))

    assert_equal %w[unsub bounce bounce bounce subscribe_confirm view], events.map(&:type)
    assert_equal "ana@example.org", events[0].email
    assert_predicate events[0], :unsubscribe?
    assert_equal 12_345, events[0]["list_id"]
    assert_equal 12_345, events[0].get("list_id")
    assert_nil events[0]["nope"]
    assert_equal [true, true, false, true, false, false], events.map(&:should_stop_sending?)
    assert_equal [false, true, false, true, false, false], events.map(&:hard_bounce?)
    assert_predicate events[4], :subscribe?
    assert_equal "d28a6e4a", events[5].send_id
    assert_equal "Hello", events[5].meta("subject")
    assert_nil events[5].meta("nope")
    assert_equal EVENTS[5], events[5].to_h
    assert_equal EVENTS[5], JSON.parse(JSON.generate(events[5].to_h))
    assert_equal EVENTS[5], JSON.parse(events[5].to_json)
  end

  test "events are read from a decoded list and from one event on its own" do
    assert_equal 6, Webhook.parse(EVENTS).length
    assert_predicate Webhook.parse({ "type" => "spam", "data" => { "email" => "a@example.org" } })[0],
                     :should_stop_sending?
    assert_empty Webhook.parse("[]")
  end

  test "events are read from JSON text given as binary" do
    assert_equal 6, Webhook.parse(JSON.generate(EVENTS).b).length
  end

  test "events keyed by something are read as a list" do
    events = Webhook.parse({ "0" => EVENTS[0], "1" => EVENTS[4], "2" => "junk" })

    assert_equal %w[unsub subscribe_confirm], events.map(&:type)
    assert_equal %w[unsub subscribe_confirm],
                 Webhook.parse(JSON.generate({ "0" => EVENTS[0], "1" => EVENTS[4] })).map(&:type)
  end

  test "events refuse what is not a list of events" do
    ["not json", '"text"', "12", "null", 5, nil, 1.5, true, "NaN", "[NaN]", "[Infinity]", "\xff".b].each do |value|
      assert_equal NOT_A_LIST, refused { Webhook.parse(value) }, value.inspect
    end
  end

  test "events treat a hard bounce flag that says no as a soft bounce" do
    refute_predicate Event.new("bounce", { "hard_bounce" => 0, "meta" => { "reason" => "no such user" } }),
                     :hard_bounce?
    assert_predicate Event.new("bounce", { "hard_bounce" => true }), :hard_bounce?
    refute_predicate Event.new("bounce", {}), :hard_bounce?
    refute_predicate Event.new("view", { "hard_bounce" => true }), :hard_bounce?
    assert_equal({ "type" => "view", "data" => {} }, Event.new("view").to_h)
  end

  test "a hard bounce flag says yes only as true or one" do
    [[true, true], [1, true], [1.0, true], ["1", true], ["true", true], [false, false], [0, false], [2, false],
     ["0", false], ["yes", false], ["", false], [nil, false], [[1], false]].each do |flag, hard|
      event = Event.new("bounce", { "hard_bounce" => flag, "meta" => { "reason" => "no such user" } })

      assert_equal hard, event.hard_bounce?, flag.inspect
    end
  end

  # Form fields of a framework: they have [], and are not a Hash.
  class FormLike
    def initialize(fields) = @fields = fields
    def [](name) = @fields[name]
  end

  test "events are read from the forms of the frameworks" do
    [
      { "newsman_events" => JSON.generate(EVENTS) },
      { newsman_events: JSON.generate(EVENTS) },
      { "newsman_events" => EVENTS },
      { "newsman_events" => [JSON.generate(EVENTS)] },
      FormLike.new("newsman_events" => JSON.generate(EVENTS)),
      BODY,
      BODY.b,
      "?#{BODY}"
    ].each do |form|
      assert_equal 6, Webhook.from_form(form).length, form.class.name
    end
  end

  test "events are none when the request is not a NewsMAN call" do
    [{}, { "newsman_events" => "" }, { "newsman_events" => [] }, { "newsman_events" => nil }, FormLike.new({}),
     "a=1", "", nil, 42, [1]].each do |form|
      assert_empty Webhook.from_form(form), form.inspect
    end
    assert_raises(Newsman::InvalidArgumentError) { Webhook.from_form({ "newsman_events" => "x" }) }
    assert_raises(Newsman::InvalidArgumentError) { Webhook.from_form({ "newsman_events" => ["x"] }) }
    assert_raises(Newsman::InvalidArgumentError) { Webhook.from_form("newsman_events=x") }
  end

  test "the first value counts when the field comes twice" do
    one = quote(JSON.generate([EVENTS[0]]))
    two = quote(JSON.generate([EVENTS[1], EVENTS[4]]))

    assert_equal ["unsub"], Webhook.from_form("newsman_events=#{one}&newsman_events=#{two}").map(&:type)
  end

  test "the first value counts even when it is empty" do
    events = quote(JSON.generate([EVENTS[0]]))

    assert_empty Webhook.from_form("newsman_events=&newsman_events=#{events}")
    assert_empty Webhook.from_body("newsman_events=&newsman_events=#{events}", FORM)
  end

  test "events are read from the body of a form request" do
    [BODY, BODY.b].each do |body|
      assert_equal 6, Webhook.from_body(body, FORM).length
      assert_equal 6, Webhook.from_body(body, "application/x-www-form-urlencoded; x=1").length
      assert_equal 6, Webhook.from_body(body).length
      assert_equal 6, Webhook.from_body(body, nil).length
    end
  end

  test "events are read from a JSON body too and a body that is too large is refused" do
    assert_equal 6, Webhook.from_body(JSON.generate(EVENTS), "application/json").length
    assert_equal 6, Webhook.from_body(JSON.generate({ "newsman_events" => EVENTS }), "Application/JSON").length
    assert_equal 6, Webhook.from_body(JSON.generate({ "newsman_events" => JSON.generate(EVENTS) }).b,
                                      "application/json; charset=utf-8").length
    ["{broken", "[NaN]", "null", '{"newsman_events": null}', '{"newsman_events": ""}',
     '{"newsman_events": ["junk"]}'].each do |body|
      assert_empty Webhook.from_body(body, "application/json"), body
    end
    assert_raises(Newsman::InvalidArgumentError) { Webhook.from_body("12", "application/json") }
    assert_equal(TOO_LARGE, refused { Webhook.from_body(JSON.generate(EVENTS), "application/json", max_bytes: 10) })
  end

  test "the size of a body is counted in bytes" do
    body = "newsman_events=#{quote("[]")}&x=#{"ă" * 10}"

    assert_empty Webhook.from_body(body, FORM, max_bytes: body.bytesize)
    assert_empty Webhook.from_body(body.b, max_bytes: body.length + 10)
    [body, body.b].each do |given|
      assert_equal(TOO_LARGE, refused { Webhook.from_body(given, FORM, max_bytes: body.length + 9) })
    end
  end

  test "a body that is not a String is refused" do
    assert_equal("The body of the webhook request must be a String.",
                 refused { Webhook.from_body({ "newsman_events" => "[]" }, FORM) })
  end

  # -- a Rack request ------------------------------------------------------------------------

  test "events are read from a Rack request" do
    pieces = Input.new(BODY, 40)

    assert_equal 6, Webhook.from_rack(rack(BODY)).length
    assert_equal 6, Webhook.from_rack(rack(BODY, "rack.input" => pieces)).length
    assert_equal 6, Webhook.from_rack(rack(JSON.generate(EVENTS), CONTENT_TYPE: "application/json")).length
  end

  test "a Rack request is read up to its declared size and no further" do
    stream = Input.new("#{BODY}&the=next+request")

    assert_equal 6, Webhook.from_rack(rack(BODY, "rack.input" => stream)).length
    assert_equal [BODY.bytesize], stream.reads
  end

  test "a Rack request that declares no size is read to its end" do
    [nil, "", "abc", "-5"].each do |declared|
      environment = rack(BODY, CONTENT_LENGTH: declared)
      environment.delete("CONTENT_LENGTH") if declared.nil?

      assert_equal 6, Webhook.from_rack(environment).length, declared.inspect
    end
  end

  test "a Rack request without a body or without an input is no NewsMAN call" do
    assert_empty Webhook.from_rack(rack(""))
    assert_empty Webhook.from_rack({ "REQUEST_METHOD" => "GET" })
    assert_empty Webhook.from_rack({ "CONTENT_LENGTH" => "10", "rack.input" => nil })
  end

  test "a Rack request whose body a framework already read is read from its form" do
    environment = rack(BODY, "rack.input" => StringIO.new(""),
                             "rack.request.form_hash" => { "newsman_events" => JSON.generate(EVENTS) })

    assert_equal 6, Webhook.from_rack(environment).length
  end

  test "the input of a Rack request is rewound after it was read" do
    environment = rack(BODY)

    Webhook.from_rack(environment)

    assert_equal BODY, environment["rack.input"].read
  end

  test "a Rack request shorter than it declares is read as far as it goes" do
    longer = rack(BODY, CONTENT_LENGTH: BODY.bytesize + 500)
    cut = rack(BODY[0, 60], CONTENT_LENGTH: BODY.bytesize.to_s)

    assert_equal 6, Webhook.from_rack(longer).length
    assert_equal(NOT_A_LIST, refused { Webhook.from_rack(cut) })
  end

  test "a Rack request that is too large is refused" do
    declared = rack("x" * 2000)
    endless = rack("x" * 2000)
    endless.delete("CONTENT_LENGTH")

    [declared, endless].each do |environment|
      assert_equal(TOO_LARGE, refused { Webhook.from_rack(environment, max_bytes: 1000) })
    end
  end

  test "a Rack request that declares more than the accepted size is refused unread" do
    stream = Input.new("newsman_events=%5B%5D")

    assert_equal(TOO_LARGE, refused { Webhook.from_rack(rack("", "rack.input" => stream, CONTENT_LENGTH: "6000000")) })
    assert_empty stream.reads
  end

  test "a Rack request that declares a size within the limit is read" do
    environment = rack("newsman_events=%5B%5D")

    assert_equal "21", environment["CONTENT_LENGTH"]
    assert_empty Webhook.from_rack(environment)
  end

  # -- the Rack app --------------------------------------------------------------------------

  def app(secret: "s3cret-long", **, &handler)
    Webhook::RackApp.new(secret: secret, **, &handler || ->(_event) {})
  end

  test "the Rack app hands every event to the handler in order and answers 200" do
    seen = []
    status, headers, body = app { |event| seen << event.type }.call(rack(BODY, QUERY_STRING: "a=1&secret=s3cret-long"))

    assert_equal 200, status
    assert_equal "text/plain; charset=utf-8", headers["content-type"]
    assert_equal [""], body
    assert_equal %w[unsub bounce bounce bounce subscribe_confirm view], seen
  end

  test "the Rack app refuses a request without the secret and reads nothing" do
    seen = []
    stream = Input.new(BODY)
    handler = app { |event| seen << event }

    ["", "secret=other", "secret=s3cret-lonG", "secret=s3cret-long-and-more", "Secret=s3cret-long"].each do |query|
      status, _, body = handler.call(rack(BODY, QUERY_STRING: query, "rack.input" => stream))

      assert_equal 403, status, query
      assert_equal ["Forbidden"], body
    end
    assert_empty seen
    assert_empty stream.reads
  end

  test "the Rack app reads the secret from the first value of its own parameter" do
    handler = app(secret: "a b+c", secret_param: "key")

    assert_equal 200, handler.call(rack(BODY, QUERY_STRING: "key=a+b%2Bc&key=other"))[0]
    assert_equal 403, handler.call(rack(BODY, QUERY_STRING: "secret=a+b%2Bc"))[0]
  end

  test "the Rack app without a secret takes every request" do
    assert_equal 200, app(secret: nil).call(rack(BODY))[0]
  end

  test "the Rack app answers 413 for a body too large and 400 for a body that is not events" do
    status, _, body = app(max_bytes: 100).call(rack(BODY, QUERY_STRING: "secret=s3cret-long"))

    assert_equal 413, status
    assert_equal [TOO_LARGE], body
    status, _, body = app.call(rack("newsman_events=x", QUERY_STRING: "secret=s3cret-long"))

    assert_equal 400, status
    assert_equal [NOT_A_LIST], body
  end

  test "the Rack app lets an error of the handler through and handles no event after it" do
    seen = []
    handler = app do |event|
      seen << event.type
      raise "the shop is down" if event.type == "bounce"
    end

    error = assert_raises(RuntimeError) { handler.call(rack(BODY, QUERY_STRING: "secret=s3cret-long")) }

    assert_equal "the shop is down", error.message
    assert_equal %w[unsub bounce], seen
  end

  test "the Rack app takes a handler object and refuses bad settings" do
    seen = []
    handler = Webhook::RackApp.new(secret: "s", handler: ->(event) { seen << event.email })

    handler.call(rack(BODY, QUERY_STRING: "secret=s"))

    assert_equal "ana@example.org", seen.first
    refute_includes handler.inspect, "\"s\""
    assert_predicate handler, :frozen?
    assert_raises(Newsman::InvalidArgumentError) { Webhook::RackApp.new(secret: "s") }
    assert_raises(Newsman::InvalidArgumentError) { Webhook::RackApp.new(secret: "", handler: ->(_) {}) }
    assert_raises(Newsman::InvalidArgumentError) { Webhook::RackApp.new(secret: 5, handler: ->(_) {}) }
    assert_raises(Newsman::InvalidArgumentError) { Webhook::RackApp.new(max_bytes: 0, handler: ->(_) {}) }
  end

  # -- the secret and the names --------------------------------------------------------------

  test "the secret of the URL is checked" do
    assert Webhook.secret_valid?("s3cret-long", "s3cret-long")
    refute Webhook.secret_valid?("s3cret-long", "s3cret-lonG")
    refute Webhook.secret_valid?("s3cret-long", "s3cret-long-and-more")
    refute Webhook.secret_valid?("s3cret-long", "s3")
    refute Webhook.secret_valid?("s3cret-long", nil)
    refute Webhook.secret_valid?("s3cret-long", ["s3cret-long"])
    refute Webhook.secret_valid?("", "")
    refute Webhook.secret_valid?(nil, nil)
    assert Webhook.secret_valid?("secret-ă", "secret-ă")
    refute Webhook.secret_valid?("secret-ă", "secret-a")
  end

  test "a secret that is not valid UTF-8 is compared not an error" do
    half = "s3cret-\xED\xA0\xBD"

    refute Webhook.secret_valid?("s3cret-long", half)
    assert Webhook.secret_valid?(half, half.dup)
  end

  test "the event names webhook.setListWebhook accepts are listed" do
    assert_equal %w[import subscribe newsletter_status unsub spam bounce view click whatsapp], Webhook::LIST_EVENTS
    assert_predicate Webhook::LIST_EVENTS, :frozen?
    assert_equal "reject", Webhook::EventType::REJECT
    assert_equal "subscribe_confirm", Webhook::EventType::SUBSCRIBE_CONFIRM
    assert_equal "newsman_events", Webhook::FIELD
  end

  # -- the fields of an event ----------------------------------------------------------------

  test "the fields of a view and of a click are given by name" do
    view, click, = Webhook.parse(JSON.generate(LIST_EVENTS))

    assert_equal "view", view.type
    assert_equal 1_765_195_320, view.timestamp
    assert_equal Time.utc(2025, 12, 8, 12, 2), view.date
    assert_predicate view.date, :utc?
    assert_equal "2025-12-08T12:02:00Z", view.date.iso8601
    assert_equal "12345", view.newsletter_id
    assert_equal "12345678", view.subscriber_id
    assert_equal "Reduceri de iarnă -30%", view.subject
    assert_equal "https://short.example/aB3xY", view.view_online_url
    assert_equal "ana.popescu@example.com", view.email
    assert_equal "Ana", view.firstname
    assert_equal "Popescu", view.lastname
    assert_equal "", view.link
    assert_nil view.newsletter_status
    refute_predicate view, :should_stop_sending?

    assert_equal 1_765_195_377, click.timestamp
    assert_equal "https://shop.example.com/promo?utm_source=newsman", click.link
    assert_equal "12345", click.newsletter_id
  end

  test "the status of a newsletter_status event is given as a number" do
    status = Webhook.parse(LIST_EVENTS)[2]

    assert_equal "12345", status.newsletter_id
    assert_equal 5, status.newsletter_status
    assert_equal "", status.email
    assert_equal "", status.subscriber_id
    assert_equal 2, Event.new("newsletter_status", { "status" => "2" }).newsletter_status
    assert_equal 2, Event.new("newsletter_status", { "status" => " 2 " }).newsletter_status
    ["", "sent", true, nil].each do |value|
      assert_nil Event.new("newsletter_status", { "status" => value }).newsletter_status
    end
    assert_nil Event.new("newsletter_status", {}).newsletter_status
    assert_nil Event.new("view", { "status" => 5 }).newsletter_status
  end

  test "an event that carries none gives no time and empty fields" do
    event = Event.new("subscribe", { "email" => "a@example.org" })

    assert_nil event.timestamp
    assert_nil event.date
    assert_equal ["", "", "", "", ""],
                 [event.newsletter_id, event.subject, event.view_online_url, event.firstname, event.lastname]
    # A time sent as text is read; one that is not a number is not.
    assert_equal 1_765_195_320, Event.new("view", {}, { "type" => "view", "timestamp" => "1765195320" }).timestamp
    ["soon", "", "   ", true, Float::INFINITY, "1_000", "nan"].each do |timestamp|
      assert_nil Event.new("view", {}, { "type" => "view", "timestamp" => timestamp }).timestamp, timestamp.inspect
    end
  end

  test "a time with a fraction or out of the calendar is handled" do
    half = Event.new("view", {}, { "type" => "view", "timestamp" => "1765195320.5" })
    far = Event.new("view", {}, { "type" => "view", "timestamp" => 10**20 })

    assert_in_delta 1_765_195_320.5, half.timestamp
    assert_equal Time.utc(2025, 12, 8, 12, 2, 0.5r), half.date
    assert_equal 10**20, far.timestamp
    assert_nil far.date
  end

  test "the subject of a transactional event is taken from its meta part" do
    events = Webhook.parse(JSON.generate(EVENTS))

    assert_equal "Hello", events[5].subject
    assert_equal "Own", Event.new("view", { "subject" => " Own ", "meta" => { "subject" => "Meta" } }).subject
    assert_equal "", Event.new("view", { "meta" => { "subject" => 7 } }).subject
    assert_nil Event.new("view", { "meta" => "subject" }).meta("subject")
  end

  test "what is not an event is skipped and the others are kept" do
    items = [nil, "open", ["open"], { "type" => "" }, { "type" => 5 },
             { "type" => "open", "data" => %w[not an object] },
             { "type" => "click", "data" => { "send_id" => 77, "url" => "https://example.org" } },
             { "type" => "bounce", "data" => { "send_id" => { "nested" => true } } }]
    events = Webhook.from_form({ "newsman_events" => JSON.generate(items) })

    assert_equal %w[open click bounce], events.map(&:type)
    assert_empty events[0].data
    assert_equal "77", events[1].send_id
    assert_equal "", events[2].send_id
  end

  test "a subscribe event is a subscription and an unsubscribe is not" do
    events = Webhook.parse([{ "type" => "subscribe", "data" => { "email" => "a@example.org" } },
                            { "type" => "subscribe_confirm", "data" => { "email" => "b@example.org" } },
                            { "type" => "unsub", "data" => { "email" => "c@example.org" } }])

    assert_equal [true, true, false], events.map(&:subscribe?)
    assert_equal [false, false, true], events.map(&:unsubscribe?)
  end

  test "a number is given as the text the other SDKs give" do
    event = Event.new("view", { "send_id" => 77.0, "newsletter_id" => 12_345.0, "subscriber_id" => 1.5,
                                "firstname" => true, "lastname" => Float::NAN, "link" => nil })

    assert_equal ["77", "12345", "1.5", "", "", ""],
                 [event.send_id, event.newsletter_id, event.subscriber_id, event.firstname, event.lastname, event.link]
    assert_equal "", Event.new("view", { "send_id" => true }).send_id
    assert_equal "1e+21", Event.new("view", { "send_id" => 1e21 }).send_id
    assert_equal "NaN", Event.new("view", { "send_id" => Float::NAN }).send_id
    assert_equal "Infinity", Event.new("view", { "send_id" => Float::INFINITY }).send_id
    assert_equal "-Infinity", Event.new("view", { "send_id" => -Float::INFINITY }).send_id
    assert_equal "", Event.new("view", { "newsletter_id" => Float::INFINITY }).newsletter_id
    assert_equal "", Event.new("view", { "email" => 5 }).email
  end

  test "a time sent as text is read as the other SDKs read it" do
    {
      "1765195320" => 1_765_195_320, " 1765195320\n" => 1_765_195_320, "+7" => 7, "-7" => -7, "007" => 7,
      "1.5" => 1.5, ".5" => 0.5, "5." => 5, "1e3" => 1000, "0x10" => 16, "0b101" => 5, "0o17" => 15,
      "-0x10" => nil, "1,5" => nil, "1 5" => nil, "12px" => nil, "Infinity" => nil, "1e999" => nil,
      ("9" * 5000) => nil, "٣" => nil
    }.each do |text, number|
      found = Event.new("view", {}, { "type" => "view", "timestamp" => text }).timestamp
      if number.nil?
        assert_nil found, text[0, 20]
      else
        assert_equal number, found, text
      end
    end
  end

  test "an event cannot be changed and does not follow what it was made from" do
    data = { "email" => +"a@example.org", "tags" => ["a"] }
    event = Event.new("unsub", data)
    data["email"] << "x"
    data["tags"] << "b"

    assert_equal "a@example.org", event.email
    assert_equal ["a"], event["tags"]
    assert_predicate event, :frozen?
    assert_predicate event.data, :frozen?
    assert_predicate event["tags"], :frozen?
    assert_raises(FrozenError) { event.data["email"] = "b@example.org" }
    assert_raises(NoMethodError) { event.type = "subscribe" }
    assert_equal({ "type" => "unsub", "data" => { "email" => "a@example.org", "tags" => ["a"] } }, event.raw)
    copy = event.to_h
    copy["data"]["tags"] << "c"

    assert_equal ["a"], event["tags"]
  end

  test "an event made by hand takes Symbol keys as text keys" do
    event = Event.new("unsub", { email: "a@example.org", meta: { reason: "x" } })

    assert_equal "a@example.org", event.email
    assert_equal "x", event.meta(:reason)
  end

  test "two events with the same content are equal and an event prints itself" do
    one = Webhook.parse([EVENTS[0]])
    other = Webhook.parse(JSON.generate([EVENTS[0]]))

    assert_equal one, other
    assert_equal one[0].hash, other[0].hash
    refute_equal one[0], Webhook.parse([EVENTS[1]])[0]
    refute_equal one[0], EVENTS[0]
    assert_equal '#<Newsman::Webhook::Event type="unsub" data={"email" => "a@example.org"}>'.sub(" => ", "=>"),
                 Event.new("unsub", { "email" => "a@example.org" }).inspect.sub(" => ", "=>")
  end

  test "two events of the same type about different people are not equal" do
    first, second = Webhook.parse([{ "type" => "unsub", "data" => { "email" => "ana@example.org" } },
                                   { "type" => "unsub", "data" => { "email" => "ion@example.org" } }])
    same = Webhook.parse([{ "type" => "unsub", "data" => { "email" => "ana@example.org" } }])[0]

    refute_equal first, second
    assert_equal first, same
  end

  test "two events made with the same whole event but other data are not equal" do
    raw = { "type" => "unsub", "data" => { "email" => "ana@example.org" } }

    refute_equal Event.new("unsub", { "email" => "ana@example.org" }, raw),
                 Event.new("unsub", { "email" => "ion@example.org" }, raw)
    refute_equal Event.new("unsub", {}, raw), Event.new("spam", {}, raw)
  end
end
