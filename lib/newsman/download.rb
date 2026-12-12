# frozen_string_literal: true

require "net/http"
require "openssl"
require "securerandom"
require "uri"
require_relative "errors"
require_relative "csv_text"

module Newsman
  # Fetches the CSV files behind the links the "download" operations return.
  #
  #   link = client.download.subscribed(list_id: 1000)
  #   Newsman::Download.read_csv_rows(link) { |row| row["email"] }   # {"email" => ..., ...}
  #   size = Newsman::Download.save_csv_file(link, "/path/subscribed.csv")
  #
  # A link works only from the IP address that asked for it (or the addresses given to
  # download.search), for a limited time and at most 100 times. So the file must be fetched from
  # the machine, and through the proxy, the API call was made from. NewsMAN builds the file when
  # the link is opened, so a large list takes a while. The file is read as it arrives, never held
  # in memory whole.
  #
  # The download is a plain GET of the link: the API token is not sent with it, and a redirect is
  # never followed.
  #
  # The HTTP call is made by a transport: any object with an +open(url, timeout)+ method that
  # sends +GET url+ (without following a redirect) and returns, once the headers of the answer
  # arrived, whatever its status, a stream with +status+ (Integer), +read+ (the next piece of the
  # body as a String, "" at the end) and +close+. +timeout+ is the longest silence accepted, in
  # seconds; a transport raises Newsman::TransportError, or any error, when it is exceeded.
  # The default is NetHTTPTransport.
  module Download
    # Seconds of silence accepted: NewsMAN builds the file before it answers.
    DEFAULT_TIMEOUT = 600
    USER_AGENT = "newsman-sdk-ruby"
    # Bytes of the body kept for the error of an answer that is not the file.
    EXCERPT = 2000
    # What a link never holds: a space, a line break or another control character.
    BLANK = /[\x00-\x20\x7f]/
    LOOPBACK = %w[localhost 127.0.0.1 ::1].freeze
    private_constant :EXCERPT, :BLANK, :LOOPBACK

    # The download with Net::HTTP. The default transport.
    #
    #   transport = Newsman::Download::NetHTTPTransport.new(proxy: "http://proxy.example:3128")
    #   Newsman::Download.read_csv_rows(link, transport: transport)
    #
    # - A redirect is never followed, and nothing but the link is sent (no API token).
    # - The certificate of the server is always checked.
    # - A proxy is taken from the environment (https_proxy, no_proxy) unless one is given. Use the
    #   proxy the API client uses: a link works only from the IP address that asked for it.
    #   Plain http (this machine only) never goes through a proxy.
    class NetHTTPTransport
      # One answer, read piece by piece.
      class Stream
        # @return [Integer] the HTTP status
        attr_reader :status

        # @api private
        def initialize(http, fiber, status)
          @http = http
          @fiber = fiber
          @status = status
          @done = false
        end

        # @return [String] the next piece of the body, as soon as some of it arrived; "" at the end
        def read
          return "".b if @done

          piece = @fiber.resume
          if piece.nil?
            @done = true
            return "".b
          end
          piece
        end

        # Closes the connection, wherever the reading got to.
        def close
          @done = true
          @http.finish if @http.started?
        rescue IOError, SystemCallError, OpenSSL::SSL::SSLError
          nil
        end
      end

      # @param proxy [String, false, nil] "http://host:port" (credentials allowed), false for no
      #   proxy at all, nil (the default) to read the environment
      # @param configure [Proc, nil] called with each Net::HTTP before it connects (TLS settings:
      #   cert_store, ca_file, ...)
      # @raise [InvalidArgumentError] when the proxy is not an http URL
      def initialize(proxy: nil, configure: nil)
        @proxy = read_proxy(proxy)
        @configure = configure
      end

      # Sends GET url and returns the answer once its headers arrived, whatever its status.
      #
      # @param url [String]
      # @param timeout [Numeric] the longest silence accepted, in seconds
      # @return [Stream]
      def open(url, timeout)
        uri = URI.parse(url)
        http = connection(uri)
        http.open_timeout = timeout
        http.read_timeout = timeout
        http.write_timeout = timeout
        if uri.scheme == "https"
          http.use_ssl = true
          http.verify_mode = OpenSSL::SSL::VERIFY_PEER
          http.ssl_timeout = timeout
        end
        @configure&.call(http)
        request = Net::HTTP::Get.new(uri.request_uri, { "User-Agent" => USER_AGENT, "Accept" => "text/csv, */*" })
        http.start
        begin
          # Net::HTTP hands the body over to a block; the fiber turns that into reads.
          fiber = Fiber.new do
            http.request(request) do |response|
              Fiber.yield(response.code.to_i)
              response.read_body { |piece| Fiber.yield(piece.b) unless piece.empty? }
            end
            nil
          end
          Stream.new(http, fiber, fiber.resume)
        rescue StandardError, Timeout::Error
          http.finish if http.started?
          raise
        end
      end

      private

      def connection(uri)
        return Net::HTTP.new(uri.host, uri.port, nil) if uri.scheme != "https" || @proxy == false

        # The environment's proxy for https (https_proxy, all_proxy, no_proxy): Net::HTTP itself
        # would read http_proxy only, also for https.
        proxy = @proxy.nil? ? uri.find_proxy : @proxy
        return Net::HTTP.new(uri.host, uri.port, nil) if proxy.nil?

        Net::HTTP.new(uri.host, uri.port, proxy.host, proxy.port,
                      proxy.user && URI.decode_www_form_component(proxy.user),
                      proxy.password && URI.decode_www_form_component(proxy.password))
      end

      def read_proxy(proxy)
        return proxy if proxy.nil? || proxy == false

        bad = "The proxy must be a URL: http://host:port."
        raise InvalidArgumentError, bad unless proxy.is_a?(String)

        uri = begin
          URI.parse(proxy)
        rescue URI::Error
          raise InvalidArgumentError, bad
        end
        raise InvalidArgumentError, bad unless %w[http https].include?(uri.scheme) && uri.host && !uri.host.empty?

        uri
      end
    end

    module_function

    # Reads the file behind a download link row by row. The first row of the file names the
    # columns; every row comes as column name => value.
    #
    #   link = client.download.subscribed(list_id: 1000)
    #   Newsman::Download.read_csv_rows(link) do |row|
    #     puts row["email"], row["firstname"]
    #   end
    #
    # Without a block it returns an Enumerator: the call is made when the first row is asked for.
    # The rows arrive while the file is still downloading: a failure on the network shows up in
    # the middle of the loop, after some rows were handed over. Leaving the loop early (+break+,
    # +first(10)+) stops the download.
    #
    # @param url [String] the link a +client.download.*+ call returned
    # @param timeout [Numeric] the longest silence accepted, in seconds: until the answer starts,
    #   and then between two pieces of the file. Default 600 (ten minutes: NewsMAN builds the
    #   file first).
    # @param transport [#open, nil] what makes the HTTP call; NetHTTPTransport by default
    # @yieldparam row [Hash{String => String}]
    # @return [Enumerator, nil] an Enumerator when no block is given
    # @raise [InvalidArgumentError] when the link is not an https URL or the timeout is not above
    #   zero (at once, before the loop)
    # @raise [TransportError] when the download fails on the network, while iterating
    # @raise [InvalidResponseError] when the link answers anything but the file (404 once it
    #   expired), while iterating
    def read_csv_rows(url, timeout: DEFAULT_TIMEOUT, transport: nil, &block)
      check(url, timeout, transport)
      transport ||= NetHTTPTransport.new
      return Enumerator.new { |rows| stream_rows(url, timeout, transport) { |row| rows << row } } unless block

      stream_rows(url, timeout, transport, &block)
      nil
    end

    # Saves the file behind a download link, streamed to disk. A file already at the path is
    # replaced only when the download succeeded.
    #
    #   size = Newsman::Download.save_csv_file(link, "/path/subscribed.csv")
    #
    # @param url [String] the link a +client.download.*+ call returned
    # @param path [String, Pathname] where to write the file
    # @param timeout [Numeric] the longest silence accepted, in seconds. Default 600.
    # @param transport [#open, nil] what makes the HTTP call; NetHTTPTransport by default
    # @return [Integer] the size of the saved file, in bytes
    # @raise [InvalidArgumentError] when the link is not an https URL or the path cannot be written
    # @raise [TransportError] when the download fails on the network
    # @raise [InvalidResponseError] when the link answers anything but the file (404 once it
    #   expired)
    def save_csv_file(url, path, timeout: DEFAULT_TIMEOUT, transport: nil)
      check(url, timeout, transport)
      target = read_path(path)
      transport ||= NetHTTPTransport.new
      # Downloaded next to the target and moved over it only when complete: a link that expired
      # or a network failure must not cost the file that was already there.
      partial = "#{target}.#{SecureRandom.hex(4)}.part"
      begin
        # Closed below, around the download.
        file = File.open(partial, File::WRONLY | File::CREAT | File::EXCL | File::BINARY) # rubocop:disable Style/FileOpen
      rescue SystemCallError, IOError
        raise InvalidArgumentError, "The file #{target} cannot be written."
      end

      size = 0
      complete = false
      begin
        file.binmode
        open_stream(url, timeout, transport) do |stream|
          while (piece = read_piece(stream, timeout)) && !piece.empty?
            file.write(piece)
            size += piece.bytesize
          end
        end
        file.close
        complete = true
      ensure
        # Whatever stopped it (an error, a throw, a thread killed): no partial file is left.
        unless complete
          file.close unless file.closed?
          remove(partial)
        end
      end

      begin
        File.rename(partial, target)
      rescue SystemCallError
        remove(partial)
        raise InvalidArgumentError, "The file #{target} cannot be written."
      end
      size
    end

    # -- what both do ------------------------------------------------------------------------

    def stream_rows(url, timeout, transport)
      open_stream(url, timeout, transport) do |stream|
        decoder = CSVText::Decoder.new
        parser = CSVText::Parser.new
        header = nil
        loop do
          piece = read_piece(stream, timeout)
          rows = parser.push(decoder.decode(piece, final: piece.empty?))
          rows.concat(parser.finish) if piece.empty?
          rows.each do |fields|
            if header.nil?
              header = fields
            else
              yield CSVText.record(header, fields)
            end
          end
          break if piece.empty?
        end
      end
    end

    # Opens the link, checks the status, yields the stream and closes it, also when the loop
    # was left early (a break, an error): the rest is not wanted.
    def open_stream(url, timeout, transport)
      stream = network(timeout) { transport.open(url, timeout) }
      begin
        status = stream.status.to_i
        refuse(stream, status, timeout) unless status == 200
        yield stream
      ensure
        begin
          stream.close
        rescue StandardError
          nil
        end
      end
    end

    def refuse(stream, status, timeout)
      body = "".b
      begin
        # The status is the news; the body only illustrates it.
        while body.bytesize < EXCERPT
          piece = read_piece(stream, timeout)
          break if piece.empty?

          body << piece.b
        end
      rescue StandardError
        nil
      end
      note = status == 404 ? " (it expired, or is used from another IP address)" : ""
      raise InvalidResponseError.new("The download link answered HTTP #{status}#{note}.",
                                     operation: "download", status: status,
                                     body: body.force_encoding(::Encoding::UTF_8).scrub("�"))
    end

    def read_piece(stream, timeout)
      piece = network(timeout) { stream.read }
      piece.nil? ? "".b : piece.to_s
    end

    # One step on the network; whatever fails there is reported as a TransportError.
    def network(timeout)
      yield
    rescue Newsman::Error
      raise
    rescue StandardError, Timeout::Error => e
      raise failure(e, timeout)
    end

    def failure(error, timeout)
      case error
      when Timeout::Error, Errno::ETIMEDOUT, IO::TimeoutError
        TransportError.new("The download failed: nothing received for #{format("%g", timeout)} seconds.",
                           reason_code: "TIMEOUT", timed_out: true, original: error)
      else
        text = error.message.to_s.strip
        text = "" if text == error.class.name # An error made without a message.
        reason, connection_failed = reason_of(error)
        TransportError.new("The download failed: #{text.empty? ? "no response" : text} (#{error.class.name}).",
                           reason_code: reason, connection_failed: connection_failed, original: error)
      end
    end

    def reason_of(error)
      case error
      when SocketError then ["DNS", true]
      when OpenSSL::SSL::SSLError then ["TLS", false]
      when Errno::ECONNREFUSED, Errno::EHOSTUNREACH, Errno::ENETUNREACH, Errno::EADDRNOTAVAIL then ["CONNECT", true]
      else [nil, false]
      end
    end

    # -- checks ------------------------------------------------------------------------------

    def check(url, timeout, transport)
      check_url(url)
      unless timeout.is_a?(Numeric) && timeout.real? && timeout.finite? && timeout.positive?
        raise InvalidArgumentError, "The timeout must be greater than zero (in seconds)."
      end
      return if transport.nil? || transport.respond_to?(:open)

      raise InvalidArgumentError, "The transport must have an open(url, timeout) method."
    end

    # Refuses what is not a download link: anything but https, or http to this machine.
    def check_url(url)
      bad = "The download link must be an https URL."
      raise InvalidArgumentError, bad unless url.is_a?(String) && !url.match?(BLANK)

      uri = begin
        URI.parse(url)
      rescue URI::Error, ArgumentError
        raise InvalidArgumentError, bad
      end
      host = uri.hostname.to_s
      return if !host.empty? && (uri.scheme == "https" || (uri.scheme == "http" && LOOPBACK.include?(host)))

      raise InvalidArgumentError, bad
    end

    def read_path(path)
      target = path.respond_to?(:to_path) ? path.to_path : path
      return target if target.is_a?(String) && !target.empty?

      raise InvalidArgumentError, "The path of the file must be a String or a Pathname."
    end

    def remove(path)
      File.unlink(path)
    rescue SystemCallError
      nil
    end

    private_class_method :stream_rows, :open_stream, :refuse, :read_piece, :network, :failure, :reason_of, :check,
                         :check_url, :read_path, :remove
  end
end
