require "fileutils"
require "json"
require "time"

# The test report of a run of bin/test: test-report.json and test-report.md. Each test file is its own ruby process, so each one's
# Reporter (loaded by test_helper.rb) writes its tests to the file GEMBANI_TEST_REPORT_FILE names, which bin/test sets; bin/test gathers
# them (TestReport.document) and writes the two files (TestReport.write). Run on its own a file writes nothing. Changes no test's result.
module TestReport
  SLOWEST_TESTS = 20
  SLOWEST_FILES = 10

  # Where the report goes: $FACTORY_OUT/test-report/ when FACTORY_OUT is set, else tmp/test-report/ under root.
  def self.directory(root, env = ENV)
    out = env["FACTORY_OUT"].to_s
    out.empty? ? File.join(root, "tmp", "test-report") : File.join(out, "test-report")
  end

  # One test file's tests (what its Reporter wrote) and a file that wrote none (it died) as the error it is.
  def self.died(file, status, output)
    how = status.respond_to?(:success?) && status.exitstatus ? "exit status #{status.exitstatus}" : status.to_s
    { "class" => file, "name" => "(file)", "file" => file, "line" => 0, "seconds" => 0, "assertions" => 0, "result" => "error",
      "message" => "#{file} ended (#{how}) without a result of its tests.\n#{output.to_s.lines.last(40).join}", "backtrace" => [] }
  end

  # run: { commit:, at:, command:, seed:, workers:, seconds:, files: { file => seconds }, tests: [ test hashes ] }
  def self.document(run)
    tests = run[:tests]
    count = ->(kind) { tests.count { |test| test["result"] == kind } }
    { "commit" => run[:commit], "at" => run[:at], "command" => run[:command], "seed" => run[:seed], "workers" => run[:workers],
      "totals" => { "runs" => tests.size, "assertions" => tests.sum { |test| test["assertions"].to_i }, "failures" => count.("fail"),
                    "errors" => count.("error"), "skips" => count.("skip"), "seconds" => run[:seconds].round(2) },
      "files" => run[:files].sort.to_h { |file, seconds| [ file, seconds.round(2) ] },
      "tests" => tests }
  end

  def self.write(directory, data)
    FileUtils.mkdir_p(directory)
    File.write(File.join(directory, "test-report.json"), JSON.pretty_generate(data) + "\n")
    File.write(File.join(directory, "test-report.md"), markdown(data))
  end

  def self.markdown(data)
    t = data["totals"]
    tests = data["tests"]
    lines = [ "# Test report", "",
              "#{t['runs']} runs, #{t['assertions']} assertions, #{t['failures']} failures, #{t['errors']} errors, #{t['skips']} skips, " \
              "#{t['seconds']} s (commit #{data['commit'] || 'none'}, seed #{data['seed'] || 'random'}, #{data['workers']} workers)", "",
              "## Failures and errors", "" ]
    bad = tests.select { |test| %w[fail error].include?(test["result"]) }
    lines << "None." << "" if bad.empty?
    bad.each do |test|
      lines << "### #{test['class']}##{test['name']} (#{test['result']})" << ""
      lines << "Run alone: `bin/test #{test['file']}`" << ""
      lines << "```" << test["message"].to_s << "" << Array(test["backtrace"]).join("\n") << "```" << ""
    end
    lines << "## Slowest tests" << ""
    tests.sort_by { |test| -test["seconds"] }.first(SLOWEST_TESTS).each do |test|
      lines << "- #{test['seconds']} s #{test['class']}##{test['name']} (#{test['file']}:#{test['line']})"
    end
    lines << "" << "## Slowest files" << ""
    (data["files"] || {}).sort_by { |_, seconds| -seconds }.first(SLOWEST_FILES).each do |file, seconds|
      lines << "- #{seconds} s #{file} (#{tests.count { |test| test['file'] == file }} tests)"
    end
    lines.join("\n") + "\n"
  end

  # Collects this process's tests as Minitest reports them and writes them where bin/test said, at the end.
  if defined?(Minitest::AbstractReporter)
    FILE = ENV["GEMBANI_TEST_REPORT_FILE"].to_s # read now: test_helper.rb removes GEMBANI_* from ENV
    ROOT_DIR = File.expand_path("../..", __dir__)

    class Reporter < Minitest::AbstractReporter
      def initialize
        super
        @tests = []
      end

      def record(result)
        file, line = result.source_location
        row = { "class" => result.klass, "name" => result.name, "file" => relative(file), "line" => line,
                "seconds" => result.time.round(4), "assertions" => result.assertions, "result" => outcome(result) }
        if result.skipped?
          row["message"] = result.failures.first.message
        elsif !result.passed?
          failure = result.failures.first
          row["message"] = result.failures.map(&:message).join("\n\n")
          row["backtrace"] = Array(failure.backtrace).map { |frame| relative(frame) }
        end
        @tests << row
      end

      def report
        File.write("#{FILE}.tmp", JSON.generate(@tests))
        File.rename("#{FILE}.tmp", FILE)
      end

      private

      def outcome(result)
        return "skip" if result.skipped?
        return "pass" if result.passed?

        result.failures.any? { |failure| failure.is_a?(Minitest::UnexpectedError) } ? "error" : "fail"
      end

      def relative(path) = path.to_s.delete_prefix("#{ROOT_DIR}/")
    end
  end
end

if defined?(Minitest::AbstractReporter)
  module Minitest
    def self.plugin_gembani_report_init(_options)
      reporter << TestReport::Reporter.new unless TestReport::FILE.empty?
    end
  end
  Minitest.extensions << "gembani_report" unless Minitest.extensions.include?("gembani_report")
end
