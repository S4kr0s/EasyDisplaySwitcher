#!/usr/bin/env ruby
# Checks release workflow safety invariants. Usage: scripts/check-workflow.rb [.github/workflows/release.yml]
require "yaml"
require "shellwords"

path = ARGV[0] || File.join(__dir__, "..", ".github", "workflows", "release.yml")
raw = File.read(path)
workflow = YAML.safe_load(raw, aliases: false)
problems = []
trigger = workflow["on"] || workflow[true]
problems << 'trigger must be push with tags ["v*"] only' unless trigger == { "push" => { "tags" => ["v*"] } }

jobs = workflow["jobs"] || {}
problems << "expected exactly one job" unless jobs.size == 1
job = jobs.values.first || {}
problems << "job must use environment: release" unless job["environment"] == "release"
problems << "job must have permissions contents: write only" unless job["permissions"] == { "contents" => "write" }

steps = job["steps"] || []
checkout = steps.find { |s| s["uses"].to_s.start_with?("actions/checkout") }
problems << "checkout must use fetch-depth: 0" unless checkout&.dig("with", "fetch-depth") == 0
problems << "checkout must set persist-credentials: false" unless checkout&.dig("with", "persist-credentials") == false
problems << "checkout must be pinned to a commit SHA" unless checkout && checkout["uses"].to_s.match?(/@[0-9a-f]{40}\b/)

idx = ->(pat) { steps.index { |s| s["run"].to_s.match?(pat) } }
preflight, tag, build, deps, publish, ancestor = idx.(/release-preflight\.sh/), idx.(/check-release-tag\.sh/), idx.(/build\.sh --release/), idx.(/\Aswift build/), idx.(/gh release create/), idx.(/merge-base --is-ancestor/)
{ "the tag check" => tag, "the preflight step" => preflight, "the release build" => build, "gh release create" => publish, "the dependency build" => deps, "the main check" => ancestor }
  .each { |name, i| problems << "missing #{name}" unless i }

[[tag, "the tag check"], [ancestor, "the main check"], [preflight, "preflight"]].each do |g, gn|
  [[deps, "the dependency build"], [build, "the release build"], [publish, "publishing"]].each do |s, sn|
    problems << "#{gn} must run before #{sn}" if g && s && g > s
  end
end
problems << "the dependency build must run before the release build" if deps && build && deps > build
problems << "the build must run before publishing" if build && publish && build > publish

if deps
  problems << "the dependency build must have no env (no secrets)" if steps[deps]["env"]
  release_build = File.read(File.join(__dir__, "..", "build.sh"))[/^  swift build .*$/].to_s.strip
  problems << "the dependency build must run build.sh's own command (#{release_build})" unless steps[deps]["run"].to_s.strip == release_build
end
problems << 'the release build must set PREBUILT: "1"' unless build && (steps[build]["env"] || {})["PREBUILT"] == "1"

publish_args = if publish
  cmd = steps[publish]["run"].to_s.lines.map { |l| l.sub(/(^|\s)#.*$/, "") }.join.gsub(/\\\n/, " ").lines.find { |l| l.include?("gh release create") }.to_s
  (Shellwords.split(cmd.sub(/\A.*?gh release create/, "")) rescue [])
else [] end
problems << "gh release create must pass --verify-tag" unless publish_args.include?("--verify-tag")
problems << "the release must include dist/appcast.xml" unless publish_args.include?("dist/appcast.xml")
problems << "the release must never pass --no-notarize" if steps.any? { |s| s["run"].to_s.include?("--no-notarize") }

secrets = raw.scan(/secrets\.([A-Z_]+)/).flatten.uniq
problems << "workflow-level env must not hold secrets" if (workflow["env"] || {}).values.any? { |v| v.to_s.include?("secrets.") }
problems << "job-level env must not hold secrets" if (job["env"] || {}).values.any? { |v| v.to_s.include?("secrets.") }
problems << "the release job must not be conditional or continue on error" if job.key?("if") || job.key?("continue-on-error")

[steps.index(checkout), tag, preflight, ancestor, deps, build, publish].compact.each do |i|
  problems << "step #{i + 1} must not be conditional (if:)" if steps[i].key?("if")
  problems << "step #{i + 1} must not set continue-on-error" if steps[i].key?("continue-on-error")
  problems << "step #{i + 1} must not swallow a failure" if steps[i]["run"].to_s.match?(/\|\|\s*(true|:|exit 0)\b|\|\|\s*:\s*$|set \+e/)
end

%w[SPARKLE_PRIVATE_KEY APPLE_API_KEY_P8].each do |key|
  steps.each_with_index do |s, i|
    next unless (s["env"] || {}).values.any? { |v| v.to_s.include?(key) }
    problems << "only the release build step may see #{key} (step #{i + 1} does)" unless i == build || s["run"].to_s.include?("release-preflight")
  end
end

problems << "releases must run one at a time" unless workflow["concurrency"].is_a?(Hash) && workflow["concurrency"]["group"] && workflow["concurrency"]["cancel-in-progress"] == false

if problems.empty? then puts "#{File.basename(path)} OK (#{secrets.size} secrets, all in the release job)"
else problems.each { |p| warn "#{path}: #{p}" }; exit 1 end
