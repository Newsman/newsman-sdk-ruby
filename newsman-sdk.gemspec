# frozen_string_literal: true

require_relative "lib/newsman/version"

Gem::Specification.new do |spec|
  spec.name = "newsman-sdk"
  spec.version = Newsman::VERSION
  spec.authors = ["NewsMAN"]
  spec.summary = "The NewsMAN API V2 for Ruby: every operation, paging, bulk imports, " \
                 "transactional email, webhooks, OAuth, a command line tool and an MCP server."
  spec.homepage = "https://github.com/Newsman/newsman-sdk-ruby"
  spec.license = "MIT"
  spec.required_ruby_version = ">= 3.3"

  spec.metadata = {
    "source_code_uri" => spec.homepage,
    "changelog_uri" => "#{spec.homepage}/blob/main/CHANGELOG.md",
    "bug_tracker_uri" => "#{spec.homepage}/issues",
    "rubygems_mfa_required" => "true"
  }

  spec.files = Dir["lib/**/*.{rb,json}", "sig/**/*.rbs", "exe/*", "README.md", "CHANGELOG.md", "LICENSE",
                   "SECURITY.md", "AGENTS.md", "llms.txt"]
  spec.bindir = "exe"
  spec.executables = Dir["exe/*"].map { |f| File.basename(f) }
  spec.require_paths = ["lib"]
end
