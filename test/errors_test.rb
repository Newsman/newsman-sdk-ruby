# frozen_string_literal: true

require_relative "core_support"

# The errors a call raises: which class for which answer, and what is refused before sending.
class ErrorsTest < Minitest::Test
  include CoreClient

  ENVELOPES = [
    [15, "Api usage limit exceeded. Max 1000 calls / 60 seconds allowed.", Newsman::RateLimitError],
    [21, "Invalid Authorization header", Newsman::AuthenticationError],
    [403, "Invalid API Key", Newsman::AuthenticationError],
    [403, "API method list.all not allowed for this key", Newsman::AccessDeniedError],
    [403, "No headers provided in csv data", Newsman::APIError],
    [404, "Unknown namespace", Newsman::UnknownOperationError],
    [404, "Unknown method", Newsman::UnknownOperationError],
    [404, "No email header provided in csv data", Newsman::APIError],
    [407, "Missing required param list_id", Newsman::MissingParameterError],
    [500, "Internal ERROR", Newsman::ServerError],
    [501, "No such user found", Newsman::AuthenticationError],
    [501, "Subject key present in props but value is empty", Newsman::APIError],
    [122, "Invalid IP received acme", Newsman::APIError]
  ].freeze

  NOT_SENT = 'The operation must be "namespace.method", for example "subscriber.saveSubscribe".'

  test "turns the envelope into the error class" do
    ENVELOPES.each do |code, message, klass|
      client, api, = core_client(max_retries: 0)
      api.reply_error(code, message)

      error = raised { client.call("list.count", list_id: 1) }

      assert_instance_of klass, error, message
      assert_kind_of Newsman::APIError, error
      assert_kind_of Newsman::Error, error
      assert_kind_of StandardError, error
      assert_equal [code, message, "list.count", 400], [error.code, error.message, error.operation, error.status]
      assert_equal message, error.to_s
    end
  end

  test "names the missing parameter" do
    client, api, = core_client
    api.reply_error(407, "Missing required param list_id")

    error = raised { client.call("list.count") }

    assert_instance_of Newsman::MissingParameterError, error
    assert_equal "list_id", error.parameter
  end

  test "names no parameter when the message does not" do
    assert_nil Newsman::MissingParameterError.new("Something is missing", 407, "list.count").parameter
    assert_equal "email", Newsman::MissingParameterError.new("missing required param  email ", 407, "a.b").parameter
  end

  test "reads a code that comes as text" do
    client, api, = core_client
    api.reply_raw(400, '{"err":true,"message":"Invalid API Key","code":"403"}')

    error = raised { client.call("list.all") }

    assert_instance_of Newsman::AuthenticationError, error
    assert_equal 403, error.code
  end

  test "reads the whole number a code starts with or zero" do
    [['" 407"', 407], ['"15 calls"', 15], ["15.7", 15], ["15.0", 15], ['"-3"', -3], ['"abc"', 0], ['""', 0],
     ["true", 0], ["1e400", 0]].each do |code, read|
      client, api, = core_client(max_retries: 0)
      api.reply_raw(400, %({"err":true,"message":"Refused","code":#{code}}))

      error = with_quiet_warnings { raised { client.call("list.all") } }

      assert_kind_of Newsman::APIError, error, code
      assert_equal [read, "Refused"], [error.code, error.message], code
    end
  end

  test "reads a message that is not text as text" do
    [%w[12 12], ["1.0", "1"], ["2.5", "2.5"], %w[true true], %w[false false]].each do |message, read|
      client, api, = core_client
      api.reply_raw(400, %({"err":true,"message":#{message},"code":9}))

      error = raised { client.call("subscriber.saveSubscribe") }

      assert_kind_of Newsman::APIError, error
      assert_equal read, error.message
    end
  end

  test "keeps the http status of an envelope that did not come with 400" do
    client, api, = core_client
    api.reply_error(403, "Invalid API Key", status: 200)

    error = raised { client.call("list.all") }

    assert_instance_of Newsman::AuthenticationError, error
    assert_equal 200, error.status
  end

  test "treats a plain not found page as an invalid response" do
    client, api, = core_client(max_retries: 0)
    api.reply_raw(404, "<html>Not Found</html>", { "content-type" => "text/html" })

    error = raised { client.call("list.all") }

    assert_instance_of Newsman::InvalidResponseError, error
    assert_equal [404, "list.all", "<html>Not Found</html>"], [error.status, error.operation, error.body_excerpt]
    assert_equal "NewsMAN answered list.all with HTTP 404 and a body that is not JSON.", error.message
  end

  test "treats a json answer with a status other than 200 as an invalid response" do
    client, api, = core_client(max_retries: 0)
    api.reply_raw(502, '{"ok":true}')

    error = raised { client.call("list.all") }

    assert_instance_of Newsman::InvalidResponseError, error
    assert_includes error.message, "HTTP 502 and no error envelope"
    assert_equal '{"ok":true}', error.body_excerpt
  end

  test "keeps only the first 500 bytes of an unexpected body" do
    client, api, = core_client(max_retries: 0)
    api.reply_raw(200, "x" * 2000)

    assert_equal 500, raised { client.call("list.all") }.body_excerpt.length
  end

  test "treats a body that is not json as an invalid response" do
    ["", "NaN", "Infinity", "[1, -Infinity]", '{"err":true,"message":"Refused","code":NaN}', "{'list_id': 1}",
     "[" * 100_000].each do |body|
      client, api, = core_client(max_retries: 0)
      api.reply_raw(200, body)

      error = raised { client.call("list.all") }

      assert_instance_of Newsman::InvalidResponseError, error, body[0, 50]
      assert_equal "NewsMAN answered list.all with HTTP 200 and a body that is not JSON.", error.message
    end
  end

  test "turns a network failure into a transport error" do
    client, api, = core_client(max_retries: 0)
    api.fail("The request to api.newsman.app failed: Connection reset by peer.")

    error = raised { client.call("list.all") }

    assert_instance_of Newsman::TransportError, error
    assert_kind_of Newsman::Error, error
    refute_predicate error, :connection_failed?
    refute_predicate error, :timed_out?
    assert_equal "The request to api.newsman.app failed: Connection reset by peer.", error.message
  end

  test "knows when the connection could not be made" do
    client, api, = core_client(max_retries: 0)
    api.fail(connection_failed: true, reason_code: "CONNECT")

    error = raised { client.call("list.all") }

    assert_predicate error, :connection_failed?
    assert_equal "CONNECT", error.reason_code
  end

  test "refuses the operation name and sends nothing" do
    ["list", "list.", ".all", "List.all", "list.all.more", "list/all", "list.al l", "", "list.all\n", " list.all",
     "list.all?x=1", "../list.all", "liste.touté", nil, 5, ["list.all"]].each do |operation|
      client, api, = core_client

      error = raised { client.call(operation) }

      assert_instance_of Newsman::InvalidArgumentError, error, operation.inspect
      assert_equal NOT_SENT, error.message
      assert_equal 0, api.count
    end
  end

  test "refuses parameters that are not a hash and sends nothing" do
    [[1000], [["list_id", 1000]], "list_id=1000", 1000, Set[1000]].each do |params|
      client, api, = core_client
      [-> { client.call("list.count", params) }, -> { client.call_csv("newsletter.all", params) },
       -> { client.paginate("subscriber.search", params) }].each do |call|
        error = raised { call.call }

        assert_instance_of Newsman::InvalidArgumentError, error, params.inspect
        assert_includes error.message, "must be a Hash of parameter name => value"
      end
      assert_equal 0, api.count
    end
  end

  test "names the operation when a request is built from what is not a hash" do
    error = assert_raises(Newsman::InvalidArgumentError) { Newsman::Encoding.normalize("list.count", [1000]) }

    assert_equal "The parameters of list.count must be a Hash of parameter name => value.", error.message
  end

  test "takes nil in place of the parameters as no parameters" do
    client, api, = core_client
    api.reply([])

    assert_equal [], client.call("list.all", nil)
    assert_equal "https://api.newsman.app/v2/list/all", api.last.url
  end

  test "refuses a parameter name that is not text and sends nothing" do
    [{ 1 => "a" }, { "" => 1 }, { nil => 1 }, { ["list_id"] => 1 }, { "": 1 }].each do |params|
      client, api, = core_client

      error = raised { client.call("list.count", params) }

      assert_instance_of Newsman::InvalidArgumentError, error, params.inspect
      assert_equal "The parameters of list.count must be a Hash of parameter name => value.", error.message
      assert_equal 0, api.count
    end
  end

  test "refuses text that is not valid utf8 and sends nothing" do
    client, api, = core_client

    in_a_query = raised { client.call("list.count", list_id: "\xff") }
    in_a_name = raised { client.call("list.count", { "\xff" => 1 }) }
    in_a_body = raised { client.call("subscriber.saveSubscribe", firstname: "a\xff") }
    in_a_body_name = raised { client.call("subscriber.saveSubscribe", { "\xff" => 1 }) }

    assert_instance_of Newsman::InvalidArgumentError, in_a_query
    assert_equal "The parameter list_id cannot be sent: it is not valid UTF-8 text.", in_a_query.message
    assert_instance_of Newsman::InvalidArgumentError, in_a_name
    assert_instance_of Newsman::InvalidArgumentError, in_a_body
    assert_equal "The parameters cannot be sent: a value is not valid UTF-8 text.", in_a_body.message
    assert_instance_of Newsman::InvalidArgumentError, in_a_body_name
    assert_equal 0, api.count
  end

  test "sends text of another encoding as utf8" do
    client, api, = core_client
    api.reply(1).reply(1)
    client.call("list.count", list_id: "Ștefan".encode("UTF-16LE"))
    query = api.last.params["list_id"]
    client.call("subscriber.saveSubscribe", firstname: "é".encode("ISO-8859-1"))

    assert_equal "Ștefan", query
    assert_equal "é", api.last.params["firstname"]
  end

  test "refuses a value that has no json form" do
    loop = {}
    loop["self"] = loop
    looping_list = []
    looping_list << looping_list
    deep = []
    600.times { deep = [deep] }
    [loop, looping_list, deep, Object.new, Set[1, 2], Float::NAN, Float::INFINITY, -Float::INFINITY,
     Rational(1, 3), Complex(0, 1), { "deep" => [{ "inside" => Complex(0, 1) }] },
     { "a" => Newsman::NOT_GIVEN }].each do |value|
      client, api, = core_client
      in_a_body = raised { client.call("subscriber.saveSubscribe", { "props" => value }) }
      in_a_query = raised { client.call("list.count", { "list_id" => value }) }

      assert_instance_of Newsman::InvalidArgumentError, in_a_body, value.class.name
      assert_includes in_a_body.message, "The parameters cannot be encoded as JSON", value.class.name
      assert_instance_of Newsman::InvalidArgumentError, in_a_query, value.class.name
      assert_equal 0, api.count
    end
  end

  test "says a value that contains itself has no json form" do
    loop = {}
    loop["self"] = loop
    client, = core_client

    assert_equal "The parameters cannot be encoded as JSON: a value contains itself.",
                 raised { client.call("subscriber.saveSubscribe", props: loop) }.message
  end

  test "sends a value nested deep and the same value twice" do
    client, api, = core_client
    api.reply(1)
    deep = 1
    300.times { deep = [deep] }
    twice = { "a" => 1 }
    client.call("subscriber.saveSubscribe", props: { "deep" => deep, "one" => twice, "two" => twice })

    assert_equal({ "a" => 1 }, api.last.params["props"]["two"])
    assert_equal 1, api.last.params["props"]["deep"].flatten.first
  end

  test "every error is a newsman error caught with one rescue" do
    errors = [
      Newsman::APIError.new("m", 1, "a.b"), Newsman::RateLimitError.new("m", 15, "a.b"),
      Newsman::AuthenticationError.new("m", 21, "a.b"), Newsman::AccessDeniedError.new("m", 403, "a.b"),
      Newsman::MissingParameterError.new("m", 407, "a.b"), Newsman::UnknownOperationError.new("m", 404, "a.b"),
      Newsman::ServerError.new("m", 500, "a.b"), Newsman::TransportError.new("m"),
      Newsman::InvalidResponseError.new("m", operation: "a.b", status: 502, body: "body"),
      Newsman::InvalidArgumentError.new("m")
    ]

    errors.each do |error|
      caught = begin
        raise error
      rescue Newsman::Error => e
        e
      end

      assert_same error, caught
      assert_kind_of StandardError, error
      assert_equal "m", error.message
    end
    # Told apart by class: an API error is not one of the others.
    assert_equal(%w[APIError RateLimitError AuthenticationError AccessDeniedError MissingParameterError
                    UnknownOperationError ServerError],
                 errors.grep(Newsman::APIError).map { |error| error.class.name.split("::").last })
  end

  test "bad input is also an argument error and the other errors are not" do
    assert_kind_of ::ArgumentError, Newsman::InvalidArgumentError.new("m")
    refute_kind_of ::ArgumentError, Newsman::APIError.new("m", 1, "a.b")
    refute_kind_of ::ArgumentError, Newsman::TransportError.new("m")
    refute_kind_of SystemCallError, Newsman::TransportError.new("m")
    refute_kind_of IOError, Newsman::TransportError.new("m")
    refute_kind_of ::ArgumentError, Newsman::InvalidResponseError.new("m", operation: "a.b", status: 502, body: "")
  end

  test "tells the kinds of rate limit apart" do
    account = Newsman::RateLimitError.new("Api usage limit exceeded. Max 1000 calls", 15, "list.all")
    method = Newsman::RateLimitError.new("For method segment.all max 20 calls", 15, "segment.all")
    local = Newsman::RateLimitError.new("Client-side rate limit", 15, "list.all", 0)

    assert_equal [false, false], [account.method_limit?, account.client_side?]
    assert_predicate method, :method_limit?
    assert_predicate local, :client_side?
  end

  test "every api error class takes the message the code the operation and the status" do
    [Newsman::AccessDeniedError, Newsman::AuthenticationError, Newsman::MissingParameterError,
     Newsman::RateLimitError, Newsman::ServerError, Newsman::UnknownOperationError].each do |klass|
      error = klass.new("m", 1, "a.b")

      assert_kind_of Newsman::APIError, error
      assert_equal ["m", 1, "a.b", 400], [error.message, error.code, error.operation, error.status]
    end
  end

  test "the codes that mean the same on every operation" do
    codes = Newsman::ErrorCode

    assert_equal [15, 21, 403, 404, 407, 500, 501],
                 [codes::RATE_LIMIT, codes::INVALID_AUTHORIZATION_HEADER, codes::FORBIDDEN, codes::NOT_FOUND,
                  codes::MISSING_PARAM, codes::INTERNAL_ERROR, codes::NO_SUCH_USER]
  end

  test "builds the error of an envelope by code and message" do
    error = Newsman::APIError.build("invalid api key", 403, "list.all", 401)

    # The messages are matched whatever their case, from their start.
    assert_instance_of Newsman::AuthenticationError, error
    assert_equal [403, "list.all", 401], [error.code, error.operation, error.status]
    assert_instance_of Newsman::APIError, Newsman::APIError.build("The API Key: Invalid API Key", 403, "a.b")
    assert_instance_of Newsman::APIError, Newsman::APIError.build("Unknown methodology", 404, "a.b")
    assert_instance_of Newsman::APIError, Newsman::APIError.build("Internal ERROR", 0, "a.b")
  end

  test "shows the code and the operation when an api error is inspected" do
    error = Newsman::RateLimitError.new("Too many", 15, "list.all")

    assert_equal '#<Newsman::RateLimitError: "Too many" code=15 operation=list.all status=400>', error.inspect
    assert_equal "Too many", error.to_s
  end

  test "a transport error says nothing was sent only when it is told so" do
    error = Newsman::TransportError.new("The connection broke.")

    assert_equal [nil, false, false, nil],
                 [error.reason_code, error.connection_failed?, error.timed_out?, error.original]
    assert_predicate Newsman::TransportError.new("x", connection_failed: true), :connection_failed?
    assert_predicate Newsman::TransportError.new("x", timed_out: true, reason_code: "TIMEOUT"), :timed_out?
    assert_raises(::ArgumentError) { Newsman::TransportError.new("x", "ECONNRESET") }
  end

  test "a transport error survives marshalling" do
    error = Newsman::TransportError.new("x", reason_code: "TIMEOUT", connection_failed: true, timed_out: true)

    copy = Marshal.load(Marshal.dump(error))

    assert_equal ["x", "TIMEOUT", true, true],
                 [copy.message, copy.reason_code, copy.connection_failed?, copy.timed_out?]
  end

  test "an api error survives marshalling" do
    copy = Marshal.load(Marshal.dump(Newsman::APIError.build("Invalid API Key", 403, "list.all")))

    assert_instance_of Newsman::AuthenticationError, copy
    assert_equal ["Invalid API Key", 403, "list.all", 400], [copy.message, copy.code, copy.operation, copy.status]
  end

  test "an invalid response error survives marshalling" do
    error = Newsman::InvalidResponseError.new("Not JSON", operation: "list.all", status: 502, body: "<html>")

    copy = Marshal.load(Marshal.dump(error))

    assert_equal ["Not JSON", "list.all", 502, "<html>"], [copy.message, copy.operation, copy.status, copy.body_excerpt]
  end

  private

  # JSON prints a warning for a number out of the range of a Float ("1e400").
  def with_quiet_warnings
    verbose = $VERBOSE
    $VERBOSE = nil
    yield
  ensure
    $VERBOSE = verbose
  end
end
