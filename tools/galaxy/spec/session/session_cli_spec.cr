require "../spec_helper"
require "socket"

# Stands in for galaxy.sock: answers each request envelope with `reply`
# (given the parsed envelope), and keeps every envelope it was sent.
private class FakeGalaxy
  getter path : String
  getter requests = [] of JSON::Any

  def initialize(&reply : JSON::Any -> String)
    @path = "/tmp/gxr-#{Random.rand(1_000_000)}.sock"
    @server = UNIXServer.new(@path)
    server = @server
    requests = @requests
    spawn do
      while client = server.accept?
        if raw = client.gets
          envelope = JSON.parse(raw)
          requests << envelope
          client.puts reply.call(envelope)
        end
        client.close rescue nil
      end
    end
  end

  def close
    @server.close rescue nil
  end
end

# The built program. One run of each `session` command, and one refusal, show
# what only a program can; the rest ask galaxy_status_here, in this process.
private def galaxy(args : Array(String), env = {} of String => String) : {Int32, String, String}
  out_io = IO::Memory.new
  err_io = IO::Memory.new
  base = {"HOME" => ENV["HOME"], "PATH" => ENV["PATH"], "GALAXY_DIR" => SPEC_GALAXY_DIR.to_s,
          "CLAUDE_PERSONA_DIR" => SPEC_FIXTURES.to_s}
  status = Process.run(galaxy_binary, args: args, output: out_io, error: err_io,
    env: base.merge(SPEC_SOCKET_LIMIT).merge(env), clear_env: true)
  {status.exit_code, out_io.to_s, err_io.to_s}
end

private def detail_of(fake : FakeGalaxy, index = 0) : JSON::Any
  fake.requests[index]["detail_data"]
end

# Stands in for galaxy-watch.sock: accepts every subscription and sends
# `lines`, then holds the connection open.
private class FakeWatch
  getter path : String

  def initialize(lines : Array(String))
    @path = "/tmp/gxw-cli-#{Random.rand(1_000_000)}.sock"
    @server = UNIXServer.new(@path)
    server = @server
    spawn do
      while client = server.accept?
        c = client
        spawn do
          if raw = c.gets
            c.puts({"v" => 1, "subscribed" => JSON.parse(raw)["subscribe"]}.to_json)
            lines.each { |l| c.puts l }
            sleep 5.seconds
          end
          c.close rescue nil
        end
      end
    end
  end

  def close
    @server.close rescue nil
  end
end

private def fake_watch(lines : Array(String)) : FakeWatch
  FakeWatch.new(lines)
end

private TIMELINE_STAND_IN = <<-'SH'
  [ -z "$STAND_IN_LOG" ] || echo "$*" >> "$STAND_IN_LOG"
  after=0
  reverse=no
  while [ $# -gt 0 ]; do
    case "$1" in
      --after-id) after=$2; shift ;;
      --reverse) reverse=yes ;;
    esac
    shift
  done
  if [ "$reverse" = no ] && [ "$after" -ge 20 ]; then
    printf '{"events":[%s]}\n' "$STAND_IN_LATER"
  else
    printf '{"events":[%s]}\n' "$STAND_IN_ROW"
  fi
  SH

# The env that answers galaxy with a galaxy-timeline stand-in. `row` answers the
# newest-row lookup and every list; `after_20`, when given, answers lists that
# start at event 20 or later. `log` gets the words of each run.
private def fake_timeline(row : String, after_20 : String? = nil, log : String? = nil) : Hash(String, String)
  script = stand_in("session/galaxy-timeline", TIMELINE_STAND_IN)
  env = {"GALAXY_TIMELINE_BIN" => script, "STAND_IN_ROW" => row, "STAND_IN_LATER" => after_20 || row}
  log.try { |path| env["STAND_IN_LOG"] = path }
  env
end

# Puts that stand-in where Galaxy itself looks, for a command run inside the spec
# process, which does, having read that path as the process started.
private def with_timeline_here(&)
  bin = Galaxy::TIMELINE_BIN
  raise "Refusing to write #{bin}" unless bin.to_s.starts_with?(SPEC_GALAXY_DIR.to_s)
  write_stand_in(bin, TIMELINE_STAND_IN)
  begin
    yield
  ensure
    File.delete?(bin)
  end
end

# Hides the processes above the caller, each of which `whoami` asks `ps` about.
private module SpecParents
  class_property? hidden = false
end

module Galaxy::SelfLocator
  def self.process_info(pid : Int64) : {Int64, String}?
    SpecParents.hidden? ? nil : previous_def
  end
end

# A galaxy-ledger stand-in that knows one session, STAND_IN_SESSION, as 43.
private def fake_ledger : String
  stand_in("session/galaxy-ledger", <<-'SH')
    [ "$2" = "--session" ] && [ "$3" = "$STAND_IN_SESSION" ] && { echo 43; exit 0; }
    exit 1
    SH
end

describe "galaxy session" do
  it "prints usage for help" do
    code, stdout, _ = galaxy(["session", "help"])
    code.should eq(0)
    stdout.should contain("galaxy session new --as OWNER")
    stdout.should contain("SEND FILE")
  end

  it "tells a driver to wait for session:exited, not session:ended, before dismissing" do
    stdout = Galaxy::SessionCLI.help
    stdout.should contain("galaxy session wait <id> --events session:exited")
    stdout.should contain("not\n  session:ended")
  end

  it "documents waiting agents and that a restart kills their work" do
    stdout = Galaxy::SessionCLI.help
    stdout.should contain("waiting_agents")
    stdout.should contain(%([{"agent": "<agent id>", "task": "Wait until make check exits",))
    stdout.should contain("running_agents counts waiting agents too")
    stdout.should contain("A restart of Galaxy kills\n  waiting work as well")
  end

  it "tells a driver to read before resending unconfirmed input, under a new id" do
    stdout = Galaxy::SessionCLI.help
    stdout.should contain(%(session.input:unconfirmed\n  with {"input_id","sent_event_id"}))
    stdout.should contain("galaxy session read <id> --after <sent_event_id>")
    stdout.should contain("send it again under a new\n  id")
    stdout.should contain("A turn whose user_message names")
    stdout.should contain("turn:completed, turn:failed\n  or turn:continued names it in follow_up_messages")
    stdout.should contain("A message in neither\n  may still have been received")
  end

  it "documents that input is typed once, and confirmed if its sign comes late" do
    stdout = Galaxy::SessionCLI.help
    stdout.should contain("types the\n  pointer in once")
    stdout.should contain("With no sign of that in about 19 seconds it records")
    stdout.should contain("never types it again by itself")
    stdout.should contain("session.input:confirmed is recorded, with the same two fields")
    stdout.should contain(%(with exit 1 and "input <input_id> was already taken; there is nothing\n  to discard"))
    stdout.should_not contain("three tries")
  end

  it "documents the event for a reset not typed, and both fates of the inbox" do
    stdout = Galaxy::SessionCLI.help
    stdout.should contain(%(session:reset-failed with {"command", "reason":\n  "nothing_drawn", "inbox"}.))
    stdout.should contain("before it types /clear or /compact")
    stdout.should contain(%("released": the session is locked))
    stdout.should contain(%("held": it isn't, so the queue waits until the command is run))
    stdout.should contain("A held session that you lock again stays held until it is stopped and\n  resumed.")
  end

  it "says new and resume both refuse an untrusted start folder, and what counts as trusted" do
    stdout = Galaxy::SessionCLI.help
    stdout.should contain("`new` and `resume`\nrefuse a start folder (--dir) Claude Code hasn't trusted")
    stdout.should contain("by a trusted folder above it but below ~,\nunless it holds .mcp.json or .claude/settings*.json.")
    stdout.should contain("and as new is when its start\n  folder isn't trusted.")
  end

  describe "new" do
    it "sends session.create with the absolute directory and prints the reply" do
      fake = FakeGalaxy.new { |_e| %({"ok":true,"id":"ABC00000-0000-4000-8000-000000000ABC","token":"t0k","name":"Worker","owner":"Atlas lead"}) }
      before = Time.utc.to_unix_ms
      code, stdout, err = galaxy(
        ["session", "new", "--as", "Atlas lead", "--dir", "/tmp", "--name", "Worker", "--no-wait"],
        {"GALAXY_SOCKET_PATH" => fake.path})

      err.should eq("")
      code.should eq(0)
      JSON.parse(stdout).should eq(JSON.parse(%({"id":"ABC00000-0000-4000-8000-000000000ABC","token":"t0k","name":"Worker","owner":"Atlas lead"})))
      envelope = fake.requests.first
      # The specs' longer limit reaches the program.
      envelope["accept_by_ms"].as_i64.should be >= before + 60_000
      envelope["event"].as_s.should eq("session.create")
      envelope["ledger_session_id"].as_i64.should eq(0)
      envelope["v"].as_i.should eq(1)
      detail = envelope["detail_data"]
      detail["owner"].as_s.should eq("Atlas lead")
      detail["directory"].as_s.should eq("/tmp")
      detail["name"].as_s.should eq("Worker")
      detail["persona"]?.should be_nil
    ensure
      fake.try(&.close)
    end

    it "passes a persona that exists" do
      fake = FakeGalaxy.new { |_e| %({"ok":true,"id":"ABC00000-0000-4000-8000-000000000ABC","token":"t"}) }
      galaxy_here(["session", "new", "--as", "L", "--dir", "/tmp", "--persona", "test-basic", "--no-wait"],
        {"GALAXY_SOCKET_PATH" => fake.path})
      detail_of(fake)["persona"].as_s.should eq("test-basic")
    ensure
      fake.try(&.close)
    end

    it "passes --settings as the JSON text it was given" do
      fake = FakeGalaxy.new { |_e| %({"ok":true,"id":"ABC00000-0000-4000-8000-000000000ABC","token":"t"}) }
      settings = %({"enableArtifact": false, "permissions": {"deny": ["Artifact"]}})
      _, err = galaxy_here(["session", "new", "--as", "L", "--dir", "/tmp", "--settings", settings, "--no-wait"],
        {"GALAXY_SOCKET_PATH" => fake.path})
      err.should eq("")
      detail_of(fake)["settings"].as_s.should eq(settings)
    ensure
      fake.try(&.close)
    end

    it "sends no settings when --settings is not given" do
      fake = FakeGalaxy.new { |_e| %({"ok":true,"id":"ABC00000-0000-4000-8000-000000000ABC","token":"t"}) }
      galaxy_here(["session", "new", "--as", "L", "--dir", "/tmp", "--no-wait"], {"GALAXY_SOCKET_PATH" => fake.path})
      detail_of(fake)["settings"]?.should be_nil
    ensure
      fake.try(&.close)
    end

    it "refuses --settings that is not a JSON object, exiting 1 before asking Galaxy" do
      fake = FakeGalaxy.new { |_e| %({"ok":true,"id":"ABC00000-0000-4000-8000-000000000ABC","token":"t"}) }
      ["not json", "", "[1]", %("text"), "42", "null", %({"a":)].each do |bad|
        code, stdout, err = galaxy_status_here(["session", "new", "--as", "L", "--dir", "/tmp", "--settings", bad, "--no-wait"],
          {"GALAXY_SOCKET_PATH" => fake.path})
        code.should eq(1)
        stdout.should eq("")
        err.should eq("Error: --settings needs a JSON object\n")
      end
      fake.requests.should be_empty
    ensure
      fake.try(&.close)
    end

    it "documents --settings in its help" do
      stdout = Galaxy::SessionCLI.help
      stdout.should contain("[--settings JSON]")
      stdout.should contain("SETTINGS:")
      _, new_help, _ = galaxy_status_here(["session", "new", "--help"])
      new_help.should contain("--settings=JSON")
    end

    it "reports Galaxy refusing a folder Claude Code has not trusted" do
      fake = FakeGalaxy.new do |_e|
        %({"ok":false,"error":"Claude Code has not trusted /tmp: trust it first (open claude there once and accept the dialog) or use a folder it already trusts"})
      end
      code, stdout, err = galaxy_status_here(["session", "new", "--as", "L", "--dir", "/tmp"], {"GALAXY_SOCKET_PATH" => fake.path})

      code.should eq(1)
      stdout.should eq("")
      err.should contain("Claude Code has not trusted /tmp")
    ensure
      fake.try(&.close)
    end

    it "refuses a missing owner, directory or persona before asking Galaxy" do
      galaxy_status_here(["session", "new", "--dir", "/tmp"])[2].should contain("--as OWNER is required")
      galaxy_status_here(["session", "new", "--as", "L", "--dir", "/nonexistent-#{Random.rand(1000)}"])[2].should contain("no such directory")
      galaxy_status_here(["session", "new", "--as", "L", "--dir", "/tmp", "--persona", "nope"])[2].should contain("no persona named 'nope'")
    end
  end

  describe "whoami" do
    it "asks Galaxy which open session holds the caller's ledger session, and prints it" do
      fake = FakeGalaxy.new { |_e| %({"ok":true,"session":{"id":"ABC00000-0000-4000-8000-000000000ABC","name":"galaxy: fixes","owner":null}}) }

      code, stdout, _ = galaxy(["session", "whoami"],
        {"GALAXY_SOCKET_PATH" => fake.path, "GALAXY_LEDGER_BIN" => fake_ledger,
         "CLAUDE_CLI_SESSION_ID" => "whoami-env", "STAND_IN_SESSION" => "whoami-env"})

      code.should eq(0)
      fake.requests.first["event"].as_s.should eq("session.whoami")
      detail_of(fake)["ledger_session_ids"].as_a.map(&.as_i64).should eq([43_i64])
      JSON.parse(stdout)["name"].as_s.should eq("galaxy: fixes")
    ensure
      fake.try(&.close)
    end

    it "fails without asking Galaxy when nothing places the caller in a session" do
      fake = FakeGalaxy.new { |_e| %({"ok":true}) }

      SpecParents.hidden = true
      code, _, err = galaxy_status_here(["session", "whoami"],
        {"GALAXY_SOCKET_PATH" => fake.path, "CLAUDE_CLI_SESSION_ID" => ""})

      code.should eq(1)
      err.should contain("not running inside a Claude Code session the ledger knows")
      fake.requests.should be_empty
    ensure
      SpecParents.hidden = false
      fake.try(&.close)
    end
  end

  describe "short ids" do
    ids = %w[93190F71-2808-466D-9A12-A5C9DF2862B7 93190F71-1111-466D-9A12-A5C9AAAAAAAA 0FF59511-E0B8-4DD2-9104-6257BE1CF3A3]
    list = %({"ok":true,"sessions":[#{ids.map { |i| %({"id":"#{i}"}) }.join(",")}]})
    galaxy_with_list = ->(fake_status : String) do
      FakeGalaxy.new { |e| e["event"].as_s == "session.list" ? list : fake_status }
    end

    it "resolves a tail, in any case, then asks with the full id" do
      fake = galaxy_with_list.call(%({"ok":true,"session":{"id":"x"}}))
      galaxy_here(["session", "status", "df2862b7"], {"GALAXY_SOCKET_PATH" => fake.path})
      fake.requests.map(&.["event"].as_s).should eq(["session.list", "session.status"])
      fake.requests[0]["detail_data"]["include_dismissed"].as_bool.should be_true
      detail_of(fake, 1)["id"].as_s.should eq("93190F71-2808-466D-9A12-A5C9DF2862B7")
    ensure
      fake.try(&.close)
    end

    it "resolves a head for a token command" do
      fake = galaxy_with_list.call(%({"ok":true,"id":"x","name":"n"}))
      galaxy_here(["session", "rename", "0FF595", "--token", "t", "--name", "n"],
        {"GALAXY_SOCKET_PATH" => fake.path})
      detail_of(fake, 1)["id"].as_s.should eq("0FF59511-E0B8-4DD2-9104-6257BE1CF3A3")
    ensure
      fake.try(&.close)
    end

    it "refuses an id that matches more than one session, naming them" do
      fake = galaxy_with_list.call(%({"ok":true}))
      code, _, err = galaxy_status_here(["session", "status", "93190F71"], {"GALAXY_SOCKET_PATH" => fake.path})
      code.should eq(1)
      err.should contain("'93190F71' matches 2 sessions")
      err.should contain("93190F71-2808-466D-9A12-A5C9DF2862B7")
      fake.requests.size.should eq(1)
    ensure
      fake.try(&.close)
    end

    it "refuses an id matching nothing, or too short to try" do
      fake = galaxy_with_list.call(%({"ok":true}))
      code, _, err = galaxy_status_here(["session", "watch", "ABCDEF12"], {"GALAXY_SOCKET_PATH" => fake.path})
      code.should eq(1)
      err.should contain("no driven session's id starts or ends with 'ABCDEF12'")
      code, _, err = galaxy_status_here(["session", "status", "DF286"], {"GALAXY_SOCKET_PATH" => fake.path})
      code.should eq(1)
      err.should contain("at least 6 characters")
      fake.requests.size.should eq(1)
    ensure
      fake.try(&.close)
    end

    it "sends a full id as given, without a lookup" do
      fake = galaxy_with_list.call(%({"ok":true,"session":{"id":"x"}}))
      galaxy_here(["session", "status", ids[2]], {"GALAXY_SOCKET_PATH" => fake.path})
      fake.requests.map(&.["event"].as_s).should eq(["session.status"])
    ensure
      fake.try(&.close)
    end
  end

  describe "token commands" do
    it "sends the id and token, from the flag or the environment" do
      fake = FakeGalaxy.new { |e| %({"ok":true,"id":"ABC00000-0000-4000-8000-000000000ABC","locked":#{e["event"].as_s == "session.lock"}}) }
      code, stdout, _ = galaxy(["session", "lock", "ABC00000-0000-4000-8000-000000000ABC", "--token", "flag-token"], {"GALAXY_SOCKET_PATH" => fake.path})
      code.should eq(0)
      JSON.parse(stdout)["locked"].as_bool.should be_true

      galaxy(["session", "release", "ABC00000-0000-4000-8000-000000000ABC"], {"GALAXY_SOCKET_PATH" => fake.path, "GALAXY_SESSION_TOKEN" => "env-token"})

      fake.requests.map(&.["event"].as_s).should eq(["session.lock", "session.release"])
      detail_of(fake, 0)["token"].as_s.should eq("flag-token")
      detail_of(fake, 1)["token"].as_s.should eq("env-token")
      detail_of(fake, 1)["id"].as_s.should eq("ABC00000-0000-4000-8000-000000000ABC")
    ensure
      fake.try(&.close)
    end

    it "sends stop_holder for resume and prints the acceptance" do
      fake = FakeGalaxy.new { |_e| %({"ok":true,"id":"ABC00000-0000-4000-8000-000000000ABC","accepted":true}) }
      code, stdout, _ = galaxy(["session", "resume", "ABC00000-0000-4000-8000-000000000ABC", "--token", "t", "--stop-holder", "--no-wait"], {"GALAXY_SOCKET_PATH" => fake.path})
      galaxy_here(["session", "resume", "ABC00000-0000-4000-8000-000000000ABC", "--token", "t", "--no-wait"], {"GALAXY_SOCKET_PATH" => fake.path})
      code.should eq(0)
      JSON.parse(stdout)["accepted"].as_bool.should be_true
      detail_of(fake, 0)["stop_holder"].as_bool.should be_true
      detail_of(fake, 1)["stop_holder"].as_bool.should be_false
    ensure
      fake.try(&.close)
    end

    it "sends a rename with the trimmed name and prints the reply" do
      fake = FakeGalaxy.new { |_e| %({"ok":true,"id":"ABC00000-0000-4000-8000-000000000ABC","name":"Step 3: review 🔍"}) }
      code, stdout, _ = galaxy(["session", "rename", "ABC00000-0000-4000-8000-000000000ABC", "--token", "t", "--name", "  Step 3: review 🔍 "],
        {"GALAXY_SOCKET_PATH" => fake.path})
      code.should eq(0)
      fake.requests.first["event"].as_s.should eq("session.rename")
      detail_of(fake)["name"].as_s.should eq("Step 3: review 🔍")
      detail_of(fake)["token"].as_s.should eq("t")
      JSON.parse(stdout).should eq(JSON.parse(%({"id":"ABC00000-0000-4000-8000-000000000ABC","name":"Step 3: review 🔍"})))
    ensure
      fake.try(&.close)
    end

    it "refuses a rename with no name before asking Galaxy" do
      code, _, err = galaxy_status_here(["session", "rename", "ABC00000-0000-4000-8000-000000000ABC", "--token", "t", "--name", "   "])
      code.should eq(1)
      err.should contain("rename needs --name")
      code, _, err = galaxy_status_here(["session", "rename", "ABC00000-0000-4000-8000-000000000ABC", "--name", "x"])
      code.should eq(1)
      err.should contain("rename needs --token")
    end

    it "needs a token" do
      code, _, err = galaxy(["session", "clear", "ABC00000-0000-4000-8000-000000000ABC"])
      code.should eq(1)
      err.should contain("clear needs --token")
    end

    it "reports Galaxy's refusal on stderr with exit 1" do
      fake = FakeGalaxy.new { |_e| %({"ok":false,"error":"held by pid 4242 (interactive)","holder_pid":4242}) }
      code, stdout, err = galaxy(["session", "resume", "ABC00000-0000-4000-8000-000000000ABC", "--token", "t"], {"GALAXY_SOCKET_PATH" => fake.path})
      code.should eq(1)
      stdout.should eq("")
      err.should eq("Error: held by pid 4242 (interactive)\n")
    ensure
      fake.try(&.close)
    end

    it "says so when Galaxy is not running" do
      code, _, err = galaxy(["session", "stop", "ABC00000-0000-4000-8000-000000000ABC", "--token", "t"],
        {"GALAXY_SOCKET_PATH" => "/tmp/gxr-missing-#{Random.rand(1_000_000)}.sock"})
      code.should eq(1)
      err.should contain("Galaxy isn't running")
    end
  end

  describe "send" do
    it "validates the file and sends the parsed input with its id" do
      fake = FakeGalaxy.new { |_e| %({"ok":true,"id":"ABC00000-0000-4000-8000-000000000ABC","input_id":"lead-7","duplicate":false}) }
      file = File.tempfile("input", ".json") do |f|
        f.print %({"id":"lead-7","summary":"Two","notes":[{"quote":"a line","note":"a reply"}]})
      end
      code, stdout, err = galaxy(["session", "send", "ABC00000-0000-4000-8000-000000000ABC", "--token", "t", file.path], {"GALAXY_SOCKET_PATH" => fake.path})

      err.should eq("")
      code.should eq(0)
      JSON.parse(stdout).should eq(JSON.parse(%({"id":"ABC00000-0000-4000-8000-000000000ABC","input_id":"lead-7","duplicate":false})))
      input = detail_of(fake)["input"]
      input["id"].as_s.should eq("lead-7")
      input["summary"].as_s.should eq("Two")
      input["notes"][0]["quote"].as_s.should eq("a line")
    ensure
      fake.try(&.close)
      file.try(&.delete)
    end

    it "treats a resend Galaxy already accepted as success" do
      fake = FakeGalaxy.new { |_e| %({"ok":true,"id":"ABC00000-0000-4000-8000-000000000ABC","input_id":"lead-7","duplicate":true}) }
      file = File.tempfile("input", ".json") { |f| f.print %({"id":"lead-7","message":"again"}) }
      stdout, _ = galaxy_here(["session", "send", "ABC00000-0000-4000-8000-000000000ABC", "--token", "t", file.path], {"GALAXY_SOCKET_PATH" => fake.path})

      JSON.parse(stdout)["duplicate"].as_bool.should be_true
    ensure
      fake.try(&.close)
      file.try(&.delete)
    end

    it "fails when the id was already used for different content" do
      fake = FakeGalaxy.new { |_e| %({"ok":false,"error":"input id lead-7 was already used for different content"}) }
      file = File.tempfile("input", ".json") { |f| f.print %({"id":"lead-7","message":"changed"}) }
      code, stdout, err = galaxy_status_here(["session", "send", "ABC00000-0000-4000-8000-000000000ABC", "--token", "t", file.path], {"GALAXY_SOCKET_PATH" => fake.path})

      code.should eq(1)
      stdout.should eq("")
      err.should eq("Error: input id lead-7 was already used for different content\n")
    ensure
      fake.try(&.close)
      file.try(&.delete)
    end

    it "lists every problem in an invalid file without contacting Galaxy" do
      fake = FakeGalaxy.new { |_e| %({"ok":true}) }
      file = File.tempfile("input", ".json") { |f| f.print %({"mesage":"typo","notes":[{"note":"x"}]}) }
      code, _, err = galaxy_status_here(["session", "send", "ABC00000-0000-4000-8000-000000000ABC", "--token", "t", file.path], {"GALAXY_SOCKET_PATH" => fake.path})

      code.should eq(1)
      err.should contain("id: missing")
      err.should contain("mesage: unknown key")
      err.should contain("notes[0].quote: missing")
      err.should contain("Valid shapes:")
      fake.requests.should be_empty
    ensure
      fake.try(&.close)
      file.try(&.delete)
    end

    it "needs a file" do
      galaxy_status_here(["session", "send", "ABC00000-0000-4000-8000-000000000ABC", "--token", "t"])[2].should contain("send needs a JSON file")
    end
  end

  describe "discard" do
    it "sends the input id with the token, and prints the reply" do
      fake = FakeGalaxy.new { |_e| %({"ok":true,"id":"ABC00000-0000-4000-8000-000000000ABC","input_id":"lead-7"}) }
      code, stdout, err = galaxy(["session", "discard", "ABC00000-0000-4000-8000-000000000ABC", "--token", "t", "--input", "lead-7"],
        {"GALAXY_SOCKET_PATH" => fake.path})

      err.should eq("")
      code.should eq(0)
      fake.requests.map(&.["event"].as_s).should eq(["session.discard"])
      detail_of(fake).should eq(JSON.parse(%({"id":"ABC00000-0000-4000-8000-000000000ABC","token":"t","input_id":"lead-7"})))
      JSON.parse(stdout).should eq(JSON.parse(%({"id":"ABC00000-0000-4000-8000-000000000ABC","input_id":"lead-7"})))
    ensure
      fake.try(&.close)
    end

    it "takes the token from the environment" do
      fake = FakeGalaxy.new { |_e| %({"ok":true,"id":"ABC00000-0000-4000-8000-000000000ABC","input_id":"lead-7"}) }
      galaxy_here(["session", "discard", "ABC00000-0000-4000-8000-000000000ABC", "--input", "lead-7"],
        {"GALAXY_SOCKET_PATH" => fake.path, "GALAXY_SESSION_TOKEN" => "env-token"})
      detail_of(fake)["token"].as_s.should eq("env-token")
    ensure
      fake.try(&.close)
    end

    it "refuses a missing input id or token before asking Galaxy" do
      code, _, err = galaxy_status_here(["session", "discard", "ABC00000-0000-4000-8000-000000000ABC", "--token", "t"])
      code.should eq(1)
      err.should contain("discard needs --input")
      code, _, err = galaxy_status_here(["session", "discard", "ABC00000-0000-4000-8000-000000000ABC", "--token", "t", "--input", "  "])
      code.should eq(1)
      err.should contain("discard needs --input")
      code, _, err = galaxy_status_here(["session", "discard", "ABC00000-0000-4000-8000-000000000ABC", "--input", "lead-7"])
      code.should eq(1)
      err.should contain("discard needs --token")
    end

    it "reports Galaxy's refusal on stderr with exit 1" do
      refusal = "input lead-7 is still waiting to be delivered; only an unconfirmed message can be discarded"
      fake = FakeGalaxy.new { |_e| {"ok" => false, "error" => refusal}.to_json }
      code, stdout, err = galaxy_status_here(["session", "discard", "ABC00000-0000-4000-8000-000000000ABC", "--token", "t", "--input", "lead-7"],
        {"GALAXY_SOCKET_PATH" => fake.path})
      code.should eq(1)
      stdout.should eq("")
      err.should eq("Error: #{refusal}\n")
    ensure
      fake.try(&.close)
    end

    it "is documented with what it won't undo" do
      stdout = Galaxy::SessionCLI.help
      stdout.should contain("galaxy session discard <id> --token T --input INPUT_ID")
      stdout.should contain("It doesn't recall a message the session did take.")
    end
  end

  describe "status and list" do
    it "prints the session object" do
      fake = FakeGalaxy.new { |_e| %({"ok":true,"session":{"id":"ABC00000-0000-4000-8000-000000000ABC","owner":"L","locked":true,"ledger_session_id":830}}) }
      code, stdout, _ = galaxy(["session", "status", "ABC00000-0000-4000-8000-000000000ABC"], {"GALAXY_SOCKET_PATH" => fake.path})
      code.should eq(0)
      JSON.parse(stdout)["ledger_session_id"].as_i64.should eq(830)
    ensure
      fake.try(&.close)
    end

    it "lists with the owner filter, dismissed sessions included on request" do
      fake = FakeGalaxy.new { |_e| %({"ok":true,"sessions":[{"id":"ABC00000-0000-4000-8000-000000000ABC","dismissed":true}]}) }
      code, stdout, _ = galaxy(["session", "list", "--owner", "Atlas lead", "--include-dismissed"], {"GALAXY_SOCKET_PATH" => fake.path})
      galaxy_here(["session", "list"], {"GALAXY_SOCKET_PATH" => fake.path})
      code.should eq(0)
      JSON.parse(stdout)["sessions"][0]["dismissed"].as_bool.should be_true
      detail_of(fake)["owner"].as_s.should eq("Atlas lead")
      detail_of(fake)["include_dismissed"].as_bool.should be_true
      detail_of(fake, 1)["include_dismissed"].as_bool.should be_false
    ensure
      fake.try(&.close)
    end

    it "no longer accepts --include-closed" do
      code, _, err = galaxy_status_here(["session", "list", "--include-closed"])
      code.should eq(1)
      err.should contain("unknown flag '--include-closed'")
    end
  end

  describe "dismiss and restore" do
    it "sends the id and token and prints whether the session is dismissed" do
      fake = FakeGalaxy.new do |e|
        %({"ok":true,"id":"ABC00000-0000-4000-8000-000000000ABC","dismissed":#{e["event"].as_s == "session.dismiss"}})
      end
      code, stdout, _ = galaxy(["session", "dismiss", "ABC00000-0000-4000-8000-000000000ABC", "--token", "t"], {"GALAXY_SOCKET_PATH" => fake.path})
      code.should eq(0)
      JSON.parse(stdout).should eq(JSON.parse(%({"id":"ABC00000-0000-4000-8000-000000000ABC","dismissed":true})))

      code, stdout, _ = galaxy(["session", "restore", "ABC00000-0000-4000-8000-000000000ABC", "--token", "t"], {"GALAXY_SOCKET_PATH" => fake.path})
      code.should eq(0)
      JSON.parse(stdout).should eq(JSON.parse(%({"id":"ABC00000-0000-4000-8000-000000000ABC","dismissed":false})))

      fake.requests.map(&.["event"].as_s).should eq(["session.dismiss", "session.restore"])
      detail_of(fake, 0)["token"].as_s.should eq("t")
      detail_of(fake, 1)["id"].as_s.should eq("ABC00000-0000-4000-8000-000000000ABC")
    ensure
      fake.try(&.close)
    end

    it "reports a refusal to dismiss a running session" do
      fake = FakeGalaxy.new { |_e| %({"ok":false,"error":"session is running; stop it first"}) }
      code, _, err = galaxy_status_here(["session", "dismiss", "ABC00000-0000-4000-8000-000000000ABC", "--token", "t"], {"GALAXY_SOCKET_PATH" => fake.path})
      code.should eq(1)
      err.should eq("Error: session is running; stop it first\n")
    ensure
      fake.try(&.close)
    end

    it "needs a token" do
      galaxy_status_here(["session", "restore", "ABC00000-0000-4000-8000-000000000ABC"])[2].should contain("restore needs --token")
    end
  end

  describe "read" do
    it "reads the timeline after a cursor, details parsed" do
      args_log = "#{SPEC_GALAXY_DIR}/timeline-args-#{Random.rand(1_000_000)}"
      timeline = fake_timeline(%({"id":12,"event_type":"turn:completed","occurred_at":"2026-11-20 19:39:20","source":"galaxy-ledger","detail_data":"{\\"assistant_response\\":\\"done\\"}"}), log: args_log)

      code, stdout, err = galaxy(["session", "read", "ABC00000-0000-4000-8000-000000000ABC", "--after", "11", "--ledger-session-id", "830"],
        timeline)

      err.should eq("")
      code.should eq(0)
      event = JSON.parse(stdout)["events"][0]
      event["id"].as_i64.should eq(12)
      event["type"].as_s.should eq("turn:completed")
      event["occurred_at"].as_s.should eq("2026-11-20T19:39:20Z")
      event["detail"]["assistant_response"].as_s.should eq("done")
      File.read(args_log).should contain("--ledger-session-id 830 --after-id 11")
    end

    it "shows which message an unconfirmed input was" do
      row = %({"id":44,"event_type":"session.input:unconfirmed","occurred_at":"2026-12-08 22:59:24","source":"galaxy-app/driven","detail_data":"{\\"input_id\\":\\"lead-7\\",\\"sent_event_id\\":41}"})

      event = Galaxy::TimelineReader.readable(JSON.parse(row))

      event["type"].as_s.should eq("session.input:unconfirmed")
      event["detail"].should eq(JSON.parse(%({"input_id":"lead-7","sent_event_id":41})))
    end

    it "refuses a limit that is not a positive number" do
      code, _, err = galaxy_status_here(["session", "read", "ABC00000-0000-4000-8000-000000000ABC", "--limit", "0", "--ledger-session-id", "830"])
      code.should eq(1)
      err.should contain("--limit needs a positive number")
    end

    it "asks Galaxy for the ledger session, and prints nothing before there is one" do
      fake = FakeGalaxy.new { |_e| %({"ok":true,"session":{"id":"ABC00000-0000-4000-8000-000000000ABC","ledger_session_id":null}}) }
      stdout, _ = galaxy_here(["session", "read", "ABC00000-0000-4000-8000-000000000ABC"], {"GALAXY_SOCKET_PATH" => fake.path})
      JSON.parse(stdout)["events"].as_a.should be_empty
      fake.requests.first["event"].as_s.should eq("session.status")
    ensure
      fake.try(&.close)
    end
  end

  describe "waiting for input after new and resume" do
    it "new waits for session:input-ready and reports the opening turn" do
      fake = FakeGalaxy.new do |e|
        e["event"].as_s == "session.create" ? %({"ok":true,"id":"ABC00000-0000-4000-8000-000000000ABC","token":"t0k"}) : %({"ok":true,"session":{"id":"ABC00000-0000-4000-8000-000000000ABC","ledger_session_id":830}})
      end
      watch = fake_watch([%({"v":1,"event_id":20,"type":"session:input-ready","session_id":"ABC00000-0000-4000-8000-000000000ABC","occurred_at":"x"})])
      timeline = fake_timeline(%({"id":20,"event_type":"session:input-ready","occurred_at":"2026-11-21 16:50:59","source":"galaxy-app/driven","detail_data":"{\\"opening_event_id\\":18}"}))

      with_timeline_here do
        code, stdout, err = galaxy_status_here(["session", "new", "--as", "L", "--dir", "/tmp", "--timeout", "60"],
          timeline.merge({"GALAXY_SOCKET_PATH" => fake.path, "GALAXY_WATCH_SOCKET_PATH" => watch.path}))

        err.should eq("")
        code.should eq(0)
        JSON.parse(stdout).should eq(JSON.parse(%({"id":"ABC00000-0000-4000-8000-000000000ABC","token":"t0k","opening_event_id":18})))
      end
    ensure
      fake.try(&.close)
      watch.try(&.close)
    end

    it "new reports a quiet start as a null opening" do
      fake = FakeGalaxy.new do |e|
        e["event"].as_s == "session.create" ? %({"ok":true,"id":"ABC00000-0000-4000-8000-000000000ABC","token":"t0k"}) : %({"ok":true,"session":{"id":"ABC00000-0000-4000-8000-000000000ABC","ledger_session_id":830}})
      end
      watch = fake_watch([%({"v":1,"event_id":20,"type":"session:input-ready","session_id":"ABC00000-0000-4000-8000-000000000ABC","occurred_at":"x"})])
      timeline = fake_timeline(%({"id":20,"event_type":"session:input-ready","occurred_at":"2026-11-21 16:50:59","source":"galaxy-app/driven","detail_data":"{\\"opening_event_id\\":null}"}))

      with_timeline_here do
        stdout, _ = galaxy_here(["session", "new", "--as", "L", "--dir", "/tmp", "--timeout", "60"],
          timeline.merge({"GALAXY_SOCKET_PATH" => fake.path, "GALAXY_WATCH_SOCKET_PATH" => watch.path}))

        JSON.parse(stdout)["opening_event_id"].raw.should be_nil
      end
    ensure
      fake.try(&.close)
      watch.try(&.close)
    end

    it "new fails with the exit details if the session exits first, still printing the token" do
      fake = FakeGalaxy.new do |e|
        e["event"].as_s == "session.create" ? %({"ok":true,"id":"ABC00000-0000-4000-8000-000000000ABC","token":"t0k"}) : %({"ok":true,"session":{"id":"ABC00000-0000-4000-8000-000000000ABC","ledger_session_id":830}})
      end
      watch = fake_watch([%({"v":1,"event_id":21,"type":"session:exited","session_id":"ABC00000-0000-4000-8000-000000000ABC","occurred_at":"x"})])
      timeline = fake_timeline(%({"id":21,"event_type":"session:exited","occurred_at":"2026-11-21 16:50:59","source":"galaxy-app/driven","detail_data":"{\\"exit_code\\":1}"}))

      with_timeline_here do
        code, stdout, err = galaxy_status_here(["session", "new", "--as", "L", "--dir", "/tmp", "--timeout", "60"],
          timeline.merge({"GALAXY_SOCKET_PATH" => fake.path, "GALAXY_WATCH_SOCKET_PATH" => watch.path}))

        code.should eq(1)
        JSON.parse(stdout).should eq(JSON.parse(%({"id":"ABC00000-0000-4000-8000-000000000ABC","token":"t0k","input_ready":false})))
        err.should contain("exited before it was ready for input (exit code 1)")
      end
    ensure
      fake.try(&.close)
      watch.try(&.close)
    end

    it "new exits 2 when --timeout runs out, still printing the token" do
      fake = FakeGalaxy.new do |e|
        e["event"].as_s == "session.create" ? %({"ok":true,"id":"ABC00000-0000-4000-8000-000000000ABC","token":"t0k"}) : %({"ok":true,"session":{"id":"ABC00000-0000-4000-8000-000000000ABC","ledger_session_id":null}})
      end
      watch = fake_watch([] of String)

      code, stdout, _ = galaxy_status_here(["session", "new", "--as", "L", "--dir", "/tmp", "--timeout", "0.3"],
        {"GALAXY_SOCKET_PATH" => fake.path, "GALAXY_WATCH_SOCKET_PATH" => watch.path})

      code.should eq(2)
      JSON.parse(stdout)["token"].as_s.should eq("t0k")
    ensure
      fake.try(&.close)
      watch.try(&.close)
    end

    it "resume ignores input-ready rows from earlier launches" do
      fake = FakeGalaxy.new do |e|
        e["event"].as_s == "session.resume" ? %({"ok":true,"id":"ABC00000-0000-4000-8000-000000000ABC","accepted":true}) : %({"ok":true,"session":{"id":"ABC00000-0000-4000-8000-000000000ABC","ledger_session_id":830}})
      end
      watch = fake_watch([%({"v":1,"event_id":30,"type":"session:input-ready","session_id":"ABC00000-0000-4000-8000-000000000ABC","occurred_at":"x"})])
      # The newest row before the resume is an earlier launch's input-ready
      # (20); rows after it are this launch's (30, after its /galaxy:resume).
      timeline = fake_timeline(
        %({"id":20,"event_type":"session:input-ready","occurred_at":"2026-11-21 16:00:00","source":"galaxy-app/driven","detail_data":"{\\"opening_event_id\\":12}"}),
        after_20: %({"id":30,"event_type":"session:input-ready","occurred_at":"2026-11-21 17:00:00","source":"galaxy-app/driven","detail_data":"{\\"opening_event_id\\":28}"}))

      with_timeline_here do
        stdout, err = galaxy_here(["session", "resume", "ABC00000-0000-4000-8000-000000000ABC", "--token", "t", "--timeout", "60"],
          timeline.merge({"GALAXY_SOCKET_PATH" => fake.path, "GALAXY_WATCH_SOCKET_PATH" => watch.path}))

        err.should eq("")
        JSON.parse(stdout).should eq(JSON.parse(%({"id":"ABC00000-0000-4000-8000-000000000ABC","accepted":true,"opening_event_id":28})))
      end
    ensure
      fake.try(&.close)
      watch.try(&.close)
    end

    it "resume stops waiting with exit 6 when the resume started no turn" do
      fake = FakeGalaxy.new do |e|
        e["event"].as_s == "session.resume" ? %({"ok":true,"id":"ABC00000-0000-4000-8000-000000000ABC","accepted":true}) : %({"ok":true,"session":{"id":"ABC00000-0000-4000-8000-000000000ABC","ledger_session_id":830}})
      end
      watch = fake_watch([%({"v":1,"event_id":30,"type":"session:input-held","session_id":"ABC00000-0000-4000-8000-000000000ABC","occurred_at":"x"})])
      timeline = fake_timeline(
        %({"id":20,"event_type":"session:input-ready","occurred_at":"2026-11-21 16:00:00","source":"galaxy-app/driven","detail_data":"{\\"opening_event_id\\":12}"}),
        after_20: %({"id":30,"event_type":"session:input-held","occurred_at":"2026-12-08 17:02:11","source":"galaxy-app/driven","detail_data":"{\\"reason\\":\\"resume_started_no_turn\\",\\"submit_outcome\\":\\"unconfirmed\\"}"}))

      with_timeline_here do
        code, stdout, err = galaxy_status_here(["session", "resume", "ABC00000-0000-4000-8000-000000000ABC", "--token", "t", "--timeout", "60"],
          timeline.merge({"GALAXY_SOCKET_PATH" => fake.path, "GALAXY_WATCH_SOCKET_PATH" => watch.path}))

        code.should eq(6)
        JSON.parse(stdout).should eq(JSON.parse(%({"id":"ABC00000-0000-4000-8000-000000000ABC","accepted":true,"input_ready":false})))
        err.should contain("the resume started no turn")
        err.should contain("Galaxy holds its inbox until a turn starts or the user takes it over")
      end
    ensure
      fake.try(&.close)
      watch.try(&.close)
    end
  end

  describe "wait" do
    it "exits 2 on timeout" do
      watch = "/tmp/gxw-cli-#{Random.rand(1_000_000)}.sock"
      server = UNIXServer.new(watch)
      spawn do
        if client = server.accept?
          client.gets
          client.puts %({"v":1,"subscribed":"ABC00000-0000-4000-8000-000000000ABC"})
          sleep 2.seconds
          client.close rescue nil
        end
      end

      code, _, _ = galaxy_status_here(["session", "wait", "ABC00000-0000-4000-8000-000000000ABC", "--after", "0", "--timeout", "0.3"],
        {"GALAXY_WATCH_SOCKET_PATH" => watch, "GALAXY_SOCKET_PATH" => "/tmp/gxr-none-#{Random.rand(100000)}.sock"})
      code.should eq(2)
    ensure
      server.try(&.close)
    end

    it "exits 3 when the session is dismissed before its event" do
      watch = "/tmp/gxw-cli-#{Random.rand(1_000_000)}.sock"
      server = UNIXServer.new(watch)
      spawn do
        if client = server.accept?
          client.gets
          client.puts %({"v":1,"subscribed":"ABC00000-0000-4000-8000-000000000ABC"})
          client.puts %({"v":1,"event_id":null,"type":"session:dismissed","session_id":"ABC00000-0000-4000-8000-000000000ABC","occurred_at":"x","detail":{"initiated_by":"user"}})
          client.close rescue nil
        end
      end

      code, stdout, _ = galaxy_status_here(["session", "wait", "ABC00000-0000-4000-8000-000000000ABC", "--after", "0", "--events", "turn:*", "--timeout", "60"],
        {"GALAXY_WATCH_SOCKET_PATH" => watch, "GALAXY_SOCKET_PATH" => "/tmp/gxr-none-#{Random.rand(100000)}.sock"})
      code.should eq(3)
      stdout.should eq("")
    ensure
      server.try(&.close)
    end

    it "exits 0 printing the first matching event" do
      watch = "/tmp/gxw-cli-#{Random.rand(1_000_000)}.sock"
      server = UNIXServer.new(watch)
      spawn do
        if client = server.accept?
          client.gets
          client.puts %({"v":1,"subscribed":"ABC00000-0000-4000-8000-000000000ABC"})
          client.puts %({"v":1,"event_id":null,"type":"session.idle","session_id":"ABC00000-0000-4000-8000-000000000ABC","occurred_at":"x"})
          client.puts %({"v":1,"event_id":5,"type":"turn:completed","session_id":"ABC00000-0000-4000-8000-000000000ABC","occurred_at":"x"})
          sleep 2.seconds
          client.close rescue nil
        end
      end

      code, stdout, _ = galaxy(["session", "wait", "ABC00000-0000-4000-8000-000000000ABC", "--after", "0", "--events", "turn:*", "--timeout", "60"],
        {"GALAXY_WATCH_SOCKET_PATH" => watch, "GALAXY_SOCKET_PATH" => "/tmp/gxr-none-#{Random.rand(100000)}.sock"})
      code.should eq(0)
      stdout.lines.size.should eq(1)
      JSON.parse(stdout)["event_id"].as_i64.should eq(5)
    ensure
      server.try(&.close)
    end
  end
end
