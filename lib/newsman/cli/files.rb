# frozen_string_literal: true

module Newsman
  module CLI
    # Reads the subscribers of a file given to "newsman import".
    #
    # @api private
    module Files
      # Counted while a file is read: the rows handed over, and the rows left out for having no
      # email.
      Counters = Struct.new(:read, :skipped)

      # Bytes read from a CSV file at a time.
      PIECE = 65_536
      LINE_END = /[\r\n]/
      STANDARD_COLUMNS = %w[email firstname lastname ip].freeze

      module_function

      # Reads the subscribers of a CSV, JSON Lines or JSON file, one at a time.
      #
      # @param path [String] the file; its extension says what it holds (.json, .jsonl, .ndjson,
      #   anything else is CSV)
      # @param counters [Counters] counts the rows read and the rows skipped, as the file is read
      # @return [Enumerator<Hash>] the subscribers; it raises UsageError while it is read, when the
      #   file does not hold subscribers
      def subscribers(path, counters)
        extension = File.extname(path).delete_prefix(".").downcase
        Enumerator.new do |out|
          case extension
          when "json" then from_json(path, counters, out)
          when "jsonl", "ndjson" then from_json_lines(path, counters, out)
          else from_csv(path, counters, out)
          end
        end
      end

      def email?(row)
        return false unless row.is_a?(Hash)

        email = row["email"]
        email.is_a?(String) && JSText.trim(email) != ""
      end

      def text_of(bytes) = bytes.force_encoding(::Encoding::UTF_8).scrub("�")

      def from_json(path, counters, out)
        decoded = begin
          Params.parse_json(text_of(File.binread(path)))
        rescue SystemCallError, IOError, JSON::ParserError
          nil # Refused below.
        end
        raise UsageError, "The file #{path} is not a JSON list of subscribers." unless decoded.is_a?(Hash) ||
                                                                                       decoded.is_a?(Array)

        (decoded.is_a?(Hash) ? decoded.values : decoded).each do |row|
          if email?(row)
            counters.read += 1
            out << row
          else
            counters.skipped += 1
          end
        end
      end

      def from_json_lines(path, counters, out)
        File.open(path, "rb") do |file|
          file.each_line("\n").with_index(1) do |bytes, line_number|
            line = text_of(bytes)
            next if JSText.trim(line) == ""

            row = begin
              Params.parse_json(line)
            rescue JSON::ParserError
              nil # Refused below.
            end
            raise UsageError, "Line #{line_number} of #{path} is not a JSON object." unless row.is_a?(Hash) ||
                                                                                            row.is_a?(Array)

            if email?(row)
              counters.read += 1
              out << row
            else
              counters.skipped += 1
            end
          end
        end
      end

      # A byte order mark is skipped; the separator is the one the header line uses most.
      def from_csv(path, counters, out)
        reader = CSVRows.new(path, counters, out)
        decoder = CSVText::Decoder.new
        parser = nil
        pending = +""
        File.open(path, "rb") do |file|
          while (bytes = file.read(PIECE))
            text = decoder.decode(bytes)
            if parser.nil?
              # The separator is chosen from the whole first line.
              pending << text
              stop = LINE_END =~ pending
              next if stop.nil?

              parser = CSVText::Parser.new(separator: separator_of(pending[0, stop]))
              text = pending
              pending = +""
            end
            reader.take(parser.push(text))
          end
          # A character cut at the very end of the file.
          rest = decoder.decode("", final: true)
          parser.nil? ? pending << rest : reader.take(parser.push(rest))
        end

        if parser.nil?
          raise UsageError, "The file #{path} is empty." if pending.empty?

          parser = CSVText::Parser.new(separator: separator_of(pending))
          reader.take(parser.push(pending))
        end
        reader.take(parser.finish)
        raise UsageError, "The file #{path} is empty." unless reader.header?
      end

      def separator_of(header_line)
        separator = ","
        [";", "\t"].each do |candidate|
          separator = candidate if header_line.count(candidate) > header_line.count(separator)
        end
        separator
      end

      # Turns the rows of a CSV file into subscribers: the first row names the columns.
      class CSVRows
        def initialize(path, counters, out)
          @path = path
          @counters = counters
          @out = out
          @columns = nil
        end

        def header? = !@columns.nil?

        def take(rows)
          rows.each do |cells|
            if @columns.nil?
              @columns = cells.map { |cell| column(cell) }
              unless @columns.include?("email")
                raise UsageError, "The first line of #{@path} must name the columns, and one of them must be \"email\"."
              end

              next
            end
            row = {}
            @columns.zip(cells).each do |name, value|
              row[name] = value unless name == "" || value.nil? || value == ""
            end
            email = JSText.trim(row.fetch("email", ""))
            if email == ""
              @counters.skipped += 1
              next
            end
            row["email"] = email
            @counters.read += 1
            @out << row
          end
        end

        private

        def column(cell)
          name = JSText.trim(cell)
          lower = name.downcase
          STANDARD_COLUMNS.include?(lower) ? lower : name
        end
      end
    end
  end
end
