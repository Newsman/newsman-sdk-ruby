# frozen_string_literal: true

require "json"
require "strscan"

module Newsman
  # How the parameters of a call become what goes on the wire.
  #
  # NewsMAN passes every top-level scalar parameter through a JSON decode step, whatever the
  # channel: the text "1e3" arrives as the number 1000 and the text "null" as null. For a
  # parameter the API types as text only, a value that would be changed that way is sent
  # JSON-encoded once more, so that the decode step gives back the original text.
  #
  # @api private
  module Encoding
    # How a Time is written: NewsMAN's dates have no time zone.
    TIME_FORMAT = "%Y-%m-%d %H:%M:%S"
    # Parameters NewsMAN does not pass through the JSON decode step.
    TEXT_PROTECTION_EXEMPT = %w[ip telephone phone].freeze
    UNRESERVED = /[^A-Za-z0-9\-_.~]/

    module_function

    # @param given [Hash] the parameters as the caller gave them (String or Symbol keys)
    # @return [Hash{String => Object}] String keys, NOT_GIVEN values left out
    def normalize(operation, given)
      unless given.nil? || given.is_a?(Hash)
        raise InvalidArgumentError, "The parameters of #{operation} must be a Hash of parameter name => value."
      end

      out = {}
      (given || {}).each do |name, value|
        key = name.is_a?(Symbol) ? name.to_s : name
        unless key.is_a?(String) && !key.empty?
          raise InvalidArgumentError, "The parameters of #{operation} must be a Hash of parameter name => value."
        end
        next if value.equal?(NOT_GIVEN)

        out[key] = value
      end
      out
    end

    # Puts the parameters in the registry's order (required first), then the ones the registry
    # does not know, sorted, so the bytes sent are always the same.
    def order(entry, params)
      out = []
      seen = {}
      (entry ? entry.params.map(&:first) : []).each do |name|
        next unless params.key?(name)

        out << [name, params[name]]
        seen[name] = true
      end
      params.keys.reject { |name| seen[name] }.sort.each { |name| out << [name, params[name]] }
      out
    end

    # Protects the text values the server would change.
    def protect_text(pairs, types)
      prop_name = pairs.find { |name, _| name == "prop_name" }&.last
      pairs.map do |name, value|
        next [name, value] unless value.is_a?(String) && !value.empty?
        next [name, value] unless %w[string null|string].include?(types[name])
        next [name, value] if TEXT_PROTECTION_EXEMPT.include?(name)
        next [name, value] if name == "prop_value" && TEXT_PROTECTION_EXEMPT.include?(prop_name)

        # Text that is not valid UTF-8 is refused later, when it is written.
        text = value.encoding == ::Encoding::UTF_8 ? value : (value.encode(::Encoding::UTF_8) rescue nil)
        text&.valid_encoding? && valid_json?(text) ? [name, to_json(text)] : [name, value]
      end
    end

    # Writes the parameters as a query string, percent-encoded as RFC 3986 says.
    def query_string(pairs)
      pairs.map do |name, value|
        name = check_text!(name, "A parameter name cannot be sent: it is not valid UTF-8 text.")
        text = case value
               when nil then "null"
               when true, false then value.to_s
               when String, Symbol
                 check_text!(value.to_s, "The parameter #{name} cannot be sent: it is not valid UTF-8 text.")
               when Time then value.strftime(TIME_FORMAT)
               else
                 # Numbers, dates, and the structured values NewsMAN wants JSON-encoded here.
                 date_text(value) || to_json(value)
               end
        "#{percent_encode(name)}=#{percent_encode(text)}"
      end.join("&")
    end

    def percent_encode(text)
      text.b.gsub(UNRESERVED) { |c| format("%%%02X", c.ord) }
    end

    # Writes the parameters as one JSON object, in their order.
    def json_object(pairs)
      "{#{pairs.map { |name, value| "#{to_json(name)}:#{to_json(value)}" }.join(",")}}"
    end

    # Compact JSON, the same text the other NewsMAN SDKs send. A Time is written
    # "2026-12-08 09:05:07" at any depth; invalid UTF-8, NaN and the infinities are refused.
    def to_json(value)
      # plain() has checked the depth and the loops: no limit of the JSON library on top.
      JSON.generate(plain(value), allow_nan: false, max_nesting: false)
    rescue JSON::GeneratorError, ::Encoding::UndefinedConversionError => e
      raise InvalidArgumentError, "The parameters cannot be encoded as JSON: #{e.message.lines.first&.strip}."
    end

    # The deepest a value can be nested.
    MAX_NESTING = 512

    # The value with Times, Dates and Symbols written as text, checked all the way down.
    #
    # @param path [Array] the Arrays and Hashes the value is inside of (a value inside itself has
    #   no JSON form)
    def plain(value, path = [])
      if value.is_a?(Array) || value.is_a?(Hash)
        if path.any? { |outer| outer.equal?(value) }
          raise InvalidArgumentError, "The parameters cannot be encoded as JSON: a value contains itself."
        end
        if path.length >= MAX_NESTING
          raise InvalidArgumentError,
                "The parameters cannot be encoded as JSON: a value is nested more than #{MAX_NESTING} deep."
        end

        path += [value]
      end
      case value
      when nil, true, false, Integer then value
      when Float
        unless value.finite?
          raise InvalidArgumentError,
                "The parameters cannot be encoded as JSON: #{value} is not a number JSON can hold."
        end

        value
      when String then check_text!(value, "The parameters cannot be sent: a value is not valid UTF-8 text.")
      when Symbol then value.to_s
      when Time then value.strftime(TIME_FORMAT)
      when Array then value.map { |item| plain(item, path) }
      when Hash
        value.each_with_object({}) do |(key, item), out|
          key = key.to_s if key.is_a?(Symbol) || key.is_a?(Integer)
          unless key.is_a?(String)
            raise InvalidArgumentError,
                  "The parameters cannot be encoded as JSON: a Hash key is not text."
          end

          out[check_text!(key, "The parameters cannot be sent: a key is not valid UTF-8 text.")] = plain(item, path)
        end
      else
        text = date_text(value)
        return text if text
        return value.to_f if defined?(BigDecimal) && value.is_a?(BigDecimal) && value.finite?
        return value.to_i if value.is_a?(Rational) && value.denominator == 1

        raise InvalidArgumentError, "The parameters cannot be encoded as JSON: a #{value.class} cannot be sent."
      end
    end

    # "2026-12-08" for a Date, "2026-12-08 09:05:07" for a DateTime; nil for anything else.
    def date_text(value)
      return nil unless defined?(::Date) && value.is_a?(::Date)

      defined?(::DateTime) && value.is_a?(::DateTime) ? value.strftime(TIME_FORMAT) : value.strftime("%Y-%m-%d")
    end

    def check_text!(text, message)
      return text if text.encoding == ::Encoding::UTF_8 && text.valid_encoding?

      utf8 = text.dup.force_encoding(::Encoding::UTF_8)
      if text.encoding != ::Encoding::BINARY && text.encoding != ::Encoding::US_ASCII && text.valid_encoding?
        utf8 = text.encode(::Encoding::UTF_8)
      end
      raise InvalidArgumentError, message unless utf8.valid_encoding?

      utf8
    rescue ::EncodingError
      raise InvalidArgumentError, message
    end

    # True when the text is a JSON document (RFC 8259: any value, white space around it).
    def valid_json?(text)
      s = StringScanner.new(text)
      skip_ws(s)
      return false unless json_value?(s, 0)

      skip_ws(s)
      s.eos?
    end

    WS = /[ \t\n\r]*/
    STRING = %r{"(?:[^"\\\x00-\x1f]|\\["\\/bfnrt]|\\u\h{4})*"}
    NUMBER = /-?(?:0|[1-9][0-9]*)(?:\.[0-9]+)?(?:[eE][+-]?[0-9]+)?/
    LITERAL = /true|false|null/
    MAX_DEPTH = 512

    def skip_ws(s) = s.skip(WS)

    def json_value?(s, depth)
      return false if depth > MAX_DEPTH

      if s.skip(/\[/)
        json_list?(s, depth, "]") { json_value?(s, depth + 1) }
      elsif s.skip(/\{/)
        json_list?(s, depth, "}") do
          s.skip(STRING) && (skip_ws(s) || true) && s.skip(/:/) && (skip_ws(s) || true) && json_value?(s, depth + 1)
        end
      else
        !s.skip(STRING).nil? || !s.skip(NUMBER).nil? || !s.skip(LITERAL).nil?
      end
    end

    def json_list?(s, _depth, close)
      skip_ws(s)
      return true if s.skip(Regexp.new(Regexp.escape(close)))

      loop do
        return false unless yield

        skip_ws(s)
        return true if s.skip(Regexp.new(Regexp.escape(close)))
        return false unless s.skip(/,/)

        skip_ws(s)
      end
    end
  end
end
