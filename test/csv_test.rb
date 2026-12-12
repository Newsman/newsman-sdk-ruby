# frozen_string_literal: true

require_relative "test_helper"
require_relative "../lib/newsman/testing"

# The CSV output format: call_csv and the generated ..._csv methods.
class CSVTest < Minitest::Test
  def setup
    @api = Newsman::Testing::MockAPI.new
    @client = @api.client
  end

  def raised
    yield

    flunk "Nothing was raised."
  rescue Newsman::Error => e
    e
  end

  test "returns the csv text from the csv url asking for csv or json" do
    @api.reply_csv("id,subject\n1,Hello\n")

    text = @client.newsletter.all_csv(list_id: 1)

    request = @api.last_request

    assert_equal "id,subject\n1,Hello\n", text
    assert_equal "https://api.newsman.app/v2/newsletter/all.csv?list_id=1", request.url
    assert_equal "text/csv, application/json", request.headers["accept"]
    assert_equal "GET", request.http_method
    assert_equal "newsletter.all", request.operation
  end

  test "call csv takes the parameters by name or as a hash" do
    @api.reply_csv("a\n1\n").reply_csv("a\n2\n")

    by_name = @client.call_csv("newsletter.all", list_id: 1, status: 5)
    first = @api.last_request.url
    as_hash = @client.call_csv("newsletter.all", { "list_id" => 1, "status" => 5 })

    assert_equal %W[a\n1\n a\n2\n], [by_name, as_hash]
    assert_equal "https://api.newsman.app/v2/newsletter/all.csv?list_id=1&status=5", first
    assert_equal first, @api.last_request.url
  end

  test "returns the text as it came whatever it looks like" do
    @api.reply_csv("").reply_csv("[1,2]").reply_csv("name\n„Ștefan”;€\r\n")

    assert_equal "", @client.call_csv("newsletter.all", list_id: 1)
    # CSV that happens to be JSON is still the file: the content type says so.
    assert_equal "[1,2]", @client.call_csv("newsletter.all", list_id: 1)
    assert_equal "name\n„Ștefan”;€\r\n", @client.call_csv("newsletter.all", list_id: 1)
  end

  test "takes any content type that is not json for the file" do
    @api.reply_raw(200, "a,b\n", { "Content-Type" => "application/octet-stream" })
    @api.reply_raw(200, "a,b\n", {})

    assert_equal "a,b\n", @client.call_csv("newsletter.all", list_id: 1)
    assert_equal "a,b\n", @client.call_csv("newsletter.all", list_id: 1)
  end

  test "sends a csv call of a write operation as post to the csv url" do
    @api.reply_csv("a\n")

    @client.call_csv("future.newThing", list_id: 1)

    request = @api.last_request

    assert_equal "POST", request.http_method
    assert_equal "https://api.newsman.app/v2/future/newThing.csv", request.url
    assert_equal '{"list_id":1}', request.body
    assert_equal "text/csv, application/json", request.headers["accept"]
  end

  test "raises an error envelope as an api error" do
    @api.reply_error(405, "Output format not allowed")

    error = raised { @client.call_csv("list.count", list_id: 1) }

    assert_kind_of Newsman::APIError, error
    assert_equal [405, "list.count", 400], [error.code, error.operation, error.status]
  end

  test "raises an error envelope that came with 200 too" do
    @api.reply_error(15, "Api usage limit exceeded. Max 1000 calls", status: 200)

    assert_kind_of(Newsman::RateLimitError, raised { @client.call_csv("newsletter.all", list_id: 1) })
  end

  test "treats a json answer to a csv call as an invalid response" do
    @api.reply([1, 2])

    error = raised { @api.client(max_retries: 0).call_csv("newsletter.all", list_id: 1) }

    assert_kind_of Newsman::InvalidResponseError, error
    assert_equal "NewsMAN answered newsletter.all with HTTP 200 and no CSV.", error.message
    assert_equal "[1,2]", error.body_excerpt
  end

  test "treats an answer that is not 200 as an invalid response" do
    @api.reply_raw(502, "<html>Bad Gateway</html>", { "content-type" => "text/html" })
    @api.reply_raw(204, "", { "content-type" => "text/csv" })
    client = @api.client(max_retries: 0)

    gateway = raised { client.call_csv("newsletter.all", list_id: 1) }
    empty = raised { client.call_csv("newsletter.all", list_id: 1) }

    assert_kind_of Newsman::InvalidResponseError, gateway
    assert_equal [502, "newsletter.all"], [gateway.status, gateway.operation]
    assert_equal "NewsMAN answered newsletter.all with HTTP 502 and no CSV.", gateway.message
    assert_kind_of Newsman::InvalidResponseError, empty
    assert_equal 204, empty.status
  end

  test "refuses a bad operation name before anything is sent" do
    assert_kind_of(Newsman::InvalidArgumentError, raised { @client.call_csv("newsletter/all") })
    assert_empty @api.requests
  end

  test "knows which operations can answer with csv" do
    assert_predicate Newsman.operation_info("newsletter.all"), :csv?
    assert_predicate Newsman.operation_info("automation.stats"), :csv?
    assert_predicate Newsman.operation_info("list.subscribersEvolution"), :csv?
    refute_predicate Newsman.operation_info("list.count"), :csv?
    assert_nil Newsman.operation_info("nope.nope")
  end

  test "the other csv operations have a csv method too" do
    %w[automation.stats list.subscribersEvolution].each do |operation|
      namespace, method = Newsman.operation_info(operation).ruby_name.split(".")

      assert_respond_to @client.public_send(namespace), "#{method}_csv"
    end
    refute_respond_to @client.list, :count_csv
  end
end
