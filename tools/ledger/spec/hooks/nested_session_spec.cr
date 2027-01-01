require "../spec_helper"

private alias Info = GalaxyLedger::Hooks::NestedSession::ProcessInfo

# Runs the block against a described process tree — pid to parent pid and
# command name — and the set of pids the ledger tracks, restoring the real
# lookups afterwards.
private def with_tree(
  tree : Hash(Int64, Tuple(Int64, String)),
  tracked_pids : Set(Int64),
  &
)
  nested = GalaxyLedger::Hooks::NestedSession
  looked_up = [] of Int64
  nested.lookup = ->(pid : Int64) {
    looked_up << pid
    tree[pid]?.try { |(ppid, comm)| Info.new(ppid, comm) }
  }
  nested.tracked = ->(pid : Int64) { tracked_pids.includes?(pid) }
  begin
    yield looked_up
  ensure
    nested.lookup = ->(pid : Int64) { nested.process_info(pid) }
    nested.tracked = ->(pid : Int64) {
      !GalaxyLedger::Database.resolve_claude_pid(pid).nil?
    }
  end
end

# A Claude Persona session as Galaxy launches it: claude-persona replaces
# itself with claude, so claude is Galaxy's child.
private SESSION_ANCESTRY = {
  100_i64 => {98_i64, "claude"},
   98_i64 => {1_i64, "/Applications/Galaxy.app/Contents/MacOS/Galaxy"},
}

# A session moved to a background worker, under a daemon that hangs off the
# session that started it.
private DAEMON_ANCESTRY = SESSION_ANCESTRY.merge({
  700_i64 => {600_i64, "claude bg-spare"},
  600_i64 => {500_i64, "claude bg-pty-host"},
  500_i64 => {100_i64, "/Users/someone/.local/bin/claude"},
})

# A claude run by a hook inside that worker.
private WORKER_CHILD_ANCESTRY = DAEMON_ANCESTRY.merge({
  900_i64 => {800_i64, "claude"},
  800_i64 => {700_i64, "/bin/bash"},
})

describe GalaxyLedger::Hooks::NestedSession do
  describe ".nested?" do
    it "answers false for a claude the ledger already tracks, without walking" do
      with_tree(SESSION_ANCESTRY, Set{100_i64}) do |looked_up|
        GalaxyLedger::Hooks::NestedSession.nested?(100_i64).should be_false
        looked_up.should be_empty
      end
    end

    it "answers false for a top-level session under a launcher that spawns it" do
      # 99 tracked as well, so only the exact-name rule stands between a
      # launcher parent and its session being taken for a nested one.
      tree = SESSION_ANCESTRY.merge({
        100_i64 => {99_i64, "claude"},
         99_i64 => {98_i64, "claude-persona"},
      })
      with_tree(tree, Set{99_i64}) do
        GalaxyLedger::Hooks::NestedSession.nested?(100_i64).should be_false
      end
    end

    it "answers true for a claude run by a hook inside a tracked session" do
      tree = SESSION_ANCESTRY.merge({
        300_i64 => {200_i64, "claude"},
        200_i64 => {100_i64, "/bin/bash"},
      })
      with_tree(tree, Set{100_i64}) do
        GalaxyLedger::Hooks::NestedSession.nested?(300_i64).should be_true
      end
    end

    it "matches a claude executed by its full path" do
      tree = {
        300_i64 => {200_i64, "claude"},
        200_i64 => {100_i64, "/bin/bash"},
        100_i64 => {1_i64, "/Users/someone/.local/bin/claude"},
      }
      with_tree(tree, Set{100_i64}) do
        GalaxyLedger::Hooks::NestedSession.nested?(300_i64).should be_true
      end
    end

    it "answers false under a claude this ledger does not track" do
      # The end-to-end harness: its session runs inside the developer's own,
      # which is tracked in a different database than the harness sandbox.
      tree = SESSION_ANCESTRY.merge({
        400_i64 => {300_i64, "claude"},
        300_i64 => {200_i64, "python3"},
        200_i64 => {100_i64, "/bin/bash"},
      })
      with_tree(tree, Set(Int64).new) do
        GalaxyLedger::Hooks::NestedSession.nested?(400_i64).should be_false
      end
    end

    it "answers false for a background worker under a tracked session's daemon" do
      with_tree(DAEMON_ANCESTRY, Set{100_i64}) do
        GalaxyLedger::Hooks::NestedSession.nested?(700_i64).should be_false
      end
    end

    it "recognises the worker host by a path ending in its name" do
      tree = DAEMON_ANCESTRY.merge({
        600_i64 => {500_i64, "/opt/claude/claude bg-pty-host"},
      })
      with_tree(tree, Set{100_i64}) do
        GalaxyLedger::Hooks::NestedSession.nested?(700_i64).should be_false
      end
    end

    it "answers true for a claude run inside a tracked background worker" do
      with_tree(WORKER_CHILD_ANCESTRY, Set{100_i64, 700_i64}) do
        GalaxyLedger::Hooks::NestedSession.nested?(900_i64).should be_true
      end
    end

    it "answers false for a claude inside an untracked worker" do
      # The host stops the walk before the session that started the daemon,
      # which the claude has nothing to do with.
      with_tree(WORKER_CHILD_ANCESTRY, Set{100_i64}) do
        GalaxyLedger::Hooks::NestedSession.nested?(900_i64).should be_false
      end
    end

    it "answers false when a process vanishes mid-walk" do
      tree = {300_i64 => {200_i64, "claude"}}
      with_tree(tree, Set{100_i64}) do
        GalaxyLedger::Hooks::NestedSession.nested?(300_i64).should be_false
      end
    end

    it "stops at MAX_DEPTH on a tree that loops" do
      tree = {
        300_i64 => {200_i64, "claude"},
        200_i64 => {201_i64, "/bin/bash"},
        201_i64 => {200_i64, "/bin/bash"},
      }
      with_tree(tree, Set(Int64).new) do |looked_up|
        GalaxyLedger::Hooks::NestedSession.nested?(300_i64).should be_false
        looked_up.size.should eq(GalaxyLedger::Hooks::NestedSession::MAX_DEPTH + 1)
      end
    end
  end

  describe ".claude?" do
    it "matches the name and a path ending in it, nothing else" do
      nested = GalaxyLedger::Hooks::NestedSession
      nested.claude?("claude").should be_true
      nested.claude?("/Users/someone/.local/bin/claude").should be_true
      nested.claude?("claude-persona").should be_false
      nested.claude?("/usr/local/bin/claude-persona").should be_false
      nested.claude?("node").should be_false
      nested.claude?("claude bg-spare").should be_true
      nested.claude?("claude bg-pty-host").should be_true
      nested.claude?("claude-bg").should be_false
    end
  end

  describe ".process_info" do
    it "reads this process's parent and name from ps" do
      info = GalaxyLedger::Hooks::NestedSession
        .process_info(Process.pid.to_i64)
      info.should_not be_nil
      info.not_nil!.ppid.should eq(Process.ppid.to_i64)
      info.not_nil!.comm.should_not be_empty
    end

    it "reports a process executed as claude by that name" do
      with_fake_claude do |pid|
        info = GalaxyLedger::Hooks::NestedSession.process_info(pid)
        GalaxyLedger::Hooks::NestedSession.claude?(info.not_nil!.comm)
          .should be_true
      end
    end

    it "answers nil for a pid that does not exist" do
      GalaxyLedger::Hooks::NestedSession.process_info(999_999_999_i64)
        .should be_nil
    end
  end

  describe ".process_table_info" do
    it "reads each of this process's ancestors as ps does" do
      nested = GalaxyLedger::Hooks::NestedSession
      pid = Process.pid.to_i64
      nested.process_table_info(pid).should_not be_nil

      GalaxyLedger::Hooks::NestedSession::MAX_DEPTH.times do
        break if pid <= 1
        expected = nested.ps_info(pid)
        expected.should_not be_nil
        # Nil on a level only ps can read, such as a root-owned login.
        if found = nested.process_table_info(pid)
          found.should eq(expected)
        end
        pid = expected.not_nil!.ppid
      end
      pid.should be <= 1
    end

    it "reads a process's title, the worker host's among them, as ps does" do
      nested = GalaxyLedger::Hooks::NestedSession
      ["claude bg-pty-host", "/opt/claude/claude bg-pty-host", " claude "].each do |title|
        with_titled_process(title) do |pid|
          found = nested.process_table_info(pid)
          found.should_not be_nil
          found.should eq(nested.ps_info(pid))
        end
      end
    end

    it "leaves to ps a name ps prints escaped" do
      nested = GalaxyLedger::Hooks::NestedSession
      with_titled_process("claude\tbg") do |pid|
        nested.process_table_info(pid).should be_nil
        nested.process_info(pid).should eq(nested.ps_info(pid))
      end
    end

    it "leaves to ps a process of another user's" do
      # launchd runs as root, whose arguments only the setuid ps may read.
      nested = GalaxyLedger::Hooks::NestedSession
      nested.process_table_info(1_i64).should be_nil
      nested.process_info(1_i64).should eq(nested.ps_info(1_i64))
    end

    it "answers nil for a pid that does not exist" do
      GalaxyLedger::Hooks::NestedSession.process_table_info(999_999_999_i64)
        .should be_nil
    end
  end
end

# A /bin/sleep whose argv[0] is the title, as `exec -a` sets it, the way a
# process retitles itself; yielded once ps shows it under that title.
private def with_titled_process(title : String, &)
  # bash for `exec -a`, without the startup file BASH_ENV would have it load.
  process = Process.new("/bin/bash",
    args: ["-c", "exec -a #{Process.quote(title)} /bin/sleep 600"],
    env: {"BASH_ENV" => nil},
    output: Process::Redirect::Close,
    error: Process::Redirect::Close)
  pid = process.pid.to_i64

  deadline = Time.monotonic + 1.minute
  until Time.monotonic > deadline
    comm = GalaxyLedger::Hooks::NestedSession.ps_info(pid).try(&.comm)
    break if comm.try(&.includes?("claude"))
    sleep 25.milliseconds
  end

  begin
    yield pid
  ensure
    process.signal(Signal::KILL) rescue nil
    process.wait rescue nil
  end
end

# A real outer `claude` running a hook inside a real inner one: /bin/dash
# reached through a symlink named claude, so `ps` reports the name while the
# signed binary runs. `; true` after each command keeps every shell alive as
# its child's parent instead of exec'ing the command in its place, which is
# how Claude Code runs a hook too.
#
# The outer one waits until the block has had the chance to register it,
# then the inner one runs the built binary's hooks with the outer
# session's id in its environment — exactly what an inherited
# CLAUDE_CLI_SESSION_ID gives it.
private def run_nested_hooks(
  inner_session_id : String,
  outer_session_id : String,
  hooks : Array(String) = ["on-startup"],
  &
)
  dir = Path.new(Dir.tempdir) / "galaxy-ledger-spec-nested-#{Random.rand(100000)}"
  Dir.mkdir_p(dir)
  claude = dir / "claude"
  File.symlink("/bin/dash", claude.to_s)
  gate = dir / "go"
  input = dir / "input.json"
  File.write(input, {"session_id" => inner_session_id, "prompt" => "a nested prompt"}.to_json)

  inner = hooks.map { |hook| "#{Process.quote(BINARY_PATH.to_s)} #{hook} < #{Process.quote(input.to_s)}; " }
    .join + "true"
  outer = "while [ ! -e #{Process.quote(gate.to_s)} ]; do sleep 0.05; done; " \
          "#{Process.quote(claude.to_s)} -c #{Process.quote(inner)}; true"

  ENV.delete("GALAXY_LEDGER_SKIP_CLI")
  process = Process.new(
    claude.to_s,
    args: ["-c", outer],
    env: binary_env.merge({"CLAUDE_CLI_SESSION_ID" => outer_session_id}),
    output: Process::Redirect::Close,
    error: Process::Redirect::Close,
  )

  begin
    yield process.pid.to_i64
    File.write(gate, "")
    process.wait
  ensure
    process.signal(Signal::KILL) rescue nil
    process.wait rescue nil
    FileUtils.rm_rf(dir.to_s)
  end
end

describe "the hook gate, with a real process tree" do
  it "leaves a claude nested inside a tracked session out of the ledger" do
    outer_id = "outer-#{Random.rand(100000)}"
    inner_id = "inner-#{Random.rand(100000)}"

    run_nested_hooks(inner_id, outer_id) do |outer_pid|
      GalaxyLedger::Database.create_session(outer_id, claude_pid: outer_pid)
      flush_wal_for(outer_id)
    end

    GalaxyLedger::Database.resolve_session_identifier(inner_id).should be_nil
    outer = GalaxyLedger::Database.resolve_session_identifier(outer_id)
    outer.should_not be_nil
  end

  it "leaves the outer session's id current through a nested claude's turn" do
    outer_id = "outer-#{Random.rand(100000)}"
    inner_id = "inner-#{Random.rand(100000)}"
    outer = 0_i64

    run_nested_hooks(inner_id, outer_id, ["on-user-prompt-submit", "on-stop"]) do |outer_pid|
      outer = GalaxyLedger::Database.create_session(outer_id, claude_pid: outer_pid)
      flush_wal_for(outer_id)
    end

    current_identifier_of(outer).should eq(outer_id)
    GalaxyLedger::Database.resolve_session_identifier(inner_id).should be_nil
    GalaxyLedger::Hooks::TurnState.exists?(inner_id).should be_false
    GalaxyLedger::Hooks::TurnState.closed_by_stop?(inner_id).should be_false
  end

  it "still records a claude whose outer claude the ledger does not track" do
    outer_id = "outer-#{Random.rand(100000)}"
    inner_id = "inner-#{Random.rand(100000)}"

    run_nested_hooks(inner_id, outer_id) { |_| }

    GalaxyLedger::Database.resolve_session_identifier(inner_id)
      .should_not be_nil
  end
end
