# frozen_string_literal: true

module Newsman
  # The sliding window of a client-side rate limiter: how many calls a limit allows, and how
  # long the next one waits. A limiter of your own (one shared by several processes, in Redis
  # for instance) can use it on the list of calls it keeps.
  class SlidingWindow
    # @return [Float] the part of each limit this process may use (0 < share <= 1)
    attr_reader :share
    # @return [Numeric] the longest wait, in seconds, before a call is refused instead
    attr_reader :max_wait

    # @param share [Numeric] the part of each limit this process may use, above 0 and at most 1
    # @param max_wait [Numeric] the longest wait in seconds; a longer one raises RateLimitError
    def initialize(share: 1.0, max_wait: 120.0)
      unless share.is_a?(Numeric) && share.positive? && share <= 1
        raise InvalidArgumentError, "The share of the rate limits must be above 0 and at most 1."
      end
      unless max_wait.is_a?(Numeric) && !max_wait.negative? && !(max_wait.is_a?(Float) && max_wait.nan?)
        raise InvalidArgumentError, "The longest wait cannot be negative."
      end

      @share = share.to_f
      @max_wait = max_wait
    end

    # @return [Integer] the calls allowed per window
    def allowed(limit) = [1, (limit.calls * share).floor].max

    # Reserves a call at +now+.
    #
    # @param calls [Array<Float>] the moments of the calls made in the bucket (seconds)
    # @return [Array(Array<Float>, Float)] the calls to keep, with this one, and the wait
    # @raise [RateLimitError] when the wait would be longer than max_wait
    def reserve(calls, limit, operation, now)
      allowed = allowed(limit)
      kept = calls.select { |moment| moment > now - limit.seconds }
      wait = 0.0
      if kept.length >= allowed
        wait = [kept[kept.length - allowed] + limit.seconds - now, 0.0].max
        raise RateLimitError.client_side(operation, limit, allowed, wait) if wait > max_wait
      end
      [kept << (now + wait), wait]
    end
  end

  # A client-side rate limiter for one process: it keeps each call in memory and makes a call
  # wait when the limit of its operation, or of the account, would be passed. Safe for use by
  # many threads at once. Give it to a client: +Newsman::Client.new(token, rate_limiter: ...)+.
  #
  # A rate limiter is any object with an +acquire(operation)+ method that returns when the call
  # may go and raises RateLimitError when it may not.
  class MemoryRateLimiter
    # @param share [Numeric] the part of each limit this process may use (several processes on
    #   one account: give each a part)
    # @param max_wait [Numeric] the longest wait in seconds; a longer one raises RateLimitError
    # @param clock [#call, nil] returns the time in seconds (tests)
    # @param sleep [#call, nil] waits a number of seconds (tests)
    def initialize(share: 1.0, max_wait: 120.0, clock: nil, sleep: nil)
      @window = SlidingWindow.new(share: share, max_wait: max_wait)
      @calls = Hash.new { |h, k| h[k] = [] }
      @mutex = Mutex.new
      @clock = clock || -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
      @sleep = sleep || ->(seconds) { Kernel.sleep(seconds) }
    end

    # Waits until the operation may be called.
    #
    # @param operation [String]
    # @raise [RateLimitError] when the wait would be longer than max_wait
    def acquire(operation)
      limit = Newsman.operation_rate_limit(operation) or return
      wait = @mutex.synchronize do
        calls, wait = @window.reserve(@calls[limit.bucket], limit, operation, @clock.call)
        @calls[limit.bucket] = calls
        wait
      end
      @sleep.call(wait) if wait.positive?
    end
  end
end
