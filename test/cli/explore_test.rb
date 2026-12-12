# frozen_string_literal: true

require_relative "cli_support"

# Help, version, list-methods and describe: exploring the API without a token.
class CLIExploreTest < Minitest::Test
  include CLITestSupport

  COMMANDS = %w[api describe list-methods lists subscriber subscribe unsubscribe import send-status login logout
                profiles doctor mcp].freeze

  # -- help and version ----------------------------------------------------------------------------

  test "shows the help without arguments and needs no token for it" do
    run = cli([], env: {})

    assert_equal 0, run.code
    assert_includes run.out, "NewsMAN command line tool (newsman-sdk-ruby #{Newsman::VERSION})"
    assert_includes run.out, "List the #{Newsman.operations.length} operations of the API"
    assert_includes run.out, "7 refused: read-only, or not confirmed"
  end

  test "shows the help of a command" do
    [%w[help import], %w[import --help], %w[import -h]].each do |argv|
      run = cli(argv, env: {})

      assert_equal 0, run.code, argv.inspect
      assert_includes run.out, "Usage: newsman import <list_id> <file> [options]"
      assert_includes run.out, "--wait-timeout=SEC"
      assert_includes run.out, 'Run "newsman help" for the options every command takes.'
    end
  end

  test "has a help text for every command the main help lists" do
    main = cli(["help"]).out
    COMMANDS.each do |command|
      assert_includes main, "  #{command}"
      run = cli(["help", command])

      assert_equal 0, run.code, command
      assert_includes run.out, "Usage: newsman #{command}"
    end
  end

  test "the help names Ruby where the other tools name their language" do
    every = cli(["help"]).out + COMMANDS.map { |command| cli(["help", command]).out }.join

    assert_includes cli(%w[help doctor]).out, "Checks the Ruby setup"
    %w[Node PHP Python Go].each { |language| refute_match(/\b#{language}\b/, every) }
  end

  test "the help of an unknown command is a usage error" do
    run = cli(%w[help nope])

    assert_equal 2, run.code
    assert_equal "Error: There is no command \"nope\". Run \"newsman help\".\n", run.err
  end

  test "prints the version" do
    [["version"], ["--version"], ["-V"]].each do |argv|
      run = cli(argv, env: {})

      assert_equal 0, run.code
      assert_equal "newsman-sdk-ruby #{Newsman::VERSION}\n", run.out
    end
  end

  test "suggests the command for a mistyped one" do
    run = cli(["subscribr"])

    assert_equal 2, run.code
    assert_includes run.err, 'Unknown command "subscribr". Did you mean "subscriber"?'
  end

  test "points an operation name given as a command to newsman api" do
    run = cli(["list.all"])

    assert_equal 2, run.code
    assert_includes run.err, '"list.all" is an API operation: run "newsman api list.all".'
  end

  # -- newsman list-methods ------------------------------------------------------------------------

  test "lists every operation as a table with a note on the error stream" do
    run = cli(["list-methods"], env: {})
    lines = run.out.rstrip.split("\n")

    assert_equal 0, run.code
    assert_match(/\AOPERATION +HTTP +EFFECT +SUMMARY\z/, lines[0])
    assert_equal Newsman.operations.length + 1, lines.length
    assert_includes run.err, "#{Newsman.operations.length} operations."
  end

  test "lists only the read operations" do
    rows = decoded(cli(["list-methods", "--read", "--json"]).out)

    assert_operator rows.length, :>, 50
    assert(rows.all? { |row| row["effect"] == "read" })
  end

  test "lists only the operations that change something" do
    rows = decoded(cli(["list-methods", "--write", "--json"]).out)

    assert_operator rows.length, :>, 50
    refute(rows.any? { |row| row["effect"] == "read" })
    assert_equal %w[delete send write], rows.map { |row| row["effect"] }.uniq.sort
  end

  test "lists a namespace as JSON" do
    rows = decoded(cli(["list-methods", "segment", "--json"]).out)

    assert(rows.all? { |row| row["operation"].start_with?("segment.") })
    assert_includes rows, { "operation" => "segment.delete", "http_method" => "POST", "effect" => "delete",
                            "summary" => "Removes a segment from the database" }
  end

  test "filters by search text and prints only the names" do
    run = cli(["methods", "subscriber", "--search=UNSUBSCRIBE", "--names"])

    assert_includes run.out.strip.split("\n"), "subscriber.saveUnsubscribe"
    refute_includes run.out, "subscriber.getByEmail"
    refute_includes run.out, " "
  end

  test "cuts a summary longer than 90 characters and leaves a shorter one whole" do
    lines = cli(%w[list-methods automation]).out.split("\n")
    long = lines.find { |line| line.start_with?("automation.all ") }
    short = lines.find { |line| line.start_with?("automation.getWorkflow ") }

    # The summary of automation.all has 123 characters: 87 are kept, then "...".
    assert long.end_with?(" Returns a list of workflows with name $name, type $type, status $status updated between...")
    assert short.end_with?(" Returns data for the specified workflow")
  end

  test "an unknown namespace is a usage error" do
    run = cli(%w[list-methods nope])

    assert_equal 2, run.code
    assert_includes run.err, 'Unknown namespace "nope". The namespaces: '
  end

  test "an unknown option is a usage error" do
    run = cli(["list-methods", "--nope=1"])

    assert_equal 2, run.code
    assert_equal "Error: Unknown option --nope. Run \"newsman help list-methods\".\n", run.err
  end

  # -- newsman describe ----------------------------------------------------------------------------

  test "shows the parameters and an example" do
    run = cli(["describe", "subscriber.getByEmail"], env: {})

    assert_equal 0, run.code
    assert_match(/\Asubscriber\.getByEmail {3}GET {3}read\n/, run.out)
    assert_includes run.out, "Parameters\n  --list_id   integer | string   required"
    assert_includes run.out, "\nAnswer\n"
    assert_includes run.out, "\nErrors\n"
    assert_match(/\nExample\n {2}newsman api subscriber\.getByEmail --list_id=\S+ --email=\S+\n\z/, run.out)
  end

  test "prints the descriptions the reference has: operation, parameter and answer" do
    squeezed = ->(text) { text.gsub(/\s+/, " ") }
    checked = 0
    %w[subscriber.saveSubscribe import.jsonl newsletter.all].each do |operation|
      info = decoded(cli(["describe", operation, "--json"], env: {}).out)
      out = squeezed.call(cli(["describe", operation], env: {}).out)
      texts = [info["summary"], info["description"] == info["summary"] ? "" : info["description"],
               *info["params"].values.map { |param| param["description"] }, info["returns"]["description"]]
      texts.each do |text|
        next if text == ""

        # The end too: a description often begins with the words of the summary.
        assert_includes out, squeezed.call(text)[0, 60]
        assert_includes out, squeezed.call(text)[-60..] || squeezed.call(text)
        checked += 1
      end
    end

    assert_operator checked, :>, 5
  end

  test "prints no empty description after the summary" do
    run = cli(["describe", "abtest.getVariant"])

    assert run.out.start_with?("abtest.getVariant   GET   read\nReturns specific variant of this test\n\nParameters\n")
  end

  test "puts a structured value on one line in the example command" do
    run = cli(["describe", "abtest.createVariant"])

    assert run.out.end_with?("\nExample\n  newsman api abtest.createVariant --newsletter_id=100010 --html=false " \
                             "--text=false --props='{\"subject\":\"The second variant subject\"}'\n")
  end

  test "puts a structured example answer on one line" do
    run = cli(["describe", "list.getIps"])

    assert_includes run.out, "\nAnswer\n  array\n  array List of ips\n  Example: [\"188.40.14.238\"]\n"
  end

  test "marks an operation the reference calls deprecated and no other" do
    docs = Newsman::Reference.docs
    changed = docs.merge("list.all" => docs["list.all"].merge("deprecated" => true))
    Newsman::Reference.instance_variable_set(:@docs, changed)
    begin
      assert cli(["describe", "list.all"]).out.start_with?("list.all   GET   read   DEPRECATED\n")
      assert cli(["describe", "list.getIps"]).out.start_with?("list.getIps   GET   read\n")
    ensure
      Newsman::Reference.instance_variable_set(:@docs, docs)
    end
  end

  test "builds the example from the required parameters only" do
    run = cli(["describe", "automation.stats"], env: {})
    example = run.out[run.out.rindex("\nExample\n")..]

    assert_includes example, "newsman api automation.stats --list_id="
    refute_includes example, "--days"
  end

  test "shows the effect, the paging and the parameters as JSON" do
    info = decoded(cli(["describe", "subscriber.search", "--json"]).out)

    assert_equal "subscriber.search", info["id"]
    assert_equal "GET", info["http"]
    assert_equal "read", info["effect"]
    assert_equal "page", info["paging"]["style"]
    assert_equal "start", info["paging"]["position_param"]
    assert_equal "limit", info["paging"]["size_param"]
    assert_equal "integer|string", info["params"]["list_id"]["types"]
    assert info["params"]["list_id"]["required"]
    assert_kind_of Integer, info["rate_limit"]["calls"]
    assert_kind_of Integer, info["rate_limit"]["seconds"]
  end

  test "says how to get every item of a paged operation and that CSV is offered" do
    run = cli(["describe", "newsletter.all"])

    assert_includes run.out, "Paged: add --all to get every item (up to 1000 per call)."
    assert_includes run.out, "Also answers as CSV: add --csv."
    assert_includes cli(["describe", "transactional.emailHistory"]).out, "(50 to 10000 per call)"
  end

  test "shows the own rate limit of an operation and not the limit of the whole account" do
    assert_includes cli(["describe", "segment.all"]).out, "Rate limit: 20 calls per 60 seconds (segment.all)"
    refute_includes cli(["describe", "list.all"]).out, "Rate limit"
  end

  test "shows the notes from practice" do
    run = cli(["describe", "subscriber.saveSubscribe"])

    assert_includes run.out, "Notes (seen in practice, not in NewsMAN's reference)"
    assert_includes run.out, "Addresses at example.com are refused (code 123)."
  end

  test "wraps long texts at about 100 characters" do
    run = cli(["describe", "transactional.messageSend"])
    widths = run.out.split("\n").reject { |line| line.include?("Example") || line.include?("newsman api") }
                .map(&:length)

    assert_operator widths.max, :<=, 100
  end

  test "suggests the operation for a mistyped one" do
    run = cli(["describe", "subscriber.getByEmial"])

    assert_equal 2, run.code
    assert_includes run.err, 'Unknown operation "subscriber.getByEmial". Did you mean "subscriber.getByEmail"?'
  end

  test "needs an operation" do
    assert_equal 2, cli(["describe"]).code
  end
end
