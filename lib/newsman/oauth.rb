# frozen_string_literal: true

require "json"
require "securerandom"
require "uri"
require_relative "version"
require_relative "errors"
require_relative "transport"
require_relative "encoding"
require_relative "client"
require_relative "js_text"

module Newsman
  # The OAuth flow failed: the customer did not approve, the callback does not belong to the
  # request, or NewsMAN refused the code or the key.
  #
  #   rescue Newsman::OAuthError => e
  #     return redirect_to(settings_path) if e.declined_by_user?
  #
  # The message is the error value, and the description after a colon when there is one.
  class OAuthError < StandardError
    include Error

    # The customer did not approve, or cannot approve yet.
    ACCESS_DENIED = "access_denied"
    # There is no list the customer can grant access to.
    MISSING_LISTS = "missing_lists"
    # NewsMAN could not complete the step; nothing was stored and the step can be tried again.
    SERVER_ERROR = "server_error"
    # The code is unknown, older than five hours, or its grant is gone: run the flow again.
    INVALID_GRANT = "invalid_grant"
    # The client secret is missing or wrong, or the code belongs to another client.
    INVALID_CLIENT = "invalid_client"
    INVALID_REQUEST = "invalid_request"
    UNSUPPORTED_GRANT_TYPE = "unsupported_grant_type"
    REDIRECT_URI_MISMATCH = "redirect_uri_mismatch"
    # The key is already revoked or unknown.
    INVALID_TOKEN = "invalid_token"
    # The key belongs to the NewsMAN mobile app and cannot be revoked through OAuth.
    UNSUPPORTED_TOKEN_TYPE = "unsupported_token_type"
    # Set by the SDK: the "state" of the callback is not the one the flow started with.
    STATE_MISMATCH = "state_mismatch"
    # Set by the SDK: the answer of NewsMAN could not be read.
    INVALID_RESPONSE = "invalid_response"

    # @return [String] the OAuth error value, for example "access_denied" (see the constants)
    attr_reader :error
    # @return [String] the error_description NewsMAN gave, or the SDK's own; may be empty
    attr_reader :error_description

    # @param error [String] the OAuth error value
    # @param error_description [String] what NewsMAN or the SDK says about it
    def initialize(error, error_description = "")
      super(error_description.empty? ? error : "#{error}: #{error_description}")
      @error = error
      @error_description = error_description
    end

    # @return [Boolean] true when the customer pressed the decline button: a normal outcome, not
    #   a failure
    def declined_by_user? = error == ACCESS_DENIED && error_description == "end-user denied authorization"
  end

  # Connects an application to a customer's NewsMAN account without asking for an API key: the
  # customer approves the application at NewsMAN and the application receives a key.
  #
  #   oauth = Newsman::OAuth::Client.new(
  #     "myapp",
  #     client_secret: ENV.fetch("NEWSMAN_OAUTH_SECRET"),
  #     redirect_uri: "https://myapp.example.org/newsman/callback"
  #   )
  #
  #   # 1. Send the customer to NewsMAN.
  #   session[:newsman_state] = state = Newsman::OAuth::Client.generate_state
  #   redirect_to oauth.authorization_url(state), allow_other_host: true
  #
  #   # 2. In the callback: check the answer and exchange the code for a key.
  #   code = oauth.code_from_callback(request.url, session.delete(:newsman_state))
  #   token = oauth.exchange_code(code)
  #   client = token.client
  #
  #   # 3. When the customer disconnects the application.
  #   oauth.revoke(token.access_token)
  #
  # The client id and the client secret are issued by NewsMAN, by hand, for each application.
  module OAuth
    DEFAULT_BASE_URL = "https://newsman.app/admin/oauth/"
    # Seconds one HTTP call may take.
    DEFAULT_TIMEOUT = 30

    # What NewsMAN returns when an authorization code is exchanged: an API key for the
    # customer's account, the lists it may work with, and the API endpoint of the account.
    #
    #   token = oauth.exchange_code(code)
    #   store(token.access_token, token.user_id, token.api_endpoint)
    #   client = token.client
    #
    # The key does not expire; it stops working when the customer or the application revokes
    # it. Store access_token, user_id and api_endpoint. The key is kept out of #inspect, #to_s,
    # #to_h and #to_json, and a token cannot be written with Marshal: read access_token to store
    # it. A token cannot be changed.
    class Token
      # The settings of a client a token decides itself.
      OWN_SETTINGS = %i[token user_id api_key].freeze
      private_constant :OWN_SETTINGS

      # @return [String] the numeric user id of the customer's account
      attr_reader :user_id
      # @return [String] the API base URL of the account; store it: it may differ from the default
      attr_reader :api_endpoint
      # @return [Array<String>] the ids of the lists the key may work with
      attr_reader :lists
      # @return [String] the user name of the customer at NewsMAN
      attr_reader :username
      # @return [String] the first name of the customer
      attr_reader :firstname
      # @return [String] the last name of the customer
      attr_reader :lastname

      # @param data [Hash] the decoded token answer
      # @raise [InvalidArgumentError] when the answer is not a Hash
      def initialize(data)
        raise InvalidArgumentError, "The token answer must be a Hash." unless data.is_a?(Hash)

        data = data.transform_keys(&:to_s)
        endpoint = data["api_endpoint"]
        lists = data["lists"]
        @raw = OAuth.deep_copy(data).freeze
        @access_token = OAuth.text(data["access_token"]).freeze
        @user_id = OAuth.text(data["user_id"]).freeze
        @api_endpoint = (endpoint.is_a?(String) ? endpoint : "").freeze
        @lists = (lists.is_a?(Array) ? lists : []).map { |id| OAuth.text(id) }.reject(&:empty?).freeze
        @lists_data = OAuth.lists_data(data["lists_data"]).freeze
        @username = OAuth.text(data["username"]).freeze
        @firstname = OAuth.text(data["firstname"]).freeze
        @lastname = OAuth.text(data["lastname"]).freeze
        freeze
      end

      # @return [String] the API key of the customer's account; store it together with the user id
      attr_reader :access_token

      # @return [Hash{String => Object}] the whole answer of NewsMAN, the key included (a copy)
      def raw = OAuth.deep_copy(@raw)

      # @return [Hash{String => Hash{String => String}}] list id => "list_id", "name" and "type"
      #   (a copy); may be empty, rely on #lists
      def lists_data = @lists_data.transform_values(&:dup)

      # The settings of a client for the customer's account, the key included.
      #
      #   client = Newsman::Client.new(**token.to_options, timeout: 10)
      #
      # @return [Hash{Symbol => String}] user_id and api_key, and endpoint when NewsMAN gave one
      def to_options
        options = { user_id: user_id, api_key: access_token }
        options[:endpoint] = api_endpoint unless api_endpoint.empty?
        options
      end

      # A client for the customer's account, at the API endpoint the exchange returned.
      #
      #   client = token.client(timeout: 10)
      #   lists = client.list.all
      #
      # @param settings [Hash] more settings of Newsman::Client (timeout, user_agent_suffix,
      #   transport, ...); not the token
      # @return [Newsman::Client]
      # @raise [InvalidArgumentError] when the token holds no usable key or endpoint, or the
      #   settings name the token
      def client(**settings)
        refused = OWN_SETTINGS & settings.keys
        unless refused.empty?
          raise InvalidArgumentError, "The client of an OAuth token cannot be given: #{refused.join(", ")}."
        end

        Newsman::Client.new(**to_options, **settings)
      end

      # What can be logged: the user id, the endpoint and the lists, with the key masked.
      #
      # @return [Hash{String => Object}]
      def to_h
        { "access_token" => "***", "user_id" => user_id, "api_endpoint" => api_endpoint, "lists" => lists.dup }
      end

      # @return [String] #to_h as JSON: the key masked
      def to_json(*) = to_h.to_json(*)

      def inspect
        "#<Newsman::OAuth::Token access_token=*** user_id=#{user_id.inspect} " \
          "api_endpoint=#{api_endpoint.inspect} lists=#{lists.inspect}>"
      end
      alias to_s inspect

      # Writing a token with Marshal would put the key wherever the dump goes (a cache, a
      # session, a queue).
      def marshal_dump
        raise TypeError, "An OAuth token holds the API key and cannot be dumped: store access_token, user_id " \
                         "and api_endpoint."
      end
    end

    # The OAuth flow of NewsMAN. The client secret is kept out of #inspect, #to_s, #to_h and
    # every error message. A redirect is never followed: it would carry the secret to another
    # host. A client is safe for use by many threads at once.
    class Client
      BASE_URL = %r{\Ahttps://[^\s/?#]+(/[^\s?#]*)?\z}
      private_constant :BASE_URL

      # @return [String] the client id NewsMAN issued for the application
      attr_reader :client_id
      # @return [String] the callback URL registered for the application
      attr_reader :redirect_uri
      # @return [String] the base URL of NewsMAN's OAuth pages, with the last slash
      attr_reader :base_url
      # @return [Numeric] seconds one HTTP call may take
      attr_reader :timeout

      # A random value to send as "state" and to keep in the customer's session.
      #
      #   session[:newsman_state] = Newsman::OAuth::Client.generate_state
      #
      # @return [String] 32 hexadecimal characters
      def self.generate_state = SecureRandom.hex(16)

      # @param client_id [String] the client id NewsMAN issued for the application
      # @param client_secret [String, nil] the secret issued with the client id; nil for a client
      #   registered without one
      # @param redirect_uri [String] the callback URL registered for the application. The same
      #   value is used to start the flow and to exchange the code.
      # @param base_url [String] default "https://newsman.app/admin/oauth/"
      # @param timeout [Numeric] seconds one HTTP call may take; default 30
      # @param transport [#call, nil] makes the HTTP calls: +call(request, timeout)+ returning a
      #   Newsman::HTTPResponse, as for Newsman::Client; default NetHTTPTransport
      # @raise [InvalidArgumentError] when a setting cannot be used
      def initialize(client_id, redirect_uri:, client_secret: nil, base_url: DEFAULT_BASE_URL,
                     timeout: DEFAULT_TIMEOUT, transport: nil)
        unless client_id.is_a?(String) && !client_id.strip.empty?
          raise InvalidArgumentError,
                "The OAuth client id is empty."
        end
        unless client_secret.nil? || client_secret.is_a?(String)
          raise InvalidArgumentError,
                "The OAuth client secret must be text."
        end
        unless callback_url?(redirect_uri)
          raise InvalidArgumentError,
                "The OAuth callback URL must be an absolute http or https URL."
        end
        unless base_url.is_a?(String) && BASE_URL.match?(base_url)
          raise InvalidArgumentError, "The OAuth base URL must be an https URL without a query string."
        end
        unless timeout.is_a?(Numeric) && timeout.real? && timeout.to_f.finite? && timeout.positive?
          raise InvalidArgumentError, "The timeout must be greater than zero (in seconds)."
        end
        if transport && !transport.respond_to?(:call)
          raise InvalidArgumentError, "The transport must have a call(request, timeout) method."
        end

        @client_id = client_id.dup.freeze
        @client_secret = client_secret.nil? || client_secret.empty? ? nil : client_secret.dup.freeze
        @redirect_uri = redirect_uri.dup.freeze
        @base_url = "#{base_url.sub(%r{/+\z}, "")}/".freeze
        @timeout = timeout
        @transport = transport || NetHTTPTransport.new
        freeze
      end

      # The URL to send the customer's browser to.
      #
      #   redirect_to oauth.authorization_url(state), allow_other_host: true
      #
      # @param state [String] the value of generate_state, kept in the session
      # @param extra_params [Hash, nil] more query parameters, when NewsMAN asked for some
      # @return [String]
      # @raise [InvalidArgumentError] when the state is empty: without it the callback cannot be
      #   told from one an attacker made up
      def authorization_url(state, extra_params = nil)
        unless state.is_a?(String) && !state.empty?
          raise InvalidArgumentError, "The OAuth state is empty. Use Newsman::OAuth::Client.generate_state and keep " \
                                      "the value in the session."
        end
        unless extra_params.nil? || extra_params.is_a?(Hash)
          raise InvalidArgumentError, "The extra parameters must be a Hash of name => text."
        end

        params = { "response_type" => "code", "client_id" => client_id, "scope" => "api",
                   "redirect_uri" => redirect_uri }
        (extra_params || {}).each do |name, value|
          params[name.to_s] = value.to_s unless params.key?(name.to_s)
        end
        params["state"] = state
        query = params.map do |name, value|
          [name, value].each do |text|
            unless JSText.valid_text?(text)
              raise InvalidArgumentError, "A parameter of the authorization URL is not valid Unicode text."
            end
          end
          "#{Encoding.percent_encode(name)}=#{Encoding.percent_encode(value)}"
        end
        "#{base_url}authorize?#{query.join("&")}"
      end

      # Reads the callback NewsMAN sent the customer's browser to.
      #
      #   code = oauth.code_from_callback(request.url, session.delete(:newsman_state))   # the URL
      #   code = oauth.code_from_callback(params, state)                                 # Rails, Sinatra
      #
      # @param callback [String, URI, Hash, #[]] the callback request: its full URL, its query
      #   string, a URI, or its query parameters (a Hash, or any object with [] such as Rails'
      #   params). In a query string given twice, the last value counts.
      # @param expected_state [String] the state the flow was started with. An empty one (the
      #   session expired, the flow was never started here) is refused like a wrong one.
      # @return [String] the authorization code
      # @raise [OAuthError] when the state is not the expected one (possible forgery), when the
      #   customer did not approve (see OAuthError#declined_by_user?), or when no code came back
      def code_from_callback(callback, expected_state)
        query = query_of(callback)
        state = query["state"]
        unless expected_state.is_a?(String) && !expected_state.empty? &&
               JSText.same_secret?(expected_state, state.is_a?(String) ? state : "")
          raise OAuthError.new(OAuthError::STATE_MISMATCH, "the callback does not belong to this authorization request")
        end

        error = query["error"]
        unless error.nil?
          description = query["error_description"]
          raise OAuthError.new(error.is_a?(String) ? error[0, 100] : OAuthError::INVALID_REQUEST,
                               description.is_a?(String) ? description[0, 300] : "")
        end
        code = query["code"]
        unless code.is_a?(String) && !code.empty?
          raise OAuthError.new(OAuthError::INVALID_REQUEST, "the callback carries no authorization code")
        end

        code
      end

      # Exchanges the authorization code for an API key. Do it as soon as the code arrives: a
      # code lives five hours. A failed exchange is not tried again: the code may have been used.
      #
      #   token = oauth.exchange_code(code)
      #
      # @param code [String] the code code_from_callback returned
      # @return [Token]
      # @raise [OAuthError] when NewsMAN refuses the exchange (see OAuthError#error)
      # @raise [TransportError] when no HTTP answer was received
      # @raise [InvalidArgumentError] when the code is empty
      def exchange_code(code)
        raise InvalidArgumentError, "The authorization code is empty." unless code.is_a?(String) && !code.empty?

        params = { "grant_type" => "authorization_code", "code" => code, "client_id" => client_id,
                   "redirect_uri" => redirect_uri }
        params["client_secret"] = @client_secret unless @client_secret.nil?
        status, data = post("token", params)
        raise error_from(status, data) unless status == 200 && data.key?("access_token") && data.key?("user_id")

        Token.new(data)
      end

      # Gives a key back, for example when the customer uninstalls the application.
      #
      #   oauth.revoke(token.access_token)
      #
      # @param access_token [String] the key to revoke
      # @return [Boolean] true when the key was revoked now, false when it was already revoked or
      #   unknown
      # @raise [OAuthError] when the key cannot be revoked here (see OAuthError#error)
      # @raise [TransportError] when no HTTP answer was received
      # @raise [InvalidArgumentError] when the key is empty
      def revoke(access_token)
        unless access_token.is_a?(String) && !access_token.empty?
          raise InvalidArgumentError,
                "The key to revoke is empty."
        end

        status, data = post("revoke", { "token" => access_token })
        return true if status == 200
        return false if data["error"] == OAuthError::INVALID_TOKEN

        raise error_from(status, data)
      end

      # The settings, with the client secret masked (nil when the client has none).
      #
      # @return [Hash{String => String, nil}]
      def to_h
        { "client_id" => client_id, "client_secret" => @client_secret.nil? ? nil : "***",
          "redirect_uri" => redirect_uri, "base_url" => base_url }
      end

      def inspect = "#<Newsman::OAuth::Client #{to_h.map { |name, value| "#{name}=#{value.inspect}" }.join(" ")}>"
      alias to_s inspect

      def marshal_dump = raise(TypeError, "An OAuth client holds the client secret and cannot be dumped.")

      private

      def callback_url?(value)
        return false unless value.is_a?(String)

        url = URI.parse(value.strip)
        %w[http https].include?(url.scheme) && !url.host.to_s.empty?
      rescue URI::Error
        false
      end

      # The query parameters of a callback, whatever form it was given in.
      def query_of(callback)
        case callback
        when String then parsed(query_part(callback))
        when URI::Generic then parsed(callback.query.to_s)
        when Hash then picked(callback)
        else
          if callback.respond_to?(:query) && !callback.is_a?(Module)
            query = callback.query
            if query.is_a?(String) then parsed(query)
            elsif !query.nil? && !query.is_a?(Numeric) && query.respond_to?(:[]) then picked(query)
            else {}
            end
          elsif callback.respond_to?(:[]) && !callback.is_a?(Numeric) && !callback.is_a?(Module) &&
                !callback.is_a?(Array)
            picked(callback)
          else
            {}
          end
        end
      end

      # The part of a callback text after "?" (and before "#"), or the whole text when it is a
      # bare query string.
      def query_part(text)
        text = JSText.utf8(text)
        found = if text.include?("?") then text.split("?", 2).last
                elsif text.include?("=") then text
                else ""
                end
        found.split("#", 2).first.to_s
      end

      # A parameter given twice: the last one counts.
      def parsed(query) = JSText.parse_query(query).to_h

      def picked(source)
        %w[state error error_description code].to_h do |name|
          value = begin
            source[name]
          rescue StandardError
            nil
          end
          value = source[name.to_sym] if value.nil? && source.is_a?(Hash)
          [name, value]
        end
      end

      def post(path, params)
        body = form_body(params)
        request = HTTPRequest.new(
          http_method: "POST", url: "#{base_url}#{path}",
          headers: { "Content-Type" => "application/x-www-form-urlencoded", "Accept" => "application/json",
                     "User-Agent" => "newsman-sdk-ruby/#{VERSION}" },
          body: body
        )
        response = begin
          @transport.call(request, timeout)
        rescue StandardError => e
          raise if e.is_a?(Newsman::Error)

          raise TransportError.new("The request to #{URI.parse(base_url).host} failed: #{e.message}", original: e)
        end
        [response.status, decoded(response.body)]
      end

      # A form body, written as a browser writes it.
      def form_body(params)
        params.map do |name, value|
          unless JSText.valid_text?(value)
            raise InvalidArgumentError,
                  "A value sent to NewsMAN is not valid Unicode text."
          end

          "#{form_encode(name)}=#{form_encode(value)}"
        end.join("&")
      end

      def form_encode(text)
        text.encode(::Encoding::UTF_8).b.gsub(/[^A-Za-z0-9*\-._ ]/) { |c| format("%%%02X", c.ord) }.tr(" ", "+")
      end

      def decoded(body)
        data = JSON.parse(body.to_s, allow_nan: false)
        data.is_a?(Hash) ? data : {}
      rescue JSON::ParserError, ::EncodingError
        # Not an OAuth answer: reported by the caller.
        {}
      end

      def error_from(status, data)
        error = data["error"]
        if error.is_a?(String) && !error.empty?
          description = data["error_description"]
          return OAuthError.new(error, description.is_a?(String) ? description : "")
        end

        OAuthError.new(OAuthError::INVALID_RESPONSE,
                       "NewsMAN answered HTTP #{status} with a body that is not an OAuth answer")
      end
    end

    module_function

    # A text or a number as text; empty for anything else.
    # @api private
    def text(value)
      return value if value.is_a?(String)

      JSText.number?(value) ? JSText.number_text(value) : ""
    end

    # A copy of decoded JSON, all the way down.
    # @api private
    def deep_copy(value)
      case value
      when Hash then value.to_h { |key, item| [deep_copy(key), deep_copy(item)] }
      when Array then value.map { |item| deep_copy(item) }
      when String then value.dup
      else value
      end
    end

    # @api private
    def lists_data(given)
      entries = case given
                when Hash then given.map { |key, entry| [key.to_s, entry] }
                when Array then given.each_with_index.map { |entry, index| [index.to_s, entry] }
                else []
                end
      entries.each_with_object({}) do |(key, entry), lists|
        next unless entry.is_a?(Hash)

        entry = entry.transform_keys(&:to_s)
        list_id = text(entry["list_id"])
        list_id = key if list_id.empty?
        lists[list_id] = { "list_id" => list_id, "name" => text(entry["name"]), "type" => text(entry["type"]) }.freeze
      end
    end
  end
end
