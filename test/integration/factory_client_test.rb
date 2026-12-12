require "test_helper"
require "open3"

# bin/gembani as a person installs and uses it: signing a machine in with a code
# its person approves (signed in with GitHub), signing it out, the version it
# sends, updating itself, the install script, and running jobs as an option.
# The program runs for real, against the app served over HTTP (LiveServer).
class FactoryClientTest < ActionDispatch::IntegrationTest
  include FakeGitHub

  setup do
    set_up_app
    @live = LiveServer.new
    @home = File.join(@sandbox, "home")
    @file = File.join(@home, ".config/gembani/machine.env")
    @client = File.join(@sandbox, "bin", "gembani") # an installed copy, not Lab's checkout
    FileUtils.mkdir_p([ File.dirname(@file), File.dirname(@client) ])
    FileUtils.cp(Rails.root.join("bin/gembani"), @client)
    @client_environment = { "HOME" => @home, "GEMBANI_ENV" => @file, "PANEYARD_URL" => nil, "GEMBANI_SOURCE" => File.join(@home, "source"),
                            "GEMBANI_POLL_SECONDS" => "0.2", "DISPLAY" => nil, "CLAUDE_CONFIG_DIR" => nil }
    %w[URL TOKEN LAB ENV SOURCE PREVIEWS BIN POLL_SECONDS FOLLOW_SECONDS].each { |name| @client_environment["FACTORY_#{name}"] = nil }
  end

  teardown do
    @live.stop
  end

  test "a machine signs itself in: a code, approved by its signed-in person, and its own token saved for the owner alone" do
    said = +""
    Open3.popen2e(@client_environment, "ruby", @client, "login", @live.url, "--name", "bobs-mac", "--no-browser") do |input, output, waiter|
      input.close
      reader = Thread.new { output.each_line { |line| said << line } }
      code = wait_for(said, /approve the code ([A-Z]{4}-[A-Z]{4})/)[1]
      assert_match "#{@live.url}/machines/approve?code=#{code}", said

      get approve_machine_path(code:)
      assert_select "main form[action='/access/sign_in']", 1, "someone not signed in is asked to sign in first"
      bob = sign_in("bob")
      assert_redirected_to approve_machine_path(code:), "and comes back to the code"
      get approve_machine_path(code:)
      assert_select "input[name=name][value='bobs-mac']"
      post approve_machine_path, params: { code:, name: "bobs-mac" }
      assert_match "bobs-mac is yours", flash[:notice]

      assert waiter.value.success?, said
      reader.join
      machine = Machine.find_by!(name: "bobs-mac")
      assert_equal bob, machine.user
      assert_match "this machine is bobs-mac, bob's", said
    end
    token = File.read(@file)[/^GEMBANI_TOKEN=(fm_\S+)$/, 1]
    assert_match "FACTORY_TOKEN=#{token}", File.read(@file), "still said by its old name too, for an older copy of the client here"
    assert_equal Machine.find_by!(name: "bobs-mac"), Machine.authenticate(token)
    assert_equal "600", format("%o", File.stat(@file).mode & 0o777)
    assert_no_match token, said
    assert_no_match "fl_", said, "nor the secret it polled with"
    assert_match "already signed in to #{@live.url} as bobs-mac", client("login", @live.url)

    get machines_path
    assert_select "h2", /bobs-mac/
    assert_select "form[action='#{revoke_machine_path(Machine.find_by!(name: 'bobs-mac'))}'] input[name=confirm][required]"

    assert_match "bobs-mac is signed out of #{@live.url}: its token is revoked there and forgotten here", client("logout")
    assert_nil Machine.authenticate(token)
    assert Machine.find_by!(name: "bobs-mac").revoked_at
    assert_no_match "_TOKEN", File.read(File.join(@file))
    assert_match "GEMBANI_URL=#{@live.url}", File.read(@file), "where the server is stays"
    get machines_path
    assert_select "h2", /bobs-mac\s+revoked/
  end

  test "a code works once and for ten minutes, and only the client that asked for it can claim what was approved" do
    first = start_login("laptop")
    second = start_login("laptop")
    assert_equal "pending", claim(first["secret"])["state"]

    post approve_machine_path, params: { code: first["code"], name: "laptop" }
    assert_match "Sign in with GitHub first", flash[:alert]
    assert_not MachineLogin.for_code(first["code"]).approved?
    sign_in("bob")
    post approve_machine_path, params: { code: first["code"].downcase.delete("-"), name: "Laptop" }
    assert_match "laptop is yours", flash[:notice], "a code is read however it is typed"

    assert_equal "pending", claim(second["secret"])["state"], "another client's secret claims only its own code"
    assert_match "does not know this sign-in", claim(first["code"])["error"], "the code a person sees is not the secret"
    assert_match "does not know this sign-in", claim("fl_forged")["error"]
    approved = claim(first["secret"])
    assert_equal [ "approved", "laptop", "bob" ], approved.values_at("state", "machine", "user")
    assert_equal Machine.find_by!(name: "laptop"), Machine.authenticate(approved["token"])
    assert_response :success
    assert_match "used already", claim(first["secret"])["error"]
    assert_response :gone
    post approve_machine_path, params: { code: first["code"], name: "other" }
    assert_match "approved already", flash[:alert]

    travel 11.minutes do
      post approve_machine_path, params: { code: second["code"], name: "laptop-2" }
      assert_match "expired", flash[:alert]
      assert_match "The code expired", claim(second["secret"])["error"]
    end

    late = start_login("late")
    post approve_machine_path, params: { code: late["code"], name: "late" }
    travel(11.minutes) { assert_match "The code expired", claim(late["secret"])["error"], "approved, but not claimed in time" }

    third = start_login("x")
    sign_in("eve")
    post approve_machine_path, params: { code: third["code"], name: "laptop" }
    assert_match "already a machine called laptop", flash[:alert], "a name is one machine's"
    Machine.find_by!(name: "laptop").revoke!
    post approve_machine_path, params: { code: third["code"], name: "laptop" }
    assert_match "already a machine called laptop", flash[:alert], "even signed out, it is still bob's"
  end

  test "a person signed out comes back as the same machine, and sees and revokes only their own" do
    sign_in("bob")
    laptop = approve_and_claim("laptop")
    laptop.revoke!
    again = approve_and_claim("laptop")
    assert_equal laptop, again, "the same machine, with its history, and a new token"
    assert_nil again.revoked_at

    adas, = Machine.register!("adas-box")
    adas.update!(user: sign_in("ada"))
    enforce
    sign_in("bob")
    get machines_path
    assert_select "h2", { text: /adas-box/, count: 0 }
    post revoke_machine_path(adas), params: { confirm: "1" }
    assert_response :not_found
    assert_nil adas.reload.revoked_at
    post revoke_machine_path(again), params: { confirm: "1" }
    assert again.reload.revoked_at
    sign_in("ada")
    post revoke_machine_path(adas), params: { confirm: "1" }
    assert adas.reload.revoked_at, "the operator may revoke any machine"
  end

  test "revoking the default machine says new work then runs on the server's own Paneyard, and it does" do
    box, = Machine.register!("box")
    box.make_default!
    get machines_path
    assert_select "label", /Revoke box: .*It is the default machine: new work then runs on the server's own Paneyard/m
    post revoke_machine_path(box), params: { confirm: "1" }
    assert_not box.reload.default
    assert_nil Machine.assigned
    get machines_path
    assert_select "label", { text: /It is the default machine/, count: 0 }
  end

  test "a client too old to be answered is told to update; a current one, or Lab's own machine role, is answered" do
    machine, token = Machine.register!("laptop")
    old = { "Authorization" => "Bearer #{token}", FactoryClient::HEADER => "1.9" }
    get "/machine/repositories", headers: old
    assert_response :upgrade_required
    assert_match "version 1.9, and Factory accepts #{FactoryClient::OLDEST} or newer. Update it with `gembani update`", response.parsed_body["error"]
    get "/machine/repositories", headers: old.merge(FactoryClient::HEADER => FactoryClient.version)
    assert_response :success
    get "/machine/repositories", headers: old.except(FactoryClient::HEADER)
    assert_response :success, "bin/machine sends no version"
    older = { "Authorization" => "Bearer #{token}", FactoryClient::OLD_HEADER => "1.9" }
    get "/machine/repositories", headers: older
    assert_response :upgrade_required, "a client from before the rename says its version by the old header"
    assert_match "This factory client is version 1.9, and Factory accepts #{FactoryClient::OLDEST} or newer. Update it with `factory update`", response.parsed_body["error"]
    get "/machine/repositories", headers: older.merge(FactoryClient::OLD_HEADER => "2.1")
    assert_response :success, "and one still accepted is answered"

    File.write(@client, File.read(@client).sub(/VERSION = "[^"]+"/, 'VERSION = "1.9"'))
    File.write(@file, "FACTORY_URL=#{@live.url}\nFACTORY_TOKEN=#{token}\n") # as an older version wrote it
    listed, called = mcp({ jsonrpc: "2.0", id: 1, method: "tools/list" }, { jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "get", arguments: { kind: "workflow", repository: "sim" } } })
    assert_includes listed.dig("result", "tools").map { |tool| tool["name"] }, "get", "it still connects"
    assert called.dig("result", "isError")
    assert_match "Update it with `gembani update`", called.dig("result", "content", 0, "text")
    said, status = Open3.capture2e(@client_environment, "ruby", @client, "sync")
    assert_not status.success?
    assert_match "gembani: This gembani client is version 1.9", said

    File.write(@client, Rails.root.join("bin/gembani").read)
    _, called = mcp({ jsonrpc: "2.0", id: 1, method: "tools/list" }, { jsonrpc: "2.0", id: 2, method: "tools/call", params: { name: "get", arguments: { kind: "workflow", repository: "sim" } } })
    assert_not called.dig("result", "isError"), called.to_json
    assert_nil machine.reload.revoked_at
  end

  test "update replaces the program with the server's, whole, and says from which version to which" do
    File.write(@client, File.read(@client).sub(/VERSION = "[^"]+"/, 'VERSION = "1.9"'))
    File.chmod(0o755, @client)
    File.write(@file, "GEMBANI_URL=#{@live.url}\n")
    assert_match "An update is available: #{FactoryClient.version}. Run `gembani update`.", client("status", success: false)

    assert_match "Updated gembani from 1.9 to #{FactoryClient.version} (#{File.realpath(@client)})", client("update")
    assert_equal Rails.root.join("bin/gembani").read, File.read(@client)
    assert File.executable?(@client)
    assert_equal [ "gembani" ], Dir.children(File.dirname(@client)), "nothing left beside it"
    assert_match "is the server's current version: nothing to update", client("update")

    said, status = Open3.capture2e(@client_environment.merge("FACTORY_URL" => @live.url), "ruby", Rails.root.join("bin/gembani").to_s, "update")
    assert_not status.success?
    assert_match "is part of a git checkout: update it with git", said
  end

  test "an older factory updates into gembani: its update fetches gembani, which run as factory says so and puts gembani beside it" do
    old = File.join(@sandbox, "old-bin", "factory")
    FileUtils.mkdir_p(File.dirname(old))
    File.write(old, Rails.root.join("bin/gembani").read.sub('PROGRAM = "gembani"', 'PROGRAM = "factory"').sub(/VERSION = "[^"]+"/, 'VERSION = "2.1"'), perm: 0o755)
    File.write(@file, "FACTORY_URL=#{@live.url}\n")
    said, status = Open3.capture2e(@client_environment, "ruby", old, "update")
    assert status.success?, said
    assert_match "Updated factory from 2.1 to #{FactoryClient.version}", said, "the old program fetched /client/factory, which is gembani now"
    assert_equal Rails.root.join("bin/gembani").read, File.read(old)

    out, err, status = Open3.capture3(@client_environment, "ruby", old, "update")
    assert status.success?, err
    assert_match "factory is now called gembani: this name works for one more version. `factory update` (or `curl -fsSL #{@live.url}/client/install.sh | sh`)", err
    assert_match "Installed gembani #{FactoryClient.version} as #{File.join(File.dirname(old), 'gembani')}.", out
    assert_equal Rails.root.join("bin/gembani").read, File.read(File.join(File.dirname(old), "gembani"))
    assert File.executable?(File.join(File.dirname(old), "gembani"))
    assert_equal [ "factory", "gembani" ], Dir.children(File.dirname(old)).sort, "the old one is left as it is, nothing else beside it"
    assert_match "gembani #{FactoryClient.version} is the server's current version: nothing to update", Open3.capture2e(@client_environment, "ruby", old, "update").first
  end

  test "the server serves the client and a script that installs it on PATH, neither holding a secret" do
    Machine.register!("laptop")
    enforce
    get "/client/gembani"
    assert_response :success
    assert_equal Rails.root.join("bin/gembani").read, response.body
    get "/client/factory"
    assert_response :success
    assert_equal Rails.root.join("bin/gembani").read, response.body, "its old name serves it too, so an older `factory update` gets it"
    get "/client/other"
    assert_response :not_found
    get "/client/version"
    assert_equal [ "gembani", FactoryClient.version, FactoryClient::OLDEST ], response.parsed_body.values_at("program", "version", "oldest")

    script, = Open3.capture2("curl", "-fsS", "#{@live.url}/client/install.sh")
    assert_match "curl -fsSL #{@live.url}/client/install.sh | sh", script
    assert_no_match(/fm_|fl_|token/i, script)
    installed = File.join(@home, ".local/bin")
    FileUtils.mkdir_p(installed)
    File.write(File.join(installed, "factory"), Rails.root.join("bin/gembani").read.sub(/VERSION = "[^"]+"/, 'VERSION = "2.1"')) # an older copy
    said, status = Open3.capture2e(@client_environment, "sh", stdin_data: script)
    assert status.success?, said
    assert_equal Rails.root.join("bin/gembani").read, File.read(File.join(installed, "gembani"))
    assert_equal Rails.root.join("bin/factory").read, File.read(File.join(installed, "factory")), "the old name is now the shim"
    assert File.executable?(File.join(installed, "factory"))
    assert_match "Installed #{installed}/gembani (#{FactoryClient.version})", said
    assert_match "#{installed}/factory is its old name: it runs gembani, for one version", said
    assert_match "#{installed} is not on your PATH", said
    assert_match "Next: gembani setup #{@live.url}", said
    assert_equal [ "factory", "gembani" ], Dir.children(installed).sort
    out, err, status = Open3.capture3(@client_environment, "ruby", File.join(installed, "factory"), "version")
    assert status.success?, err
    assert_equal "#{FactoryClient.version}\n", out
    assert_match "factory is now called gembani (#{installed}/gembani)", err

    File.write(File.join(installed, "factory"), "#!/bin/sh\necho mine\n")
    said, status = Open3.capture2e(@client_environment.merge("GEMBANI_BIN" => installed), "sh", stdin_data: script)
    assert status.success?, said
    assert_match "#{installed}/factory is not Factory's client: it was left as it is", said
    assert_equal "#!/bin/sh\necho mine\n", File.read(File.join(installed, "factory"))
  end

  test "running jobs is optional: without Paneyard or Lab here, work says what is missing and that Claude does not need it" do
    File.write(@file, "GEMBANI_URL=#{@live.url}\nGEMBANI_TOKEN=fm_unused\n")
    said = client("work", success: false)
    assert_match "This machine does not run jobs: it needs", said
    assert_match "- Paneyard: the job queue that runs each job as its own agent session; none was found here", said
    assert_match "- a checkout of Lab", said
    assert_match "Using Factory from Claude (`gembani setup`, then any Claude Code session) needs none of this", said
    assert_no_match(/Error|\.rb:\d+/, said)

    assert_match "This machine can: use Factory from Claude. It cannot run jobs: Paneyard, a checkout of Lab missing (optional).", client("status", success: false)
    said = client("work", success: false, "PANEYARD_URL" => "http://127.0.0.1:9")
    assert_no_match "Paneyard:", said
    assert_match "- a checkout of Lab", said
  end

  private

  def client(*arguments, success: true, **environment)
    said, status = Open3.capture2e(@client_environment.merge(environment.transform_keys(&:to_s)), "ruby", @client, *arguments)
    assert_equal success, status.success?, said
    said
  end

  def mcp(*messages)
    out, = Open3.capture2(@client_environment, "ruby", @client, "mcp", stdin_data: messages.map { |message| JSON.generate(message) }.join("\n") + "\n")
    out.lines.map { |line| JSON.parse(line) }
  end

  def start_login(name)
    post "/client/login", params: { name: }.to_json, headers: { "Content-Type" => "application/json", FactoryClient::HEADER => FactoryClient.version }
    assert_response :success
    response.parsed_body
  end

  def claim(secret)
    post "/client/login/claim", params: { secret: }.to_json, headers: { "Content-Type" => "application/json" }
    response.parsed_body
  end

  def approve_and_claim(name)
    started = start_login(name)
    post approve_machine_path, params: { code: started["code"], name: }
    Machine.authenticate(claim(started["secret"]).fetch("token"))
  end

  def wait_for(text, pattern, seconds: 20)
    deadline = Time.now + seconds
    until (found = text.match(pattern))
      flunk "never said #{pattern.inspect}: #{text}" if Time.now > deadline
      sleep 0.05
    end
    found
  end

  def enforce
    ENV["FACTORY_ENFORCE_FILE"] = File.join(@sandbox, "enforce")
    FileUtils.touch(ENV["FACTORY_ENFORCE_FILE"])
    assert Access.enforced?
  end
end
