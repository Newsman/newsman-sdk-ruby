# frozen_string_literal: true

require_relative "cli_support"

# newsman import: subscribers from a CSV, JSON Lines or JSON file.
class CLIImportTest < Minitest::Test
  include CLITestSupport

  # Writes a file as it is given, line ends included; returns its path.
  def write(name, text)
    path = File.join(tmp_path, name)
    File.binwrite(path, text)
    path
  end

  def setup
    write("people.csv", "﻿Email;FirstName;City;\r\n a@x.ro ;Ana;Cluj\r\n;Nobody;Arad\r\n\r\nb@x.ro;;\"Ia;și\"\r\n")
    write("people.jsonl", "{\"email\":\"a@x.ro\",\"firstname\":\"Ana\"}\n\n{\"firstname\":\"No address\"}\n")
    write("people.json", '[{"email":"a@x.ro"},{"email":"b@x.ro","city":"Arad"},{"email":" "},7]')
  end

  def file(name) = File.join(tmp_path, name)

  def lines_of(api) = last(api).params["json_lines"].to_s.strip.split("\n").map { |line| JSON.parse(line) }

  test "imports a CSV file and prints the import id" do
    api = mock_api.reply(["imp1"])
    run = cli(["import", "5", file("people.csv")], api: api)

    assert_equal 0, run.code
    assert_equal "imp1\n", run.out
    assert_includes run.err, "2 subscribers sent in 1 call(s), 1 line(s) without an email skipped."
    assert_includes run.err, "newsman api import.status --import_id=ID"
  end

  test "sends a CSV file as JSON lines with the list and the segment" do
    api = mock_api.reply(["imp1"])
    cli(["import", "5", file("people.csv"), "--segment=12", "--segment", "13"], api: api)

    assert_equal "import.jsonl", last(api).operation
    assert_equal 5, last(api).params["list_id"]
    assert_equal [12, 13], last(api).params["segments"]
  end

  test "sends the CSV rows without the byte order mark, split at semicolons and trimmed" do
    api = mock_api.reply(["imp1"])
    cli(["import", "5", file("people.csv")], api: api)

    assert_equal [{ "email" => "a@x.ro", "firstname" => "Ana", "City" => "Cluj" },
                  { "email" => "b@x.ro", "City" => "Ia;și" }], lines_of(api)
  end

  test "reads a quoted first column after the byte order mark" do
    path = write("quoted.csv", "﻿\"email\";\"city\"\n\"a@x.ro\";\"Cluj\"\n\"b@x.ro\";\"Arad\"\n")
    api = mock_api.reply(["imp1"])
    run = cli(["import", "5", path], api: api)

    assert_equal 0, run.code
    assert_equal [{ "email" => "a@x.ro", "city" => "Cluj" }, { "email" => "b@x.ro", "city" => "Arad" }], lines_of(api)
  end

  test "reads a CSV file with commas and one with tabs" do
    comma = write("comma.csv", "email,lastname\na@x.ro,\"Pop, Ana\"\nb@x.ro,Rus")
    tab = write("tab.csv", "email\tlastname\na@x.ro\tPop\nb@x.ro\tRus\n")
    api = mock_api.reply(["imp1"]).reply(["imp2"])

    cli(["import", "5", comma], api: api)

    assert_equal [{ "email" => "a@x.ro", "lastname" => "Pop, Ana" }, { "email" => "b@x.ro", "lastname" => "Rus" }],
                 lines_of(api)

    cli(["import", "5", tab], api: api)

    assert_equal [{ "email" => "a@x.ro", "lastname" => "Pop" }, { "email" => "b@x.ro", "lastname" => "Rus" }],
                 lines_of(api)
  end

  test "reads a CSV file with one line and no line end" do
    only_header = cli(["import", "5", write("header.csv", "email;city")])

    assert_equal 0, only_header.code
    assert_includes only_header.err, "0 subscribers sent in 0 call(s)."
    assert_empty only_header.api.requests
  end

  test "reads a character cut between two pieces of a CSV file" do
    # "ș" (two bytes) starts at the last byte of the first piece.
    long = "x" * (Newsman::CLI::Files::PIECE - 19)
    path = write("cut.csv", "email;note\na@x.ro;#{long}și\nb@x.ro;y\n")
    api = mock_api.reply(["imp1"])
    cli(["import", "5", path], api: api)
    note = lines_of(api).first["note"]

    assert_equal "și", note[long.length..]
    assert_equal long.length + 2, note.length
  end

  test "imports a JSON file" do
    api = mock_api.reply(["imp1"])
    run = cli(["import", "5", file("people.json"), "--json"], api: api)

    assert_equal({ "import_ids" => ["imp1"], "subscribers" => 2, "skipped" => 2 }, decoded(run.out))
    assert_equal [{ "email" => "a@x.ro" }, { "email" => "b@x.ro", "city" => "Arad" }], lines_of(api)
  end

  test "starts the import later with delay" do
    api = mock_api.reply(["imp1"])
    cli(["import", "5", file("people.json"), "--delay=120"], api: api)

    assert_equal "import.schedulejsonl", last(api).operation
    assert_equal 120, last(api).params["delay"]
  end

  test "imports a JSON Lines file and waits for the result" do
    api = mock_api.reply(["imp2"])
                  .reply({ "status" => "finished", "total_rows" => 1,
                           "data" => { "new" => 1, "updated" => 0, "invalid" => 0 } })
    run = cli(["import", "5", file("people.jsonl"), "--wait", "--json"], api: api)
    result = decoded(run.out)

    assert_equal 0, run.code
    assert_equal ["imp2"], result["import_ids"]
    assert_equal 1, result["subscribers"]
    assert_equal 1, result["skipped"]
    assert_equal "finished", result["statuses"]["imp2"]["status"]
    assert_equal "import.status", api.requests[1].operation
  end

  test "prints the result of a waited import as a table" do
    api = mock_api.reply(["imp2"]).reply({ "status" => "finished", "data" => { "new" => 1, "updated" => 2,
                                                                               "invalid" => 3 } })
    run = cli(["import", "5", file("people.jsonl"), "--wait"], api: api)

    assert_equal "IMPORT  STATUS    NEW  UPDATED  INVALID\nimp2    finished  1    2        3\n", run.out
  end

  test "gives the API exit code for an import that ends in an error" do
    api = mock_api.reply(["imp2"]).reply({ "status" => "error", "data" => {} })
    run = cli(["import", "5", file("people.jsonl"), "--wait"], api: api)

    assert_equal 4, run.code
    assert_includes run.err, "Not every import finished: see the status above."
  end

  test "waits no longer than the wait timeout without sleeping for real" do
    now = 0.0
    # Every look at the clock is four seconds after the one before.
    clock = -> { now += 4.0 }
    api = mock_api.reply(["imp2"]).always { |_request| { "status" => "processing", "data" => {} } }
    run = cli(["import", "5", file("people.jsonl"), "--wait", "--wait-timeout=20"], api: api, clock: clock)

    assert_equal 4, run.code
    assert_includes run.out, "imp2    processing  0    0        0\n"
    # The import call, then the status asked a few times until the time is up.
    assert_includes 2..6, api.requests.length
  end

  test "a file that cannot be read is a usage error" do
    { "a missing file" => "nope.csv", "a directory" => "." }.each do |name, path|
      run = cli(["import", "5", file(path)])

      assert_equal 2, run.code, name
      assert_includes run.err, "cannot be read"
      assert_empty run.api.requests
    end
  end

  test "without a file shows how the command is used" do
    run = cli(%w[import 5])

    assert_equal 2, run.code
    assert_includes run.err, "Usage: newsman import <list_id> <file>."
  end

  test "a JSON file that holds no list is a usage error" do
    ["5", '"a@x.ro"', "null", "{"].each do |content|
      run = cli(["import", "5", write("odd.json", content)])

      assert_equal 2, run.code, content
      assert_includes run.err, "is not a JSON list of subscribers."
      assert_empty run.api.requests
    end
  end

  test "a CSV file without an email column is a usage error and nothing is sent" do
    run = cli(["import", "5", write("bad.csv", "name,city\nAna,Cluj\n")])

    assert_equal 2, run.code
    assert_includes run.err, 'must name the columns, and one of them must be "email"'
    assert_empty run.api.requests
  end

  test "an empty file and a JSON Lines file with a broken line are usage errors" do
    empty = cli(["import", "5", write("empty.csv", "")])

    assert_equal 2, empty.code
    assert_includes empty.err, "is empty"

    broken = cli(["import", "5", write("broken.jsonl", "{\"email\":\"a@x.ro\"}\nnot json\n")])

    assert_equal 2, broken.code
    assert_includes broken.err, "Line 2 of"
    assert_empty broken.api.requests
  end

  test "is refused in read-only mode" do
    run = cli(["import", "5", file("people.csv"), "--read-only"])

    assert_equal 7, run.code
    assert_empty run.api.requests
  end

  test "names the imports already queued when it stops part-way and fails as its cause" do
    # More rows than one call takes (50000), so there is a second call to fail.
    rows = "email\n#{Array.new(50_001) { |n| "u#{n}@x.ro\n" }.join}"
    api = mock_api.reply(["imp1"]).reply_error(15, "Too many requests")
    run = cli(["import", "5", write("many.csv", rows)], api: api)

    assert_equal 5, run.code
    assert_equal "", run.out
    assert_includes run.err, "The first 50000 subscribers were sent; NewsMAN is importing them as: imp1."
    assert_includes run.err, "Too many requests"
    assert_equal 2, api.requests.length
  end
end
