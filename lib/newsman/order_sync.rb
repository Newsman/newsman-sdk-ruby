# frozen_string_literal: true

require_relative "errors"
require_relative "client"
require_relative "orders"

module Newsman
  # Sends any number of orders to NewsMAN remarketing, in calls of a bounded size.
  #
  #   sync = Newsman::OrderSync.new(client)
  #   sync.save_order(1000, order)                # one order, now
  #   results = sync.save_orders(1000, orders)    # an Array, an Enumerator, find_each
  #
  # NewsMAN accepts up to 5000 orders per call and saves them in the background.
  #
  # An order is what Newsman::Order.create returns, any Hash of that shape (order_no, email,
  # firstname, lastname, products, ...), or an object of your own whose +to_h+ gives one.
  class OrderSync
    # The most orders NewsMAN accepts in one call.
    MAX_ORDERS_PER_CALL = 5000
    NOT_AN_ORDER = "The order must be a Hash, or an object whose to_h gives one."
    private_constant :NOT_AN_ORDER

    # @param client [Newsman::Client]
    # @param orders_per_call [Integer] the most orders sent in one API call. Default 1000; NewsMAN
    #   accepts 5000.
    # @raise [InvalidArgumentError] when the limit is outside what NewsMAN accepts, or the client
    #   is not a Newsman::Client
    def initialize(client, orders_per_call: 1000)
      raise InvalidArgumentError, "OrderSync takes a Newsman::Client." unless client.is_a?(Client)
      unless orders_per_call.is_a?(Integer) && orders_per_call.between?(1, MAX_ORDERS_PER_CALL)
        raise InvalidArgumentError, "Orders per call must be between 1 and #{MAX_ORDERS_PER_CALL}."
      end

      @client = client
      @orders_per_call = orders_per_call
    end

    def inspect = "#<Newsman::OrderSync orders_per_call=#{@orders_per_call}>"

    # Saves one order right away.
    #
    #   purchase_id = sync.save_order(1000, Newsman::Order.create(order_no: 1042, ...))
    #
    # @param list_id [Integer, String] the list linked to the website
    # @param order [Hash, #to_h] the order
    # @return [String, Boolean] the NewsMAN id of the saved purchase; "already_saved" when the
    #   same order was received in the last hour; false when it could not be queued
    # @raise [InvalidArgumentError] when the order is not one, before anything is sent
    # @raise [Newsman::Error] when the call fails
    def save_order(list_id, order)
      details = plain(order)
      products = details.delete("products") || []
      result = @client.call("remarketing.saveOrder",
                            { "list_id" => list_id, "order_details" => details, "order_products" => products })
      result.is_a?(String) ? result : truthy?(result)
    end

    # Saves any number of orders, in the background on NewsMAN's side.
    #
    #   results = sync.save_orders(1000, rows.lazy.map { |row| Newsman::Order.create(row) })
    #   failed = results.reject { |_number, result| result["saved"] }
    #
    # The orders are read one at a time and sent in several calls when they are more than fit in
    # one, so an Enumerator or a database cursor of any length can be given.
    #
    # @param list_id [Integer, String] the list linked to the website
    # @param orders [Enumerable] the orders (see #save_order); anything with an each method
    # @return [Hash{String => Hash}] order_no => {"saved" => ..., "errors" => [...]}. NewsMAN
    #   leaves out an order whose order_no it does not accept.
    # @raise [InvalidArgumentError] when an order is not one. The orders of earlier calls are
    #   already queued.
    # @raise [Newsman::Error] when a call fails. The orders of earlier calls are already queued.
    def save_orders(list_id, orders)
      unless orders.respond_to?(:each) && !orders.is_a?(Hash) && !orders.is_a?(String)
        raise InvalidArgumentError, "The orders must be an Array, an Enumerator or anything else with an each method."
      end

      results = {}
      batch = []
      orders.each do |order|
        batch << plain(order)
        if batch.length >= @orders_per_call
          send_batch(list_id, batch, results)
          batch = []
        end
      end
      send_batch(list_id, batch, results) unless batch.empty?
      results
    end

    private

    # One call; what NewsMAN answers for each order is added to results.
    def send_batch(list_id, batch, results)
      answer = @client.call("remarketing.saveOrders", { "list_id" => list_id, "orders" => batch })
      entries = case answer
                when Hash then answer.each_pair
                # Orders numbered 0, 1, 2, ... come back as a list: the position is the order number.
                when Array then answer.each_with_index.map { |result, index| [index, result] }
                else return
                end
      entries.each do |order_no, result|
        results[order_no.to_s] = result.is_a?(Hash) ? result.dup : { "saved" => truthy?(result), "errors" => [] }
      end
    end

    # The order as a Hash of its own with String keys (the caller's is never changed).
    def plain(order)
      data = order
      unless order.is_a?(Hash)
        convertible = order.respond_to?(:to_h) && !(order.nil? || order.is_a?(Array) || order.is_a?(Module))
        raise InvalidArgumentError, NOT_AN_ORDER unless convertible

        data = begin
          order.to_h
        rescue StandardError
          raise InvalidArgumentError, NOT_AN_ORDER
        end
      end
      raise InvalidArgumentError, NOT_AN_ORDER unless data.is_a?(Hash)

      data.to_h { |name, value| [name.is_a?(Symbol) ? name.to_s : name, value] }
    end

    # What an answer that is not an id says: saved or not (0, "", [] and {} are a no, as for
    # NewsMAN).
    def truthy?(value)
      case value
      when nil, false then false
      when Numeric then !value.zero?
      when String, Array, Hash then !value.empty?
      else true
      end
    end
  end
end
