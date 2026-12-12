# frozen_string_literal: true

require_relative "cli_support"

# How the tool reads the values typed on the command line.
class CLIValuesTest < Minitest::Test
  include CLITestSupport

  test "refuses text where only a number fits" do
    run = cli(["api", "list.getSubscribers", "--list_id=5", "--start_page=abc", "--dry-run"])

    assert_equal 2, run.code
    assert_includes run.err, '--start_page takes integer or null; "abc" is not one'
    assert_empty run.api.requests
  end

  test "reads a number for a parameter typed number and refuses text there" do
    # No operation has such a parameter today; the reading is ready for one that comes.
    assert_in_delta 1.5, Newsman::CLI::Params.convert("1.5", "number", "price")
    assert_equal 7, Newsman::CLI::Params.convert(" 7 ", "number", "price")
    error = assert_raises(Newsman::CLI::UsageError) { Newsman::CLI::Params.convert("abc", "number", "price") }
    assert_includes error.message, '--price takes number; "abc" is not one'
  end

  test "sends a list id that is not a number as the text it is" do
    api = mock_api.reply({ "email" => "ana@example.com" })

    run = cli(["subscriber", "mylist", "ana@example.com"], api: api)

    assert_equal 0, run.code
    assert_equal({ "list_id" => "mylist", "email" => "ana@example.com" }, last(api).params)
  end

  test "an import is refused in read-only mode" do
    file = File.join(tmp_path, "people.csv")
    File.write(file, "email\nana@example.com\n")

    run = cli(["import", "5", file, "--read-only"])

    assert_equal 7, run.code
    assert_includes run.err, "Read-only mode: import.jsonl changes data, so it was not run."
    assert_empty run.api.requests
  end
end
