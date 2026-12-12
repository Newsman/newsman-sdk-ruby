# frozen_string_literal: true

require "openssl"

module Newsman
  # How JavaScript trims text and reads and writes numbers, and how a value is written as JSON
  # that is safe inside a script element.
  #
  # The NewsMAN SDKs must give the same text for the same input, whatever the language. Ruby and
  # JavaScript write some numbers differently (+1.0+ and +1+, +1.0e-07+ and +1e-7+): the parts
  # that print values for a browser, or that read what NewsMAN posts, go through these helpers.
  #
  # @api private
  module JSText
    # What JavaScript's trim() removes: its white space and its line ends.
    SPACE = "\t\n\v\f\r    -     　﻿"
    TRIM = /\A[#{SPACE}]+|[#{SPACE}]+\z/
    DECIMAL = /\A[+-]?(?:[0-9]+\.?[0-9]*|\.[0-9]+)(?:[eE][+-]?[0-9]+)?\z/
    WHOLE = /\A[+-]?[0-9]+\z/
    BASED = /\A0(?:[xX][0-9a-fA-F]+|[oO][0-7]+|[bB][01]+)\z/
    # The characters written as \uXXXX in a script, in upper case as the other SDKs write them.
    IN_SCRIPT = { "<" => "\\u003C", ">" => "\\u003E", "&" => "\\u0026", "'" => "\\u0027",
                  '"' => "\\u0022" }.freeze
    SHORT_ESCAPES = { "\\" => "\\\\", "\n" => "\\n", "\r" => "\\r", "\t" => "\\t", "\b" => "\\b",
                      "\f" => "\\f" }.freeze

    module_function

    # The text as valid UTF-8: text in another encoding is converted, bytes that are not UTF-8
    # become U+FFFD.
    def utf8(text)
      text = text.to_s
      return text if text.encoding == ::Encoding::UTF_8 && text.valid_encoding?

      if text.encoding != ::Encoding::BINARY && text.encoding != ::Encoding::US_ASCII && text.valid_encoding?
        begin
          return text.encode(::Encoding::UTF_8)
        rescue ::EncodingError
          # Read below as bytes.
        end
      end
      text.dup.force_encoding(::Encoding::UTF_8).scrub("�")
    end

    # @return [Boolean] true when the text is valid UTF-8 (or valid text in another encoding)
    def valid_text?(text)
      text.is_a?(String) && text.valid_encoding? &&
        (text.encoding != ::Encoding::BINARY || text.ascii_only?)
    end

    # The text without the white space around it, as JavaScript's trim() gives it.
    def trim(text) = utf8(text).gsub(TRIM, "")

    # True for an Integer or a Float (true and false are not numbers).
    def number?(value) = value.is_a?(Integer) || value.is_a?(Float)

    # A number as JavaScript writes it: 1.0 is "1", 1.0e-07 is "1e-7", 1.0e21 "1e+21". An
    # Integer is written with all its digits, whatever its size.
    def number_text(value)
      return value.to_s if value.is_a?(Integer)

      number = value.to_f
      return "NaN" if number.nan?
      return number.positive? ? "Infinity" : "-Infinity" if number.infinite?
      return "0" if number.zero?

      # to_s gives the shortest digits that read back as the same number, which is what
      # JavaScript prints too; only where the decimal point goes differs.
      mantissa, exponent = number.abs.to_s.split("e")
      whole, fraction = mantissa.split(".")
      digits = whole + fraction.to_s
      point = whole.length + exponent.to_i # the value is 0.<digits> x 10^point
      leading = digits[/\A0*/].length
      digits = digits[leading..].sub(/0+\z/, "")
      point -= leading
      count = digits.length

      body = if point.between?(count, 21)
               digits + ("0" * (point - count))
             elsif point.positive? && point <= 21
               "#{digits[0, point]}.#{digits[point..]}"
             elsif point > -6 && point <= 0
               "0.#{"0" * -point}#{digits}"
             else
               power = point - 1
               mantissa = count > 1 ? "#{digits[0]}.#{digits[1..]}" : digits
               "#{mantissa}e#{power.negative? ? "-" : "+"}#{power.abs}"
             end
      number.negative? ? "-#{body}" : body
    end

    # Float(text) without Ruby's warning for a number out of range ("1e999" is Infinity).
    def quiet_float(text)
      verbose = $VERBOSE
      $VERBOSE = nil
      Float(text)
    ensure
      $VERBOSE = verbose
    end

    # The number a text holds, as JavaScript's Number(text) reads it; nil when the text is not a
    # finite number. Blank text is not a number here.
    def to_number(text)
      value = trim(text)
      if WHOLE.match?(value)
        whole = Integer(value, 10)
        return whole.abs.bit_length <= 1024 ? whole : nil
      end
      if DECIMAL.match?(value)
        # Ruby's Float() does not read "5." or ".5"; JavaScript does.
        number = quiet_float(value.sub(/\.(?=[eE]|\z)/, "").sub(/\A([+-]?)\./, "\\10."))
        return number.finite? ? number : nil
      end
      return Integer(value) if BASED.match?(value)

      nil
    end

    # The name => value pairs of a query string or of a form body, in their order. "+" is a
    # space; an escape that is not one is kept as it is; bytes that are not UTF-8 become U+FFFD.
    #
    # @return [Array<Array(String, String)>]
    def parse_query(text)
      utf8(text).split("&").filter_map do |field|
        next if field.empty?

        name, value = field.split("=", 2)
        [unescape(name), unescape(value.to_s)]
      end
    end

    def unescape(text)
      bytes = text.tr("+", " ").b.gsub(/%[0-9A-Fa-f]{2}/) { |escape| escape[1, 2].hex.chr }
      utf8(bytes.force_encoding(::Encoding::BINARY))
    end

    # Compares two texts in a time that does not depend on where they differ.
    def same_secret?(expected, given)
      OpenSSL.secure_compare(expected.b, given.b)
    end

    # A text as a JSON string that is safe inside a script element and plain ASCII: every
    # character outside ASCII as \uXXXX (lower case, astral characters as two), the characters
    # that could close the element or a string (< > & ' ") as <, >, &, ',
    # ", the control characters as their short escapes or \u00XX. DEL (0x7f) is left as it
    # is, as JavaScript leaves it. Bytes that are not UTF-8 are written as �.
    def script_string(text)
      out = +'"'
      utf8(text).each_char do |char|
        code = char.ord
        out << if (escaped = IN_SCRIPT[char] || SHORT_ESCAPES[char])
                 escaped
               elsif code >= 0x20 && code < 0x80
                 char
               elsif code > 0xFFFF
                 code -= 0x10000
                 escape(0xD800 + (code >> 10)) + escape(0xDC00 + (code & 0x3FF))
               else
                 escape(code)
               end
      end
      out << '"'
    end

    def escape(code) = format("\\u%04x", code)
  end
end
