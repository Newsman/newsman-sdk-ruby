# frozen_string_literal: true

require_relative "core_support"

# Text values NewsMAN would turn into a number, a boolean or null are sent so they survive.
class TextProtectionTest < Minitest::Test
  include CoreClient

  # What subscriber.saveSubscribe carries for the given parameters.
  def sent_body(params, settings = {})
    client, api, = core_client(**settings)
    api.reply(1)
    client.call("subscriber.saveSubscribe",
                { "list_id" => 1, "email" => "a@newsman.dev", "ip" => "0.0.0.0" }.merge(params))
    api.last.params
  end

  test "sends the last name so it survives the json decode step" do
    [["1e3", '"1e3"'], ["123", '"123"'], ["null", '"null"'], ["true", '"true"'], ["false", '"false"'],
     ['"quoted"', '"\\"quoted\\""'], [" 12 ", '" 12 "'], ["[1]", '"[1]"'], ["-0.5", '"-0.5"'], ["{}", '"{}"'],
     ['{"a":"é"}', '"{\\"a\\":\\"é\\"}"']].each do |value, sent|
      assert_equal sent, sent_body("lastname" => value)["lastname"], value
    end
  end

  test "leaves the plain text untouched" do
    ["Popescu", "O'Neil", "1e", "nul", "12 13", 'a"b', "{a}", "NaN", "Infinity", "-Infinity", "1_000", "0x1F", "01",
     "+1", ".5", "True", "None", "nil"].each do |value|
      assert_equal value, sent_body("lastname" => value)["lastname"]
    end
  end

  test "does not quote an email an id given as a number or an empty text" do
    body = sent_body("firstname" => "")

    assert_equal "a@newsman.dev", body["email"]
    assert_equal 1, body["list_id"]
    assert_equal "", body["firstname"]
  end

  test "does not quote an id given as text its type is not text only" do
    client, api, = core_client
    api.reply(1)
    client.call("subscriber.saveSubscribe", list_id: "1234", email: "a@newsman.dev", ip: "0.0.0.0")

    assert_equal "1234", api.last.params["list_id"]
  end

  test "still sends a nil name as null" do
    body = sent_body("firstname" => nil)

    assert body.key?("firstname")
    assert_nil body["firstname"]
  end

  test "leaves a value that is not text as it is" do
    body = sent_body("firstname" => 123, "lastname" => true)

    assert_equal 123, body["firstname"]
    assert_same true, body["lastname"]
  end

  test "leaves the ip parameter alone" do
    assert_equal "10", sent_body("ip" => "10")["ip"]
  end

  test "leaves the values inside props alone" do
    assert_equal({ "code" => "1e3", "n" => "null" }, sent_body("props" => { "code" => "1e3", "n" => "null" })["props"])
  end

  test "leaves a parameter the registry does not know alone" do
    assert_equal "123", sent_body("extra_id" => "123")["extra_id"]
  end

  test "leaves the parameters of an operation it does not know alone" do
    client, api, = core_client
    api.reply(1)
    client.call("future.newThing", lastname: "123")

    assert_equal({ "lastname" => "123" }, api.last.params)
  end

  test "protects prop value unless prop name names a phone or an ip" do
    client, api, = core_client
    sent = lambda do |name, value|
      api.reply(true)
      client.call("subscriber.updateProp", subscriber_id: 1, prop_name: name, prop_value: value)
      api.last.params["prop_value"]
    end

    assert_equal "712345678", sent.call("phone", "712345678")
    assert_equal "712345678", sent.call("telephone", "712345678")
    assert_equal "10", sent.call("ip", "10")
    assert_equal '"712345678"', sent.call("code", "712345678")
    assert_equal '"712345678"', sent.call("Phone", "712345678")
    # "0712345678" is not JSON (a number does not start with 0): there is nothing to protect.
    assert_equal "0712345678", sent.call("phone", "0712345678")
    assert_equal "0712345678", sent.call("code", "0712345678")
  end

  test "protects text in the query string of a get" do
    client, api, = core_client
    api.reply([])
    client.call("subscriber.search", list_id: 1, keywords: "123", status: "subscribed")

    assert_includes api.last.url, "keywords=%22123%22"
    assert_includes api.last.url, "status=subscribed"
  end

  test "protects the same way through a generated method" do
    client, api, = core_client
    api.reply(1)
    client.subscriber.save_subscribe(list_id: 1, email: "a@newsman.dev", firstname: "true", lastname: "Pop",
                                     ip: "0.0.0.0")

    assert_equal '"true"', api.last.params["firstname"]
    assert_equal "Pop", api.last.params["lastname"]
  end

  test "protects text given in another encoding" do
    assert_equal '"123"', sent_body("lastname" => "123".encode("UTF-16LE"))["lastname"]
  end

  test "can be switched off" do
    assert_equal "1e3", sent_body({ "lastname" => "1e3" }, { text_protection: false })["lastname"]
  end

  test "can be switched off for one call" do
    client, api, = core_client
    api.reply(1).reply(1)
    client.with(text_protection: false).call("subscriber.saveSubscribe", lastname: "1e3")
    off = api.last.params["lastname"]
    client.call("subscriber.saveSubscribe", lastname: "1e3")

    assert_equal "1e3", off
    assert_equal '"1e3"', api.last.params["lastname"]
  end

  # -- the function itself --------------------------------------------------------------------

  TYPES = { "prop_name" => "string", "prop_value" => "string", "note" => "string", "maybe" => "null|string" }.freeze

  def protect(params, types = TYPES) = Newsman::Encoding.protect_text(params.to_a, types).to_h

  test "leaves the value of a phone property alone and only that" do
    assert_equal({ "prop_name" => "phone", "prop_value" => "0712", "note" => '"123"' },
                 protect({ "prop_name" => "phone", "prop_value" => "0712", "note" => "123" }))
    assert_equal "712", protect({ "prop_name" => "phone", "prop_value" => "712" })["prop_value"]
  end

  test "protects the value of any other property" do
    assert_equal({ "prop_name" => "age", "prop_value" => '"18"' },
                 protect({ "prop_name" => "age", "prop_value" => "18" }))
  end

  test "protects a parameter typed as text or null and no other type" do
    types = TYPES.merge("id" => "integer|string", "flag" => "boolean|string", "any" => "")
    params = { "maybe" => "null", "id" => "12", "flag" => "true", "any" => "1", "unknown" => "2" }

    assert_equal params.merge("maybe" => '"null"'), protect(params, types)
  end

  test "gives new pairs and leaves the ones it was given in their order" do
    pairs = [%w[note 123]]

    assert_equal [["note", '"123"']], Newsman::Encoding.protect_text(pairs, TYPES)
    assert_equal [%w[note 123]], pairs
    assert_equal %w[b note a], Newsman::Encoding.protect_text([%w[b x], %w[note 1], ["a", 2]], TYPES).map(&:first)
  end
end
