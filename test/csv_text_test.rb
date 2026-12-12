# frozen_string_literal: true

require_relative "test_helper"
require_relative "../lib/newsman/csv_text"
require "stringio"
require "tmpdir"

# The CSV reader and writer of the SDK (no csv gem).
class CSVTextTest < Minitest::Test
  CSVText = Newsman::CSVText

  # An IO that gives its bytes a few at a time.
  class Trickle
    def initialize(bytes, size)
      @bytes = bytes.b
      @size = size
      @offset = 0
    end

    def readpartial(_max)
      raise EOFError if @offset >= @bytes.bytesize

      piece = @bytes.byteslice(@offset, @size)
      @offset += @size
      piece
    end
  end

  def parse(text, piece_size = 0)
    parser = CSVText::Parser.new
    size = piece_size.zero? ? [text.length, 1].max : piece_size
    rows = []
    text.chars.each_slice(size) { |chars| rows.concat(parser.push(chars.join)) }
    rows + parser.finish
  end

  CASES = {
    "a,b\n1,2\n" => [%w[a b], %w[1 2]],
    "a,b\r\n1,2" => [%w[a b], %w[1 2]],
    "a,b\r1,2\r" => [%w[a b], %w[1 2]],
    %("a,1","b""c"\n) => [["a,1", 'b"c']],
    %("",x\n) => [["", "x"]],
    %(""\n) => [[""]],
    "a,\n" => [["a", ""]],
    ",\n" => [["", ""]],
    "\n\n a \n\n" => [[" a "]],
    %("multi\r\nline",z) => [["multi\r\nline", "z"]],
    %(a"b,c\n) => [['a"b', "c"]],
    %("a"b"c",d\n) => [['ab"c"', "d"]],
    %("never closed, 1\n2) => [["never closed, 1\n2"]],
    "" => []
  }.freeze

  test "the csv reader reads" do
    CASES.each do |text, rows|
      assert_equal rows, parse(text), text.inspect
      [1, 2, 3].each { |size| assert_equal rows, parse(text, size), "#{text.inspect} by #{size}" }
    end
  end

  test "the csv reader takes another separator" do
    parser = CSVText::Parser.new(separator: ";")

    assert_equal [["a", "b;1", "c,d"], %w[1 2 3]], parser.push(%(a;"b;1";c,d\n1;2;3)) + parser.finish
    assert_equal [%w[a b], %w[1 2]], CSVText.parse("a\tb\n1\t2\n", separator: "\t")
  end

  test "refuses a separator that cannot be one" do
    ["", ";;", '"', "\n", "\r", nil].each do |separator|
      error = assert_raises(Newsman::InvalidArgumentError) { CSVText::Parser.new(separator: separator) }

      assert_equal "The CSV separator must be one character, not a quote or a line break.", error.message
    end
  end

  CSV = "﻿\"email\",\"firstname\",\"note\"\r\n" \
        "\"ana@newsman.dev\",\"Ana\",\"says \"\"hi\"\", twice\"\r\n" \
        "\r\n" \
        "ion@newsman.dev,Ion,\"two\nlines\"\r\n" \
        "\"șt@newsman.dev\",\"Ștefan\"\r\n" \
        "last@newsman.dev,,"

  RECORDS = [
    { "email" => "ana@newsman.dev", "firstname" => "Ana", "note" => 'says "hi", twice' },
    { "email" => "ion@newsman.dev", "firstname" => "Ion", "note" => "two\nlines" },
    { "email" => "șt@newsman.dev", "firstname" => "Ștefan", "note" => "" },
    { "email" => "last@newsman.dev", "firstname" => "", "note" => "" }
  ].freeze

  test "reads the records of a text keyed by the header" do
    assert_equal RECORDS, CSVText.each_record(CSV).to_a
  end

  test "reads the same from an io that gives a few bytes at a time even when a character is cut" do
    [1, 2, 3, 7, 65_536].each do |size|
      assert_equal RECORDS, CSVText.each_record(Trickle.new(CSV, size)).to_a, "by #{size}"
    end
  end

  test "reads a file or a stringio" do
    assert_equal RECORDS, CSVText.each_record(StringIO.new(CSV)).to_a
    Dir.mktmpdir do |dir|
      path = File.join(dir, "subscribed.csv")
      File.binwrite(path, CSV)

      File.open(path, "rb") { |file| assert_equal RECORDS, CSVText.each_record(file).to_a }
    end
  end

  test "reads an io that has only read" do
    io = Object.new
    pieces = [CSV.b.byteslice(0, 10), CSV.b.byteslice(10, CSV.bytesize)]
    io.define_singleton_method(:read) { |_size| pieces.shift }

    assert_equal RECORDS, CSVText.each_record(io).to_a
  end

  test "gives nothing for an empty text or a text with only a header" do
    assert_empty CSVText.each_record("").to_a
    assert_empty CSVText.each_record("email,firstname\n").to_a
  end

  test "gives a row shorter than the header empty values and drops what is beyond it" do
    assert_equal [{ "a" => "1", "b" => "" }, { "a" => "1", "b" => "2" }], CSVText.each_record("a,b\n1\n1,2,3\n").to_a
  end

  test "reads bytes that are not utf8 without failing" do
    assert_equal [{ "name" => "Jos�" }], CSVText.each_record("name\nJos\xE9\n".b).to_a
    assert_equal [["a�"]], CSVText.parse("a\xE2\x82".b), "a character cut at the very end"
    assert_equal [["﻿a"]], CSVText.parse("x\n﻿a").drop(1), "a byte order mark after the start is kept"
  end

  test "yields the rows to a block and returns nil" do
    rows = []

    assert_nil CSVText.each_row("a\n1\n") { |fields| rows << fields }
    assert_equal [["a"], ["1"]], rows
  end

  test "refuses a source that is neither text nor an io" do
    error = assert_raises(Newsman::InvalidArgumentError) { CSVText.each_row(12) }

    assert_equal "The CSV source must be a String or an IO.", error.message
  end

  test "the decoder keeps a character cut between two pieces" do
    decoder = CSVText::Decoder.new
    bytes = "﻿Ș€😀".b

    text = bytes.each_char.map { |byte| decoder.decode(byte) }.join + decoder.decode("", final: true)

    assert_equal "Ș€😀", text
    assert_equal ::Encoding::UTF_8, text.encoding
  end

  # -- the writer ---------------------------------------------------------------------------

  test "writes a row quoting only what needs it" do
    assert_equal "a,b c,\"x,y\",\"say \"\"hi\"\"\",\"two\nlines\",\"cr\r\",,5\r\n",
                 CSVText.generate_line(["a", "b c", "x,y", 'say "hi"', "two\nlines", "cr\r", nil, 5])
    assert_equal "a;\"b;c\";d,e\n", CSVText.generate_line(["a", "b;c", "d,e"], separator: ";", line_end: "\n")
  end

  test "writes rows the reader reads back" do
    rows = [%w[email note], ["ana@newsman.dev", "says \"hi\", twice"], ["ion@newsman.dev", "two\r\nlines"], ["", ""]]

    text = CSVText.generate(rows)

    assert_equal rows, CSVText.parse(text)
    assert text.end_with?("\r\n")
  end
end
