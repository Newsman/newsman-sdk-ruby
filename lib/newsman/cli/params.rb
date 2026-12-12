# frozen_string_literal: true

require "json"

module Newsman
  module CLI
    # Turns the values typed on the command line into the parameters of an API operation.
    #
    # The parameter types come from the operation registry. A value is given as "name=value". Two
    # suffixes on the name say how to read the value: "name:json=VALUE" takes it as JSON, exactly
    # (the way to send null, a number as text or a nested structure), and "name:file=PATH" takes
    # the content of a file as text.
    #
    # @api private
    module Params
      SUFFIX = /\A(.+):(json|file)\z/m
      INTEGER = /\A-?(0|[1-9][0-9]{0,17})\z/
      DIGITS = /\A-?[0-9]+\z/
      # The largest whole number JSON readers keep exact (2^53 - 1); a longer id travels as text.
      MAX_SAFE_INTEGER = 9_007_199_254_740_991

      module_function

      # The parameters of a call, from what was typed.
      #
      # @param operation [String] the operation id, "namespace.method"
      # @param pairs [Array<Array(String, String)>] name (with an optional suffix) and value, as typed
      # @param base [Hash, nil] parameters given as a whole (--data); the pairs win
      # @param not_needed [Array<String>] required parameters that may be left out here (the paging
      #   ones, with --all)
      # @return [Hash{String => Object}]
      # @raise [UsageError] when a parameter is unknown, missing or has a value of the wrong kind
      def build(operation, pairs, base = nil, not_needed = [])
        info = Newsman.operation_info(operation)
        types = info.nil? ? {} : info.params.to_h { |param| [param.name, param.types] }
        names = types.keys
        params = (base || {}).dup

        pairs.each do |typed, value|
          suffix = SUFFIX.match(typed)
          name = suffix ? suffix[1] : typed
          mode = suffix ? suffix[2] : ""
          if info && !types.key?(name)
            underscored = name.tr("-", "_")
            raise UsageError, unknown_parameter(operation, name, names) unless types.key?(underscored)

            name = underscored
          end

          params[name] = case mode
                         when "json" then parse_json_value(value, name)
                         when "file" then read_file(value, name)
                         else types.key?(name) ? convert(value, types[name], name) : value
                         end
        end

        return params if info.nil?

        params.each_key do |name|
          raise UsageError, unknown_parameter(operation, name, names) unless types.key?(name)
        end

        # A required parameter that may be null is sent as null when it is not given.
        missing = []
        info.params.each do |param|
          next if !param.required? || params.key?(param.name) || not_needed.include?(param.name)

          if param.types.split("|").include?("null")
            params[param.name] = nil
          else
            missing << "--#{param.name}"
          end
        end
        unless missing.empty?
          raise UsageError, "#{operation} needs #{missing.join(", ")}. Run \"newsman describe #{operation}\"."
        end

        params
      end

      # Reads the value of --data.
      #
      # @param value [String] a JSON object, "@path" for a file that holds one, or "-" for the
      #   standard input
      # @param read_stdin [#call] gives everything the standard input holds
      # @return [Hash]
      # @raise [UsageError] when it is not a JSON object, or the file cannot be read
      def read_data(value, read_stdin)
        text = if value == "-" then read_stdin.call
               elsif value.start_with?("@") then read_file(value[1..], "data")
               else value
               end
        decoded = begin
          parse_json(text)
        rescue JSON::ParserError
          nil # Refused below.
        end
        raise UsageError, '--data must be a JSON object: {"name": value, ...}.' unless decoded.is_a?(Hash)

        decoded
      end

      # Reads JSON as the standard defines it: NaN and Infinity are refused.
      #
      # @raise [JSON::ParserError] when the text is not JSON
      def parse_json(text)
        text = utf8(text)
        raise JSON::ParserError, "the text is not UTF-8" unless text.valid_encoding?

        JSON.parse(text, allow_nan: false)
      end

      # The text as UTF-8, bytes that are not UTF-8 left as they are (and refused by the reader).
      def utf8(text)
        text.encoding == ::Encoding::UTF_8 ? text : text.dup.force_encoding(::Encoding::UTF_8)
      end

      # A value typed as text, as the type of the parameter wants it.
      def convert(value, type_list, name)
        types = type_list.split("|")
        # An id too long for a number is sent as the text it is.
        return Integer(value, 10) if types.include?("integer") && INTEGER.match?(value) &&
                                     Integer(value, 10).abs <= MAX_SAFE_INTEGER

        if types.include?("number") && JSText.trim(value) != ""
          number = JSText.to_number(value)
          return number unless number.nil?
        end
        return value.casecmp?("true") if types.include?("boolean") && %w[true false].include?(value.downcase)

        if (types.include?("array") || types.include?("object")) && ["[", "{"].include?(value[0])
          begin
            decoded = parse_json(value)
            return decoded if decoded.is_a?(Hash) || decoded.is_a?(Array)
          rescue JSON::ParserError => e
            raise UsageError, "--#{name} is not valid JSON: #{reason(e)}." unless types.include?("string")
          end
        end
        return value if types.include?("string") || (types.include?("integer") && DIGITS.match?(value))
        return nil if types.include?("null") && (value == "" || value.casecmp?("null"))

        shown = value.length > 40 ? "#{value[0, 40]}..." : value
        raise UsageError, "--#{name} takes #{type_list.gsub("|", " or ")}; \"#{shown}\" is not one. A list or an " \
                          "object is written as JSON, for example --#{name}='[1, 2]'."
      end

      def parse_json_value(value, name)
        parse_json(value)
      rescue JSON::ParserError => e
        raise UsageError, "--#{name}:json is not valid JSON: #{reason(e)}."
      end

      # The content of a file as text; bytes that are not UTF-8 become U+FFFD.
      def read_file(path, name)
        File.binread(path).force_encoding(::Encoding::UTF_8).scrub("�")
      rescue SystemCallError, IOError, ArgumentError
        raise UsageError, "The file #{path} given for #{name} cannot be read."
      end

      # What the JSON reader said, on one short line.
      def reason(error)
        text = error.message.lines.first.to_s.strip.delete_suffix(".")
        text.length > 80 ? "#{text[0, 77]}..." : text
      end

      def unknown_parameter(operation, name, names)
        near = closest(name, names)
        hint = near.nil? ? "" : " Did you mean \"#{near}\"?"
        "#{operation} has no parameter \"#{name}\".#{hint} " \
          "Its parameters: #{names.empty? ? "none" : names.join(", ")}."
      end

      # The candidate closest to a mistyped word, when one is close enough.
      #
      # @return [String, nil]
      def closest(word, candidates)
        best = nil
        best_distance = [2, word.length / 3].max + 1
        candidates.each do |candidate|
          next if candidate.length > 255 || word.length > 255

          distance = levenshtein(word.downcase, candidate.downcase)
          if distance < best_distance
            best = candidate
            best_distance = distance
          end
        end
        best
      end

      # How many single-character changes turn one text into the other.
      def levenshtein(from, to)
        from = utf8(from).scrub.chars
        to = utf8(to).scrub.chars
        previous = (0..to.length).to_a
        from.each_with_index do |char_a, i|
          current = [i + 1]
          to.each_with_index do |char_b, j|
            current << [previous[j + 1] + 1, current[j] + 1, previous[j] + (char_a == char_b ? 0 : 1)].min
          end
          previous = current
        end
        previous.last
      end
    end
  end
end
