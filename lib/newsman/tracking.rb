# frozen_string_literal: true

require_relative "errors"
require_relative "client"
require_relative "encoding"
require_relative "js_text"

module Newsman
  # Renders the NewsMAN Remarketing JavaScript for a page made on the server: the loader and the
  # events of the page.
  #
  #   script = Newsman::TrackingScript.from_settings(client.remarketing.get_settings(list_id: 12345))
  #   script.currency("RON")
  #         .identify("john@example.org", "John", "Doe")
  #         .view_product({ "id" => "S-003", "name" => "Elkton Jacket", "price" => "249" })
  #   html << script.render # a <script> element, to print before </body>
  #
  # Every value is encoded in a way that cannot close the script element or break out of a
  # string, so data coming from customers (names, search terms, product titles) is safe to pass.
  # The text is, byte for byte, what the other NewsMAN SDKs print.
  #
  # Every method that adds something returns the script itself, so the calls can be chained;
  # one that refuses its input raises InvalidArgumentError and adds nothing. A value can be a
  # String, a Symbol, a number, true, false, nil, an Array or a Hash of them, a BigDecimal
  # (written as a number), a Date or a Time (written "YYYY-MM-DD HH:MM:SS"). A Hash keeps the order of
  # its keys; a key whose value is NOT_GIVEN is left out.
  class TrackingScript
    # Where the tracking script is loaded from.
    DEFAULT_SCRIPT_HOST = "https://t.newsmanapp.com"

    REMARKETING_ID = /\A[A-Za-z0-9]+(-[A-Za-z0-9]+){3}\z/
    SCRIPT_HOST = %r{\Ahttps://[A-Za-z0-9.-]+(:[0-9]+)?(/[A-Za-z0-9._~/-]*)?\z}
    OPTION_NAME = /\A[A-Za-z_][A-Za-z0-9_]*\z/
    HTML = { "&" => "&amp;", "<" => "&lt;", ">" => "&gt;", '"' => "&quot;", "'" => "&#039;" }.freeze
    LOADER = '(function(w, d, e, f, c, l, n) { ["identify", "track", "run"].map(function(m) ' \
             "{ w[f][m] = function() { w[f].push([m].concat([].slice.call(arguments))); }; }); " \
             'l = d.createElement(e); l.async = 1; l.src = (w[c].js_prefix || %<host>s) + "/jt/t.js"; ' \
             'l.setAttribute("data-site-id", %<id>s); ' \
             "n = d.getElementsByTagName(e)[0]; n.parentNode.insertBefore(l, n); })" \
             '(window, document, "script", "_nzm", "_nzm_config");'
    private_constant :REMARKETING_ID, :SCRIPT_HOST, :OPTION_NAME, :HTML, :LOADER

    # A script for the list whose remarketing settings are given.
    #
    #   script = Newsman::TrackingScript.from_settings(client.remarketing.get_settings(list_id: 12345))
    #
    # @param settings [Hash] the answer of remarketing.getSettings
    # @return [TrackingScript]
    # @raise [InvalidArgumentError] when the settings lack one of the four parts of the id
    def self.from_settings(settings)
      parts = %w[site_id list_id form_id control_list_hash].map do |key|
        value = settings.is_a?(Hash) ? settings[key] : nil
        text = if value.is_a?(String) then value
               elsif JSText.number?(value) then JSText.number_text(value)
               else ""
               end
        raise InvalidArgumentError, "The remarketing settings have no #{key}." if text.empty?

        text
      end
      new(parts.join("-"))
    end

    # @return [String] the remarketing id the script reports to
    attr_reader :remarketing_id

    # @param remarketing_id [String] the remarketing id of the list, "site-list-form-hash", from
    #   the NewsMAN account (Settings > Remarketing)
    # @raise [InvalidArgumentError] when the id does not have four parts joined by dashes
    def initialize(remarketing_id)
      id = remarketing_id.is_a?(String) ? remarketing_id.strip : ""
      unless REMARKETING_ID.match?(id)
        raise InvalidArgumentError, "The remarketing id must have four parts joined by dashes: site-list-form-hash."
      end

      @remarketing_id = id.freeze
      @script_host = DEFAULT_SCRIPT_HOST
      @nonce = nil
      # The currency code, already encoded.
      @currency = nil
      @send_pageview = true
      @ecommerce = false
      # Option name => its value, already encoded.
      @config = {}
      # JavaScript statements, in order.
      @statements = []
    end

    # Sets the nonce of the page's Content Security Policy on the script element.
    #
    #   script.nonce(content_security_policy_nonce) # Rails
    #
    # @param nonce [String, nil] the nonce of this page view; nil or empty for no nonce
    # @return [self]
    # @raise [InvalidArgumentError] when the nonce is not text
    def nonce(nonce)
      raise InvalidArgumentError, "The nonce must be text." unless nonce.nil? || nonce.is_a?(String)

      @nonce = nonce
      self
    end

    # Loads the tracking script from another host (a first-party proxy of t.newsmanapp.com).
    #
    #   script.script_host("https://t.shop.example")
    #
    # @param url [String] the https address the script is loaded from, without a query string
    # @return [self]
    # @raise [InvalidArgumentError] when the address is not such a URL
    def script_host(url)
      unless url.is_a?(String) && SCRIPT_HOST.match?(url)
        raise InvalidArgumentError, "The script host must be an https URL without a query string."
      end

      @script_host = url.sub(%r{/+\z}, "")
      self
    end

    # Sets the currency of the prices on the page.
    #
    #   script.currency("EUR")
    #
    # @param code [String, nil] the currency code, for example "EUR"; nil for no currency
    # @return [self]
    def currency(code)
      @currency = code.nil? ? nil : json(code)
      self
    end

    # Sets one option of the tracker (_nzm_config).
    #
    #   script.config("no_tracking", 1)
    #
    # @param name [String] the name of the option: letters, digits and "_"
    # @param value [Object] its value
    # @return [self]
    # @raise [InvalidArgumentError] when the name is not a name, or the value cannot be encoded
    def config(name, value)
      raise InvalidArgumentError, "The option name is not valid." unless name.is_a?(String) && OPTION_NAME.match?(name)

      @config[name] = json(value)
      self
    end

    # Leaves out the page view the script sends at its end, for a script that only reports an
    # action made on a page already tracked.
    #
    #   script.without_pageview.add_to_cart({ "id" => "S-003", "quantity" => 1 })
    #
    # @return [self]
    def without_pageview
      @send_pageview = false
      self
    end

    # Tells the tracker who the visitor is, after a login or once the email is known.
    #
    #   script.identify("john@example.org", "John", "Doe")
    #
    # @param email [String] the email address of the visitor
    # @param firstname [String, nil] the first name; left out when empty
    # @param lastname [String, nil] the last name; left out when empty
    # @return [self]
    def identify(email, firstname = "", lastname = "")
      person = { "email" => email }
      person["first_name"] = firstname unless firstname.nil? || firstname == ""
      person["last_name"] = lastname unless lastname.nil? || lastname == ""
      @statements << "_nzm.identify(#{json(person)});"
      self
    end

    # A product page was viewed.
    #
    #   script.view_product({ "id" => "S-003", "name" => "Elkton Jacket", "category" => "Jackets", "price" => "249" })
    #
    # @param product [Hash] id, name, category, price, and optionally brand, variant
    # @return [self]
    # @raise [InvalidArgumentError] when the product has no id
    def view_product(product)
      ecommerce_event([command("ec:addProduct", checked(product)), command("ec:setAction", "detail")])
    end

    # Products were shown in a list (category page, search results).
    #
    #   script.view_list([
    #     { "id" => "S-003", "name" => "Elkton Jacket", "category" => "Jackets", "position" => 1 },
    #     { "id" => "S-004", "name" => "Elkton Vest", "category" => "Jackets", "position" => 2 }
    #   ])
    #
    # @param products [Enumerable<Hash>] each with id, name, category, and optionally list, position
    # @return [self]
    # @raise [InvalidArgumentError] when this is not a list of products, or one has no id
    def view_list(products)
      items = list_of(products)
      raise InvalidArgumentError, "The products must be a list of products." if items.nil?

      ecommerce_event(items.map { |product| command("ec:addImpression", checked(product)) })
    end

    # A product was added to the cart.
    #
    #   script.add_to_cart({ "id" => "S-003", "name" => "Jacket", "price" => "249", "quantity" => 1 })
    #
    # @param product [Hash] id, name, price, quantity, and optionally brand, category
    # @return [self]
    # @raise [InvalidArgumentError] when the product has no id
    def add_to_cart(product)
      ecommerce_event([command("ec:addProduct", checked(product)), command("ec:setAction", "add"),
                       command("send", "event", "UX", "click", "add to cart")])
    end

    # A product was removed from the cart.
    #
    #   script.remove_from_cart({ "id" => "S-003", "quantity" => 1 })
    #
    # @param product [Hash] id and quantity
    # @return [self]
    # @raise [InvalidArgumentError] when the product has no id
    def remove_from_cart(product)
      ecommerce_event([command("ec:addProduct", checked(product)), command("ec:setAction", "remove"),
                       command("send", "event", "UX", "click", "remove from cart")])
    end

    # An order was placed. Print it once, on the page shown right after the purchase.
    #
    #   script.purchase(
    #     { "id" => "1042", "revenue" => "89.97", "shipping" => "15" },
    #     [{ "id" => 23, "name" => "Shirt", "category" => "Men", "price" => "24.99", "quantity" => 3 }]
    #   )
    #
    # @param order [Hash] id and revenue, and optionally affiliation, tax, shipping
    # @param products [Enumerable<Hash>] each with id, name, category, price, quantity
    # @return [self]
    # @raise [InvalidArgumentError] when the order has no id, there is no product, or a product has
    #   no id
    def purchase(order, products)
      raise InvalidArgumentError, "The purchase needs the order id." unless order.is_a?(Hash) && id?(id_of(order))

      items = list_of(products)
      raise InvalidArgumentError, "The purchase needs at least one product." if items.nil? || items.empty?

      statements = items.map { |product| command("ec:addProduct", checked(product)) }
      statements << command("ec:setAction", "purchase", order)
      ecommerce_event(statements)
    end

    # Reports a custom event with its properties.
    #
    #   script.track("wishlist_add", { "product" => "S-003" })
    #
    # @param event [String] the name of the event
    # @param properties [Hash, nil] its properties; default none
    # @return [self]
    # @raise [InvalidArgumentError] when a value cannot be encoded
    def track(event, properties = nil)
      @statements << "_nzm.track(#{json(event)}, #{json(properties.nil? ? {} : properties)});"
      self
    end

    # Adds any other tracker command: _nzm.run(...arguments).
    #
    #   script.run("set", "page", "/search?q=jacket")
    #
    # @param command_arguments [Array] the name of the command, then its arguments
    # @return [self]
    # @raise [InvalidArgumentError] when no name is given, or a value cannot be encoded
    def run(*command_arguments)
      @statements << command(*command_arguments)
      self
    end

    # The JavaScript alone, without the script element, for a page that prints scripts through
    # its own mechanism.
    #
    # @return [String]
    def render_js
      lines = ["var _nzm = _nzm || []; var _nzm_config = _nzm_config || [];"]
      @config.each { |name, value| lines << "_nzm_config[#{json(name)}] = #{value};" }
      lines << format(LOADER, host: json(@script_host), id: json(@remarketing_id))
      lines << '_nzm.run("require", "ec");' if @ecommerce
      lines << "_nzm.run(\"set\", \"currencyCode\", #{@currency});" unless @currency.nil?
      lines.concat(@statements)
      lines << '_nzm.run("send", "pageview");' if @send_pageview
      lines.join("\n")
    end

    # The script element, ready to print before the closing body tag.
    #
    #   html << script.render
    #
    # In a Rails view print it with +raw+ or +html_safe+: it is already encoded.
    #
    # @return [String]
    def render
      attribute = @nonce.nil? || @nonce.empty? ? "" : " nonce=\"#{JSText.utf8(@nonce).gsub(/[&<>"']/, HTML)}\""
      "<script#{attribute}>\n#{render_js}\n</script>"
    end
    alias to_s render

    def inspect = "#<Newsman::TrackingScript remarketing_id=#{@remarketing_id.inspect}>"

    private

    def ecommerce_event(statements)
      @ecommerce = true
      @statements.concat(statements)
      self
    end

    def command(*arguments)
      raise InvalidArgumentError, "A tracker command needs at least its name." if arguments.empty?

      "_nzm.run(#{arguments.map { |argument| json(argument) }.join(", ")});"
    end

    def id_of(item) = item.key?("id") ? item["id"] : item[:id]

    def id?(value) = (value.is_a?(String) && !value.empty?) || JSText.number?(value)

    def checked(product)
      raise InvalidArgumentError, "A product needs an id." unless product.is_a?(Hash) && id?(id_of(product))

      product
    end

    # The products as an Array; nil when they are not a list of things.
    def list_of(products)
      return nil if products.is_a?(Hash) || products.is_a?(String) || !products.is_a?(Enumerable)

      products.to_a
    end

    # JSON that is safe inside a script element and plain ASCII: see JSText.script_string. The
    # result is, byte for byte, what the other NewsMAN SDKs print.
    def json(value)
      if value.equal?(NOT_GIVEN)
        raise InvalidArgumentError, "A value of the tracking script cannot be encoded: it is not data."
      end

      encode(value, [])
    end

    # Compact JSON as JavaScript's JSON.stringify writes it.
    def encode(value, parents)
      case value
      when nil, NOT_GIVEN then "null"
      when true, false, Integer then value.to_s
      when String, Symbol then JSText.script_string(value.to_s)
      when Float then value.finite? ? JSText.number_text(value) : "null"
      when Hash
        inside(value, parents) do
          pairs = value.reject { |_, item| item.equal?(NOT_GIVEN) }
                       .map { |name, item| "#{JSText.script_string(key(name))}:#{encode(item, parents)}" }
          "{#{pairs.join(",")}}"
        end
      when Array then inside(value, parents) { "[#{value.map { |item| encode(item, parents) }.join(",")}]" }
      else encode(plain(value), parents)
      end
    end

    def inside(value, parents)
      if parents.any? { |parent| parent.equal?(value) }
        raise InvalidArgumentError, "A value of the tracking script cannot be encoded: it contains itself."
      end

      parents.push(value)
      text = yield
      parents.pop
      text
    end

    # A Date, a Time, a BigDecimal or a whole Rational as a value JSON has.
    def plain(value)
      return value.strftime(Encoding::TIME_FORMAT) if value.is_a?(Time)

      text = Encoding.date_text(value)
      return text if text
      return value.to_f if defined?(BigDecimal) && value.is_a?(BigDecimal)
      return value.to_i if value.is_a?(Rational) && value.denominator == 1

      raise InvalidArgumentError, "A value of the tracking script cannot be encoded: a #{value.class} is not data."
    end

    def key(name)
      case name
      when String, Symbol, true, false then name.to_s
      when nil then "null"
      when Integer, Float then JSText.number_text(name)
      else
        raise InvalidArgumentError,
              "A value of the tracking script cannot be encoded: a key of type #{name.class} has no JSON form."
      end
    end
  end
end
