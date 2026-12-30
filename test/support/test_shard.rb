require "etc"
require "json"
require "pathname"

# Which test files one box of a sharded run takes (bin/test with FACTORY_SHARD and FACTORY_SHARDS): all files, balanced across the
# shards by the seconds in test/shard-times.json, this shard's share of them. Plain Ruby, no gems. It only decides who runs which file.
#
# Deterministic: the same files and times give the same split. Longest first, each to the shard with the least seconds so far (the lowest
# number on a tie), so every file is in exactly one shard. A file with no time counts as the median of the others (1 s when none has one).
# A test file that loads another (`require_relative "machine_environments_test"`) goes with it, in one group: Minitest runs every class
# that is loaded, so the loaded file's tests would run twice if it were in another shard.
module TestShard
  TIMES = "test/shard-times.json".freeze
  LOADS = /^\s*require_relative\s+["']([^"']+_test)(?:\.rb)?["']/

  # Every test file under root, relative to it, sorted.
  def self.files(root)
    Dir.glob("test/**/*_test.rb", base: root).sort
  end

  # { file => seconds } from the timing file; empty when there is none or it cannot be read.
  def self.times(path)
    data = JSON.parse(File.read(path))
    (data["files"] || {}).select { |file, seconds| file.is_a?(String) && seconds.is_a?(Numeric) && seconds >= 0 }
  rescue SystemCallError, JSON::ParserError, NoMethodError
    {}
  end

  def self.median(values)
    return 1.0 if values.empty?

    sorted = values.sort
    middle = sorted.size / 2
    sorted.size.odd? ? sorted[middle].to_f : (sorted[middle - 1] + sorted[middle]) / 2.0
  end

  # Files that must share a shard: a file, every test file it loads and every file that loads it, however far. [ [ files ], ... ], sorted.
  def self.groups(files, root)
    parent = files.to_h { |file| [ file, file ] }
    find = ->(file) { parent[file] == file ? file : (parent[file] = find.(parent[file])) }
    files.each do |file|
      File.foreach(File.join(root, file)) do |line|
        next unless (match = line.match(LOADS))

        loaded = Pathname.new(File.join(File.dirname(file), "#{match[1]}.rb")).cleanpath.to_s
        next unless parent.key?(loaded)

        a = find.(file)
        b = find.(loaded)
        parent[[ a, b ].max] = [ a, b ].min
      end
    end
    files.group_by { |file| find.(file) }.values.map(&:sort)
  end

  # [ [ files of shard 1 ], [ files of shard 2 ], ... ]: every file in exactly one, each group whole in one.
  def self.split(files, times, count, groups: files.map { |file| [ file ] })
    unknown = median(files.filter_map { |file| times[file] })
    weight = files.to_h { |file| [ file, (times[file] || unknown).to_f ] }
    shards = Array.new(count) { { files: [], seconds: 0.0 } }
    groups.map { |group| [ group, group.sum { |file| weight[file] } ] }
          .sort_by { |group, seconds| [ -seconds, group.first ] }.each do |group, seconds|
      lightest = shards.each_with_index.min_by { |shard, index| [ shard[:seconds], index ] }.first
      lightest[:files].concat(group)
      lightest[:seconds] += seconds
    end
    shards.map { |shard| shard[:files].sort }
  end

  # Shard `number` (1..count) of the suite under root.
  def self.files_for(number, count, root)
    raise ArgumentError, "FACTORY_SHARD must be a number from 1 to FACTORY_SHARDS (#{count}), not #{number}" unless (1..count).cover?(number)

    all = files(root)
    split(all, times(File.join(root, TIMES)), count, groups: groups(all, root))[number - 1]
  end

  # The cpus of this box: the cgroup's quota where there is one, else the processors.
  def self.cpus(cgroup: "/sys/fs/cgroup/cpu.max", processors: Etc.nprocessors)
    quota, period = File.read(cgroup).split
    quota == "max" ? processors : [ [ (quota.to_f / period.to_f).ceil, 1 ].max, processors ].min
  rescue SystemCallError, ArgumentError, TypeError, ZeroDivisionError
    processors
  end

  # The timing file's text from one run's test-report.json texts (every shard's): the seconds of each test file, from the report's
  # `files` (the file's own process) where it has them, else the sum of the file's tests.
  def self.times_from_reports(*reports)
    data = reports.map { |report| JSON.parse(report) }
    seconds = Hash.new(0.0)
    data.each do |report|
      if report["files"].is_a?(Hash)
        report["files"].each { |file, took| seconds[file] += took.to_f }
      else
        Array(report["tests"]).each { |test| seconds[test["file"]] += test["seconds"].to_f if test.is_a?(Hash) && test["file"] }
      end
    end
    JSON.pretty_generate(
      "about" => "Seconds each test file took, from one run's test-report.json files: bin/test --write-times REPORT... " \
                 "(every shard's). Only balances the shards of bin/test.",
      "from" => { "commit" => data.first&.dig("commit"), "reports" => data.size }.compact,
      "files" => seconds.sort.to_h { |file, total| [ file, total.round(1) ] }
    ) + "\n"
  end
end
