# frozen_string_literal: true

require_relative "test_helper"
require_relative "../lib/newsman/mailer"

# The status of a send: what the history of the recipient says became of a message.
class SendStatusTest < Minitest::Test
  include TestClient

  SEND_ID = "d28a6e4a-f0e7-11f1-b74a-f779be742060"
  OTHER_ID = "ffffffff-f0e7-11f1-b74a-f779be742060"
  SENT_AT = 1_796_501_388
  EMAIL = "john@x.ro"

  # One entry of the history, the way NewsMAN gives it.
  def entry(action, timestamp, send_id, meta = {})
    data = { "meta" => meta.merge("subject" => "Your order"), "email" => EMAIL }
    data["send_id"] = send_id unless send_id.nil?
    { "action" => action, "timestamp" => timestamp, "data" => data }
  end

  def setup
    @client, @api, = new_test_client
  end

  def mailer(**) = Newsman::TransactionalMailer.new(@client, **)

  def status_from(*pages, send_id: SEND_ID)
    pages.each { |page| @api.reply(page) }
    mailer(list_id: 9, account_id: "acc1").status(send_id, EMAIL)
  end

  def time_of(send_id) = Newsman::SendStatus.time_of_send_id(send_id)

  test "reads the time a send id carries" do
    assert_equal SENT_AT, time_of(SEND_ID)
    assert_equal SENT_AT, time_of(SEND_ID.upcase)
    assert_nil time_of("d28a6e4a-f0e7-41f1-b74a-f779be742060")
    assert_nil time_of("abc")
  end

  test "reads no time from a send id with something after it" do
    assert_nil time_of("#{SEND_ID}\n")
    assert_nil time_of(" #{SEND_ID}")
    assert_nil time_of("")
  end

  test "reads a time before 1970 as the other SDKs do" do
    # A tenth of a microsecond, then a second and a half, before 1970: cut towards zero, not
    # rounded down.
    assert_equal 0, time_of("13813fff-1dd2-11b2-8000-000000000000")
    assert_equal(-1, time_of("129c5e40-1dd2-11b2-8000-000000000000"))
    assert_equal(-12_219_292_800, time_of("00000000-0000-1000-8000-000000000000"))
  end

  test "is viewed for a message that was sent and opened" do
    status = status_from([entry("view", SENT_AT + 23, SEND_ID, { "ip" => "203.0.113.7", "useragent" => "Mozilla/5.0" }),
                          entry("send", SENT_AT + 1, SEND_ID)])

    assert_equal Newsman::SendState::VIEWED, status.state
    assert_predicate status, :sent?
    assert_predicate status, :viewed?
    refute_predicate status, :failed?
    refute_predicate status, :pending?
    assert_equal "", status.reason
    assert_equal(%w[view send], status.events.map { |event| event["action"] })
    assert_equal SEND_ID, status.send_id
    assert_equal EMAIL, status.email
    written = JSON.parse(JSON.generate(status.to_h))

    assert_equal [SEND_ID, EMAIL, "viewed", ""], written.values_at("send_id", "email", "state", "reason")
    assert_equal(%w[view send], written["events"].map { |event| event["action"] })
    assert_equal written, JSON.parse(status.to_json)
    assert_equal "#<Newsman::SendStatus send_id=\"#{SEND_ID}\" email=\"john@x.ro\" state=\"viewed\" events=2>",
                 status.inspect
  end

  test "is sent for a message that was only sent and clicked is further than viewed" do
    # The fake API repeats its last answer: both pages are queued first.
    @api.reply([entry("send", SENT_AT + 1, SEND_ID)])
    clicked_page = [entry("click", SENT_AT + 40, SEND_ID), entry("view", SENT_AT + 23, SEND_ID),
                    entry("send", SENT_AT + 1, SEND_ID)]
    sent = status_from(clicked_page)
    clicked = mailer(list_id: 9).status(SEND_ID, EMAIL)

    assert_equal "sent", sent.state
    refute_predicate sent, :viewed?
    assert_equal "clicked", clicked.state
  end

  test "asks the history of the recipient from the SMTP account of the mailer" do
    status_from([])

    assert_equal 1, @api.count
    assert_equal "GET", @api.last.http_method
    # The parameters in the order of the API reference.
    assert_equal "https://api.newsman.app/v2/transactional/emailHistory" \
                 "?list_id=9&email=john%40x.ro&count=100&account_id=acc1", @api.last.url
  end

  test "counts only the entries of this send" do
    status = status_from([entry("bounce", SENT_AT + 9, OTHER_ID, { "bounce_error_message" => "smtp; 550 no user" }),
                          entry("send", SENT_AT + 1, SEND_ID), entry("send", SENT_AT, OTHER_ID)])

    assert_equal "sent", status.state
    assert_equal 1, status.events.length
  end

  test "is pending when the history has nothing" do
    status = status_from([])

    assert_equal "pending", status.state
    assert_predicate status, :pending?
    refute_predicate status, :sent?
    assert_empty status.events
  end

  test "is bounced with the answer of the mail server for a message given back" do
    status = status_from([entry("bounce", SENT_AT + 6, SEND_ID,
                                { "is_no_user_found" => true,
                                  "bounce_error_message" => "smtp; 550 5.1.1 Recipient address rejected",
                                  "bounce_smtp_status" => "5.1.1" }),
                          entry("send", SENT_AT + 1, SEND_ID)])

    assert_equal "bounced", status.state
    assert_predicate status, :bounced?
    assert_predicate status, :failed?
    assert_predicate status, :sent?
    assert_equal "smtp; 550 5.1.1 Recipient address rejected", status.reason
  end

  test "takes a reject close to the send as this send's although it carries no send id" do
    [-2, 1, 30].each do |seconds|
      setup
      status = status_from([entry("reject", SENT_AT + seconds, nil,
                                  { "reason" => "notallowed_from_domain example.org" })])

      assert_equal "rejected", status.state, seconds
      assert_predicate status, :rejected?
      assert_predicate status, :failed?
      refute_predicate status, :sent?
      assert_equal "notallowed_from_domain example.org", status.reason
    end
  end

  test "does not take a reject far from the send as this send's" do
    [-3, 31, 3600].each do |seconds|
      setup
      status = status_from([entry("reject", SENT_AT + seconds, nil,
                                  { "reason" => "notallowed_from_domain example.org" })])

      assert_equal "pending", status.state, seconds
    end
  end

  test "does not count a reject of the same moment when the message has its own entries" do
    status = status_from([entry("reject", SENT_AT + 2, nil, { "reason" => "notallowed_from_domain example.org" }),
                          entry("send", SENT_AT + 1, SEND_ID)])

    assert_equal "sent", status.state
    assert_equal 1, status.events.length
  end

  test "stops reading at the entries older than the send" do
    page = Array.new(100) { |n| entry("send", SENT_AT - 100 - n, OTHER_ID) }
    page[0] = entry("send", SENT_AT + 1, SEND_ID)

    status = status_from(page)

    assert_equal "sent", status.state
    assert_equal 1, @api.count
  end

  test "matches a send id without a time by its id only and stops after a thousand entries" do
    # Never to a reject: without the time of the send, none can be said to be this send's.
    pages = Array.new(12) { |page| Array.new(100) { |n| entry("reject", SENT_AT - (page * 100) - n, nil) } }

    status = status_from(*pages, send_id: "not-a-time-based-id")

    assert_equal "pending", status.state
    assert_equal 10, @api.count
  end

  test "takes the id and the address of a send result" do
    @api.reply([entry("send", SENT_AT + 1, SEND_ID)])

    status = mailer(list_id: 9).status_of({ "email" => EMAIL, "status" => "queued", "send_id" => SEND_ID })
    by_symbol = mailer(list_id: 9).status_of({ email: EMAIL, status: "queued", send_id: SEND_ID })

    assert_equal "sent", status.state
    assert_equal "sent", by_symbol.state
    refute_includes @api.last.url, "account_id"
  end

  test "has no status to ask for when the recipient was refused" do
    refused = assert_raises(Newsman::InvalidArgumentError) do
      mailer(list_id: 9).status_of({ "email" => EMAIL, "status" => "rejected", "reason" => "x" })
    end
    blank = assert_raises(Newsman::InvalidArgumentError) { mailer(list_id: 9).status(SEND_ID, " ") }

    assert_equal "The status needs the send id NewsMAN answered the send with.", refused.message
    assert_equal "The status needs the email address of the recipient.", blank.message
    assert_equal 0, @api.count
  end

  test "the reason is the one of the bounce not of an earlier event of the same message" do
    @api.reply([
                 { "action" => "bounce", "timestamp" => SENT_AT + 5,
                   "data" => { "send_id" => SEND_ID, "meta" => { "bounce_error_message" => "mailbox full" } } },
                 { "action" => "send", "timestamp" => SENT_AT + 1,
                   "data" => { "send_id" => SEND_ID, "meta" => { "reason" => "not a failure" } } }
               ])

    status = mailer(list_id: 9, account_id: "acc1").status(SEND_ID, "john@example.org")

    assert_predicate status, :bounced?
    assert_equal "mailbox full", status.reason
  end

  test "has no status to ask for when the result is not a result" do
    [nil, "queued", 5, [], {}, { "send_id" => nil, "email" => EMAIL }].each do |result|
      assert_raises(Newsman::InvalidArgumentError) { mailer(list_id: 9).status_of(result) }
    end
    assert_equal 0, @api.count
  end

  test "refuses a send id or an address that is not text" do
    assert_raises(Newsman::InvalidArgumentError) { mailer(list_id: 9).status(5, EMAIL) }
    assert_raises(Newsman::InvalidArgumentError) { mailer(list_id: 9).status("", EMAIL) }
    assert_raises(Newsman::InvalidArgumentError) { mailer(list_id: 9).status(SEND_ID, nil) }
    assert_equal 0, @api.count
  end

  test "trims the send id and the address and matches the id in any case" do
    @api.reply([entry("send", SENT_AT + 1, SEND_ID)])

    status = mailer(list_id: 9).status(" #{SEND_ID.upcase}\n", "\t#{EMAIL} ")

    assert_equal SEND_ID.upcase, status.send_id
    assert_equal EMAIL, status.email
    assert_equal "sent", status.state
    assert_includes @api.last.url, "email=john%40x.ro&"
  end

  test "reads on through the pages while the entries are not older than the send" do
    newer = Array.new(100) { |n| entry("send", SENT_AT + 500 - n, OTHER_ID) }
    older = [entry("view", SENT_AT + 20, SEND_ID), entry("send", SENT_AT + 1, SEND_ID)]

    status = status_from(newer, older)

    assert_equal "viewed", status.state
    assert_equal 2, @api.count
    assert_includes @api.last.url, "before_timestamp="
  end

  test "reads a timestamp given as text" do
    status = status_from([
                           # A time that is no number is neither old nor close to the send.
                           entry("reject", "soon", nil, { "reason" => "not this one" }),
                           entry("view", (SENT_AT + 23).to_s, SEND_ID),
                           entry("send", " #{SENT_AT + 1}.0 ", SEND_ID),
                           entry("click", (SENT_AT - 50).to_s, SEND_ID)
                         ])

    assert_equal "viewed", status.state
    assert_equal(%w[view send], status.events.map { |event| event["action"] })
  end

  test "stops reading at what carries no time as at an old entry" do
    ["noise", nil, 5, { "action" => "view" }, { "timestamp" => nil }, { "timestamp" => " " }].each do |noise|
      setup
      status = status_from([entry("send", SENT_AT + 1, SEND_ID), noise, entry("view", SENT_AT + 23, SEND_ID)])

      assert_equal "sent", status.state, noise.inspect
    end
  end

  test "reads past what carries no time for a send id without a time" do
    send_id = "not-a-time-based-id"
    status = status_from(["noise", { "action" => "view", "data" => "noise" },
                          { "action" => "view", "data" => { "send_id" => 5 } },
                          { "action" => "send", "timestamp" => SENT_AT, "data" => { "send_id" => send_id.upcase } }],
                         send_id: send_id)

    assert_equal "sent", status.state
    assert_equal 1, status.events.length
  end

  test "hands over the error of the API while the history is read" do
    @api.reply(Array.new(100) { |n| entry("send", SENT_AT + 500 - n, OTHER_ID) })
    @api.reply_error(17_003, "Could not find the SMTP account")

    error = assert_raises(Newsman::APIError) { mailer(list_id: 9).status(SEND_ID, EMAIL) }

    assert_equal [17_003, "transactional.emailHistory"], [error.code, error.operation]
    assert_equal 2, @api.count
  end

  test "a status made by hand reads its events" do
    status = Newsman::SendStatus.new(SEND_ID, EMAIL, [
                                       { "action" => "reject", "timestamp" => SENT_AT,
                                         "data" => { "meta" => { "reason" => 550 } } },
                                       { "action" => "bounce", "timestamp" => SENT_AT,
                                         "data" => { "meta" => { "reason" => "later" } } }
                                     ])
    odd = ["noise", { "action" => "bounce" }, { "action" => "bounce", "data" => { "meta" => nil } }]

    assert_equal Newsman::SendState::REJECTED, status.state
    assert_equal "550", status.reason
    assert status.has?("reject")
    refute status.has?("view")
    assert_predicate status.events, :frozen?
    assert_predicate status, :frozen?
    assert_equal "bounced", Newsman::SendStatus.new(SEND_ID, EMAIL, odd).state
    assert_equal "", Newsman::SendStatus.new(SEND_ID, EMAIL, odd).reason
    assert_equal({ "send_id" => SEND_ID, "email" => EMAIL, "state" => "pending", "reason" => "", "events" => [] },
                 Newsman::SendStatus.new(SEND_ID, EMAIL, []).to_h)
  end

  test "the states are the words the other SDKs use" do
    assert_equal %w[pending sent viewed clicked bounced rejected],
                 [Newsman::SendState::PENDING, Newsman::SendState::SENT, Newsman::SendState::VIEWED,
                  Newsman::SendState::CLICKED, Newsman::SendState::BOUNCED, Newsman::SendState::REJECTED]
    assert_equal %w[send view click bounce reject],
                 [Newsman::TransactionalAction::SEND, Newsman::TransactionalAction::VIEW,
                  Newsman::TransactionalAction::CLICK, Newsman::TransactionalAction::BOUNCE,
                  Newsman::TransactionalAction::REJECT]
  end
end
