# frozen_string_literal: true

require_relative "errors"
require_relative "client"
require_relative "paging"
require_relative "js_text"
require_relative "email"
require_relative "send_status"

module Newsman
  # Sends transactional emails through the NewsMAN HTTP API.
  #
  #   mailer = Newsman::TransactionalMailer.new(client, list_id: 12345)
  #   results = mailer.send_email(
  #     from: "shop@example.org",
  #     to: "john@example.org",
  #     subject: "Your order",
  #     html: "<p>Thank you.</p>"
  #   )
  #
  # The timeout and the retries are those of the client; for other ones give the mailer a copy
  # of the client: +TransactionalMailer.new(client.with(timeout: 120), list_id: 12345)+. A mailer
  # is safe for use by many threads at once.
  class TransactionalMailer
    # How many history entries of a recipient #status reads at most.
    STATUS_HISTORY_LIMIT = 1000
    STATUS_PAGE_SIZE = 100
    # A reject is recorded without the send id, about a second after the send. It is taken as
    # this send's when it falls between these seconds before and after the time of the send.
    REJECT_BEFORE = 2
    REJECT_AFTER = 30
    private_constant :STATUS_HISTORY_LIMIT, :STATUS_PAGE_SIZE, :REJECT_BEFORE, :REJECT_AFTER

    # @return [Integer, String] the list from which NewsMAN identifies the SMTP account
    attr_reader :list_id
    # @return [String, nil] the SMTP account the mailer sends through, or nil for the one of the list
    attr_reader :account_id

    # @param client [Client] the client the calls are made with
    # @param list_id [Integer, String] the list from which NewsMAN identifies the SMTP account
    # @param account_id [String, nil] a specific SMTP account to send through, when the list has
    #   several (the ID shown with the SMTP settings in NewsMAN)
    # @raise [InvalidArgumentError] when the client is not a Newsman::Client or the list is missing
    def initialize(client, list_id:, account_id: nil)
      raise InvalidArgumentError, "TransactionalMailer needs a Newsman::Client." unless client.is_a?(Client)
      unless list_id.is_a?(Integer) || (list_id.is_a?(String) && !list_id.empty?)
        raise InvalidArgumentError, "The mailer needs the list that owns the SMTP account: list_id."
      end

      @client = client
      @list_id = list_id
      @account_id = account_id.equal?(NOT_GIVEN) ? nil : account_id
      freeze
    end

    # Checks an email given as a Hash and sends it. An email that names a stored template
    # (template, html_template, text_template) goes through transactional.messageSendTemplate,
    # any other through messageSend.
    #
    #   results = mailer.send_email(
    #     from: { email: "shop@example.org", name: "My Shop" },
    #     to: ["john@example.org", { email: "ana@example.org", name: "Ana" }],
    #     subject: "Your order",
    #     html: "<p>Thank you.</p>"
    #   )
    #   results.each { |result| result["email"]; result["status"]; result["send_id"] }
    #
    # @param email [Hash] the message, see Email
    # @return [Array<Hash>] one result per recipient. "queued" means NewsMAN took the message,
    #   not that it was delivered: see #status_of
    # @raise [InvalidArgumentError] when the email is incomplete; nothing is sent
    # @raise [Newsman::Error] when the call fails
    def send_email(email = nil, **keys)
      given = if email.nil? then keys
              elsif keys.empty? || !email.is_a?(Hash) then email
              else email.merge(keys)
              end
      built = Email.build(given)
      results(@client.call(built.operation, call_params("message" => built.message,
                                                        "recipients" => built.recipients,
                                                        "params" => built.params)))
    end

    # Sends a message that is already MIME encoded (headers and body) through
    # transactional.messageSendRaw, byte for byte.
    #
    #   mailer.send_raw("From: shop@example.org\r\nSubject: Hello\r\n\r\nThank you", ["john@example.org"])
    #
    # NewsMAN takes the recipients of a MIME message as plain addresses. With the
    # {"email", "name"} form of the other send operations it answers "queued" and delivers
    # nothing, so Hashes given here are reduced to their address.
    #
    # @param mime_message [String] the whole message: its headers, an empty line, its body
    # @param recipients [String, Hash, Array] who gets it: addresses, or Hashes with "email"
    # @return [Array<Hash>] one result per recipient
    # @raise [InvalidArgumentError] when there is no recipient, or one has no address; nothing
    #   is sent
    # @raise [Newsman::Error] when the call fails
    def send_raw(mime_message, recipients)
      unless mime_message.is_a?(String)
        raise InvalidArgumentError, "The MIME message must be a String. For a Mail::Message use send_message."
      end

      addresses = plain_addresses(recipients)
      raise InvalidArgumentError, "The message has no recipient." if addresses.empty?

      results(@client.call("transactional.messageSendRaw",
                           call_params("mime_message" => mime_message, "recipients" => addresses)))
    end

    # Sends a message made with a mail library: a Mail::Message of the mail gem (what Action
    # Mailer builds), or any object with an +encoded+ method that gives the MIME text.
    #
    #   message = Mail.new do
    #     from "My Shop <shop@example.org>"
    #     to "John <john@example.org>"
    #     subject "Your order"
    #     body "Thank you."
    #   end
    #   mailer.send_message(message)
    #
    # The message goes to NewsMAN as MIME text, through transactional.messageSendRaw. It is sent
    # to the recipients given, or else to its +destinations+ (the addresses of its To, Cc and Bcc
    # headers), each once. Its Bcc and Resent-Bcc headers are left out of what is sent, so the
    # other recipients do not see the hidden ones. The mail gem adds the Date and Message-ID
    # headers to the message when it writes it, as a delivery does.
    #
    # @param message [#encoded] the message
    # @param recipients [String, Hash, Array, nil] who gets it, in place of the addresses of the
    #   message
    # @return [Array<Hash>] one result per recipient
    # @raise [InvalidArgumentError] when the message has no recipient or cannot be written as
    #   MIME text; nothing is sent
    # @raise [Newsman::Error] when the call fails
    def send_message(message, recipients: nil)
      if message.is_a?(Hash) || message.is_a?(String) || !message.respond_to?(:encoded)
        raise InvalidArgumentError, "The message must be a Mail::Message (an object with an encoded method). " \
                                    "For a message as a Hash use send_email."
      end

      if recipients.nil?
        recipients = destinations_of(message)
        if recipients.empty?
          raise InvalidArgumentError, "The message has no recipient: set its To, Cc or Bcc header, or pass recipients."
        end
      end
      addresses = plain_addresses(recipients)
      raise InvalidArgumentError, "The message has no recipient." if addresses.empty?

      results(@client.call("transactional.messageSendRaw",
                           call_params("mime_message" => mime_text(message), "recipients" => addresses)))
    end

    # What became of a message for one recipient: sent, viewed, bounced, rejected, or nothing
    # known yet. The answer to a send says only "queued"; this reads the history.
    #
    #   mailer.send_email(email).each { |result| status = mailer.status_of(result) }
    #
    # NewsMAN writes the history a moment after the send (about a second, in what was seen), so a
    # status asked at once is usually pending.
    #
    # @param result [Hash] one item of what a send returned
    # @return [SendStatus]
    # @raise [InvalidArgumentError] when the result has no send id (the recipient was refused)
    #   or no address
    # @raise [Newsman::Error] when a call fails
    def status_of(result)
      given = result.is_a?(Hash) ? result : {}
      status(Email.value(given, "send_id", ""), Email.value(given, "email", ""))
    end

    # The same as #status_of, from a send id and the recipient's address, for a send made
    # earlier:
    #
    #   status = mailer.status("d28a6e4a-f0e7-11f1-b74a-f779be742060", "john@example.org")
    #   status.state # "viewed"
    #
    # A message NewsMAN rejected is recorded without its send id. Such an entry is taken as this
    # send's when it is for the same recipient and from the moment of the send, which is read
    # from the send id (NewsMAN's ids carry their time). Two messages to one recipient within half
    # a minute, both rejected, cannot be told apart.
    #
    # @param send_id [String] the id NewsMAN answered the send with
    # @param email [String] the address of the recipient
    # @return [SendStatus]
    # @raise [InvalidArgumentError] when the send id or the address is empty
    # @raise [Newsman::Error] when a call fails
    def status(send_id, email)
      id = send_id.is_a?(String) ? JSText.trim(send_id) : ""
      recipient = email.is_a?(String) ? JSText.trim(email) : ""
      raise InvalidArgumentError, "The status needs the send id NewsMAN answered the send with." if id.empty?
      raise InvalidArgumentError, "The status needs the email address of the recipient." if recipient.empty?

      sent_at = SendStatus.time_of_send_id(id)
      own = []
      rejects = []
      read = 0
      history = @client.paginate("transactional.emailHistory", call_params("email" => recipient),
                                 page_size: STATUS_PAGE_SIZE)
      history.each do |entry|
        event = entry.is_a?(Hash) ? entry : {}
        timestamp = seconds(event["timestamp"])
        break if sent_at && timestamp < sent_at - REJECT_BEFORE

        data = event["data"]
        event_send_id = data.is_a?(Hash) ? data["send_id"] : nil
        event_send_id = "" unless event_send_id.is_a?(String)
        if event_send_id.casecmp?(id)
          own << event
        elsif sent_at && event_send_id.empty? && event["action"] == TransactionalAction::REJECT &&
              timestamp <= sent_at + REJECT_AFTER
          rejects << event
        end
        read += 1
        break if read >= STATUS_HISTORY_LIMIT
      end

      # An entry that carries the send id is certain; a reject matched by time is not, so it
      # counts only when the message left no entry of its own.
      SendStatus.new(id, recipient, own.empty? ? rejects : own)
    end

    def inspect = "#<Newsman::TransactionalMailer list_id=#{list_id.inspect} account_id=#{account_id.inspect}>"
    alias to_s inspect

    private

    # The parameters of a call: the list first, the SMTP account last when there is one.
    def call_params(more)
      params = { "list_id" => @list_id }.merge(more)
      params["account_id"] = @account_id unless @account_id.nil?
      params
    end

    # The answer of a send as a list of results; what is not a result is left out.
    def results(answer) = answer.is_a?(Array) ? answer.grep(Hash) : []

    # The recipients of a MIME message as NewsMAN takes them: plain addresses.
    def plain_addresses(recipients)
      recipients = [recipients] if recipients.is_a?(String) || recipients.is_a?(Hash) || Email.person(recipients)
      raise InvalidArgumentError, "The message has no recipient." unless recipients.is_a?(Enumerable)

      recipients.map do |recipient|
        address = Email.value(Email.person(recipient) || {}, "email")
        unless address.is_a?(String) && !JSText.trim(address).empty?
          raise InvalidArgumentError, "A recipient of the message has no email address."
        end

        JSText.trim(address)
      end
    end

    def destinations_of(message)
      return [] unless message.respond_to?(:destinations)

      Array(message.destinations).compact.map(&:to_s).reject(&:empty?).uniq
    end

    # The MIME text of a message, without its Bcc and Resent-Bcc header fields.
    def mime_text(message)
      text = begin
        message.encoded
      rescue StandardError => e
        raise InvalidArgumentError, "The message cannot be written as MIME text: #{e.message}."
      end
      unless JSText.valid_text?(text)
        raise InvalidArgumentError, "The message cannot be written as MIME text: it is not text. Encode its " \
                                    "parts that are not ASCII (base64 or quoted-printable)."
      end

      without_hidden_recipients(text)
    end

    # Cuts the header into its fields (a folded line belongs to the field before it) and leaves
    # out the hidden ones; the body is kept as it is.
    def without_hidden_recipients(text)
      out = +""
      hidden = false
      position = 0
      while position < text.length
        ending = text.index("\n", position)
        line = ending ? text[position..ending] : text[position..]
        break if line.chomp.empty? # the empty line that ends the header

        hidden = line.match?(/\A(?:resent-)?bcc[ \t]*:/i) unless line.start_with?(" ", "\t")
        out << line unless hidden
        position += line.length
      end
      out << text[position..]
    end

    # A timestamp of the history as a number: 0 when it is missing or blank, NaN when it is not
    # a number.
    def seconds(value)
      case value
      when Integer, Float then value.to_f
      when nil then 0.0
      when String
        return 0.0 if JSText.trim(value).empty?

        JSText.to_number(value)&.to_f || Float::NAN
      else Float::NAN
      end
    end
  end
end
