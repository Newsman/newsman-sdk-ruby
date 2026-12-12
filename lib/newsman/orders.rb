# frozen_string_literal: true

require_relative "errors"
require_relative "client"

module Newsman
  # Builds the orders of a shop for NewsMAN remarketing.
  #
  #   order = Newsman::Order.create(
  #     order_no: 1042,
  #     email: "john@example.org", firstname: "John", lastname: "Doe",
  #     products: [{ id: 23, quantity: 3, price: BigDecimal("24.99"), variation_code: "ZX-90" }],
  #     shipping: 15,
  #     total: BigDecimal("89.97"), currency: "EUR"
  #   )
  #   Newsman::OrderSync.new(client).save_order(1000, order)
  module Order
    # The fields of an order, in the order they are sent.
    OPTIONAL = %w[status created_at discount discount_code rebates].freeze
    PRODUCT_FIELDS = %w[id quantity price].freeze
    # What JavaScript's trim() removes, as the other NewsMAN SDKs trim.
    SPACE = "[\t\n\v\f\r    -     　﻿]"
    TRIM = /\A#{SPACE}+|#{SPACE}+\z/o
    private_constant :OPTIONAL, :PRODUCT_FIELDS, :SPACE, :TRIM

    module_function

    # Checks an order before it is sent and fills in what NewsMAN expects to be there: the phone,
    # the shipping fee, the fees, the variation code of every product.
    #
    # The fields can be given by name, as one Hash (String or Symbol keys), or both (the names
    # win): +order_no+, +email+, +total+, +currency+ and +products+ are required; +firstname+,
    # +lastname+, +phone+, +status+, +created_at+, +discount+, +discount_code+, +rebates+,
    # +shipping+ and +fees+ are optional. A field left out (or NOT_GIVEN) is not sent; +status+,
    # +created_at+, +discount+, +discount_code+ and +rebates+ given as nil are sent as null.
    #
    # Money (+total+, +shipping+, +fees+, +discount+, +rebates+, the +price+ of a product) is sent
    # as it is given: an Integer or a Float as a number, a String as that text. A BigDecimal is
    # written as a text with its exact value and no exponent (BigDecimal("24.990") is "24.99"):
    # nothing is rounded and no float arithmetic is done.
    #
    # +created_at+ as a String is sent as it is. A Time or a DateTime is written
    # "YYYY-MM-DD HH:MM:SS" from its own fields: it is NOT converted to another zone, its own
    # wall-clock time is written and the zone is dropped. A Date is written with the time
    # 00:00:00. NewsMAN reads the text without a zone, so give the time the shop shows.
    #
    # @param data [Hash, nil] the fields of the order
    # @param fields [Hash] the same fields by name
    # @return [Hash{String => Object}] the order, in the shape of one item of
    #   remarketing.saveOrders (a plain Hash with String keys)
    # @raise [InvalidArgumentError] when the order number, the customer, the total or the
    #   products are missing, or an amount or the date cannot be written
    def create(data = nil, **fields)
      raise InvalidArgumentError, "The order must be a Hash." unless data.nil? || data.is_a?(Hash)

      given = {}
      (data || {}).merge(fields).each do |name, value|
        given[name.to_s] = value unless value.equal?(NOT_GIVEN)
      end

      order_no = given["order_no"]
      valid = if order_no.is_a?(String)
                !["", "0"].include?(trim(order_no))
              else
                order_no.is_a?(Integer) && order_no >= 1
              end
      raise InvalidArgumentError, "The order number must be a String, or a whole number above 0." unless valid

      email = given["email"].is_a?(String) ? trim(given["email"]) : ""
      currency = given["currency"]
      products = read_products(given["products"])
      missing = []
      missing << "the email of the customer (email)" if email.empty?
      if given["total"].nil? || !currency.is_a?(String) || currency.empty?
        missing << "the total and the currency (total, currency)"
      end
      missing << "at least one product (products)" if products.nil? || products.empty?
      raise InvalidArgumentError, "Order #{order_no} is missing #{missing.join(", ")}." unless missing.empty?

      order = {
        "order_no" => order_no,
        "email" => email,
        "firstname" => fallback(given["firstname"], ""),
        "lastname" => fallback(given["lastname"], ""),
        "phone" => fallback(given["phone"], "")
      }
      OPTIONAL.each do |name|
        next unless given.key?(name)

        value = given[name]
        order[name] = case name
                      when "created_at" then date_text(value)
                      when "discount", "rebates" then amount(value, name, order_no)
                      else value
                      end
      end
      order["shipping"] = amount(fallback(given["shipping"], 0), "shipping", order_no)
      order["fees"] = amount(fallback(given["fees"], 0), "fees", order_no)
      order["total"] = amount(given["total"], "total", order_no)
      order["currency"] = currency
      order["products"] = products.each_with_index.map { |product, index| line(product, index + 1, order_no) }
      order
    end

    # One product of an order: only what NewsMAN reads, the variation code always there.
    def line(product, position, order_no)
      raise InvalidArgumentError, "Product #{position} of order #{order_no} must be a Hash." unless product.is_a?(Hash)

      read = ->(name) { product.key?(name) ? product[name] : product.fetch(name.to_sym, NOT_GIVEN) }
      out = {}
      PRODUCT_FIELDS.each do |name|
        value = read.call(name)
        next if value.equal?(NOT_GIVEN)

        out[name] = name == "price" ? amount(value, "product price", order_no) : value
      end
      out["variation_code"] = fallback(read.call("variation_code"), "")
      out
    end

    # The value, or the fallback when there is none (nil or NOT_GIVEN).
    def fallback(value, other)
      value.nil? || value.equal?(NOT_GIVEN) ? other : value
    end

    # The products as an Array; nil when they are not a list of things.
    def read_products(value)
      return nil if value.nil? || value.is_a?(String) || value.is_a?(Hash)
      return value.to_a if value.is_a?(Enumerable)

      nil
    end

    # Money as it is sent: a BigDecimal becomes a text with its exact value, the rest stays.
    def amount(value, name, order_no)
      if defined?(::BigDecimal) && value.is_a?(::BigDecimal)
        raise InvalidArgumentError, "The #{name} of order #{order_no} is not a finite number." unless value.finite?

        # "F": never the exponent form (0.1e3); a whole value without ".0".
        return value.to_s("F").delete_suffix(".0")
      end
      if value.is_a?(Float) && !value.finite?
        raise InvalidArgumentError, "The #{name} of order #{order_no} is not a finite number."
      end

      value
    end

    # "YYYY-MM-DD HH:MM:SS" from the fields of the value itself; a String stays as it is.
    def date_text(value)
      return value if value.nil? || value.is_a?(String)

      clock = if value.is_a?(Time) || (defined?(::DateTime) && value.is_a?(::DateTime))
                format("%<hour>02d:%<min>02d:%<sec>02d", hour: value.hour, min: value.min, sec: value.sec)
              elsif defined?(::Date) && value.is_a?(::Date)
                "00:00:00"
              else
                raise InvalidArgumentError, "The date of the order is not a valid date."
              end
      format("%<year>04d-%<month>02d-%<day>02d %<clock>s", year: value.year, month: value.month, day: value.day,
                                                           clock: clock)
    end

    def trim(text)
      text.valid_encoding? ? text.gsub(TRIM, "") : text
    end

    private_class_method :line, :fallback, :read_products, :amount, :date_text, :trim
  end
end
