# frozen_string_literal: true

require_relative "test_helper"
require "newsman/reference"

# Everything known about an operation, as data.
class ReferenceTest < Minitest::Test
  test "an operation description names the Ruby method" do
    op = Newsman::Reference.describe("subscriber.saveSubscribe")

    assert_equal "subscriber.save_subscribe", op["ruby"]
    assert_equal Newsman.operation_info("subscriber.saveSubscribe").ruby_name, op["ruby"]
  end

  test "an operation that is not deprecated is not described as deprecated" do
    refute Newsman::Reference.describe("list.all")["deprecated"]
  end

  test "an unknown operation is not described" do
    assert_nil Newsman::Reference.describe("future.thing")
    assert_equal "", Newsman::Reference.summary("future.thing")
    assert_empty Newsman::Reference.notes("future.thing")
  end

  test "every operation is described with its texts" do
    Newsman.operations.each do |id|
      op = Newsman::Reference.describe(id)

      refute_nil op, id
      refute_empty op["summary"], id
      assert_equal Newsman::Reference.summary(id), op["summary"]
      assert_equal Newsman.operation_risk(id).to_s, op["effect"]
      refute_empty op["http"]
      assert_kind_of Array, op["notes"]
      assert_kind_of Array, op["errors"]
      assert_equal Newsman.operation_info(id).params.map(&:name), op["params"].keys
      JSON.generate(op)
    end
  end

  test "describes the parameters the answer the limit and the paging" do
    op = Newsman::Reference.describe("subscriber.search")
    list_id = op["params"]["list_id"]

    assert list_id["required"]
    refute_empty list_id["description"]
    refute_empty list_id["types"]
    assert_equal "list_id", op["params"].keys.first
    assert_equal "page", op["paging"]["style"]
    assert_equal "limit", op["paging"]["size_param"]
    assert_nil op["paging"]["items_key"]
    refute_empty op["rate_limit"]["bucket"]
    refute_empty op["notes"]
    refute_empty op["returns"]["types"]

    catalog = Newsman::Reference.describe("whatsapp.listCatalogProducts")

    assert_equal "records", catalog["paging"]["items_key"]
    assert_nil Newsman::Reference.describe("list.all")["paging"]
  end

  test "keeps the keys in the order of the other SDKs" do
    op = Newsman::Reference.describe("subscriber.saveSubscribe")

    assert_equal %w[id http ruby effect summary description notes params returns errors rate_limit paging csv
                    deprecated], op.keys
    assert_equal %w[list_id email], op["params"].keys.first(2)
    assert_equal %w[types required description example], op["params"]["list_id"].keys
  end

  test "keeps an example that is null" do
    nulls = Newsman.operations.sum do |id|
      Newsman::Reference.describe(id)["params"].values.count { |p| p.key?("example") && p["example"].nil? }
    end

    assert_operator nulls, :>, 0
  end

  test "gives the notes from practice" do
    assert_includes Newsman::Reference.describe("subscriber.saveSubscribe")["notes"].join(" "), "127.0.0.1"
    assert_empty Newsman::Reference.notes("list.all")
  end

  test "every note is on an operation of the API and names only Ruby methods" do
    Newsman::Reference.noted_operations.each do |id|
      refute_nil Newsman.operation_info(id), id
      Newsman::Reference.notes(id).each do |note|
        refute_match(/Client\.Paginate|paginate\(\)|TransactionalMailer\.Send|\.send\(\)/, note, id)
        refute_includes note, "either way. so do not rely"
        refute_match(/20[0-9]{2}|NewsMAN (said|confirmed)/, note, id)
      end
    end

    assert_equal Newsman::Reference.noted_operations.sort, Newsman::Reference.noted_operations
  end

  test "a change to a description does not reach the next one" do
    first = Newsman::Reference.describe("subscriber.saveSubscribe")
    first["notes"][0] << "changed"
    first["params"]["list_id"]["description"] << "changed"
    first["returns"]["description"] << "changed"
    first["errors"] << {}

    again = Newsman::Reference.describe("subscriber.saveSubscribe")

    refute_includes again["notes"][0], "changed"
    refute_includes again["params"]["list_id"]["description"], "changed"
    refute_includes again["returns"]["description"], "changed"
    refute_includes again["errors"], {}
  end

  test "the texts of the API are read once and frozen" do
    docs = Newsman::Reference.docs

    assert_same docs, Newsman::Reference.docs
    assert_predicate docs, :frozen?
    assert_predicate docs["list.all"]["summary"], :frozen?
    assert_equal Newsman.operations.sort, docs.keys.sort
  end
end
