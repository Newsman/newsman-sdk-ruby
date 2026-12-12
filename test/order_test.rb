# frozen_string_literal: true

require_relative "test_helper"
require_relative "../lib/newsman/testing"
require_relative "../lib/newsman/orders"
require_relative "../lib/newsman/order_sync"
require "date"
# Not a default gem from Ruby 3.4: the BigDecimal tests run where the bundle has it.
require "bigdecimal" unless Gem::Specification.find_all_by_name("bigdecimal").empty?

# The order builder: one checked item of remarketing.saveOrders.
class OrderTest < Minitest::Test
  DATA = {
    "order_no" => 1042,
    "email" => " john@example.org ",
    "firstname" => "John",
    "lastname" => "Doe",
    "phone" => "0723123456",
    "products" => [
      { "id" => 23, "quantity" => 3, "price" => 24.99, "variation_code" => "ZX-90" },
      { "id" => "sku-7", "quantity" => 1, "price" => "5.00" }
    ],
    "shipping" => 15,
    "total" => 89.97,
    "currency" => "EUR"
  }.freeze

  def create(...) = Newsman::Order.create(...)

  def to_json(value) = Newsman::Encoding.to_json(value)

  def refusal(data)
    assert_raises(Newsman::InvalidArgumentError) { create(data) }.message
  end

  def needs_bigdecimal
    skip "the bigdecimal gem is not installed" unless defined?(BigDecimal)
  end

  test "becomes one item of remarketing save orders" do
    order = create(DATA)

    assert_equal({ "order_no" => 1042, "email" => "john@example.org", "firstname" => "John", "lastname" => "Doe",
                   "phone" => "0723123456", "shipping" => 15, "fees" => 0, "total" => 89.97, "currency" => "EUR",
                   "products" => [
                     { "id" => 23, "quantity" => 3, "price" => 24.99, "variation_code" => "ZX-90" },
                     { "id" => "sku-7", "quantity" => 1, "price" => "5.00", "variation_code" => "" }
                   ] }, order)
    assert_instance_of Hash, order
    # The same text, key for key, as the other NewsMAN SDKs send.
    assert_equal '{"order_no":1042,"email":"john@example.org","firstname":"John","lastname":"Doe",' \
                 '"phone":"0723123456","shipping":15,"fees":0,"total":89.97,"currency":"EUR",' \
                 '"products":[{"id":23,"quantity":3,"price":24.99,"variation_code":"ZX-90"},' \
                 '{"id":"sku-7","quantity":1,"price":"5.00","variation_code":""}]}', to_json(order)
  end

  test "takes the fields by name as a hash or both" do
    by_name = create(**DATA.transform_keys(&:to_sym))
    both = create(DATA.merge("order_no" => 1), order_no: 1042)
    symbols = create(DATA.transform_keys(&:to_sym).merge(products: [{ id: 23, quantity: 3, price: 24.99,
                                                                      variation_code: "ZX-90" },
                                                                    { id: "sku-7", quantity: 1, price: "5.00" }]))

    assert_equal create(DATA), by_name
    assert_equal create(DATA), both
    assert_equal create(DATA), symbols
    assert_equal " john@example.org ", DATA["email"] # What was given is not changed.
  end

  test "carries the optional fields only when they are given" do
    order = create(DATA.merge("order_no" => "A-1", "firstname" => nil, "phone" => Newsman::NOT_GIVEN,
                              "status" => "processing", "created_at" => Time.new(2026, 12, 5, 9, 7, 3),
                              "discount" => 10, "discount_code" => "WELCOME", "rebates" => 2, "fees" => 1.5))

    assert_equal "A-1", order["order_no"]
    assert_equal "", order["firstname"]
    assert_equal "", order["phone"]
    assert_equal "processing", order["status"]
    assert_equal "2026-12-05 09:07:03", order["created_at"]
    assert_equal [10, "WELCOME", 2, 1.5], order.values_at("discount", "discount_code", "rebates", "fees")
    assert_equal %w[order_no email firstname lastname phone status created_at discount discount_code rebates
                    shipping fees total currency products], order.keys
    assert_equal "2026-12-05 21:59:45", create(DATA, created_at: "2026-12-05 21:59:45")["created_at"]
    refute_includes create(DATA), "status"
    refute_includes create(DATA, status: Newsman::NOT_GIVEN), "status"
  end

  test "sends an optional field given as nil as null" do
    order = create(DATA, status: nil, created_at: nil, discount: nil, discount_code: nil, rebates: nil)

    assert_equal JSON.parse(to_json(create(DATA))).merge("status" => nil, "created_at" => nil, "discount" => nil,
                                                         "discount_code" => nil, "rebates" => nil),
                 JSON.parse(to_json(order))
    # The shipping fee and the fees are always there.
    assert_equal [0, 0], create(DATA, shipping: nil, fees: nil).values_at("shipping", "fees")
  end

  test "writes the date of the order from its own fields" do
    {
      Time.new(2026, 1, 2, 3, 4, 5.999r) => "2026-01-02 03:04:05",
      Time.utc(2026, 12, 5, 23, 30, 0) => "2026-12-05 23:30:00",
      Time.new(2026, 12, 5, 23, 30, 0, "-08:00") => "2026-12-05 23:30:00",
      DateTime.new(2026, 12, 5, 23, 30, 0, "+02:00") => "2026-12-05 23:30:00",
      Date.new(2026, 12, 5) => "2026-12-05 00:00:00",
      Time.new(987, 6, 5, 4, 3, 2) => "0987-06-05 04:03:02",
      "yesterday" => "yesterday"
    }.each do |created_at, written|
      assert_equal written, create(DATA, created_at: created_at)["created_at"], created_at.inspect
    end
  end

  test "writes money given as a bigdecimal with its exact value and no exponent" do
    needs_bigdecimal
    order = create(DATA, total: BigDecimal("89.97"), shipping: BigDecimal("15.00"), fees: BigDecimal("0"),
                         discount: BigDecimal("10.5"), rebates: BigDecimal("1E+2"),
                         products: [{ "id" => 23, "quantity" => 3, "price" => BigDecimal("24.990") },
                                    { "id" => 24, "quantity" => BigDecimal("2"),
                                      "price" => BigDecimal("0.1") + BigDecimal("0.2") }])

    # BigDecimal keeps the value, not the digits it was written with: "15.00" is "15".
    assert_equal %w[89.97 15 0 10.5 100], order.values_at("total", "shipping", "fees", "discount", "rebates")
    assert_equal(%w[24.99 0.3], order["products"].map { |product| product["price"] })
    assert_equal "0.00000000000000000001", create(DATA, total: BigDecimal("1E-20"))["total"]
    # Only money is written as text: a quantity stays the number it is.
    assert_equal BigDecimal("2"), order["products"][1]["quantity"]
  end

  test "leaves money given as a number or a text as it is" do
    order = create(DATA, total: "89.97", shipping: 15.5, fees: 2, discount: "10,50",
                         products: [{ "id" => 1, "quantity" => 1, "price" => 0.1 }])

    assert_equal ["89.97", 15.5, 2, "10,50"], order.values_at("total", "shipping", "fees", "discount")
    assert_in_delta 0.1, order["products"][0]["price"]
    assert_equal 0, create(DATA, total: 0)["total"]
  end

  test "refuses money that is not a finite number" do
    changes = {
      { "fees" => Float::INFINITY } => "The fees of order 1042 is not",
      { "discount" => Float::NAN } => "The discount of order 1042 is not",
      { "products" => [{ "id" => 1, "quantity" => 1, "price" => -Float::INFINITY }] } =>
        "The product price of order 1042 is not"
    }
    if defined?(BigDecimal)
      changes[{ "total" => BigDecimal("NaN") }] = "The total of order 1042 is not"
      changes[{ "shipping" => BigDecimal("Infinity") }] = "The shipping of order 1042 is not"
    end
    changes.each do |change, message|
      text = refusal(DATA.merge(change))

      assert_match(/\A#{Regexp.escape(message)}/, text)
      assert_match(/a finite number\.\z/, text)
    end
  end

  test "is refused" do
    {
      { "order_no" => " " } => "order number must be",
      { "order_no" => 0 } => "order number must be",
      { "order_no" => "0" } => "order number must be",
      { "order_no" => 1.5 } => "order number must be",
      { "order_no" => 7.0 } => "order number must be",
      { "order_no" => true } => "order number must be",
      { "order_no" => nil } => "order number must be",
      { "order_no" => -3 } => "order number must be",
      { "email" => "" } => "Order 1042 is missing the email of the customer (email).",
      { "email" => 5 } => "missing the email of the customer",
      { "total" => nil } => "missing the total and the currency",
      { "total" => Newsman::NOT_GIVEN } => "missing the total and the currency",
      { "currency" => "" } => "missing the total and the currency",
      { "currency" => 978 } => "missing the total and the currency",
      { "products" => [] } => "missing at least one product",
      { "products" => nil } => "missing at least one product",
      { "products" => "sku-7" } => "missing at least one product",
      { "products" => 7 } => "missing at least one product",
      { "products" => { "id" => 1, "quantity" => 1, "price" => 2 } } => "missing at least one product",
      { "created_at" => 1_796_500_000 } => "not a valid date",
      { "created_at" => Object.new } => "not a valid date",
      { "products" => [{ "id" => 1, "quantity" => 1, "price" => 2 }, "sku-7"] } =>
        "Product 2 of order 1042 must be a Hash."
    }.each do |change, message|
      assert_includes refusal(DATA.merge(change)), message, change.inspect
    end
  end

  test "accepts any order number that is a text or a whole number above zero" do
    assert_equal 1, create(DATA, order_no: 1)["order_no"]
    assert_equal " A-1 ", create(DATA, order_no: " A-1 ")["order_no"]
    assert_equal "00", create(DATA, order_no: "00")["order_no"]
  end

  test "names everything that is missing at once" do
    error = assert_raises(Newsman::InvalidArgumentError) { create(order_no: 7) }

    assert_equal "Order 7 is missing the email of the customer (email), the total and the currency " \
                 "(total, currency), at least one product (products).", error.message
  end

  test "refuses an order that is not a hash" do
    ["12", [], 12, [["order_no", 7]]].each do |data|
      assert_equal "The order must be a Hash.", refusal(data)
    end
  end

  test "reads the products from anything enumerable" do
    lines = [1, 2].each.lazy.map { |n| { "id" => n, "quantity" => 1, "price" => n * 10 } }

    order = create(DATA, products: lines)

    assert_equal [{ "id" => 1, "quantity" => 1, "price" => 10, "variation_code" => "" },
                  { "id" => 2, "quantity" => 1, "price" => 20, "variation_code" => "" }], order["products"]
    assert_equal create(DATA)["products"], create(DATA, products: DATA["products"].each)["products"]
  end

  test "keeps of a product only what newsman reads" do
    order = create(DATA, products: [{ "id" => 1, "quantity" => 2, "price" => 3, "variation_code" => nil,
                                      "name" => "Shoes" },
                                    { "id" => 2, "price" => Newsman::NOT_GIVEN }])

    assert_equal [{ "id" => 1, "quantity" => 2, "price" => 3, "variation_code" => "" },
                  { "id" => 2, "variation_code" => "" }], order["products"]
  end

  test "is sent by the order sync with the details split from the products" do
    api = Newsman::Testing::MockAPI.new.reply("65f0c0ffee")

    saved = Newsman::OrderSync.new(api.client).save_order(1000, create(DATA, total: "89.97",
                                                                             created_at: Date.new(2026, 12, 5)))

    sent = api.last_request.params

    assert_equal "65f0c0ffee", saved
    assert_equal [1042, "89.97", "EUR", "2026-12-05 00:00:00"],
                 sent["order_details"].values_at("order_no", "total", "currency", "created_at")
    refute_includes sent["order_details"], "products"
    assert_equal 2, sent["order_products"].length
  end
end
