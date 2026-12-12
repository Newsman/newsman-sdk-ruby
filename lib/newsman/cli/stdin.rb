# frozen_string_literal: true

module Newsman
  module CLI
    # Reads lines from a stream, such as $stdin: where the tool reads what is typed or piped to it.
    #
    # A source is anything with +terminal?+ (a person is at the keyboard), +read_line+ (the next
    # line without its line end, nil when the input has ended) and +read_all+ (everything that is
    # left). It may also have +read_secret+: a line that is not shown while it is typed. Without it
    # a secret is read as any other line.
    #
    # A line is read only when it is asked for, so what follows is still in the stream for the next
    # read. Text that is not UTF-8 is mended (U+FFFD).
    class StreamSource
      # @param stream [IO, StringIO] anything with +gets+, +read+ and +tty?+
      # @param echo [#call, nil] switches the echo of the terminal on (true) and off (false), for
      #   #read_secret. Default: the terminal behind the stream, with the stty program.
      def initialize(stream, echo: nil)
        @stream = stream
        @echo = echo
      end

      # @return [Boolean] true when a person is at the keyboard (the input is a terminal)
      def terminal?
        @stream.respond_to?(:tty?) && @stream.tty? == true
      rescue IOError
        false # The stream is closed.
      end

      # @return [String, nil] the next line, without "\n" or "\r\n"; nil when the input has ended
      def read_line
        line = @stream.gets("\n")
        return nil if line.nil?

        CLI.utf8(line).delete_suffix("\n").delete_suffix("\r")
      end

      # @return [String] everything that is left
      def read_all = CLI.utf8(@stream.read.to_s)

      # A line that is not shown while it is typed. On a terminal the echo is switched off while
      # the line is typed, and back on after it, whatever happens (Ctrl+C included); anywhere else
      # this is #read_line.
      #
      # @return [String, nil] the line, nil when the input has ended (Ctrl+D)
      def read_secret
        return read_line unless terminal?

        echo = @echo || StreamSource.terminal_echo(@stream)
        # No terminal settings to change: the line is read as it is.
        return read_line if echo.nil?

        echo.call(false)
        begin
          read_line
        ensure
          echo.call(true)
        end
      end

      def inspect = "#<#{self.class.name}>"

      # What switches the echo of the terminal behind a stream, with the stty program; nil where
      # there is no such thing.
      #
      # @api private
      # @return [#call, nil]
      def self.terminal_echo(stream)
        return nil unless stream.is_a?(IO)

        saved = nil
        lambda do |on|
          if on
            system("stty", saved, in: stream, err: File::NULL) if saved
            saved = nil
          else
            settings = IO.popen(%w[stty -g], in: stream, err: File::NULL, &:read).to_s.strip
            # Not a terminal whose settings can be changed: the line is read as it is.
            saved = settings if Process.last_status&.success? && !settings.empty? &&
                                system("stty", "-echo", in: stream, err: File::NULL)
          end
        rescue SystemCallError, IOError
          nil # No stty program, or no terminal: the line is read as it is.
        end
      end
    end

    # An input with a fixed text: for tests, and for a program that runs the tool itself.
    #
    # @api private
    class FixedText
      def initialize(text, terminal)
        @rest = CLI.utf8(text)
        @terminal = terminal
      end

      def terminal? = @terminal

      def read_line
        return nil if @rest.empty?

        line, _, @rest = @rest.partition("\n")
        line.delete_suffix("\r")
      end

      def read_all
        rest = @rest
        @rest = +""
        rest
      end

      def inspect = "#<#{self.class.name}>"
    end

    # An input with a fixed text: for tests, and for a program that runs the tool itself.
    #
    # @param text [String] what the tool reads
    # @param terminal [Boolean] whether the tool takes it as typed by a person
    # @return [FixedText] a source with +terminal?+, +read_line+ and +read_all+
    def self.text_source(text = "", terminal: false) = FixedText.new(text, terminal)

    # The text as valid UTF-8: bytes that are not UTF-8 become U+FFFD.
    #
    # @api private
    def self.utf8(text)
      text = text.dup.force_encoding(::Encoding::UTF_8) unless text.encoding == ::Encoding::UTF_8
      text.valid_encoding? ? text : text.scrub("�")
    end
  end
end
