# frozen_string_literal: true

require_relative "test_helper"

# The same requests as the PHP, Node.js, Python and Go SDKs, for the same input.
# test/contract/php-sdk.json is written by tools/export-contract.php of the PHP SDK.
class ContractTest < Minitest::Test
  include TestClient

  ERROR_CLASSES = {
    "ApiException" => Newsman::APIError, "RateLimitException" => Newsman::RateLimitError,
    "AuthenticationException" => Newsman::AuthenticationError,
    "AccessDeniedException" => Newsman::AccessDeniedError,
    "MissingParameterException" => Newsman::MissingParameterError,
    "UnknownOperationException" => Newsman::UnknownOperationError,
    "ServerException" => Newsman::ServerError
  }.freeze

  test "the contract is about the operations this SDK knows" do
    assert_equal contract["operations"].keys.sort, Newsman.operations
    assert_equal 212, Newsman.operations.length
    assert_equal contract["max_query_string_length"], Newsman::Client::MAX_QUERY_STRING_LENGTH
  end

  test "what is known of an operation" do
    contract["operations"].each do |id, known|
      op = Newsman.operation_info(id)

      assert_equal known["http"], op.http_method, id
      assert_equal known["risk"], op.risk.to_s, id
      assert_equal known["required"], op.params.select(&:required?).map(&:name), id
      assert_equal known["types"], op.params.to_h { |p| [p.name, p.types] }, id
      assert_equal known["types"].keys, op.params.map(&:name), id
      rate = op.rate_limit && { "bucket" => op.rate_limit.bucket, "calls" => op.rate_limit.calls,
                                "seconds" => op.rate_limit.seconds }
      if known["rate_limit"].nil?
        assert_nil rate, id
      else
        assert_equal known["rate_limit"], rate, id
      end

      assert_equal known["csv"], op.csv?, id
    end
  end

  def check_request(name, c)
    client, api, = new_test_client(text_protection: c["text_protection"])
    if c["csv"]
      api.reply_csv("a\n")
      client.call_csv(c["operation"], c["params"])
    else
      client.call(c["operation"], c["params"])
    end
    got = api.last

    assert_equal c["method"], got.http_method, name
    assert_equal c["url"], got.url, name
    if c["body"].nil?
      assert_nil got.body, name
    else
      assert_equal c["body"], got.body, name
    end

    assert_equal c["accept"], got.headers["Accept"], name
    if c["content_type"].nil?
      assert_nil got.headers["Content-Type"], name
    else
      assert_equal c["content_type"], got.headers["Content-Type"], name
    end

    assert_equal "Bearer #{TEST_TOKEN}", got.headers["Authorization"], name
  end

  test "the request of the documented example" do
    contract["operations"].each { |id, known| check_request(id, known["request"]) }
  end

  test "a request built from chosen input" do
    contract["requests"].each_with_index { |c, i| check_request("request #{i} (#{c["operation"]})", c) }
  end

  test "the error class of an error envelope" do
    contract["errors"].each do |c|
      error = Newsman::APIError.build(c["message"], c["code"], "list.all", 400)

      assert_instance_of ERROR_CLASSES.fetch(c["class"]), error, c["message"]
      assert_equal c["code"], error.code
      assert_equal c["message"], error.message
    end
  end
end
