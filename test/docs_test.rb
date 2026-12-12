# frozen_string_literal: true

require_relative "test_helper"
require "newsman/cli"
require "prism"
require "stringio"

# Keeps the documentation honest: README.md, AGENTS.md, llms.txt, CHANGELOG.md, SECURITY.md and
# the pages under docs/.
#
# - Every ```ruby block of README.md, AGENTS.md and docs/guide parses. The names it uses are
#   checked against the SDK without running it: the methods of client and of its namespaces,
#   the constants under Newsman, the methods of Newsman's modules and classes, the methods of
#   the variables a page makes with Newsman::...new, and the keyword arguments of all of these
#   (none unknown, none required left out).
# - A block marked "```ruby run" also runs, offline: it makes its own
#   Newsman::Testing::MockAPI. What it prints is kept from the test output.
# - A block marked "```ruby no-check" is not checked at all.
# - Every ```json block is valid JSON, every relative link leads to a file of the repository,
#   and GitHub links point only to the public NewsMAN repositories.
class DocsTest < Minitest::Test
  ROOT = File.expand_path("..", __dir__)

  # The public repositories a page may link to.
  GITHUB = %w[
    https://github.com/Newsman/newsman-sdk-ruby
    https://github.com/Newsman/newsman-sdk-php
    https://github.com/Newsman/newsman-sdk-nodejs
    https://github.com/Newsman/newsman-bridges-ruby
  ].freeze

  # The domains an email address of a page may have: the example domains and NewsMAN's own.
  EMAIL_DOMAINS = %w[example.org example.com example.net newsman.dev newsman.com].freeze

  Block = Struct.new(:page, :line, :lang, :flags, :code) do
    def to_s = "#{page}:#{line}"
    def flag?(name) = flags.include?(name)
  end

  # The pages that must be there.
  PAGES = %w[README.md AGENTS.md llms.txt CHANGELOG.md SECURITY.md docs/README.md docs/reference/README.md] +
          %w[getting-started configuration errors subscribers messages ecommerce webhooks oauth cli ai-agents
             testing concurrency data-work ruby].map { |name| "docs/guide/#{name}.md" }

  def self.code_pages
    (%w[README.md AGENTS.md] + Dir.glob("docs/guide/*.md", base: ROOT).sort)
      .select { |page| File.file?(File.join(ROOT, page)) }
  end

  def self.text_pages
    (code_pages + %w[llms.txt CHANGELOG.md SECURITY.md docs/README.md] +
      Dir.glob("docs/reference/*.md", base: ROOT).sort).select { |page| File.file?(File.join(ROOT, page)) }
  end

  def self.blocks_of(page)
    blocks = []
    open = nil
    File.readlines(File.join(ROOT, page), chomp: true).each_with_index do |text, index|
      if open.nil?
        m = text.match(/\A(\s*)```(\S*)\s*(.*)\z/) or next
        open = { indent: m[1].length, block: Block.new(page, index + 1, m[2], m[3].split, +"") }
      elsif text.match?(/\A\s*```\s*\z/)
        blocks << open[:block]
        open = nil
      else
        open[:block].code << text.sub(/\A {0,#{open[:indent]}}/, "") << "\n"
      end
    end
    raise "#{page}: a fenced block is not closed" if open

    blocks
  end

  def self.ruby_blocks
    code_pages.flat_map { |page| blocks_of(page) }.select { |b| b.lang == "ruby" && !b.flag?("no-check") }
  end

  def blocks_of(page) = self.class.blocks_of(page)

  test "the pages to check are there" do
    PAGES.each { |page| assert File.file?(File.join(ROOT, page)), "#{page} is missing" }
    refute_empty self.class.ruby_blocks
    assert(self.class.ruby_blocks.any? { |b| b.flag?("run") }, "no block runs")
  end

  test "every ruby block of the docs parses" do
    failures = self.class.ruby_blocks.filter_map do |b|
      errors = Prism.parse(b.code).errors
      "#{b}: #{errors.first.message} (line #{errors.first.location.start_line})" if errors.any?
    end

    assert_empty failures
  end

  test "the ruby blocks of the docs use only names the SDK has" do
    failures = []
    self.class.code_pages.each do |page|
      checker = NameChecker.new(page)
      blocks_of(page).each do |b|
        next unless b.lang == "ruby" && !b.flag?("no-check")

        result = Prism.parse(b.code)
        next if result.errors.any?

        checker.check(b, result.value)
      end
      failures.concat(checker.failures)
    end

    assert_empty failures
  end

  test "the ruby blocks marked run run offline" do
    self.class.ruby_blocks.select { |b| b.flag?("run") }.each do |b|
      out = StringIO.new
      saved = $stdout
      $stdout = out
      begin
        fresh_binding.eval(b.code, "#{b.page}:#{b.line}", b.line + 1)
      rescue Exception => e # rubocop:disable Lint/RescueException
        flunk "#{b} raised #{e.class}: #{e.message}\n#{e.backtrace.first(3).join("\n")}"
      ensure
        $stdout = saved
      end
    end
  end

  test "every json block of the docs is valid JSON" do
    self.class.text_pages.each do |page|
      blocks_of(page).select { |b| b.lang == "json" }.each do |b|
        JSON.parse(b.code)
      rescue JSON::ParserError => e
        flunk "#{b}: #{e.message}"
      end
    end
  end

  test "the relative links of the docs lead to a file of the repository" do
    failures = []
    self.class.text_pages.each do |page|
      links_of(page).each do |link|
        next if link.match?(/\A[a-z]+:/) || link.start_with?("#")

        path = link.split("#", 2).first
        target = File.expand_path(path, File.dirname(File.join(ROOT, page)))
        failures << "#{page}: #{link}" unless target.start_with?(ROOT) && File.exist?(target)
      end
    end

    assert_empty failures
  end

  test "the docs link only to the public repositories" do
    failures = []
    self.class.text_pages.each do |page|
      File.read(File.join(ROOT, page)).scan(%r{https?://(?:www\.)?github\.com/[^\s)>"'`]*}) do |link|
        failures << "#{page}: #{link}" unless GITHUB.any? { |repo| link == repo || link.start_with?("#{repo}/") }
      end
    end

    assert_empty failures
  end

  test "the email addresses of the docs are example addresses" do
    failures = []
    pages = self.class.text_pages.reject { |page| page.start_with?("docs/reference/") }
    pages.each do |page|
      File.read(File.join(ROOT, page)).scan(/[A-Za-z0-9._%+-]+@([A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)+)/) do |(domain)|
        failures << "#{page}: #{domain}" unless EMAIL_DOMAINS.include?(domain.downcase)
      end
    end

    assert_empty failures
  end

  test "the gem is installed by its own name" do
    self.class.text_pages.each do |page|
      text = File.read(File.join(ROOT, page))

      refute_match(/gem install newsman(?!-sdk)\b/, text, page)
      refute_match(/gem "newsman"/, text, page)
      refute_match(%r{require "newsman"(?!/)}, text, page)
    end
  end

  private

  def fresh_binding = Object.new.instance_eval { binding }

  def links_of(page)
    text = File.read(File.join(ROOT, page))
    # Not the links inside code.
    text = text.gsub(/^\s*```.*?^\s*```/m, "").gsub(/`[^`\n]*`/, "")
    text.scan(/\]\(([^)\s]+)\)/).flatten
  end

  # Checks the names a block uses against the SDK, without running it.
  class NameChecker < Prism::Visitor
    attr_reader :failures

    NAMESPACES = begin
      client = Newsman::Testing::MockAPI.new.client
      Newsman.namespaces.to_h { |ns| [ns.to_sym, client.public_send(ns).class] }
    end

    def initialize(page)
      super()
      @page = page
      @failures = []
      @types = {} # variable name => the class of Newsman it was made from, kept for the whole page
    end

    def check(block, node)
      @block = block
      node.accept(self)
    end

    def visit_local_variable_write_node(node)
      klass = made_from(node.value)
      klass ? @types[node.name] = klass : @types.delete(node.name)
      super
    end

    def visit_constant_path_node(node)
      resolve(node) if node.slice.delete_prefix("::").start_with?("Newsman::")
      # The parts of the path are not checked on their own.
    end

    def visit_call_node(node)
      check_call(node)
      super
    end

    private

    def report(node, text)
      @failures << "#{@block.page}:#{@block.line + node.location.start_line}: #{text}"
      nil
    end

    def constant(node)
      Object.const_get(node.slice.delete_prefix("::"))
    rescue NameError
      nil
    end

    def resolve(node)
      constant(node) || report(node, "#{node.slice} does not exist")
    end

    def newsman_constant?(node)
      (node.is_a?(Prism::ConstantPathNode) && node.slice.delete_prefix("::").start_with?("Newsman::")) ||
        (node.is_a?(Prism::ConstantReadNode) && node.name == :Newsman)
    end

    # The class of Newsman a value is made from: Newsman::X.new(...); a Newsman::Client for
    # something.client and client.with.
    def made_from(value)
      return nil unless value.is_a?(Prism::CallNode)

      if value.name == :new && newsman_constant?(value.receiver)
        klass = constant(value.receiver)
        return klass if klass.is_a?(Class)
      end
      return Newsman::Client if value.name == :client && value.receiver
      return Newsman::Client if value.name == :with && client?(value.receiver)

      nil
    end

    # Whether a node is a Newsman::Client: a variable named client (unless the page made it
    # from another class), or one made from a client.
    def client?(node)
      case node
      when Prism::LocalVariableReadNode
        @types.key?(node.name) ? @types[node.name] == Newsman::Client : node.name == :client
      when Prism::CallNode then node.receiver.nil? && node.arguments.nil? && node.name == :client
      else false
      end
    end

    def check_call(node)
      receiver = node.receiver
      return if receiver.nil?

      if receiver.is_a?(Prism::CallNode) && NAMESPACES.key?(receiver.name) && client?(receiver.receiver)
        klass = NAMESPACES[receiver.name]
        name = "client.#{receiver.name}.#{node.name}"
        return report(node, "#{name} does not exist") unless klass.public_method_defined?(node.name)

        return keywords(node, klass.instance_method(node.name).parameters, name)
      end
      if client?(receiver)
        return if NAMESPACES.key?(node.name)
        unless Newsman::Client.public_method_defined?(node.name)
          return report(node, "client.#{node.name} does not exist")
        end

        return keywords(node, Newsman::Client.instance_method(node.name).parameters, "client.#{node.name}")
      end
      if receiver.is_a?(Prism::LocalVariableReadNode) && @types[receiver.name]
        klass = @types[receiver.name]
        return report(node, "#{klass}##{node.name} does not exist") unless klass.public_method_defined?(node.name)

        return keywords(node, klass.instance_method(node.name).parameters, "#{klass}##{node.name}")
      end
      return unless newsman_constant?(receiver)

      mod = constant(receiver) or return # reported as a constant
      if node.name == :new && mod.is_a?(Class)
        return keywords(node, mod.instance_method(:initialize).parameters, "#{mod}.new")
      end
      return report(node, "#{mod}.#{node.name} does not exist") unless mod.respond_to?(node.name)

      keywords(node, mod.method(node.name).parameters, "#{mod}.#{node.name}")
    end

    # The keyword arguments of a call against the parameters of the method: none unknown, none
    # required left out.
    def keywords(node, parameters, name)
      kinds = parameters.map(&:first)
      # A method without keywords takes a last Hash as a positional argument.
      return unless kinds.intersect?(%i[key keyreq keyrest])

      args = node.arguments&.arguments || []
      hash = args.last.is_a?(Prism::KeywordHashNode) ? args.last : nil
      given = []
      splat = false
      hash&.elements&.each do |element|
        if element.is_a?(Prism::AssocNode) && element.key.is_a?(Prism::SymbolNode)
          given << element.key.unescaped.to_sym
        else
          splat = true
        end
      end
      unless kinds.include?(:keyrest)
        unknown = given - parameters.filter_map { |kind, name| name if %i[key keyreq].include?(kind) }
        report(node, "#{name} has no keyword #{unknown.join(", ")}") if unknown.any?
      end
      return if splat

      missing = parameters.filter_map { |kind, name| name if kind == :keyreq } - given
      report(node, "#{name} needs the keyword #{missing.join(", ")}") if missing.any?
    end
  end
end
