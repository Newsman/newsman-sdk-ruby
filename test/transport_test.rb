# frozen_string_literal: true

require_relative "core_support"
require "socket"
require "zlib"

# The Net::HTTP transport, through real clients, against an HTTP server on this machine.
#
# Nothing leaves 127.0.0.1. The server answers by the first part of the path, so the endpoint of a
# client picks the behaviour: http://127.0.0.1:<port>/gzip answers every call gzip-encoded.
class TransportTest < Minitest::Test
  include CoreClient

  LISTS = [{ "list_id" => "1", "list_name" => "Clienți „fideli” €" }].freeze
  ENVELOPE = { "err" => true, "message" => "Invalid API Key", "code" => 403 }.freeze
  PROXY_VARIABLES = %w[http_proxy https_proxy all_proxy no_proxy HTTP_PROXY HTTPS_PROXY ALL_PROXY NO_PROXY].freeze

  # A small HTTP/1.1 server in a thread.
  class LocalServer
    Seen = Struct.new(:verb, :path, :headers, :body, :connection)

    attr_reader :port, :seen

    def initialize
      @server = TCPServer.new("127.0.0.1", 0)
      @port = @server.addr[1]
      @seen = []
      @connections = 0
      @hung_up = 0
      @lock = Mutex.new
      @stopped = false
      @thread = Thread.new { serve }
    end

    def url(behaviour) = "http://127.0.0.1:#{port}/#{behaviour}"
    def paths = @lock.synchronize { @seen.map(&:path) }
    # The connections the requests for a path came on.
    def connections_of(path) = @lock.synchronize { @seen.select { |s| s.path == path }.map(&:connection) }
    def connections = @lock.synchronize { @connections }

    def stop
      @stopped = true
      @server.close
      @thread.join(1)
    end

    private

    def serve
      loop do
        socket = @server.accept
        Thread.new(socket) { |client| talk(client) }
      end
    rescue IOError, SystemCallError
      nil
    end

    def talk(socket)
      connection = @lock.synchronize { @connections += 1 }
      loop do
        line = socket.gets or break
        break unless line.match?(%r{\A[A-Z]+ \S+ HTTP/1\.[01]\r\n\z})

        method, path = line.split
        headers = {}
        while (header = socket.gets) && header != "\r\n"
          name, value = header.split(":", 2)
          headers[name.downcase] = value.strip
        end
        body = headers["content-length"] ? socket.read(headers["content-length"].to_i) : "".b
        @lock.synchronize { @seen << Seen.new(method, path, headers, body, connection) }
        break unless answer(socket, method == "CONNECT" ? "connect" : path.split("/")[1])
      end
    rescue IOError, SystemCallError
      nil
    ensure
      socket.close
    end

    # Answers one request; false to close the connection.
    def answer(socket, behaviour)
      case behaviour
      when "json", "target" then send_answer(socket, 200, JSON.generate(LISTS))
      when "error" then send_answer(socket, 400, JSON.generate(ENVELOPE))
      when "redirect" then send_answer(socket, 302, "", "Location" => "#{url("target")}/list/all")
      when "gzip" then send_answer(socket, 200, Zlib.gzip(JSON.generate(LISTS)), "Content-Encoding" => "gzip")
      when "badgzip" then send_answer(socket, 200, "this is not gzip data", "Content-Encoding" => "gzip")
      when "slow"
        sleep 0.01 until @stopped
        false
      when "close" then send_answer(socket, 200, JSON.generate(LISTS), "Connection" => "close") && false
      when "hangup" then false
      when "flaky"
        # Hangs up on every other request, the first included.
        hang_up = @lock.synchronize { (@hung_up += 1).odd? }
        hang_up ? false : send_answer(socket, 200, JSON.generate(LISTS))
      when "chunked" then send_chunked(socket)
      when "large" then send_answer(socket, 200, JSON.generate(["x" * 1000] * 300))
      when "csv" then send_answer(socket, 200, "id,subject\n1,Salut „lume”\n",
                                  "Content-Type" => "text/csv;charset=UTF-8")
      when "connect" then send_answer(socket, 403, "")
      else send_answer(socket, 404, "")
      end
    end

    def send_answer(socket, status, body, headers = {})
      body = body.b
      head = { "Content-Type" => "application/json" }.merge(headers).merge("Content-Length" => body.bytesize.to_s)
      socket.write("HTTP/1.1 #{status} X\r\n#{head.map { |name, value| "#{name}: #{value}\r\n" }.join}\r\n")
      socket.write(body)
      true
    end

    def send_chunked(socket)
      socket.write("HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nTransfer-Encoding: chunked\r\n\r\n")
      JSON.generate(LISTS).b.scan(/.{1,7}/mn).each do |piece|
        socket.write("#{piece.bytesize.to_s(16)}\r\n#{piece}\r\n")
        socket.flush
      end
      socket.write("0\r\n\r\n")
      true
    end
  end

  def server = (@@server ||= LocalServer.new) # rubocop:disable Style/ClassVars
  Minitest.after_run { @@server&.stop }

  def setup
    @proxies = PROXY_VARIABLES.to_h { |name| [name, ENV.delete(name)] }
  end

  def teardown
    @proxies.each { |name, value| value.nil? ? ENV.delete(name) : ENV[name] = value }
  end

  def client(endpoint, **) = Newsman::Client.new(TEST_TOKEN, endpoint: endpoint, max_retries: 0, **)

  def closed_port
    probe = TCPServer.new("127.0.0.1", 0)
    probe.addr[1]
  ensure
    probe.close
  end

  test "returns a json answer" do
    assert_equal LISTS, client(server.url("json")).call("list.all")
    assert_equal ["GET", "/json/list/all", ""], [server.seen.last.verb, server.seen.last.path, server.seen.last.body]
  end

  test "raises the error envelope that comes with http 400" do
    error = assert_raises(Newsman::AuthenticationError) { client(server.url("error")).call("list.all") }

    assert_equal [403, 400, "Invalid API Key"], [error.code, error.status, error.message]
  end

  test "does not follow a redirect" do
    error = assert_raises(Newsman::InvalidResponseError) { client(server.url("redirect")).call("list.all") }

    assert_equal 302, error.status
    assert_includes server.paths, "/redirect/list/all"
    # The API key did not travel to where the redirect points.
    assert_empty server.paths.grep(%r{\A/target})
  end

  test "the authorization and user agent headers arrive" do
    client(server.url("json"), user_agent_suffix: "MyShop/2.1").call("list.all")

    headers = server.seen.last.headers

    assert_equal "Bearer #{TEST_TOKEN}", headers["authorization"]
    assert_match %r{\Anewsman-sdk-ruby/\S+ ruby/\d+\.\d+\.\d+ MyShop/2\.1\z}, headers["user-agent"]
    assert_equal "application/json", headers["accept"]
    assert_equal "127.0.0.1:#{server.port}", headers["host"]
    refute headers.key?("content-type")
  end

  test "decodes a gzip encoded answer" do
    assert_equal LISTS, client(server.url("gzip")).call("list.all")
    # The transport asked for it.
    assert_includes server.seen.last.headers["accept-encoding"], "gzip"
  end

  test "reads an answer sent in pieces and a large one" do
    assert_equal LISTS, client(server.url("chunked")).call("list.all")
    assert_equal ["x" * 1000] * 300, client(server.url("large")).call("list.all")
  end

  test "returns csv text" do
    text = client(server.url("csv")).newsletter.all_csv(list_id: 1)

    assert_equal "id,subject\n1,Salut „lume”\n", text
    assert_equal ::Encoding::UTF_8, text.encoding
    assert_equal "/csv/newsletter/all.csv?list_id=1", server.seen.last.path
    assert_equal "text/csv, application/json", server.seen.last.headers["accept"]
  end

  test "call gives the status the headers in lower case and the body as text" do
    request = Newsman::HTTPRequest.new(http_method: "GET", url: "#{server.url("error")}/list/all",
                                       headers: { "Accept" => "application/json" }, body: nil)

    response = Newsman::NetHTTPTransport.new.call(request, 5)

    # Whatever the status: telling an error from an answer is the work of the client.
    assert_equal 400, response.status
    assert_equal "application/json", response.headers["content-type"]
    assert_equal "application/json", response.content_type
    assert(response.headers.keys.all? { |name| name == name.downcase })
    assert_equal ENVELOPE, JSON.parse(response.body)
  end

  test "a slow answer raises a transport error within about the timeout and is sent once" do
    before = server.paths.count("/slow/list/all")
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    error = assert_raises(Newsman::TransportError) { client(server.url("slow"), timeout: 0.25).call("list.all") }

    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    assert_predicate error, :timed_out?
    refute_predicate error, :connection_failed?
    assert_equal "TIMEOUT", error.reason_code
    assert_equal "The request to 127.0.0.1:#{server.port} failed: no answer within 0.25 seconds.", error.message
    assert_includes 0.2..1.5, elapsed
    # Net::HTTP does not send it a second time behind the back of the client.
    assert_equal before + 1, server.paths.count("/slow/list/all")
  end

  test "a closed port raises a transport error that says nothing was sent" do
    port = closed_port

    error = assert_raises(Newsman::TransportError) do
      client("http://127.0.0.1:#{port}/v2").call("subscriber.saveSubscribe", list_id: 1)
    end

    assert_predicate error, :connection_failed?
    refute_predicate error, :timed_out?
    assert_equal "CONNECT", error.reason_code
    assert_match(/\AThe request to 127\.0\.0\.1:#{port} failed: /, error.message)
    refute_nil error.original
    refute_includes "#{error.message} #{error.inspect} #{error.original.inspect}", KEY
  end

  test "a connection the server hangs up on is not a connection that failed and is sent once" do
    before = server.paths.count("/hangup/list/all")

    error = assert_raises(Newsman::TransportError) { client(server.url("hangup")).call("list.all") }

    # The request left: only a call that reads is tried again after this.
    refute_predicate error, :connection_failed?
    refute_predicate error, :timed_out?
    assert_equal before + 1, server.paths.count("/hangup/list/all")
  end

  test "a read is tried again on a new connection after the server hung up" do
    before = server.connections_of("/flaky/list/all").length

    assert_equal LISTS, client(server.url("flaky"), max_retries: 1, retry_delay: 0).call("list.all")
    # Two requests, on two connections. Counting only this path keeps out the connections of
    # the other tests, which share the server.
    used = server.connections_of("/flaky/list/all").drop(before)

    assert_equal 2, used.length
    assert_equal 2, used.uniq.length
  end

  test "a connection the server closes is not used again" do
    before = server.connections
    close = client(server.url("close"))

    assert_equal [LISTS, LISTS], [close.call("list.all"), close.call("list.all")]
    assert_equal 2, server.connections - before
  end

  test "a post body arrives intact with text that is not ascii" do
    params = { "list_id" => 14_794, "email" => "ștefan@newsman.dev", "firstname" => "Ștefan „Țăran” 🚀",
               "lastname" => nil, "ip" => "203.0.113.10", "props" => { "oraș" => "Iași", "notă" => "100 €" } }

    client(server.url("json")).call("subscriber.saveSubscribe", params)

    seen = server.seen.last

    assert_equal ["POST", "/json/subscriber/saveSubscribe"], [seen.verb, seen.path]
    assert_equal "application/json", seen.headers["content-type"]
    assert_equal seen.body.bytesize, seen.headers["content-length"].to_i
    assert_equal params, JSON.parse(seen.body.dup.force_encoding(::Encoding::UTF_8))
    # Sent as UTF-8, not as \u escapes.
    assert_includes seen.body, "Ștefan „Țăran” 🚀".b
  end

  test "raises a transport error for gzip data that cannot be read" do
    error = assert_raises(Newsman::TransportError) { client(server.url("badgzip")).call("list.all") }

    refute_predicate error, :connection_failed?
    assert_kind_of Zlib::Error, error.original
  end

  test "talking tls to a server that does not is a connection that was not made" do
    before = server.seen.length

    error = assert_raises(Newsman::TransportError) do
      client("https://127.0.0.1:#{server.port}/json", timeout: 5).call("subscriber.saveSubscribe", list_id: 1)
    end

    # No request left, so nothing can have been done: a write may be tried again.
    assert_predicate error, :connection_failed?
    refute_predicate error, :timed_out?
    assert_equal before, server.seen.length
  end

  test "a timeout too short to connect is a timeout and says nothing was sent" do
    error = assert_raises(Newsman::TransportError) { client(server.url("json"), timeout: 1e-9).call("list.all") }

    assert_equal [true, "TIMEOUT"], [error.timed_out?, error.reason_code]
    assert_predicate error, :connection_failed?
    assert_match(/no connection within/, error.message)
  end

  test "names the host in its errors without the credentials of the address" do
    transport = Newsman::NetHTTPTransport.new

    assert_equal "api.newsman.app", transport.send(:host_of, URI("https://api.newsman.app/v2/list/all?x=1"))
    assert_equal "localhost:8377", transport.send(:host_of, URI("http://user:secret@localhost:8377/v2/"))
    assert_equal "the API", transport.send(:host_of, nil)
    assert_equal "the API", transport.send(:host_of, URI(""))
  end

  # An address of this machine that is not a loopback one: a proxy is used for it, and a call to
  # it never leaves the machine.
  def own_address
    address = Socket.ip_address_list.find { |a| a.ipv4? && !a.ipv4_loopback? }
    address ? address.ip_address : skip("This machine has no address other than the loopback one.")
  end

  test "an https call asks the proxy of the environment for a tunnel and shows it no api key" do
    target = own_address
    ENV["https_proxy"] = "http://user:p%40ss@127.0.0.1:#{server.port}"
    before = server.seen.length

    # The server of the tests is no proxy: it refuses the tunnel.
    error = assert_raises(Newsman::TransportError) { client("https://#{target}/v2", timeout: 5).call("list.all") }

    asked = server.seen[before..]

    assert_equal 1, asked.length
    assert_equal ["CONNECT", "#{target}:443"], [asked[0].verb, asked[0].path]
    assert_equal "Basic #{["user:p@ss"].pack("m0")}", asked[0].headers["proxy-authorization"]
    refute asked[0].headers.key?("authorization")
    refute_includes asked.inspect, KEY
    assert_predicate error, :connection_failed?
    assert_match(/\AThe request to #{Regexp.escape(target)} failed: /, error.message)
    refute_includes error.message, "p@ss"
  end

  test "leaves the proxy out for the hosts of no proxy and for this machine" do
    target = own_address
    port = closed_port
    ENV["https_proxy"] = ENV["http_proxy"] = "http://127.0.0.1:#{server.port}"
    ENV["no_proxy"] = target
    before = server.seen.length

    assert_equal LISTS, client(server.url("json")).call("list.all")
    # Straight to the address, where nothing listens: refused without a CONNECT.
    error = assert_raises(Newsman::TransportError) { client("https://#{target}:#{port}/v2").call("list.all") }
    assert_equal "CONNECT", error.reason_code
    assert_equal ["/json/list/all"], server.seen[before..].map(&:path)
  end

  test "hands each net http to the configure hook before it starts" do
    given = []
    transport = Newsman::NetHTTPTransport.new(configure: lambda { |http|
      given << [http.started?, http.read_timeout, http.max_retries]
    })

    assert_equal LISTS, client(server.url("json"), transport: transport, timeout: 7).call("list.all")
    assert_equal [[false, 7, 0]], given
  end

  test "a request shows no query string and no token when inspected" do
    request = Newsman::HTTPRequest.new(http_method: "GET", headers: { "Authorization" => "Bearer #{TEST_TOKEN}" },
                                       url: "https://api.newsman.app/v2/subscriber/getByEmail?list_id=1&email=ana%40newsman.dev",
                                       body: nil)

    assert_equal "#<Newsman::HTTPRequest GET https://api.newsman.app/v2/subscriber/getByEmail?... " \
                 'headers={"Authorization" => "Bearer ***"}>'.sub(" => ", RUBY_VERSION >= "3.4" ? " => " : "=>"),
                 request.inspect
    assert_equal request.inspect, request.to_s
    refute_includes request.to_s, KEY
  end

  test "an answer gives its content type" do
    assert_equal "text/csv",
                 Newsman::HTTPResponse.new(status: 200, headers: { "content-type" => "text/csv" },
                                           body: "a\n").content_type
    assert_equal "text/csv",
                 Newsman::HTTPResponse.new(status: 200, headers: { "Content-Type" => "text/csv" },
                                           body: "").content_type
    assert_equal "", Newsman::HTTPResponse.new(status: 204).content_type
  end
end
