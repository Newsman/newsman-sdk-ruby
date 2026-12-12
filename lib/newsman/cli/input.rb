# frozen_string_literal: true

module Newsman
  module CLI
    # The parsed command line: the command, its arguments and its options.
    #
    # An option is "--name=value" or "--name value". The options listed in FLAGS take no value.
    # In option names "-" and "_" are the same, so "--list-id" and "--list_id" both work.
    #
    # @api private
    class Input
      # Options that never take a value.
      FLAGS = %w[help version json compact jsonl csv all yes read-only dry-run quiet force no-retry wait
                 double-opt-in names read write allow-writes make-default].freeze
      SHORT = { "h" => "help", "V" => "version", "y" => "yes", "q" => "quiet", "p" => "param" }.freeze
      SHORT_OPTION = /\A-([A-Za-z])(=(.*))?\z/m
      ON = %w[1 true yes on].freeze
      OFF = ["0", "false", "no", "off", ""].freeze
      Option = Struct.new(:key, :value, :name)
      private_constant :SHORT, :SHORT_OPTION, :ON, :OFF, :Option

      # @param argv [Array<String>] the command line without the program name
      # @raise [UsageError] when an option has no value, or a flag was given one
      def initialize(argv)
        @arguments = []
        @options = []
        @used = {}

        position = 0
        while position < argv.length
          arg = argv[position]
          position += 1
          if arg == "--"
            @arguments.concat(argv[position..])
            break
          end

          value = nil
          short = SHORT_OPTION.match(arg)
          if arg.start_with?("--") && arg.length > 2
            name, equals, rest = arg[2..].partition("=")
            value = rest unless equals.empty?
          elsif short && SHORT.key?(short[1])
            name = SHORT[short[1]]
            value = short[2].nil? ? nil : short[3].to_s
          else
            @arguments << arg
            next
          end

          key = name.tr("_", "-")
          if FLAGS.include?(key)
            unless value.nil? || ON.include?(value.downcase)
              next if OFF.include?(value.downcase)

              raise UsageError, "The option --#{name} takes no value."
            end
            @options << Option.new(key, nil, name)
            next
          end

          if value.nil?
            raise UsageError, "The option --#{name} needs a value: --#{name}=VALUE." if position >= argv.length

            following = argv[position]
            # "--firstname --dry-run": the value was forgotten. Taking the next option as the value
            # would drop a safety flag (--dry-run, --read-only) without a word.
            if following.start_with?("--") || short?(following)
              raise UsageError, "The option --#{name} needs a value, and \"#{following}\" follows it. " \
                                "Write --#{name}=VALUE (this form also takes a value that starts with a dash)."
            end
            value = following
            position += 1
          end
          @options << Option.new(key, value, name)
        end
      end

      # @return [String, nil] the command, the first argument
      def command = @arguments.first

      # The argument at a position after the command: 0 is the first one.
      def argument(position) = @arguments[position + 1]

      # @return [Integer] how many arguments follow the command
      def argument_count = [0, @arguments.length - 1].max

      # @return [Boolean] whether the flag was given
      def flag(name)
        found = false
        @options.each_with_index do |option, index|
          next unless option.key == name && option.value.nil?

          @used[index] = true
          found = true
        end
        found
      end

      # The value of an option; the last one when it was given several times.
      def value(name) = values(name).last

      # Every value of an option that may be repeated.
      def values(name)
        found = []
        @options.each_with_index do |option, index|
          next unless option.key == name && !option.value.nil?

          @used[index] = true
          found << option.value
        end
        found
      end

      # The options no command asked about so far: name as typed, value.
      #
      # @return [Array<Array(String, String)>]
      def remaining
        @options.each_with_index.filter_map do |option, index|
          [option.name, option.value.nil? ? "true" : option.value] unless @used[index]
        end
      end

      # Refuses the options the command does not know.
      #
      # @raise [UsageError] when an option was given that the command did not ask about
      def reject_remaining
        rest = remaining
        raise UsageError, "Unknown option --#{rest[0][0]}. Run \"newsman help #{command}\"." unless rest.empty?
      end

      private

      def short?(text)
        match = SHORT_OPTION.match(text)
        !match.nil? && SHORT.key?(match[1])
      end
    end
  end
end
