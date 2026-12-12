# frozen_string_literal: true

require_relative "test_helper"
require_relative "../lib/newsman/testing"
require_relative "../lib/newsman/orders"
require_relative "../lib/newsman/order_sync"

# Sending orders to NewsMAN remarketing: one now, or any number in chunks.
class OrderSyncTest < Minitest::Test
  # An order of a shop that gives itself as a Hash.
  ShopOrder = Struct.new(:number) do
    def to_h = OrderSyncTest.order(number)
  end

  def self.order(number)
    { "order_no" => number.to_s, "email" => "buyer#{number}@newsman.dev",
      "products" => [{ "id" => "p1", "quantity" => 1, "price" => 10 }] }
  end

  def order(number) = self.class.order(number)

  def setup
    @api = Newsman::Testing::MockAPI.new
    @client = @api.client
  end

  def sync(**) = Newsman::OrderSync.new(@client, **)

  def raised
    yield

    flunk "Nothing was raised."
  rescue StandardError => e
    e
  end

  test "saves orders in chunks and merges the results" do
    @api.reply({ "1" => { "saved" => true, "errors" => [] },
                 "2" => { "saved" => false, "errors" => ["Invalid email"] } })
        .reply({ "3" => true })

    results = sync(orders_per_call: 2).save_orders(1000, [order(1), order(2), order(3)])

    assert_equal({ "1" => { "saved" => true, "errors" => [] },
                   "2" => { "saved" => false, "errors" => ["Invalid email"] },
                   "3" => { "saved" => true, "errors" => [] } }, results)
    assert_equal ["remarketing.saveOrders"] * 2, @api.requests.map(&:operation)
    assert_equal([2, 1], @api.requests.map { |request| request.params["orders"].length })
    assert_equal 1000, @api.requests[0].params["list_id"]
  end

  test "accepts objects that turn themselves into an order and enumerators" do
    @api.reply({ "1" => true, "2" => true })

    sync.save_orders(1000, [ShopOrder.new(1), order(2), { order_no: "3", email: "buyer3@newsman.dev" }].each)

    assert_equal [order(1), order(2), { "order_no" => "3", "email" => "buyer3@newsman.dev" }],
                 @api.last_request.params["orders"]
  end

  test "sends nothing for no orders" do
    assert_empty sync.save_orders(1000, [])
    assert_empty @api.requests
  end

  test "saves one order splitting the details from the products" do
    @api.reply("65f0c0ffee").reply("already_saved").reply(false)
    given = order(7)

    assert_equal "65f0c0ffee", sync.save_order(1000, given)

    sent = @api.last_request

    assert_equal "remarketing.saveOrder", sent.operation
    assert_equal({ "list_id" => 1000, "order_details" => { "order_no" => "7", "email" => "buyer7@newsman.dev" },
                   "order_products" => [{ "id" => "p1", "quantity" => 1, "price" => 10 }] }, sent.params)
    assert_equal order(7), given # The order that was given still has its products.
    assert_equal "already_saved", sync.save_order(1000, order(7))
    refute sync.save_order(1000, { "order_no" => "8" })
    assert_empty @api.last_request.params["order_products"]
  end

  test "reports an answer that is not an id as saved or not" do
    [true, 1, { "id" => "x" }].each do |answer|
      @api.reply(answer)

      assert_same true, sync.save_order(1000, order(7)), answer.inspect
    end
    [false, 0, nil, {}, []].each do |answer|
      @api.reply(answer)

      assert_same false, sync.save_order(1000, order(7)), answer.inspect
    end
  end

  test "refuses a number of orders per call newsman does not accept" do
    [0, 5001, 1.5, 2.0, true, "100", nil].each do |orders_per_call|
      error = assert_raises(Newsman::InvalidArgumentError) { sync(orders_per_call: orders_per_call) }

      assert_equal "Orders per call must be between 1 and 5000.", error.message
    end
  end

  test "accepts the largest number of orders per call" do
    assert_equal 5000, Newsman::OrderSync::MAX_ORDERS_PER_CALL

    sync(orders_per_call: 5000)
    sync(orders_per_call: 1)
  end

  test "sends a thousand orders per call when nothing is said" do
    @api.always { {} }

    sync.save_orders(1000, Enumerator.new { |out| 2001.times { out << order(1) } })

    assert_equal([1000, 1000, 1], @api.requests.map { |request| request.params["orders"].length })
  end

  test "refuses what is not an order with its own message" do
    [nil, "A1", 12, [1], ShopOrder, Object.new].each do |bad|
      error = raised { sync.save_order(1000, bad) }

      assert_kind_of Newsman::InvalidArgumentError, error
      assert_kind_of Newsman::Error, error
      assert_equal "The order must be a Hash, or an object whose to_h gives one.", error.message, bad.inspect
    end
    assert_empty @api.requests
  end

  test "refuses an object whose to h gives something else or fails" do
    odd = Object.new
    odd.define_singleton_method(:to_h) { ["A1"] }
    broken = Object.new
    broken.define_singleton_method(:to_h) { raise TypeError, "no" }

    [odd, broken].each do |bad|
      error = raised { sync.save_orders(1000, [bad]) }

      assert_kind_of Newsman::InvalidArgumentError, error
      assert_equal "The order must be a Hash, or an object whose to_h gives one.", error.message
    end
    assert_empty @api.requests
  end

  test "stops at what is not an order after the calls already made" do
    @api.reply({ "1" => true, "2" => true })

    error = raised { sync(orders_per_call: 2).save_orders(1000, [order(1), order(2), order(3), "A4"]) }

    assert_kind_of Newsman::InvalidArgumentError, error
    assert_equal 1, @api.requests.length
  end

  test "reports a call that fails as it is" do
    @api.reply({ "1" => true }).reply_error(403, "No headers provided")

    error = raised { sync(orders_per_call: 1).save_orders(1000, [order(1), order(2)]) }

    assert_kind_of Newsman::APIError, error
    assert_equal "remarketing.saveOrders", error.operation
    assert_equal 2, @api.requests.length
  end

  test "refuses orders that cannot be read one by one" do
    [5, "A1", { "order_no" => "1" }].each do |orders|
      error = raised { sync.save_orders(1000, orders) }

      assert_kind_of Newsman::InvalidArgumentError, error
      assert error.message.start_with?("The orders must be an Array")
    end
  end

  test "reports nothing for an answer that is not a list of results and goes on" do
    checked = Newsman::Order.create(order_no: "A1", email: "a@example.org", total: 10, currency: "EUR",
                                    products: [{ id: 1, quantity: 1, price: 10 }])
    [nil, "queued", true, 12].each do |answer|
      api = Newsman::Testing::MockAPI.new.reply(answer).reply({ "A1" => { "saved" => true, "errors" => [] } })

      results = Newsman::OrderSync.new(api.client, orders_per_call: 1).save_orders(1000, [checked, checked])

      assert_equal({ "A1" => { "saved" => true, "errors" => [] } }, results)
      assert_equal 2, api.requests.length
    end
  end

  test "reads an answer that came as a list by position" do
    # Orders numbered 0, 1, 2 come back from NewsMAN as a list, not keyed by number.
    @api.reply([true, { "saved" => false, "errors" => ["Invalid email"], "note" => "x" }, 0])

    results = sync.save_orders(1000, [order(0), order(1)])

    assert_equal({ "0" => { "saved" => true, "errors" => [] },
                   "1" => { "saved" => false, "errors" => ["Invalid email"], "note" => "x" },
                   "2" => { "saved" => false, "errors" => [] } }, results)
  end

  test "an order of a class of your own is read through its to h" do
    checkout = Data.define(:number) do
      def to_h
        { order_no: "A-#{number}", email: "john@example.org", products: [{ id: 23, quantity: 1, price: 10 }],
          total: 10, currency: "EUR" }
      end
    end
    @api.reply("purchase-1")

    assert_equal "purchase-1", sync.save_order(1000, checkout.new(7))

    sent = @api.last_request.params

    assert_equal({ "order_no" => "A-7", "email" => "john@example.org", "total" => 10, "currency" => "EUR" },
                 sent["order_details"])
    assert_equal [{ "id" => 23, "quantity" => 1, "price" => 10 }], sent["order_products"]
  end

  test "refuses what is not a client" do
    error = assert_raises(Newsman::InvalidArgumentError) { Newsman::OrderSync.new(@api) }

    assert_equal "OrderSync takes a Newsman::Client.", error.message
  end
end
