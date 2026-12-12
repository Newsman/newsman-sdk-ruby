# frozen_string_literal: true

# Runs the SDK against the real API. It needs .env.local at the repository root (untracked):
#
#   NEWSMAN_LIVE=1 bundle exec ruby -Itest test/live/live_test.rb
#
# Reads only on the account; writes only on the test list, with ...@newsman.dev addresses.
# Nothing is sent to anyone.

$LOAD_PATH.unshift(File.expand_path("../../lib", __dir__))
require "newsman/sdk"
require "minitest/autorun"

class LiveTest < Minitest::Test
  ENV_FILE = File.expand_path("../../.env.local", __dir__)

  def self.test(name, &) = define_method("test_#{name.gsub(/[^A-Za-z0-9]+/, "_")}", &)

  def setup
    skip "set NEWSMAN_LIVE=1 to run the live checks" unless ENV["NEWSMAN_LIVE"] == "1"
    skip "no .env.local" unless File.exist?(ENV_FILE)

    @env = File.readlines(ENV_FILE, chomp: true).each_with_object({}) do |line, out|
      line = line.strip
      next if line.empty? || line.start_with?("#")

      key, value = line.split("=", 2)
      out[key] = value.to_s.delete_prefix('"').delete_suffix('"').delete_prefix("'").delete_suffix("'")
    end
    @client = Newsman::Client.new(@env.fetch("NEWSMAN_API_TOKEN"), user_agent_suffix: "newsman-sdk-ruby-live-tests")
    @list_id = @env.fetch("NEWSMAN_TEST_LIST_ID")
    @email = @env.fetch("NEWSMAN_TEST_EMAIL")
    raise "the test address must be on newsman.dev" unless @email.end_with?("@newsman.dev")
  end

  test "list.all reads the lists" do
    lists = @client.list.all

    assert(lists.any? do |l|
      l["list_id"].to_s.strip == @list_id
    end, "the test list is not among the #{lists.length} lists")
  end

  test "an unknown subscriber is an API error" do
    error = assert_raises(Newsman::APIError) do
      @client.subscriber.get_by_email(list_id: @list_id, email: "nobody-sdk-ruby@newsman.dev")
    end
    puts "\n  unknown subscriber: code #{error.code}: #{error.message}"
  end

  test "a GET operation sent as POST answers the same" do
    via_get = @client.call("list.count", list_id: @list_id)
    via_post = @client.call("list.count", list_id: @list_id, padding: "x" * 5000)

    assert_equal via_get, via_post
  end

  test "a wrong key is an authentication error" do
    client = Newsman::Client.new("#{@client.user_id}-0000000000000000000000000000dead", max_retries: 0)
    error = assert_raises(Newsman::AuthenticationError) { client.list.all }
    assert_equal 403, error.code
  end

  test "names a missing parameter and an unknown namespace" do
    error = assert_raises(Newsman::MissingParameterError) { @client.call("list.count") }
    assert_equal "list_id", error.parameter
    assert_raises(Newsman::UnknownOperationError) { @client.call("nope.nope") }
  end

  test "reads a CSV answer" do
    text = @client.newsletter.all_csv(list_id: @list_id, limit: 2)

    assert_includes text.lines.first, ","
  end

  test "walks the subscribers page by page" do
    rows = @client.paginate("subscriber.search", { list_id: @list_id, keywords: "", status: "subscribed" },
                            page_size: 3).first(10)

    assert_operator rows.length, :>=, 4, "not enough rows to page"
    rows.each { |row| refute_nil row["email"] }
  end

  test "walks the history to the same entries as one call" do
    all = @client.call("list.subscribersHistory", list_id: @list_id, count: 5000, before_timestamp: 0)
    skip "the history of the test list is too short to page" if all.length < 8
    wanted = all.first(60)
    [4, 7, 50].each do |size|
      # Other checks of this run may add newer entries meanwhile: start from the same entry.
      walked = @client.paginate("list.subscribersHistory", { list_id: @list_id }, page_size: size)
                      .lazy.reject { |entry| entry["timestamp"].to_f > wanted.first["timestamp"].to_f }
                      .first(wanted.length)

      assert_equal wanted, walked, "page size #{size}"
    end
  end

  # Writes: the test list only, the test address only.

  def save
    @client.subscriber.save_subscribe(list_id: @list_id, email: @email, firstname: "12.50", lastname: "1e3",
                                      ip: "203.0.113.10", props: { sdk_check: "yes" }).to_s
  end

  test "keeps values that look like numbers through a save and a read" do
    id = save
    s = @client.subscriber.get_by_email(list_id: @list_id, email: @email)

    assert_equal ["12.50", "1e3", id, "yes"],
                 [s["firstname"], s["lastname"], s["subscriber_id"].to_s, s.dig("props", "sdk_check")]
  end

  test "keeps values that look like other types through an update" do
    id = save

    assert @client.call("subscriber.update", subscriber_id: id, email: @email, firstname: "true", lastname: '"quoted"')
    s = @client.call("subscriber.get", subscriber_id: id)

    assert_equal ["true", '"quoted"'], [s["firstname"], s["lastname"]]
  end

  test "stores the same text without the protection as a number" do
    id = save
    @client.with(text_protection: false).call("subscriber.update", subscriber_id: id, email: @email,
                                                                   firstname: "Sdk", lastname: "1e3")
    # A read right after an update was seen to give the value from before: read again.
    last = "1e3"
    4.times do
      last = @client.call("subscriber.get", subscriber_id: id)["lastname"].to_s
      break unless last == "1e3"

      sleep 1.5
    end

    refute_equal "1e3", last, "stored as text even without the protection"
    puts "\n  without the protection, 1e3 was stored as #{last.inspect}"
  end

  test "carries a JSON array in a GET request" do
    save
    rows = @client.call("subscriber.getSubscribersBatch", list_id: @list_id, subscribers: [@email])

    assert_equal([@email], rows.map { |r| r["email"] })
  end

  test "saves reads renders and deletes a stored template" do
    account = @env["NEWSMAN_SMTP_ACCOUNT_ID"].to_s
    skip "no SMTP account" if account.empty?
    where = { list_id: @list_id, account_id: account }
    id = "sdk_ruby_live_test_html"
    begin
      assert @client.call("transactional.templateSave", **where, template_id: id, type: "html",
                                                                 content: "<p>Hello {{name}}</p>")
      assert_equal "<p>Hello {{name}}</p>",
                   @client.call("transactional.templateGet", **where, template_id: id)["content"]
      rendered = @client.call("transactional.templateRender", **where, template_id: id, template_engine: "handlebars",
                                                                       params: { name: "Ana & <b>" })

      assert_equal "<p>Hello Ana &amp; &lt;b&gt;</p>", rendered["content"]
    ensure
      assert @client.call("transactional.templateDelete", **where, template_id: id)
      refute_includes @client.call("transactional.templateAll", **where).to_h.keys, id
    end
  end

  test "imports two test subscribers and follows the import" do
    importer = Newsman::SubscriberImporter.new(@client)
    ids = importer.import(@list_id, [
                            { "email" => "sdk-ruby-import-1@newsman.dev", "firstname" => "Ruby One" },
                            { "email" => "sdk-ruby-import-2@newsman.dev", "firstname" => "1e3" }
                          ])

    assert_equal 1, ids.length
    statuses = importer.wait_until_done(ids, timeout: 180)
    puts "\n  import #{ids.first}: #{statuses.inspect[0, 200]}"
    s = @client.subscriber.get_by_email(list_id: @list_id, email: "sdk-ruby-import-2@newsman.dev")

    assert_equal "1e3", s["firstname"]
  end
end
