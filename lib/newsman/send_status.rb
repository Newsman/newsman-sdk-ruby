# frozen_string_literal: true

require "json"
require_relative "js_text"

module Newsman
  # What a transactional history entry (transactional.emailHistory) records.
  module TransactionalAction
    # NewsMAN handed the message to the recipient's mail server.
    SEND = "send"
    # The recipient opened the message.
    VIEW = "view"
    # The recipient clicked a link in the message.
    CLICK = "click"
    # The recipient's mail server gave the message back.
    BOUNCE = "bounce"
    # NewsMAN did not send the message, for example a sender on a domain the SMTP account may
    # not use.
    REJECT = "reject"
  end

  # How far a transactional message got: the values of SendStatus#state.
  module SendState
    # The history has nothing about the message (yet): ask again a little later.
    PENDING = "pending"
    # NewsMAN handed the message to the recipient's mail server.
    SENT = "sent"
    # The recipient opened the message.
    VIEWED = "viewed"
    # The recipient clicked a link in the message.
    CLICKED = "clicked"
    # The recipient's mail server gave the message back.
    BOUNCED = "bounced"
    # NewsMAN did not send the message.
    REJECTED = "rejected"
  end

  # What became of a transactional message for one recipient. The answer to a send says only
  # "queued"; this says what happened after:
  #
  #   status = mailer.status_of(result) # result is one item of what send_email returned
  #   if status.failed?
  #     # status.state is "rejected" or "bounced", status.reason says why
  #   end
  #
  # The state is the furthest point the message reached: a message that was sent and then opened
  # is "viewed". A status cannot be changed.
  class SendStatus
    # The furthest point first: the state of a message is the first of these its history has.
    STATES = [
      [TransactionalAction::REJECT, SendState::REJECTED],
      [TransactionalAction::BOUNCE, SendState::BOUNCED],
      [TransactionalAction::CLICK, SendState::CLICKED],
      [TransactionalAction::VIEW, SendState::VIEWED],
      [TransactionalAction::SEND, SendState::SENT]
    ].freeze
    TIME_BASED_ID = /\A([0-9a-f]{8})-([0-9a-f]{4})-1([0-9a-f]{3})-[0-9a-f]{4}-[0-9a-f]{12}\z/i
    # 100-nanosecond steps from 1582-10-15, where a time-based id starts counting, to 1970.
    STEPS_TO_UNIX_TIME = 122_192_928_000_000_000
    private_constant :STATES, :TIME_BASED_ID, :STEPS_TO_UNIX_TIME

    # The moment a send id was made, in seconds since 1970 (cut towards zero), or nil when it
    # carries none. NewsMAN's send ids are time-based UUIDs (version 1).
    #
    # @api private
    # @param send_id [String]
    # @return [Integer, nil]
    def self.time_of_send_id(send_id)
      part = TIME_BASED_ID.match(send_id.to_s)
      return nil unless part

      steps = "#{part[3]}#{part[2]}#{part[1]}".to_i(16) - STEPS_TO_UNIX_TIME
      seconds = steps.abs / 10_000_000
      steps.negative? ? -seconds : seconds
    end

    # @return [String] the id NewsMAN answered the send with
    attr_reader :send_id
    # @return [String] the address of the recipient
    attr_reader :email
    # @return [Array<Hash>] the history entries of the message, newest first, as NewsMAN gave them
    attr_reader :events

    # @param send_id [String] the id NewsMAN answered the send with
    # @param email [String] the address of the recipient
    # @param events [Array<Hash>] the history entries of the message, newest first
    def initialize(send_id, email, events)
      @send_id = send_id
      @email = email
      @events = Array(events).dup.freeze
      freeze
    end

    # @return [String] one of SendState
    def state
      STATES.each { |action, state| return state if has?(action) }
      SendState::PENDING
    end

    # @return [Boolean] true when the history has nothing about the message (yet)
    def pending? = state == SendState::PENDING

    # @return [Boolean] true when NewsMAN handed the message to the recipient's mail server,
    #   whatever came after: it stays true for a message that was opened, or given back
    def sent? = has?(TransactionalAction::SEND)

    # @return [Boolean] true when the recipient opened the message
    def viewed? = has?(TransactionalAction::VIEW)

    # @return [Boolean] true when the recipient's mail server gave the message back
    def bounced? = has?(TransactionalAction::BOUNCE)

    # @return [Boolean] true when NewsMAN did not send the message
    def rejected? = has?(TransactionalAction::REJECT)

    # @return [Boolean] true when the message did not reach the recipient: rejected by NewsMAN
    #   or given back
    def failed? = rejected? || bounced?

    # @return [String] why the message was rejected or given back; empty when it was not
    def reason
      [TransactionalAction::REJECT, TransactionalAction::BOUNCE].each do |action|
        event = @events.find { |entry| action_of(entry) == action }
        next unless event

        found = meta_text(event, "reason")
        return found.empty? ? meta_text(event, "bounce_error_message") : found
      end
      ""
    end

    # True when the history has an entry with this action.
    #
    #   status.has?(Newsman::TransactionalAction::VIEW)
    #
    # @param action [String] one of TransactionalAction, or another action NewsMAN records
    # @return [Boolean]
    def has?(action) = @events.any? { |entry| action_of(entry) == action }

    # The status as a plain Hash, for a log or a JSON answer.
    #
    # @return [Hash{String => Object}] "send_id", "email", "state", "reason" and "events"
    def to_h
      { "send_id" => send_id, "email" => email, "state" => state, "reason" => reason, "events" => events.dup }
    end

    # @return [String] the status as JSON
    def to_json(*) = to_h.to_json(*)

    def inspect
      "#<Newsman::SendStatus send_id=#{send_id.inspect} email=#{email.inspect} state=#{state.inspect} " \
        "events=#{events.length}>"
    end
    alias to_s inspect

    private

    def action_of(event) = event.is_a?(Hash) ? event["action"] : nil

    def meta_text(event, key)
      data = event.is_a?(Hash) ? event["data"] : nil
      meta = data.is_a?(Hash) ? data["meta"] : nil
      value = meta.is_a?(Hash) ? meta[key] : nil
      case value
      when String then value
      when Integer, Float then JSText.number_text(value)
      else ""
      end
    end
  end
end
