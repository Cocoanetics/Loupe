#!/usr/bin/env ruby
# Exercise the workflow's installer and rule guard without network access.
require 'yaml'
require 'open3'
require 'tmpdir'
require 'fileutils'
require 'digest'

workflow_path = ARGV.first || File.expand_path('../workflows/swiftlint.yml', __dir__)
workflow = YAML.load_file(workflow_path)
job = workflow.fetch('jobs').fetch('lint')
abort 'SwiftLint must run on Ubuntu' unless job.fetch('runs-on') == 'ubuntu-latest'
events = workflow['on'] || workflow[true]
paths = events.fetch('pull_request').fetch('paths')
%w[.github/workflows/swiftlint.yml .github/tests/verify-swiftlint.rb .swiftlint.yml .swiftlint-version **/*.swift].each do |path|
  abort "Missing pull request path: #{path}" unless paths.include?(path)
end
abort 'Push trigger changed' unless events.fetch('push').fetch('branches') == ['main']
steps = job.fetch('steps')
abort 'Checkout version changed' unless steps.first.fetch('uses') == 'actions/checkout@v6'
abort 'Strict lint command changed' unless steps.any? { |step| step['run'] == 'swiftlint lint --strict' }
install_step = steps.find { |step| step['name'] == 'Install SwiftLint' }
installer = install_step.fetch('run')
checksum = install_step.fetch('env', {})['SWIFTLINT_SHA256']
abort 'Missing archive checksum pin' unless checksum && checksum.match?(/\A[0-9a-f]{64}\z/)
guard = steps.find { |step| step['name'] == 'Report Linux rule support' }.fetch('run')
version = File.read(File.expand_path('../../.swiftlint-version', __dir__)).strip
abort 'Invalid SwiftLint version pin' unless version.match?(/\A\d+\.\d+\.\d+\z/)

Dir.mktmpdir('verify-swiftlint-') do |dir|
  # Stand in for a release archive; only swiftlint-static should be installed.
  File.write(File.join(dir, 'swiftlint-static'), "#!/bin/sh\nprintf '%s\\n' '#{version}'\n")
  File.write(File.join(dir, 'swiftlint'), 'not the static binary')
  _, stderr, status = Open3.capture3('zip', '-q', 'release.zip', 'swiftlint-static', 'swiftlint', chdir: dir)
  abort stderr unless status.success?
  runner_temp = File.join(dir, 'runner')
  FileUtils.mkdir_p(runner_temp)
  env = {
    'RUNNER_TEMP' => runner_temp,
    'GITHUB_PATH' => File.join(dir, 'path'),
    'GITHUB_ENV' => File.join(dir, 'env'),
    'FIXTURE_ARCHIVE' => File.join(dir, 'release.zip'),
    'SWIFTLINT_SHA256' => Digest::SHA256.file(File.join(dir, 'release.zip')).hexdigest,
    'UNZIP_MARKER' => File.join(dir, 'unzip-called'),
    'EXPECTED_URL' => "https://github.com/realm/SwiftLint/releases/download/#{version}/swiftlint_linux_amd64.zip"
  }
  curl_stub = <<~BASH
    curl() {
      [[ "$#" == 4 && "$1" == -fsSL && "$2" == -o && "$4" == "$EXPECTED_URL" ]] || return 99
      cp "$FIXTURE_ARCHIVE" "$3"
    }
    unzip() {
      touch "$UNZIP_MARKER"
      command unzip "$@"
    }
  BASH
  stdout, stderr, status = Open3.capture3(env, '/bin/bash', '-e', '-o', 'pipefail', '-c', curl_stub + installer)
  abort "Installer failed:\n#{stdout}#{stderr}" unless status.success?
  binary_dir = File.join(runner_temp, 'swiftlint')
  abort 'SwiftLint not added to PATH' unless File.read(env.fetch('GITHUB_PATH')).strip == binary_dir
  binary = File.join(binary_dir, 'swiftlint')
  abort 'SwiftLint not executable' unless File.executable?(binary)
  stdout, stderr, status = Open3.capture3(binary, '--version')
  abort "Wrong binary installed: #{stdout}#{stderr}" unless status.success? && stdout.strip == version
  abort 'Static binary was not renamed' if File.exist?(File.join(binary_dir, 'swiftlint-static'))
  tools_version = File.read('Package.swift')[/^\/\/ swift-tools-version: (.+)$/, 1]
  abort 'Invalid package tools version' unless tools_version && tools_version.match?(/\A\d+\.\d+(?:\.\d+)?\z/)
  abort 'Missing Swift version override' unless File.read(env.fetch('GITHUB_ENV')).strip == "SWIFTLINT_SWIFT_VERSION=#{tools_version}"
  puts 'PASS: pinned Linux static binary installed and exported'

  # A valid replacement archive reports the same version but has different bytes.
  File.open(File.join(dir, 'swiftlint-static'), 'a') { |file| file.puts '# replaced release asset' }
  _, stderr, status = Open3.capture3('zip', '-q', 'tampered.zip', 'swiftlint-static', 'swiftlint', chdir: dir)
  abort stderr unless status.success?
  tampered_temp = File.join(dir, 'tampered-runner')
  FileUtils.mkdir_p(tampered_temp)
  tampered_env = env.merge(
    'RUNNER_TEMP' => tampered_temp,
    'FIXTURE_ARCHIVE' => File.join(dir, 'tampered.zip'),
    'GITHUB_PATH' => File.join(dir, 'tampered-path'),
    'GITHUB_ENV' => File.join(dir, 'tampered-env'),
    'UNZIP_MARKER' => File.join(dir, 'tampered-unzip-called')
  )
  stdout, stderr, status = Open3.capture3(tampered_env, '/bin/bash', '-e', '-o', 'pipefail', '-c', curl_stub + installer)
  abort "Tampered archive was not rejected by checksum:\n#{stdout}#{stderr}" if status.success? || !stdout.include?('FAILED')
  abort 'Tampered archive was extracted before verification' if File.exist?(tampered_env.fetch('UNZIP_MARKER'))
  abort 'Tampered binary was installed' if File.exist?(File.join(tampered_temp, 'swiftlint', 'swiftlint'))
  abort 'Tampered installation exported its environment' if %w[GITHUB_PATH GITHUB_ENV].any? { |key| File.exist?(tampered_env.fetch(key)) }
  puts 'PASS: tampered archive rejected before extraction or installation'

  rule_stub = <<~BASH
    swiftlint() {
      [[ "$*" == 'rules --enabled' ]] || return 99
      printf '%s\\n' "$RULE_TABLE"
    }
  BASH
  cases = [
    ['portable rule', '| colon | no | yes | yes | style | no | no |', 0, nil],
    ['known exception', '| statement_position | no | yes | yes | style | no | yes |', 0, '::warning::statement_position'],
    ['new unsupported rule', '| other_rule | yes | no | yes | lint | no | yes |', 1, '::error::'],
    ['disabled rule', '| other_rule | yes | no | no | lint | no | yes |', 0, nil]
  ]
  cases.each do |name, table, expected_status, message|
    stdout, stderr, status = Open3.capture3(env.merge('RULE_TABLE' => table), '/bin/bash', '-e', '-o', 'pipefail', '-c', rule_stub + guard)
    abort "#{name}: #{stdout}#{stderr}" unless status.exitstatus == expected_status && (!message || stdout.include?(message))
    puts "PASS: #{name}"
  end
end
