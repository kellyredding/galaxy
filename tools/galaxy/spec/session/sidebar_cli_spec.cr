require "../spec_helper"
require "socket"

private BINARY = File.expand_path(File.join(__DIR__, "../../build/galaxy"))

private SESSION = "ABC00000-0000-4000-8000-000000000ABC"
private MARKER  = "DEF00000-0000-4000-8000-000000000DEF"
private OTHER   = "12300000-0000-4000-8000-000000000123"

private LAYOUT = {
  "ok"    => true,
  "items" => [
    {"kind" => "marker", "id" => MARKER, "name" => "Fixes", "emoji" => "🔧", "created_by" => "lead", "yours" => true},
    {"kind" => "session", "id" => SESSION, "name" => "Worker", "owner" => "lead", "marker_id" => MARKER, "yours" => true,
     "running" => true, "in_turn" => true, "running_agents" => 2, "waiting_agents" => 1, "locked" => true,
     "persona" => "builder", "cwd" => "/work/atlas", "git_branch" => "fix/build", "ledger_session_id" => 901,
     "turn_started_at" => "2027-01-15T08:00:00Z"},
    {"kind" => "session", "id" => OTHER, "name" => "notes", "owner" => nil, "marker_id" => MARKER, "yours" => false,
     "running" => false, "in_turn" => false, "running_agents" => 0, "waiting_agents" => 0, "locked" => nil,
     "persona" => nil, "cwd" => "/work/notes", "git_branch" => nil, "ledger_session_id" => nil,
     "turn_started_at" => nil},
  ],
}.to_json

# What a session's item says of its row, beside its place in the sidebar.
private ROW_FIELDS = %w[running in_turn running_agents waiting_agents locked persona cwd git_branch
  ledger_session_id turn_started_at]

# Stands in for galaxy.sock: answers sidebar.layout with LAYOUT and every
# other request with `reply`, keeping every envelope it was sent.
private class FakeSidebar
  getter path : String
  getter requests = [] of JSON::Any

  def initialize(reply : String = %({"ok":true}))
    @path = "/tmp/gxs-#{Random.rand(1_000_000)}.sock"
    @server = UNIXServer.new(@path)
    server = @server
    requests = @requests
    spawn do
      while client = server.accept?
        if raw = client.gets
          envelope = JSON.parse(raw)
          requests << envelope
          client.puts(envelope["event"].as_s == "sidebar.layout" ? LAYOUT : reply)
        end
        client.close rescue nil
      end
    end
  end

  def events : Array(String)
    requests.map(&.["event"].as_s)
  end

  def detail(event : String) : JSON::Any
    requests.find! { |r| r["event"].as_s == event }["detail_data"]
  end

  def close
    @server.close rescue nil
  end
end

private def galaxy(args : Array(String), env = {} of String => String) : {Int32, String, String}
  out_io = IO::Memory.new
  err_io = IO::Memory.new
  base = {"HOME" => ENV["HOME"], "PATH" => ENV["PATH"], "GALAXY_DIR" => SPEC_GALAXY_DIR.to_s,
          "CLAUDE_PERSONA_DIR" => SPEC_FIXTURES.to_s}
  status = Process.run(BINARY, args: args, output: out_io, error: err_io, env: base.merge(env), clear_env: true)
  {status.exit_code, out_io.to_s, err_io.to_s}
end

private GUIDANCE = "Read `galaxy session layout` before moving anything in the sidebar. Ask\n" \
                   "the user before a sweeping change (several moves, or rearranging sections\n" \
                   "you didn't make) and before any --force."

describe "galaxy session's sidebar commands" do
  describe "help" do
    it "opens galaxy session --help with the guidance" do
      _, stdout, _ = galaxy(["session", "--help"])
      stdout.lines[2..4].join("\n").should eq(GUIDANCE)
      stdout.should contain("galaxy session layout  [--as NAME] [--json]")
      stdout.should contain("galaxy session move    <id> (--under MARKER [--first|--last] | --after ITEM | --first | --last)")
      stdout.should contain("[--under MARKER]")
      stdout.should contain("galaxy session watch   sidebar")
    end

    it "opens galaxy marker --help with the guidance" do
      _, stdout, _ = galaxy(["marker", "--help"])
      stdout.lines[2..4].join("\n").should eq(GUIDANCE)
      stdout.should contain("galaxy marker new    --as OWNER")
      stdout.should contain("ask the user first, then run it again with --force")
    end

    it "lists marker in galaxy's own help" do
      _, stdout, _ = galaxy(["help"])
      stdout.should contain("galaxy marker")
    end

    it "names each field of a session's row, and says when each is null" do
      _, stdout, _ = galaxy(["session", "--help"])
      section = stdout.split("THE SIDEBAR:")[1].split("WHOAMI:")[0].split.join(" ")
      ROW_FIELDS.each { |field| section.should contain(%("#{field}")) }
      section.should contain("running, in_turn, running_agents and waiting_agents, as status has them")
      section.should contain("locked, null for one never driven")
      section.should contain("persona, null without one")
      section.should contain("cwd, the ledger's latest, else the folder it started in")
      section.should contain("git_branch, null when none is known and HEAD for a detached checkout")
      section.should contain("ledger_session_id, null until the ledger names the session")
      section.should contain("turn_started_at, UTC, null outside a turn")
      section.should contain("git_branch is the one the session's status line last reported, so it can trail the row")
    end

    it "says the same in the contract comment" do
      source = File.read(File.join(__DIR__, "../../src/galaxy/sidebar_cli.cr"))
      contract = source.split("module SidebarCLI")[0].gsub(/\n\s*#/, " ").split.join(" ")
      ROW_FIELDS.each { |field| contract.should contain(field) }
      contract.should contain("locked null = never driven")
      contract.should contain("persona, git_branch, ledger_session_id null = none known")
      contract.should contain("turn_started_at null = no turn running")
      contract.should contain("git_branch HEAD = detached")
    end
  end

  describe "layout" do
    it "prints the sidebar as JSON, asking with the caller's name" do
      fake = FakeSidebar.new
      code, stdout, _ = galaxy(["session", "layout", "--as", "lead", "--json"], {"GALAXY_SOCKET_PATH" => fake.path})
      code.should eq(0)
      JSON.parse(stdout)["items"].as_a.size.should eq(3)
      fake.detail("sidebar.layout")["as"].as_s.should eq("lead")
    ensure
      fake.try(&.close)
    end

    it "prints every field of every item as it received it" do
      fake = FakeSidebar.new
      code, stdout, _ = galaxy(["session", "layout", "--json"], {"GALAXY_SOCKET_PATH" => fake.path})
      code.should eq(0)
      JSON.parse(stdout)["items"].should eq(JSON.parse(LAYOUT)["items"])
    ensure
      fake.try(&.close)
    end

    it "prints an outline by default, markers then their sessions, the user's named" do
      fake = FakeSidebar.new
      code, stdout, _ = galaxy(["session", "layout"], {"GALAXY_SOCKET_PATH" => fake.path})
      code.should eq(0)
      stdout.should eq(<<-TEXT)
        ── 🔧 Fixes ──  marker DEF00000 · made by lead · yours
           Worker  session ABC00000 · driven by lead · yours
           notes  session 12300000 · the user's

        TEXT

    ensure
      fake.try(&.close)
    end
  end

  describe "session move" do
    it "sends the session, the place and the token" do
      fake = FakeSidebar.new(%({"ok":true,"id":"#{SESSION}","moved":true,"index":2,"marker_id":"#{MARKER}","after_id":null,"forced":false}))
      code, stdout, _ = galaxy(["session", "move", SESSION, "--under", MARKER, "--first", "--token", "t"],
        {"GALAXY_SOCKET_PATH" => fake.path})
      code.should eq(0)
      fake.events.should eq(["sidebar.session.move"])
      detail = fake.detail("sidebar.session.move")
      detail["id"].as_s.should eq(SESSION)
      detail["placement"].should eq(JSON.parse(%({"under":"#{MARKER}","at":"first"})))
      detail["token"].as_s.should eq("t")
      detail["force"].as_bool.should be_false
      JSON.parse(stdout)["moved"].as_bool.should be_true
    ensure
      fake.try(&.close)
    end

    it "resolves short ids from the layout, asking once" do
      fake = FakeSidebar.new
      code, _, _ = galaxy(["session", "move", "00000abc", "--after", "123000"],
        {"GALAXY_SOCKET_PATH" => fake.path, "GALAXY_SESSION_TOKEN" => "env-token"})
      code.should eq(0)
      fake.events.should eq(["sidebar.layout", "sidebar.session.move"])
      detail = fake.detail("sidebar.session.move")
      detail["id"].as_s.should eq(SESSION)
      detail["placement"].should eq(JSON.parse(%({"after":"#{OTHER}"})))
      detail["token"].as_s.should eq("env-token")
    ensure
      fake.try(&.close)
    end

    it "sends --force and the caller's name, and the sidebar's ends alone" do
      fake = FakeSidebar.new
      galaxy(["session", "move", OTHER, "--last", "--force", "--as", "lead"], {"GALAXY_SOCKET_PATH" => fake.path})
      detail = fake.detail("sidebar.session.move")
      detail["force"].as_bool.should be_true
      detail["as"].as_s.should eq("lead")
      detail["placement"].should eq(JSON.parse(%({"at":"last"})))
      detail["token"]?.should be_nil
    ensure
      fake.try(&.close)
    end

    it "exits 4 when Galaxy says it isn't yours, with Galaxy's words" do
      refusal = %(session "notes" (12300000, the user's) isn't yours: ask the user first, then run it again with --force)
      fake = FakeSidebar.new({"ok" => false, "error" => refusal, "error_type" => "not_yours"}.to_json)
      code, stdout, err = galaxy(["session", "move", OTHER, "--first"], {"GALAXY_SOCKET_PATH" => fake.path})
      code.should eq(4)
      stdout.should eq("")
      err.should eq("Error: #{refusal}\n")
    ensure
      fake.try(&.close)
    end

    it "exits 5 while the user is dragging" do
      fake = FakeSidebar.new(%({"ok":false,"error":"The user is dragging in the sidebar; try again in a moment","error_type":"sidebar_busy"}))
      code, _, err = galaxy(["session", "move", SESSION, "--first", "--token", "t"], {"GALAXY_SOCKET_PATH" => fake.path})
      code.should eq(5)
      err.should contain("try again in a moment")
    ensure
      fake.try(&.close)
    end

    it "refuses a missing, doubled or contradictory place before asking Galaxy" do
      fake = FakeSidebar.new
      env = {"GALAXY_SOCKET_PATH" => fake.path}
      galaxy(["session", "move", SESSION, "--token", "t"], env)[2].should contain("move needs a place")
      galaxy(["session", "move", SESSION, "--first", "--last"], env)[2].should contain("--first or --last, not both")
      galaxy(["session", "move", SESSION, "--under", MARKER, "--after", OTHER], env)[2].should contain("--under or --after, not both")
      galaxy(["session", "move", SESSION, "--after", OTHER, "--first"], env)[2].should contain("--after places it already")
      galaxy(["session", "move", "--first"], env)[2].should contain("move needs a session id")
      fake.requests.should be_empty
    ensure
      fake.try(&.close)
    end

    it "refuses a short id that names nothing of its kind" do
      fake = FakeSidebar.new
      code, _, err = galaxy(["session", "move", "DEF00000", "--first"], {"GALAXY_SOCKET_PATH" => fake.path})
      code.should eq(1)
      err.should contain("no session's id starts or ends with 'DEF00000'")
      code, _, err = galaxy(["session", "move", SESSION, "--under", "ABC00000"], {"GALAXY_SOCKET_PATH" => fake.path})
      code.should eq(1)
      err.should contain("--under: no marker's id starts or ends with 'ABC00000'")
    ensure
      fake.try(&.close)
    end
  end

  describe "session new --under" do
    it "files the new session under the marker" do
      fake = FakeSidebar.new(%({"ok":true,"id":"#{SESSION}","token":"t0k","marker_id":"#{MARKER}"}))
      code, stdout, _ = galaxy(["session", "new", "--as", "lead", "--dir", "/tmp", "--under", "DEF000", "--no-wait"],
        {"GALAXY_SOCKET_PATH" => fake.path})
      code.should eq(0)
      fake.events.should eq(["sidebar.layout", "session.create"])
      fake.detail("session.create")["placement"].should eq(JSON.parse(%({"under":"#{MARKER}"})))
      JSON.parse(stdout)["marker_id"].as_s.should eq(MARKER)
    ensure
      fake.try(&.close)
    end
  end

  describe "marker" do
    it "new sends the maker, name, emoji and place, and prints the token" do
      fake = FakeSidebar.new(%({"ok":true,"id":"#{MARKER}","token":"m-tok","name":"Review","emoji":"🔍","created_by":"lead","index":1,"after_id":"#{SESSION}"}))
      code, stdout, _ = galaxy(["marker", "new", "--as", "lead", "--name", "Review", "--emoji", "🔍", "--after", SESSION],
        {"GALAXY_SOCKET_PATH" => fake.path})
      code.should eq(0)
      detail = fake.detail("sidebar.marker.create")
      detail["owner"].as_s.should eq("lead")
      detail["name"].as_s.should eq("Review")
      detail["emoji"].as_s.should eq("🔍")
      detail["placement"].should eq(JSON.parse(%({"after":"#{SESSION}"})))
      JSON.parse(stdout)["token"].as_s.should eq("m-tok")
    ensure
      fake.try(&.close)
    end

    it "new leaves the place to Galaxy when none is given" do
      fake = FakeSidebar.new
      galaxy(["marker", "new", "--as", "lead", "--emoji", "🔍"], {"GALAXY_SOCKET_PATH" => fake.path})
      fake.detail("sidebar.marker.create")["placement"]?.should be_nil
    ensure
      fake.try(&.close)
    end

    it "new needs a maker and a name or an emoji, and takes no --under" do
      galaxy(["marker", "new", "--name", "x"])[2].should contain("marker new needs --as OWNER")
      galaxy(["marker", "new", "--as", "lead", "--name", "  "])[2].should contain("marker new needs --name or --emoji")
      galaxy(["marker", "new", "--as", "lead", "--name", "x", "--under", MARKER])[2].should contain("unknown flag '--under' for marker new")
    end

    it "rename sends what changes, with the marker's token from the environment" do
      fake = FakeSidebar.new
      code, _, _ = galaxy(["marker", "rename", MARKER, "--emoji", ""],
        {"GALAXY_SOCKET_PATH" => fake.path, "GALAXY_MARKER_TOKEN" => "m-tok"})
      code.should eq(0)
      detail = fake.detail("sidebar.marker.rename")
      detail["emoji"].as_s.should eq("")
      detail["name"]?.should be_nil
      detail["token"].as_s.should eq("m-tok")
      detail["force"].as_bool.should be_false
    ensure
      fake.try(&.close)
    end

    it "rename needs something to change" do
      galaxy(["marker", "rename", MARKER, "--token", "t"])[2].should contain("marker rename needs --name or --emoji")
    end

    it "move sends the place; it needs one, and takes no --under" do
      fake = FakeSidebar.new
      galaxy(["marker", "move", MARKER, "--first", "--force"], {"GALAXY_SOCKET_PATH" => fake.path})
      detail = fake.detail("sidebar.marker.move")
      detail["placement"].should eq(JSON.parse(%({"at":"first"})))
      detail["force"].as_bool.should be_true
      galaxy(["marker", "move", MARKER])[2].should contain("marker move needs a place")
      galaxy(["marker", "move", MARKER, "--under", MARKER])[2].should contain("unknown flag '--under' for marker move")
    ensure
      fake.try(&.close)
    end

    it "remove sends the marker, resolving a short id among markers only" do
      fake = FakeSidebar.new(%({"ok":true,"id":"#{MARKER}","removed":true,"sessions":["#{SESSION}"],"now_under":null,"forced":false}))
      code, stdout, _ = galaxy(["marker", "remove", "def000", "--token", "m-tok"], {"GALAXY_SOCKET_PATH" => fake.path})
      code.should eq(0)
      fake.detail("sidebar.marker.remove")["id"].as_s.should eq(MARKER)
      JSON.parse(stdout)["sessions"].as_a.map(&.as_s).should eq([SESSION])
      galaxy(["marker", "remove", "ABC000"], {"GALAXY_SOCKET_PATH" => fake.path})[2]
        .should contain("no marker's id starts or ends with 'ABC000'")
    ensure
      fake.try(&.close)
    end

    it "exits 4 when the marker isn't the caller's" do
      fake = FakeSidebar.new(%({"ok":false,"error":"marker \\"Later\\" (DEF00000, the user's) isn't yours: ask the user first, then run it again with --force","error_type":"not_yours"}))
      code, _, err = galaxy(["marker", "remove", MARKER], {"GALAXY_SOCKET_PATH" => fake.path})
      code.should eq(4)
      err.should contain("isn't yours: ask the user first, then run it again with --force")
    ensure
      fake.try(&.close)
    end

    it "refuses an unknown command" do
      code, _, err = galaxy(["marker", "explode"])
      code.should eq(1)
      err.should contain("unknown marker command 'explode'")
    end
  end

  describe "watch sidebar" do
    it "subscribes to the sidebar and prints its lines" do
      watch = "/tmp/gxw-sb-#{Random.rand(1_000_000)}.sock"
      server = UNIXServer.new(watch)
      subscribed = Channel(String).new(1)
      spawn do
        if client = server.accept?
          subscribed.send(client.gets || "")
          client.puts %({"v":1,"subscribed":"sidebar"})
          client.puts %({"v":1,"event_id":null,"type":"sidebar:marker-created","session_id":"sidebar","occurred_at":"x","detail":{"marker_id":"#{MARKER}"}})
          sleep 2.seconds
          client.close rescue nil
        end
      end

      code, stdout, _ = galaxy(["session", "wait", "sidebar", "--events", "sidebar:*", "--timeout", "60"],
        {"GALAXY_WATCH_SOCKET_PATH" => watch, "GALAXY_SOCKET_PATH" => "/tmp/gxr-none-#{Random.rand(100000)}.sock"})
      code.should eq(0)
      JSON.parse(subscribed.receive)["subscribe"].as_s.should eq("sidebar")
      line = JSON.parse(stdout)
      line["type"].as_s.should eq("sidebar:marker-created")
      line["detail"]["marker_id"].as_s.should eq(MARKER)
    ensure
      server.try(&.close)
    end

    it "refuses --after, since the sidebar has no timeline" do
      code, _, err = galaxy(["session", "watch", "sidebar", "--after", "3"])
      code.should eq(1)
      err.should contain("--after doesn't apply to the sidebar")
    end
  end
end
