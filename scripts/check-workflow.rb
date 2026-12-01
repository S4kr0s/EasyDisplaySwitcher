#!/usr/bin/env ruby
# Checks the release workflow's safety properties: tag-only trigger, the protected environment, full history,
# preflight before any build or publish step, one release at a time, and appcast.xml published as an asset.
# Usage: scripts/check-workflow.rb [.github/workflows/release.yml]
require "yaml"
require "shellwords"

path = ARGV[0] || File.join(__dir__, "..", ".github", "workflows", "release.yml")
workflow = YAML.safe_load(File.read(path), aliases: false)
problems = []
# YAML 1.1 reads the key `on` as true.
trigger = workflow["on"] || workflow[true]
problems << "trigger must be push with tags [\"v*\"] only" unless trigger == { "push" => { "tags" => ["v*"] } }

jobs = workflow["jobs"] || {}
problems << "expected exactly one job" unless jobs.size == 1
job = jobs.values.first || {}
problems << "job must use environment: release" unless job["environment"] == "release"
problems << "job must have permissions contents: write only" unless job["permissions"] == { "contents" => "write" }

steps = job["steps"] || []
checkout = steps.find { |s| s["uses"].to_s.start_with?("actions/checkout") }
problems << "checkout must use fetch-depth: 0" unless checkout && checkout.dig("with", "fetch-depth") == 0
problems << "checkout must set persist-credentials: false (no write token in .git/config)" \
  unless checkout && checkout.dig("with", "persist-credentials") == false

index = ->(pattern) { steps.index { |s| s["run"].to_s.match?(pattern) } }
preflight = index.(/release-preflight\.sh/)
tag = index.(/check-release-tag\.sh/)
build = index.(/build\.sh --release/)
deps = index.(/\Aswift build/)
publish = index.(/gh release create/)
problems << "missing the tag check" unless tag
problems << "missing the preflight step" unless preflight
problems << "missing the release build" unless build
problems << "missing gh release create" unless publish
if preflight && build && publish
  problems << "preflight must run before the build" unless preflight < build
  problems << "preflight must run before publishing" unless preflight < publish
  problems << "the build must run before publishing" unless build < publish
end
problems << "missing the dependency build (swift build) without secrets" unless deps
if deps
  problems << "the dependency build must have no env (no secrets)" if steps[deps]["env"]
  problems << "the dependency build must run after preflight" if preflight && deps < preflight
  problems << "the dependency build must run before the release build" if build && deps > build
  # The release step packages this output: same configuration, and build.sh told not to compile.
  release_build = File.read(File.join(__dir__, "..", "build.sh"))[/^  swift build .*$/].to_s.strip
  unless steps[deps]["run"].to_s.strip == release_build
    problems << "the dependency build must run build.sh's own command (#{release_build})"
  end
end
problems << "the release build must set PREBUILT: \"1\" so it compiles nothing with secrets in scope" \
  unless build && (steps[build]["env"] || {})["PREBUILT"] == "1"
# Without --verify-tag, a tag deleted during the build would be recreated at main's newer commit.
# The words of the gh release create command itself: comments dropped and continuation lines joined, so
# "# dist/appcast.xml" or an echo elsewhere in the step doesn't count.
publish_args = if publish
  script = steps[publish]["run"].to_s.lines.map { |line| line.sub(/(^|\s)#.*$/, "") }.join.gsub(/\\\n/, " ")
  command = script.lines.find { |line| line.include?("gh release create") }.to_s
  begin
    Shellwords.split(command.sub(/\A.*?gh release create/, ""))
  rescue ArgumentError
    []
  end
else
  []
end
problems << "gh release create must pass --verify-tag" unless publish_args.include?("--verify-tag")
problems << "the release must include dist/appcast.xml" unless publish_args.include?("dist/appcast.xml")
problems << "the release must never pass --no-notarize" if steps.any? { |s| s["run"].to_s.include?("--no-notarize") }

secrets = File.read(path).scan(/secrets\.([A-Z_]+)/).flatten.uniq
problems << "workflow-level env must not hold secrets" if (workflow["env"] || {}).values.any? { |v| v.to_s.include?("secrets.") }
problems << "job-level env must not hold secrets (give each step its own)" if (job["env"] || {}).values.any? { |v| v.to_s.include?("secrets.") }
problems << "checkout must be pinned to a commit SHA" unless checkout && checkout["uses"].to_s.match?(/@[0-9a-f]{40}\b/)
problems << "the tagged commit must be checked to be on main" unless steps.any? { |s| s["run"].to_s.include?("merge-base --is-ancestor") }
# A guard or release step that can be skipped (`if:`) or fail without stopping the job guards nothing; only
# cleanup steps (no part of the release) may be conditional.
ancestor = steps.index { |s| s["run"].to_s.include?("merge-base --is-ancestor") }
[[tag, "the tag check"], [ancestor, "the main check"]].each do |guard, name|
  [[deps, "the dependency build"], [build, "the release build"], [publish, "publishing"]].each do |step, what|
    problems << "#{name} must run before #{what}" if guard && step && guard > step
  end
end
guarded = [steps.index(checkout), tag, preflight, ancestor, deps, build, publish].compact
guarded.each do |i|
  problems << "step #{i + 1} must not be conditional (if:)" if steps[i].key?("if")
  problems << "step #{i + 1} must stop the release when it fails (no continue-on-error)" if steps[i].key?("continue-on-error")
  # A command whose failure is swallowed (`|| true`, `|| :`, `|| exit 0`, `set +e`) doesn't stop it either.
  if steps[i]["run"].to_s.match?(/\|\|\s*(true|:|exit 0)\b|\|\|\s*:\s*$|set \+e/)
    problems << "step #{i + 1} must not swallow a failure (|| true, || :, || exit 0, set +e)"
  end
end
problems << "the release job must not be conditional or continue on error" if job.key?("if") || job.key?("continue-on-error")
# Every step that sees a signing key, not only the first one.
%w[SPARKLE_PRIVATE_KEY APPLE_API_KEY_P8].each do |key|
  steps.each_with_index do |s, i|
    next unless (s["env"] || {}).values.any? { |v| v.to_s.include?(key) }
    next if i == build || s["run"].to_s.include?("release-preflight")
    problems << "only the release build step may see #{key} (step #{i + 1} does)"
  end
end
# Each release extends the previous feed: two at once would each drop the other's entry.
problems << "releases must run one at a time (concurrency: group, cancel-in-progress: false)" \
  unless workflow["concurrency"].is_a?(Hash) && workflow["concurrency"]["group"] && workflow["concurrency"]["cancel-in-progress"] == false

if problems.empty?
  puts "#{File.basename(path)} OK (#{secrets.size} secrets, all in the release job)"
else
  problems.each { |p| warn "#{path}: #{p}" }
  exit 1
end
