# frozen_string_literal: true

require_relative "test_helper"
require_relative "../lib/newsman/mailer"
require "tmpdir"
require "pathname"

# A transactional email: what is built from it, how it is sent, and a file as an attachment.
class EmailTest < Minitest::Test
  include TestClient

  BASE = {
    "from" => { "email" => "shop@example.org", "name" => "My Shop" },
    "to" => { "email" => "john@example.org", "name" => "John", "params" => { "order" => "1042" } },
    "subject" => "Your order {{order}}",
    "html" => "<p>Thank you for order {{order}}.</p>"
  }.freeze
  NO_ADDRESS = "The email address is not valid."
  # An address object of a mail library (Mail::Address of the mail gem).
  Address = Struct.new(:display_name, :address)

  def email_with(change = {}) = BASE.merge(change)

  def email_without(key) = BASE.except(key)

  def build(email) = Newsman::Email.build(email)

  def refusal(email)
    assert_raises(Newsman::InvalidArgumentError) { build(email) }.message
  end

  def setup
    @client, @api, = new_test_client
  end

  def mailer(**) = Newsman::TransactionalMailer.new(@client, **)

  def sent = JSON.parse(@api.last.body)

  def operation_of(request) = request.url[%r{/v2/([a-z]+/[A-Za-z]+)}, 1].tr("/", ".")

  # -- building an email ---------------------------------------------------------------------

  test "carries none of the extras when there are none" do
    built = build(email_with)

    assert_equal "transactional.messageSend", built.operation
    assert_equal({ "from_name" => "My Shop", "from_email" => "shop@example.org", "subject" => "Your order {{order}}",
                   "html" => "<p>Thank you for order {{order}}.</p>" }, built.message)
    assert_equal [{ "email" => "john@example.org", "name" => "John", "params" => { "order" => "1042" } }],
                 built.recipients
    assert_nil built.params
  end

  test "takes addresses as plain text and several recipients" do
    built = build(email_with("from" => " shop@example.org ",
                             "to" => ["a@example.org", { "email" => "b@example.org", "params" => {} }],
                             "text" => "Thank you", "params" => { "shop" => "My Shop" }))

    assert_equal "", built.message["from_name"]
    assert_equal "shop@example.org", built.message["from_email"]
    assert_equal "Thank you", built.message["text"]
    assert_equal [{ "email" => "a@example.org", "name" => "" }, { "email" => "b@example.org", "name" => "" }],
                 built.recipients
    assert_equal({ "shop" => "My Shop" }, built.params)
  end

  test "takes the keys of the email as Symbols too" do
    built = build(from: { email: "shop@example.org", name: "My Shop" }, to: [{ email: "a@example.org", name: "A" }],
                  subject: "Hi", text: "Thank you", reply_to: { email: "help@example.org" },
                  attachments: [{ name: "a.txt", content: "x", content_type: "text/plain" }])

    assert_equal "My Shop", built.message["from_name"]
    assert_equal [{ "email" => "a@example.org", "name" => "A" }], built.recipients
    assert_equal "help@example.org", built.message["replyto_email"]
    assert_equal [{ "name" => "a.txt", "content_type" => "text/plain", "content" => "eA==" }],
                 built.message["attachments"]
  end

  test "gives attachments images headers and hidden copies the shape the API accepts" do
    built = build(email_with(
                    "template_engine" => "handlebars",
                    "headers" => { "X-Order" => "1042" },
                    "reply_to" => { "email" => "help@example.org", "name" => "Help desk" },
                    "cc" => ["boss@example.org", { "email" => "team@example.org", "name" => "Team" }],
                    "bcc" => ["audit@example.org", "audit@example.org", "boss@example.org"],
                    "attachments" => [
                      { "name" => "a.txt", "content" => "héllo" },
                      { "name" => "b.bin", "content" => [0, 255, 16].pack("C*"),
                        "content_type" => "application/x-thing" },
                      { "name" => "c.bin", "content" => "\x01\x02".b },
                      { "name" => "d.pdf", "base64" => "JVBERi0x\nLjQ=", "content_type" => "application/pdf" }
                    ],
                    "images" => [{ "cid" => "logo", "content" => [137, 80, 78, 71].pack("C*"),
                                   "content_type" => "image/png" }]
                  ))

    assert_equal({
                   "from_name" => "My Shop", "from_email" => "shop@example.org", "subject" => "Your order {{order}}",
                   "html" => "<p>Thank you for order {{order}}.</p>", "template_engine" => "handlebars",
                   "cc" => [{ "email" => "boss@example.org", "name" => "" },
                            { "email" => "team@example.org", "name" => "Team" }],
                   "bcc" => ["audit@example.org", "boss@example.org"],
                   "replyto_email" => "help@example.org", "replyto_name" => "Help desk",
                   "headers" => [{ "name" => "X-Order", "value" => "1042" }],
                   "images" => [{ "name" => "logo", "cid" => "logo", "content_type" => "image/png",
                                  "content" => "iVBORw==" }],
                   "attachments" => [
                     { "name" => "a.txt", "content_type" => "application/octet-stream", "content" => "aMOpbGxv" },
                     { "name" => "b.bin", "content_type" => "application/x-thing", "content" => "AP8Q" },
                     { "name" => "c.bin", "content_type" => "application/octet-stream", "content" => "AQI=" },
                     { "name" => "d.pdf", "content_type" => "application/pdf", "content" => "JVBERi0xLjQ=" }
                   ]
                 }, built.message)
    # The order of the keys is the order they are sent in, the same as the other NewsMAN SDKs.
    assert_equal %w[from_name from_email subject html template_engine cc bcc replyto_email replyto_name headers
                    images attachments], built.message.keys
    assert_equal %w[name cid content_type content], built.message["images"][0].keys
    assert_equal %w[name content_type content], built.message["attachments"][0].keys
  end

  test "encodes a large attachment whole" do
    data = Array.new(200_000) { |index| index % 251 }.pack("C*")
    built = build(email_with("attachments" => [{ "name" => "big.bin", "content" => data }]))

    assert_equal data, built.message["attachments"][0]["content"].unpack1("m0")
  end

  test "uses the template operation for a stored template" do
    built = build("from" => "shop@example.org", "to" => "john@example.org", "subject" => "Hello",
                  "template" => "welcome", "html_template" => "welcome_html", "text_template" => "welcome_text")

    assert_equal "transactional.messageSendTemplate", built.operation
    assert_equal({ "from_name" => "", "from_email" => "shop@example.org", "subject" => "Hello",
                   "template_id" => "welcome", "html_template_id" => "welcome_html",
                   "text_template_id" => "welcome_text" }, built.message)
  end

  {
    "no sender" => [{ "from" => nil }, 'The email has no sender: set "from".'],
    "no subject" => [{ "subject" => "" }, 'The email has no subject: set "subject".'],
    "no recipient" => [{ "to" => [] }, 'The email has no recipient: set "to".'],
    "no body" => [{ "html" => nil }, 'The email has no body: set "html", "text" or "template".'],
    "a stored template and a body" => [{ "template" => "welcome" },
                                       "The email has both a stored template and a body: keep one."],
    "a sender that is not an address" => [{ "from" => "shop" }, NO_ADDRESS],
    "a recipient that is not an address" => [{ "to" => "john@example" }, NO_ADDRESS],
    "two addresses in one" => [{ "to" => "a@example.org, b@example.org" }, NO_ADDRESS],
    "a hidden copy that is not an address" => [{ "bcc" => ["nobody"] }, NO_ADDRESS],
    "a reply address that is not an address" => [{ "reply_to" => "x" }, NO_ADDRESS],
    "a Cc that is not an address" => [{ "cc" => "a@example.org, b@example.org" }, NO_ADDRESS],
    "a line break in a Cc name" => [{ "cc" => [{ "email" => "a@example.org", "name" => "A\nBcc: x@y.ro" }] },
                                    "The Cc name must be a single line."],
    "a line break in the reply-to name" => [{ "reply_to" => { "email" => "a@example.org", "name" => "A\nB" } },
                                            "The reply-to name must be a single line."],
    "a subject with a line break" => [{ "subject" => "Hi\r\nBcc: evil@example.org" },
                                      "The subject must be a single line."],
    "a sender name with a line break" => [{ "from" => { "email" => "a@example.org", "name" => "A\nB" } },
                                          "The sender name must be a single line."],
    "a recipient name with a line break" => [{ "to" => { "email" => "a@example.org", "name" => "A\rB" } },
                                             "The recipient name must be a single line."],
    "a header value with a line break" => [{ "headers" => { "X-A" => "a\nb" } },
                                           "The header value must be a single line."],
    "a header name with a colon" => [{ "headers" => { "X-A: b" => "a" } }, "The header name is not valid."],
    "a file without a name" => [{ "attachments" => [{ "name" => " ", "content" => "x" }] }, "The file needs a name."],
    "a file name with a line break" => [{ "attachments" => [{ "name" => "a\nb", "content" => "x" }] },
                                        "The file name must be a single line."],
    "a file without content" => [{ "attachments" => [{ "name" => "a.txt" }] }, "The file a.txt has no content."],
    "a file with broken base64" => [{ "attachments" => [{ "name" => "a.txt", "base64" => "a b*c" }] },
                                    "The file a.txt is not valid base64."],
    "an image id that could not be referred to" => [
      { "images" => [{ "cid" => "my logo", "content" => "x", "content_type" => "image/png" }] },
      "The content id of an image may hold letters, digits, dots, dashes and underscores only."
    ]
  }.each do |name, (change, message)|
    test "refuses #{name}" do
      assert_equal message, refusal(email_with(change))
    end
  end

  test "refuses an email that is not a Hash" do
    [nil, "hello", []].each { |email| assert_equal "The email must be a Hash.", refusal(email) }
  end

  test "refuses an email with a needed key left out or not given" do
    {
      "from" => 'The email has no sender: set "from".',
      "subject" => 'The email has no subject: set "subject".',
      "to" => 'The email has no recipient: set "to".',
      "html" => 'The email has no body: set "html", "text" or "template".'
    }.each do |key, message|
      assert_equal message, refusal(email_without(key))
      assert_equal message, refusal(email_with(key => Newsman::NOT_GIVEN))
    end
  end

  test "takes a key that is nil or not given as left out" do
    nothing = {
      "text" => nil, "template" => nil, "html_template" => Newsman::NOT_GIVEN, "text_template" => nil,
      "template_engine" => nil, "params" => nil, "headers" => nil, "reply_to" => Newsman::NOT_GIVEN, "bcc" => nil,
      "attachments" => nil, "images" => Newsman::NOT_GIVEN,
      "from" => { "email" => "shop@example.org", "name" => nil },
      "to" => { "email" => "john@example.org", "name" => nil, "params" => nil }
    }

    built = build(email_with(nothing))

    assert_equal "transactional.messageSend", built.operation
    assert_equal({ "from_name" => "", "from_email" => "shop@example.org", "subject" => "Your order {{order}}",
                   "html" => "<p>Thank you for order {{order}}.</p>" }, built.message)
    assert_equal [{ "email" => "john@example.org", "name" => "" }], built.recipients
    assert_nil built.params
  end

  test "takes the address objects of a mail library" do
    built = build(email_with(
                    "from" => Address.new("My Shop", "shop@example.org"),
                    "to" => [Address.new("John", "john@example.org"), Address.new(nil, "ana@example.org")],
                    "reply_to" => Address.new("Help", "help@example.org"),
                    "bcc" => Address.new("Audit", "audit@example.org")
                  ))

    assert_equal "My Shop", built.message["from_name"]
    assert_equal "shop@example.org", built.message["from_email"]
    assert_equal ["audit@example.org"], built.message["bcc"]
    assert_equal "help@example.org", built.message["replyto_email"]
    assert_equal "Help", built.message["replyto_name"]
    refute built.message.key?("headers")
    assert_equal [{ "email" => "john@example.org", "name" => "John" }, { "email" => "ana@example.org", "name" => "" }],
                 built.recipients
  end

  test "takes one hidden copy as plain text" do
    assert_equal ["audit@example.org"], build(email_with("bcc" => " audit@example.org ")).message["bcc"]
    refute build(email_with("bcc" => [])).message.key?("bcc")
  end

  test "takes base64 text with white space and refuses base64 that is not text" do
    built = build(email_with("attachments" => [{ "name" => "a.pdf", "base64" => ["%PDF-1.4"].pack("m") }]))

    assert_equal "JVBERi0xLjQ=", built.message["attachments"][0]["content"]
    assert_equal "The file a.pdf is not valid base64.",
                 refusal(email_with("attachments" => [{ "name" => "a.pdf", "base64" => "\xff\xfe".b }]))
  end

  test "takes an empty file" do
    built = build(email_with("attachments" => [{ "name" => "a.txt", "content" => "".b },
                                               { "name" => "b.txt", "base64" => "" }]))

    assert_equal(["", ""], built.message["attachments"].map { |file| file["content"] })
  end

  test "names an image after its id unless it has a name" do
    image = { "cid" => "logo", "base64" => "iVBORw==", "content_type" => "image/png" }
    built = build(email_with("images" => [image, image.merge("name" => "logo.png")]))

    assert_equal(%w[logo logo.png], built.message["images"].map { |entry| entry["name"] })
    assert_equal [{ "name" => "l", "cid" => "l", "content_type" => "application/octet-stream", "content" => "eA==" }],
                 build(email_with("images" => [{ "cid" => "l", "content" => "x".b }])).message["images"]
  end

  test "writes a header value that is a number as the other SDKs do" do
    built = build(email_with("headers" => { "X-Order" => 1042, "X-Rate" => 1.0, "X-Half" => 0.5, "X-Gift" => true,
                                            X_Sym: "s" }))

    assert_equal [{ "name" => "X-Order", "value" => "1042" }, { "name" => "X-Rate", "value" => "1" },
                  { "name" => "X-Half", "value" => "0.5" }, { "name" => "X-Gift", "value" => "true" },
                  { "name" => "X_Sym", "value" => "s" }], built.message["headers"]
  end

  test "the reply address replaces a Reply-To header given by hand" do
    built = build(email_with("headers" => { "Reply-To" => "old@example.org", "X-A" => "1" },
                             "reply_to" => "new@example.org"))

    assert_equal [{ "name" => "X-A", "value" => "1" }], built.message["headers"]
    assert_equal "new@example.org", built.message["replyto_email"]
  end

  test "sends one Cc entry per address with the last name" do
    built = build(email_with("cc" => [{ "email" => "boss@example.org", "name" => "The Boss" }, "team@example.org",
                                      { "email" => "BOSS@example.org", "name" => "Boss again" }],
                             "reply_to" => "help@example.org"))

    assert_equal [{ "email" => "BOSS@example.org", "name" => "Boss again" },
                  { "email" => "team@example.org", "name" => "" }], built.message["cc"]
    assert_equal "help@example.org", built.message["replyto_email"]
    refute built.message.key?("replyto_name")
  end

  test "takes at most fifty people in Cc" do
    cc = Array.new(Newsman::Email::MAX_CC) { |i| "cc#{i}@example.org" }

    build(email_with("cc" => cc + ["cc0@example.org"]))

    assert_equal "An email may have at most 50 people in Cc.",
                 refusal(email_with("cc" => cc + ["one-more@example.org"]))
  end

  test "to_and_cc makes a real Cc with one recipient only" do
    boss = { "email" => "boss@example.org", "name" => "Boss" }

    assert_equal({ to: ["ana@example.org"], cc: [boss] }, Newsman::Email.to_and_cc(["ana@example.org"], [boss]))
    assert_equal({ to: ["ana@example.org", "dan@example.org", "boss@example.org"] },
                 Newsman::Email.to_and_cc(["ana@example.org", "dan@example.org"], ["boss@example.org"]))
    assert_equal({ to: ["boss@example.org"] }, Newsman::Email.to_and_cc([], ["boss@example.org"]))
    assert_equal({ to: ["ana@example.org"] }, Newsman::Email.to_and_cc(["ana@example.org"]))
  end

  test "trims an address as the other SDKs do" do
    # A file exported from a spreadsheet often starts with the byte order mark.
    built = build(email_with("to" => "﻿ john@example.org \r\n"))

    assert_equal "john@example.org", built.recipients[0]["email"]
  end

  test "refuses an address with white space a control character or a second address" do
    ["john@exam ple.org", "john@example.org\nBcc: evil@example.org", "jo\rhn@example.org", "john\t@example.org",
     "john@example.org\x00", "jo\x07hn@example.org", "john@example.org\x1f", "john@example\x7f.org",
     "john@example.org\u0085", "jo hn@example.org", "John <john@example.org>", '"john"@example.org',
     "john@@example.org", "john@example.org;ana@example.org", "", "   ", "@example.org", "john@.org",
     "john@example.", "jo\xffhn@example.org"].each do |address|
      [{ "from" => address }, { "from" => { "email" => address } }, { "to" => address },
       { "to" => [{ "email" => address }] }, { "bcc" => address }, { "reply_to" => address }].each do |change|
        assert_includes [NO_ADDRESS, 'The email has no sender: set "from".'], refusal(email_with(change)),
                        "#{address.inspect} in #{change.keys.first}"
      end
    end
  end

  test "refuses an address that is not text" do
    [nil, 5, 5.5, true, ["a@example.org"]].each do |address|
      assert_equal NO_ADDRESS, refusal(email_with("to" => [{ "email" => address }]))
      assert_equal NO_ADDRESS, refusal(email_with("reply_to" => address || 5))
      assert_equal NO_ADDRESS, refusal(email_with("to" => [address]))
    end
  end

  test "does not let a line break at the end through" do
    assert_equal "The header name is not valid.", refusal(email_with("headers" => { "X-A\n" => "a" }))
    assert_equal "The header value must be a single line.", refusal(email_with("headers" => { "X-A" => "a\n" }))
    assert_equal "The subject must be a single line.", refusal(email_with("subject" => "Hello\n"))
    assert_equal "The sender name must be a single line.",
                 refusal(email_with("from" => { "email" => "a@example.org", "name" => "A\n" }))
    assert_equal "The recipient name must be a single line.",
                 refusal(email_with("to" => { "email" => "a@example.org", "name" => "A\n" }))
    assert refusal(email_with("images" => [{ "cid" => "logo\n", "content" => "x".b }]))
      .start_with?("The content id of an image")
    assert_equal "The file name must be a single line.",
                 refusal(email_with("attachments" => [{ "name" => "a.txt\n", "content" => "x".b }]))
    assert_equal "The content type must be a single line.",
                 refusal(email_with("attachments" => [{ "name" => "a", "content" => "x".b,
                                                        "content_type" => "text/x\n" }]))
    assert_equal "The file a is not valid base64.",
                 refusal(email_with("attachments" => [{ "name" => "a", "base64" => "AAAA=\n=\n=" }]))
  end

  test "refuses a line break or a null character anywhere in a line" do
    ["\r", "\n", "\0"].each do |character|
      value = "a#{character}b"

      assert_equal "The subject must be a single line.", refusal(email_with("subject" => value))
      assert_equal "The header value must be a single line.", refusal(email_with("headers" => { "X-A" => value }))
      assert_equal "The header name is not valid.", refusal(email_with("headers" => { "X#{character}A" => "a" }))
    end
  end

  test "refuses a header name that is not a token" do
    ["", "X A", "X-Ä", "X\tA", "X:A", "(X)", 5].each do |name|
      assert_equal "The header name is not valid.", refusal(email_with("headers" => { name => "a" }))
    end
  end

  test "refuses a value of the wrong kind" do
    {
      { "headers" => [%w[X-A 1]] } => "The headers must be a Hash of header name => value.",
      { "headers" => { "X-A" => nil } } => "The header value must be a single line.",
      { "headers" => { "X-A" => ["a"] } } => "The header value must be a single line.",
      { "params" => ["a"] } => "The params of the email must be a Hash of name => value.",
      { "to" => { "email" => "a@example.org", "params" => "a" } } =>
        "The params of a recipient must be a Hash of name => value.",
      { "attachments" => { "name" => "a.txt", "content" => "x" } } => '"attachments" must be an Array.',
      { "attachments" => ["a.txt"] } => "An attachment must be a Hash.",
      { "images" => "logo.png" } => '"images" must be an Array.',
      { "images" => ["x"] } => "An image must be a Hash.",
      { "images" => [{ "cid" => 5, "content" => "x" }] } => "The content id of an image may hold",
      { "attachments" => [{ "name" => 5, "content" => "x" }] } => "The file needs a name.",
      { "attachments" => [{ "name" => "a.txt", "content" => 5 }] } => "The content of the file a.txt must be a String.",
      { "attachments" => [{ "name" => "a.txt", "content" => "\xff" }] } =>
        "The content of the file a.txt is not valid Unicode text.",
      { "attachments" => [{ "name" => "a.txt", "content" => "x", "content_type" => 5 }] } =>
        "The content type must be a single line.",
      { "from" => { "email" => "a@example.org", "name" => 5 } } => "The sender name must be a single line.",
      { "subject" => 5 } => "The subject must be a single line.",
      { "from" => 5 } => 'The email has no sender: set "from".',
      { "from" => { "name" => "Shop" } } => 'The email has no sender: set "from".',
      { "from" => { "email" => "" } } => 'The email has no sender: set "from".'
    }.each do |change, message|
      assert refusal(email_with(change)).start_with?(message), "#{change.inspect}: #{refusal(email_with(change))}"
    end
  end

  test "does not change the email given" do
    given = email_with("headers" => { "X-Order" => "1042" }, "reply_to" => "help@example.org",
                       "bcc" => ["audit@example.org"], "attachments" => [{ "name" => "a.txt", "content" => "x".b }],
                       "images" => [{ "cid" => "logo", "content" => "x".b, "content_type" => "image/png" }])
    before = Marshal.load(Marshal.dump(given))

    build(given)

    assert_equal before, given
  end

  # -- sending a transactional email ---------------------------------------------------------

  test "posts the message with the list id and gives one result per recipient" do
    send_id = "d28a6e4a-f0e7-11f1-b74a-f779be742060"
    answer = [{ "email" => "john@example.org", "status" => "queued", "send_id" => send_id },
              { "email" => "bad@example.org", "status" => "rejected", "reason" => "blacklisted" }]
    @api.reply(answer)

    results = mailer(list_id: 12_345).send_email(email_with("to" => [BASE["to"], "bad@example.org"]))

    assert_equal "transactional.messageSend", operation_of(@api.last)
    assert_equal "POST", @api.last.http_method
    assert_equal({ "list_id" => 12_345, "message" => build(email_with).message,
                   "recipients" => [BASE["to"], { "email" => "bad@example.org", "name" => "" }],
                   "params" => nil }, sent)
    assert_equal %w[list_id message recipients params], sent.keys
    assert_equal answer, results
  end

  test "takes the email as keywords" do
    @api.reply([])

    mailer(list_id: 12_345).send_email(from: "shop@example.org", to: "john@example.org", subject: "Hi", text: "Hi")

    assert_equal "shop@example.org", sent["message"]["from_email"]
  end

  test "sends the account id when the mailer has one and uses the template operation" do
    @api.reply([])

    mailer(list_id: "12345", account_id: "acc1").send_email("from" => "shop@example.org", "to" => "john@example.org",
                                                            "subject" => "Hello", "template" => "welcome")

    assert_equal "transactional.messageSendTemplate", operation_of(@api.last)
    assert_equal "12345", sent["list_id"]
    assert_equal "acc1", sent["account_id"]
    assert_nil sent["params"]
    assert_equal %w[list_id message recipients params account_id], sent.keys
  end

  test "sends the same body as the other SDKs for the same email" do
    # The body below is what the Node.js SDK sends for this email, byte for byte.
    @api.reply([])

    mailer(list_id: "1000", account_id: "acc1").send_email(
      "from" => " shop@example.org ",
      "to" => ["a@example.org", { "email" => "  c@example.org\n", "name" => "Țărână 日本", "params" => { "n" => 1 } }],
      "subject" => "Șubiect cu \"ghilimele\" / tab\taici <b>",
      "html" => "<p>é</p>",
      "text" => "Thank you\r\nline two",
      "template_engine" => "handlebars",
      "params" => { "shop" => "My Shop" },
      "headers" => { "X-Order" => "1042", "X-Num" => 7 },
      "reply_to" => { "email" => " help@example.org ", "name" => "Help" },
      "cc" => ["boss@example.org"],
      "bcc" => ["audit@example.org", "audit@example.org"],
      "attachments" => [{ "name" => "a.txt", "content" => "héllo" }],
      "images" => [{ "cid" => "logo", "content" => "\x89PNG".b, "content_type" => "image/png" }]
    )

    assert_equal '{"list_id":"1000","message":{"from_name":"","from_email":"shop@example.org",' \
                 '"subject":"Șubiect cu \\"ghilimele\\" / tab\\taici <b>","html":"<p>é</p>",' \
                 '"text":"Thank you\\r\\nline two","template_engine":"handlebars",' \
                 '"cc":[{"email":"boss@example.org","name":""}],"bcc":["audit@example.org"],' \
                 '"replyto_email":"help@example.org","replyto_name":"Help",' \
                 '"headers":[{"name":"X-Order","value":"1042"},{"name":"X-Num","value":"7"}],' \
                 '"images":[{"name":"logo","cid":"logo","content_type":"image/png","content":"iVBORw=="}],' \
                 '"attachments":[{"name":"a.txt","content_type":"application/octet-stream",' \
                 '"content":"aMOpbGxv"}]},"recipients":[{"email":"a@example.org","name":""},' \
                 '{"email":"c@example.org","name":"Țărână 日本","params":{"n":1}}],' \
                 '"params":{"shop":"My Shop"},"account_id":"acc1"}', @api.last.body
  end

  test "refuses an incomplete email and sends nothing" do
    assert_raises(Newsman::InvalidArgumentError) { mailer(list_id: 12_345).send_email(email_with("subject" => "")) }
    assert_equal 0, @api.count
  end

  test "needs a list" do
    ["", nil, Newsman::NOT_GIVEN, true, 1.5].each do |missing|
      error = assert_raises(Newsman::InvalidArgumentError) { mailer(list_id: missing) }

      assert_equal "The mailer needs the list that owns the SMTP account: list_id.", error.message
    end
    assert_equal 0, mailer(list_id: 0).list_id
  end

  test "needs a client" do
    error = assert_raises(Newsman::InvalidArgumentError) do
      Newsman::TransactionalMailer.new(TEST_TOKEN, list_id: 1)
    end

    assert_equal "TransactionalMailer needs a Newsman::Client.", error.message
  end

  test "says what it sends through and never shows the key" do
    with_account = mailer(list_id: 12_345, account_id: "acc1")
    plain = mailer(list_id: "7", account_id: Newsman::NOT_GIVEN)

    assert_equal [12_345, "acc1"], [with_account.list_id, with_account.account_id]
    assert_equal ["7", nil], [plain.list_id, plain.account_id]
    assert_equal '#<Newsman::TransactionalMailer list_id=12345 account_id="acc1">', with_account.inspect
    refute_includes with_account.inspect, TEST_TOKEN.split("-").last
    assert_predicate with_account, :frozen?
  end

  test "gives no result for an answer that is not a list of results" do
    @api.reply({ "status" => "queued" }).reply([{ "email" => "a@example.org", "status" => "queued" }, "queued", nil, 5])
    sender = mailer(list_id: 12_345)

    assert_empty sender.send_email(email_with)
    assert_equal [{ "email" => "a@example.org", "status" => "queued" }], sender.send_email(email_with)
  end

  test "hands over the error of the API and does not send again" do
    @api.reply_error(17_003, "Could not find the SMTP account")

    error = assert_raises(Newsman::APIError) { mailer(list_id: 12_345).send_email(email_with) }

    assert_equal [17_003, "transactional.messageSend"], [error.code, error.operation]
    assert_equal 1, @api.count
  end

  test "sends a MIME message to plain addresses" do
    @api.reply([{ "email" => "john@example.org", "status" => "queued", "send_id" => "x" }])

    results = mailer(list_id: 12_345, account_id: "acc1").send_raw(
      "From: a@example.org\r\n\r\nHello",
      [" john@example.org ", { "email" => "ana@example.org" }, { email: "dan@example.org" },
       Address.new("Bob", "bob@example.org")]
    )

    assert_equal "transactional.messageSendRaw", operation_of(@api.last)
    assert_equal({ "list_id" => 12_345, "mime_message" => "From: a@example.org\r\n\r\nHello",
                   "recipients" => ["john@example.org", "ana@example.org", "dan@example.org", "bob@example.org"],
                   "account_id" => "acc1" }, sent)
    assert_equal %w[list_id mime_message recipients account_id], sent.keys
    assert_equal 1, results.length
  end

  test "sends a MIME message to one address given alone" do
    @api.reply([])

    mailer(list_id: 12_345).send_raw("From: a@example.org\r\n\r\nHello", "john@example.org")

    assert_equal ["john@example.org"], sent["recipients"]
  end

  test "refuses a MIME message without a usable recipient before any call" do
    sender = mailer(list_id: 12_345)

    none = assert_raises(Newsman::InvalidArgumentError) { sender.send_raw("x", []) }
    blank = assert_raises(Newsman::InvalidArgumentError) { sender.send_raw("x", ["a@example.org", { "email" => " " }]) }
    assert_raises(Newsman::InvalidArgumentError) { sender.send_raw("x", ["a@example.org", 5]) }
    assert_raises(Newsman::InvalidArgumentError) { sender.send_raw("x", nil) }

    assert_equal "The message has no recipient.", none.message
    assert_equal "A recipient of the message has no email address.", blank.message
    assert_equal 0, @api.count
  end

  test "refuses a MIME message that is not text" do
    error = assert_raises(Newsman::InvalidArgumentError) { mailer(list_id: 12_345).send_raw(5, ["a@example.org"]) }

    assert_includes error.message, "send_message"
    assert_equal 0, @api.count
  end

  # -- sending a message made with a mail library --------------------------------------------

  # Stands in for a Mail::Message of the mail gem: its MIME text and its recipients.
  class FakeMail
    attr_reader :destinations

    def initialize(encoded, destinations = [])
      @encoded = encoded
      @destinations = destinations
    end

    def encoded
      raise @encoded if @encoded.is_a?(Exception)

      @encoded
    end
  end

  MIME = "From: shop@example.org\r\n" \
         "To: John <john@example.org>,\r\n ana@example.org\r\n" \
         "Bcc: Hidden <audit@example.org>,\r\n\tboss@example.org\r\n" \
         "Subject: Hello\r\n" \
         "resent-bcc: old@example.org\r\n" \
         "Content-Type: text/plain; charset=UTF-8\r\n" \
         "\r\n" \
         "Bcc: in the body stays\r\n"

  test "sends a message of a mail library as MIME text to its recipients each once" do
    @api.reply([{ "email" => "john@example.org", "status" => "queued", "send_id" => "x" }])
    message = FakeMail.new(MIME, ["john@example.org", "ana@example.org", nil, "john@example.org", "audit@example.org"])

    results = mailer(list_id: 12_345, account_id: "acc1").send_message(message)

    assert_equal "transactional.messageSendRaw", operation_of(@api.last)
    assert_equal %w[list_id mime_message recipients account_id], sent.keys
    # Plain addresses: with the {"email", "name"} form NewsMAN delivers nothing.
    assert_equal ["john@example.org", "ana@example.org", "audit@example.org"], sent["recipients"]
    assert_equal "From: shop@example.org\r\nTo: John <john@example.org>,\r\n ana@example.org\r\nSubject: Hello\r\n" \
                 "Content-Type: text/plain; charset=UTF-8\r\n\r\nBcc: in the body stays\r\n", sent["mime_message"]
    assert_equal [{ "email" => "john@example.org", "status" => "queued", "send_id" => "x" }], results
    assert_equal MIME, message.encoded
  end

  test "sends to the recipients given in place of those of the message" do
    @api.reply([])

    mailer(list_id: 12_345).send_message(FakeMail.new(MIME, ["john@example.org"]),
                                         recipients: [" only@example.org ", { "email" => "other@example.org" }])

    assert_equal ["only@example.org", "other@example.org"], sent["recipients"]
    refute_includes sent["mime_message"], "audit@example.org"
  end

  test "refuses a message of a mail library without any recipient" do
    sender = mailer(list_id: 12_345)

    error = assert_raises(Newsman::InvalidArgumentError) { sender.send_message(FakeMail.new(MIME, [])) }
    empty = assert_raises(Newsman::InvalidArgumentError) { sender.send_message(FakeMail.new(MIME), recipients: []) }

    assert_equal "The message has no recipient: set its To, Cc or Bcc header, or pass recipients.", error.message
    assert_equal "The message has no recipient.", empty.message
    assert_equal 0, @api.count
  end

  test "refuses a message that cannot be written as MIME text" do
    sender = mailer(list_id: 12_345)

    error = assert_raises(Newsman::InvalidArgumentError) do
      sender.send_message(FakeMail.new(RuntimeError.new("broken header")), recipients: "a@example.org")
    end
    binary = assert_raises(Newsman::InvalidArgumentError) do
      sender.send_message(FakeMail.new("To: a@example.org\r\n\r\n\xff".b), recipients: "a@example.org")
    end

    assert_equal "The message cannot be written as MIME text: broken header.", error.message
    assert binary.message.start_with?("The message cannot be written as MIME text: ")
    assert_equal 0, @api.count
  end

  test "refuses what is not a message of a mail library" do
    sender = mailer(list_id: 12_345)

    error = assert_raises(Newsman::InvalidArgumentError) { sender.send_message(email_with) }
    assert_raises(Newsman::InvalidArgumentError) { sender.send_message("From: a@example.org\r\n\r\nHello") }

    assert_includes error.message, "use send_email"
    assert_equal 0, @api.count
  end

  # -- an attachment from a file -------------------------------------------------------------

  test "reads the file and names it after the file" do
    Dir.mktmpdir do |dir|
      path = File.join(dir, "invoice.pdf")
      File.binwrite(path, "%PDF-1.4")

      attachment = Newsman::Email.attachment_from_file(path, content_type: "application/pdf")
      built = build(email_with("attachments" => [attachment]))

      assert_equal [{ "name" => "invoice.pdf", "content_type" => "application/pdf", "content" => "JVBERi0xLjQ=" }],
                   built.message["attachments"]
      assert_equal "Factura.pdf", Newsman::Email.attachment_from_file(Pathname(path), name: "Factura.pdf")[:name]
      assert_equal({ name: "invoice.pdf", content: "%PDF-1.4", content_type: "application/octet-stream" },
                   Newsman::Email.attachment_from_file(path))
      assert_equal Encoding::BINARY, Newsman::Email.attachment_from_file(path)[:content].encoding
    end
  end

  test "refuses a file that cannot be read" do
    error = assert_raises(Newsman::InvalidArgumentError) { Newsman::Email.attachment_from_file("/nonexistent/x.pdf") }

    assert_equal "The file /nonexistent/x.pdf cannot be read.", error.message
    Dir.mktmpdir do |dir|
      assert_raises(Newsman::InvalidArgumentError) { Newsman::Email.attachment_from_file(dir) }
    end
    assert_raises(Newsman::InvalidArgumentError) { Newsman::Email.attachment_from_file("a\0b") }
    [nil, 0].each do |no_path|
      error = assert_raises(Newsman::InvalidArgumentError) { Newsman::Email.attachment_from_file(no_path) }

      assert_includes error.message, "must be a String or a Pathname"
    end
  end
end
