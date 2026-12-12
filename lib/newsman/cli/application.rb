# frozen_string_literal: true

require "json"

module Newsman
  module CLI
    # Where the tool reads, in the environment it is given, what to call the place its token comes
    # from ("newsman doctor" shows it). Set by a program that runs the tool for its own account;
    # not a setting for people.
    TOKEN_SOURCE = "NEWSMAN_TOKEN_SOURCE"

    # The "newsman" command line tool.
    #
    #   exit Newsman::CLI::Application.new.run(ARGV)
    #
    # Results go to the standard output, messages to the standard error, and the exit code says
    # how the command ended (see ExitCode). Nothing is asked when the standard input is not a
    # terminal.
    class Application
      # Sent when the IP address of the person is not known: NewsMAN refuses an empty value and
      # 127.0.0.1.
      UNKNOWN_IP = "0.0.0.0"
      SDK = "newsman-sdk-ruby"
      EFFECTS = {
        send: "makes NewsMAN send messages to people",
        delete: "removes data, unsubscribes or cancels, and may not be undoable",
        unknown: "is not an operation this version knows, so what it does is not known"
      }.freeze
      # The newest moment Ruby and the other tools agree to print: 9999-12-31 23:59:59 UTC.
      LAST_MOMENT = 253_402_300_799
      FIRST_MOMENT = -62_135_596_800

      # The connection settings the tool worked out. #inspect hides the token.
      Settings = Data.define(:token, :source, :endpoint, :read_only, :timeout, :no_retry) do
        def inspect = "#<Settings source=#{source.inspect} endpoint=#{endpoint.inspect} read_only=#{read_only}>"
        alias_method :to_s, :inspect
      end
      private_constant :UNKNOWN_IP, :SDK, :EFFECTS, :LAST_MOMENT, :FIRST_MOMENT, :Settings

      # @param env [Hash{String => String}, nil] the environment; default: the real one
      # @param stdout [#write, nil] where the results go; default: $stdout
      # @param stderr [#write, nil] where the messages go; default: $stderr
      # @param stdin [StreamSource, FixedText, nil] where answers and piped data are read from;
      #   default: $stdin
      # @param create_client [#call, nil] builds the API client from the settings the tool worked
      #   out; it is called as +Newsman::Client.new+ is: the token, then the settings by name. For
      #   tests and for embedding.
      # @param interactive [Boolean, nil] whether questions may be asked; default: only when the
      #   standard input is a terminal
      # @param home [String, nil] the home folder of the user, in place of the one the environment
      #   names (HOME). The profile file is looked for under it.
      # @param clock [#call, nil] gives the time in seconds, for what the tool measures and waits
      #   for; default: the monotonic clock
      def initialize(env: nil, stdout: nil, stderr: nil, stdin: nil, create_client: nil, interactive: nil,
                     home: nil, clock: nil)
        environment = env.nil? ? ENV.to_h : env.to_h
        environment = environment.merge("HOME" => home.to_s) unless home.nil?
        @env = environment.freeze
        @output = Output.new(stdout || $stdout, stderr || $stderr)
        @stdin = stdin || StreamSource.new($stdin)
        @create_client = create_client || ->(token, **settings) { Client.new(token, **settings) }
        @interactive = interactive.nil? ? @stdin.terminal? : interactive
        @clock = clock || -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) }
        @json = false
        @compact = false
      end

      def inspect = "#<#{self.class.name}>"

      # Runs one command.
      #
      # @param argv [Array<String>] the command line without the program name
      # @return [Integer] the exit code: one of the ExitCode values
      def run(argv)
        argv = argv.map(&:to_s)
        @json = argv.include?("--json")
        @compact = argv.include?("--compact")

        input = Input.new(argv)
        @output.quiet = input.flag("quiet")
        @json = input.flag("json")
        @compact = input.flag("compact")
        dispatch(input)
      rescue Errno::EPIPE
        # Whoever read the output left ("newsman list-methods | head"): nothing to report, and
        # nobody to report it to.
        raise
      rescue StandardError => e
        fail_for(e)
      end

      private

      def fail_for(error)
        message = error.message
        case error
        when UsageError, InvalidArgumentError then failed(ExitCode::USAGE, "usage", message)
        when RefusedError then failed(ExitCode::REFUSED, "refused", message)
        when ConfigurationError then failed(ExitCode::AUTH, "configuration", message)
        when RateLimitError then failed(ExitCode::RATE_LIMIT, "rate_limit", message, error)
        when AuthenticationError, AccessDeniedError then failed(ExitCode::AUTH, "auth", message, error)
        # A server error (HTTP 5xx) is NewsMAN being unwell, not the call being wrong.
        when APIError
          if error.status >= 500
            failed(ExitCode::NETWORK, "server", message, error)
          else
            failed(ExitCode::API, "api", message, error)
          end
        when Newsman::Error then failed(ExitCode::NETWORK, "network", message)
        else failed(ExitCode::FAILURE, "failure", "#{error.class.name}: #{message}")
        end
      end

      def dispatch(input)
        command = input.command
        if command == "version" || (command.nil? && input.flag("version"))
          @output.line("#{SDK} #{VERSION}")
          return ExitCode::OK
        end
        return help(command == "help" ? input.argument(0) : command) if command.nil? || command == "help" ||
                                                                        input.flag("help")

        commands = {
          "api" => :command_api, "describe" => :command_describe, "list-methods" => :command_list_methods,
          "methods" => :command_list_methods, "lists" => :command_lists, "subscriber" => :command_subscriber,
          "subscribe" => :command_subscribe, "unsubscribe" => :command_unsubscribe, "import" => :command_import,
          "send-status" => :command_send_status, "login" => :command_login, "logout" => :command_logout,
          "profiles" => :command_profiles, "doctor" => :command_doctor, "mcp" => :command_mcp
        }
        return send(commands[command], input) if commands.key?(command)

        if Newsman.operation_info(command)
          raise UsageError, "\"#{command}\" is an API operation: run \"newsman api #{command}\"."
        end

        raise UsageError, "Unknown command \"#{command}\".#{did_you_mean(command, HELP.keys)} Run \"newsman help\"."
      end

      def help(topic)
        if !topic.nil? && HELP.key?(topic)
          @output.line(HELP[topic])
          @output.line
          @output.line('Run "newsman help" for the options every command takes.')
          return ExitCode::OK
        end
        raise UsageError, "There is no command \"#{topic}\". Run \"newsman help\"." if !topic.nil? && topic != "help"

        @output.line(<<~TEXT.chomp)
          NewsMAN command line tool (#{SDK} #{VERSION})

          Usage: newsman <command> [arguments] [options]
                 newsman help <command>

          Explore the API
            list-methods [namespace]      List the #{Newsman.operations.length} operations of the API
            describe <namespace.method>   Show the parameters, the answer and the errors of an operation
            api <namespace.method>        Call any operation: newsman api list.all

          Common jobs
            lists                         The lists of the account
            subscriber <list> <email>     Look up a subscriber
            subscribe <list> <email>      Subscribe an address
            unsubscribe <list> <email>    Unsubscribe an address
            import <list> <file>          Import subscribers from a CSV or JSON Lines file
            send-status <list> <send_id> <email>   What became of a transactional email

          Account
            login                         Save a token as a profile on this computer
            logout                        Remove a saved profile
            profiles                      List the saved profiles
            doctor                        Check the setup and the connection

          For AI agents
            mcp                           Run as an MCP server on the standard input and output

          Options for every command
            --token=TOKEN       The token: user id, a dash, the API key. Other users of this computer can
                                see a command line, so prefer the environment or a profile
            --profile=NAME      Use a saved profile
            --endpoint=URL      The API base URL (default #{Client::DEFAULT_ENDPOINT})
            --timeout=SECONDS   Give up on a call after this long (default 30)
            --no-retry          Do not repeat a call that failed
            --read-only         Refuse every operation that changes something
            --json              Print results and errors as JSON
            --compact           Print JSON on one line
            --quiet, -q         Print no notes, only results and errors
            --help, -h          Show the help of a command
            --version, -V       Show the version

          Where the token comes from, first match wins
            1. --token                       3. NEWSMAN_API_TOKEN, or NEWSMAN_USER_ID with NEWSMAN_API_KEY
            2. --profile                     4. the profile named by NEWSMAN_PROFILE, or the default profile
          Also read from the environment: NEWSMAN_API_ENDPOINT, NEWSMAN_READ_ONLY=1, NEWSMAN_CONFIG (the profile file).

          Exit codes
            0 done    2 wrong command line    4 NewsMAN answered with an error    6 NewsMAN not reachable
            1 failed  3 token missing/refused 5 rate limit reached                7 refused: read-only, or not confirmed
        TEXT
        ExitCode::OK
      end

      def command_api(input)
        operation = input.argument(0)
        if operation.nil?
          raise UsageError, "Give the operation to call: newsman api <namespace.method>. " \
                            'Run "newsman list-methods" to see them.'
        end
        info = Newsman.operation_info(operation)
        if input.argument_count > 1
          names = info.nil? ? [] : info.params.map(&:name)
          hint = if names.empty? then ""
                 else
                   " #{operation} takes --#{names.join(", --")}. " \
                     "Run \"newsman describe #{operation}\" for what each one is."
                 end
          raise UsageError, "Unexpected argument \"#{input.argument(1)}\". Parameters are given as --name=value.#{hint}"
        end
        force = input.flag("force")
        if info.nil? && !force
          raise UsageError, "Unknown operation \"#{operation}\".#{did_you_mean(operation, Newsman.operations)} " \
                            'Run "newsman list-methods", or add --force to call it anyway.'
        end

        settings = settings(input)
        dry_run = input.flag("dry-run")
        confirmed = input.flag("yes")
        csv = input.flag("csv")
        every = input.flag("all")
        jsonl = input.flag("jsonl")
        page_size = positive_int(input, "page-size")
        max_items = positive_int(input, "max-items")
        data = input.value("data")

        pairs = input.values("param").map do |pair|
          name, equals, value = pair.partition("=")
          raise UsageError, "-p takes name=value; \"#{pair}\" is not." if equals.empty? || name.empty?

          [name, value]
        end
        pairs.concat(input.remaining)

        pages = every ? Newsman.paging_info(operation) : nil
        if every && pages.nil?
          raise UsageError, "#{operation} is not a paged operation. " \
                            "--all works with: #{Newsman.paged_operations.join(", ")}."
        end

        base = data.nil? ? {} : Params.read_data(data, -> { @stdin.read_all })
        # With --all the tool sets the paging parameters itself.
        params = Params.build(operation, pairs, base, pages.nil? ? [] : [pages.position_param, pages.size_param])

        guard(operation, settings.read_only && !dry_run, confirmed || dry_run)

        return dry_run(operation, params, settings, csv) if dry_run

        client = client(settings)
        if csv
          @output.write(client.call_csv(operation, params))
          return ExitCode::OK
        end

        if every
          items = []
          client.paginate(operation, params, page_size: page_size).each_with_index do |item, index|
            jsonl ? @output.json(item, compact: true) : items << item
            break if !max_items.nil? && index + 1 >= max_items
          end
          @output.json(items, compact: @compact) unless jsonl
          return ExitCode::OK
        end

        result = client.call(operation, params)
        if jsonl && result.is_a?(Array)
          result.each { |item| @output.json(item, compact: true) }
        else
          @output.json(result, compact: @compact || jsonl)
        end
        ExitCode::OK
      end

      # Shows the request a call would send, and sends nothing.
      def dry_run(operation, params, settings, csv)
        dry = settings.with(token: settings.token.nil? ? "0-dryrun" : settings.token)
        client = new_client(dry, ->(token, **options) { Client.new(token, **options) })
        sent = client.build_request(operation, params, csv: csv)
        body = sent.body.nil? || sent.body.empty? ? nil : JSON.parse(sent.body)
        @output.json({ "dry_run" => true, "operation" => operation, "effect" => Newsman.operation_risk(operation).to_s,
                       "http_method" => sent.http_method, "url" => sent.url, "body" => body }, compact: @compact)
        @output.note("Dry run: nothing was sent.")
        ExitCode::OK
      end

      def command_describe(input)
        operation = input.argument(0)
        input.reject_remaining
        raise UsageError, "Give the operation to describe: newsman describe <namespace.method>." if operation.nil?

        info = Reference.describe(operation)
        if info.nil?
          raise UsageError, "Unknown operation \"#{operation}\".#{did_you_mean(operation, Newsman.operations)} " \
                            'Run "newsman list-methods".'
        end

        if @json
          @output.json(info, compact: @compact)
          return ExitCode::OK
        end

        out = @output
        deprecated = info["deprecated"] ? "   DEPRECATED" : ""
        out.line("#{info["id"]}   #{info["http"]}   #{info["effect"]}#{deprecated}")
        out.line(Output.wrap(info["summary"], "")) unless info["summary"] == ""
        if info["description"] != "" && info["description"] != info["summary"]
          out.line
          out.line(Output.wrap(info["description"], ""))
        end
        unless info["notes"].empty?
          out.line
          out.line("Notes (seen in practice, not in NewsMAN's reference)")
          info["notes"].each { |note| out.line(Output.wrap("- #{note}", "  ")) }
        end

        out.line
        out.line("Parameters")
        out.line("  none") if info["params"].empty?
        example = "newsman api #{operation}"
        info["params"].each do |name, param|
          required = param["required"] ? "required" : "optional"
          out.line("  --#{name}   #{param["types"].gsub("|", " | ")}   #{required}")
          out.line(Output.wrap(param["description"], "      ")) unless param["description"] == ""
          next unless param.key?("example")

          sample = param["example"]
          out.line("      Example: #{Output.encode(sample, compact: true)}")
          if param["required"] && !sample.nil?
            value = sample.is_a?(String) ? sample : Output.encode(sample, compact: true)
            example << " --#{name}=#{Output.shell_quote(value)}"
          end
        end

        returns = info["returns"]
        out.line
        out.line("Answer")
        out.line("  #{returns.fetch("types", "").to_s.gsub("|", " | ")}")
        out.line(Output.wrap(returns["description"].to_s, "  ")) unless returns.fetch("description", "").to_s == ""
        out.line("  Example: #{Output.encode(returns["example"], compact: true)}") if returns.key?("example")

        pages = info["paging"]
        unless pages.nil?
          sizes = pages["min_size"] > 1 ? "#{pages["min_size"]} to " : "up to "
          out.line
          out.line("Paged: add --all to get every item (#{sizes}#{pages["max_size"]} per call).")
        end
        if info["csv"]
          out.line
          out.line("Also answers as CSV: add --csv.")
        end
        # The limit of the whole account holds for every operation: only an own limit is worth a
        # line.
        limit = info["rate_limit"]
        if !limit.nil? && limit["bucket"].to_s != "account"
          out.line
          out.line("Rate limit: #{limit["calls"]} calls per #{limit["seconds"]} seconds (#{limit["bucket"]})")
        end
        unless info["errors"].empty?
          out.line
          out.line("Errors")
          info["errors"].each do |error|
            out.line("  #{error.fetch("code", "").to_s.ljust(6)} #{Output.cell(error["message"])}")
          end
        end

        out.line
        out.line("Example")
        out.line("  #{example}")
        ExitCode::OK
      end

      def command_list_methods(input)
        namespace = input.argument(0)
        only_read = input.flag("read")
        only_write = input.flag("write")
        names = input.flag("names")
        search = input.value("search")
        input.reject_remaining

        if !namespace.nil? && !Newsman.namespaces.include?(namespace)
          raise UsageError, "Unknown namespace \"#{namespace}\". The namespaces: #{Newsman.namespaces.join(", ")}."
        end

        rows = []
        Newsman.operations.each do |operation|
          next if !namespace.nil? && !operation.start_with?("#{namespace}.")

          effect = Newsman.operation_risk(operation).to_s
          next if (only_read && effect != "read") || (only_write && effect == "read")

          summary = Reference.summary(operation)
          next if search && !search.empty? && !"#{operation} #{summary}".downcase.include?(search.downcase)

          rows << { "operation" => operation, "http_method" => Newsman.operation_info(operation).http_method,
                    "effect" => effect, "summary" => summary }
        end

        if names
          rows.each { |row| @output.line(row["operation"]) }
        elsif @json
          @output.json(rows, compact: @compact)
        else
          table = rows.map do |row|
            summary = Output.cell(row["summary"])
            [row["operation"], row["http_method"], row["effect"],
             summary.length > 90 ? "#{summary[0, 87]}..." : summary]
          end
          @output.table(%w[OPERATION HTTP EFFECT SUMMARY], table)
          @output.note("#{rows.length} operations. \"newsman describe <operation>\" shows one in full.")
        end
        ExitCode::OK
      end

      def command_lists(input)
        settings = settings(input)
        input.reject_remaining

        lists = client(settings).call("list.all")
        if @json
          @output.json(lists, compact: @compact)
          return ExitCode::OK
        end

        rows = (lists.is_a?(Array) ? lists : []).grep(Hash).map do |row|
          [Output.cell(row["list_id"]), Output.cell(row["list_type"]), Output.cell(row["list_name"])]
        end
        @output.table(%w[ID TYPE NAME], rows)
        ExitCode::OK
      end

      def command_subscriber(input)
        list_id, email = list_and_email(input, "subscriber")
        settings = settings(input)
        input.reject_remaining

        subscriber = client(settings).call("subscriber.getByEmail", { "list_id" => list_id, "email" => email })
        if @json || !(subscriber.is_a?(Hash) || subscriber.is_a?(Array))
          @output.json(subscriber, compact: @compact)
          return ExitCode::OK
        end

        fields = if subscriber.is_a?(Hash)
                   subscriber.to_a
                 else
                   subscriber.each_with_index.map do |value, i|
                     [i.to_s, value]
                   end
                 end
        @output.table(%w[FIELD VALUE], fields.map { |field, value| [field, Output.cell(value)] })
        ExitCode::OK
      end

      def command_subscribe(input)
        list_id, email = list_and_email(input, "subscribe")
        settings = settings(input)
        double_opt_in = input.flag("double-opt-in")
        confirmed = input.flag("yes")
        form_id = input.value("form-id")

        props = {}
        input.values("prop").each do |pair|
          name, equals, value = pair.partition("=")
          raise UsageError, "--prop takes name=value; \"#{pair}\" is not." if equals.empty? || name.empty?

          props[name] = value
        end

        ip = input.value("ip")
        params = { "list_id" => list_id, "email" => email, "firstname" => input.value("firstname"),
                   "lastname" => input.value("lastname"), "ip" => ip.nil? ? UNKNOWN_IP : ip,
                   "props" => props.empty? ? nil : props }
        input.reject_remaining

        raise UsageError, "--form-id is used with --double-opt-in." if !form_id.nil? && !double_opt_in

        operation = "subscriber.saveSubscribe"
        if double_opt_in
          operation = "subscriber.initSubscribe"
          params["options"] = form_id.nil? || form_id.empty? ? nil : { "form_id" => form_id }
        end

        guard(operation, settings.read_only, confirmed)
        result = client(settings).call(operation, params)

        if @json
          @output.json({ "operation" => operation, "result" => result }, compact: @compact)
        elsif double_opt_in
          @output.line("A confirmation email is on its way to #{email}. The address is subscribed after the click.")
        else
          @output.line("#{email} is subscribed to list #{list_id} (subscriber id #{Output.cell(result)}).")
        end
        ExitCode::OK
      end

      def command_unsubscribe(input)
        list_id, email = list_and_email(input, "unsubscribe")
        settings = settings(input)
        confirmed = input.flag("yes")
        ip = input.value("ip")
        input.reject_remaining

        operation = "subscriber.saveUnsubscribe"
        guard(operation, settings.read_only, confirmed, "Unsubscribe #{email} from list #{list_id}?")
        result = client(settings).call(operation,
                                       { "list_id" => list_id, "email" => email, "ip" => ip.nil? ? UNKNOWN_IP : ip })

        if @json
          @output.json({ "operation" => operation, "result" => result }, compact: @compact)
        else
          @output.line("#{email} is unsubscribed from list #{list_id}.")
        end
        ExitCode::OK
      end

      def command_import(input)
        list_argument = input.argument(0)
        path = input.argument(1)
        if list_argument.nil? || path.nil? || input.argument_count > 2
          raise UsageError, 'Usage: newsman import <list_id> <file>. Run "newsman help import".'
        end

        list_id = id_of(list_argument)
        settings = settings(input)
        segments = input.values("segment").map { |segment| id_of(segment) }
        delay = positive_int(input, "delay") || 0
        wait = input.flag("wait")
        wait_timeout = positive_int(input, "wait-timeout") || 600
        input.reject_remaining

        raise UsageError, "The file #{path} cannot be read." unless File.file?(path) && File.readable?(path)

        guard("import.jsonl", settings.read_only, true)

        importer = SubscriberImporter.new(client(settings), now: @clock)
        counters = Files::Counters.new(0, 0)
        interrupted = nil
        begin
          import_ids = importer.import(list_id, Files.subscribers(path, counters), segments: segments,
                                                                                   delay_seconds: delay)
        rescue ImportInterruptedError => e
          interrupted = e
        end
        if interrupted
          # Part of the file is already with NewsMAN: say which imports, then fail as the cause
          # would.
          @output.error("The import stopped part-way. The first #{interrupted.subscribers_sent} subscribers were " \
                        "sent; NewsMAN is importing them as: #{interrupted.import_ids.join(", ")}. " \
                        "Do not send them again.")
          raise interrupted.cause || interrupted
        end

        read = counters.read
        skipped = counters.skipped
        without_email = skipped.positive? ? ", #{skipped} line(s) without an email skipped" : ""
        @output.note("#{read} subscribers sent in #{import_ids.length} call(s)#{without_email}.")

        unless wait
          if @json
            @output.json({ "import_ids" => import_ids, "subscribers" => read, "skipped" => skipped }, compact: @compact)
          else
            import_ids.each { |import_id| @output.line(import_id) }
            @output.note("NewsMAN imports in the background. " \
                         "Follow one with: newsman api import.status --import_id=ID")
          end
          return ExitCode::OK
        end

        statuses = importer.wait_until_done(import_ids, timeout: wait_timeout.to_f)
        unfinished = false
        rows = statuses.map do |import_id, status|
          state = status["status"]
          state = "" unless state.is_a?(String)
          counts = status["data"].is_a?(Hash) ? status["data"] : {}
          unfinished ||= state != "finished"
          [import_id, state == "" ? "unknown" : state, count(counts["new"]), count(counts["updated"]),
           count(counts["invalid"])]
        end

        if @json
          @output.json({ "import_ids" => import_ids, "subscribers" => read, "skipped" => skipped,
                         "statuses" => statuses }, compact: @compact)
        else
          @output.table(%w[IMPORT STATUS NEW UPDATED INVALID], rows)
        end
        if unfinished
          @output.error("Not every import finished: see the status above.")
          return ExitCode::API
        end
        ExitCode::OK
      end

      def command_send_status(input)
        list_id = input.argument(0)
        send_id = input.argument(1)
        email = input.argument(2)
        if list_id.nil? || send_id.nil? || email.nil? || input.argument_count > 3
          raise UsageError, "Usage: newsman send-status <list_id> <send_id> <email>. " \
                            'Run "newsman help send-status".'
        end
        unless email.include?("@")
          raise UsageError, "\"#{email}\" is not an email address. " \
                            "The order is: newsman send-status <list_id> <send_id> <email>."
        end

        account_id = input.value("account-id")
        settings = settings(input)
        input.reject_remaining

        account_id = nil if account_id && account_id.empty?
        mailer = TransactionalMailer.new(client(settings), list_id: id_of(list_id), account_id: account_id)
        status = mailer.status(send_id, email)
        events = status.events.map { |event| event_of(event) }

        if @json
          @output.json({ "send_id" => status.send_id, "email" => status.email, "state" => status.state,
                         "reason" => status.reason, "events" => events }, compact: @compact)
          return ExitCode::OK
        end

        @output.line("#{status.send_id} to #{status.email}: #{status.state}")
        @output.line("Reason: #{Output.cell(status.reason)}") unless status.reason == ""
        if events.empty?
          @output.line("The history has nothing about this message yet.")
          return ExitCode::OK
        end
        @output.line
        @output.table(%w[TIME EVENT REASON], events.map do |event|
          [event["time"], Output.cell(event["action"]), Output.cell(event["reason"])]
        end)
        ExitCode::OK
      end

      def command_login(input)
        name = first(input.value("profile"), @env["NEWSMAN_PROFILE"], DEFAULT_PROFILE)
        given = input.value("token")
        endpoint = input.value("endpoint") || ""
        read_only = input.flag("read-only")
        make_default = input.flag("make-default")
        timeout = positive_int(input, "timeout")
        input.reject_remaining

        unless ProfileStore.valid_name?(name)
          raise UsageError, "A profile name has letters, digits, dots, dashes and underscores, and starts " \
                            "with a letter or a digit."
        end
        store = store()

        given = ask_secret("NewsMAN token (user id, a dash, the API key): ") if given.nil?
        token = given.strip
        raise UsageError, "No token was given. Pass --token, or pipe the token on the standard input." if token.empty?

        settings = Settings.new(token: token, source: "the token given", endpoint: endpoint, read_only: read_only,
                                timeout: timeout, no_retry: false)
        lists = client(settings).call("list.all")
        store.set(name, token, endpoint: endpoint, read_only: read_only, make_default: make_default)

        count = lists.is_a?(Array) ? lists.length : 0
        if @json
          @output.json({ "profile" => name, "path" => store.path, "lists" => count, "read_only" => read_only },
                       compact: @compact)
        else
          @output.line("NewsMAN accepted the token (#{count} lists). Profile \"#{name}\" saved in #{store.path}.")
        end
        ExitCode::OK
      end

      def command_logout(input)
        store = store()
        name = first(input.value("profile"), @env["NEWSMAN_PROFILE"]) || store.default_name
        input.reject_remaining

        raise UsageError, "There is no profile \"#{name}\". Run \"newsman profiles\"." unless store.remove(name)

        if @json
          @output.json({ "removed" => name }, compact: @compact)
        else
          @output.line("Profile \"#{name}\" removed from this computer. The API key is still valid: " \
                       "delete it in the NewsMAN account (Account > API) to revoke it.")
        end
        ExitCode::OK
      end

      def command_profiles(input)
        input.reject_remaining
        store = store()
        default_name = store.default_name

        rows = []
        listed = []
        store.all.each do |name, profile|
          user_id, dash, = profile.token.partition("-")
          user_id = "" if dash.empty?
          endpoint = profile.endpoint.empty? ? Client::DEFAULT_ENDPOINT : profile.endpoint
          rows << [name == default_name ? "*" : "", name, user_id,
                   profile.read_only ? "read-only" : "read and write", endpoint]
          listed << { "name" => name, "default" => name == default_name, "user_id" => user_id,
                      "read_only" => profile.read_only, "endpoint" => endpoint }
        end

        if @json
          @output.json({ "path" => store.path, "profiles" => listed }, compact: @compact)
        elsif rows.empty?
          @output.line("No profile is saved in #{store.path}. Run \"newsman login\".")
        else
          @output.table(["", "NAME", "USER ID", "MODE", "ENDPOINT"], rows)
          @output.note("Saved in #{store.path}. * is the default profile.")
        end
        ExitCode::OK
      end

      def command_doctor(input)
        exit_code = ExitCode::OK
        checks = [
          { "name" => "Ruby", "ok" => (RUBY_VERSION.split(".").map(&:to_i) <=> [3, 3]) >= 0,
            "detail" => "#{RUBY_VERSION} (3.3 or above is needed)" },
          { "name" => "SDK", "ok" => true,
            "detail" => "#{SDK} #{VERSION}, #{Newsman.operations.length} API operations" }
        ]

        client = nil
        begin
          settings = settings(input)
          input.reject_remaining
          client = client(settings)
          checks << { "name" => "Token", "ok" => true,
                      "detail" => "from #{settings.source}, user id #{client.user_id}" }
          checks << { "name" => "Endpoint", "ok" => true, "detail" => client.endpoint }
          checks << { "name" => "Mode", "ok" => true, "detail" => settings.read_only ? "read-only" : "read and write" }
        rescue ConfigurationError => e
          exit_code = ExitCode::AUTH
          checks << { "name" => "Token", "ok" => false, "detail" => e.message }
        end

        unless client.nil?
          begin
            started = @clock.call
            lists = client.call("list.all")
            took = ((@clock.call - started) * 1000).round
            count = lists.is_a?(Array) ? lists.length : 0
            checks << { "name" => "NewsMAN", "ok" => true,
                        "detail" => "accepted the token: #{count} lists, answer in #{took} ms" }
          rescue Newsman::Error => e
            detail = e.message
            if e.is_a?(AuthenticationError) || e.is_a?(AccessDeniedError)
              exit_code = ExitCode::AUTH
              detail = "refused the token: #{detail}"
            elsif e.is_a?(APIError) && e.status < 500
              exit_code = ExitCode::API
            else
              exit_code = ExitCode::NETWORK
            end
            checks << { "name" => "NewsMAN", "ok" => false, "detail" => detail }
          end
        end

        exit_code = ExitCode::FAILURE if exit_code == ExitCode::OK && !checks.all? { |check| check["ok"] }
        if @json
          @output.json({ "ok" => exit_code == ExitCode::OK, "checks" => checks }, compact: @compact)
        else
          checks.each do |check|
            @output.line("#{(check["ok"] ? "ok" : "FAIL").ljust(5)} #{check["name"].ljust(20)} #{check["detail"]}")
          end
        end
        exit_code
      end

      def command_mcp(input)
        settings = settings(input)
        allow_writes = input.flag("allow-writes")
        allow = input.values("allow")
        input.reject_remaining

        # A pattern that covers nothing is a typing mistake; started anyway, the agent would
        # silently miss the operations the pattern was meant to offer.
        allow.each do |given|
          pattern = given.strip
          next if Newsman.operations.any? { |operation| Agent.pattern_matches?(pattern, operation) }

          near = Params.closest(pattern, Newsman.operations)
          raise UsageError, "--allow=#{pattern} matches no operation.#{" Did you mean #{near}?" unless near.nil?} " \
                            "A pattern is an operation (list.all) or a namespace with a star (subscriber.*). " \
                            'Run "newsman list-methods" to see the operations.'
        end

        server = MCP::Server.new(client(settings), allow_writes: allow_writes && !settings.read_only, allow: allow)
        # One message per line, read as the agent sends them.
        lines = Enumerator.new do |out|
          while (line = @stdin.read_line)
            out << line
          end
        end
        server.run(lines, @output.stdout)
        ExitCode::OK
      end

      # Where the token and the other connection settings come from. See the main help for the
      # order.
      def settings(input)
        env = @env
        token = input.value("token")
        profile_name = input.value("profile")
        endpoint = first(input.value("endpoint"), env["NEWSMAN_API_ENDPOINT"], "")
        read_only = input.flag("read-only")
        read_only ||= yes?(env["NEWSMAN_READ_ONLY"])
        timeout = positive_int(input, "timeout")
        no_retry = input.flag("no-retry")
        source = "--token"

        if token.nil? && profile_name.nil?
          if given?(env["NEWSMAN_API_TOKEN"])
            token = env["NEWSMAN_API_TOKEN"]
            # A program that runs the tool for its own account names the place the token really
            # comes from.
            source = given?(env[TOKEN_SOURCE]) ? env[TOKEN_SOURCE] : "the environment (NEWSMAN_API_TOKEN)"
          elsif given?(env["NEWSMAN_USER_ID"]) && given?(env["NEWSMAN_API_KEY"])
            token = "#{env["NEWSMAN_USER_ID"]}-#{env["NEWSMAN_API_KEY"]}"
            source = "the environment (NEWSMAN_USER_ID, NEWSMAN_API_KEY)"
          end
        end

        if token.nil?
          path = ProfileStore.default_path(env)
          store = path.nil? ? nil : ProfileStore.new(path)
          from_env = given?(env["NEWSMAN_PROFILE"]) ? env["NEWSMAN_PROFILE"] : nil
          name = first(profile_name, from_env) || (store.nil? ? DEFAULT_PROFILE : store.default_name)
          profile = store&.get(name)
          if profile.nil? && !(profile_name.nil? && from_env.nil?)
            raise ConfigurationError, "There is no profile \"#{name}\". Run \"newsman profiles\", or " \
                                      "\"newsman login --profile=#{name}\"."
          end
          unless profile.nil?
            token = profile.token
            source = "the profile \"#{name}\" (#{store.path})"
            read_only ||= profile.read_only
            endpoint = profile.endpoint if endpoint == ""
          end
        end

        Settings.new(token: token, source: source, endpoint: endpoint, read_only: read_only, timeout: timeout,
                     no_retry: no_retry)
      end

      def client(settings) = new_client(settings, @create_client)

      def new_client(settings, create)
        if settings.token.nil? || settings.token.empty?
          raise ConfigurationError, "No NewsMAN token is configured. Set NEWSMAN_API_TOKEN (user id, a dash, the " \
                                    'API key), run "newsman login", or pass --token.'
        end

        options = { user_agent_suffix: "cli" }
        options[:endpoint] = settings.endpoint unless settings.endpoint.empty?
        options[:timeout] = settings.timeout unless settings.timeout.nil?
        options[:max_retries] = 0 if settings.no_retry
        begin
          create.call(settings.token, **options)
        rescue InvalidArgumentError => e
          raise ConfigurationError, "The settings from #{settings.source} cannot be used: #{e.message}"
        end
      end

      def store
        path = ProfileStore.default_path(@env)
        if path.nil?
          raise ConfigurationError, "No home directory is known for the profile file. " \
                                    "Set NEWSMAN_CONFIG to the path of the file."
        end

        ProfileStore.new(path)
      end

      # Stops an operation that must not run: any change in read-only mode, and a send or a
      # delete that nobody confirmed.
      #
      # @raise [RefusedError] when the operation is not to run
      def guard(operation, read_only, confirmed, question = "Run it?")
        risk = Newsman.operation_risk(operation)
        return if risk == :read
        raise RefusedError, "Read-only mode: #{operation} changes data, so it was not run." if read_only
        return if confirmed || risk == :write

        effect = EFFECTS.fetch(risk)
        unless @interactive
          raise RefusedError, "#{operation} #{effect}. Nothing was done. " \
                              "Add --yes to run it, or --dry-run to see the request."
        end

        @output.error("#{operation} #{effect}.")
        @output.error("#{question} Type \"yes\" to go on:")
        answer = @stdin.read_line
        raise RefusedError, "Not confirmed. Nothing was done." if answer.nil? || !%w[yes
                                                                                     y].include?(answer.strip.downcase)
      end

      def list_and_email(input, command)
        list_id = input.argument(0)
        email = input.argument(1)
        if list_id.nil? || email.nil? || input.argument_count > 2
          raise UsageError, "Usage: newsman #{command} <list_id> <email>. Run \"newsman help #{command}\"."
        end
        unless email.include?("@")
          raise UsageError, "\"#{email}\" is not an email address. " \
                            "The list id comes first: newsman #{command} <list_id> <email>."
        end

        [id_of(list_id), email]
      end

      def positive_int(input, name)
        value = input.value(name)
        return nil if value.nil?
        raise UsageError, "--#{name} takes a whole number above 0." unless whole?(value, 9)

        Integer(value, 10)
      end

      # Asks for a value that must not stay on the screen; read as a plain line when piped.
      def ask_secret(prompt)
        return @stdin.read_line || "" unless @interactive

        @output.error(prompt)
        return @stdin.read_line || "" unless @stdin.respond_to?(:read_secret)

        begin
          secret = @stdin.read_secret
          secret.is_a?(String) ? secret : ""
        ensure
          # The Enter key was not shown either.
          @output.error("")
        end
      end

      def failed(exit_code, type, message, error = nil)
        if @json
          details = { "type" => type, "message" => message, "exit_code" => exit_code }
          if error
            details["code"] = error.code
            details["operation"] = error.operation
          end
          @output.error(Output.encode({ "error" => details }, compact: true))
        else
          where = error.nil? ? "" : " (#{error.operation}, code #{error.code})"
          @output.error("Error: #{message}#{where}")
        end
        exit_code
      end

      def yes?(value) = %w[1 true yes on].include?(value.to_s.downcase)

      def given?(value) = !value.nil? && !value.empty?

      # The first value that was given, or nil.
      def first(*values) = values.find { |value| !value.nil? }

      def did_you_mean(word, candidates)
        near = Params.closest(word, candidates)
        near.nil? ? "" : " Did you mean \"#{near}\"?"
      end

      # True for a whole number above zero written with plain digits, of at most so many.
      def whole?(value, digits) = /\A[1-9][0-9]*\z/.match?(value) && value.length <= digits

      # A whole number as a number, anything else as it is.
      def id_of(value)
        whole?(value, 18) && Integer(value, 10) <= Params::MAX_SAFE_INTEGER ? Integer(value, 10) : value
      end

      def count(value) = Output.cell(value.nil? ? 0 : value)

      def text_of(value)
        return value if value.is_a?(String)

        JSText.number?(value) ? JSText.number_text(value) : ""
      end

      # One history entry as "newsman send-status" shows it.
      def event_of(event)
        entry = event.is_a?(Hash) ? event : {}
        data = entry["data"]
        meta = data.is_a?(Hash) ? data["meta"] : nil
        meta = {} unless meta.is_a?(Hash)
        reason = text_of(meta["reason"])
        reason = text_of(meta["bounce_error_message"]) if reason == ""
        { "action" => entry["action"], "timestamp" => entry["timestamp"], "time" => utc(entry["timestamp"]),
          "reason" => reason, "subject" => text_of(meta["subject"]) }
      end

      # Seconds since 1970 as "2025-12-07 09:35:00 UTC"; empty for what is not a moment.
      def utc(timestamp)
        seconds = timestamp.is_a?(String) ? JSText.to_number(timestamp) : timestamp
        return "" unless JSText.number?(seconds)
        return "" if seconds.is_a?(Float) && !seconds.finite?
        return "" unless seconds.between?(FIRST_MOMENT, LAST_MOMENT)

        Time.at(seconds).utc.strftime("%Y-%m-%d %H:%M:%S UTC")
      end
    end
  end
end
