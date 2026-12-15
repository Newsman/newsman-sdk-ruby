# frozen_string_literal: true

require_relative "core_support"

# The rate limiter that paces the calls on the client side, and the limits it knows.
class RateLimiterTest < Minitest::Test
  include CoreClient

  # A limiter on a clock of its own: a wait is recorded and moves the clock, nothing sleeps.
  class Paced
    attr_accessor :now
    attr_reader :slept, :instance

    def initialize(advance: true, **settings)
      @now = 1000.0
      @slept = []
      @advance = advance
      @instance = Newsman::MemoryRateLimiter.new(**settings, clock: -> { @now }, sleep: lambda { |seconds|
        @slept << seconds
        @now += seconds if @advance
      })
    end

    # Asks for a turn +times+ times, +step+ seconds apart.
    def acquire(operation, times: 1, step: 0.0)
      times.times do
        @instance.acquire(operation)
        @now += step
      end
    end
  end

  # -- the in-memory rate limiter -------------------------------------------------------------

  test "lets twenty calls of a limited method through then waits for the window" do
    paced = Paced.new
    paced.acquire("segment.all", times: 20, step: 0.1)

    assert_empty paced.slept

    paced.acquire("segment.all")

    # The first call was 2 seconds ago: it leaves the window of a minute in 58.
    assert_equal 1, paced.slept.length
    assert_in_delta 58.0, paced.slept[0]
  end

  test "does not wait for exempt operations or for other buckets" do
    paced = Paced.new
    paced.acquire("segment.all", times: 20)
    50.times do
      paced.acquire("remarketing.saveOrder")
      paced.acquire("list.all")
    end

    assert_empty paced.slept
  end

  test "does not count an exempt operation against the account" do
    paced = Paced.new
    paced.acquire("remarketing.saveOrder", times: 1500)
    paced.acquire("list.all", times: 1000)

    assert_empty paced.slept
  end

  test "refuses a wait longer than the longest it accepts" do
    paced = Paced.new(max_wait: 120)
    paced.acquire("import.jsonl", times: 30)

    error = assert_raises(Newsman::RateLimitError) { paced.acquire("import.csvfile") }

    assert_predicate error, :client_side?
    refute_predicate error, :method_limit?
    assert_equal [15, 0, "import.csvfile"], [error.code, error.status, error.operation]
    assert_equal "Client-side rate limit: import.csvfile allows 30 calls per 3600 seconds here; " \
                 "the next call is possible in 3600 seconds.", error.message
    assert_empty paced.slept
  end

  test "builds the refusal a limiter of its own raises" do
    error = Newsman::RateLimitError.client_side("segment.all", Newsman.operation_rate_limit("segment.all"), 20, 12.2)

    assert_predicate error, :client_side?
    assert_equal [15, 0, "segment.all"], [error.code, error.status, error.operation]
    assert_equal "Client-side rate limit: segment.all allows 20 calls per 60 seconds here; the next call is " \
                 "possible in 13 seconds.", error.message
    account = Newsman::RateLimitError.client_side("list.all", Newsman.operation_rate_limit("list.all"), 1000, 1)

    assert_match "the account allows 1000 calls", account.message
  end

  test "does not count a call it refused" do
    paced = Paced.new(max_wait: 10)
    paced.acquire("segment.all", times: 20)

    3.times do
      assert_match "possible in 60 seconds", assert_raises(Newsman::RateLimitError) {
        paced.acquire("segment.all")
      }.message
    end

    paced.now += 52.5
    paced.acquire("segment.all")

    assert_equal [7.5], paced.slept
  end

  test "names the account when the account limit is the one in the way" do
    paced = Paced.new(share: 0.5, max_wait: 0)
    paced.acquire("list.all", times: 500)
    paced.now += 0.5

    error = assert_raises(Newsman::RateLimitError) { paced.acquire("subscriber.getByEmail") }

    assert_equal "Client-side rate limit: the account allows 500 calls per 60 seconds here; " \
                 "the next call is possible in 60 seconds.", error.message
  end

  test "uses the share it is given" do
    paced = Paced.new(share: 0.5)
    paced.acquire("list.all", times: 500)

    assert_empty paced.slept

    paced.acquire("list.all")

    assert_equal [60.0], paced.slept
  end

  test "lets at least one call through however small the share" do
    paced = Paced.new(share: 0.001)
    paced.acquire("segment.all", times: 2)

    assert_equal [60.0], paced.slept
  end

  test "keeps calls made together in line" do
    paced = Paced.new
    paced.acquire("segment.all", times: 22)

    # The 21st waits a minute; by then the window is empty again for the 22nd.
    assert_equal [60.0], paced.slept
  end

  test "books a later turn for each call that comes while others still wait" do
    # The clock stands still: every call arrives before any wait is over.
    paced = Paced.new(advance: false)

    paced.acquire("segment.all", times: 60)

    assert_equal ([60.0] * 20) + ([120.0] * 20), paced.slept
    assert_match "possible in 180 seconds", assert_raises(Newsman::RateLimitError) {
      paced.acquire("segment.all")
    }.message
  end

  test "is safe to share between threads" do
    paced = Paced.new(advance: false)
    threads = Array.new(40) { Thread.new { paced.instance.acquire("segment.all") } }
    threads.each(&:join)

    assert_equal [60.0] * 20, paced.slept.sort
  end

  test "refuses the share" do
    [0, -1, 1.5, Float::NAN, "0.5", nil].each do |share|
      error = assert_raises(Newsman::InvalidArgumentError, share.inspect) { Newsman::MemoryRateLimiter.new(share: share) }
      assert_match "must be above 0 and at most 1", error.message
    end
  end

  test "refuses a negative or unknown longest wait" do
    error = assert_raises(Newsman::InvalidArgumentError) { Newsman::MemoryRateLimiter.new(max_wait: -1) }
    assert_equal "The longest wait cannot be negative.", error.message
    assert_raises(Newsman::InvalidArgumentError) { Newsman::MemoryRateLimiter.new(max_wait: Float::NAN) }
    assert_raises(Newsman::InvalidArgumentError) { Newsman::MemoryRateLimiter.new(max_wait: "120") }
    assert_instance_of Newsman::MemoryRateLimiter, Newsman::MemoryRateLimiter.new(max_wait: 0)
  end

  test "takes its settings by name only" do
    assert_raises(::ArgumentError) { Newsman::MemoryRateLimiter.new(0.5) }
    assert_instance_of Newsman::MemoryRateLimiter, Newsman::MemoryRateLimiter.new(share: 1, max_wait: 0)
  end

  test "is a rate limiter a client takes" do
    limiter = Newsman::MemoryRateLimiter.new

    assert_respond_to limiter, :acquire
    assert_same limiter, Newsman::Client.new(TEST_TOKEN, rate_limiter: limiter).rate_limiter
  end

  test "really waits when no sleep function is given" do
    slept = []
    limiter = Newsman::MemoryRateLimiter.new(share: 1, clock: -> { 0.0 })

    replacing(Kernel, :sleep, ->(seconds) { slept << seconds }) do
      21.times { limiter.acquire("segment.all") }
    end

    assert_equal [60.0], slept
  end

  test "still counts after a wait the calls that stay inside the window" do
    now = 0.0
    slept = []
    # segment.all: 20 calls a minute; a tenth of it is 2.
    limiter = Newsman::MemoryRateLimiter.new(share: 0.1, clock: -> { now }, sleep: lambda { |seconds|
      slept << seconds
      now += seconds
    })

    limiter.acquire("segment.all") # at 0
    now = 30.0
    limiter.acquire("segment.all") # at 30 s
    now = 31.0
    limiter.acquire("segment.all") # waits for the first to leave: 29 s
    limiter.acquire("segment.all") # waits for the second to leave: 30 s

    assert_equal [29.0, 30.0], slept
  end

  test "is asked before every attempt" do
    asked = []
    limiter = Object.new
    limiter.define_singleton_method(:acquire) { |operation| asked << operation }
    client, api, = core_client(rate_limiter: limiter)
    api.fail.fail.reply([])

    client.call("list.all")

    assert_equal ["list.all"] * 3, asked
  end

  test "is asked before the request leaves" do
    order = []
    limiter = Object.new
    limiter.define_singleton_method(:acquire) { |operation| order << "asked #{operation}" }
    client, api, = core_client(rate_limiter: limiter)
    api.reply_with do |request|
      order << "sent #{request.operation}"
      []
    end

    client.segment.all(list_id: 1)

    assert_equal ["asked segment.all", "sent segment.all"], order
  end

  test "paces the calls of a client" do
    paced = Paced.new(share: 0.1)
    client, api, = core_client(rate_limiter: paced.instance)
    api.always { [] }

    3.times { client.segment.all(list_id: 1) }

    # A tenth of twenty calls a minute: the third waits for the first to leave the window.
    assert_equal [60.0], paced.slept
    assert_equal 3, api.count
  end

  test "a client sends nothing when its limiter refuses the call" do
    paced = Paced.new(share: 0.05, max_wait: 0)
    client, api, = core_client(rate_limiter: paced.instance, wait_on_rate_limit: true)
    api.reply([])

    client.segment.all(list_id: 1)
    error = raised { client.segment.all(list_id: 1) }

    assert_predicate error, :client_side?
    assert_equal 1, api.count
  end

  # -- the arithmetic, for a limiter over a shared store --------------------------------------

  SEGMENTS = Newsman::RateLimit.new(bucket: "segment.all", calls: 20, seconds: 60)

  test "the window books a call and says how long to wait" do
    window = Newsman::SlidingWindow.new(share: 0.1)

    assert_equal 2, window.allowed(SEGMENTS)
    assert_equal [[100.0], 0.0], window.reserve([], SEGMENTS, "segment.all", 100.0)
    assert_equal [[100.0, 101.0], 0.0], window.reserve([100.0], SEGMENTS, "segment.all", 101.0)
    # Two calls in the window: the next goes when the first leaves it.
    assert_equal [[100.0, 101.0, 160.0], 30.0], window.reserve([100.0, 101.0], SEGMENTS, "segment.all", 130.0)
  end

  test "the window forgets the calls older than the window" do
    window = Newsman::SlidingWindow.new(share: 0.1)

    # A call exactly a window ago has left it.
    assert_equal [[100.0, 100.0], 0.0], window.reserve([40.0, 100.0], SEGMENTS, "segment.all", 100.0)
    assert_equal [[500.0], 0.0], window.reserve([1.0, 2.0, 3.0], SEGMENTS, "segment.all", 500.0)
  end

  test "the window does not change the list it is given" do
    calls = [100.0, 101.0]

    Newsman::SlidingWindow.new(share: 0.1).reserve(calls, SEGMENTS, "segment.all", 130.0)

    assert_equal [100.0, 101.0], calls
  end

  test "the window refuses a wait longer than the longest" do
    window = Newsman::SlidingWindow.new(share: 0.1, max_wait: 29.5)

    error = assert_raises(Newsman::RateLimitError) { window.reserve([100.0, 101.0], SEGMENTS, "segment.all", 130.0) }

    assert_includes error.message, "allows 2 calls per 60 seconds here"
    # Rounded up to whole seconds.
    assert_includes error.message, "the next call is possible in 30 seconds."
    assert_equal [[100.0, 101.0, 160.0], 30.0],
                 Newsman::SlidingWindow.new(share: 0.1, max_wait: 30).reserve([100.0, 101.0], SEGMENTS, "segment.all",
                                                                              130.0)
  end

  test "the window has the defaults of the limiter" do
    window = Newsman::SlidingWindow.new

    assert_equal [1.0, 120.0], [window.share, window.max_wait]
    assert_equal 20, window.allowed(SEGMENTS)
    assert_equal 1000, window.allowed(Newsman::RateLimit.new(bucket: "account", calls: 1000, seconds: 60))
    assert_equal 19, Newsman::SlidingWindow.new(share: 0.999).allowed(SEGMENTS)
  end

  # -- the rate limit of an operation ---------------------------------------------------------

  test "the rate limit is nil for an exempt operation" do
    assert_nil Newsman.operation_rate_limit("remarketing.saveOrder")
    assert_nil Newsman.operation_rate_limit("sms.sendone")
  end

  test "the order batches share a rate limit of thirty calls a minute" do
    bucket = "remarketing.saveOrders,remarketing.saveOrdersFromXML"
    orders = Newsman::RateLimit.new(bucket: bucket, calls: 30, seconds: 60)

    assert_equal orders, Newsman.operation_rate_limit("remarketing.saveOrders")
    assert_equal orders, Newsman.operation_rate_limit("remarketing.saveOrdersFromXML")
  end

  test "the rate limit is the account limit for the others known or not" do
    account = Newsman::RateLimit.new(bucket: "account", calls: 1000, seconds: 60)

    assert_equal account, Newsman.operation_rate_limit("list.all")
    assert_equal account, Newsman.operation_rate_limit("nope.nope")
  end

  test "the rate limit is thirty an hour for the imports which share a bucket" do
    jsonl = Newsman.operation_rate_limit("import.jsonl")
    csvfile = Newsman.operation_rate_limit("import.csvfile")
    init_subscribe = Newsman.operation_rate_limit("subscriber.initSubscribe")

    assert_equal [30, 3600], [jsonl.calls, jsonl.seconds]
    assert_equal jsonl.bucket, csvfile.bucket
    assert_equal Newsman::RateLimit.new(bucket: "segment.all", calls: 20, seconds: 60),
                 Newsman.operation_rate_limit("segment.all")
    assert_equal [100, 3600], [init_subscribe.calls, init_subscribe.seconds]
  end
end
