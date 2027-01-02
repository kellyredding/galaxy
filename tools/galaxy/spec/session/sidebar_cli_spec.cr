require "../spec_helper"
require "socket"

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

private def spec_env(env : Hash(String, String)) : Hash(String, String)
  {"HOME" => ENV["HOME"], "PATH" => ENV["PATH"], "GALAXY_DIR" => SPEC_GALAXY_DIR.to_s,
   "CLAUDE_PERSONA_DIR" => SPEC_FIXTURES.to_s}.merge(SPEC_SOCKET_LIMIT).merge(env)
end

# The built program, for one run of each command and one refused `marker`
# command; the rest ask galaxy_status_here, in this process.
private def galaxy(args : Array(String), env = {} of String => String) : {Int32, String, String}
  out_io = IO::Memory.new
  err_io = IO::Memory.new
  status = Process.run(galaxy_binary, args: args, output: out_io, error: err_io, env: spec_env(env), clear_env: true)
  {status.exit_code, out_io.to_s, err_io.to_s}
end

# How long to wait for anything that should happen, on a busy machine.
private LIMIT = 60.seconds

# A made-up galaxy-watch.sock, taking one connection at a time.
private class MadeUpWatch
  getter path : String = "/tmp/gxw-ly-#{Random.rand(1_000_000)}.sock"
  @server : UNIXServer? = nil

  def listen : self
    server = UNIXServer.new(path)
    server.read_timeout = LIMIT
    @server = server
    self
  end

  # The next connection and the line it subscribed with.
  def accept : {UNIXSocket, String}
    client = @server.not_nil!.accept
    client.read_timeout = LIMIT
    {client, client.gets || ""}
  end

  def subscribed(name = "layout") : UNIXSocket
    client, _ = accept
    client.puts %({"v":1,"subscribed":"#{name}"})
    client
  end

  def refuse(message = "no more")
    client, _ = accept
    client.puts({"v" => 1, "error" => message}.to_json)
    client.close
  end

  def close
    @server.try(&.close)
  end
end

# `galaxy` still running, its output read from a pipe as it comes.
private class PipedGalaxy
  getter process : Process
  @ended = false

  def initialize(args : Array(String), watch : MadeUpWatch)
    env = {"GALAXY_WATCH_SOCKET_PATH" => watch.path,
           "GALAXY_SOCKET_PATH"       => "/tmp/gxr-none-#{Random.rand(1_000_000)}.sock"}
    @process = Process.new(galaxy_binary, args: args, output: :pipe, error: :pipe, env: spec_env(env), clear_env: true)
    output.read_timeout = LIMIT
    errors.read_timeout = LIMIT
  end

  def output : IO::FileDescriptor
    process.output
  end

  def errors : IO::FileDescriptor
    process.error
  end

  def line : String
    output.gets || raise "galaxy ended: #{errors.gets_to_end}"
  end

  # Once it ends by itself: its exit status, and what was left unread.
  def finish : {Int32?, String, String}
    rest = output.closed? ? "" : output.gets_to_end
    complaints = errors.gets_to_end
    status = process.wait
    @ended = true
    {status.exit_code?, rest, complaints}
  end

  def stop
    return if @ended
    process.terminate unless process.terminated?
    process.wait
  end
end

private CHANGED = %({"v":1,"event_id":null,"type":"layout:changed","session_id":"layout","occurred_at":"2027-01-01T12:00:00Z"})

# A line the command writes itself, which has its own clock's time.
private def own_line(state : String) : Regex
  /\A\{"v":1,"event_id":null,"type":"layout:#{state}","session_id":"layout","occurred_at":"\d{4}-\d\d-\d\dT\d\d:\d\d:\d\dZ"\}\z/
end

# `watch layout` over two connections that each see a change and are lost, then
# a refusal that ends it. Every line it printed, by type.
private def watched_types(events : String) : Array(String)
  watch = MadeUpWatch.new.listen
  run = PipedGalaxy.new(["session", "watch", "layout", "--events", events], watch)
  2.times do
    client = watch.subscribed
    client.puts CHANGED
    client.close
  end
  watch.refuse
  code, stdout, _ = run.finish
  code.should eq(1)
  stdout.lines.map { |l| JSON.parse(l)["type"].as_s }
ensure
  run.try(&.stop)
  watch.try(&.close)
end

# The client `watch layout` runs, in the spec process: live only, saying when it
# connects and disconnects, its pauses between tries cut short.
private def layout_client(watch : MadeUpWatch, output : IO, events : String? = nil) : Galaxy::WatchClient
  Galaxy::WatchClient.new(
    "layout", output, Galaxy::EventFilter.new(events),
    ->(_cursor : Int64) { ([] of Galaxy::WatchLine).as(Array(Galaxy::WatchLine)?) },
    -> { nil.as(Int64?) },
    socket_path: watch.path,
    deadline: Time.monotonic + LIMIT,
    sleeper: ->(_span : Time::Span) { sleep(5.milliseconds); nil },
    log: IO::Memory.new,
    announces_connection: true,
  )
end

# What watched_types gets from the program, asked of that client instead.
private def client_types(events : String) : Array(String)
  watch = MadeUpWatch.new.listen
  output = IO::Memory.new
  ended = Channel(Galaxy::WatchClient::Outcome).new(1)
  spawn { ended.send(layout_client(watch, output, events).run) }
  2.times do
    client = watch.subscribed
    client.puts CHANGED
    client.close
  end
  watch.refuse
  ended.receive.should eq(Galaxy::WatchClient::Outcome::Failed)
  output.to_s.lines.map { |l| JSON.parse(l)["type"].as_s }
ensure
  watch.try(&.close)
end

# What `session move` refuses with, asked inside the spec process: its own entry
# raises, and only `galaxy session`'s rescue turns that into an exit.
private def move_refusal(args : Array(String), env) : Galaxy::SessionCLI::Failure
  expect_raises(Galaxy::SessionCLI::Failure) do
    run_here(env) { Galaxy::SidebarCLI.session_move(args.dup) }
  end
end

private GUIDANCE = "Read `galaxy session layout` before moving anything in the sidebar. Ask\n" \
                   "the user before a sweeping change (several moves, or rearranging sections\n" \
                   "you didn't make) and before any --force."

describe "galaxy session's sidebar commands" do
  describe "help" do
    it "opens galaxy session --help with the guidance" do
      stdout, _ = galaxy_here(["session", "--help"])
      stdout.lines[2..4].join("\n").should eq(GUIDANCE)
      stdout.should contain("galaxy session layout  [--as NAME] [--json]")
      stdout.should contain("galaxy session move    <id> (--under MARKER [--first|--last] | --after ITEM | --first | --last)")
      stdout.should contain("[--under MARKER]")
      stdout.should contain("galaxy session watch   sidebar")
    end

    it "opens galaxy marker --help with the guidance" do
      stdout, _ = galaxy_here(["marker", "--help"])
      stdout.lines[2..4].join("\n").should eq(GUIDANCE)
      stdout.should contain("galaxy marker new    --as OWNER")
      stdout.should contain("ask the user first, then run it again with --force")
    end

    it "lists marker in galaxy's own help" do
      galaxy_here(["help"])[0].should contain("galaxy marker")
      galaxy_here(["help"], {"HOME" => persona_home})[0].should contain("galaxy marker")
    end

    it "names each field of a session's row, and says when each is null" do
      stdout = Galaxy::SessionCLI.help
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

    it "shows watch layout, its three lines, how to use them and what ends it" do
      stdout = Galaxy::SessionCLI.help
      stdout.should contain("galaxy session watch   layout [--events TYPES]")
      section = stdout.split("WATCHING THE LAYOUT:")[1].split("WHOAMI:")[0].split.join(" ")
      section.should contain("layout --json would answer differently")
      %w[layout:connected layout:changed layout:disconnected].each { |type| section.should contain(type) }
      section.should contain("read the layout on layout:connected and layout:changed")
      section.should contain("ends with 0 when whoever reads its output has gone")
      section.should contain("with 1 when Galaxy refuses it")
      section.should contain("wait layout ends with 0 on the first layout:changed, never on the other two")
      section.should contain("with 2 on --timeout")
      section.should contain("--events filters all three; --after doesn't apply")
      section.should contain("wait layout sees only changes made while it's connected; to miss none, use watch layout")
    end

    it "names the layout's stream in the contract comment" do
      source = File.read(File.join(__DIR__, "../../src/galaxy/session_cli.cr"))
      contract = source.split("module SessionCLI")[0].gsub(/\n\s*#/, " ").split.join(" ")
      contract.should contain(%({"v":1,"subscribe":"sidebar"|"layout"}))
      contract.should contain(%("layout:changed"))
      contract.should contain("layout:connected and layout:disconnected are the command's own")
      contract.should contain("A named stream has nothing to backfill, so its reader reads again instead")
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
      stdout, _ = galaxy_here(["session", "layout", "--as", "lead", "--json"], {"GALAXY_SOCKET_PATH" => fake.path})
      JSON.parse(stdout)["items"].as_a.size.should eq(3)
      fake.detail("sidebar.layout")["as"].as_s.should eq("lead")
    ensure
      fake.try(&.close)
    end

    it "prints every field of every item as it received it" do
      fake = FakeSidebar.new
      stdout, _ = galaxy_here(["session", "layout", "--json"], {"GALAXY_SOCKET_PATH" => fake.path})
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
      before = Time.utc.to_unix_ms
      code, stdout, _ = galaxy(["session", "move", SESSION, "--under", MARKER, "--first", "--token", "t"],
        {"GALAXY_SOCKET_PATH" => fake.path})
      code.should eq(0)
      fake.requests.first["accept_by_ms"].as_i64.should be >= before + 60_000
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
      galaxy_here(["session", "move", "00000abc", "--after", "123000"],
        {"GALAXY_SOCKET_PATH" => fake.path, "GALAXY_SESSION_TOKEN" => "env-token"})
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
      before = Time.utc.to_unix_ms
      galaxy_here(["session", "move", OTHER, "--last", "--force", "--as", "lead"], {"GALAXY_SOCKET_PATH" => fake.path})
      # A command run inside the spec process has the specs' longer limit too.
      fake.requests.first["accept_by_ms"].as_i64.should be >= before + 60_000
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
      code, stdout, err = galaxy_status_here(["session", "move", OTHER, "--first"], {"GALAXY_SOCKET_PATH" => fake.path})
      code.should eq(4)
      stdout.should eq("")
      err.should eq("Error: #{refusal}\n")
    ensure
      fake.try(&.close)
    end

    it "exits 5 while the user is dragging" do
      fake = FakeSidebar.new(%({"ok":false,"error":"The user is dragging in the sidebar; try again in a moment","error_type":"sidebar_busy"}))
      refusal = move_refusal([SESSION, "--first", "--token", "t"], {"GALAXY_SOCKET_PATH" => fake.path})
      refusal.exit_code.should eq(5)
      refusal.message.to_s.should contain("try again in a moment")
    ensure
      fake.try(&.close)
    end

    it "refuses a missing, doubled or contradictory place before asking Galaxy" do
      fake = FakeSidebar.new
      env = {"GALAXY_SOCKET_PATH" => fake.path}
      refused = ->(args : Array(String)) { move_refusal(args, env).message.to_s }
      refused.call([SESSION, "--token", "t"]).should contain("move needs a place")
      refused.call([SESSION, "--first", "--last"]).should contain("--first or --last, not both")
      refused.call([SESSION, "--under", MARKER, "--after", OTHER]).should contain("--under or --after, not both")
      refused.call([SESSION, "--after", OTHER, "--first"]).should contain("--after places it already")
      refused.call(["--first"]).should contain("move needs a session id")
      fake.requests.should be_empty
    ensure
      fake.try(&.close)
    end

    it "refuses a short id that names nothing of its kind" do
      fake = FakeSidebar.new
      env = {"GALAXY_SOCKET_PATH" => fake.path}
      refusal = move_refusal(["DEF00000", "--first"], env)
      refusal.exit_code.should eq(1)
      refusal.message.to_s.should contain("no session's id starts or ends with 'DEF00000'")
      refusal = move_refusal([SESSION, "--under", "ABC00000"], env)
      refusal.exit_code.should eq(1)
      refusal.message.to_s.should contain("--under: no marker's id starts or ends with 'ABC00000'")
    ensure
      fake.try(&.close)
    end
  end

  describe "session new --under" do
    it "files the new session under the marker" do
      fake = FakeSidebar.new(%({"ok":true,"id":"#{SESSION}","token":"t0k","marker_id":"#{MARKER}"}))
      stdout, _ = galaxy_here(["session", "new", "--as", "lead", "--dir", "/tmp", "--under", "DEF000", "--no-wait"],
        {"GALAXY_SOCKET_PATH" => fake.path})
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
      galaxy_here(["marker", "new", "--as", "lead", "--emoji", "🔍"], {"GALAXY_SOCKET_PATH" => fake.path})
      fake.detail("sidebar.marker.create")["placement"]?.should be_nil
    ensure
      fake.try(&.close)
    end

    it "new needs a maker and a name or an emoji, and takes no --under" do
      galaxy_status_here(["marker", "new", "--name", "x"])[2].should contain("marker new needs --as OWNER")
      galaxy_status_here(["marker", "new", "--as", "lead", "--name", "  "])[2].should contain("marker new needs --name or --emoji")
      galaxy_status_here(["marker", "new", "--as", "lead", "--name", "x", "--under", MARKER])[2].should contain("unknown flag '--under' for marker new")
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
      galaxy_status_here(["marker", "rename", MARKER, "--token", "t"])[2].should contain("marker rename needs --name or --emoji")
    end

    it "move sends the place; it needs one, and takes no --under" do
      fake = FakeSidebar.new
      code, _, _ = galaxy(["marker", "move", MARKER, "--first", "--force"], {"GALAXY_SOCKET_PATH" => fake.path})
      code.should eq(0)
      detail = fake.detail("sidebar.marker.move")
      detail["placement"].should eq(JSON.parse(%({"at":"first"})))
      detail["force"].as_bool.should be_true
      galaxy_status_here(["marker", "move", MARKER])[2].should contain("marker move needs a place")
      galaxy_status_here(["marker", "move", MARKER, "--under", MARKER])[2].should contain("unknown flag '--under' for marker move")
    ensure
      fake.try(&.close)
    end

    it "remove sends the marker, resolving a short id among markers only" do
      fake = FakeSidebar.new(%({"ok":true,"id":"#{MARKER}","removed":true,"sessions":["#{SESSION}"],"now_under":null,"forced":false}))
      code, stdout, _ = galaxy(["marker", "remove", "def000", "--token", "m-tok"], {"GALAXY_SOCKET_PATH" => fake.path})
      code.should eq(0)
      fake.detail("sidebar.marker.remove")["id"].as_s.should eq(MARKER)
      JSON.parse(stdout)["sessions"].as_a.map(&.as_s).should eq([SESSION])
      galaxy_status_here(["marker", "remove", "ABC000"], {"GALAXY_SOCKET_PATH" => fake.path})[2]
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
      code, _, err = galaxy_status_here(["marker", "explode"])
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

      code, stdout, _ = galaxy_status_here(["session", "wait", "sidebar", "--events", "sidebar:*", "--timeout", "60"],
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
      code, _, err = galaxy_status_here(["session", "watch", "sidebar", "--after", "3"])
      code.should eq(1)
      err.should contain("--after doesn't apply to the sidebar")
    end
  end

  # The connection lines are the layout's alone.
  {"sidebar" => "sidebar", "a session" => SESSION}.each do |kind, name|
    it "watch of #{kind} prints only Galaxy's lines through a lost connection" do
      watch = MadeUpWatch.new.listen
      run = PipedGalaxy.new(["session", "watch", name], watch)
      sent = ["first", "second"].map do |type|
        %({"v":1,"event_id":null,"type":"#{type}","session_id":"#{name}","occurred_at":"x"})
      end
      sent.each do |line|
        client = watch.subscribed(name)
        client.puts line
        run.line.should eq(line)
        client.close
      end
      watch.refuse
      run.finish.should eq({1, "", "Error: no more\n"})
    ensure
      run.try(&.stop)
      watch.try(&.close)
    end
  end

  describe "watch layout" do
    it "prints each line as it comes: connected, changed, disconnected, and again once back" do
      watch = MadeUpWatch.new.listen
      run = PipedGalaxy.new(["session", "watch", "layout"], watch)
      2.times do
        client, subscribe = watch.accept
        subscribe.should eq(%({"v":1,"subscribe":"layout"}))
        client.puts %({"v":1,"subscribed":"layout"})
        run.line.should match(own_line("connected"))
        client.puts CHANGED
        run.line.should eq(CHANGED)
        client.close
        run.line.should match(own_line("disconnected"))
      end
    ensure
      run.try(&.stop)
      watch.try(&.close)
    end

    it "prints nothing while Galaxy is closed, says it's retrying, and connects once it opens" do
      watch = MadeUpWatch.new
      run = PipedGalaxy.new(["session", "watch", "layout"], watch)
      run.errors.gets.should eq("galaxy session watch: Galaxy is not reachable at #{watch.path}, retrying")
      watch.listen
      watch.subscribed
      run.line.should match(own_line("connected"))
    ensure
      run.try(&.stop)
      watch.try(&.close)
    end

    it "ends with 0 when its reader has gone, found while printing layout:connected" do
      watch = MadeUpWatch.new.listen
      run = PipedGalaxy.new(["session", "watch", "layout"], watch)
      client, _ = watch.accept
      run.output.close
      client.puts %({"v":1,"subscribed":"layout"})
      code, _, complaints = run.finish
      code.should eq(0)
      complaints.should eq("")
    ensure
      run.try(&.stop)
      watch.try(&.close)
    end

    # The example above has the program exit 0 on this outcome.
    {"changed", "disconnected"}.each do |state|
      it "ends its run when its reader has gone, found while printing layout:#{state}" do
        watch = MadeUpWatch.new.listen
        reader, writer = IO.pipe
        reader.read_timeout = LIMIT
        ended = Channel(Galaxy::WatchClient::Outcome).new(1)
        spawn { ended.send(layout_client(watch, writer).run) }
        client, _ = watch.accept
        client.puts %({"v":1,"subscribed":"layout"})
        (reader.gets || "").should match(own_line("connected"))
        reader.close
        state == "changed" ? client.puts(CHANGED) : client.close
        ended.receive.should eq(Galaxy::WatchClient::Outcome::OutputClosed)
      ensure
        writer.try(&.close) rescue nil
        client.try(&.close)
        watch.try(&.close)
      end
    end

    it "filters all three types with --events" do
      # The program shows --events reaching this stream, and the client it runs,
      # asked directly, what else a filter lets through.
      watched_types("layout:connected,layout:disconnected").should eq(
        ["layout:connected", "layout:disconnected", "layout:connected", "layout:disconnected"])
      client_types("layout:changed").should eq(["layout:changed", "layout:changed"])
      client_types("layout:*").size.should eq(6)
      client_types("lock:*").should be_empty
    end

    it "refuses --after, since the layout has no timeline" do
      ["watch", "wait"].each do |command|
        code, stdout, err = galaxy_status_here(["session", command, "layout", "--after", "3"])
        code.should eq(1)
        stdout.should eq("")
        err.should eq("Error: --after doesn't apply to the layout, which has no timeline\n")
      end
    end

    # What a Galaxy from before this stream answers to any name it doesn't know.
    it "ends with 1 and an Error: line when Galaxy refuses the stream" do
      refusal = %(expected {"v":1,"subscribe":"<session id>"})
      watch = MadeUpWatch.new.listen
      run = PipedGalaxy.new(["session", "watch", "layout"], watch)
      watch.refuse(refusal)
      run.finish.should eq({1, "", "Error: #{refusal}\n"})
    ensure
      run.try(&.stop)
      watch.try(&.close)
    end
  end

  describe "wait layout" do
    it "ends on the first layout:changed, never printing or ending on a connection line" do
      watch = MadeUpWatch.new.listen
      spawn do
        watch.subscribed.close
        watch.subscribed.puts CHANGED
      end
      galaxy_status_here(
        ["session", "wait", "layout", "--events", "layout:connected,layout:disconnected,layout:changed", "--timeout", "60"],
        {"GALAXY_WATCH_SOCKET_PATH" => watch.path},
      ).should eq({0, "#{CHANGED}\n", ""})
    ensure
      watch.try(&.close)
    end

    it "exits 2 on --timeout, having printed nothing" do
      watch = MadeUpWatch.new.listen
      spawn do
        client, _ = watch.accept
        # A spec stalled past the timeout finds the command gone: no one to tell.
        client.puts %({"v":1,"subscribed":"layout"}) rescue nil
      end
      galaxy_status_here(["session", "wait", "layout", "--timeout", "2"],
        {"GALAXY_WATCH_SOCKET_PATH" => watch.path}).should eq({2, "", ""})
    ensure
      watch.try(&.close)
    end
  end
end
