# frozen_string_literal: true

# Compares the live NewsMAN OpenAPI spec with the snapshot in resources/openapi/.
#
#   ruby tools/spec_update.rb            reports the differences, exits 1 when there are any
#   ruby tools/spec_update.rb --write    also replaces the snapshot; run "rake generate" after

require "json"
require "net/http"
require "uri"

SPEC_URL = "https://api.newsman.app/docs/spec/en"
SNAPSHOT = File.expand_path("../resources/openapi/newsman-v2.en.json", __dir__)

def fail!(message)
  warn message
  exit 2
end

# A value as JSON text with its object keys sorted, so two values compare as text.
def stable(value)
  case value
  when Hash then "{#{value.keys.sort.map { |k| "#{k.to_json}:#{stable(value[k])}" }.join(",")}}"
  when Array then "[#{value.map { |v| stable(v) }.join(",")}]"
  else value.to_json
  end
end

# operation id => what matters to the SDK
def operations_of(spec)
  out = {}
  spec["paths"].each_value do |item|
    item.each_value do |op|
      next unless op.is_a?(Hash) && op["operationId"]

      params = {}
      Array(op["parameters"]).each do |param|
        as_json = (param["content"] || {})["application/json"] || {}
        params[param["name"].to_s] = { "required" => param["required"] == true,
                                       "schema" => param["schema"] || as_json["schema"] }
      end
      schema = (((op["requestBody"] || {})["content"] || {})["application/json"] || {})["schema"] || {}
      (schema["properties"] || {}).each do |name, sub|
        params[name] = { "required" => Array(schema["required"]).include?(name),
                         "schema" => sub.except("description") }
      end
      ok = (((op["responses"] || {})["200"] || {})["content"] || {})["application/json"] || {}
      out[op["operationId"].to_s] = {
        "http" => op["x-newsman-accepted-http"], "params" => params, "response" => ok["schema"],
        "errors" => Array(op["x-newsman-errors"]).map { |e| "#{e["code"]} #{e["message"]}" }.sort,
        "rate" => op["x-newsman-rate-limit"], "formats" => op["x-newsman-output-formats"],
        "deprecated" => op["deprecated"] == true
      }
    end
  end
  out
end

live = begin
  uri = URI(SPEC_URL)
  response = Net::HTTP.start(uri.host, uri.port, use_ssl: true, open_timeout: 30, read_timeout: 120) do |http|
    http.get(uri.request_uri, "User-Agent" => "newsman-sdk-ruby spec check")
  end
  fail!("The live spec could not be downloaded (HTTP #{response.code}).") unless response.code == "200"
  response.body.force_encoding(Encoding::UTF_8)
rescue StandardError => e
  fail!("The live spec could not be downloaded (#{e.message}).")
end
snapshot = File.read(SNAPSHOT, encoding: "UTF-8")
live_spec, snapshot_spec = [live, snapshot].map do |text|
  JSON.parse(text)
rescue JSON::ParserError
  fail!("The live spec or the snapshot is not a readable OpenAPI document.")
end
fail!("The live spec or the snapshot is not a readable OpenAPI document.") unless live_spec["paths"].is_a?(Hash)

before = operations_of(snapshot_spec)
after = operations_of(live_spec)
differences = 0
(after.keys - before.keys).sort.each { |id| puts "ADDED    #{id}" }
(before.keys - after.keys).sort.each { |id| puts "REMOVED  #{id}" }
differences += (after.keys - before.keys).length + (before.keys - after.keys).length
(after.keys & before.keys).sort.each do |id|
  was = before[id]
  now = after[id]
  now.each_key.sort.each do |aspect|
    next if stable(now[aspect]) == stable(was[aspect])

    if aspect == "params"
      detail = (now["params"].keys - was["params"].keys).map { |n| " +#{n}" }.join +
               (was["params"].keys - now["params"].keys).map { |n| " -#{n}" }.join
      puts "CHANGED  #{id} params#{detail.empty? ? " (types or required flags)" : detail}"
    else
      puts "CHANGED  #{id} #{aspect}"
    end
    differences += 1
  end
end

text_only = differences.zero? && live != snapshot
puts "Only texts or examples changed (descriptions, code samples)." if text_only
if differences.zero? && !text_only
  puts "The live spec and the snapshot are identical."
  exit 0
end
if ARGV.include?("--write")
  File.write(SNAPSHOT, live)
  puts 'Snapshot replaced. Run "rake generate", then review the diff.'
  exit 0
end
puts "#{differences} difference(s). Run \"ruby tools/spec_update.rb --write\" and \"rake generate\" to take them in."
exit 1
