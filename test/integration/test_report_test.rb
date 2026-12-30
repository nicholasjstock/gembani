require_relative "../test_helper"
require_relative "../support/test_shard"

# bin/test's shards (which files one box runs), its test report, and --write-times.
class TestReportTest < ClientTest
  SUITE = {
    "a_test.rb" => <<~RUBY,
      require_relative "test_helper"
      class ASuite < Minitest::Test
        def test_passes = assert_equal(2, 1 + 1)
        def test_fails = assert_equal("wanted", "got")
        def test_errors = raise(ArgumentError, "broke here")
        def test_skips = skip("no network in a box")
      end
    RUBY
    "b_test.rb" => %(require_relative "test_helper"\nclass BSuite < Minitest::Test\n  def test_ok = assert(true)\nend\n),
    "c_test.rb" => %(require_relative "test_helper"\nrequire_relative "b_test"\nclass CSuite < BSuite\n  def test_more = assert(true)\nend\n),
    "dies_test.rb" => %(require_relative "test_helper"\nclass DiesTest < Minitest::Test\n  def test_x = exit!(3)\nend\n)
  }.freeze

  # A copy of bin/test and its support files with a suite of its own under test/, so nothing here runs the real suite.
  def project(only: SUITE.keys, times: nil)
    dir = File.join(@sandbox, "project")
    FileUtils.mkdir_p([ File.join(dir, "bin"), File.join(dir, "test/support") ])
    FileUtils.cp(File.join(ROOT, "bin/test"), File.join(dir, "bin/test"))
    %w[test_shard test_report].each { |name| FileUtils.cp(File.join(ROOT, "test/support/#{name}.rb"), File.join(dir, "test/support")) }
    File.write(File.join(dir, "test/test_helper.rb"), %(require "minitest/autorun"\nrequire_relative "support/test_report"\n))
    only.each { |file| File.write(File.join(dir, "test", file), SUITE.fetch(file)) }
    File.write(File.join(dir, "test/shard-times.json"), JSON.generate("files" => times)) if times
    dir
  end

  def bin_test(dir, *args, env: {})
    clean = { "FACTORY_OUT" => nil, "FACTORY_SHARD" => nil, "FACTORY_SHARDS" => nil, "GEMBANI_TEST_WORKERS" => "2" }
    Open3.capture2e(clean.merge(env), RbConfig.ruby, File.join(dir, "bin/test"), *args, chdir: dir)
  end

  test "every file is in exactly one shard, the same each time, and a file that loads another goes with it" do
    files = TestShard.files(ROOT)
    assert_includes files, "test/integration/test_report_test.rb"
    groups = TestShard.groups(files, ROOT)
    together = groups.find { |group| group.include?("test/integration/microvm_environment_test.rb") }
    assert_equal %w[test/integration/digitalocean_environment_test.rb test/integration/machine_environments_test.rb
                    test/integration/microvm_environment_test.rb], together
    times = TestShard.times(File.join(ROOT, TestShard::TIMES))
    refute_empty times
    (1..6).each do |count|
      shards = TestShard.split(files, times, count, groups: groups)
      assert_equal files.sort, shards.flatten.sort, "#{count} shards"
      assert_equal shards, TestShard.split(files.shuffle, times, count, groups: groups.shuffle), "#{count} shards, again"
      assert_equal 1, shards.count { |shard| shard.include?(together.first) }
      assert shards.any? { |shard| (together - shard).empty? }, "the loaded files are apart with #{count} shards"
    end
  end

  test "longest first to the lightest shard, and a file without a time counts as the median" do
    files = %w[a b c d e]
    shards = TestShard.split(files, { "a" => 10, "b" => 6, "c" => 5, "d" => 5 }, 2)
    assert_equal [ %w[a c], %w[b d e] ], shards # e counts 5.5 (the median): a 10, b 6, e 5.5 and c 5 to the lighter, d
    assert_equal [ %w[a b], [] ], TestShard.split(%w[a b], {}, 2, groups: [ %w[a b] ]).sort_by { |shard| shard.empty? ? 1 : 0 }
  end

  test "cpus come from the cgroup's quota, else the processors" do
    cgroup = File.join(@sandbox, "cpu.max")
    File.write(cgroup, "200000 100000\n")
    assert_equal 2, TestShard.cpus(cgroup: cgroup, processors: 8)
    File.write(cgroup, "150000 100000\n")
    assert_equal 2, TestShard.cpus(cgroup: cgroup, processors: 8)
    File.write(cgroup, "max 100000\n")
    assert_equal 8, TestShard.cpus(cgroup: cgroup, processors: 8)
    assert_equal 4, TestShard.cpus(cgroup: File.join(@sandbox, "none"), processors: 4)
  end

  test "a small suite's report has a pass, a failure, an error and a skip, whole, and a file that dies is an error" do
    dir = project
    out_dir = File.join(@sandbox, "out")
    out, status = bin_test(dir, "--seed", "7", env: { "FACTORY_OUT" => out_dir })
    refute status.success?, out
    json = JSON.parse(File.read(File.join(out_dir, "test-report", "test-report.json")))
    assert_equal %w[at command commit files seed tests totals workers], json.keys.sort
    assert_equal "7", json["seed"]
    assert_equal 2, json["workers"]
    assert_equal({ "runs" => 9, "assertions" => 6, "failures" => 1, "errors" => 2, "skips" => 1 }, json["totals"].except("seconds"))
    assert_kind_of Numeric, json["totals"]["seconds"]
    by = json["tests"].to_h { |test| [ "#{test['class']}##{test['name']}", test ] }
    assert_equal %w[pass fail error skip], %w[test_passes test_fails test_errors test_skips].map { |n| by["ASuite##{n}"]["result"] }
    fail_test = by["ASuite#test_fails"]
    assert_equal "test/a_test.rb", fail_test["file"]
    assert_equal 4, fail_test["line"]
    assert_match(/wanted/, fail_test["message"])
    assert fail_test["backtrace"].any? { |frame| frame.start_with?("test/a_test.rb:4") }, fail_test["backtrace"].inspect
    assert_match(/ArgumentError: broke here/, by["ASuite#test_errors"]["message"])
    assert_equal "no network in a box", by["ASuite#test_skips"]["message"]
    assert_equal 2, json["tests"].count { |test| test["class"] == "BSuite" } # c_test.rb loads b_test.rb, so runs its tests too
    died = json["tests"].find { |test| test["file"] == "test/dies_test.rb" }
    assert_equal "error", died["result"]
    assert_match(/exit status 3/, died["message"])
    md = File.read(File.join(out_dir, "test-report", "test-report.md"))
    assert_includes md, "9 runs, 6 assertions, 1 failures, 2 errors, 1 skips"
    assert_includes md, "### ASuite#test_fails (fail)"
    assert_includes md, "bin/test test/a_test.rb"
    assert_includes md, "broke here"
    assert_includes md, "## Slowest tests"
    assert_includes md, "## Slowest files"
  end

  test "without FACTORY_OUT the report goes to tmp/test-report, and a clean suite exits 0" do
    dir = project(only: %w[b_test.rb])
    out, status = bin_test(dir)
    assert status.success?, out
    assert_equal 1, JSON.parse(File.read(File.join(dir, "tmp/test-report/test-report.json")))["totals"]["runs"]
    assert_includes File.read(File.join(dir, "tmp/test-report/test-report.md")), "None."
  end

  test "FACTORY_SHARD runs only its share; --list names it; a shard with no file reports no tests and exits 0" do
    dir = project(only: %w[a_test.rb b_test.rb c_test.rb], times: { "test/a_test.rb" => 9, "test/b_test.rb" => 1, "test/c_test.rb" => 1 })
    shards = [ 1, 2, 3 ].map do |number|
      out, status = bin_test(dir, "--list", env: { "FACTORY_SHARD" => number.to_s, "FACTORY_SHARDS" => "3" })
      assert status.success?, out
      out.split
    end
    assert_equal %w[test/a_test.rb test/b_test.rb test/c_test.rb], shards.flatten.sort
    assert_equal [ %w[test/b_test.rb test/c_test.rb], %w[test/a_test.rb], [] ], shards.sort_by { |shard| -shard.size }
    empty = shards.index([]) + 1
    out_dir = File.join(@sandbox, "out")
    out, status = bin_test(dir, env: { "FACTORY_SHARD" => empty.to_s, "FACTORY_SHARDS" => "3", "FACTORY_OUT" => out_dir })
    assert status.success?, out
    json = JSON.parse(File.read(File.join(out_dir, "test-report", "test-report.json")))
    assert_equal [], json["tests"]
    assert_equal 0, json["totals"]["runs"]
    assert File.file?(File.join(out_dir, "test-report", "test-report.md"))
    shard_of_b = shards.index { |shard| shard.include?("test/b_test.rb") } + 1
    out, status = bin_test(dir, env: { "FACTORY_SHARD" => shard_of_b.to_s, "FACTORY_SHARDS" => "3", "FACTORY_OUT" => out_dir })
    assert status.success?, out
    assert_equal 4, JSON.parse(File.read(File.join(out_dir, "test-report", "test-report.json")))["totals"]["runs"] # b_test.rb: 1; c_test.rb: 1 of b's and 2 of its own
    out, status = bin_test(dir, "test/b_test.rb", env: { "FACTORY_SHARD" => "1", "FACTORY_SHARDS" => "3" })
    assert status.success?, out
    assert_includes out, "1 files" # files named: what it does without shards
  end

  test "--write-times rewrites test/shard-times.json from every shard's report" do
    dir = project(only: %w[a_test.rb b_test.rb c_test.rb])
    reports = [ [ 1, "test/b_test.rb", 4.0 ], [ 2, "test/a_test.rb", 7.25 ] ].map do |number, file, seconds|
      path = File.join(@sandbox, "report#{number}.json")
      File.write(path, JSON.generate("commit" => "abc", "files" => { file => seconds }, "tests" => []))
      path
    end
    out, status = bin_test(dir, "--write-times", *reports)
    assert status.success?, out
    written = JSON.parse(File.read(File.join(dir, "test/shard-times.json")))
    assert_equal({ "test/a_test.rb" => 7.3, "test/b_test.rb" => 4.0 }, written["files"].transform_values { |s| s.round(1) })
    assert_equal "abc", written["from"]["commit"]
    # a report without `files` gives the sum of its tests' seconds
    tests = [ { "file" => "test/c_test.rb", "seconds" => 1.5 }, { "file" => "test/c_test.rb", "seconds" => 2 } ]
    assert_equal({ "test/c_test.rb" => 3.5 }, JSON.parse(TestShard.times_from_reports(JSON.generate("tests" => tests)))["files"])
  end
end
