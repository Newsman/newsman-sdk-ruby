# Ecommerce: orders and the tracking script

NewsMAN Remarketing needs two things from a shop: the orders, and what visitors do on the
site. The orders are sent from the server; the visits are reported by a script in the page.

The examples use `client`, a `Newsman::Client`: see [Getting started](getting-started.md). The
list id 12345 is the list linked to the website in NewsMAN.

## Orders

```ruby
require "bigdecimal"

order = Newsman::Order.create(
  order_no: 1042,
  email: "john@example.org",
  firstname: "John",
  lastname: "Doe",
  phone: "40700000000",
  products: [
    { id: 23, quantity: 3, price: BigDecimal("24.99"), variation_code: "ZX-90" },
    { id: "sku-2", quantity: 1, price: 10 }
  ],
  shipping: 15,
  discount: 5,
  discount_code: "SAVE5",
  status: "processing",
  created_at: Time.now,
  total: BigDecimal("94.97"),
  currency: "EUR"
)

sync = Newsman::OrderSync.new(client)
purchase_id = sync.save_order(12345, order) # one order, when it is placed
```

`Newsman::Order.create` checks the order and fills in what NewsMAN expects to be there. It makes
no API call; the result is a plain Hash with String keys, in the shape NewsMAN takes. The fields
can be given as keywords, as one Hash (String or Symbol keys), or both.

- Required: `order_no` (a String, or a whole number above 0), `email`, `total` with `currency`,
  and at least one product. Without them it raises `Newsman::InvalidArgumentError`.
- A product has `id`, `quantity`, `price` (the sale price of one unit) and, when it has one,
  `variation_code`.
- `total` is what the buyer pays in the end: after discounts and with shipping.
- An amount (`price`, `total`, `shipping`, `fees`, `discount`, `rebates`) takes an Integer, a
  Float, a String or a `BigDecimal`. A `BigDecimal` is the exact decimal, the way a price
  column of a database is often read: it is sent with its own digits, never through a Float, so
  `BigDecimal("94.97")` arrives as 94.97 and not as 94.96999. A String is sent as it is.
  (`bigdecimal` is a gem of its own since Ruby 3.4: add it to the Gemfile of your application
  to use it.)
- `created_at` takes a `Time`, a `DateTime`, a `Date` or a String. A String
  ("YYYY-MM-DD HH:MM:SS") is sent as it is. A `Time` is sent in that form too, from its own
  wall clock: it is not converted to another time zone, and the offset is not sent. Give the
  time the shop shows.
- `shipping` and `fees` are 0 when left out. The optional ones are `firstname`, `lastname`,
  `phone`, `status`, `created_at`, `discount`, `discount_code` and `rebates`; a field left out
  is not sent, and `status`, `created_at`, `discount`, `discount_code` and `rebates` given as
  `nil` are sent as null.

`save_order` answers with the NewsMAN id of the saved purchase; the id is `"already_saved"`
when the same order was received in the last hour, and the answer is `false` when the order
could not be queued.

```ruby run
require "newsman/sdk"

api = Newsman::Testing::MockAPI.new
api.reply("65f0c0ffee")
client = api.client

order = Newsman::Order.create(
  order_no: 1042,
  email: "john@example.org",
  products: [{ id: "S-003", quantity: 3, price: "24.99" }],
  total: "74.97",
  currency: "EUR"
)
p order # what is sent: shipping, fees, phone and variation_code filled in

puts Newsman::OrderSync.new(client).save_order(12345, order) # "65f0c0ffee"
```

### Many orders

For the order history of a shop, send any number of orders. The SDK groups them into calls and
NewsMAN saves them in the background:

```ruby
# ShopOrder is a model of your application; find_each reads the table 1000 rows at a time.
orders = ShopOrder.includes(:lines).find_each.lazy.map do |shop_order|
  Newsman::Order.create(
    order_no: shop_order.id,
    email: shop_order.email,
    products: shop_order.lines.map { |line| { id: line.sku, quantity: line.quantity, price: line.price } },
    total: shop_order.total,
    currency: "EUR"
  )
end

sync = Newsman::OrderSync.new(client)
results = sync.save_orders(12345, orders)
results.each do |order_no, result|
  puts order_no, result["errors"] unless result["saved"]
end
```

- The orders are anything with an `each` method: an Array, an Enumerator, an
  `Enumerator::Lazy` as above. They are read one at a time, so a long history is never all in
  memory. An order may also be an object of your own whose `to_h` gives the Hash.
- The answer has one entry per order, keyed by the order number:
  `{"saved" => true or false, "errors" => [...]}`. NewsMAN leaves out an order whose order
  number it does not accept.
- One call carries 1000 orders. `Newsman::OrderSync.new(client, orders_per_call: 5000)` changes
  that; 5000 (`Newsman::OrderSync::MAX_ORDERS_PER_CALL`) is the most NewsMAN accepts.
- NewsMAN takes 30 of these calls a minute (together with `remarketing.saveOrdersFromXML`). For
  a very long history, give the client a rate limiter (see
  [Rate limits](configuration.md#rate-limits)) so the calls are paced instead of refused.
- When a call fails, the error is raised; the orders of the earlier calls are already queued.
- A list that has no remarketing is refused (error 1508).
- For another timeout, give it a copy of the client: `Newsman::OrderSync.new(client.with(timeout: 120))`.

A first load of several years of orders is in [Data work](data-work.md).

## Order status

When the status of an order changes in the shop:

```ruby
client.remarketing.set_purchase_status(list_id: 12345, order_id: "1042", status: "completed")
```

The status is the shop platform's own word for it (pending, processing, on-hold, completed,
canceled...). `order_id` is a String. With `email:`, the cart of that customer is cleared as
well. When NewsMAN does not have the order yet, it tries again in the background.

## The tracking script

`Newsman::TrackingScript` writes the script element that reports what a visitor does, for pages
whose HTML is made on the server (ERB, Rails views, or any other way).

It needs the remarketing id of the list: four parts joined by dashes, "site-list-form-hash",
from the NewsMAN account (Settings > Remarketing). It is not a secret: it is printed in the
page.

```ruby
settings = client.remarketing.get_settings(list_id: 12345)
script = Newsman::TrackingScript.from_settings(settings)
script.currency("EUR")

# When the site has a Content Security Policy: the nonce your server made for this page.
script.nonce("bm9uY2U") # content_security_policy_nonce in a Rails view

# On a product page:
script.view_product({ "id" => "S-003", "name" => "Elkton Jacket", "category" => "Jackets", "price" => "249" })

# Once the visitor is known (logged in, or gave an email):
script.identify("john@example.org", "John", "Doe")

html = script.render # a <script> element, to print before </body>
```

`remarketing.getSettings` is an API call: read the remarketing id once
(`script.remarketing_id`), keep it in your configuration, and make the script from it on every
page:

```ruby run
require "newsman/sdk"

remarketing_id = "12345-12345-000000000000000000000000-0123456789abcdef" # from your configuration

script = Newsman::TrackingScript.new(remarketing_id) # one per page view
script.currency("EUR")

page = "<!doctype html><html><body><h1>Welcome</h1>#{script.render}</body></html>"
puts page
```

In a Rails view, print it with `raw` (or call `html_safe` on it): the values you gave the script
are already encoded.

```erb
<%= raw Newsman::TrackingScript.new(Rails.configuration.x.newsman_remarketing_id)
          .nonce(content_security_policy_nonce)
          .currency("EUR")
          .render %>
```

| Page or action           | Method                                   |
| ------------------------ | ---------------------------------------- |
| Any page                 | nothing more: a page view is always sent |
| Category, search results | `view_list(products)`                    |
| Product page             | `view_product(product)`                  |
| Add to cart              | `add_to_cart(product)`                   |
| Remove from cart         | `remove_from_cart(product)`              |
| Order placed             | `purchase(order, products)`, once        |
| Anything else            | `track(event, properties)`, `run(...)`   |

- Every method returns the script, so the calls can be chained. The events are printed in the
  order of the calls. A method that refuses its input raises `Newsman::InvalidArgumentError` and
  leaves the script as it was.
- A product is a Hash (String or Symbol keys) with an `id` and what the event needs: `name`,
  `category`, `price`, `quantity`, and optionally `brand`, `variant`, `list`, `position`. A
  product without an id is refused.
- `purchase` takes the order (`id` and `revenue`, and optionally `affiliation`, `tax`,
  `shipping`) and an Array of its products. Print it once, on the page shown right after the
  purchase.
- A value may be a String, a Symbol, a number, a `BigDecimal` (written as a number), true,
  false, nil, a `Date` or a `Time` (written "YYYY-MM-DD HH:MM:SS"), an Array or a Hash. A Hash
  keeps the order of its keys.
- Names, search terms and product titles can be passed as they are: every value is encoded so
  it cannot close the script element or break out of a string.
- `render_js` gives the JavaScript without the `<script>` element, for a page that prints
  scripts through its own mechanism.
- `without_pageview` leaves out the page view, for a script that only reports an action made
  on a page already tracked.
- `script_host(url)` loads NewsMAN's script from another host (your own proxy of
  `t.newsmanapp.com`), and `config(name, value)` sets one option of the tracker.
- A `TrackingScript` is for one page view: make one per request, not one for the whole
  program.

```ruby
script = Newsman::TrackingScript.new("12345-12345-000000000000000000000000-0123456789abcdef")
script.currency("EUR")
script.purchase(
  { "id" => "1042", "revenue" => "94.97", "shipping" => "15" },
  [
    { "id" => "23", "name" => "Elkton Jacket", "category" => "Jackets", "price" => "24.99", "quantity" => 3 },
    { "id" => "sku-2", "name" => "Wool Socks", "category" => "Socks", "price" => "10", "quantity" => 1 }
  ]
)
```

What was seen of NewsMAN's script in a browser:

- It reports nothing from an address whose host name has no dot, such as
  `http://localhost:3000`. To see the tracking work on your own computer, open the site as
  `http://shop.localhost:3000`: Chrome and Firefox send any name ending in `.localhost` to your
  own computer. Elsewhere the site needs HTTPS, which the cookie of the script asks for.
- It drops a purchase from a visitor it does not know yet. So call `identify` before
  `purchase` whenever the page knows the buyer.

The SDK has no helper for pages that change in the browser without a reload (React, Vue): that
code is JavaScript, and the NewsMAN SDK for Node.js has it.

### Send the order from the server too

`purchase` reports the order from the browser of the visitor, where a blocked script or a failed
request can lose it. `save_order` from the server does not depend on the browser, so send the
order that way too.

Next: [Webhooks](webhooks.md)
