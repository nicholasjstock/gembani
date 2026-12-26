require_relative "../test_helper"
require "yaml"

# sandbox/worker/: read, never run. Nothing here builds an image or starts a container.
class WorkerContainerTest < Minitest::Test
  DIR = File.join(ROOT, "sandbox/worker")
  COMPOSE = YAML.safe_load_file(File.join(DIR, "compose.yaml"))
  DOCKERFILE = File.read(File.join(DIR, "Dockerfile"))
  WORKER = COMPOSE["services"]["worker"]

  def test_scripts_parse
    %w[entrypoint examples/rails-postgres/root.sh examples/rails-postgres/user.sh].each do |file|
      assert system("sh", "-n", File.join(DIR, file)), file
    end
  end

  def test_nothing_of_the_host_is_shared
    assert_equal %w[postgres worker], COMPOSE["services"].keys.sort
    COMPOSE["services"].each do |name, service|
      %w[network_mode pid ipc ports privileged devices cap_add userns_mode].each { |key| refute service.key?(key), "#{name} has #{key}" }
      Array(service["volumes"]).each do |volume|
        assert_includes COMPOSE["volumes"].keys, volume.split(":").first, "#{name} mounts #{volume}: not a named volume"
      end
    end
    assert_equal [ "ALL" ], WORKER["cap_drop"]
    refute_match(/docker\.sock/, File.read(File.join(DIR, "compose.yaml")))
  end

  def test_gembani_state_is_kept_and_limits_are_set
    mounts = WORKER["volumes"].map { |volume| volume.split(":")[1] }
    %w[.config/gembani .local/share/gembani .local/state/gembani .config/gh .claude].each do |path|
      assert_includes mounts, "/home/gembani/#{path}"
    end
    assert_equal "unless-stopped", WORKER["restart"]
    %w[mem_limit cpus].each { |key| assert WORKER[key], key }
  end

  def test_image_is_pinned_and_unprivileged
    assert_match(/^FROM ubuntu:24\.04@sha256:[0-9a-f]{64}$/, DOCKERFILE)
    assert_match(/^ARG SNAPSHOT=\d{8}T\d{6}Z$/, DOCKERFILE)
    assert_match(/^USER gembani$/, DOCKERFILE)
    assert_match(/^ENTRYPOINT/, DOCKERFILE)
    assert_match(/@sha256:[0-9a-f]{64}$/, COMPOSE["services"]["postgres"]["image"])
    base = File.read(File.join(ROOT, "sandbox/Dockerfile"))
    assert_equal base[/^FROM .*/], DOCKERFILE[/^FROM .*/]
    assert_equal base[/^ARG CLAUDE_VERSION=.*/], DOCKERFILE[/^ARG CLAUDE_VERSION=.*/]
  end
end
