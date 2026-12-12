# frozen_string_literal: true

require_relative "errors"
require_relative "client"
require_relative "js_text"

module Newsman
  # An email turned into the parameters of the API: what Email.build returns.
  #
  # @!attribute [r] operation
  #   @return [String] "transactional.messageSend", or "transactional.messageSendTemplate" for a
  #     stored template
  # @!attribute [r] message
  #   @return [Hash{String => Object}] the "message" parameter
  # @!attribute [r] recipients
  #   @return [Array<Hash{String => Object}>] the "recipients" parameter: one "email" and "name"
  #     per recipient, with "params" when the recipient has values of their own
  # @!attribute [r] params
  #   @return [Hash, nil] the "params" parameter: the values shared by all recipients, or nil
  #     when there are none
  BuiltEmail = Data.define(:operation, :message, :recipients, :params)

  # A transactional email as a plain Hash, sent with TransactionalMailer.
  #
  #   mailer = Newsman::TransactionalMailer.new(client, list_id: 12345)
  #   mailer.send_email(
  #     from: { email: "shop@example.org", name: "My Shop" },
  #     to: { email: "john@example.org", name: "John", params: { order: "1042" } },
  #     subject: "Your order {{order}}",
  #     html: "<p>Thank you for order {{order}}.</p>",
  #     template_engine: "handlebars"
  #   )
  #
  # The keys of the email (String or Symbol keys):
  # - +from+ (needed): the sender, an address or a Hash with "email" and "name";
  # - +to+ (needed): one recipient or an Array of them, each an address or a Hash with "email",
  #   "name" and "params" (values for this recipient only). Each gets their own copy;
  # - +subject+ (needed);
  # - the body: +html+ and/or +text+, or the id of a template stored in NewsMAN: +template+, or
  #   +html_template+ and +text_template+;
  # - +template_engine+: the engine that fills the placeholders, for example "handlebars";
  # - +params+: the values shared by all recipients;
  # - +headers+: extra headers, name => value;
  # - +reply_to+: the address the answers go to;
  # - +cc+: people in Cc, at most 50. Every copy shows them in its Cc header, and they get a copy
  #   of their own with the copy of each recipient: with two recipients, two copies (see
  #   Email.to_and_cc);
  # - +bcc+: addresses that get a hidden copy of every message;
  # - +attachments+: files, each a Hash with "name" and "content" (a String: binary, or text sent
  #   as UTF-8) or "base64" (already encoded), and "content_type" (default
  #   "application/octet-stream"). See Email.attachment_from_file;
  # - +images+: images the HTML shows with <img src="cid:logo">, each a Hash with "cid",
  #   "content" or "base64", "content_type" and "name" (default: the cid).
  #
  # A key that is left out, nil or NOT_GIVEN is not set. An address can also be an object with
  # +address+ and +display_name+ (Mail::Address of the mail gem).
  module Email
    # The most people in Cc that NewsMAN takes.
    MAX_CC = 50

    # The characters a header name may hold (RFC 9110 "token").
    HEADER_NAME = /\A[A-Za-z0-9!#$%&'*+.^_`|~-]+\z/
    CONTENT_ID = /\A[A-Za-z0-9._-]+\z/
    BASE64 = %r{\A[A-Za-z0-9+/]*={0,2}\z}
    # The white space JavaScript knows, so the same base64 text is read the same in every SDK.
    SPACES = /[#{JSText::SPACE}]+/
    # What no part of an address may hold: white space, control characters, and the characters
    # that would start a second address or a display name.
    NOT_IN_ADDRESS = /[[:space:]\u{FEFF}]|\p{Cc}/
    ADDRESS = /\A[^@<>,;"]+@[^@<>,;"]+\.[^@<>,;"]+\z/
    # What ends a line in a mail header, and the character that ends a text for many programs.
    LINE_ENDS = ["\r", "\n", "\0"].freeze
    NO_ADDRESS = "The email address is not valid."
    private_constant :HEADER_NAME, :CONTENT_ID, :BASE64, :SPACES, :NOT_IN_ADDRESS, :ADDRESS,
                     :LINE_ENDS, :NO_ADDRESS

    module_function

    # Checks an email and turns it into the parameters of the API: those of
    # transactional.messageSend, or of messageSendTemplate when the email names a stored
    # template. TransactionalMailer#send_email calls it; use it directly to see what would be
    # sent.
    #
    #   built = Newsman::Email.build(from: "shop@example.org", to: "john@example.org",
    #                                subject: "Hello", text: "Thank you")
    #   built.operation  # "transactional.messageSend"
    #   built.message    # {"from_name" => "", "from_email" => "shop@example.org", ...}
    #   built.recipients # [{"email" => "john@example.org", "name" => ""}]
    #
    # @param email [Hash] the message (see Email)
    # @return [BuiltEmail]
    # @raise [InvalidArgumentError] when the sender, a recipient, the subject or the body is
    #   missing or not valid
    def build(email)
      raise InvalidArgumentError, "The email must be a Hash." unless email.is_a?(Hash)

      sender = person(value(email, "from"))
      raise InvalidArgumentError, 'The email has no sender: set "from".' if sender.nil? || blank?(value(sender,
                                                                                                        "email"))

      subject = value(email, "subject")
      raise InvalidArgumentError, 'The email has no subject: set "subject".' if blank?(subject)

      message = {
        "from_name" => line(value(sender, "name", ""), "The sender name"),
        "from_email" => address(value(sender, "email")),
        "subject" => line(subject, "The subject")
      }

      html = value(email, "html")
      text = value(email, "text")
      templates = { "template_id" => value(email, "template"), "html_template_id" => value(email, "html_template"),
                    "text_template_id" => value(email, "text_template") }.compact
      stored = !templates.empty?
      if stored
        raise InvalidArgumentError, "The email has both a stored template and a body: keep one." if html || text

        message.update(templates)
      else
        raise InvalidArgumentError, 'The email has no body: set "html", "text" or "template".' if html.nil? && text.nil?

        message["html"] = html unless html.nil?
        message["text"] = text unless text.nil?
      end

      template_engine = value(email, "template_engine")
      message["template_engine"] = template_engine unless template_engine.nil?

      cc = {}
      one_or_several(value(email, "cc")).each do |entry|
        found = person(entry)
        raise InvalidArgumentError, NO_ADDRESS if found.nil?

        built = { "email" => address(value(found, "email")), "name" => line(value(found, "name", ""), "The Cc name") }
        # One entry per address, in the place of its first, with the last name given.
        cc[built["email"].downcase] = built
      end
      raise InvalidArgumentError, "An email may have at most #{MAX_CC} people in Cc." if cc.length > MAX_CC

      message["cc"] = cc.values unless cc.empty?

      bcc = one_or_several(value(email, "bcc"))
      message["bcc"] = bcc.map { |entry| address(entry) }.uniq unless bcc.empty?

      reply_to = value(email, "reply_to")
      unless reply_to.nil?
        found = person(reply_to)
        raise InvalidArgumentError, NO_ADDRESS if found.nil?

        message["replyto_email"] = address(value(found, "email"))
        reply_name = line(value(found, "name", ""), "The reply-to name")
        message["replyto_name"] = reply_name unless reply_name.empty?
      end

      headers = header_list(value(email, "headers", {}), !reply_to.nil?)
      # NewsMAN takes the headers as a list of name and value, not as a map.
      message["headers"] = headers unless headers.empty?

      images = files(email, "images", "An image")
      message["images"] = images.map { |image| image(image) } unless images.empty?
      attachments = files(email, "attachments", "An attachment")
      message["attachments"] = attachments.map { |attachment| file(attachment) } unless attachments.empty?

      to = one_or_several(value(email, "to"))
      raise InvalidArgumentError, 'The email has no recipient: set "to".' if to.empty?

      BuiltEmail.new(
        operation: stored ? "transactional.messageSendTemplate" : "transactional.messageSend",
        message: message,
        recipients: to.map { |entry| recipient(entry) },
        params: params(value(email, "params"), "The params of the email")
      )
    end

    # The recipients and the people in Cc of a message written for an ordinary mail server, the
    # way NewsMAN can deliver them: with one recipient the people in Cc are a real Cc; with
    # several recipients (or none) they are recipients too, each with a copy of their own, so
    # that nobody gets the message twice.
    #
    #   mailer.send_email(from: sender, subject: "Hi", text: "Hi", **Newsman::Email.to_and_cc(to, cc))
    #
    # @param recipients [Array] the recipients
    # @param copies [Array] the people in Cc
    # @return [Hash{Symbol => Array}] the +to+ of an email, and its +cc+ when there is one
    def to_and_cc(recipients, copies = [])
      recipients = Array(recipients)
      copies = Array(copies)
      return { to: recipients.dup, cc: copies.dup } if recipients.length == 1 && !copies.empty?

      { to: recipients + copies }
    end

    # An attachment of a transactional email, read from a file on disk.
    #
    #   mailer.send_email(
    #     **email,
    #     attachments: [Newsman::Email.attachment_from_file("/path/invoice.pdf", content_type: "application/pdf")]
    #   )
    #
    # @param path [String, Pathname] where the file is
    # @param name [String, nil] the file name the recipient sees; default the name of the file
    # @param content_type [String, nil] what the file is, for example "application/pdf"; default
    #   "application/octet-stream"
    # @return [Hash{Symbol => String}] +name+, +content+ (binary) and +content_type+
    # @raise [InvalidArgumentError] when the file cannot be read
    def attachment_from_file(path, name: nil, content_type: nil)
      location = path.respond_to?(:to_path) ? path.to_path : path
      raise InvalidArgumentError, "The path of the file must be a String or a Pathname." unless location.is_a?(String)

      content = begin
        File.binread(location)
      rescue SystemCallError, IOError, ::ArgumentError
        raise InvalidArgumentError, "The file #{location} cannot be read."
      end
      { name: name.nil? ? File.basename(location) : name, content: content,
        content_type: content_type.nil? ? "application/octet-stream" : content_type }
    end

    # What a key holds; the default when it is left out, nil or NOT_GIVEN. String or Symbol keys.
    # @api private
    def value(source, key, default = nil)
      found = source.key?(key) ? source[key] : source[key.to_sym]
      found.nil? || found.equal?(NOT_GIVEN) ? default : found
    end

    # An address given as text, as a Hash or as an address object, as a Hash; nil for anything
    # else.
    # @api private
    def person(value)
      case value
      when String then { "email" => value }
      when Hash then value
      else
        if value.respond_to?(:address) && value.respond_to?(:display_name)
          { "email" => value.address, "name" => value.display_name.to_s }
        end
      end
    end

    def one_or_several(value)
      case value
      when nil then []
      when Array then value
      else [value]
      end
    end

    def blank?(value) = value.nil? || value == ""

    def address(value)
      value = value.address if !value.is_a?(String) && value.respond_to?(:address)
      raise InvalidArgumentError, NO_ADDRESS unless JSText.valid_text?(value)

      trimmed = JSText.trim(value)
      raise InvalidArgumentError, NO_ADDRESS unless ADDRESS.match?(trimmed) && !NOT_IN_ADDRESS.match?(trimmed)

      trimmed
    end

    def line(value, what)
      unless value.is_a?(String) && LINE_ENDS.none? { |ending| value.b.include?(ending) }
        raise InvalidArgumentError, "#{what} must be a single line."
      end

      value
    end

    # A number or a boolean as the text the other NewsMAN SDKs send for it.
    def text_of(value)
      case value
      when true, false then value.to_s
      when Integer, Float then JSText.number_text(value)
      else value
      end
    end

    def header_list(extra, has_reply_to)
      raise InvalidArgumentError, "The headers must be a Hash of header name => value." unless extra.is_a?(Hash)

      headers = {}
      extra.each do |name, value|
        name = name.to_s if name.is_a?(Symbol)
        unless name.is_a?(String) && HEADER_NAME.match?(name)
          raise InvalidArgumentError,
                "The header name is not valid."
        end
        # The reply_to of the email replaces a Reply-To header given by hand.
        next if has_reply_to && name.casecmp?("reply-to")

        headers[name] = line(text_of(value), "The header value")
      end
      headers.map { |name, value| { "name" => name, "value" => value } }
    end

    def recipient(entry)
      found = person(entry) || {}
      built = { "email" => address(value(found, "email")),
                "name" => line(value(found, "name", ""), "The recipient name") }
      own = params(value(found, "params"), "The params of a recipient")
      built["params"] = own unless own.nil?
      built
    end

    # The values for the placeholders, or nil when there are none.
    def params(value, what)
      return nil if value.nil?
      raise InvalidArgumentError, "#{what} must be a Hash of name => value." unless value.is_a?(Hash)

      value.empty? ? nil : value
    end

    def files(email, key, what)
      found = value(email, key, [])
      raise InvalidArgumentError, "\"#{key}\" must be an Array." unless found.is_a?(Array)

      found.each { |entry| raise InvalidArgumentError, "#{what} must be a Hash." unless entry.is_a?(Hash) }
      found
    end

    def image(image)
      cid = value(image, "cid")
      unless cid.is_a?(String) && CONTENT_ID.match?(cid)
        raise InvalidArgumentError, "The content id of an image may hold letters, digits, dots, dashes and " \
                                    "underscores only."
      end

      encoded = file(image, value(image, "name", cid))
      { "name" => encoded["name"], "cid" => cid, "content_type" => encoded["content_type"],
        "content" => encoded["content"] }
    end

    def file(source, name = value(source, "name"))
      raise InvalidArgumentError, "The file needs a name." unless name.is_a?(String) && !JSText.trim(name).empty?

      encoded = value(source, "base64")
      content = value(source, "content")
      text = if encoded.is_a?(String)
               plain = JSText.utf8(encoded).gsub(SPACES, "")
               raise InvalidArgumentError, "The file #{name} is not valid base64." unless BASE64.match?(plain)

               plain
             elsif !content.nil?
               to_base64(content, name)
             else
               raise InvalidArgumentError, "The file #{name} has no content."
             end
      { "name" => line(name, "The file name"),
        "content_type" => line(value(source, "content_type", "application/octet-stream"), "The content type"),
        "content" => text }
    end

    # A binary String is sent as it is; text is sent as UTF-8.
    def to_base64(content, name)
      raise InvalidArgumentError, "The content of the file #{name} must be a String." unless content.is_a?(String)

      data = if content.encoding == ::Encoding::BINARY
               content
             else
               unless content.valid_encoding?
                 raise InvalidArgumentError,
                       "The content of the file #{name} is not valid Unicode text."
               end

               begin
                 content.encode(::Encoding::UTF_8).b
               rescue ::EncodingError
                 raise InvalidArgumentError, "The content of the file #{name} is not valid Unicode text."
               end
             end
      [data].pack("m0")
    end

    private_class_method :one_or_several, :blank?, :address, :line, :text_of, :header_list,
                         :recipient, :params, :files, :image, :file, :to_base64
  end
end
