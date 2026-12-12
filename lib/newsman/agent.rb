# frozen_string_literal: true

require "json"
require_relative "js_text"
require_relative "reference"

module Newsman
  # The NewsMAN API as four tools for an AI agent, for any LLM API that has tool calling.
  #
  # The agent gets a few tools, not one per operation: it lists the operations, reads the
  # description of the one it needs, then calls it.
  #
  #   newsman_list_operations      find operations
  #   newsman_describe_operation   parameters, answer and errors of one operation
  #   newsman_read                 call an operation that only reads
  #   newsman_write                call an operation that changes something (only with writes allowed)
  #
  # How it is used:
  #
  #   tools = Newsman::Agent::Tools.new(client, allow: ["list.all", "subscriber.*"])
  #
  #   tools.instructions   # how to work with the tools: put it in the system prompt
  #   tools.definitions    # [{"name", "description", "input_schema"}, ...]: give them to the model
  #
  #   # For every tool call the model asks for:
  #   answer = begin
  #     JSON.generate(tools.call(name, arguments))
  #   rescue Newsman::Agent::ToolError => e
  #     JSON.generate({ "error" => e.message })
  #   end
  #
  # Safety: without allow_writes there is no write tool at all. With it, an operation that sends
  # messages or deletes runs only when the agent passes "confirm": true, and "dry_run": true shows
  # the request without sending it. allow narrows the operations the agent can see and call.
  #
  # The same tools are served over the Model Context Protocol by Newsman::MCP::Server.
  module Agent
    # The names of the tools.
    LIST_OPERATIONS = "newsman_list_operations"
    DESCRIBE_OPERATION = "newsman_describe_operation"
    READ = "newsman_read"
    WRITE = "newsman_write"

    # How many items of a list newsman_read returns when max_items is not given.
    DEFAULT_MAX_ITEMS = 100
    # The largest max_items.
    MAX_MAX_ITEMS = 1000
    # A list longer than this as JSON (in bytes) is cut: an agent's client refuses or truncates
    # huge results.
    MAX_RESULT_BYTES = 60_000

    SIZE_NOTE = "The list was cut to fit about #{MAX_RESULT_BYTES / 1000},000 characters in one result. " \
                "Narrow the call (a filter, a date, a smaller page) or read the rest page by page with the " \
                "paging parameters of the operation.".freeze
    private_constant :SIZE_NOTE

    # A tool call that cannot be run. Its message is written for the agent: give it back to it.
    #
    # The tool or the operation is unknown or not offered, a parameter is wrong or missing, a
    # confirmation is missing. Nothing was sent to NewsMAN.
    class ToolError < StandardError
      include Newsman::Error
    end

    class << self
      # Whether an "allow" pattern (an operation id, "namespace.*" or "*") covers an operation.
      #
      #   Newsman::Agent.pattern_matches?("subscriber.*", "subscriber.getByEmail")   # => true
      #
      # @param pattern [String]
      # @param operation [String]
      # @return [Boolean]
      def pattern_matches?(pattern, operation)
        return true if [operation, "*"].include?(pattern)

        pattern.end_with?(".*") && operation.start_with?(pattern[0...-1])
      end

      # A failed call as the answer of a tool: {"error", "code", "operation"} when NewsMAN
      # refused it, {"error"} otherwise. The agent reads it and goes on.
      #
      # @api private
      # @param error [Exception]
      # @return [Hash{String => Object}]
      def failure(error)
        if error.is_a?(APIError)
          { "error" => error.message, "code" => error.code, "operation" => error.operation }
        else
          { "error" => error.message }
        end
      end

      # A value as JSON on one line, without spaces, with every character as itself. A number
      # that is not finite is written as null and text that is not valid UTF-8 is mended, so
      # the text is always valid JSON that can be written as UTF-8.
      #
      # @api private
      # @return [String]
      def json_text(value)
        JSON.generate(value)
      rescue JSON::GeneratorError, ::EncodingError
        JSON.generate(clean(value))
      end

      # The item limit an agent asked for, within what is allowed. Some clients send it as
      # text; what is not a finite number gives the default.
      #
      # @api private
      # @return [Integer]
      def max_items(asked)
        number = case asked
                 when Integer, Float then asked
                 when String then JSText.to_number(asked)
                 end
        return DEFAULT_MAX_ITEMS if number.nil? || (number.is_a?(Float) && !number.finite?)

        number.truncate.clamp(1, MAX_MAX_ITEMS)
      end

      # The operation closest to a mistyped one, nil when none is close.
      #
      # @api private
      # @return [String, nil]
      def closest_operation(operation)
        return nil if operation.length > 255

        given = operation.scrub.downcase
        best = nil
        best_distance = 4
        Newsman.operations.each do |id|
          distance = levenshtein(given, id.downcase)
          if distance < best_distance
            best = id
            best_distance = distance
          end
        end
        best
      end

      private

      def clean(value)
        case value
        when Float then value.finite? ? value : nil
        when String then value.valid_encoding? ? value : value.scrub("�")
        when Hash then value.to_h { |key, item| [clean(key.is_a?(String) ? key : key.to_s), clean(item)] }
        when Array then value.map { |item| clean(item) }
        else value
        end
      end

      # How many single-character changes turn one text into the other.
      def levenshtein(from, to)
        from = from.chars
        to = to.chars
        previous = (0..to.length).to_a
        from.each_with_index do |char_a, i|
          current = [i + 1]
          to.each_with_index do |char_b, j|
            current << [previous[j + 1] + 1, current[j] + 1, previous[j] + (char_a == char_b ? 0 : 1)].min
          end
          previous = current
        end
        previous.last
      end
    end

    # The four tools over a Newsman::Client.
    #
    #   tools = Newsman::Agent::Tools.new(client, allow_writes: true, allow: ["subscriber.*"])
    #   tools.definitions                                  # for the model
    #   tools.call("newsman_read", { "operation" => "list.all" })
    #
    # Each tool is also a method: #list_operations, #describe_operation, #read and #write.
    # The answers are plain Ruby values with String keys, ready for JSON.generate.
    class Tools
      # @param client [Newsman::Client] the tools act on its account
      # @param allow_writes [Boolean] offer the write tool. Off by default: the tools only read.
      # @param allow [Enumerable<String>] patterns of the operations offered: an operation id, or
      #   a namespace with a star ("subscriber.*"). Empty for all.
      # @raise [InvalidArgumentError] when the client is not a Newsman::Client, or a setting is
      #   not what it must be
      def initialize(client, allow_writes: false, allow: [])
        raise InvalidArgumentError, "Newsman::Agent::Tools takes a Newsman::Client." unless client.is_a?(Client)
        # A flag that is not a real boolean ("false", 1) is refused: read loosely, it would
        # offer the write tool where it was not meant to be.
        raise InvalidArgumentError, "allow_writes must be true or false." unless [true, false].include?(allow_writes)

        patterns = allow.is_a?(Enumerable) && !allow.is_a?(Hash) ? allow.to_a : nil
        if patterns.nil? || !patterns.all?(String)
          raise InvalidArgumentError,
                'allow must be a list of patterns, for example ["list.all", "subscriber.*"].'
        end

        @client = client
        @allow_writes = allow_writes
        @allow = patterns.map { |pattern| JSText.trim(pattern) }.reject(&:empty?).freeze
      end

      def inspect = "#<#{self.class.name} allow_writes=#{@allow_writes} allow=#{@allow.inspect}>"

      # @return [Boolean] true when the write tool is offered
      def allow_writes? = @allow_writes

      # @param name [Object] a tool name
      # @return [Boolean] true when the tools have one of this name (the write tool only with
      #   allow_writes)
      def tool?(name)
        [LIST_OPERATIONS, DESCRIBE_OPERATION, READ].include?(name) || (name == WRITE && @allow_writes)
      end

      # @param operation [String] "namespace.method"
      # @return [Boolean] true when the allow patterns offer the operation (all do without any)
      def offers?(operation)
        @allow.empty? || @allow.any? { |pattern| Agent.pattern_matches?(pattern, operation) }
      end

      # The tools to give to the model: name, description and the JSON Schema of the arguments.
      #
      #   tools.definitions
      #   # [{"name" => "newsman_list_operations", "description" => ..., "input_schema" => {...}}, ...]
      #
      # The write tool is among them only with allow_writes. The key names are the ones the
      # Anthropic API takes; for an API that names them differently (OpenAI: "parameters"),
      # build its entries from these.
      #
      # @return [Array<Hash{String => Object}>]
      def definitions
        specs.map do |tool|
          { "name" => tool["name"], "description" => tool["description"], "input_schema" => tool["inputSchema"] }
        end
      end

      # The tools as the Model Context Protocol lists them: name, title, description,
      # inputSchema and annotations. A new list on every call.
      #
      # @return [Array<Hash{String => Object}>]
      def specs
        operation = lambda {
          { "type" => "string",
            "description" => 'The operation, as "namespace.method", for example "subscriber.getByEmail".' }
        }
        params = lambda do
          { "type" => "object",
            "description" => "The parameters of the operation, by their API names (see newsman_describe_operation).",
            "additionalProperties" => true }
        end

        tools = [
          {
            "name" => LIST_OPERATIONS,
            "title" => "List NewsMAN API operations",
            "description" => "Lists the operations of the NewsMAN API with a one-line summary and their effect " \
                             "(read, write, send, delete). Narrow the list with a namespace or with a search text. " \
                             "Namespaces: #{Newsman.namespaces.join(", ")}.",
            "inputSchema" => {
              "type" => "object",
              "properties" => {
                "namespace" => { "type" => "string",
                                 "description" => 'Only the operations of this namespace, for example "subscriber".' },
                "search" => { "type" => "string",
                              "description" => "Only the operations whose name or summary has this text." },
                "effect" => { "type" => "string", "enum" => %w[read write send delete],
                              "description" => "Only the operations with this effect." }
              },
              "additionalProperties" => false
            },
            "annotations" => { "readOnlyHint" => true, "openWorldHint" => false }
          },
          {
            "name" => DESCRIBE_OPERATION,
            "title" => "Describe a NewsMAN API operation",
            "description" => "Shows one operation in full: what it does, each parameter with its type and whether " \
                             "it is required, the answer, the error codes, the rate limit and whether it is paged. " \
                             "Read it before calling an operation.",
            "inputSchema" => {
              "type" => "object",
              "properties" => { "operation" => operation.call },
              "required" => ["operation"],
              "additionalProperties" => false
            },
            "annotations" => { "readOnlyHint" => true, "openWorldHint" => false }
          },
          {
            "name" => READ,
            "title" => "Read from NewsMAN",
            "description" => 'Calls a NewsMAN API operation that only reads data (effect "read") and returns its ' \
                             "answer as JSON. A long list is cut to max_items and to about " \
                             "#{MAX_RESULT_BYTES / 1000},000 characters; a cut list comes as " \
                             '{"items", "returned", "in_answer" or "more_available", "note"}, where in_answer is ' \
                             'how many items NewsMAN returned in all (to count, ask with "max_items": 1). For a ' \
                             'paged operation, "all": true follows the pages.',
            "inputSchema" => {
              "type" => "object",
              "properties" => {
                "operation" => operation.call,
                "params" => params.call,
                "all" => { "type" => "boolean",
                           "description" => "For a paged operation: follow the pages until max_items items are read." },
                "max_items" => { "type" => "integer", "minimum" => 1, "maximum" => MAX_MAX_ITEMS,
                                 "description" => "The most items of a list to return. Default #{DEFAULT_MAX_ITEMS}." }
              },
              "required" => ["operation"],
              "additionalProperties" => false
            },
            "annotations" => { "readOnlyHint" => true, "openWorldHint" => true }
          }
        ]
        return tools unless @allow_writes

        tools << {
          "name" => WRITE,
          "title" => "Change data in NewsMAN",
          "description" => "Calls a NewsMAN API operation that changes something. It acts on a real account and " \
                           'real people. An operation with effect "send" (delivers messages) or "delete" (removes, ' \
                           'unsubscribes, cancels) runs only with "confirm": true: set it only when the user asked ' \
                           'for exactly this action. "dry_run": true returns the request that would be sent and ' \
                           "sends nothing.",
          "inputSchema" => {
            "type" => "object",
            "properties" => {
              "operation" => operation.call,
              "params" => params.call,
              "confirm" => { "type" => "boolean",
                             "description" => 'Required as true for an operation with effect "send" or "delete".' },
              "dry_run" => { "type" => "boolean",
                             "description" => "Check the call and show the request; send nothing." }
            },
            "required" => ["operation"],
            "additionalProperties" => false
          },
          "annotations" => { "readOnlyHint" => false, "destructiveHint" => true, "idempotentHint" => false,
                             "openWorldHint" => true }
        }
      end

      # How an agent works with the tools, in words for the agent: for the system prompt.
      #
      # @return [String]
      def instructions
        lists = if offers?("list.all")
                  'get the lists with newsman_read {"operation": "list.all"}.'
                else
                  "ask the user for it."
                end
        text = "NewsMAN is an email, SMS and WhatsApp marketing service. This server calls the NewsMAN API with " \
               "the account configured on the server; you never need a key. Operations are named " \
               '"namespace.method", for example "list.all". Work in three steps: newsman_list_operations to find ' \
               'an operation, newsman_describe_operation to read its parameters (its "notes" are what the API was ' \
               "seen to do; read them), then newsman_read to call it. Most operations need a list_id: #{lists} " \
               "Every required parameter must be given, with null where a value may be null."
        unless @allow.empty?
          text += " This server offers only a part of the API: newsman_list_operations shows which operations."
        end
        if @allow_writes
          return "#{text} Operations that change something go through newsman_write. They act on real people: " \
                 'an "effect" of "send" delivers email, SMS or WhatsApp messages, and "delete" removes data or ' \
                 "unsubscribes people. Run those only when the user asked for exactly that; they need " \
                 '"confirm": true. Use "dry_run": true to see a request without sending it.'
        end

        "#{text} This server is read-only: operations that change something are not available."
      end

      # The tool newsman_list_operations: the operations, with a one-line summary and effect.
      # Only the operations allow offers are listed. It makes no call to NewsMAN.
      #
      #   tools.list_operations(namespace: "subscriber", effect: "read")
      #   # {"count" => 9, "operations" => [{"operation" => ..., "effect" => "read", "summary" => ...}]}
      #
      # @param namespace [String] only the operations of this namespace, for example "subscriber"
      # @param search [String] only the operations whose name or summary has this text
      # @param effect [String] only the operations with this effect: "read", "write", "send" or "delete"
      # @return [Hash{String => Object}]
      # @raise [ToolError] when the namespace is not one of the API
      def list_operations(namespace: "", search: "", effect: "")
        list_tool({ "namespace" => namespace, "search" => search, "effect" => effect })
      end

      # The tool newsman_describe_operation: one operation in full. What it does, each parameter
      # with its type and whether it is required, the answer, the error codes, the rate limit,
      # whether it is paged, and the tool to call it with. It makes no call to NewsMAN.
      #
      #   info = tools.describe_operation("segment.delete")
      #   info["call_with"]       # => "newsman_write"
      #   info["needs_confirm"]   # => true
      #
      # @param operation [String] "namespace.method"
      # @return [Hash{String => Object}]
      # @raise [ToolError] when the operation is unknown or not among the ones offered
      def describe_operation(operation) = describe_tool({ "operation" => operation })

      # Runs the tool call a model asked for.
      #
      #   tools.call("newsman_read", { "operation" => "subscriber.getByEmail",
      #                                "params" => { "list_id" => 12345, "email" => "john@example.org" } })
      #
      # @param name [String] the name of the tool, one of #definitions
      # @param arguments [Hash, String, nil] the arguments the model gave, as decoded JSON (or
      #   as JSON text). Anything that is not an object is read as no arguments.
      # @return [Object] the answer of the tool, ready for JSON.generate. When NewsMAN refuses
      #   the call the answer is {"error" => message, "code" => API code, "operation" =>
      #   operation}, and when NewsMAN cannot be reached or the call cannot be sent,
      #   {"error" => message}: the model reads it and goes on.
      # @raise [ToolError] when the call cannot be run: an unknown tool, operation or parameter,
      #   a missing parameter or confirmation, an operation that is not offered. Nothing was
      #   sent. Give its message to the model.
      def call(name, arguments = nil)
        run(name, arguments)
      rescue ToolError
        raise
      rescue Newsman::Error => e
        Agent.failure(e)
      end

      # The tool newsman_read: calls an operation that only reads and returns its answer.
      #
      #   tools.read("subscriber.getByEmail", { "list_id" => 12345, "email" => "john@example.org" })
      #   tools.read("newsletter.all", { "list_id" => 12345 }, all: true, max_items: 300)
      #
      # A long list is cut to max_items and to about 60,000 characters; a cut list comes as
      # {"items", "returned", "in_answer" or "more_available", "note"}.
      #
      # @param operation [String] "namespace.method"
      # @param params [Hash, nil] the parameters, by their API names. A required one that may be
      #   null is sent as null when it is left out.
      # @param all [Boolean] for a paged operation: follow the pages until max_items items are read
      # @param max_items [Integer, nil] the most items of a list to return. Default 100, at most 1000.
      # @return [Object] see #call
      # @raise [ToolError] see #call
      def read(operation, params = nil, all: false, max_items: nil)
        call(READ, { "operation" => operation, "params" => params, "all" => all, "max_items" => max_items })
      end

      # The tool newsman_write: calls an operation that changes something.
      #
      #   tools.write("segment.delete", { "segment_id" => 12345 }, dry_run: true)   # sends nothing
      #   tools.write("segment.delete", { "segment_id" => 12345 }, confirm: true)
      #
      # @param operation [String] "namespace.method"
      # @param params [Hash, nil] the parameters, by their API names
      # @param confirm [Boolean] must be true for an operation with the effect "send" or "delete"
      # @param dry_run [Boolean] check the call and return the request that would be sent; send nothing
      # @return [Object] {"operation" => ..., "result" => the answer of NewsMAN}; for a dry run
      #   {"dry_run" => true, "sent" => false, "operation", "effect", "needs_confirm", "params"};
      #   for a failed call see #call
      # @raise [ToolError] see #call; also when the tools were made without allow_writes
      def write(operation, params = nil, confirm: false, dry_run: false)
        call(WRITE, { "operation" => operation, "params" => params, "confirm" => confirm, "dry_run" => dry_run })
      end

      # Runs a tool call and raises what went wrong, the errors of NewsMAN included (the MCP
      # server reports them as failed tool calls).
      #
      # @api private
      def run(name, arguments)
        args = arguments_of(arguments)
        raise ToolError, "Unknown tool: #{name.is_a?(String) ? name : name.inspect}" unless tool?(name)

        case name
        when LIST_OPERATIONS then list_tool(args)
        when DESCRIBE_OPERATION then describe_tool(args)
        when READ then read_tool(args)
        else write_tool(args)
        end
      end

      private

      def arguments_of(arguments)
        if arguments.is_a?(String)
          arguments = begin
            JSON.parse(arguments)
          rescue JSON::ParserError, ::EncodingError
            nil
          end
        end
        return {} unless arguments.is_a?(Hash)

        arguments.transform_keys { |key| key.is_a?(Symbol) ? key.to_s : key }
      end

      def text(value) = value.is_a?(String) ? value : ""

      def list_tool(args)
        namespace = text(args["namespace"])
        search = text(args["search"]).downcase
        effect = text(args["effect"])
        if !namespace.empty? && !Newsman.namespaces.include?(namespace)
          raise ToolError, "Unknown namespace \"#{namespace}\". The namespaces: #{Newsman.namespaces.join(", ")}."
        end

        found = []
        Newsman.operations.each do |id|
          next unless offers?(id)
          next if !namespace.empty? && !id.start_with?("#{namespace}.")

          risk = Newsman.operation_risk(id).to_s
          next unless effect.empty? || effect == risk

          summary = Reference.summary(id)
          next if !search.empty? && !"#{id} #{summary}".downcase.include?(search)

          found << { "operation" => id, "effect" => risk, "summary" => summary.dup }
        end
        { "count" => found.length, "operations" => found }
      end

      def describe_tool(args)
        operation = operation_of(args)
        info = Reference.describe(operation)
        call_with = if info["effect"] == "read" then READ
                    elsif @allow_writes then WRITE
                    else "not available: this server is read-only"
                    end
        {
          "operation" => operation,
          "effect" => info["effect"],
          "call_with" => call_with,
          "needs_confirm" => %w[send delete].include?(info["effect"]),
          "summary" => info["summary"],
          "description" => info["description"],
          "notes" => info["notes"],
          "params" => info["params"],
          "returns" => info["returns"],
          "errors" => info["errors"],
          "rate_limit" => info["rate_limit"],
          "paged" => !info["paging"].nil?,
          "deprecated" => info["deprecated"]
        }
      end

      def read_tool(args)
        operation = operation_of(args)
        risk = Newsman.operation_risk(operation)
        unless risk == :read
          raise ToolError, "#{operation} changes data (effect \"#{risk}\"), so newsman_read does not run it." +
                           (@allow_writes ? " Use newsman_write." : " This server is read-only.")
        end

        params = params_of(operation, args)
        max_items = Agent.max_items(args["max_items"])
        return paged_read(operation, params, max_items) if args["all"] == true

        answer = @client.call(operation, params)
        return answer unless answer.is_a?(Array) && !answer.empty?

        items = answer.length > max_items ? answer.first(max_items) : answer
        fit = fitting(items)
        if fit.length < items.length
          return { "items" => fit, "returned" => fit.length, "in_answer" => answer.length, "note" => SIZE_NOTE }
        end
        if items.length < answer.length
          return { "items" => items, "returned" => max_items, "in_answer" => answer.length,
                   "note" => "The list was cut to max_items. Raise max_items (up to #{MAX_MAX_ITEMS}) or narrow " \
                             "the call." }
        end

        answer
      end

      def paged_read(operation, params, max_items)
        paging = Newsman.paging_info(operation)
        raise ToolError, "#{operation} is not a paged operation: call it without \"all\"." if paging.nil?

        # One item more than asked is requested per page, so a single call can tell whether there
        # is more.
        size = (max_items + 1).clamp(paging.min_size, paging.max_size)
        items = []
        more = false
        @client.paginate(operation, params, page_size: size).each do |item|
          if items.length >= max_items
            more = true
            break
          end
          items << item
        end
        fit = fitting(items)
        if fit.length < items.length
          return { "items" => fit, "returned" => fit.length, "more_available" => true, "note" => SIZE_NOTE }
        end

        { "items" => items, "returned" => items.length, "more_available" => more }
      end

      def write_tool(args)
        operation = operation_of(args)
        risk = Newsman.operation_risk(operation)
        raise ToolError, "#{operation} only reads: use newsman_read." if risk == :read

        # A flag that is not a real boolean ("true", 1) is refused: read loosely, a dry run would
        # be sent for real or a confirmation would be assumed.
        %w[dry_run confirm].each do |flag|
          next if !args.key?(flag) || [true, false].include?(args[flag])

          raise ToolError,
                "\"#{flag}\" must be the JSON value true or false, not #{json_type(args[flag])}. Nothing was sent."
        end

        params = params_of(operation, args)
        needs_confirm = %i[send delete].include?(risk)
        if args["dry_run"] == true
          return { "dry_run" => true, "sent" => false, "operation" => operation, "effect" => risk.to_s,
                   "needs_confirm" => needs_confirm, "params" => params }
        end
        if needs_confirm && args["confirm"] != true
          why = risk == :send ? "it makes NewsMAN send messages to people" : "it removes data, unsubscribes or cancels"
          raise ToolError, "Not run: #{operation} has the effect \"#{risk}\" (#{why}). Call again with " \
                           '"confirm": true only if the user asked for exactly this.'
        end

        { "operation" => operation, "result" => @client.call(operation, params) }
      end

      def operation_of(args)
        operation = args["operation"]
        unless operation.is_a?(String) && !operation.empty?
          raise ToolError,
                'Give the operation, as "namespace.method".'
        end

        unless REGISTRY.key?(operation)
          near = Agent.closest_operation(operation)
          raise ToolError, "Unknown operation \"#{operation}\".#{" Did you mean \"#{near}\"?" if near} " \
                           "Find operations with newsman_list_operations."
        end
        raise ToolError, "#{operation} is not among the operations this server offers." unless offers?(operation)

        operation
      end

      # Checks the parameters of a call and fills the required ones that may be null.
      def params_of(operation, args)
        given = args["params"]
        given = {} if given.nil?
        raise ToolError, '"params" must be an object: {"name": value, ...}.' unless given.is_a?(Hash)

        info = Newsman.operation_info(operation)
        types = info.params.to_h { |p| [p.name, p.types] }
        params = {}
        given.each do |name, value|
          name = name.to_s if name.is_a?(Symbol)
          unless types.key?(name)
            known = types.empty? ? "none" : types.keys.join(", ")
            raise ToolError, "#{operation} has no parameter \"#{name}\". Its parameters: #{known}."
          end
          params[name] = value
        end

        missing = []
        info.params.each do |param|
          next if !param.required? || params.key?(param.name)

          if param.types.split("|").include?("null")
            params[param.name] = nil
          else
            missing << param.name
          end
        end
        raise ToolError, "#{operation} needs: #{missing.join(", ")}. See newsman_describe_operation." if missing.any?

        params
      end

      # What JSON calls the kind of a value that is not a boolean.
      def json_type(value)
        case value
        when nil then "null"
        when String then "string"
        when Numeric then "number"
        else "object"
        end
      end

      # The first items of a list that fit the size an agent's client takes in one result. At
      # least one item is given, whatever its size.
      def fitting(items)
        size = 0
        items.each_with_index do |item, index|
          size += Agent.json_text(item).bytesize + 1
          return items.first(index) if size > MAX_RESULT_BYTES && index.positive?
        end
        items
      end
    end
  end
end
