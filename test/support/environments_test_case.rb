require_relative "../test_helper"
require_relative "machine_fakes"
require_relative "environment_fakes"
require "yaml"

# What every environment test shares (Gembani::MachineRole::Environments): a repository and its remote, a Factory and a
# Paneyard that are stand-ins, a provider, and helpers to run a check through them. It has no tests of its own, so that
# the test of each provider can build on it without running the others' tests again.
class EnvironmentsTestCase < ClientTest
  Role = Gembani::MachineRole
  Env = Role::Environments
  IDENTITY = { "GIT_AUTHOR_NAME" => "t", "GIT_AUTHOR_EMAIL" => "t@example.com", "GIT_COMMITTER_NAME" => "t", "GIT_COMMITTER_EMAIL" => "t@example.com" }.freeze
  DOCKERFILE = "factory/environments/rails.Dockerfile".freeze
  ENVIRONMENTS = { "rails" => { "image" => DOCKERFILE, "with" => [ "postgres:16" ], "cpus" => 2, "memory" => 4 } }.freeze

  def setup
    @remote = File.join(@sandbox, "github", "sim.git")
    @checkout = File.join(@sandbox, "developer", "sim")
    @state_file = File.join(@sandbox, "state", "machine.json")
    git(@sandbox, "init", "--quiet", "--bare", "--initial-branch=main", @remote)
    git(@sandbox, "clone", "--quiet", @remote, @checkout)
    git(@checkout, "checkout", "--quiet", "-b", "main")
    FileUtils.mkdir_p(File.join(@checkout, File.dirname(DOCKERFILE)))
    @start = commit(@checkout, "README.md" => "sim\n", DOCKERFILE => "FROM ruby:3\n")
    git(@checkout, "push", "--quiet", "origin", "main")
    @server = FakeFactory.new
    @server.repositories = [ { "name" => "sim", "origin" => @remote, "base_branch" => "main", "branches" => [] } ]
    @paneyard = FakeMachinePaneyard.new(File.join(@sandbox, "paneyard"))
    @paneyard.workspaces.first["repositoryPath"] = @checkout
    @provider = DirectoryProvider.new(root: File.join(@sandbox, "boxes"))
    @idle = 60
    @most = 2
    @timeout = nil
    @said = []
  end

  def teardown
    @service&.shutdown
    @server.stop
    @paneyard.stop
  end

  private

  def service
    @service ||= Env::Service.new(@provider, idle: @idle, most: @most, timeout: @timeout)
  end

  def check_arguments(commit, name: "tests", key: "check-step-1")
    { "key" => key, "step_id" => 1, "repository" => "sim", "base_branch" => "main", "workspace" => "sim", "name" => name, "commit" => commit }
  end

  def checks
    @checks ||= Role::Checks.new(root: File.join(@sandbox, "checks"), environments: (@without ? nil : service))
  end

  def repositories
    @repositories ||= Role::Repositories.new(root: File.join(@sandbox, "repos"), state: Role::State.new(@state_file), every: 0)
  end

  def synced
    repositories.tap { |kept| kept.sync(@server.repositories) }
  end

  def trials
    @trials ||= Gembani::Trials.new(root: File.join(@sandbox, "trials"))
  end

  def agent
    state = Role::State.new(@state_file)
    kept = Role::Repositories.new(root: File.join(@sandbox, "repos"), state: state, every: 0)
    server = Role::ServerClient.new(url: @server.url, token: FakeFactory::TOKEN, timeout: 5)
    Role::Agent.new(server: server, state: state,
                    worker: Role::Worker.new(paneyard: Role::Paneyard.new(url: @paneyard.url, timeout: 5), repositories: kept, checks: checks, trials: trials, server: server),
                    repositories: kept, checks: checks, capabilities: -> { {} }, disk: -> { nil }, log: ->(line) { @said << line }, trials: trials)
  end

  def settle(machine, key)
    300.times do
      machine.turn
      ended = @server.events.find { |event| event["kind"] == "check" && event["payload"]["key"] == key }
      return ended["payload"] if ended

      sleep 0.05
    end
    flunk "#{key} never ended: #{@said.last(5).join(' | ')}"
  end

  def wait_for(seconds = 10)
    deadline = Time.now + seconds
    until (done = yield)
      return false if Time.now > deadline

      sleep 0.05
    end
    done
  end

  def publish(document)
    commit(@checkout, "factory.yml" => document.to_yaml)
    git(@checkout, "push", "--quiet", "origin", "main")
  end

  def commit(directory, files)
    files.each do |path, content|
      File.write(File.join(directory, path), content)
      git(directory, "add", path)
    end
    git(directory, "commit", "--quiet", "-m", "change")
    git(directory, "rev-parse", "HEAD")
  end

  def commit_on(directory, branch, files)
    git(directory, "checkout", "--quiet", "-b", branch, "origin/main")
    made = commit(directory, files)
    git(directory, "checkout", "--quiet", "main")
    made
  end

  def git(directory, *arguments)
    output, error, status = Open3.capture3(IDENTITY, "git", "-C", directory, *arguments)
    raise "git #{arguments.join(' ')}: #{error}" unless status.success?

    output.force_encoding(Encoding::UTF_8).strip
  end
end
