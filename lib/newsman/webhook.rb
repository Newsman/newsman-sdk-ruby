# frozen_string_literal: true

require "json"
require_relative "errors"
require_relative "js_text"

module Newsman
  # Reads the events NewsMAN posts to a webhook.
  #
  # NewsMAN sends a form POST with one field, "newsman_events", holding a JSON list of events.
  # Mount the Rack app at the webhook URL (Rails, Sinatra, Hanami, any Rack server):
  #
  #   # config/routes.rb (Rails); the webhook URL carries ?secret=...
  #   mount Newsman::Webhook::RackApp.new(secret: ENV.fetch("NEWSMAN_WEBHOOK_SECRET")) { |event|
  #     Shop.unsubscribe(event.email) if event.should_stop_sending?
  #   }, at: "/newsman/webhook"
  #
  # Or, inside an action of your own:
  #
  #   events = Newsman::Webhook.from_rack(request.env)
  #   events = Newsman::Webhook.from_form(params)
  #   events = Newsman::Webhook.from_body(body, content_type)
  #
  # NewsMAN does not sign these calls. Give the webhook a URL that carries a long random secret
  # and check it (RackApp's secret, or Webhook.secret_valid?) before trusting the events.
  module Webhook
    # The name of the form field that holds the events.
    FIELD = "newsman_events"
    # The largest request body read, in bytes, unless another limit is given: 5 MB.
    DEFAULT_MAX_BYTES = 5_000_000
    # The query parameter RackApp reads the secret from, unless another one is given.
    DEFAULT_SECRET_PARAM = "secret"

    TOO_LARGE = "The webhook request is larger than the accepted size."
    NOT_A_LIST = "The NewsMAN webhook events are not a JSON list."
    READ_SIZE = 65_536
    private_constant :TOO_LARGE, :NOT_A_LIST, :READ_SIZE

    # The types of the events.
    #
    #   if event.type == Newsman::Webhook::EventType::CLICK # event.link was clicked
    module EventType
      SUBSCRIBE = "subscribe"
      SUBSCRIBE_CONFIRM = "subscribe_confirm"
      UNSUBSCRIBE = "unsub"
      IMPORT = "import"
      BOUNCE = "bounce"
      SPAM = "spam"
      VIEW = "view"
      CLICK = "click"
      NEWSLETTER_STATUS = "newsletter_status"
      WHATSAPP = "whatsapp"
      # Seen on transactional mail: the message was refused before it was sent.
      REJECT = "reject"
    end

    # The event names webhook.setListWebhook accepts.
    LIST_EVENTS = [
      EventType::IMPORT, EventType::SUBSCRIBE, EventType::NEWSLETTER_STATUS, EventType::UNSUBSCRIBE,
      EventType::SPAM, EventType::BOUNCE, EventType::VIEW, EventType::CLICK, EventType::WHATSAPP
    ].freeze

    # One event NewsMAN sent to a webhook: its type, the time it happened and its data.
    #
    #   event = Newsman::Webhook::Event.new("unsub", { "email" => "ana@example.org" })
    #   event.unsubscribe? # true
    #   event.email        # "ana@example.org"
    #
    # The payloads are not part of the published API reference. The fields with a method here are
    # the ones NewsMAN's own plugins and other integrations read, and the ones of the view, click
    # and newsletter_status events as NewsMAN describes them; #data and #[] reach the rest. An
    # event cannot be changed: it is frozen, its data too.
    class Event
      # @return [String] the type of the event, for example "unsub" (see EventType)
      attr_reader :type
      # @return [Hash{String => Object}] the "data" part of the event (frozen)
      attr_reader :data
      # @return [Hash{String => Object}] the whole event as it was received (frozen)
      attr_reader :raw

      # @param type [String] the type of the event, for example "unsub" (see EventType)
      # @param data [Hash, nil] the "data" part of the event; default empty
      # @param raw [Hash, nil] the whole event as it was received; default the type and the data
      def initialize(type, data = nil, raw = nil)
        @type = -type.to_s
        @data = Webhook.frozen_copy(data.is_a?(Hash) ? data : {})
        @raw = raw.is_a?(Hash) ? Webhook.frozen_copy(raw) : { "type" => @type, "data" => @data }.freeze
        freeze
      end

      # @return [Boolean] true for both kinds of subscription event: a direct subscribe and a
      #   confirmed opt-in
      def subscribe? = [EventType::SUBSCRIBE, EventType::SUBSCRIBE_CONFIRM].include?(type)

      # @return [Boolean] true for an unsubscribe
      def unsubscribe? = type == EventType::UNSUBSCRIBE

      # @return [Boolean] true when the address should not be written to again: an unsubscribe,
      #   a spam complaint or a hard bounce
      def should_stop_sending? = [EventType::UNSUBSCRIBE, EventType::SPAM].include?(type) || hard_bounce?

      # @return [String] the email address the event is about; empty when the event carries none
      def email
        value = @data["email"]
        value.is_a?(String) ? JSText.trim(value) : ""
      end

      # @return [Boolean] true for a bounce that is a hard one: NewsMAN marks it as one
      #   (hard_bounce true, 1, "1" or "true"), or, without that mark, gives a reason that is not
      #   "soft"
      def hard_bounce?
        return false unless type == EventType::BOUNCE

        if @data.key?("hard_bounce")
          flag = @data["hard_bounce"]
          return flag == true || (JSText.number?(flag) && flag == 1) || flag == "1" || flag == "true"
        end
        reason = meta("reason")
        reason.is_a?(String) && !reason.empty? && !reason.downcase.include?("soft")
      end

      # @return [String] on transactional mail, the id of the send (the send_id the send answered
      #   with); empty when the event carries none
      def send_id
        value = @data["send_id"]
        return value if value.is_a?(String)

        JSText.number?(value) ? JSText.number_text(value) : ""
      end

      # @return [Integer, Float, nil] when it happened, in seconds since 1970 (the "timestamp"
      #   beside "type"); nil when the event carries none
      def timestamp = Webhook.number(@raw["timestamp"])

      # @return [Time, nil] when it happened, in UTC; nil when the event carries no timestamp, or
      #   one that is not a date (outside the years 1 to 9999)
      def date
        seconds = timestamp
        return nil if seconds.nil? || seconds < -62_135_596_800 || seconds >= 253_402_300_800

        whole = seconds.floor
        Time.at(whole, ((seconds - whole) * 1_000_000).round, :usec).utc
      end

      # @return [String] on view, click and newsletter_status, the id of the newsletter; empty
      #   when the event carries none
      def newsletter_id = text("newsletter_id")

      # @return [String] on view and click, the id of the subscriber; empty when the event
      #   carries none
      def subscriber_id = text("subscriber_id")

      # @return [String] the subject of the newsletter (view, click) or of the transactional
      #   message (from the "meta" part); empty when the event carries none
      def subject
        own = text("subject")
        return own unless own.empty?

        from_meta = meta("subject")
        from_meta.is_a?(String) ? from_meta : ""
      end

      # @return [String] on click, the link that was clicked; empty on the other events
      def link = text("link")

      # @return [String] on view and click, the address of the newsletter's "view online" page
      def view_online_url = text("view_online_url")

      # @return [String] the first name of the subscriber, where the event carries it (view, click)
      def firstname = text("firstname")

      # @return [String] the last name of the subscriber, where the event carries it (view, click)
      def lastname = text("lastname")

      # @return [Integer, Float, nil] on newsletter_status, the new status of the newsletter, a
      #   number as newsletter.all gives it (5 is sent); nil on the other events
      def newsletter_status
        type == EventType::NEWSLETTER_STATUS ? Webhook.number(@data["status"]) : nil
      end

      # One value of the "meta" part of the data.
      #
      #   event.meta("reason") # "no such user"
      #
      # @param name [String] for example "subject", "reason", "ip"
      # @return [Object, nil] the value, or nil when it is not there
      def meta(name)
        found = @data["meta"]
        found.is_a?(Hash) ? found[name.to_s] : nil
      end

      # One value of the data.
      #
      #   event["list_id"] # 12345
      #
      # @param name [String]
      # @return [Object, nil] the value, or nil when it is not there
      def [](name) = @data[name.to_s]
      alias get []

      # @return [Hash{String => Object}] the whole event as it was received, as a new Hash that
      #   can be changed (to store it, or to print it)
      def to_h = Webhook.thawed_copy(@raw)

      # @return [String] the whole event as it was received, as JSON
      def to_json(*) = @raw.to_json(*)

      def ==(other)
        other.is_a?(Event) && type == other.type && data == other.data && raw == other.raw
      end
      alias eql? ==

      def hash = [Event, type, data, raw].hash

      def inspect = "#<Newsman::Webhook::Event type=#{type.inspect} data=#{data.inspect}>"
      alias to_s inspect

      private

      # A text or a finite number of the data, as text; empty for anything else.
      def text(name)
        value = @data[name]
        return JSText.trim(value) if value.is_a?(String)
        return JSText.number_text(value) if JSText.number?(value) && value.to_f.finite?

        ""
      end
    end

    module_function

    # Reads the value of the "newsman_events" field: JSON text holding a list of events, or one
    # event on its own, or an object whose values are events (read in their order); or the same
    # already decoded (an Array or a Hash).
    #
    #   events = Newsman::Webhook.parse('[{"type": "unsub", "data": {"email": "ana@example.org"}}]')
    #
    # @param events [String, Array, Hash]
    # @return [Array<Event>] the events; the items that are not events (no type) are left out
    # @raise [InvalidArgumentError] when the value does not hold a list of events
    def parse(events)
      found = events.is_a?(String) ? decode_json(events) : events
      items = case found
              when Array then found
              when Hash
                # One event sent on its own, not wrapped in a list.
                found.key?("type") ? [found] : found.values
              else raise InvalidArgumentError, NOT_A_LIST
              end

      items.filter_map do |item|
        next unless item.is_a?(Hash)

        kind = item["type"]
        next unless kind.is_a?(String) && !kind.empty?

        Event.new(kind, item["data"].is_a?(Hash) ? item["data"] : {}, item)
      end
    end

    # Reads the events from the form fields of the request.
    #
    #   events = Newsman::Webhook.from_form(params)          # Rails, Sinatra
    #   events = Newsman::Webhook.from_form(request.POST)    # Rack::Request
    #
    # @param form [Hash, #[], String] the form fields (any object with [] works: Rails' params),
    #   or the raw body text ("newsman_events=..."). When the field comes twice in the body text,
    #   the first value counts.
    # @return [Array<Event>] empty when the request is not a NewsMAN webhook call
    # @raise [InvalidArgumentError] when the field is there but does not hold a list of events
    def from_form(form)
      value = case form
              when String then field_of_body(form)
              when Hash then form.key?(FIELD) ? form[FIELD] : form[FIELD.to_sym]
              else form.respond_to?(:[]) && !form.is_a?(Numeric) ? (form[FIELD] rescue nil) : nil
              end
      # The values of one field as a list of texts: the first one.
      value = value.first if value.is_a?(Array) && value.all?(String)
      events_of_field(value)
    end

    # Reads the events from the body of the request.
    #
    #   events = Newsman::Webhook.from_body(request.raw_post, request.content_type)
    #
    # NewsMAN sends a form ("application/x-www-form-urlencoded"); anything but "application/json"
    # is read as one. A JSON body is read too, for who forwards the events that way: the list
    # itself, or {"newsman_events": [...]}; a JSON body that cannot be read gives no events.
    #
    # @param body [String] the body of the request
    # @param content_type [String, nil] the Content-Type header of the request
    # @param max_bytes [Integer] the largest body read, in bytes
    # @return [Array<Event>] empty when the request is not a NewsMAN webhook call
    # @raise [InvalidArgumentError] when the body is larger than max_bytes, or the field does not
    #   hold a list of events
    def from_body(body, content_type = "", max_bytes: DEFAULT_MAX_BYTES)
      raise InvalidArgumentError, "The body of the webhook request must be a String." unless body.is_a?(String)
      raise InvalidArgumentError, TOO_LARGE if body.bytesize > max_bytes

      return from_form(body) unless content_type.is_a?(String) && content_type.downcase.include?("application/json")

      decoded = decode_json(body)
      return [] if decoded.equal?(INVALID) || decoded.nil?
      return events_of_field(decoded[FIELD]) if decoded.is_a?(Hash) && decoded.key?(FIELD)

      parse(decoded)
    end

    # Reads the events of a NewsMAN webhook call from the env of a Rack request. The body is
    # consumed (and rewound, when the input can be). A body larger than max_bytes is refused;
    # when its declared size is already larger, it is refused unread. When a framework already
    # read the body into its form fields (rack.request.form_hash), the events are taken from
    # there.
    #
    #   events = Newsman::Webhook.from_rack(request.env)
    #
    # @param env [Hash] the Rack env of the request
    # @param max_bytes [Integer] the largest body read, in bytes
    # @return [Array<Event>] empty when the request is not a NewsMAN webhook call
    # @raise [InvalidArgumentError] when the body is too large or does not hold a list of events
    def from_rack(env, max_bytes: DEFAULT_MAX_BYTES)
      declared = declared_size(env["CONTENT_LENGTH"])
      raise InvalidArgumentError, TOO_LARGE if declared && declared > max_bytes

      body = read_input(env["rack.input"], declared, max_bytes)
      raise InvalidArgumentError, TOO_LARGE if body.bytesize > max_bytes

      form = env["rack.request.form_hash"]
      return from_form(form) if body.empty? && form.is_a?(Hash)

      content_type = env["CONTENT_TYPE"]
      from_body(body, content_type.is_a?(String) ? content_type : "", max_bytes: max_bytes)
    end

    # Compares the secret the webhook URL carries with the expected one, in constant time.
    #
    #   head :forbidden unless Newsman::Webhook.secret_valid?(ENV.fetch("NEWSMAN_WEBHOOK_SECRET"), params[:secret])
    #
    # @param expected [String] the secret the webhook URL was registered with
    # @param given [Object] what the request carries (the "secret" query parameter)
    # @return [Boolean] true when the two are the same text; false for an empty expected secret
    def secret_valid?(expected, given)
      return false unless expected.is_a?(String) && !expected.empty? && given.is_a?(String)

      JSText.same_secret?(expected, given)
    end

    # A Rack app for the webhook URL: it checks the secret, reads the events and calls the
    # handler for each, in their order.
    #
    #   app = Newsman::Webhook::RackApp.new(secret: ENV.fetch("NEWSMAN_WEBHOOK_SECRET")) do |event|
    #     Shop.unsubscribe(event.email) if event.should_stop_sending?
    #   end
    #   # config.ru: map("/newsman/webhook") { run app }
    #   # Rails:     mount app, at: "/newsman/webhook"
    #
    # It answers 200 when every event was handled, 403 when the secret is wrong, 413 when the
    # body is larger than max_bytes, and 400 when the body does not hold a list of events. An
    # error raised by the handler is not caught: the events after it are not handled, and the
    # framework answers 500 and reports it as it does for any other error, so NewsMAN can send
    # the call again.
    class RackApp
      # @param secret [String, nil] the secret the webhook URL was registered with. When it is
      #   set, a request whose query parameter secret_param does not carry it is refused. Leave it
      #   nil only when the URL is checked another way.
      # @param secret_param [String] the query parameter that carries the secret
      # @param max_bytes [Integer] the largest body read, in bytes
      # @param handler [#call, nil] called once per event, with the Event; or give a block
      # @raise [InvalidArgumentError] when a setting cannot be used
      def initialize(secret: nil, secret_param: DEFAULT_SECRET_PARAM, max_bytes: DEFAULT_MAX_BYTES, handler: nil,
                     &block)
        raise InvalidArgumentError, "The webhook secret must be a String." unless secret.nil? || secret.is_a?(String)
        raise InvalidArgumentError, "The webhook secret is empty." if secret == ""
        unless max_bytes.is_a?(Integer) && max_bytes.positive?
          raise InvalidArgumentError, "The largest body must be a number of bytes greater than zero."
        end

        handler ||= block
        unless handler.respond_to?(:call)
          raise InvalidArgumentError,
                "The webhook handler must have a call(event) method."
        end

        @secret = secret
        @secret_param = secret_param.to_s
        @max_bytes = max_bytes
        @handler = handler
        freeze
      end

      # Answers one webhook call.
      #
      # @param env [Hash] the Rack env of the request
      # @return [Array(Integer, Hash, Array<String>)] the Rack answer
      def call(env)
        return answer(403, "Forbidden") if @secret && !Webhook.secret_valid?(@secret, secret_of(env))

        begin
          events = Webhook.from_rack(env, max_bytes: @max_bytes)
        rescue InvalidArgumentError => e
          return answer(e.message == TOO_LARGE ? 413 : 400, e.message)
        end
        events.each { |event| @handler.call(event) }
        answer(200, "")
      end

      def inspect
        "#<Newsman::Webhook::RackApp secret=#{@secret ? "***" : "nil"} secret_param=#{@secret_param.inspect}>"
      end
      alias to_s inspect

      private

      def secret_of(env)
        JSText.parse_query(env["QUERY_STRING"].to_s).find { |name, _| name == @secret_param }&.last
      end

      def answer(status, text)
        [status, { "content-type" => "text/plain; charset=utf-8", "content-length" => text.bytesize.to_s }, [text]]
      end
    end

    INVALID = Object.new.freeze
    private_constant :INVALID

    # @api private
    def decode_json(text)
      JSON.parse(JSText.utf8(text), allow_nan: false)
    rescue JSON::ParserError, ::EncodingError
      INVALID
    end

    # @api private
    def events_of_field(value)
      return [] if value.nil? || (value.is_a?(String) && value.empty?)

      parse(value)
    end

    # The first "newsman_events" value of a form body, or nil.
    # @api private
    def field_of_body(body)
      JSText.parse_query(body.delete_prefix("?")).find { |name, _| name == FIELD }&.last
    end

    # A number, or a text that holds one; nil for anything else.
    # @api private
    def number(value)
      case value
      when Integer then value
      when Float then value.finite? ? value : nil
      when String then JSText.to_number(value)
      end
    end

    # The size a request declares, or nil when it declares none it can be held to.
    # @api private
    def declared_size(value)
      case value
      when Integer then value.negative? ? nil : value
      when String then value.strip.match?(/\A[0-9]+\z/) ? value.strip.to_i : nil
      end
    end

    # @api private
    def read_input(input, declared, max_bytes)
      return +"" unless input.respond_to?(:read)

      input.rewind if input.respond_to?(:rewind)
      # A read may give fewer bytes than asked for: read on until the end or the limit.
      limit = declared || (max_bytes + 1)
      body = +"".b
      while body.bytesize < limit
        chunk = input.read([limit - body.bytesize, READ_SIZE].min)
        break if chunk.nil? || chunk.empty?

        body << chunk.b
      end
      input.rewind if input.respond_to?(:rewind)
      body
    end

    # A deep copy that cannot be changed; Symbol keys become String keys.
    # @api private
    def frozen_copy(value)
      case value
      when Hash
        value.each_with_object({}) do |(key, item), out|
          out[key.is_a?(Symbol) ? key.to_s : frozen_copy(key)] = frozen_copy(item)
        end.freeze
      when Array then value.map { |item| frozen_copy(item) }.freeze
      when String then value.frozen? ? value : value.dup.freeze
      else value
      end
    end

    # A deep copy that can be changed.
    # @api private
    def thawed_copy(value)
      case value
      when Hash then value.to_h { |key, item| [key, thawed_copy(item)] }
      when Array then value.map { |item| thawed_copy(item) }
      when String then value.dup
      else value
      end
    end
  end
end
