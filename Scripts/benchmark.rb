#!/usr/bin/env ruby

# Run "ruby Scripts/benchmark.rb [revision]" on macOS to compare the working tree against a commit (default HEAD).
# The revision must provide the public APIs used in benchmark.swift.
# Both builds use the same optimized importing client and private scratch directories. No checkout is needed.

require "open3"
require "tmpdir"

def run(*command)
  output, errors, status = Open3.capture3(*command)
  abort("#{command.first} failed\n#{output}#{errors}") unless status.success?
  output
end

def build(source, scratch, executable)
  build = ["swift", "build", "-c", "release", "--package-path", source, "--scratch-path", scratch]
  run(*build)
  bin = run(*build, "--show-bin-path").strip

  # Swift Build emits a static library. SwiftPM's native build system emits individual object files.
  library = File.join(bin, "libPersistentKeyValueKit.a")
  objects = File.file?(library) ? [library] : Dir.glob(File.join(bin, "PersistentKeyValueKit.build", "*.o"))
  abort("Missing release objects in #{bin}") if objects.empty?

  run("xcrun", "swiftc", "-swift-version", "6", "-O", "-warnings-as-errors",
      "-I", bin, "-I", File.join(bin, "Modules"), File.join(__dir__, "benchmark.swift"), *objects, "-o", executable)
  executable
end

def measure(executable)
  run(executable).lines.to_h do |line|
    name, *samples = line.split("\t")
    [name, samples.map { |sample| Float(sample) }]
  end
end

def median(samples)
  sorted = samples.sort
  (sorted[(sorted.length - 1) / 2] + sorted[sorted.length / 2]) / 2
end

abort("Usage: ruby Scripts/benchmark.rb [revision]") if ARGV.size > 1
Dir.chdir(File.expand_path("..", __dir__))
commit = run("git", "rev-parse", "--verify", "--end-of-options", "#{ARGV.fetch(0, "HEAD")}^{commit}").strip

Dir.mktmpdir("PersistentKeyValueKit") do |temp|
  original = File.join(temp, "original")
  archive = File.join(temp, "original.tar")
  Dir.mkdir(original)
  run("git", "archive", "--output=#{archive}", commit, "--", "Package.swift", "Sources", "Tests")
  run("tar", "-xf", archive, "-C", original)

  puts "Building #{commit[0, 10]} and the working tree with #{run("swift", "--version").lines.first.strip}"
  puts run("uname", "-m").strip + " macOS " + run("sw_vers", "-productVersion").strip
  $stdout.flush
  before = build(original, File.join(temp, "baseline-build"), File.join(temp, "baseline"))
  after = build(Dir.pwd, File.join(temp, "current-build"), File.join(temp, "current"))

  # Reverse the order on the second pass to reduce bias as the machine warms up.
  first, second, third, fourth = [before, after, after, before].map { |executable| measure(executable) }
  abort("Mismatched workloads") unless [second, third, fourth].all? { |result| result.keys == first.keys }

  puts "Median CPU nanoseconds on the calling thread per operation. Higher speedups are better."
  width = first.keys.map(&:length).max
  printf "%-*s %14s %14s %9s\n", width, "Workload", commit[0, 10], "Working tree", "Speedup"
  first.each_key do |name|
    baseline = median(first.fetch(name) + fourth.fetch(name))
    current = median(second.fetch(name) + third.fetch(name))
    printf "%-*s %14.1f %14.1f %8.2fx\n", width, name, baseline, current, baseline / current
  end
end
