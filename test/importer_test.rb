# frozen_string_literal: true

require_relative "test_helper"
require_relative "../lib/newsman/testing"
require_relative "../lib/newsman/importer"
require "date"

# Importing subscribers in chunks, and waiting for the imports.
class ImporterTest < Minitest::Test
  Importer = Newsman::SubscriberImporter

  # A clock that moves only when the importer waits.
  class Clock
    attr_reader :slept

    def initialize
      @now = 0.0
      @slept = []
    end

    def read = @now

    def sleep(seconds)
      @slept << seconds
      @now += seconds
    end
  end

  def setup
    @api = Newsman::Testing::MockAPI.new
    @client = @api.client
  end

  def rows(count, start = 0)
    Array.new(count) { |n| { "email" => "s#{start + n}@newsman.dev" } }
  end

  # The items as an Enumerator that raises the error at its end.
  def source(items, error = nil)
    Enumerator.new do |out|
      items.each { |item| out << item }
      raise error if error
    end
  end

  def lines_of(api)
    api.requests.map { |request| request.params["json_lines"].to_s.split("\n") }
  end

  def importer(**)
    Importer.new(@client, **)
  end

  def with_clock(**)
    clock = Clock.new
    [Importer.new(@client, sleep: clock.method(:sleep), now: clock.method(:read), **), clock]
  end

  def raised
    yield

    flunk "Nothing was raised."
  rescue StandardError => e
    e
  end

  # -- importing subscribers ----------------------------------------------------------------

  test "sends the rows in chunks and collects the import ids" do
    @api.reply(["i1"]).reply(%w[i2 i3]).reply("i4")

    ids = importer(lines_per_call: 2).import(1000, rows(5))

    assert_equal %w[i1 i2 i3 i4], ids
    assert_equal ["import.jsonl"] * 3, @api.requests.map(&:operation)
    assert_equal [2, 2, 1], lines_of(@api).map(&:length)
  end

  test "sends a chunk as json lines with the segments" do
    @api.reply(["i1"])

    importer.import(1000, [{ "email" => "a@newsman.dev", "firstname" => "Ana", "city" => 'Cluj "Napoca"' },
                           { email: "b@newsman.dev", lastname: "Șerban/Țiriac" }], segments: [7, "tag_vip"])

    assert_equal({ "list_id" => 1000, "segments" => [7, "tag_vip"],
                   "json_lines" => '{"email":"a@newsman.dev","firstname":"Ana","city":"Cluj \\"Napoca\\""}' \
                                   "\n" \
                                   '{"email":"b@newsman.dev","lastname":"Șerban/Țiriac"}' }, @api.last_request.params)
  end

  test "sends null segments when there are none and no line break after a single row" do
    @api.reply(["i1"])

    importer.import(1000, rows(1))

    sent = @api.last_request.params

    assert_nil sent["segments"]
    # One line alone is a JSON text: NewsMAN would decode it into an object. Text protection
    # sends it encoded once more, so it arrives as the line it is.
    assert_equal '"{\\"email\\":\\"s0@newsman.dev\\"}"', sent["json_lines"]
    assert_equal '{"email":"s0@newsman.dev"}', JSON.parse(sent["json_lines"])
  end

  test "sends null segments for an empty list of segments" do
    @api.reply(["i1"])

    importer.import(1000, rows(2), segments: [])

    assert_nil @api.last_request.params["segments"]
  end

  test "schedules the import when a delay is given" do
    @api.reply(["i1"])

    importer.import(1000, rows(1), delay_seconds: 3600)

    sent = @api.last_request

    assert_equal "import.schedulejsonl", sent.operation
    assert_equal 3600, sent.params["delay"]
    assert_nil sent.params["segments"]
  end

  test "reads rows from an enumerator and a lazy one" do
    @api.reply(["i1"]).reply(["i2"]).reply(["i3"])

    assert_equal %w[i1 i2], importer(lines_per_call: 2).import(1000, source(rows(3)))
    assert_equal ["i3"], importer.import(1000, (0...3).lazy.map { |n| { "email" => "l#{n}@newsman.dev" } })
    assert_equal [2, 1, 3], lines_of(@api).map(&:length)
  end

  test "reads the rows one at a time sending a chunk before the next rows are read" do
    @api.always { ["i"] }
    read = []
    counted = Enumerator.new do |out|
      rows(5).each do |row|
        read << @api.requests.length
        out << row
      end
    end

    importer(lines_per_call: 2).import(1000, counted)

    assert_equal [0, 0, 0, 1, 1], read
  end

  test "refuses a bad row and sends nothing" do
    {
      { "firstname" => "Ana" } => "Subscriber 2 has no email.",
      { "email" => "   " } => "Subscriber 2 has no email.",
      { "email" => 7 } => "Subscriber 2 has no email.",
      ["a@newsman.dev"] => "Subscriber 2 must be a Hash.",
      { "email" => "a@newsman.dev", "n" => Object.new } => "Subscriber 2 cannot be encoded as JSON: ",
      { "email" => "a@newsman.dev", "n" => Float::NAN } => "Subscriber 2 cannot be encoded as JSON: ",
      { "email" => "a@newsman.dev", "n" => "\xFF" } => "Subscriber 2 cannot be encoded as JSON: "
    }.each do |bad, message|
      error = raised { importer.import(1000, [{ "email" => "ok@newsman.dev" }, bad]) }

      assert_kind_of Newsman::InvalidArgumentError, error
      assert error.message.start_with?(message), "#{bad.inspect}: #{error.message}"
      assert_empty @api.requests
    end
  end

  test "names what cannot be encoded" do
    error = raised { importer.import(1000, [{ "email" => "a@newsman.dev", "n" => Float::NAN }]) }

    assert_equal "Subscriber 1 cannot be encoded as JSON: NaN is not a number JSON can hold.", error.message
  end

  test "writes a row the way the client writes parameters" do
    @api.reply(["i1"])

    importer.import(1000, [{ "email" => "a@newsman.dev", "firstname" => Newsman::NOT_GIVEN, "lastname" => nil,
                             "born" => Date.new(1990, 5, 17), "seen" => Time.new(2026, 12, 5, 9, 7, 3),
                             :plan => :gold },
                           { "email" => "b@newsman.dev" }])

    assert_equal ['{"email":"a@newsman.dev","lastname":null,"born":"1990-05-17","seen":"2026-12-05 09:07:03",' \
                  '"plan":"gold"}',
                  '{"email":"b@newsman.dev"}'], lines_of(@api)[0]
  end

  test "keeps the imports already queued when a later row is bad" do
    @api.reply(["i1"])

    error = raised { importer(lines_per_call: 2).import(1000, [*rows(3), { "email" => "" }]) }

    assert_kind_of Newsman::ImportInterruptedError, error
    assert_kind_of Newsman::Error, error
    assert_equal ["i1"], error.import_ids
    assert_predicate error.import_ids, :frozen?
    assert_equal 2, error.subscribers_sent
    assert_kind_of Newsman::InvalidArgumentError, error.cause
    assert_equal "The import stopped after 2 subscriber(s) were sent in 1 import(s): Subscriber 4 has no email.",
                 error.message
  end

  test "keeps the imports already queued when a later call fails" do
    @api.reply(["i1"]).reply_error(15, "Api usage limit exceeded. For method import.jsonl max 30 calls / hour " \
                                       "are allowed.")

    error = raised { importer(lines_per_call: 2).import(1000, rows(4)) }

    assert_kind_of Newsman::ImportInterruptedError, error
    assert_equal ["i1"], error.import_ids
    assert_equal 2, error.subscribers_sent
    assert_kind_of Newsman::APIError, error.cause
  end

  test "keeps the imports already queued when the source of the rows fails" do
    @api.reply(["i1"])

    error = raised do
      importer(lines_per_call: 2).import(1000, source(rows(3), RuntimeError.new("the database went away")))
    end

    assert_kind_of Newsman::ImportInterruptedError, error
    assert_equal ["i1"], error.import_ids
    assert_equal "the database went away", error.cause.message
  end

  test "reports a source that fails before anything was sent as it is" do
    error = raised { importer.import(1000, source(rows(1), RuntimeError.new("the database went away"))) }

    assert_instance_of RuntimeError, error
    assert_empty @api.requests
  end

  test "reports the first call that fails as it is" do
    @api.reply_error(403, "No headers provided")

    error = raised { importer.import(1000, rows(2)) }

    assert_kind_of Newsman::APIError, error
    refute_kind_of Newsman::ImportInterruptedError, error
  end

  test "counts the bytes of the request body not of the raw lines" do
    @api.always { ["i"] }
    # Each line is about 230 bytes raw and about 330 in the body, where its quotes are escaped.
    many = Array.new(30) { |n| { "email" => "s#{n}@newsman.dev", "note" => '"' * 100 } }

    assert_equal ["i"], importer(bytes_per_call: 4096).import(1000, many)
    assert_operator @api.requests.length, :>, 1
    @api.requests.each { |request| assert_operator request.body.bytesize, :<=, 4096 }
    assert_equal 30, lines_of(@api).sum(&:length)
  end

  test "counts the bytes of text outside ascii" do
    @api.always { ["i"] }
    # 200 characters, 400 bytes.
    many = Array.new(30) { |n| { "email" => "s#{n}@newsman.dev", "note" => "ș" * 200 } }

    importer(bytes_per_call: 4096).import(1000, many)

    assert_operator @api.requests.length, :>, 4
    @api.requests.each { |request| assert_operator request.body.bytesize, :<=, 4096 }
  end

  test "sends nothing for an import of nothing" do
    assert_empty importer.import(1000, [])
    assert_empty @api.requests
  end

  test "refuses settings outside what newsman accepts" do
    [{ lines_per_call: 0 }, { lines_per_call: 100_001 }, { lines_per_call: 2.0 }, { lines_per_call: true },
     { bytes_per_call: 100 }, { bytes_per_call: 20_000_001 }, { bytes_per_call: "4096" }].each do |options|
      error = assert_raises(Newsman::InvalidArgumentError, options.inspect) { importer(**options) }

      assert_match(/per call must be between/, error.message)
    end
  end

  test "accepts the largest settings newsman accepts" do
    assert_equal 100_000, Importer::MAX_LINES_PER_CALL
    assert_equal 20_000_000, Importer::MAX_BYTES_PER_CALL

    importer(lines_per_call: 100_000, bytes_per_call: 20_000_000)
    importer(lines_per_call: 1, bytes_per_call: 1024)
  end

  test "refuses a delay that is not a whole number of seconds" do
    [-1, 1.5, "60", true, nil].each do |delay|
      error = raised { importer.import(1, rows(1), delay_seconds: delay) }

      assert_kind_of Newsman::InvalidArgumentError, error
      assert_equal "The delay must be a whole number of seconds, zero or more.", error.message
    end
    assert_empty @api.requests
  end

  test "refuses segments that are not a list" do
    ["tag_vip", { "tag_vip" => 1 }, 7].each do |segments|
      error = raised { importer.import(1, rows(1), segments: segments) }

      assert_kind_of Newsman::InvalidArgumentError, error
      assert_includes error.message, "must be an Array of segment ids"
    end
    assert_empty @api.requests
  end

  test "refuses subscribers that cannot be read one by one" do
    [5, "a@newsman.dev", { "email" => "a@newsman.dev" }].each do |subscribers|
      error = raised { importer.import(1, subscribers) }

      assert_kind_of Newsman::InvalidArgumentError, error
      assert error.message.start_with?("The subscribers must be an Array")
    end
  end

  test "refuses what is not a client" do
    error = assert_raises(Newsman::InvalidArgumentError) { Importer.new(@api) }

    assert_equal "SubscriberImporter takes a Newsman::Client.", error.message
  end

  # -- waiting for imports ------------------------------------------------------------------

  test "reports the status of every import" do
    importer, clock = with_clock
    @api.reply({ "status" => "finished", "data" => { "added" => 2 } }).reply({ "status" => "error", "data" => {} })

    statuses = importer.wait_until_done(%w[i1 i2 i1])

    assert_equal({ "i1" => { "status" => "finished", "data" => { "added" => 2 } },
                   "i2" => { "status" => "error", "data" => {} } }, statuses)
    refute Importer.all_finished?(statuses)
    assert Importer.all_finished?({ "i1" => { "status" => "finished" } })
    assert_equal(%w[i1 i2], @api.requests.map { |request| request.params["import_id"] })
    assert_equal ["import.status"] * 2, @api.requests.map(&:operation)
    assert_empty clock.slept
  end

  test "waits between rounds and asks again only for the imports not done" do
    importer, clock = with_clock
    @api.reply({ "status" => "running" }).reply({ "status" => "finished" })
    @api.reply({ "status" => "new" }).reply({ "status" => "finished" })

    statuses = importer.wait_until_done(%w[i1 i2], interval: 2)

    assert Importer.all_finished?(statuses)
    assert_equal [2, 2], clock.slept
    assert_equal(%w[i1 i2 i1 i1], @api.requests.map { |request| request.params["import_id"] })
  end

  test "gives up at the timeout and reports the last status" do
    importer, clock = with_clock
    @api.always { { "status" => "running" } }

    statuses = importer.wait_until_done(["i1"], timeout: 10, interval: 4)

    assert_equal({ "i1" => { "status" => "running" } }, statuses)
    assert_equal [4, 4], clock.slept
    refute Importer.all_finished?(statuses)
  end

  test "waits ten minutes at most five seconds apart when nothing is said" do
    importer, clock = with_clock
    @api.always { { "status" => "running" } }

    importer.wait_until_done(["i1"])

    assert_equal [5] * 120, clock.slept
    assert_equal 121, @api.requests.length
  end

  test "takes the status from an answer that is only a word" do
    @api.reply("finished")

    assert_equal({ "i1" => { "status" => "finished" } }, importer.wait_until_done(["i1"]))
  end

  test "reports an answer that says nothing as an import not done" do
    importer, clock = with_clock
    @api.reply(nil).reply(12)

    statuses = importer.wait_until_done(["i1"], timeout: 3, interval: 2)

    assert_equal({ "i1" => {} }, statuses)
    refute Importer.all_finished?(statuses)
    assert_equal [2], clock.slept
  end

  test "waits between two looks at an import with the clock of the machine" do
    slept = []
    importer = Importer.new(@client, sleep: ->(seconds) { slept << seconds })
    @api.reply({ "status" => "pending" }).reply({ "status" => "finished" })

    assert_equal({ "i1" => { "status" => "finished" } }, importer.wait_until_done(["i1"], interval: 2))
    assert_equal [2], slept
    assert_equal 2, @api.requests.length
  end

  test "waits with the wait of the client when it is given none" do
    slept = []
    client = @api.client(sleep: ->(seconds) { slept << seconds })
    @api.reply({ "status" => "running" }).reply({ "status" => "finished" })

    Newsman::SubscriberImporter.new(client).wait_until_done(["i1"], interval: 3)

    assert_equal [3], slept
  end

  test "stops waiting when a status call fails" do
    @api.reply({ "status" => "finished" }).reply_error(404, "Import not found")

    error = raised { importer.wait_until_done(%w[i1 i2]) }

    assert_kind_of Newsman::APIError, error
    assert_equal "import.status", error.operation
  end

  test "a wait that is stopped stops asking" do
    stop = Class.new(StandardError)
    importer = Importer.new(@client, sleep: ->(_seconds) { raise stop })
    @api.always { { "status" => "running" } }

    assert_raises(stop) { importer.wait_until_done(%w[i1 i2]) }
    assert_equal 2, @api.requests.length
  end

  test "asks nothing for no imports" do
    assert_empty importer.wait_until_done([])
    assert_empty @api.requests
  end

  test "refuses import ids given as one text" do
    error = raised { importer.wait_until_done("i1") }

    assert_kind_of Newsman::InvalidArgumentError, error
    assert_equal "The import ids must be a list of import ids.", error.message
    assert_empty @api.requests
  end
end
