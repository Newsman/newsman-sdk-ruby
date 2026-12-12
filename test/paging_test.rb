# frozen_string_literal: true

require_relative "core_support"

# Walking the pages of a paged operation: by page number, by offset and by "before this time".
class PagingTest < Minitest::Test
  include CoreClient
  include TestClient

  # Stands in for a NewsMAN history operation that pages with "before_timestamp".
  #
  # It holds entries, newest first, and answers a request with the first "count" entries before
  # the cursor. inclusive: "before" also returns the entries at the cursor itself;
  # ignores_the_cursor: a broken server, always the newest entries.
  class HistoryServer
    attr_reader :queries

    def initialize(inclusive: false, ignores_the_cursor: false)
      @queries = []
      @entries = []
      @inclusive = inclusive
      @ignores_the_cursor = ignores_the_cursor
    end

    # shown: the timestamp the entry carries in the answer; stored: the moment the server compares
    # with, when it has more digits.
    def add(name, shown, stored = nil)
      @entries << [stored || shown.to_f, { "email" => name, "timestamp" => shown }]
      @entries = @entries.each_with_index.sort_by { |(moment, _), i| [-moment, i] }.map(&:first)
    end

    def call(request)
      query = request.params
      @queries << query
      count = Integer(query.fetch("count", "100"))
      before = Float(query.fetch("before_timestamp", "0"))
      page = []
      @entries.each do |moment, entry|
        newer = @inclusive ? moment > before : moment >= before
        next if newer && before.positive? && !@ignores_the_cursor

        page << entry
        break if page.length >= count
      end
      page
    end
  end

  # Stands in for list.subscribersHistory as the real API answers.
  #
  # - a page holds one entry less than the count asked for;
  # - a whole number other than 0 as cursor is answered with nothing;
  # - the decimals of the cursor are read as a number of 1/10000 s ("5.777" is taken as 5.0777);
  # - the cut is 1/10000 s earlier than the cursor, on a time with more digits than the entry shows.
  class ListHistoryServer
    attr_reader :queries

    def initialize
      @queries = []
      @entries = []
    end

    # stored: the moment the server keeps, in microseconds; the entry shows four decimals.
    def add(name, stored)
      shown = PagingTest.round_half_up(stored * 1e4) / 1e4
      @entries << [stored, { "email" => name, "timestamp" => shown }]
      @entries = @entries.each_with_index.sort_by { |(moment, _), i| [-moment, i] }.map(&:first)
    end

    def emails = @entries.map { |_, entry| entry["email"] }

    def call(request)
      query = request.params
      @queries << query
      count = Integer(query["count"])
      number = Float(query.fetch("before_timestamp", "0"))
      # The text of the number without what a float adds to a whole one: "5.0" is "5".
      text = number == number.truncate ? number.to_i.to_s : number.to_s
      seconds, decimals = text.split(".", 2)
      rows = @entries
      if text != "0"
        cut = decimals.nil? ? -Float::INFINITY : Float(seconds) + (Float(decimals) / 1e4) - 0.0001
        rows = rows.select { |moment, _| moment < cut }
      end
      rows.first(count - 1).map(&:last)
    end
  end

  def self.round_half_up(value) = (value + 0.5).floor

  def emails(items) = items.map { |item| item["email"] }

  # The given parameters of every request, as the server would read them.
  def sent(api, *names) = api.requests.map { |request| names.map { |name| request.params[name] } }

  def walk(client, *, **) = client.paginate(*, **).to_a

  # -- paging by page number and by offset ----------------------------------------------------

  test "reads every page and sends the start and the size" do
    client, api, = core_client
    api.reply([{ "r" => 1 }, { "r" => 2 }]).reply([{ "r" => 3 }, { "r" => 4 }]).reply([{ "r" => 5 }])

    got = walk(client, "subscriber.search", { "list_id" => 1, "keywords" => "", "status" => "subscribed" },
               page_size: 2)

    assert_equal (1..5).map { |r| { "r" => r } }, got
    assert_equal [%w[0 2], %w[1 2], %w[2 2]], sent(api, "start", "limit")
    assert_equal [["1", "", "subscribed"]] * 3, sent(api, "list_id", "keywords", "status")
  end

  test "takes the parameters by name" do
    client, api, = core_client
    api.reply([{ "r" => 1 }])

    assert_equal [{ "r" => 1 }],
                 walk(client, "subscriber.search", list_id: 1, keywords: "", status: "subscribed", page_size: 2)
    assert_equal "https://api.newsman.app/v2/subscriber/search?list_id=1&keywords=&status=subscribed&since=null&start=0&limit=2",
                 api.requests[0].url
  end

  test "leaves the hash of the caller as it was" do
    client, api, = core_client
    api.reply([{ "r" => 1 }, { "r" => 2 }]).reply([])
    given = { "list_id" => 1 }

    walk(client, "subscriber.search", given, page_size: 2)

    assert_equal({ "list_id" => 1 }, given)
  end

  test "asks for the default size of the operation" do
    client, api, = core_client
    api.reply([]).reply([]).reply({})

    walk(client, "subscriber.search", list_id: 1)
    walk(client, "newsletter.all", list_id: 1)
    walk(client, "whatsapp.listCatalogProducts", list_id: 1)

    assert_equal(%w[1000 100 50], api.requests.map { |request| request.params["limit"] })
  end

  test "stops on an empty page" do
    client, api, = core_client
    api.reply([{ "r" => 1 }, { "r" => 2 }]).reply([])

    assert_equal 2, walk(client, "subscriber.search", { "list_id" => 1 }, page_size: 2).length
    assert_equal 2, api.count
  end

  test "stops on a page that is not full" do
    client, api, = core_client
    api.reply([{ "r" => 1 }, { "r" => 2 }]).reply([{ "r" => 3 }]).reply([{ "r" => "never asked" }])

    assert_equal [{ "r" => 1 }, { "r" => 2 }, { "r" => 3 }],
                 walk(client, "subscriber.search", { "list_id" => 1 }, page_size: 2)
    assert_equal 2, api.count
  end

  test "starts at page 1 where the api counts from 1 and where the caller says" do
    client, api, = core_client
    api.reply([]).reply([])
    walk(client, "coupons.getCouponCodes", list_id: 1, coupon_id: "c")
    first = api.last.params["start"]
    walk(client, "subscriber.search", list_id: 1, start: 7)

    assert_equal "1", first
    assert_equal "7", api.last.params["start"]
  end

  test "goes on from the page the caller started at" do
    client, api, = core_client
    api.reply([{ "r" => 1 }, { "r" => 2 }]).reply([{ "r" => 3 }])

    walk(client, "subscriber.search", list_id: 1, start: 7, page_size: 2)

    assert_equal [["7"], ["8"]], sent(api, "start")
  end

  test "advances an offset by the page size" do
    client, api, = core_client
    api.reply([{ "r" => 1 }, { "r" => 2 }]).reply([{ "r" => 3 }])

    walk(client, "feeds.getFeedProducts", { "list_id" => 1, "feed_id" => 2 }, page_size: 2)

    assert_equal [["0"], ["2"]], sent(api, "start")
  end

  test "reads the items from a key of the answer" do
    client, api, = core_client
    api.reply({ "records" => [{ "r" => 1 }, { "r" => 2 }], "total" => 3 }).reply({ "records" => [{ "r" => 3 }] })

    assert_equal [{ "r" => 1 }, { "r" => 2 }, { "r" => 3 }],
                 walk(client, "whatsapp.listCatalogProducts", list_id: 1, page_size: 2)
    assert_equal "2", api.requests[1].params["offset"]
  end

  test "reads nothing from an answer without the key of the items" do
    [{ "total" => 0 }, { "records" => nil }, { "records" => "x" }, [], nil].each do |answer|
      client, api, = core_client
      api.reply(answer)

      assert_empty walk(client, "whatsapp.listCatalogProducts", list_id: 1), answer.inspect
      assert_equal 1, api.count
    end
  end

  test "refuses an operation that is not paged and a page size out of range before any call" do
    client, api, = core_client

    assert_match(/\Alist\.all is not a paged operation\. The/,
                 assert_raises(Newsman::InvalidArgumentError) { client.paginate("list.all") }.message)
    assert_match "must be between 1 and 1000",
                 assert_raises(Newsman::InvalidArgumentError) {
                   client.paginate("subscriber.search", {}, page_size: 5000)
                 }.message
    assert_match "between 50 and 10000",
                 assert_raises(Newsman::InvalidArgumentError) {
                   client.paginate("transactional.accountHistory", { "list_id" => 1 }, page_size: 49)
                 }.message
    assert_equal 0, api.count
    assert_equal 50, Newsman.paging_info("transactional.emailHistory").min_size
    assert_equal 1, Newsman.paging_info("subscriber.search").min_size
  end

  test "refuses the page size" do
    client, api, = core_client
    [0, -1, 1001, 2.0, "10", true, Rational(10, 1)].each do |page_size|
      error = assert_raises(Newsman::InvalidArgumentError, page_size.inspect) do
        client.paginate("subscriber.search", list_id: 1, page_size: page_size)
      end
      assert_match(/\AThe page size of subscriber\.search must be/, error.message)
    end
    assert_equal 0, api.count
  end

  test "takes the smallest and the largest page size" do
    client, api, = core_client
    api.reply([]).reply([])

    walk(client, "subscriber.search", list_id: 1, page_size: 1)
    walk(client, "subscriber.search", list_id: 1, page_size: 1000)

    assert_equal [["1"], ["1000"]], sent(api, "limit")
  end

  test "names the paged operations in the refusal" do
    client, = core_client

    error = assert_raises(Newsman::InvalidArgumentError) { client.paginate("nope.nope") }

    assert_equal "nope.nope is not a paged operation. " \
                 "The paged operations are: #{Newsman.paged_operations.join(", ")}.",
                 error.message
  end

  test "sends nothing until it is read" do
    client, api, = core_client

    pages = client.paginate("subscriber.search", { "list_id" => 1 })

    assert_instance_of Enumerator, pages
    assert_equal 0, api.count
  end

  test "fetches a page only when its items are needed" do
    client, api, = core_client
    api.reply([{ "r" => 1 }, { "r" => 2 }]).reply([{ "r" => 3 }, { "r" => 4 }])

    got = client.paginate("subscriber.search", { "list_id" => 1 }, page_size: 2).first(2)

    # The caller stopped after the first page: the second was never asked for.
    assert_equal [{ "r" => 1 }, { "r" => 2 }], got
    assert_equal 1, api.count
    assert_equal 1, api.queued
  end

  test "can be read lazily" do
    client, api, = core_client
    api.reply([{ "r" => 1 }, { "r" => 2 }]).reply([{ "r" => 3 }, { "r" => 4 }])

    got = client.paginate("subscriber.search", { "list_id" => 1 }, page_size: 2).lazy.map do |item|
      item["r"]
    end.select(&:even?).first

    assert_equal 2, got
    assert_equal 1, api.count
  end

  test "raises the failure of a page after handing over the pages before it" do
    client, api, = core_client
    api.reply([{ "r" => 1 }, { "r" => 2 }]).reply_error(403, "Invalid API Key")
    got = []

    error = raised do
      client.paginate("subscriber.search", { "list_id" => 1 }, page_size: 2).each do |item|
        got << item
      end
    end

    assert_kind_of Newsman::APIError, error
    assert_equal "subscriber.search", error.operation
    assert_equal [{ "r" => 1 }, { "r" => 2 }], got
  end

  test "tries a page that failed again like any read" do
    client, api, = core_client
    api.reply([{ "r" => 1 }, { "r" => 2 }]).fail.reply([{ "r" => 3 }])

    assert_equal [{ "r" => 1 }, { "r" => 2 }, { "r" => 3 }],
                 walk(client, "subscriber.search", { "list_id" => 1 }, page_size: 2)
    assert_equal [["0"], ["1"], ["1"]], sent(api, "start")
  end

  test "walks with the settings of a copy made by with" do
    client, api, = core_client
    api.reply([{ "r" => 1 }])

    walk(client.with(timeout: 120), "subscriber.search", list_id: 1)

    assert_equal 120, api.requests[0].timeout
  end

  test "knows the paged operations" do
    assert_instance_of Newsman::PagingInfo, Newsman.paging_info("subscriber.search")
    assert_nil Newsman.paging_info("list.all")
    assert_includes Newsman.paged_operations, "transactional.emailHistory"
    assert(Newsman.paged_operations.all? { |id| Newsman.paging_info(id) && Newsman.operation_info(id) })
    assert_equal 13, Newsman.paged_operations.length
    assert_equal Newsman::PagingInfo.new(style: :offset, position_param: "offset", size_param: "limit", first: 0,
                                         default_size: 50, min_size: 1, max_size: 1000, items_key: "records"),
                 Newsman.paging_info("whatsapp.listCatalogProducts")
  end

  test "the paging of every operation is the one of the contract" do
    contract["operations"].each do |id, known|
      got = Newsman.paging_info(id)
      if known["paging"].nil?
        assert_nil got, "#{id} pages here, not in the contract"
        next
      end

      assert_equal known["paging"], got.to_h.transform_keys(&:to_s).merge("style" => got.style.to_s), id
    end
  end

  # -- paging by "before this time" -----------------------------------------------------------

  test "reads every page asking from a little after the last timestamp" do
    client, api, = core_client
    api.reply([{ "timestamp" => 30.5 }, { "timestamp" => 20.25 }])
    api.reply([{ "timestamp" => 10.0 }]).reply([])

    got = walk(client, "list.subscribersHistory", { "list_id" => 1 }, page_size: 2)

    assert_equal 3, got.length
    assert_equal "0", api.requests[0].params["before_timestamp"]
    # Two steps of 1/10000 s after the last entry: one step gives that entry only some of the time
    # on the real API.
    assert_equal "20.2502", api.requests[1].params["before_timestamp"]
    # A page one short of the size is a full page on the real API: the walk asks once more.
    assert_equal 3, api.count
  end

  test "asks for the page size each time while the walk moves on" do
    client, api, = core_client
    api.reply([{ "timestamp" => 30.5 }, { "timestamp" => 20.25 }])
    api.reply([{ "timestamp" => 15.5 }, { "timestamp" => 10.75 }]).reply([])

    walk(client, "list.subscribersHistory", { "list_id" => 1 }, page_size: 2)

    assert_equal [%w[0 2], %w[20.2502 2], %w[10.7502 2]], sent(api, "before_timestamp", "count")
  end

  test "keeps a microtime cursor after pages that end on a whole second" do
    client, api, = core_client
    # Once an entry had decimals the history is in microtime, where a whole-number cursor is
    # answered with nothing.
    api.reply([{ "timestamp" => 30.5 }, { "timestamp" => 20 }])
    api.reply([{ "timestamp" => 15 }, { "timestamp" => 10 }]).reply([])

    walk(client, "list.subscribersHistory", { "list_id" => 1 }, page_size: 2)

    assert_equal [["0"], ["20.0002"], ["10.0002"]], sent(api, "before_timestamp")
  end

  test "reads the history of a list whole as the real api answers it" do
    [4, 7, 10, 50].each do |page_size|
      server = ListHistoryServer.new
      # A steady run of moments, the same every time: some a few microseconds apart, some a
      # second apart, many whose fourth decimal is 0.
      seed = 7.0
      following = lambda do
        seed = ((seed * 1_103_515_245.0) + 12_345.0) % 2_147_483_648.0
        seed / 2_147_483_648.0
      end
      moment = 1_796_734_200.0
      160.times do |n|
        chance = following.call
        moment -= if chance < 0.3 then 0.00003
                  elsif chance < 0.6 then 0.0001
                  elsif chance < 0.8 then 0.001
                  else following.call * 2
                  end
        server.add("e#{n}", (n % 9).zero? ? self.class.round_half_up(moment * 1e3) / 1e3 : moment)
      end
      client, api, = core_client
      api.always { |request| server.call(request) }

      got = emails(walk(client, "list.subscribersHistory", { "list_id" => 1 }, page_size: page_size))

      assert_equal server.emails, got, "page size #{page_size}"
      assert_equal 160, got.length
      server.queries[1..].each do |query|
        # Never a whole number, never a fourth decimal of 0.
        assert_match(/\A\d+\.\d{3}[1-9]\z/, query["before_timestamp"])
      end
    end
  end

  test "stops when a history of a list is answered with the same page again and again" do
    client, api, = core_client
    8.times { api.reply([{ "timestamp" => 30.5001 }] * 3) }

    got = walk(client, "list.subscribersHistory", { "list_id" => 1 }, page_size: 4)

    assert_equal 3, got.length
    # Nothing new in the second page: the third asks for twice as many, and comes short.
    assert_equal [%w[0 4], %w[30.5003 4], %w[30.5003 8]], sent(api, "before_timestamp", "count")
  end

  test "leaves the cursor out of the first call where it is optional" do
    client, api, = core_client
    api.reply([])

    walk(client, "transactional.emailHistory", { "list_id" => 1, "email" => "a@x.ro" }, page_size: 50)

    refute api.requests[0].params.key?("before_timestamp")
    assert_equal "50", api.requests[0].params["count"]
  end

  test "starts where the caller says" do
    [1_700_000_000, "1700000000", 1_700_000_000.0].each do |start|
      client, api, = core_client
      api.reply([])

      walk(client, "transactional.emailHistory", { "list_id" => 1, "email" => "a@x.ro", "before_timestamp" => start },
           page_size: 50)

      assert_equal "1700000000", api.requests[0].params["before_timestamp"], start.inspect
    end
  end

  test "starts from now when the given cursor is not a number" do
    [nil, "", "soon", true, [1_700_000_000]].each do |start|
      client, api, = core_client
      api.reply([]).reply([])

      walk(client, "transactional.emailHistory", list_id: 1, email: "a@x.ro", before_timestamp: start)
      walk(client, "list.subscribersHistory", list_id: 1, before_timestamp: start)

      # Optional for one operation, required for the other.
      refute api.requests[0].params.key?("before_timestamp"), start.inspect
      assert_equal "0", api.requests[1].params["before_timestamp"], start.inspect
    end
  end

  test "neither loses nor repeats entries that share a timestamp" do
    [false, true].each do |inclusive|
      # 120 entries, 40 in each of three seconds, read 50 at a time: every page ends inside a second.
      server = HistoryServer.new(inclusive: inclusive)
      [1_700_000_003, 1_700_000_002, 1_700_000_001].each do |second|
        40.times { |n| server.add("#{second}-#{n}", second) }
      end
      client, api, = core_client
      api.always { |request| server.call(request) }

      got = emails(walk(client, "list.subscribersHistory", { "list_id" => 1 }, page_size: 50))

      assert_equal 120, got.length, "inclusive: #{inclusive}"
      assert_equal 120, got.uniq.length
      assert_operator server.queries.length, :<=, 6
    end
  end

  test "reads all microtime entries" do
    [false, true].each do |inclusive|
      server = HistoryServer.new(inclusive: inclusive)
      # Two entries share every other timestamp.
      95.times do |n|
        server.add("e#{n}", self.class.round_half_up((1_563_894_796.9118 - ((n / 2) * 0.0003)) * 1e4) / 1e4)
      end
      client, api, = core_client
      api.always { |request| server.call(request) }

      got = emails(walk(client, "list.subscribersHistory", { "list_id" => 1 }, page_size: 10))

      assert_equal 95, got.length, "inclusive: #{inclusive}"
      assert_equal 95, got.uniq.length
    end
  end

  test "loses nothing when the server compares with more digits than it shows" do
    server = HistoryServer.new
    server.add("newest", 1_563_894_797.5, 1_563_894_797.5)
    server.add("a", 1_563_894_796.9118, 1_563_894_796.911849)
    server.add("b", 1_563_894_796.9118, 1_563_894_796.911841)
    server.add("oldest", 1_563_894_790.25, 1_563_894_790.25)
    client, api, = core_client
    api.always { |request| server.call(request) }

    assert_equal %w[newest a b oldest],
                 emails(walk(client, "list.subscribersHistory", { "list_id" => 1 }, page_size: 2))
  end

  test "hands over both of two entries alike in every field" do
    [false, true].each do |inclusive|
      server = HistoryServer.new(inclusive: inclusive)
      server.add("newest", 1_700_000_003)
      server.add("twin", 1_700_000_002)
      server.add("twin", 1_700_000_002)
      server.add("oldest", 1_700_000_001)
      client, api, = core_client
      api.always { |request| server.call(request) }

      assert_equal %w[newest twin twin oldest],
                   emails(walk(client, "list.subscribersHistory", { "list_id" => 1 }, page_size: 2))
    end
  end

  test "cannot loop for ever on a server that ignores the cursor" do
    server = HistoryServer.new(ignores_the_cursor: true)
    [30, 20, 10].each { |second| server.add("e#{second}", second) }
    client, api, = core_client
    api.always { |request| server.call(request) }

    assert_equal 2, walk(client, "list.subscribersHistory", { "list_id" => 1 }, page_size: 2).length
    assert_operator server.queries.length, :<=, 3
  end

  test "goes on to older entries past more entries with one timestamp than a page holds" do
    [false, true].each do |inclusive|
      server = HistoryServer.new(inclusive: inclusive)
      5.times { |n| server.add("same#{n}", 1_700_000_002) }
      server.add("older", 1_700_000_001)
      client, api, = core_client
      api.always { |request| server.call(request) }

      got = emails(walk(client, "list.subscribersHistory", { "list_id" => 1 }, page_size: 2))

      assert_includes got, "older"
      assert_equal got.uniq, got
      assert_operator server.queries.length, :<=, 6
    end
  end

  test "steps past a moment that holds more entries than the largest page and then stops" do
    client, api, = core_client
    # 5000 is the largest page of this operation; the real API then answers 4999 entries.
    8.times { api.reply([{ "timestamp" => 30.5002 }] * 4999) }

    got = walk(client, "list.subscribersHistory", { "list_id" => 1 }, page_size: 5000)

    assert_equal 4999, got.length
    # The same page every time: two steps after the moment, one step, the moment, one before.
    assert_equal [["0"], ["30.5004"], ["30.5003"], ["30.5002"], ["30.5001"]], sent(api, "before_timestamp")
  end

  test "never steps to a cursor whose fourth decimal is 0" do
    client, api, = core_client
    8.times { api.reply([{ "timestamp" => 30.5009 }] * 4999) }

    got = walk(client, "list.subscribersHistory", { "list_id" => 1 }, page_size: 5000)

    assert_equal 4999, got.length
    # One step after the moment would be 30.5010, which NewsMAN reads as 30.0501: left out.
    assert_equal [["0"], ["30.5011"], ["30.5009"], ["30.5008"]], sent(api, "before_timestamp")
  end

  test "stops when every step around a moment brought nothing new" do
    client, api, = core_client
    # A server that answers every cursor with the same page, an older entry first.
    8.times { api.reply([{ "timestamp" => 30.5001 }] + ([{ "timestamp" => 30.5002 }] * 4998)) }

    got = walk(client, "list.subscribersHistory", { "list_id" => 1 }, page_size: 5000)

    assert_equal 4999, got.length
    assert_equal 5, api.count
    assert_equal 3, api.queued
  end

  test "stops when a history in whole seconds is answered with the same page again and again" do
    [[30, %w[0 31 30 29]], [1, %w[0 2 1 0]]].each do |second, cursors|
      client, api, = core_client
      8.times { api.reply([{ "timestamp" => second }] * 2) }

      got = walk(client, "list.subscribersHistory", { "list_id" => 1 }, page_size: 2)

      assert_equal 2, got.length
      # After the second, the second itself, then the one before: nothing new, so it ends.
      assert_equal(cursors, api.requests.map { |request| request.params["before_timestamp"] })
    end
  end

  test "asks with a cursor of four decimals whatever the arithmetic leaves behind" do
    # 1563894796.9118 + 0.0001 is 1563894796.9118998 in floating point. Two steps after it is
    # ...9120, whose last decimal is 0 and would be read as ...0912: one more step.
    client, api, = core_client
    api.reply([{ "timestamp" => 1_563_894_797.5 }, { "timestamp" => 1_563_894_796.9118 }]).reply([])
    walk(client, "list.subscribersHistory", { "list_id" => 1 }, page_size: 2)

    assert_equal "1563894796.9121", api.requests[1].params["before_timestamp"]

    # A moment that fills pages: five entries of one timestamp, by pages of two.
    server = HistoryServer.new(inclusive: true)
    5.times { |n| server.add("same#{n}", 5.3333) }
    server.add("older", 5.1)
    client, api, = core_client
    api.always { |request| server.call(request) }

    assert_includes emails(walk(client, "list.subscribersHistory", { "list_id" => 1 }, page_size: 2)), "older"
    # The five entries of one moment do not fit a page of two: the walk asks for four, then for
    # eight, from the same cursor.
    assert_equal([%w[0 2], %w[5.3335 2], %w[5.3335 4], %w[5.3335 8]],
                 server.queries.map { |query| [query["before_timestamp"], query["count"]] })
  end

  test "reads the transactional history whole when a page ends between two entries of a second" do
    # As the real API answers: whole seconds, "before" leaves out the
    # second itself, no cursor in the first call.
    server = HistoryServer.new
    # Entries 49 and 50, the last of the first page and the first of the second, share a second.
    130.times { |n| server.add("e#{n}", 1_787_000_000 - (n == 50 ? 49 : n)) }
    client, api, = core_client
    api.always { |request| server.call(request) }

    got = emails(walk(client, "transactional.accountHistory", { "list_id" => 1 }, page_size: 50))

    assert_equal 130, got.length
    assert_equal 130, got.uniq.length
    refute server.queries[0].key?("before_timestamp")
    assert_equal "1786999952", server.queries[1]["before_timestamp"]
  end

  test "reads a history whose timestamps come as text" do
    client, api, = core_client
    api.reply([{ "timestamp" => "1700000003" }, { "timestamp" => "1700000002" }])
    api.reply([{ "timestamp" => "1700000001.5000" }]).reply([])

    assert_equal 3, walk(client, "list.subscribersHistory", { "list_id" => 1 }, page_size: 2).length
    assert_equal [["0"], ["1700000003"], ["1700000001.5002"]], sent(api, "before_timestamp")
  end

  test "stops after a full page whose last entry has no usable timestamp" do
    [nil, "soon", true, [1], "1e400"].each do |timestamp|
      client, api, = core_client
      api.reply([{ "email" => "a", "timestamp" => 30 }, { "email" => "b", "timestamp" => timestamp }])
      api.reply([{ "email" => "never asked" }])

      assert_equal %w[a b], emails(walk(client, "list.subscribersHistory", { "list_id" => 1 }, page_size: 2))
      assert_equal 1, api.count, timestamp.inspect
    end
  end

  test "hands over entries that are not objects and stops" do
    client, api, = core_client
    api.reply(["a", 5])

    assert_equal ["a", 5], walk(client, "list.subscribersHistory", { "list_id" => 1 }, page_size: 2)
    assert_equal 1, api.count
  end
end
