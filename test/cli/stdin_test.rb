# frozen_string_literal: true

require_relative "cli_support"

# Where the tool reads what is typed or piped to it.
class CLIStdinTest < Minitest::Test
  # Stands in for the standard input of a terminal.
  class FakeTerminal < StringIO
    def tty? = true
  end

  # Stands in for the terminal settings: records the echo being switched off and on.
  class Echo
    attr_reader :switched

    def initialize
      @switched = []
    end

    def call(echo_on) = @switched << echo_on
  end

  # A stream whose read fails.
  class Failing
    def initialize(error, terminal: false)
      @error = error
      @terminal = terminal
    end

    def tty? = @terminal
    def gets(*) = raise(@error)
  end

  def source(stream, **) = Newsman::CLI::StreamSource.new(stream, **)

  # -- StreamSource ------------------------------------------------------------------------------

  test "reads lines whatever their line ends and nil at the end" do
    lines = source(StringIO.new("first\nsecond\r\nlast"))

    assert_equal "first", lines.read_line
    assert_equal "second", lines.read_line
    assert_equal "last", lines.read_line
    assert_nil lines.read_line
    assert_nil lines.read_line
  end

  test "reads an empty line as an empty text not as the end" do
    lines = source(StringIO.new("\nnext\n"))

    assert_equal "", lines.read_line
    assert_equal "next", lines.read_line
    assert_nil lines.read_line
  end

  test "takes no more from the stream than the line asked for" do
    stream = StringIO.new("a\nb\n")
    source(stream).read_line

    assert_equal "b\n", stream.read
  end

  test "reads everything that is left" do
    lines = source(StringIO.new("one\ntwo\nthree"))
    lines.read_line

    assert_equal "two\nthree", lines.read_all
  end

  test "says whether a person is at the keyboard" do
    assert_predicate source(FakeTerminal.new), :terminal?
    refute_predicate source(StringIO.new), :terminal?

    closed = File.open(File::NULL, &:itself)

    refute_predicate source(closed), :terminal?
    refute_predicate source(Object.new), :terminal?
  end

  test "takes the null device for no person at the keyboard" do
    File.open(File::NULL) { |null| refute_predicate source(null), :terminal? }
  end

  test "reads a secret with the echo off and puts the terminal back as it was" do
    echo = Echo.new
    lines = source(FakeTerminal.new("123-abc\nnext\n"), echo: echo)

    assert_equal "123-abc", lines.read_secret
    assert_equal [false, true], echo.switched
    assert_equal "next", lines.read_line
  end

  test "gives nothing for a secret that was given up and still puts the terminal back" do
    # Ctrl+D: the input ends.
    echo = Echo.new

    assert_nil source(FakeTerminal.new(""), echo: echo).read_secret
    assert_equal [false, true], echo.switched

    # Ctrl+C: Ruby stops the read.
    echo = Echo.new
    assert_raises(Interrupt) { source(Failing.new(Interrupt.new, terminal: true), echo: echo).read_secret }
    assert_equal [false, true], echo.switched
  end

  test "reads a piped secret as a plain line" do
    echo = Echo.new

    assert_equal "123-abc", source(StringIO.new("123-abc\n"), echo: echo).read_secret
    assert_empty echo.switched
  end

  test "reads a secret as it is typed where the terminal settings cannot be changed" do
    # A terminal without a file behind it: there is no echo to switch off.
    assert_equal "123-abc", source(FakeTerminal.new("123-abc\n")).read_secret
  end

  test "passes on a failure of the stream" do
    error = assert_raises(Errno::EPIPE) { source(Failing.new(Errno::EPIPE.new("broken pipe"))).read_line }
    assert_includes error.message, "broken pipe"
  end

  test "mends text that is not UTF-8" do
    lines = source(StringIO.new((+"caf\xE9\nok\n").force_encoding(Encoding::BINARY)))

    assert_equal "caf�", lines.read_line
    assert_equal "ok", lines.read_line
  end

  # -- text_source -------------------------------------------------------------------------------

  test "text_source hands out a fixed text line by line" do
    fixed = Newsman::CLI.text_source("a\r\nb\nc")

    refute_predicate fixed, :terminal?
    assert_equal "a", fixed.read_line
    assert_equal "b\nc", fixed.read_all
    assert_nil fixed.read_line
  end
end
