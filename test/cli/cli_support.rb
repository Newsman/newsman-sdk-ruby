# frozen_string_literal: true

require_relative "../test_helper"
require "newsman/cli"
require "fileutils"
require "stringio"
require "tmpdir"

# What the tests of the command line tool share.
module CLITestSupport
  TOKEN = "12345-abcdef0123456789abcdef0123456789"
  # The environment of most tests: a token and nothing else.
  TOKEN_ENV = { "NEWSMAN_API_TOKEN" => TOKEN }.freeze

  Run = Struct.new(:code, :out, :err, :api)

  # What a person types, with a line the terminal hides while it is typed.
  class Keyboard
    def initialize(text, terminal, secret)
      @source = Newsman::CLI.text_source(text, terminal: terminal)
      @secret = secret
    end

    def terminal? = @source.terminal?
    def read_line = @source.read_line
    def read_all = @source.read_all
    def read_secret = @secret
  end

  # Runs the tool on a mock of the API, with everything it prints collected.
  #
  # env: the environment (default: a token and nothing else); stdin: what is typed or piped to the
  # tool; interactive: a person is at the keyboard; secret: what the person types where the
  # terminal hides the typing.
  def cli(argv, env: TOKEN_ENV, api: nil, stdin: "", interactive: false, secret: nil, clock: nil, home: nil)
    mock = api || Newsman::Testing::MockAPI.new
    out = StringIO.new(+"")
    err = StringIO.new(+"")
    create_client = ->(token, **settings) { mock.client(token: token, **settings) }
    source = if secret.nil?
               Newsman::CLI.text_source(stdin, terminal: interactive)
             else
               Keyboard.new(stdin, interactive, secret)
             end
    app = Newsman::CLI::Application.new(env: env, stdout: out, stderr: err, stdin: source,
                                        create_client: create_client, clock: clock, home: home)
    code = app.run(argv)
    Run.new(code, out.string, err.string, mock)
  end

  def mock_api = Newsman::Testing::MockAPI.new

  # The JSON a run printed.
  def decoded(text) = JSON.parse(text)

  # The last request the mock received; fails when nothing was sent.
  def last(api)
    api.last_request || flunk("No request was sent.")
  end

  # A folder of the test's own, removed after it.
  def tmp_path
    @tmp_path ||= Dir.mktmpdir("newsman-cli-test")
  end

  def teardown
    FileUtils.remove_entry(@tmp_path) if @tmp_path && File.directory?(@tmp_path)
    super
  end
end
