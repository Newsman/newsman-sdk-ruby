# frozen_string_literal: true

module Newsman
  module CLI
    # The exit codes of the command line tool.
    #
    # They are part of its contract: scripts and agents may rely on them. The same as the codes of
    # the PHP, Node.js, Python and Go tools.
    module ExitCode
      OK = 0
      # An error the tool did not expect.
      FAILURE = 1
      # The command line is wrong: unknown command, operation or option, a missing or malformed
      # value.
      USAGE = 2
      # No token is configured, NewsMAN refused the token, or the key may not call the method.
      AUTH = 3
      # NewsMAN answered with an error (see the code and the message).
      API = 4
      # A rate limit was reached.
      RATE_LIMIT = 5
      # NewsMAN could not be reached, or its answer could not be read.
      NETWORK = 6
      # The tool refused to run the operation: read-only mode, or a confirmation that was not
      # given.
      REFUSED = 7
    end

    # The exit code of a program stopped with Ctrl+C: 128 and the number of the signal.
    INTERRUPTED = 130

    # The command line is wrong.
    class UsageError < StandardError; end

    # The tool refused to run the operation.
    class RefusedError < StandardError; end

    # No token, or settings that cannot be used.
    class ConfigurationError < StandardError; end
  end
end
