# frozen_string_literal: true

require "json"
require_relative "agent"

module Newsman
  # A Model Context Protocol server over a pair of text streams (the "stdio" transport): one
  # JSON-RPC message per line in, one per line out. It lets an AI agent explore the NewsMAN API
  # and call it, with the four tools of Newsman::Agent:
  #
  #   newsman_list_operations      find operations
  #   newsman_describe_operation   parameters, answer and errors of one operation
  #   newsman_read                 call an operation that only reads
  #   newsman_write                call an operation that changes something (only with writes allowed)
  #
  # Safety: without allow_writes there is no write tool at all. With it, an operation that sends
  # messages or deletes runs only when the agent passes "confirm": true, and "dry_run": true shows
  # the request without sending it. allow narrows the operations the agent can see and call.
  #
  # It is what the command "newsman mcp [--allow-writes] [--allow=PATTERN ...]" runs. In a
  # program of your own:
  #
  #   server = Newsman::MCP::Server.new(client, allow: ["list.all", "subscriber.*"])
  #   server.run($stdin, $stdout)   # serves until the input ends
  #
  # The streams carry UTF-8; every character is written as itself.
  module MCP
    # The versions of the protocol the server speaks, newest first.
    PROTOCOL_VERSIONS = %w[2025-06-18 2025-03-26 2024-11-05].freeze

    # The JSON-RPC error codes the server answers with.
    PARSE_ERROR = -32_700
    INVALID_REQUEST = -32_600
    METHOD_NOT_FOUND = -32_601
    INVALID_PARAMS = -32_602
    INTERNAL_ERROR = -32_603

    # The NewsMAN tools for an AI agent, served over the Model Context Protocol.
    #
    #   server = Newsman::MCP::Server.new(client, allow_writes: true, allow: ["subscriber.*"])
    #   server.run($stdin, $stdout)
    class Server
      # A JSON-RPC error: the request itself is wrong.
      class RPCError < StandardError
        attr_reader :code

        def initialize(message, code)
          super(message)
          @code = code
        end
      end
      private_constant :RPCError

      # @return [Newsman::Agent::Tools] the tools the server serves
      attr_reader :tools

      # @param client [Newsman::Client] the server calls the API with its account
      # @param allow_writes [Boolean] offer the write tool. Off by default: the server only reads.
      # @param allow [Enumerable<String>] patterns of the operations offered: an operation id, or
      #   a namespace with a star ("subscriber.*"). Empty for all.
      # @raise [InvalidArgumentError] when the client is not a Newsman::Client, or a setting is
      #   not what it must be
      def initialize(client, allow_writes: false, allow: [])
        raise InvalidArgumentError, "Newsman::MCP::Server takes a Newsman::Client." unless client.is_a?(Client)

        @tools = Agent::Tools.new(client, allow_writes: allow_writes, allow: allow)
      end

      def inspect = "#<#{self.class.name} allow_writes=#{@tools.allow_writes?}>"

      # Serves until the input ends.
      #
      #   server.run($stdin, $stdout)
      #
      # @param input [IO, StringIO, Enumerable<String>] gives the messages, one per line: $stdin,
      #   an open file, an Array of texts. Blank lines are skipped.
      # @param output [#write] takes the answers, one per line. Its flush, when it has one, is
      #   called after each answer, so the agent is not kept waiting.
      # @return [void]
      def run(input = $stdin, output = $stdout)
        lines = input.respond_to?(:each_line) ? input.each_line : input.each
        lines.each do |line|
          line = utf8(line.to_s)
          next if JSText.trim(line).empty?

          response = handle(line)
          next if response.nil?

          output.write("#{response}\n")
          output.flush if output.respond_to?(:flush)
        end
        nil
      end

      # Answers one JSON-RPC message. It raises nothing for a bad message or a failed call:
      # those are answers too.
      #
      #   server.handle('{"jsonrpc":"2.0","id":7,"method":"ping"}')
      #   # => '{"jsonrpc":"2.0","id":7,"result":{}}'
      #
      # @param message [String] the JSON text of one request or notification
      # @return [String, nil] the response as JSON on one line; nil when the message needs none
      def handle(message)
        request = parse(message)
        return error_line(nil, PARSE_ERROR, "Parse error") if request.equal?(NOT_JSON)
        return error_line(nil, INVALID_REQUEST, "Invalid request") unless request.is_a?(Hash)

        id = request["id"]
        id = id.to_i if id.is_a?(Float) && id.finite? && id == id.floor
        method = request["method"]
        unless method.is_a?(String) && (id.nil? || id.is_a?(String) || id.is_a?(Integer))
          return error_line(nil, INVALID_REQUEST, "Invalid request")
        end

        notification = !request.key?("id")
        params = request["params"]
        begin
          result = dispatch(method, params.is_a?(Hash) ? params : {})
        rescue RPCError => e
          return notification ? nil : error_line(id, e.code, e.message)
        rescue StandardError, SystemStackError => e
          # Whatever went wrong, the agent gets an answer; it names only the kind of failure.
          return notification ? nil : error_line(id, INTERNAL_ERROR, "Internal error: #{e.class.name}")
        end
        notification ? nil : Agent.json_text({ "jsonrpc" => "2.0", "id" => id, "result" => result })
      end

      private

      NOT_JSON = Object.new.freeze
      private_constant :NOT_JSON

      def utf8(text)
        text.encoding == ::Encoding::UTF_8 ? text : text.dup.force_encoding(::Encoding::UTF_8)
      end

      # The decoded message; NOT_JSON for text that is not JSON (NaN and Infinity included).
      def parse(message)
        text = utf8(message.to_s)
        return NOT_JSON unless text.valid_encoding?

        JSON.parse(text, allow_nan: false)
      rescue JSON::ParserError, ::EncodingError
        NOT_JSON
      end

      def dispatch(method, params)
        case method
        when "initialize"
          asked = params["protocolVersion"]
          {
            "protocolVersion" => PROTOCOL_VERSIONS.include?(asked) ? asked : PROTOCOL_VERSIONS.first,
            "capabilities" => { "tools" => { "listChanged" => false } },
            "serverInfo" => { "name" => "newsman", "title" => "NewsMAN", "version" => Newsman::VERSION },
            "instructions" => @tools.instructions
          }
        when "ping" then {}
        when "tools/list" then { "tools" => @tools.specs }
        when "tools/call"
          name = params["name"]
          raise RPCError.new("Invalid params: the tool name is missing", INVALID_PARAMS) unless name.is_a?(String)

          call_tool(name, params["arguments"])
        else
          return {} if method.start_with?("notifications/")

          raise RPCError.new("Method not found: #{method}", METHOD_NOT_FOUND)
        end
      end

      def call_tool(name, arguments)
        raise RPCError.new("Unknown tool: #{name}", INVALID_PARAMS) unless @tools.tool?(name)

        begin
          value = @tools.run(name, arguments.is_a?(Hash) ? arguments : {})
        rescue Newsman::Error => e
          # A call that cannot be run, an error of NewsMAN, a failure to reach it: reported to the
          # agent as the result of the tool.
          return result(Agent.failure(e), error: true)
        end
        result(value)
      end

      def result(value, error: false)
        content = [{ "type" => "text", "text" => Agent.json_text(value) }]
        error ? { "content" => content, "isError" => true } : { "content" => content }
      end

      def error_line(id, code, message)
        Agent.json_text({ "jsonrpc" => "2.0", "id" => id, "error" => { "code" => code, "message" => message } })
      end
    end
  end
end
