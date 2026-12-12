# frozen_string_literal: true

require "json"

module Newsman
  module CLI
    # Writes the results to the standard output and the messages to the standard error, and prints
    # values, tables and long texts.
    #
    # @api private
    class Output
      CONTROL = /[\x00-\x1f\x7f]+/
      LINE_END = /\r\n|\r|\n/
      SHELL_SAFE = %r{\A[A-Za-z0-9_@%+=:,./-]+\z}

      # @return [#write] where the results go
      attr_reader :stdout
      # @return [Boolean] print no notes, only results and errors
      attr_accessor :quiet

      # @param stdout [#write] where the results go
      # @param stderr [#write] where the notes and the errors go
      def initialize(stdout, stderr)
        @stdout = stdout
        @stderr = stderr
        @quiet = false
      end

      # Writes a result.
      def write(text) = @stdout.write(text)

      def line(text = "") = @stdout.write("#{text}\n")

      # Writes a note for the person at the keyboard. Left out with --quiet.
      def note(text)
        @stderr.write("#{text}\n") unless @quiet
      end

      def error(text) = @stderr.write("#{text}\n")

      def json(value, compact: false) = line(Output.encode(value, compact: compact))

      # Writes rows as an aligned table.
      def table(headers, rows)
        every = [headers, *rows]
        widths = Hash.new(0)
        every.each { |row| row.each_with_index { |value, column| widths[column] = [widths[column], value.length].max } }
        last = headers.length - 1
        every.each do |row|
          text = row.each_with_index.map do |value, column|
            column == last ? value : value + (" " * (widths[column] - value.length + 2))
          end
          line(text.join.rstrip)
        end
      end

      class << self
        # A value as JSON: on one line, or spread over lines with four spaces of indent. Every
        # character is written as itself.
        def encode(value, compact: false)
          compact ? JSON.generate(value) : JSON.pretty_generate(value, indent: "    ")
        end

        # Makes a value of an API answer safe to print on a terminal, on one line.
        def cell(value)
          text = case value
                 when true then "true"
                 when false then "false"
                 when nil then ""
                 when String then value
                 when Integer, Float then JSText.number_text(value)
                 else encode(value, compact: true)
                 end
          text.gsub(CONTROL, " ")
        end

        # Breaks a text into lines of about 100 characters, each starting with the indent.
        def wrap(text, indent)
          limit = [40, 100 - indent.length].max
          parts = JSText.trim(text).split(LINE_END, -1)
          parts = [""] if parts.empty?
          paragraphs = parts.map do |paragraph|
            lines = []
            current = ""
            cell(paragraph).split(/ /, -1).each do |word|
              if current != "" && current.length + 1 + word.length > limit
                lines << current
                current = word
              else
                current = current == "" ? word : "#{current} #{word}"
              end
            end
            lines << current
            indent + lines.join("\n#{indent}")
          end
          paragraphs.join("\n")
        end

        # A value as it is typed in a shell: in single quotes when it needs them.
        def shell_quote(value)
          return value if SHELL_SAFE.match?(value)

          "'#{value.gsub("'", "'\\\\''")}'"
        end
      end
    end
  end
end
