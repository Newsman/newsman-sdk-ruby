# frozen_string_literal: true

require "json"
require_relative "errors"
require_relative "encoding"
require_relative "client"

module Newsman
  # The state of a background import, as import.status gives it.
  module ImportState
    NEW = "new"
    RUNNING = "running"
    FINISHED = "finished"
    ERROR = "error"
  end

  # An import in several calls stopped part-way.
  #
  # The first calls went through and NewsMAN is importing their subscribers, then a row could not
  # be sent or a call failed. #cause is what stopped it (an InvalidArgumentError for a bad row,
  # the error of the failed call, or the error of the source of the rows). #import_ids are the
  # imports already queued: follow them as usual, and send again only the subscribers after
  # #subscribers_sent.
  class ImportInterruptedError < StandardError
    include Error

    # @return [Array<String>] the ids of the imports NewsMAN already queued (frozen)
    attr_reader :import_ids
    # @return [Integer] how many subscribers, from the start of the input, were sent
    attr_reader :subscribers_sent

    # @param import_ids [Array<String>]
    # @param subscribers_sent [Integer]
    # @param reason [Exception] what stopped the import (raise it inside the rescue of that
    #   error, so it becomes the #cause)
    def initialize(import_ids, subscribers_sent, reason)
      @import_ids = import_ids.dup.freeze
      @subscribers_sent = subscribers_sent
      super("The import stopped after #{subscribers_sent} subscriber(s) were sent in #{import_ids.length} " \
            "import(s): #{reason.message}")
    end
  end

  # Imports any number of subscribers into a list in as few API calls as possible, and follows
  # the imports until they are done.
  #
  #   importer = Newsman::SubscriberImporter.new(client)
  #   import_ids = importer.import(1000, rows)       # an Array, an Enumerator, find_each
  #   statuses = importer.wait_until_done(import_ids)
  #   warn "not all imported" unless Newsman::SubscriberImporter.all_finished?(statuses)
  #
  # NewsMAN imports in the background: #import returns as soon as the subscribers are handed
  # over, and #wait_until_done asks for the status of the imports until they are done. NewsMAN
  # accepts at most 100000 lines and 20 MB per call, and 30 import calls per hour.
  class SubscriberImporter
    # The most lines NewsMAN accepts in one call.
    MAX_LINES_PER_CALL = 100_000
    # The most bytes NewsMAN accepts in one call.
    MAX_BYTES_PER_CALL = 20_000_000
    # Bytes kept free in a call for what surrounds the lines in the request body (list,
    # segments, delay).
    BODY_OVERHEAD = 1024
    DONE = [ImportState::FINISHED, ImportState::ERROR].freeze
    SEGMENTS_MESSAGE = 'The segments must be an Array of segment ids, for example [7, "tag_vip"].'
    # What JavaScript's trim() removes, as the other NewsMAN SDKs trim.
    SPACE = "[\t\n\v\f\r    -     　﻿]"
    TRIM = /\A#{SPACE}+|#{SPACE}+\z/o
    private_constant :BODY_OVERHEAD, :DONE, :SEGMENTS_MESSAGE, :SPACE, :TRIM

    # True when every status of #wait_until_done says the import finished well.
    #
    # @param statuses [Hash{String => Hash}] import id => status, as #wait_until_done returns it
    # @return [Boolean]
    def self.all_finished?(statuses)
      statuses.each_value.all? { |status| status.is_a?(Hash) && status["status"] == ImportState::FINISHED }
    end

    # @param client [Newsman::Client] the client; give +client.with(timeout: 120)+ to let the
    #   calls of the importer take longer than the other calls of the client
    # @param lines_per_call [Integer] the most subscribers sent in one API call. Default 50000;
    #   NewsMAN accepts 100000.
    # @param bytes_per_call [Integer] the most bytes of one API call, counted as the request body
    #   is sent. Default 15 MB; NewsMAN accepts 20 MB.
    # @param sleep [#call, nil] waits a number of seconds between two rounds of #wait_until_done;
    #   by default the wait of the client (none on a client of Newsman::Testing::MockAPI)
    # @param now [#call, nil] the clock of #wait_until_done, in seconds (tests); the monotonic
    #   clock of the machine by default
    # @raise [InvalidArgumentError] when a limit is outside what NewsMAN accepts, or the client is
    #   not a Newsman::Client
    def initialize(client, lines_per_call: 50_000, bytes_per_call: 15_000_000, sleep: nil, now: nil)
      raise InvalidArgumentError, "SubscriberImporter takes a Newsman::Client." unless client.is_a?(Client)
      unless lines_per_call.is_a?(Integer) && lines_per_call.between?(1, MAX_LINES_PER_CALL)
        raise InvalidArgumentError, "Lines per call must be between 1 and #{MAX_LINES_PER_CALL}."
      end
      unless bytes_per_call.is_a?(Integer) && bytes_per_call.between?(1024, MAX_BYTES_PER_CALL)
        raise InvalidArgumentError, "Bytes per call must be between 1024 and #{MAX_BYTES_PER_CALL}."
      end

      @client = client
      @lines_per_call = lines_per_call
      @bytes_per_call = bytes_per_call
      # The wait the client was given (no wait on a client of the testing kit).
      @sleep = sleep || client.method(:pause)
      @now = now || -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
    end

    def inspect = "#<Newsman::SubscriberImporter lines_per_call=#{@lines_per_call} bytes_per_call=#{@bytes_per_call}>"

    # Sends the subscribers to NewsMAN, which imports them in the background.
    #
    #   import_ids = importer.import(
    #     1000,
    #     [{ "email" => "ana@example.org", "firstname" => "Ana", "city" => "Cluj" }],
    #     segments: [7, "tag_vip"]
    #   )
    #
    # The subscribers are read one at a time and sent in several calls when they do not fit in
    # one, so an Enumerator or a database cursor of any length can be given.
    #
    # @param list_id [Integer, String] the list to import into
    # @param subscribers [Enumerable<Hash>] one Hash per subscriber (String or Symbol keys):
    #   "email" is required; firstname, lastname and ip are standard fields; any other key is
    #   saved as a property of the subscriber. Anything with an each method.
    # @param segments [Array<Integer, String>, nil] segment ids to add the subscribers to; a tag
    #   is set with the "tag_" prefix, for example "tag_vip"
    # @param delay_seconds [Integer] start the imports after this many seconds; 0 for now
    # @return [Array<String>] the ids of the imports NewsMAN queued, for #wait_until_done or
    #   +client.import.status+
    # @raise [InvalidArgumentError] when a subscriber has no email or cannot be encoded, and
    #   nothing was sent yet
    # @raise [Newsman::Error] when the first call fails
    # @raise [ImportInterruptedError] when anything fails after earlier calls went through: it
    #   carries the ids of the imports already queued, and its #cause is what failed
    def import(list_id, subscribers, segments: nil, delay_seconds: 0)
      unless delay_seconds.is_a?(Integer) && delay_seconds >= 0
        raise InvalidArgumentError, "The delay must be a whole number of seconds, zero or more."
      end

      chosen = read_segments(segments)
      unless subscribers.respond_to?(:each) && !subscribers.is_a?(Hash) && !subscribers.is_a?(String)
        raise InvalidArgumentError, "The subscribers must be an Array, an Enumerator or anything else with an each " \
                                    "method."
      end

      import_ids = []
      lines = []
      size = BODY_OVERHEAD
      row = 0
      sent = 0
      begin
        subscribers.each do |subscriber|
          row += 1
          line, length = encode_line(subscriber, row)
          if !lines.empty? && (lines.length >= @lines_per_call || size + length > @bytes_per_call)
            queue(list_id, chosen, delay_seconds, lines, import_ids)
            sent += lines.length
            lines = []
            size = BODY_OVERHEAD
          end
          lines << line
          size += length
        end
        queue(list_id, chosen, delay_seconds, lines, import_ids) unless lines.empty?
      rescue StandardError => e
        # Whatever stopped it (a bad row, a failed call, the source of the rows): the imports
        # already queued must not be lost with it.
        raise if sent.zero?

        raise ImportInterruptedError.new(import_ids, sent, e)
      end
      import_ids
    end

    # Asks for the status of the imports until all are finished or failed, or time is up.
    #
    #   statuses = importer.wait_until_done(import_ids, timeout: 1800)
    #   statuses.each { |import_id, status| puts import_id, status["status"] }
    #
    # @param import_ids [Array<String>] the ids #import returned
    # @param timeout [Numeric] seconds to wait at most. Default 600 (ten minutes).
    # @param interval [Numeric] seconds between two rounds of status calls. Default 5.
    # @return [Hash{String => Hash}] import id => the last status NewsMAN reported. Check
    #   "status" yourself (or use ::all_finished?) when the time may have run out.
    # @raise [Newsman::Error] when a status call fails
    def wait_until_done(import_ids, timeout: 600, interval: 5)
      if import_ids.is_a?(String) || import_ids.is_a?(Hash) || !import_ids.respond_to?(:each)
        raise InvalidArgumentError, "The import ids must be a list of import ids."
      end

      statuses = {}
      pending = import_ids.to_a.uniq
      deadline = @now.call + timeout
      loop do
        still = []
        pending.each do |import_id|
          answer = @client.call("import.status", import_id: import_id)
          status = case answer
                   when Hash then answer.dup
                   when String then { "status" => answer }
                   else {}
                   end
          statuses[import_id] = status
          still << import_id unless DONE.include?(status["status"])
        end
        pending = still
        break if pending.empty? || @now.call + interval > deadline

        @sleep.call(interval)
      end
      statuses
    end

    private

    # One import call; the ids NewsMAN answers with are added to import_ids.
    def queue(list_id, segments, delay_seconds, lines, import_ids)
      params = { "list_id" => list_id, "segments" => segments, "json_lines" => lines.join("\n") }
      result = if delay_seconds.positive?
                 @client.call("import.schedulejsonl", params.merge("delay" => delay_seconds))
               else
                 @client.call("import.jsonl", params)
               end
      (result.is_a?(Array) ? result : [result]).each do |import_id|
        import_ids << import_id if import_id.is_a?(String) && !import_id.empty? && !import_ids.include?(import_id)
      end
    end

    def read_segments(segments)
      return nil if segments.nil?
      if segments.is_a?(String) || segments.is_a?(Hash) || !segments.respond_to?(:to_a)
        raise InvalidArgumentError, SEGMENTS_MESSAGE
      end

      chosen = segments.to_a
      chosen.empty? ? nil : chosen
    rescue TypeError, NoMethodError
      raise InvalidArgumentError, SEGMENTS_MESSAGE
    end

    # The JSON line of one subscriber, and the bytes it takes in the request body: the lines
    # travel inside one JSON text, where every quote and backslash of a line is escaped, and so
    # is the line break after it.
    def encode_line(subscriber, row)
      raise InvalidArgumentError, "Subscriber #{row} must be a Hash." unless subscriber.is_a?(Hash)

      email = subscriber.key?("email") ? subscriber["email"] : subscriber[:email]
      raise InvalidArgumentError, "Subscriber #{row} has no email." unless email.is_a?(String) && !trim(email).empty?

      begin
        line = Encoding.to_json(subscriber.reject { |_, value| value.equal?(NOT_GIVEN) })
        # The line between its quotes, plus the two bytes of the escaped line break.
        length = Encoding.to_json(line).bytesize - 2 + 2
      rescue InvalidArgumentError => e
        detail = e.message.sub(/\AThe parameters cannot be (encoded as JSON|sent): /, "").delete_suffix(".")
        raise InvalidArgumentError, "Subscriber #{row} cannot be encoded as JSON: #{detail}."
      end
      [line, length]
    end

    def trim(text)
      text.valid_encoding? ? text.gsub(TRIM, "") : text
    end
  end
end
