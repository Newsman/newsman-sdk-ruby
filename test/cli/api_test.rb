# frozen_string_literal: true

require_relative "cli_support"

# newsman api: calling any operation from the command line.
class CLIAPITest < Minitest::Test
  include CLITestSupport

  test "prints the result of a read operation" do
    api = mock_api.reply([{ "list_id" => 5, "list_name" => "Main" }])
    run = cli(["api", "list.all"], api: api)

    assert_equal 0, run.code
    assert_equal [{ "list_id" => 5, "list_name" => "Main" }], decoded(run.out)
    assert_includes run.out, "\n    "
    assert_equal "", run.err
  end

  test "sends a read operation as GET with the parameters in the URL" do
    api = mock_api.reply({ "email" => "john@example.org" })
    cli(["api", "subscriber.getByEmail", "--list_id=1000", "--email", "john@example.org"], api: api)

    request = last(api)

    assert_equal "GET", request.http_method
    assert_equal "https://api.newsman.app/v2/subscriber/getByEmail?list_id=1000&email=john%40example.org", request.url
  end

  test "carries the token and an agent that names the command line tool" do
    api = mock_api.reply([])
    cli(["api", "list.all"], api: api)

    headers = last(api).headers

    assert_equal "Bearer #{TOKEN}", headers["authorization"]
    assert_match(%r{\Anewsman-sdk-ruby/#{Regexp.escape(Newsman::VERSION)} ruby/\d+\.\d+\.\d+ cli\z},
                 headers["user-agent"])
  end

  test "takes typed values, JSON values, files and dashes for underscores" do
    File.write(File.join(tmp_path, "name.txt"), "From a file")
    api = mock_api.reply(77)
    run = cli(["api", "subscriber.saveSubscribe", "--list-id=1000", "--email=a@newsman.dev",
               "--firstname:file=#{File.join(tmp_path, "name.txt")}", "--lastname:json=null", "--ip=0.0.0.0",
               '--props={"city":"Cluj","age":30}', "--compact"], api: api)

    assert_equal 0, run.code
    assert_equal "77\n", run.out
    assert_equal "POST", last(api).http_method
    assert_equal({ "list_id" => 1000, "email" => "a@newsman.dev", "firstname" => "From a file", "lastname" => nil,
                   "ip" => "0.0.0.0", "props" => { "city" => "Cluj", "age" => 30 } }, last(api).params)
  end

  test "keeps digits a text for a text parameter and takes true and false as booleans" do
    coupon = cli(["api", "coupons.addCoupon", "--list-id=1000", "--name=2026", "--type=0", "--status=1",
                  "--type-data={}", "--expire=False", "--dry-run"])

    # A text of digits travels in quotes, so NewsMAN keeps it a text; a number does not.
    assert_equal({ "list_id" => 1000, "name" => '"2026"', "type" => '"0"', "status" => 1, "type_data" => {},
                   "expire" => false }, decoded(coupon.out)["body"])

    variant = cli(["api", "abtest.createVariant", "--newsletter-id=7", "--html=True", "--text=false", "--props=[]",
                   "--dry-run"])

    assert_equal({ "newsletter_id" => 7, "html" => true, "text" => false, "props" => [] },
                 decoded(variant.out)["body"])
  end

  test "takes null and an empty value where a parameter may be null and a list as JSON" do
    body = lambda do |segments|
      run = cli(["api", "import.jsonl", "--list-id=5", "--segments=#{segments}", "--json-lines=x", "--dry-run"])
      decoded(run.out)["body"]["segments"]
    end

    assert_nil body.call("null")
    assert_nil body.call("NULL")
    assert_nil body.call("")
    assert_equal [3, 4], body.call("[3, 4]")

    wrong = cli(["api", "import.jsonl", "--list-id=5", "--segments=abc", "--json-lines=x", "--dry-run"])

    assert_equal 2, wrong.code
    assert_includes wrong.err, '--segments takes array or null; "abc" is not one.'
  end

  test "keeps a text that looks like a list a text where the parameter is a text" do
    run = cli(["api", "coupons.addCoupon", "--list-id=1000", "--name=[1]", "--type=x", "--status=1",
               "--type-data={}", "--expire=false", "--dry-run"])

    # In quotes: the SDK keeps it a text on its way to NewsMAN.
    assert_equal '"[1]"', decoded(run.out)["body"]["name"]
  end

  test "keeps the word true a text where the parameter is a text" do
    run = cli(["api", "coupons.addCoupon", "--list-id=1000", "--name=true", "--type=x", "--status=1",
               "--type-data={}", "--expire=false", "--dry-run"])

    assert_equal '"true"', decoded(run.out)["body"]["name"]
  end

  test "takes a short option with its value after the equals sign" do
    run = cli(["api", "subscriber.getByEmail", "-p=list_id=5", "-p=email=a@b.ro", "--dry-run"])

    assert_equal 0, run.code
    assert_includes decoded(run.out)["url"], "list_id=5&email=a%40b.ro"
  end

  test "takes what follows two dashes as arguments, never as options" do
    input = Newsman::CLI::Input.new(["api", "--compact", "--", "--dry-run", "list.all"])

    assert_equal "api", input.command
    assert_equal 2, input.argument_count
    assert_equal "--dry-run", input.argument(0)
    assert_equal "list.all", input.argument(1)
    assert input.flag("compact")
    refute input.flag("dry-run")
  end

  test "sends a required parameter that may be null as null when it is left out" do
    api = mock_api.reply(77)
    cli(["api", "subscriber.saveSubscribe", "--list_id=1", "--email=a@newsman.dev", "--ip=0.0.0.0"], api: api)

    assert_equal({ "list_id" => 1, "email" => "a@newsman.dev", "firstname" => nil, "lastname" => nil,
                   "ip" => "0.0.0.0", "props" => nil }, last(api).params)
  end

  test "reads the parameters from the standard input and options override them" do
    api = mock_api.reply({})
    cli(["api", "subscriber.getByEmail", "--data=-", "--email=b@newsman.dev"],
        api: api, stdin: '{"list_id": 9, "email": "a@newsman.dev"}')

    assert_equal({ "list_id" => "9", "email" => "b@newsman.dev" }, last(api).params)
  end

  test "reads the parameters from a file and takes -p for a name that clashes with an option" do
    File.write(File.join(tmp_path, "data.json"), '{"list_id": 9}')
    api = mock_api.reply({})
    cli(["api", "subscriber.getByEmail", "--data=@#{File.join(tmp_path, "data.json")}", "-p", "email=a@newsman.dev"],
        api: api)

    assert_equal({ "list_id" => "9", "email" => "a@newsman.dev" }, last(api).params)
  end

  USAGE_ERRORS = {
    "no operation" => ["api"],
    "an unknown parameter" => ["api", "list.all", "--nope=1"],
    "a missing parameter" => ["api", "subscriber.getByEmail", "--list_id=1"],
    "a value of the wrong kind" => ["api", "import.csvfile", "--list_id=1", "--segments=abc", "--csv_data=x"],
    "JSON that is not" => ["api", "subscriber.getByEmail", "--list_id:json={", "--email=a@b.ro"],
    "a file that is not there" => ["api", "subscriber.getByEmail", "--list_id=1", "--email:file=/nonexistent/x"],
    "data that is a list" => ["api", "list.all", "--data=[1]"],
    "data that is a number" => ["api", "list.all", "--data=5"],
    "data that is null" => ["api", "list.all", "--data=null"],
    "-p without a name" => ["api", "list.all", "-p", "=1"],
    "--all on an operation without pages" => ["api", "list.all", "--all"],
    "a page size that is not a number" => ["api", "newsletter.all", "--list_id=1", "--all", "--page-size=x"],
    "an option without its value" => ["api", "subscriber.getByEmail", "--list_id"]
  }.freeze

  test "is a usage error and nothing is sent" do
    USAGE_ERRORS.each do |name, argv|
      run = cli(argv)

      assert_equal 2, run.code, name
      assert_equal "", run.out, name
      assert run.err.start_with?("Error: "), "#{name}: #{run.err}"
      assert_empty run.api.requests, name
    end
  end

  test "JSON with values that are not JSON is refused" do
    %w[NaN Infinity -Infinity].each do |value|
      run = cli(["api", "list.all", "--data={\"a\": #{value}}", "--dry-run"])

      assert_equal 2, run.code, value

      typed = cli(["api", "subscriber.getByEmail", "--list_id:json=#{value}", "--email=a@b.ro", "--dry-run"])

      assert_equal 2, typed.code, value
      assert_includes typed.err, "--list_id:json is not valid JSON"
    end
  end

  test "refuses -p without an equals sign even for a parameter the operation has" do
    run = cli(["api", "subscriber.getByEmail", "--list_id=1", "-p", "email"])

    assert_equal 2, run.code
    assert run.err.start_with?('Error: -p takes name=value; "email" is not.')
    assert_empty run.api.requests
  end

  test "names the closest parameter for a mistyped one" do
    run = cli(["api", "subscriber.getByEmail", "--list_id=1", "--emial=a@b.ro"])

    assert_includes run.err, 'subscriber.getByEmail has no parameter "emial". Did you mean "email"?'
    assert_includes run.err, "Its parameters: list_id, email."
  end

  test "refuses a positional parameter and names the parameters of the operation" do
    run = cli(["api", "subscriber.getByEmail", "1000", "a@b.ro"])

    assert_equal 2, run.code
    assert_includes run.err, 'Unexpected argument "1000". Parameters are given as --name=value.'
    assert_includes run.err, "subscriber.getByEmail takes --list_id, --email."
    assert_empty run.api.requests
  end

  test "follows all the pages up to the item limit and prints JSON lines" do
    api = mock_api.reply([{ "n" => 1 }, { "n" => 2 }]).reply([{ "n" => 3 }, { "n" => 4 }]).reply([{ "n" => 5 }])
    run = cli(["api", "newsletter.all", "--list_id=1", "--all", "--page-size=2", "--max-items=3", "--jsonl"],
              api: api)

    assert_equal 0, run.code
    assert_equal "{\"n\":1}\n{\"n\":2}\n{\"n\":3}\n", run.out
    assert_equal 2, api.requests.length
    assert_equal "1", api.requests[1].params["start"]
    assert_equal "2", api.requests[1].params["limit"]
  end

  test "prints every item of all the pages as one list" do
    api = mock_api.reply([{ "n" => 1 }, { "n" => 2 }]).reply([{ "n" => 3 }])
    run = cli(["api", "newsletter.all", "--list_id=1", "--all", "--page-size=2", "--compact"], api: api)

    assert_equal "[{\"n\":1},{\"n\":2},{\"n\":3}]\n", run.out
  end

  test "does not ask for the paging parameters with all, also where the API requires them" do
    api = mock_api.reply([{ "code" => "A" }])
    run = cli(["api", "coupons.getCouponCodes", "--list_id=1", "--coupon_id=c1", "--filter:json=[]", "--all",
               "--compact"], api: api)

    assert_equal 0, run.code
    assert_equal "[{\"code\":\"A\"}]\n", run.out
    assert_equal "1", last(api).params["start"]
    assert_equal "1000", last(api).params["limit"]

    without = cli(["api", "coupons.getCouponCodes", "--list_id=1", "--coupon_id=c1", "--filter:json=[]"])

    assert_equal 2, without.code
    assert_includes without.err, "coupons.getCouponCodes needs --start, --limit."
  end

  test "prints a list one item per line with jsonl" do
    api = mock_api.reply([{ "a" => 1 }, { "a" => 2 }])
    run = cli(["api", "list.all", "--jsonl"], api: api)

    assert_equal "{\"a\":1}\n{\"a\":2}\n", run.out
  end

  test "prints on one line with compact and an answer that is not a list with jsonl" do
    compact = cli(["api", "list.all", "--compact"], api: mock_api.reply([{ "a" => 1 }]))

    assert_equal "[{\"a\":1}]\n", compact.out

    spread = cli(["api", "list.all"], api: mock_api.reply([{ "a" => 1 }]))

    assert_equal "[\n    {\n        \"a\": 1\n    }\n]\n", spread.out

    one = cli(["api", "list.all", "--jsonl"], api: mock_api.reply({ "a" => { "b" => 2 } }))

    assert_equal "{\"a\":{\"b\":2}}\n", one.out
  end

  test "prints text outside ASCII as it is" do
    run = cli(["api", "list.all", "--compact"], api: mock_api.reply([{ "city" => "Iași" }]))

    assert_equal "[{\"city\":\"Iași\"}]\n", run.out
  end

  test "prints the CSV answer as it is from the CSV variant of the operation" do
    csv = "newsletter_id,subject\n7,Hello\n"
    api = mock_api.reply_csv(csv)
    run = cli(["api", "newsletter.all", "--list_id=5", "--csv"], api: api)

    assert_equal 0, run.code
    assert_equal csv, run.out
    assert_equal "https://api.newsman.app/v2/newsletter/all.csv", last(api).url.split("?").first
  end

  test "shows the CSV request of a dry run" do
    run = cli(["api", "newsletter.all", "--list_id=5", "--csv", "--dry-run"])

    assert_equal 0, run.code
    assert_includes decoded(run.out)["url"], "/newsletter/all.csv?"
  end

  test "needs no token for a dry run and shows the request without it" do
    run = cli(["api", "subscriber.saveSubscribe", "--list_id=5", "--email=a@newsman.dev", "--ip=0.0.0.0", "--dry-run"],
              env: {})

    assert_equal 0, run.code
    assert_equal({ "dry_run" => true, "operation" => "subscriber.saveSubscribe", "effect" => "write",
                   "http_method" => "POST", "url" => "https://api.newsman.app/v2/subscriber/saveSubscribe",
                   "body" => { "list_id" => 5, "email" => "a@newsman.dev", "firstname" => nil, "lastname" => nil,
                               "ip" => "0.0.0.0", "props" => nil } }, decoded(run.out))
    assert_equal "Dry run: nothing was sent.\n", run.err
    assert_empty run.api.requests
  end

  test "never shows the token in a dry run" do
    run = cli(["api", "subscriber.getByEmail", "--list_id=5", "--email=a@newsman.dev", "--dry-run", "--quiet"])

    refute_includes run.out + run.err, TOKEN.split("-")[1]
    assert_equal "", run.err
    assert_equal "GET", decoded(run.out)["http_method"]
    assert_nil decoded(run.out)["body"]
  end
end
