# frozen_string_literal: true

require_relative "sdk"
require_relative "cli/exit_code"
require_relative "cli/help"
require_relative "cli/output"
require_relative "cli/input"
require_relative "cli/params"
require_relative "cli/profiles"
require_relative "cli/files"
require_relative "cli/stdin"
require_relative "cli/application"

module Newsman
  # The "newsman" command line tool.
  #
  # People run the +newsman+ command the gem installs. A program that wants to run the tool itself
  # (a Rake task, a test) uses the class:
  #
  #   require "newsman/cli"
  #
  #   exit Newsman::CLI::Application.new.run(ARGV)
  module CLI
    # Runs the tool on the real standard streams and environment.
    #
    #   exit Newsman::CLI.main(ARGV)
    #
    # @param argv [Array<String>] the command line without the program name
    # @return [Integer] the exit code (see ExitCode); 130 when the person pressed Ctrl+C
    def self.main(argv = ARGV)
      use_utf8
      code = Application.new.run(argv.map { |arg| utf8(arg) })
      # What is still on its way to a pipe: a reader that left is found out here, not when Ruby
      # ends.
      $stdout.flush
      code
    rescue Errno::EPIPE
      # "newsman list-methods | head": the reader left, which is not an error.
      discard_output
      ExitCode::OK
    rescue Interrupt
      INTERRUPTED
    end

    # Reads UTF-8 where the tool is piped, whatever the settings of the computer: JSON is UTF-8.
    # A terminal keeps its own encoding.
    def self.use_utf8
      $stdin.set_encoding(::Encoding::UTF_8) unless $stdin.tty?
    rescue IOError, SystemCallError
      nil
    end
    private_class_method :use_utf8

    # Points the output at nothing, so Ruby does not fail again on the pipe when it ends.
    def self.discard_output
      [$stdout, $stderr].each do |stream|
        stream.reopen(File::NULL, "w")
      rescue IOError, SystemCallError
        nil
      end
    end
    private_class_method :discard_output
  end
end
