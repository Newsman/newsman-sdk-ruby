# frozen_string_literal: true

require_relative "test_helper"
require_relative "../lib/newsman/download"
require "pathname"
require "socket"
require "tmpdir"

# Reading and saving the CSV file behind a download link.
class DownloadTest < Minitest::Test
  Download = Newsman::Download
  LINK = "https://newsman.app/download/abc.csv"

  CSV = "﻿\"email\",\"firstname\",\"note\"\r\n" \
        "\"ana@newsman.dev\",\"Ana\",\"says \"\"hi\"\", twice\"\r\n" \
        "\r\n" \
        "ion@newsman.dev,Ion,\"two\nlines\"\r\n" \
        "\"șt@newsman.dev\",\"Ștefan\"\r\n" \
        "last@newsman.dev,,"

  RECORDS = [
    { "email" => "ana@newsman.dev", "firstname" => "Ana", "note" => 'says "hi", twice' },
    { "email" => "ion@newsman.dev", "firstname" => "Ion", "note" => "two\nlines" },
    { "email" => "șt@newsman.dev", "firstname" => "Ștefan", "note" => "" },
    { "email" => "last@newsman.dev", "firstname" => "", "note" => "" }
  ].freeze

  # One answer of Serving.
  class Stream
    attr_reader :status, :reads

    def initialize(serving)
      @serving = serving
      @offset = 0
      @status = serving.status
      @reads = 0
      @closed = false
    end

    def read
      @reads += 1
      raise @serving.error if @serving.fail_at_read && @reads >= @serving.fail_at_read

      size = @serving.piece_size.zero? ? @serving.body.bytesize : @serving.piece_size
      piece = @serving.body.byteslice(@offset, size) || "".b
      @offset += size
      piece
    end

    def close = @closed = true
    def closed? = @closed
  end

  # A transport that answers with the bytes in pieces of the given size. The error is what the
  # call raises, or the read number fail_at_read raises when that is given.
  class Serving
    attr_reader :body, :status, :piece_size, :error, :fail_at_read, :calls, :streams

    def initialize(body = "", status = 200, piece_size = 0, error: nil, fail_at_read: nil)
      @body = body.b
      @status = status
      @piece_size = piece_size
      @error = error
      @fail_at_read = fail_at_read
      @calls = []
      @streams = []
    end

    def open(url, timeout)
      @calls << [url, timeout]
      raise @error if @error && @fail_at_read.nil?

      stream = Stream.new(self)
      @streams << stream
      stream
    end
  end

  def rows(url, served = nil, limit: nil, **options)
    options[:transport] = served if served
    found = []
    Download.read_csv_rows(url, **options) do |row|
      found << row
      break if limit && found.length >= limit
    end
    found
  end

  def save(url, path, served = nil, **options)
    options[:transport] = served if served
    Download.save_csv_file(url, path, **options)
  end

  def raised
    yield

    flunk "Nothing was raised."
  rescue Newsman::Error => e
    e
  end

  # -- reading the rows of a download -------------------------------------------------------

  test "reads the rows as records keyed by the header" do
    served = Serving.new(CSV)

    assert_equal RECORDS, rows(LINK, served)
    assert_equal [[LINK, 600]], served.calls
    assert_equal [true], served.streams.map(&:closed?)
  end

  test "reads the same when the file arrives a few bytes at a time" do
    [1, 2, 3, 7].each do |size|
      assert_equal RECORDS, rows(LINK, Serving.new(CSV, 200, size)), "by #{size}"
    end
  end

  test "gives an enumerator that makes the call only when the first row is asked for" do
    served = Serving.new(CSV)

    found = Download.read_csv_rows(LINK, transport: served)

    assert_instance_of Enumerator, found
    assert_empty served.calls
    assert_equal RECORDS.first(2), found.first(2)
    assert_equal [true], served.streams.map(&:closed?)
    assert_equal RECORDS, found.to_a
  end

  test "gives nothing for an empty file or a file with only a header" do
    assert_empty rows(LINK, Serving.new(""))
    assert_empty rows(LINK, Serving.new("email,firstname\n"))
  end

  test "gives a row shorter than the header empty values and drops what is beyond it" do
    assert_equal [{ "a" => "1", "b" => "" }, { "a" => "1", "b" => "2" }], rows(LINK, Serving.new("a,b\n1\n1,2,3\n"))
  end

  test "reads bytes that are not utf8 without failing" do
    assert_equal [{ "name" => "Jos�" }], rows(LINK, Serving.new("name\nJos\xE9\n".b))
  end

  test "refuses an address that is not a download link at once" do
    ["http://newsman.app/x.csv", "file:///etc/passwd", "ftp://newsman.app/x", "not a url", "", "https://",
     "https://newsman.app/a b.csv", " https://newsman.app/x.csv", "https://newsman.app:port/x.csv",
     "https://newsman.app/é.csv", nil, :link].each do |url|
      served = Serving.new(CSV)

      error = assert_raises(Newsman::InvalidArgumentError, url.inspect) do
        Download.read_csv_rows(url, transport: served)
      end

      assert_equal "The download link must be an https URL.", error.message
      assert_empty served.calls
    end
  end

  test "accepts plain http for this machine only" do
    ["http://127.0.0.1:8080/x.csv", "http://localhost/x.csv", "http://[::1]:8080/x.csv"].each do |url|
      assert_equal [{ "a" => "1" }], rows(url, Serving.new("a\n1\n")), url
    end
  end

  test "reports a link that expired" do
    served = Serving.new("Not found", 404)

    error = raised { rows(LINK, served) }

    assert_kind_of Newsman::InvalidResponseError, error
    assert_equal [404, "download"], [error.status, error.operation]
    assert_equal "The download link answered HTTP 404 (it expired, or is used from another IP address).",
                 error.message
    assert_equal "Not found", error.body_excerpt
    assert_equal [true], served.streams.map(&:closed?)
  end

  test "reports another answer with its status even when its body cannot be read" do
    served = Serving.new("", 500, error: IOError.new("gone"), fail_at_read: 1)

    error = raised { rows(LINK, served) }

    assert_kind_of Newsman::InvalidResponseError, error
    assert_equal "The download link answered HTTP 500.", error.message
    assert_equal "", error.body_excerpt
  end

  test "keeps only the start of a long answer that is not the file" do
    served = Serving.new("x" * 100_000, 503, 1000)

    error = raised { rows(LINK, served) }

    assert_kind_of Newsman::InvalidResponseError, error
    assert_equal "x" * 500, error.body_excerpt
    assert_equal 2, served.streams[0].reads
  end

  test "does not take a redirect for the file" do
    error = raised { rows(LINK, Serving.new("", 302)) }

    assert_kind_of Newsman::InvalidResponseError, error
    assert_equal 302, error.status
  end

  test "reports a network failure as a transport error" do
    cut = IOError.new("socket hang up")

    error = raised { rows(LINK, Serving.new(error: cut)) }

    assert_kind_of Newsman::TransportError, error
    assert_equal "The download failed: socket hang up (IOError).", error.message
    assert_same cut, error.original
    assert_same cut, error.cause
    refute_predicate error, :timed_out?
    assert_nil error.reason_code
  end

  test "reports a connection refused as a failure to connect" do
    error = raised { rows(LINK, Serving.new(error: Errno::ECONNREFUSED.new)) }

    assert_equal ["CONNECT", true], [error.reason_code, error.connection_failed?]
  end

  test "reports a failure that says nothing about itself" do
    error = raised { rows(LINK, Serving.new(error: IOError.new)) }

    assert_kind_of Newsman::TransportError, error
    assert_equal "The download failed: no response (IOError).", error.message
  end

  test "reports a failure in the middle of the file after the rows before it" do
    served = Serving.new("a\n1\n2\n3\n", 200, 4, error: IOError.new("cut"), fail_at_read: 2)
    seen = []

    error = raised { Download.read_csv_rows(LINK, transport: served) { |row| seen << row } }

    assert_kind_of Newsman::TransportError, error
    assert_equal "The download failed: cut (IOError).", error.message
    assert_equal [{ "a" => "1" }], seen
    assert_equal [true], served.streams.map(&:closed?)
  end

  test "passes on an error of the sdk a transport raises" do
    given = Newsman::TransportError.new("The proxy refused the call.", reason_code: "PROXY")

    assert_same(given, raised { rows(LINK, Serving.new(error: given)) })
  end

  test "gives up when nothing arrives for longer than the timeout" do
    served = Serving.new(error: Timeout::Error.new("timed out"))

    error = raised { rows(LINK, served, timeout: 0.02) }

    assert_kind_of Newsman::TransportError, error
    assert_predicate error, :timed_out?
    assert_equal "TIMEOUT", error.reason_code
    assert_equal "The download failed: nothing received for 0.02 seconds.", error.message
    assert_equal [[LINK, 0.02]], served.calls
  end

  test "gives up when the file stops arriving for longer than the timeout" do
    served = Serving.new("a\n1\n2\n", 200, 4, error: Net::ReadTimeout.new, fail_at_read: 2)

    error = raised { rows(LINK, served, timeout: 90) }

    assert_kind_of Newsman::TransportError, error
    assert_predicate error, :timed_out?
    assert_equal "The download failed: nothing received for 90 seconds.", error.message
  end

  test "stops the download when the caller leaves the loop" do
    served = Serving.new(CSV, 200, 1)

    assert_equal RECORDS.first(1), rows(LINK, served, limit: 1)
    assert_equal [true], served.streams.map(&:closed?)
    assert_operator served.streams[0].reads, :<, served.body.bytesize
  end

  test "refuses a timeout that is not a positive number" do
    [0, -5, Float::INFINITY, Float::NAN, "30", nil, true, Complex(1, 1)].each do |timeout|
      served = Serving.new(CSV)

      error = assert_raises(Newsman::InvalidArgumentError, timeout.inspect) do
        Download.read_csv_rows(LINK, transport: served, timeout: timeout)
      end

      assert_kind_of Newsman::Error, error
      assert_equal "The timeout must be greater than zero (in seconds).", error.message
      assert_empty served.calls
    end
  end

  test "refuses a transport that cannot open a link" do
    error = assert_raises(Newsman::InvalidArgumentError) { Download.read_csv_rows(LINK, transport: Object.new) }

    assert_equal "The transport must have an open(url, timeout) method.", error.message
  end

  # -- saving a download to a file ----------------------------------------------------------

  test "writes the file and gives back its size" do
    Dir.mktmpdir do |dir|
      path = Pathname(dir) / "subscribed.csv"
      served = Serving.new(CSV, 200, 5)

      size = save(LINK, path, served)

      assert_equal CSV.b, path.binread
      assert_equal CSV.bytesize, size
      assert_equal ["subscribed.csv"], Dir.children(dir)
      assert_equal [[LINK, 600]], served.calls
      assert_equal [true], served.streams.map(&:closed?)
    end
  end

  test "takes the path as a string too" do
    Dir.mktmpdir do |dir|
      path = File.join(dir, "subscribed.csv")

      assert_equal 4, save(LINK, path, Serving.new("a\n1\n"), timeout: 5)
      assert_equal "a\n1\n", File.binread(path)
    end
  end

  test "replaces the file that was already there" do
    Dir.mktmpdir do |dir|
      path = File.join(dir, "subscribed.csv")
      File.write(path, "old")

      save(LINK, path, Serving.new("new\n"))

      assert_equal "new\n", File.read(path)
    end
  end

  test "leaves no file after a 404 and keeps the file that was already there" do
    Dir.mktmpdir do |dir|
      kept = File.join(dir, "kept.csv")
      File.write(kept, "old")

      [File.join(dir, "fresh.csv"), kept].each do |path|
        assert_kind_of(Newsman::InvalidResponseError, raised { save(LINK, path, Serving.new("gone", 404)) })
      end

      assert_equal ["kept.csv"], Dir.children(dir)
      assert_equal "old", File.read(kept)
    end
  end

  test "leaves no file after a download that broke half way" do
    Dir.mktmpdir do |dir|
      kept = File.join(dir, "kept.csv")
      File.write(kept, "old")
      served = Serving.new("a\n1\n2\n", 200, 2, error: IOError.new("cut"), fail_at_read: 3)

      assert_kind_of(Newsman::TransportError, raised { save(LINK, kept, served) })
      assert_equal ["kept.csv"], Dir.children(dir)
      assert_equal "old", File.read(kept)
      assert_equal [true], served.streams.map(&:closed?)
    end
  end

  test "leaves no file when the loop is stopped by something that is not an error" do
    Dir.mktmpdir do |dir|
      stopping = Serving.new("a\n1\n", 200, 1)
      stopping.define_singleton_method(:open) do |url, timeout|
        stream = super(url, timeout)
        stream.define_singleton_method(:read) { throw :stop }
        stream
      end

      catch(:stop) { save(LINK, File.join(dir, "x.csv"), stopping) }

      assert_empty Dir.children(dir)
    end
  end

  test "refuses a file address and a path that cannot be written without using the link" do
    Dir.mktmpdir do |dir|
      served = Serving.new(CSV)

      first = raised { save("file:///etc/passwd", File.join(dir, "x.csv"), served) }
      second = raised { save(LINK, File.join(dir, "missing", "x.csv"), served) }
      third = raised { save(LINK, 12, served) }
      fourth = raised { save(LINK, "", served) }

      assert_kind_of Newsman::InvalidArgumentError, first
      assert_kind_of Newsman::InvalidArgumentError, second
      assert_includes second.message, "cannot be written"
      assert_kind_of SystemCallError, second.cause
      assert_equal "The path of the file must be a String or a Pathname.", third.message
      assert_equal third.message, fourth.message
      assert_empty served.calls
      assert_empty Dir.children(dir)
    end
  end

  test "leaves no partial file behind when the finished download cannot be moved in place" do
    Dir.mktmpdir do |dir|
      # The target is a folder that is not empty: the download works, the move cannot.
      target = File.join(dir, "export.csv")
      FileUtils.mkdir_p(File.join(target, "inside"))

      error = raised { save(LINK, target, Serving.new("a,b\n1,2\n")) }

      assert_kind_of Newsman::InvalidArgumentError, error
      assert_equal "The file #{target} cannot be written.", error.message
      assert_kind_of SystemCallError, error.cause
      assert_equal ["export.csv"], Dir.children(dir)
      assert File.directory?(File.join(target, "inside"))
    end
  end

  # -- the transport of the SDK, against a server on this machine ---------------------------

  # A web server on 127.0.0.1 that plays the download host.
  class Site
    attr_reader :seen

    def initialize
      @server = TCPServer.new("127.0.0.1", 0)
      @seen = {}
      @clients = []
      @thread = Thread.new { serve }
    end

    def base = "http://127.0.0.1:#{@server.addr[1]}"

    def stop
      @thread.kill
      @thread.join
      @clients.each { |client| client.close unless client.closed? }
      @server.close
    end

    private

    def serve
      loop do
        client = @server.accept
        @clients << client
        Thread.new(client) { |connection| answer(connection) }
      end
    end

    def answer(connection)
      path = connection.gets.to_s.split[1]
      headers = {}
      while (line = connection.gets) && line != "\r\n"
        name, value = line.chomp.split(": ", 2)
        headers[name.downcase] = value
      end
      @seen[path] = headers
      body = CSV.b
      case path
      when "/subscribed.csv" then reply(connection, 200, body)
      when "/gone.csv" then reply(connection, 404, "Not found")
      when "/moved.csv" then reply(connection, 302, "", "Location: /subscribed.csv\r\n")
      when "/stalls.csv"
        # The start of the file, then silence.
        connection.write("HTTP/1.1 200 OK\r\nContent-Length: #{body.bytesize}\r\n\r\n#{body.byteslice(0, 40)}")
        sleep 10
      else
        sleep 10 # Silence from the start.
      end
    rescue IOError, SystemCallError
      nil
    end

    def reply(connection, status, body, extra = "")
      connection.write("HTTP/1.1 #{status} X\r\nContent-Type: text/csv\r\nContent-Length: #{body.bytesize}\r\n" \
                       "Connection: close\r\n#{extra}\r\n#{body}")
      connection.close
    end
  end

  def with_site
    site = Site.new
    yield site
  ensure
    site&.stop
  end

  test "the transport of the sdk downloads a file" do
    with_site do |site|
      Dir.mktmpdir do |dir|
        link = "#{site.base}/subscribed.csv"

        assert_equal RECORDS, rows(link)
        assert_equal CSV.bytesize, save(link, File.join(dir, "subscribed.csv"))
        assert_equal CSV.b, File.binread(File.join(dir, "subscribed.csv"))
      end
    end
  end

  test "the transport of the sdk sends the link and nothing of the account" do
    with_site do |site|
      rows("#{site.base}/subscribed.csv")

      sent = site.seen["/subscribed.csv"]

      assert_equal "newsman-sdk-ruby", sent["user-agent"]
      refute_includes sent, "authorization"
      refute_includes sent, "cookie"
    end
  end

  test "the transport of the sdk reports a link that expired" do
    with_site do |site|
      error = raised { rows("#{site.base}/gone.csv") }

      assert_kind_of Newsman::InvalidResponseError, error
      assert_equal [404, "Not found"], [error.status, error.body_excerpt]
    end
  end

  test "the transport of the sdk does not follow a redirect" do
    with_site do |site|
      error = raised { rows("#{site.base}/moved.csv") }

      assert_kind_of Newsman::InvalidResponseError, error
      assert_equal 302, error.status
      refute_includes site.seen, "/subscribed.csv"
    end
  end

  test "the transport of the sdk gives up on silence" do
    with_site do |site|
      %w[/silent.csv /stalls.csv].each do |path|
        error = raised { rows("#{site.base}#{path}", timeout: 0.05) }

        assert_kind_of Newsman::TransportError, error
        assert_predicate error, :timed_out?
        assert_equal "The download failed: nothing received for 0.05 seconds.", error.message
      end
    end
  end

  test "the transport of the sdk reports a host that does not answer" do
    port = TCPServer.open("127.0.0.1", 0) { |taken| taken.addr[1] }
    # Nothing listens on the port any more.

    error = raised { rows("http://127.0.0.1:#{port}/x.csv", timeout: 5) }

    assert_kind_of Newsman::TransportError, error
    refute_predicate error, :timed_out?
    assert_predicate error, :connection_failed?
    assert error.message.start_with?("The download failed: ")
  end

  test "the transport of the sdk goes through the proxy it is given" do
    # A link works only from the address that asked for it: the proxy must not be skipped.
    listener = TCPServer.new("127.0.0.1", 0)
    asked = []
    proxy = Thread.new do
      connection = listener.accept
      asked << connection.readpartial(4096)
      # The tunnel is "made" and then cut: no host is called, the download fails.
      connection.write("HTTP/1.1 200 Connection established\r\n\r\n")
      connection.close
    end
    transport = Download::NetHTTPTransport.new(proxy: "http://127.0.0.1:#{listener.addr[1]}")

    error = raised { Download.read_csv_rows(LINK, timeout: 5, transport: transport).to_a }
    proxy.join
    listener.close

    assert asked[0].start_with?("CONNECT newsman.app:443 ")
    assert_kind_of Newsman::TransportError, error
    assert error.message.start_with?("The download failed: ")
    refute_predicate error, :timed_out?
  end

  test "the transport of the sdk refuses a proxy that is not an address" do
    [3128, "proxy:3128", "ftp://proxy", true].each do |proxy|
      error = assert_raises(Newsman::InvalidArgumentError) { Download::NetHTTPTransport.new(proxy: proxy) }

      assert_equal "The proxy must be a URL: http://host:port.", error.message
    end
  end

  test "the transport of the sdk checks the certificate and lets you set the tls settings" do
    seen = []
    configure = lambda do |http|
      seen << [http.use_ssl?, http.verify_mode, http.proxy?]
      raise "stop here"
    end
    transport = Download::NetHTTPTransport.new(proxy: false, configure: configure)

    error = raised { Download.read_csv_rows(LINK, transport: transport).to_a }

    assert_equal [[true, OpenSSL::SSL::VERIFY_PEER, false]], seen
    assert_equal "The download failed: stop here (RuntimeError).", error.message
  end
end
