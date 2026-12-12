# frozen_string_literal: true

require "rake/testtask"

Rake::TestTask.new(:test) do |t|
  t.libs << "test"
  t.test_files = FileList["test/**/*_test.rb"].exclude("test/live/**/*")
  t.warning = true
end

desc "Write the generated files from the OpenAPI spec snapshot"
task :generate do
  ruby "tools/generate.rb"
end

namespace :generate do
  desc "Fail when a generated file is out of date"
  task :check do
    ruby "tools/generate.rb", "--check"
  end
end

desc "Write the reference pages (docs/reference) from the operation texts"
task :docs do
  ruby "tools/genref.rb"
end

namespace :docs do
  desc "Fail when a reference page is out of date"
  task :check do
    ruby "tools/genref.rb", "--check"
  end
end

task default: :test
