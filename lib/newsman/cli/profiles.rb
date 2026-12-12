# frozen_string_literal: true

require "json"
require "securerandom"

module Newsman
  module CLI
    # The profile used when none is named.
    DEFAULT_PROFILE = "default"

    # One saved account: the authorization token ("<user_id>-<api_key>"), the API base URL (empty
    # for the usual one), and whether the commands that use it never change anything.
    Profile = Data.define(:token, :endpoint, :read_only) do
      alias_method :read_only?, :read_only

      # The profile as it is written in the file.
      def to_h = { "token" => token, "endpoint" => endpoint, "read_only" => read_only }

      def inspect = "#<Newsman::CLI::Profile endpoint=#{endpoint.inspect} read_only=#{read_only}>"
      alias_method :to_s, :inspect
    end

    # The named accounts ("profiles") the command line tool keeps on this computer.
    #
    # They are in one JSON file only its owner can read. The PHP, Node.js, Python and Go tools
    # read and write the same file, in the same format.
    class ProfileStore
      NAME = /\A[A-Za-z0-9][A-Za-z0-9._-]{0,63}\z/
      private_constant :NAME

      # Where the file is for this user: $NEWSMAN_CONFIG, or newsman/config.json under the
      # configuration directory of the user.
      #
      # @param env [Hash{String => String}] the environment
      # @return [String, nil] the path, nil when no home directory is known
      def self.default_path(env)
        config = env["NEWSMAN_CONFIG"]
        return config unless config.nil? || config.empty?

        [%w[XDG_CONFIG_HOME newsman], %w[HOME .config/newsman], %w[APPDATA newsman]].each do |variable, folder|
          value = env[variable]
          return "#{value.sub(%r{[/\\]+\z}, "")}/#{folder}/config.json" unless value.nil? || value.empty?
        end
        nil
      end

      # @return [Boolean] whether a profile may have this name
      def self.valid_name?(name) = NAME.match?(name)

      # @return [String] the path of the file
      attr_reader :path

      # @param path [String] the path of the file
      def initialize(path)
        @path = path
      end

      # Every saved profile, by name.
      #
      # @return [Hash{String => Profile}]
      # @raise [ConfigurationError] when the file cannot be read as JSON
      def all = read["profiles"]

      # @return [Profile, nil]
      def get(name) = all[name]

      # @return [String] the profile used when none is named
      def default_name = read["default_profile"]

      # Saves a profile, in place of the one with the same name. The first profile saved becomes
      # the default one.
      #
      # @raise [ConfigurationError] when the file cannot be read or written
      def set(name, token, endpoint: "", read_only: false, make_default: false)
        data = read
        data["profiles"][name] = Profile.new(token: token, endpoint: endpoint, read_only: read_only)
        data["default_profile"] = name if make_default || data["profiles"].length == 1
        write(data)
      end

      # Removes a profile.
      #
      # @return [Boolean] false when there was no such profile
      # @raise [ConfigurationError] when the file cannot be read or written
      def remove(name)
        data = read
        return false unless data["profiles"].key?(name)

        data["profiles"].delete(name)
        data["default_profile"] = data["profiles"].keys.first || DEFAULT_PROFILE if data["default_profile"] == name
        write(data)
        true
      end

      def inspect = "#<Newsman::CLI::ProfileStore #{@path}>"

      private

      def read
        data = { "default_profile" => DEFAULT_PROFILE, "profiles" => {} }
        return data unless File.exist?(@path)

        decoded = begin
          JSON.parse(File.binread(@path).force_encoding(::Encoding::UTF_8))
        rescue SystemCallError, IOError, JSON::ParserError, ::EncodingError
          nil # Reported below.
        end
        unless decoded.is_a?(Hash) || decoded.is_a?(Array)
          raise ConfigurationError, "The configuration file #{@path} cannot be read as JSON."
        end

        stored = decoded.is_a?(Hash) ? decoded : {}
        profiles = stored["profiles"]
        # PHP writes a list for what it holds under whole-number names.
        entries = case profiles
                  when Hash then profiles.to_a
                  when Array then profiles.each_with_index.map { |profile, index| [index.to_s, profile] }
                  else []
                  end
        entries.each do |name, profile|
          token = profile.is_a?(Hash) ? profile["token"] : nil
          next unless token.is_a?(String) && !token.empty?

          endpoint = profile["endpoint"]
          data["profiles"][name] = Profile.new(token: token, endpoint: endpoint.is_a?(String) ? endpoint : "",
                                               read_only: profile["read_only"] == true)
        end
        default = stored["default_profile"]
        data["default_profile"] = default if default.is_a?(String) && !default.empty?
        data
      end

      def write(data)
        directory = File.dirname(@path)
        begin
          make_private_directories(directory)
        rescue SystemCallError
          raise ConfigurationError, "The directory #{directory} cannot be created."
        end

        # Written under another name with the final permissions, then moved: the keys are never in
        # a file other users can read, and a failed write leaves the old file whole.
        temporary = "#{@path}.#{SecureRandom.hex(6)}.tmp"
        stored = { "default_profile" => data["default_profile"],
                   "profiles" => data["profiles"].transform_values(&:to_h) }
        begin
          File.open(temporary, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |file|
            file.write("#{JSON.pretty_generate(stored, indent: "    ")}\n")
          end
          File.chmod(0o600, temporary)
          File.rename(temporary, @path)
        rescue SystemCallError, IOError
          # When there is nothing to remove, nothing was left behind.
          begin
            File.unlink(temporary)
          rescue SystemCallError
            nil
          end
          raise ConfigurationError, "The configuration file #{@path} cannot be written."
        end
      end

      # Creates a directory and the missing ones above it, each open to its owner only.
      def make_private_directories(directory)
        missing = []
        current = directory
        until File.directory?(current)
          missing << current
          parent = File.dirname(current)
          break if parent == current

          current = parent
        end
        missing.reverse_each do |path|
          Dir.mkdir(path, 0o700)
        rescue Errno::EEXIST
          # Made by another run of the tool in the meantime.
          raise unless File.directory?(path)
        end
      end
    end
  end
end
