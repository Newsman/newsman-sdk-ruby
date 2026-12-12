# frozen_string_literal: true

require "json"

module Newsman
  # How one operation pages: see Newsman.paging_info.
  #
  # - style: :page (the position parameter is a page number), :offset (it is the number of items
  #   to skip) or :before (it is the time of the oldest item already seen);
  # - position_param, size_param: the names of the two paging parameters;
  # - first: the first position;
  # - default_size, min_size, max_size: the page sizes the operation takes;
  # - items_key: the key of the items in the answer, nil when the answer is the list itself.
  PagingInfo = Data.define(:style, :position_param, :size_param, :first, :default_size, :min_size, :max_size,
                           :items_key)

  # How each paged operation of the API pages, and the walk through its pages.
  #
  # NewsMAN pages in four ways: by page number (starting at 0 or at 1), by offset, and by a "before
  # this time" cursor. The table is kept by hand from the parameter descriptions of the spec and
  # from what the real API was seen to do.
  #
  # @api private
  module Paging
    # operation => style, position parameter, size parameter, first, default size, max size, items key
    TABLE = {
      "coupons.getCouponCodes" => [:page, "start", "limit", 1, 1000, 20_000, nil],
      "feeds.getFeedProducts" => [:offset, "start", "limit", 0, 1000, 5000, nil],
      "list.getSubscribers" => [:page, "start_page", "limit", 0, 1000, 1000, nil],
      "list.subscribersHistory" => [:before, "before_timestamp", "count", 0, 1000, 5000, nil],
      "newsletter.all" => [:page, "start", "limit", 0, 100, 1000, nil],
      "newsletter.subscribersHistory" => [:before, "before_timestamp", "count", 0, 1000, 5000, nil],
      "segment.getSubscribers" => [:page, "start", "limit", 0, 1000, 1000, nil],
      "sms.allCampaigns" => [:page, "start", "limit", 0, 100, 1000, nil],
      "sms.campaignSubscribersHistory" => [:before, "before_timestamp", "count", 0, 1000, 5000, nil],
      "subscriber.search" => [:page, "start", "limit", 0, 1000, 1000, nil],
      "transactional.accountHistory" => [:before, "before_timestamp", "count", 0, 1000, 10_000, nil],
      "transactional.emailHistory" => [:before, "before_timestamp", "count", 0, 1000, 10_000, nil],
      "whatsapp.listCatalogProducts" => [:offset, "offset", "limit", 0, 50, 1000, "records"]
    }.freeze

    # The smallest page size an operation takes, where it is not 1 (seen on the real API: "count
    # must be between 50 and 10000").
    MIN_SIZES = { "transactional.accountHistory" => 50, "transactional.emailHistory" => 50 }.freeze

    # How far from the last entry a microtime cursor is put, tried in this order: the first is the
    # normal one, each next one is used when a page brought nothing new.
    MICRO_STEPS = [2, 1, 0, -1].freeze

    NUMERIC = /\A\s*[+-]?(?:([0-9]+)\.?([0-9]*)|\.([0-9]+))(?:[eE]([+-]?[0-9]+))?\s*\z/

    module_function

    # @return [PagingInfo, nil]
    def info(operation)
      row = TABLE[operation] or return nil
      PagingInfo.new(style: row[0], position_param: row[1], size_param: row[2], first: row[3], default_size: row[4],
                     min_size: MIN_SIZES.fetch(operation, 1), max_size: row[5], items_key: row[6])
    end

    # Checks the operation and the page size, then gives the Enumerator of the items. Nothing is
    # sent until the Enumerator is read.
    #
    # @param params [Hash{String => Object}] the parameters, normalized
    # @param fetch [#call] makes one call: fetch.call(operation, params) returns the decoded answer
    def enumerator(operation, params, page_size, fetch)
      info = info(operation)
      unless info
        raise InvalidArgumentError,
              "#{operation} is not a paged operation. The paged operations are: #{TABLE.keys.join(", ")}."
      end

      size = page_size.nil? ? info.default_size : page_size
      unless size.is_a?(Integer) && size >= info.min_size && size <= info.max_size
        raise InvalidArgumentError,
              "The page size of #{operation} must be between #{info.min_size} and #{info.max_size}."
      end

      params = params.dup
      Enumerator.new do |out|
        if info.style == :before
          walk_before(operation, params, size, info, fetch, out)
        else
          walk(operation, params, size, info, fetch, out)
        end
      end
    end

    # Pages by page number or by offset.
    def walk(operation, params, page_size, info, fetch, out)
      # A caller may start further on by passing the position parameter.
      start = number_of(params[info.position_param])
      position = start.nil? ? info.first : start
      params[info.size_param] = page_size

      loop do
        params[info.position_param] = position
        page = fetch.call(operation, params.dup)
        page = page.is_a?(Hash) ? page[info.items_key] || [] : [] if info.items_key

        items = to_list(page)
        return if items.empty?

        items.each { |item| out.yield(item) }
        return if items.length < page_size

        position = position.truncate + (info.style == :page ? 1 : items.length)
      end
    end

    # Pages newest first with "give me what is before this timestamp".
    #
    # Several entries can carry the timestamp a page ends on (a campaign writes many in the same
    # instant, and NewsMAN may compare with more digits than it returns). Asking for "before the
    # last timestamp" would then skip the ones that did not fit the page. So the next page is asked
    # from just after the last timestamp, and the entries already handed over are left out. Should
    # NewsMAN include the timestamp itself in "before", the same page comes back; the walk notices
    # and asks from the last timestamp from then on.
    #
    # More entries with one timestamp than a page holds cannot be told apart by any cursor: the
    # walk moves on past them. Use a larger page size where that can happen. (With a microtime the
    # walk does that itself: it asks for twice as many, up to the largest page, before it moves on.)
    #
    # The histories of a list, a newsletter and an SMS campaign carry a microtime (four decimals).
    # On the real API (list.subscribersHistory) such a cursor behaves in its own way, and the walk
    # follows it:
    #
    # - a page holds one entry less than the count asked for, so only a page two short ends the
    #   walk;
    # - a whole number other than 0 is answered with nothing;
    # - the decimals are read as a number of 1/10000 s, so "5.777" is taken as 5.0777: a cursor
    #   whose fourth decimal is 0 cannot be said, and the walk never sends one;
    # - the cut is about 1/10000 s earlier than the cursor: "before T + 0.0001" gives the entry at
    #   T only some of the time, "before T + 0.0002" always. So the walk asks from 0.0002 after the
    #   last entry.
    def walk_before(operation, params, page_size, info, fetch, out)
      position_param = info.position_param
      params[info.size_param] = page_size

      start = number_of(params[position_param])
      if start
        params[position_param] = start
      elsif required_param?(operation, position_param)
        params[position_param] = info.first
      else
        # Optional: left out, NewsMAN starts from now. A zero might be read as a real moment.
        params.delete(position_param)
      end

      # Timestamp and fingerprint of the entries handed over around the cursor.
      window = []
      inclusive = false
      stepped_past = false
      index = 0
      # True once an entry carried a microtime: the cursor is then a microtime too.
      fractional = false
      # In microtime mode: the timestamp the last page ended on.
      anchor = nil
      # In microtime mode: how many of MICRO_STEPS were tried while the pages ended on one timestamp.
      rung = 0
      # The count asked for: larger than the page size while the pages end on one timestamp.
      count = page_size

      loop do
        page = to_list(fetch.call(operation, params.dup))
        return if page.empty?

        # An entry newer than the cursor means the cursor was not honoured: going on would hand
        # the same entries over again, without end.
        cursor = float_of(params.fetch(position_param, 0))
        newest = float_of(timestamp_of(page[0]))
        return if index.positive? && cursor && cursor.positive? && newest && newest > cursor + 0.00001

        seen = Hash.new(0)
        window.each { |entry| seen[entry[1]] += 1 }
        fresh = 0
        page.each do |item|
          fingerprint = JSON.generate(item)
          if seen[fingerprint].positive?
            seen[fingerprint] -= 1
            next
          end
          timestamp = timestamp_of(item)
          moment = float_of(timestamp)
          if moment
            window << [moment, fingerprint]
            fractional ||= fraction?(timestamp)
          end
          fresh += 1
          index += 1
          out.yield(item)
        end

        # A full page can come one entry short (see above), so only a page two short is the end.
        return if page.length < count - 1

        last_timestamp = timestamp_of(page.last)
        value = number_of(last_timestamp)
        return if value.nil?

        if fractional || fraction?(last_timestamp)
          fractional = true
          if anchor.nil? || value.to_f != anchor # rubocop:disable Lint/FloatComparison -- the same moment
            # The walk moved on.
            anchor = value.to_f
            rung = 0
            count = page_size
          elsif count < info.max_size
            # The entries around one moment fill the page: ask for more of them at once.
            count = [info.max_size, count * 2].min
          else
            # More of them than the largest page holds: go past, a step at a time.
            rung += 1
          end
          micro = micro_cursor(value.to_f, rung)
          return if micro.nil?

          params[position_param] = micro
          params[info.size_param] = count
          window = window.select { |moment, _| moment.between?(value - 0.00025, value + 0.00045) }
          next
        end

        # Whole seconds: "before" leaves out the entries of the second itself.
        if fresh.positive?
          stepped_past = false
          params[position_param] = inclusive ? value : value + 1
        elsif !inclusive
          # The page came back as it was: "before" includes the moment itself.
          inclusive = true
          params[position_param] = value
        elsif !stepped_past
          # A page full of entries with one timestamp, all handed over: go past that moment.
          stepped_past = true
          params[position_param] = value - 1
        else
          return
        end

        window = window.select { |moment, _| moment.between?(value - 0.00001, value + 1.00001) }
      end
    end

    # The cursor for the entries around and before a microtime, or nil when every step was tried.
    # A cursor whose fourth decimal is 0 is never given (NewsMAN would read "5.777" as 5.0777).
    def micro_cursor(last, rung)
      units = ((last * 1e4) + 0.5).floor
      used = -1
      MICRO_STEPS.each do |offset|
        # The normal step moves one further when it would end in a zero; the others are left out.
        candidates = offset == 2 ? [units + 2, units + 3] : [units + offset]
        cursor = candidates.find { |candidate| candidate % 10 != 0 }
        next if cursor.nil?

        used += 1
        return cursor / 1e4 if used == rung
      end
      nil
    end

    def required_param?(operation, name)
      entry = REGISTRY[operation]
      !entry.nil? && entry.params.first(entry.required).any? { |param, _| param == name }
    end

    def timestamp_of(item) = item.is_a?(Hash) ? item["timestamp"] : nil

    # A list as it is; a Hash keyed by anything, as the list of its values; the rest, empty.
    def to_list(value)
      case value
      when Array then value
      when Hash then value.values
      else []
      end
    end

    # True for a timestamp written with decimals (a microtime).
    def fraction?(value)
      case value
      when Float then value != value.truncate
      when String then value.include?(".")
      else false
      end
    end

    # The number of a numeric value (an Integer, a finite Float or a text of a number), nil for
    # anything else. A whole one is an Integer, so it is sent as "5", not "5.0".
    def number_of(value)
      return value if value.is_a?(Integer)

      number = float_of(value)
      return nil if number.nil?

      number == number.truncate ? number.to_i : number
    end

    # The Float of a numeric value, nil for anything else (true and false are not numbers).
    def float_of(value)
      case value
      when Integer then value.to_f
      when Float then value.finite? ? value : nil
      when String then float_of_text(value)
      end
    end

    def float_of_text(text)
      m = NUMERIC.match(text) or return nil
      whole = (m[1] || "").sub(/\A0+/, "")
      fraction = m[2] || m[3] || ""
      return 0.0 if (whole + fraction).delete("0").empty?

      # The power of ten of the number, worked out before it is made a Float: a text far out of
      # range would have Ruby print a warning.
      magnitude = (whole.empty? ? -fraction[/\A0*/].length : whole.length) + m[4].to_i
      return nil if magnitude > 309
      return 0.0 if magnitude < -330

      number = text.to_f
      number.finite? ? number : nil
    end
  end

  class << self
    # @return [Array<String>] the ids of the operations #paginate walks through
    def paged_operations = Paging::TABLE.keys

    # How one operation pages, nil when it does not.
    #
    #   Newsman.paging_info("subscriber.search").max_size # => 1000
    #
    # @param id [String] an operation id, "namespace.method"
    # @return [PagingInfo, nil]
    def paging_info(id) = Paging.info(id)
  end

  class Client
    # Walks through all the results of a paged operation, one item at a time. The pages are
    # fetched as they are needed: nothing is sent until the Enumerator is read, and a walk that is
    # left early asks for no more pages.
    #
    #   client.paginate("subscriber.search", list_id: 12345, keywords: "", status: "subscribed").each do |subscriber|
    #     ...
    #   end
    #   client.paginate("list.subscribersHistory", list_id: 12345).first(10)
    #
    # The paging parameters (start, limit, count, before_timestamp and the like) are set by the
    # SDK; pass the other parameters of the operation. A position given by the caller (a start
    # page, a before_timestamp) is where the walk starts.
    #
    # @param operation [String] one of Newsman.paged_operations
    # @param params [Hash, nil] the parameters of the operation, without the paging ones; they can
    #   also be passed by name
    # @param page_size [Integer, nil] items fetched per call; default: the SDK's choice for the
    #   operation (Newsman.paging_info(operation).default_size)
    # @return [Enumerator] the items
    # @raise [InvalidArgumentError] at once, when the operation is not a paged one or the page
    #   size is out of range
    # @raise [Newsman::Error] when a call fails, while the Enumerator is read
    def paginate(operation, params = nil, page_size: nil, **named)
      given = Encoding.normalize(operation, merge(params, named))
      Paging.enumerator(operation, given, page_size, method(:call))
    end
  end
end
