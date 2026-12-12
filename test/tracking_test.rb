# frozen_string_literal: true

require_relative "test_helper"
require_relative "../lib/newsman/tracking"
require "date"

# The remarketing script for a page made on the server.
class TrackingTest < Minitest::Test
  include TestClient

  ID = "12345-1234-000000000000000000000000-0123456789abcdef0123456789abcdef"
  Script = Newsman::TrackingScript

  # The step names of the contract (the method names of the PHP and Node.js SDKs) => ours.
  METHODS = {
    "nonce" => :nonce, "scriptHost" => :script_host, "currency" => :currency, "config" => :config,
    "withoutPageview" => :without_pageview, "identify" => :identify, "viewProduct" => :view_product,
    "viewList" => :view_list, "addToCart" => :add_to_cart, "removeFromCart" => :remove_from_cart,
    "purchase" => :purchase, "track" => :track, "run" => :run
  }.freeze
  LINE_SEPARATOR = "\u2028"
  PARAGRAPH_SEPARATOR = "\u2029"

  # The lines of the script that report something, without the loader.
  def statements(script) = script.render_js.split("\n").select { |line| line.start_with?("_nzm.") }

  # The one statement of a script made with without_pageview.
  def only(script)
    lines = statements(script)

    assert_equal 1, lines.length, lines.inspect
    lines.first
  end

  def run_of(*values) = only(Script.new(ID).without_pageview.run(*values))

  def refused(&)
    assert_raises(Newsman::InvalidArgumentError, &).message
  end

  test "the contract has tracking cases and only steps this SDK knows" do
    cases = contract["tracking"]

    assert_operator cases.length, :>=, 9
    assert_empty cases.flat_map { |entry| entry["steps"].map(&:first) }.uniq - METHODS.keys
    METHODS.each_value { |name| assert_includes Script.public_instance_methods, name }
  end

  test "the script is rendered as by the other SDKs in every case of the contract" do
    contract["tracking"].each_with_index do |expected, index|
      script = Script.new(expected["id"])
      expected["steps"].each { |method, *values| script.public_send(METHODS.fetch(method), *values) }

      assert_equal expected["js"], script.render_js, "case #{index}"
      assert_equal expected["html"], script.render, "case #{index}"
      assert_equal expected["html"], script.to_s, "case #{index}"
      assert_equal expected["js"].b, script.render_js.b, "case #{index}"
    end
  end

  test "the script cannot be closed or broken out of by a value" do
    line = "a#{LINE_SEPARATOR}b#{PARAGRAPH_SEPARATOR}c"
    script = Script.new(ID)
                   .identify("a@example.org", "</script><script>alert(1)</script>", '"; alert(2); //')
                   .track("it's", { "html" => "<!-- <b>&amp;</b> -->", "line" => line })
    js = script.render_js

    refute_match(%r{</script|<!--|-->}i, js)
    refute_includes js, "'"
    refute_match(/[^\x20-\x7e\n]/, js)
    # Still the same data once the browser reads it: what is between the brackets of a call is
    # JSON.
    calls = statements(script).reject { |text| text.start_with?("_nzm.run(") }
                              .map { |text| JSON.parse("[#{text[(text.index("(") + 1)...-2]}]") }

    assert_equal [[{ "email" => "a@example.org", "first_name" => "</script><script>alert(1)</script>",
                     "last_name" => '"; alert(2); //' }],
                  ["it's", { "html" => "<!-- <b>&amp;</b> -->", "line" => line }]], calls
  end

  test "every dangerous character is written as the other SDKs write it" do
    assert_equal '_nzm.run("\\u003C\\u003E\\u0026\\u0027");', run_of("<>&'")
    assert_equal '_nzm.run("a\\u0022b");', run_of('a"b')
    assert_equal '_nzm.run("a\\\\b");', run_of("a\\b")
    assert_equal '_nzm.run("a\\\\\\u0022b");', run_of('a\\"b')
    assert_equal '_nzm.run("a\\nb\\tc\\rd\\be\\ff");', run_of("a\nb\tc\rd\be\ff")
    assert_equal '_nzm.run("\\u0000\\u001f");', run_of("\x00\x1f")
    assert_equal '_nzm.run("\\u2028\\u2029");', run_of(LINE_SEPARATOR + PARAGRAPH_SEPARATOR)
    assert_equal '_nzm.run("\\u0103\\ufeff\\ud83d\\ude00");', run_of("ă\uFEFF\u{1F600}")
    # Bytes that are not UTF-8 are written as the replacement character, as the Go SDK does.
    assert_equal '_nzm.run("a\\ufffdb");', run_of("a\xFFb")
    # JavaScript leaves this control character as it is, and so do the other SDKs.
    assert_equal "_nzm.run(\"a\x7fb\");", run_of("a\x7fb")
    assert_equal '_nzm.run("\\\\u007f");', run_of("\\u007f")
    assert_equal '_nzm.run("a/b");', run_of("a/b")
    assert_equal '_nzm.run({"\\u003Ck\\u003E":["\\u0027"]});', run_of({ "<k>" => ["'"] })
  end

  test "a value is written as JavaScript writes it" do
    [
      [1, "1"], [-7, "-7"], [1.0, "1"], [12.5, "12.5"], [-0.0, "0"], [0.1 + 0.2, "0.30000000000000004"],
      [1e20, "100000000000000000000"], [1e21, "1e+21"], [-1e21, "-1e+21"],
      [123_456_789_012_345_680_000.0, "123456789012345680000"], [0.000001, "0.000001"],
      [0.000001234, "0.000001234"], [1e-7, "1e-7"], [1.5e-7, "1.5e-7"], [-2.5e-9, "-2.5e-9"],
      [5e-324, "5e-324"], [1.7976931348623157e308, "1.7976931348623157e+308"], [Float::NAN, "null"],
      [Float::INFINITY, "null"], [-Float::INFINITY, "null"], [true, "true"], [false, "false"], [nil, "null"],
      [10**30, "1000000000000000000000000000000"],
      [Date.new(2026, 1, 31), '"2026-01-31"'], [Time.new(2026, 1, 31, 10, 0, 0), '"2026-01-31 10:00:00"'],
      [Rational(6, 2), "3"], [:sym, '"sym"'], [[], "[]"], [{}, "{}"], [[1, "a"], '[1,"a"]'],
      [[1.0, [2.50, nil]], "[1,[2.5,null]]"], [{ "a" => 1.0, "b" => { "c" => [true] } }, '{"a":1,"b":{"c":[true]}}'],
      [{ 1 => "a", 2.5 => "b", nil => "d" }, '{"1":"a","2.5":"b","null":"d"}'],
      [{ true => "c", "é" => false, k: 1 }, '{"true":"c","\\u00e9":false,"k":1}']
    ].each do |value, written|
      assert_equal "_nzm.run(#{written});", run_of(value), value.inspect
    end
    # BigDecimal is not a dependency of the SDK (nor a default gem since Ruby 3.4): its cases
    # run when the application loaded it.
    return unless defined?(BigDecimal)

    [[BigDecimal("249.50"), "249.5"], [BigDecimal("3"), "3"]].each do |value, written|
      assert_equal "_nzm.run(#{written});", run_of(value), value.inspect
    end
  end

  test "a value that was not given is left out" do
    script = Script.new(ID).without_pageview.track("e", { "a" => Newsman::NOT_GIVEN, "b" => [Newsman::NOT_GIVEN] })

    assert_equal '_nzm.track("e", {"b":[null]});', only(script)
    assert_match("cannot be encoded: it is not data", refused { Script.new(ID).run("set", Newsman::NOT_GIVEN) })
  end

  test "the script is built from the remarketing settings of the API" do
    script = Script.from_settings({ "site_id" => 12_345, "list_id" => "1234", "form_id" => "abc",
                                    "control_list_hash" => "def" })

    assert_equal "12345-1234-abc-def", script.remarketing_id
    assert_instance_of Script, script
    assert_equal("The remarketing settings have no control_list_hash.",
                 refused { Script.from_settings({ "site_id" => 1, "list_id" => 2, "form_id" => 3 }) })
    assert_equal("The remarketing settings have no site_id.", refused { Script.from_settings(nil) })
    ["", nil, true, [1], { "a" => 1 }].each do |bad|
      assert_equal("The remarketing settings have no list_id.",
                   refused do
                     Script.from_settings({ "site_id" => 1.0, "list_id" => bad, "form_id" => 3,
                                            "control_list_hash" => "h" })
                   end)
    end
    assert_equal "1-2-3-h", Script.from_settings({ "site_id" => 1.0, "list_id" => 2, "form_id" => "3",
                                                   "control_list_hash" => "h" }).remarketing_id
  end

  test "the script refuses what it cannot use and keeps nothing of it" do
    {
      "a script host that is not https" => [->(s) { s.script_host("http://t.example") }, "script host must be"],
      "a script host with a query" => [->(s) { s.script_host("https://t.example/?a=1") }, "script host must be"],
      "a script host with a line end" => [->(s) { s.script_host("https://t.example\n") }, "script host must be"],
      "a script host that is nil" => [->(s) { s.script_host(nil) }, "script host must be"],
      "an option name that is not a name" => [->(s) { s.config("a]; alert(1); [", 1) }, "option name is not valid"],
      "an option name with a line end" => [->(s) { s.config("name\n", 1) }, "option name is not valid"],
      "an option value that is not data" => [->(s) { s.config("name", Object.new) }, "cannot be encoded"],
      "a product without an id" => [->(s) { s.view_product({ "name" => "x" }) }, "product needs an id"],
      "a list with a product without an id" => [->(s) { s.view_list([{ "id" => 1 }, { "name" => "x" }]) },
                                                "product needs an id"],
      "a list that is nil" => [->(s) { s.view_list(nil) }, "must be a list of products"],
      "one product in place of a list" => [->(s) { s.view_list({ "id" => 1 }) }, "must be a list of products"],
      "a purchase without an order id" => [->(s) { s.purchase({ "revenue" => 1 }, [{ "id" => 1 }]) },
                                           "needs the order id"],
      "a purchase with an empty order id" => [->(s) { s.purchase({ "id" => "" }, [{ "id" => 1 }]) },
                                              "needs the order id"],
      "a purchase without an order" => [->(s) { s.purchase(nil, [{ "id" => 1 }]) }, "needs the order id"],
      "a purchase without products" => [->(s) { s.purchase({ "id" => 1 }, []) }, "at least one product"],
      "a purchase whose products are nil" => [->(s) { s.purchase({ "id" => 1 }, nil) }, "at least one product"],
      "a purchase with one product in place of a list" => [->(s) { s.purchase({ "id" => 1 }, { "id" => 2 }) },
                                                           "at least one product"],
      "a purchase with a product without an id" => [->(s) { s.purchase({ "id" => 1 }, [{ "id" => 2 }, {}]) },
                                                    "product needs an id"],
      "a command without a name" => [lambda(&:run), "at least its name"],
      "a value that is not data" => [->(s) { s.run("set", "x", Set[1, 2]) }, "cannot be encoded"],
      "a function as a value" => [->(s) { s.run("set", -> { 1 }) }, "cannot be encoded"],
      "a value that is not data, deep inside" => [->(s) { s.track("e", { "a" => [Object.new] }) }, "cannot be encoded"],
      "a key that is no name" => [->(s) { s.track("e", { %w[a b] => 1 }) }, "cannot be encoded"],
      "a name that is not data" => [->(s) { s.identify("a@example.org", Object.new) }, "cannot be encoded"],
      "a nonce that is not text" => [->(s) { s.nonce(5) }, "nonce must be text"]
    }.each do |name, (build, message)|
      script = Script.new(ID)
      before = script.render

      assert_includes refused { build.call(script) }, message, name
      # What was refused left nothing behind.
      assert_equal before, script.render, name
    end
  end

  test "a value that contains itself is refused" do
    circular = {}
    circular["self"] = circular
    ring = []
    ring << [ring]
    twice = { "a" => 1 }

    [circular, ring].each do |value|
      assert_includes refused { Script.new(ID).run("set", "x", value) }, "cannot be encoded: it contains itself"
    end
    # The same value in two places is not a value inside itself.
    assert_equal '_nzm.run([{"a":1},{"a":1}]);', run_of([twice, twice])
  end

  test "the script refuses the remarketing id" do
    ["", "abc", "a-b-c", "a-b-c-d-e", 'a-b-c-d"', "a-b--d", "a-b-c-d e", nil, 5].each do |id|
      assert_equal "The remarketing id must have four parts joined by dashes: site-list-form-hash.",
                   refused { Script.new(id) }, id.inspect
    end
  end

  test "the remarketing id is trimmed and cannot be changed" do
    script = Script.new(" 1-2-3-4 ")

    assert_equal "1-2-3-4", script.remarketing_id
    assert_equal '#<Newsman::TrackingScript remarketing_id="1-2-3-4">', script.inspect
    assert_raises(NoMethodError) { script.remarketing_id = "5-6-7-8" }
    assert_predicate script.remarketing_id, :frozen?
  end

  test "a product of the tracking script must be a Hash with an id" do
    script = Script.new("1-2-3-4")

    [nil, "p1", ["p1"], {}, { "id" => "" }, { "id" => nil }, { "id" => true }, { "id" => [1] }].each do |product|
      assert_equal "A product needs an id.", refused { script.view_product(product) }, product.inspect
    end
    script.view_product({ "id" => 23, "name" => "Shirt" })
    script.view_product({ "id" => 0 })
    script.view_product({ id: "S-1" })

    assert_equal '_nzm.run("ec:addProduct", {"id":23,"name":"Shirt"});', statements(script)[1]
    assert_equal '_nzm.run("ec:addProduct", {"id":"S-1"});', statements(script)[5]
  end

  test "the script asks for the ecommerce part for a cart event alone" do
    [
      Script.new(ID).add_to_cart({ "id" => "S-003" }),
      Script.new(ID).remove_from_cart({ "id" => "S-003" }),
      Script.new(ID).view_product({ "id" => "S-003" }),
      Script.new(ID).view_list([{ "id" => "S-003" }]),
      Script.new(ID).purchase({ "id" => 1 }, [{ "id" => "S-003" }])
    ].each { |script| assert_includes script.render_js, '_nzm.run("require", "ec");' }
    refute_includes Script.new(ID).render_js, '_nzm.run("require", "ec");'
    refute_includes Script.new(ID).track("e").render_js, '_nzm.run("require", "ec");'
    refute_includes Script.new(ID).identify("a@b.c").render_js, '_nzm.run("require", "ec");'
  end

  test "every method that adds something gives the script back" do
    script = Script.new(ID)

    assert_same script, script.nonce("n")
    assert_same script, script.script_host("https://t.shop.example")
    assert_same script, script.currency("EUR")
    assert_same script, script.config("no_tracking", 1)
    assert_same script, script.without_pageview
    assert_same script, script.identify("a@example.org")
    assert_same script, script.view_product({ "id" => 1 })
    assert_same script, script.view_list([{ "id" => 1 }])
    assert_same script, script.add_to_cart({ "id" => 1 })
    assert_same script, script.remove_from_cart({ "id" => 1 })
    assert_same script, script.purchase({ "id" => 1 }, [{ "id" => 1 }])
    assert_same script, script.track("e")
    assert_same script, script.run("send", "event")
  end

  test "the products can come from anything that gives them one by one" do
    products = [{ "id" => 1 }, { "id" => 2 }]
    script = Script.new(ID).without_pageview.view_list(products.each).purchase({ "id" => "A1" }, products.lazy)

    assert_equal ['_nzm.run("require", "ec");', '_nzm.run("ec:addImpression", {"id":1});',
                  '_nzm.run("ec:addImpression", {"id":2});', '_nzm.run("ec:addProduct", {"id":1});',
                  '_nzm.run("ec:addProduct", {"id":2});', '_nzm.run("ec:setAction", "purchase", {"id":"A1"});'],
                 statements(script)
    assert_equal ['_nzm.run("require", "ec");'], statements(Script.new(ID).without_pageview.view_list([]))
  end

  test "the names of the visitor are left out when empty" do
    identified = ->(*names) { only(Script.new(ID).without_pageview.identify("a@example.org", *names)) }

    assert_equal '_nzm.identify({"email":"a@example.org"});', identified.call
    assert_equal '_nzm.identify({"email":"a@example.org"});', identified.call("", "")
    assert_equal '_nzm.identify({"email":"a@example.org"});', identified.call(nil, nil)
    assert_equal '_nzm.identify({"email":"a@example.org","last_name":"Pop"});', identified.call("", "Pop")
    assert_equal '_nzm.identify({"email":"a@example.org","first_name":"Ana"});', identified.call("Ana")
  end

  test "the nonce is written on the element and only there" do
    script = Script.new(ID).nonce("abc\"'<&>")

    assert script.render.start_with?("<script nonce=\"abc&quot;&#039;&lt;&amp;&gt;\">\n")
    assert script.render.end_with?("\n</script>")
    refute_includes script.render_js, "nonce"
    assert script.nonce("").render.start_with?("<script>\n")
    assert script.nonce("r4nd0m").nonce(nil).render.start_with?("<script>\n")
  end

  test "the script host and the options are written before the loader" do
    script = Script.new(ID).script_host("https://t.shop.example:8443/nzm//").config("b", "</script>")
                   .config("a", [1.0]).config("b", 2).currency("RON").currency(nil)
    lines = script.render_js.split("\n")

    assert_equal "https://t.newsmanapp.com", Script::DEFAULT_SCRIPT_HOST
    assert_equal ['_nzm_config["b"] = 2;', '_nzm_config["a"] = [1];'], lines[1..2]
    assert_includes lines[3], '(w[c].js_prefix || "https://t.shop.example:8443/nzm") + "/jt/t.js"'
    assert_includes lines[3], "l.setAttribute(\"data-site-id\", \"#{ID}\");"
    assert_equal ['_nzm.run("send", "pageview");'], lines[4..]
    refute_includes script.render_js, "currencyCode"
    assert_equal '_nzm.run("set", "currencyCode", "\\u003C/RON\\u003E");',
                 script.currency("</RON>").render_js.split("\n")[4]
  end

  test "a value changed after it was given does not change the script" do
    product = { "id" => 1, "name" => +"Shirt" }
    option = [1]
    script = Script.new(ID).config("list", option).view_product(product)
    before = script.render

    product["name"] << " and Hat"
    option << 2

    assert_equal before, script.render
  end
end
