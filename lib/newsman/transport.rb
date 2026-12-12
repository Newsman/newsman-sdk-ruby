# frozen_string_literal: true

require "net/http"
require "openssl"
require "uri"

module Newsman
  # One HTTP request of the SDK. #inspect hides the token.
  HTTPRequest = Struct.new(:http_method, :url, :headers, :body, keyword_init: true) do
    def inspect
      shown = headers.to_h.merge("Authorization" => "Bearer ***")
      "#<Newsman::HTTPRequest #{http_method} #{url.to_s.sub(/\?.*/m, "?...")} headers=#{shown.inspect}>"
    end
    alias_method :to_s, :inspect
  end

  # One HTTP answer: the status, the headers (names in lower case) and the body as text.
  HTTPResponse = Struct.new(:status, :headers, :body, keyword_init: true) do
    # @return [String] the Content-Type header, "" when there is none
    def content_type = headers.to_h.find { |k, _| k.casecmp?("content-type") }&.last.to_s
  end

  # Sends the requests of a client with Net::HTTP. Any object with a
  # +call(request, timeout)+ method that returns an HTTPResponse (and raises TransportError when
  # no answer came) can take its place: see +Newsman::Client.new(transport:)+.
  #
  # It never follows a redirect, which would carry the API key to another host. The proxy comes
  # from the environment: https_proxy for an https endpoint, http_proxy for an http one, all_proxy,
  # no_proxy; never for this machine (127.0.0.1, ::1).
  class NetHTTPTransport
    # @param configure [Proc, nil] called with each Net::HTTP before it starts (TLS settings,
    #   a proxy, debugging)
    def initialize(configure: nil)
      @configure = configure
    end

    # @param request [HTTPRequest]
    # @param timeout [Numeric] seconds for connecting, and for each read and write
    # @return [HTTPResponse]
    # @raise [TransportError] when no answer came
    def call(request, timeout)
      uri = URI.parse(request.url)
      # Net::HTTP itself would read http_proxy only, also for https.
      proxy = uri.find_proxy
      http = Net::HTTP.new(uri.host, uri.port, proxy&.host, proxy&.port, proxy_credential(proxy&.user),
                           proxy_credential(proxy&.password))
      http.use_ssl = uri.scheme == "https"
      http.open_timeout = timeout
      http.read_timeout = timeout
      http.write_timeout = timeout
      http.ssl_timeout = timeout if http.use_ssl?
      # The client decides what is tried again: Net::HTTP would send a GET a second time.
      http.max_retries = 0
      @configure&.call(http)

      klass = request.http_method == "GET" ? Net::HTTP::Get : Net::HTTP::Post
      req = klass.new(uri.request_uri)
      request.headers.each { |name, value| req[name] = value }
      req.body = request.body if request.body
      connected = false
      response = http.start do |conn|
        connected = true
        conn.request(req)
      end
      headers = {}
      response.each_header { |name, value| headers[name.downcase] = value }
      body = response.body.to_s.dup.force_encoding(::Encoding::UTF_8)
      HTTPResponse.new(status: response.code.to_i, headers: headers, body: body)
    rescue StandardError => e
      raise if e.is_a?(Newsman::Error)

      raise transport_error(e, host_of(uri), timeout, connected)
    end

    private

    def proxy_credential(text) = text && URI.decode_uri_component(text)

    # "api.newsman.app", or "127.0.0.1:8080" with a port that is not the default one.
    def host_of(uri)
      return "the API" if uri.nil? || uri.host.nil? || uri.host.empty?

      uri.port == uri.default_port ? uri.host : "#{uri.host}:#{uri.port}"
    end

    def transport_error(error, host, timeout, connected)
      case error
      when Net::OpenTimeout
        TransportError.new("The request to #{host} failed: no connection within #{timeout} seconds.",
                           reason_code: "TIMEOUT", connection_failed: true, timed_out: true, original: error)
      when Net::ReadTimeout, Net::WriteTimeout
        TransportError.new("The request to #{host} failed: no answer within #{timeout} seconds.",
                           reason_code: "TIMEOUT", timed_out: true, original: error)
      when SocketError
        TransportError.new("The request to #{host} failed: #{error.message}.",
                           reason_code: "DNS", connection_failed: true, original: error)
      when OpenSSL::SSL::SSLError
        TransportError.new("The request to #{host} failed: #{error.message}.",
                           reason_code: "TLS", connection_failed: !connected, original: error)
      when Errno::ECONNREFUSED, Errno::EHOSTUNREACH, Errno::ENETUNREACH, Errno::EADDRNOTAVAIL
        TransportError.new("The request to #{host} failed: #{error.message}.",
                           reason_code: "CONNECT", connection_failed: true, original: error)
      else
        TransportError.new("The request to #{host} failed: #{error.message}.",
                           connection_failed: !connected, original: error)
      end
    end
  end
end
