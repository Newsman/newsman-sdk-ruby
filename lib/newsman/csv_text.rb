# frozen_string_literal: true

require "strscan"
require_relative "errors"

module Newsman
  # A small CSV reader and writer (RFC 4180), so the SDK needs no csv gem.
  #
  # Fields in double quotes may hold separators, line breaks and doubled quotes; empty lines are
  # skipped; a line may end with CR LF, LF or CR.
  #
  #   Newsman::CSVText.parse("email,firstname\nana@example.org,Ana\n")
  #   # => [["email", "firstname"], ["ana@example.org", "Ana"]]
  #
  #   Newsman::CSVText.each_record(File.open("subscribed.csv")) { |row| row["email"] }
  #
  #   Newsman::CSVText.generate([["email", "note"], ["ana@example.org", "says \"hi\""]])
  #   # => "email,note\r\nana@example.org,\"says \"\"hi\"\"\"\r\n"
  module CSVText
    # The bytes asked for in one read of an IO.
    PIECE = 65_536

    # Reads CSV text given in pieces: #push gives the rows a piece completed, #finish the last row
    # when the text does not end with a line break.
    #
    #   parser = Newsman::CSVText::Parser.new
    #   rows = parser.push("a,b\n1,") + parser.push("2") + parser.finish # => [["a", "b"], ["1", "2"]]
    class Parser
      # @param separator [String] the character between two fields
      # @raise [InvalidArgumentError] when the separator is not one character, or is a quote or a
      #   line break
      def initialize(separator: ",")
        unless separator.is_a?(String) && separator.length == 1 && !"\"\r\n".include?(separator)
          raise InvalidArgumentError, "The CSV separator must be one character, not a quote or a line break."
        end

        @separator = separator
        # A run of characters that mean nothing special outside quotes.
        @plain = Regexp.new("[^\"\r\n#{Regexp.escape(separator)}]+")
        @row = []
        @field = +""
        # Inside a quoted field.
        @quoted = false
        # A quote was seen inside a quoted field: the next character says whether it closes it.
        @quote_pending = false
        # The field under way was opened with a quote (so an empty one still counts).
        @was_quoted = false
        @after_carriage_return = false
        # A separator was seen in the row (so a row that ends on one has its last, empty field).
        @row_open = false
      end

      # @param text [String] the next piece of the text (UTF-8)
      # @return [Array<Array<String>>] the rows this piece completed
      def push(text)
        rows = []
        s = StringScanner.new(text)

        until s.eos?
          next if @quoted && read_quoted(s)

          # Plain characters, up to the next one that means something.
          plain = s.scan(@plain)
          if plain
            @field << plain
            @after_carriage_return = false
            break if s.eos?
          end

          char = s.getch
          after_carriage_return = @after_carriage_return
          @after_carriage_return = false
          case char
          when '"'
            if @field.empty? && !@was_quoted
              @quoted = true
              @was_quoted = true
            else
              @field << char
            end
          when @separator
            @row << @field
            @field = +""
            @was_quoted = false
            @row_open = true
          when "\n"
            end_row(rows) unless after_carriage_return
          when "\r"
            end_row(rows)
            @after_carriage_return = true
          end
        end
        rows
      end

      # @return [Array<Array<String>>] the last row, when the text does not end with a line break
      def finish
        rows = []
        @quoted = false
        @quote_pending = false
        end_row(rows)
        rows
      end

      private

      # Reads inside a quoted field. True when the loop goes on with the next characters; false
      # when the quote closed the field and the character after it is read as any other.
      def read_quoted(s)
        unless @quote_pending
          # Everything up to the next quote belongs to the field.
          chunk = s.scan_until(/"/)
          if chunk.nil?
            @field << s.rest
            s.terminate
          else
            @field << chunk.delete_suffix('"')
            @quote_pending = true
          end
          return true
        end
        @quote_pending = false
        if s.skip(/"/)
          @field << '"'
          return true
        end
        @quoted = false
        false
      end

      def end_row(rows)
        if @row_open || !@field.empty? || @was_quoted
          @row << @field
          rows << @row
        end
        @row = []
        @field = +""
        @was_quoted = false
        @row_open = false
      end
    end

    # Turns bytes that arrive in pieces into UTF-8 text: a character cut between two pieces is
    # kept until its end arrives, bytes that are not UTF-8 become U+FFFD, and the byte order mark
    # at the very start is dropped.
    class Decoder
      def initialize
        @pending = "".b
        @started = false
      end

      # @param bytes [String] the next piece (any encoding: its bytes are read)
      # @param final [Boolean] true for the last piece
      # @return [String] the text the piece completed
      def decode(bytes, final: false)
        data = @pending + bytes.b
        keep = final ? 0 : cut_length(data)
        @pending = data.byteslice(data.bytesize - keep, keep)
        text = data.byteslice(0, data.bytesize - keep).force_encoding(::Encoding::UTF_8).scrub("�")
        unless @started || text.empty?
          @started = true
          text = text.delete_prefix("﻿")
        end
        text
      end

      private

      # How many bytes at the end are the start of a character that is not complete yet.
      def cut_length(data)
        size = data.bytesize
        (1..[3, size].min).each do |back|
          byte = data.getbyte(size - back)
          next if byte.between?(0x80, 0xBF) # A continuation byte: look further back.

          needed = if byte.between?(0xC2, 0xDF) then 2
                   elsif byte.between?(0xE0, 0xEF) then 3
                   elsif byte.between?(0xF0, 0xF4) then 4
                   else 1
                   end
          return needed > back ? back : 0
        end
        0
      end
    end

    module_function

    # Reads all the rows of a CSV text.
    #
    # @param text [String]
    # @param separator [String] the character between two fields
    # @return [Array<Array<String>>]
    def parse(text, separator: ",")
      each_row(text, separator: separator).to_a
    end

    # Reads the rows of a CSV text or of an IO (a file, a socket, a StringIO), one at a time; an IO
    # is read in pieces, never held in memory whole. The UTF-8 byte order mark at the start is
    # dropped; bytes that are not UTF-8 become U+FFFD.
    #
    # @param source [String, IO] the text, or anything with readpartial(size) or read(size)
    # @param separator [String] the character between two fields
    # @yieldparam fields [Array<String>]
    # @return [Enumerator, nil] an Enumerator when no block is given
    # @raise [InvalidArgumentError] when the source is neither text nor an IO
    def each_row(source, separator: ",", &block)
      parser = Parser.new(separator: separator)
      unless source.is_a?(String) || source.respond_to?(:readpartial) || source.respond_to?(:read)
        raise InvalidArgumentError, "The CSV source must be a String or an IO."
      end
      return enum_for(:each_row, source, separator: separator) unless block

      decoder = Decoder.new
      pieces(source) do |piece|
        parser.push(decoder.decode(piece)).each(&block)
      end
      parser.push(decoder.decode("", final: true)).each(&block)
      parser.finish.each(&block)
      nil
    end

    # Reads the rows of a CSV text or IO as records: the first row names the columns, every other
    # row comes as column name => value. A row shorter than the header gets "" for the missing
    # values; what is beyond the header is dropped.
    #
    # @param source [String, IO] see #each_row
    # @param separator [String] the character between two fields
    # @yieldparam record [Hash{String => String}]
    # @return [Enumerator, nil] an Enumerator when no block is given
    def each_record(source, separator: ",")
      return enum_for(:each_record, source, separator: separator) unless block_given?

      header = nil
      each_row(source, separator: separator) do |fields|
        if header.nil?
          header = fields
        else
          yield record(header, fields)
        end
      end
      nil
    end

    # @param header [Array<String>] the names of the columns
    # @param fields [Array<String>] the values of one row
    # @return [Hash{String => String}] column name => value; "" for a value the row does not have
    def record(header, fields)
      header.each_with_index.to_h { |name, index| [name, fields[index] || ""] }
    end

    # Writes one row: a field that holds the separator, a quote or a line break is put in double
    # quotes, its quotes doubled.
    #
    # @param fields [Array<Object>] the values; nil is an empty field, the others are written with to_s
    # @param separator [String] the character between two fields
    # @param line_end [String] what ends the row; CR LF as RFC 4180 says
    # @return [String]
    def generate_line(fields, separator: ",", line_end: "\r\n")
      special = Regexp.new("[\"\r\n#{Regexp.escape(separator)}]")
      fields.map do |value|
        text = value.to_s
        special.match?(text) ? "\"#{text.gsub('"', '""')}\"" : text
      end.join(separator) + line_end
    end

    # Writes rows.
    #
    # @param rows [Array<Array<Object>>]
    # @param separator [String] the character between two fields
    # @param line_end [String] what ends a row; CR LF as RFC 4180 says
    # @return [String]
    def generate(rows, separator: ",", line_end: "\r\n")
      rows.map { |fields| generate_line(fields, separator: separator, line_end: line_end) }.join
    end

    # The pieces of a source: the String itself, or the reads of an IO until its end.
    def pieces(source)
      return yield(source) if source.is_a?(String)

      if source.respond_to?(:readpartial)
        loop do
          yield source.readpartial(PIECE)
        rescue EOFError
          break
        end
      else
        while (piece = source.read(PIECE))
          break if piece.empty?

          yield piece
        end
      end
    end
    private_class_method :pieces
  end
end
