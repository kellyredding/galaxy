require "../spec_helper"

# The hook in a process group of its own, as Claude Code can stop it, with
# SIGTERM at its default. Its pid names the group, which it hands to what it runs.
private def start_in_own_group(recorder : Path, input : Process::Stdio) : Process
  ENV.delete("GALAXY_LEDGER_SKIP_CLI")
  lead = %(setpgrp(0, 0) or die; $SIG{TERM} = "DEFAULT"; $ENV{SPEC_HOOK_GROUP} = $$; exec @ARGV or die)
  Process.new(
    "/usr/bin/perl",
    ["-e", lead, BINARY_PATH.to_s, "on-message-display"],
    env: binary_env.merge({"GALAXY_TIMELINE_BIN" => recorder.to_s}),
    input: input,
    output: Process::Redirect::Close,
    error: Process::Redirect::Close,
  )
end

# A stand-in recording program that runs `first`, then leaves its input unread
# until `dir / "read"` is there. Removing the folder ends it.
private def with_held_recorder(first : String = "", &)
  dir = Path.new(File.tempname("galaxy-ledger-recorder", nil))
  Dir.mkdir_p(dir)
  recorder = dir / "record"
  File.write(recorder, <<-SH)
  #!/bin/dash
  dir='#{dir}'
  #{first}
  printf '%s\\n' "$@" > "$dir/args"
  while [ ! -e "$dir/read" ]; do [ -e "$0" ] || exit 0; sleep 0.02; done
  cat > "$dir/text.part" && mv "$dir/text.part" "$dir/text"
  SH
  File.chmod(recorder, 0o755)
  begin
    yield dir, recorder
  ensure
    FileUtils.rm_rf(dir.to_s)
  end
end

private def group_alive?(group : Int64) : Bool
  LibC.kill(-group.to_i32, 0) == 0
end

# Long, because a loaded machine makes a hook slow.
private def status_of(hook : Process) : Process::Status
  ended = Channel(Process::Status).new(1)
  spawn { ended.send(hook.wait) }
  select
  when status = ended.receive
    status
  when timeout(1.minute)
    hook.signal(Signal::KILL)
    ended.receive
    raise "the hook was still running after a minute"
  end
end

# The hook that opens a turn nobody else will.
#
# Its whole job is conditional: do nothing when a turn is already
# tracked (the overwhelmingly common case, several times per assistant
# message), and open one when none is. Both halves are asserted here,
# because a hook that fired always would double-count every turn and a
# hook that fired never would leave the bug exactly as it was.
describe GalaxyLedger::Hooks::OnMessageDisplay do
  describe "GALAXY_SKIP_HOOKS" do
    it "returns early when set to 1" do
      ENV["GALAXY_SKIP_HOOKS"] = "1"
      sid = "md-skip-#{Random.rand(100000)}"
      GalaxyLedger::Database.create_session(sid)

      result = run_binary(
        ["on-message-display"],
        stdin: {"session_id" => sid}.to_json,
        extra_env: {"GALAXY_SKIP_HOOKS" => "1"},
      )

      result[:status].should eq(0)
      GalaxyLedger::Hooks::TurnState.exists?(sid).should be_false
    ensure
      ENV.delete("GALAXY_SKIP_HOOKS")
    end
  end

  describe "when a turn is already tracked" do
    # The fast path. Overwriting here would orphan the running turn's
    # turn:initiated and relabel it with nothing.
    it "leaves existing turn state untouched" do
      sid = "md-existing-#{Random.rand(100000)}"
      GalaxyLedger::Database.create_session(sid)
      GalaxyLedger::Hooks::TurnState.write(sid, "original-uuid", "original")

      run_binary(
        ["on-message-display"],
        stdin: {"session_id" => sid}.to_json,
      )

      state = GalaxyLedger::Hooks::TurnState.read(sid).not_nil!
      state.uuid.should eq("original-uuid")
      state.user_message.should eq("original")
    ensure
      GalaxyLedger::Hooks::TurnState.delete(sid.not_nil!) if sid
    end

    it "does not claim a stashed prompt" do
      sid = "md-nostash-#{Random.rand(100000)}"
      GalaxyLedger::Database.create_session(sid)
      GalaxyLedger::Hooks::TurnState.write(sid, "uuid", "running")
      GalaxyLedger::Hooks::TurnState.write_pending(sid, "still waiting")

      run_binary(
        ["on-message-display"],
        stdin: {"session_id" => sid}.to_json,
      )

      # The stash belongs to the turn after this one.
      GalaxyLedger::Hooks::TurnState
        .take_pending(sid).should eq("still waiting")
    ensure
      if s = sid
        GalaxyLedger::Hooks::TurnState.delete(s)
        GalaxyLedger::Hooks::TurnState.delete_pending(s)
      end
    end
  end

  describe "when no turn is tracked" do
    it "opens one" do
      sid = "md-open-#{Random.rand(100000)}"
      GalaxyLedger::Database.create_session(sid)

      run_binary(
        ["on-message-display"],
        stdin: {"session_id" => sid}.to_json,
      )

      GalaxyLedger::Hooks::TurnState.exists?(sid).should be_true
    ensure
      GalaxyLedger::Hooks::TurnState.delete(sid.not_nil!) if sid
    end

    # The point of the stash: the turn a set-aside prompt becomes carries it.
    it "labels the turn with the stashed prompt" do
      sid = "md-claim-#{Random.rand(100000)}"
      GalaxyLedger::Database.create_session(sid)
      GalaxyLedger::Hooks::TurnState.write_pending(sid, "queued prompt")

      run_binary(
        ["on-message-display"],
        stdin: {"session_id" => sid}.to_json,
      )

      GalaxyLedger::Hooks::TurnState.read(sid).not_nil!
        .user_message.should eq("queued prompt")
      # Claimed, not copied.
      GalaxyLedger::Hooks::TurnState.take_pending(sid).should be_nil
    ensure
      GalaxyLedger::Hooks::TurnState.delete(sid.not_nil!) if sid
    end

    # A turn with no text is still worth having: it is what makes the
    # dot pulse and the bar appear.
    it "opens a turn even with nothing stashed" do
      sid = "md-nostashopen-#{Random.rand(100000)}"
      GalaxyLedger::Database.create_session(sid)

      run_binary(
        ["on-message-display"],
        stdin: {"session_id" => sid}.to_json,
      )

      GalaxyLedger::Hooks::TurnState.read(sid).not_nil!
        .user_message.should eq("")
    ensure
      GalaxyLedger::Hooks::TurnState.delete(sid.not_nil!) if sid
    end
  end

  # Claude Code displays whatever a Stop hook returns, and displaying it
  # fires this hook with the turn just closed — measured: four empty turns
  # opened this way, each on the Stop hook's own status message.
  describe "right after Stop has ended the turn" do
    it "does not open a turn for the hook's own message" do
      sid = "md-stopped-#{Random.rand(100000)}"
      GalaxyLedger::Database.create_session(sid)
      GalaxyLedger::Hooks::TurnState.mark_closed_by_stop(sid)

      run_binary(
        ["on-message-display"],
        stdin: {"session_id" => sid}.to_json,
      )

      GalaxyLedger::Hooks::TurnState.exists?(sid).should be_false
    ensure
      GalaxyLedger::Hooks::TurnState.clear_closed_by_stop(sid.not_nil!) if sid
    end

    # A prompt Stop set aside but could not open is the next turn, and
    # this hook is the fallback that opens it late rather than never.
    it "still opens the turn a waiting prompt becomes" do
      sid = "md-stoppedpending-#{Random.rand(100000)}"
      GalaxyLedger::Database.create_session(sid)
      GalaxyLedger::Hooks::TurnState.mark_closed_by_stop(sid)
      GalaxyLedger::Hooks::TurnState.write_pending(sid, "queued prompt")

      run_binary(
        ["on-message-display"],
        stdin: {"session_id" => sid}.to_json,
      )

      GalaxyLedger::Hooks::TurnState.read(sid).not_nil!
        .user_message.should eq("queued prompt")
      GalaxyLedger::Hooks::TurnState.closed_by_stop?(sid).should be_false
    ensure
      if s = sid
        GalaxyLedger::Hooks::TurnState.delete(s)
        GalaxyLedger::Hooks::TurnState.delete_pending(s)
      end
    end
  end

  describe "when the waiting message goes between the check and the take" do
    # A pipe for the set-aside file: it passes the check, and is removed once
    # the hook has opened it, as another hook taking the message would.
    it "opens nothing after a Stop" do
      sid = "md-taken-#{Random.rand(100000)}"
      GalaxyLedger::Database.create_session(sid)
      flush_wal_for(sid)
      GalaxyLedger::Hooks::TurnState.mark_closed_by_stop(sid)
      Dir.mkdir_p(GalaxyLedger::Hooks::TurnState.pending_dir)
      pipe = GalaxyLedger::Hooks::TurnState.pending_path(sid).to_s
      Process.run("mkfifo", [pipe]).success?.should be_true
      script = %(exec 3>"$0"; rm "$0"; printf '%s' "$1" >&3)
      stash = {"user_message" => "queued prompt"}.to_json
      other = Process.new("/bin/dash", ["-c", script, pipe, stash])

      run_binary(["on-message-display"], stdin: {"session_id" => sid}.to_json)

      File.exists?(pipe).should be_false
      other.wait.success?.should be_true
      GalaxyLedger::Hooks::TurnState.exists?(sid).should be_false
    ensure
      other.signal(Signal::KILL) if other && !other.terminated?
      if s = sid
        GalaxyLedger::Hooks::TurnState.delete(s)
        GalaxyLedger::Hooks::TurnState.delete_pending(s)
        GalaxyLedger::Hooks::TurnState.clear_closed_by_stop(s)
      end
    end
  end

  describe "when its group is told to stop" do
    it "leaves the message waiting if it hasn't taken it" do
      sid = "md-stopearly-#{Random.rand(100000)}"
      GalaxyLedger::Database.create_session(sid)
      flush_wal_for(sid)
      GalaxyLedger::Hooks::TurnState.write_pending(sid, "queued prompt")

      with_held_recorder do |_dir, recorder|
        reader, writer = IO.pipe
        hook = start_in_own_group(recorder, reader)
        reader.close
        # Far more than a pipe holds, so this returns once the hook is reading.
        writer.print({"session_id" => sid, "padding" => "x" * 1_000_000}.to_json)
        writer.flush
        LibC.kill(-hook.pid.to_i32, Signal::TERM.value).should eq(0)
        # A hook that ignored the stop would now read to the end and go on.
        writer.close

        status_of(hook).exit_signal?.should eq(Signal::TERM)
        GalaxyLedger::Hooks::TurnState.peek_pending(sid).should eq("queued prompt")
        GalaxyLedger::Hooks::TurnState.exists?(sid).should be_false
      end
    ensure
      if s = sid
        GalaxyLedger::Hooks::TurnState.delete(s)
        GalaxyLedger::Hooks::TurnState.delete_pending(s)
      end
    end

    it "still writes the record whole once it has taken the message" do
      sid = "md-stoptaken-#{Random.rand(100000)}"
      GalaxyLedger::Database.create_session(sid)
      flush_wal_for(sid)
      text = long_text
      GalaxyLedger::Hooks::TurnState.write_pending(sid, text)

      # The stand-in stops the group itself, so the message has been taken.
      with_held_recorder(%(kill -s TERM -- "-${SPEC_HOOK_GROUP:?}")) do |dir, recorder|
        hook = start_in_own_group(recorder, IO::Memory.new({"session_id" => sid}.to_json))
        status = status_of(hook)
        File.write(dir / "read", "")
        # An empty group means the stand-in ended, with its record or without.
        deadline = Time.monotonic + 1.minute
        while group_alive?(hook.pid) && !File.exists?(dir / "text") && Time.monotonic < deadline
          sleep 20.milliseconds
        end

        File.exists?(dir / "text").should be_true
        should_be_detail(File.read(dir / "text"), {"user_message" => text})
        status.success?.should be_true
        state = GalaxyLedger::Hooks::TurnState.read(sid).not_nil!
        (state.user_message == text).should be_true
        File.read(dir / "args").lines.should contain("turn--#{state.uuid}")
      end
    ensure
      if s = sid
        GalaxyLedger::Hooks::TurnState.delete(s)
        GalaxyLedger::Hooks::TurnState.delete_pending(s)
      end
    end

    it "finishes opening the turn when stopped as it takes the message" do
      sid = "md-stopstuck-#{Random.rand(100000)}"
      GalaxyLedger::Database.create_session(sid)
      flush_wal_for(sid)
      Dir.mkdir_p(GalaxyLedger::Hooks::TurnState.pending_dir)
      # A pipe for the set-aside file holds the hook as it takes the message, so
      # the stop reaches a hook that is still running.
      pipe = GalaxyLedger::Hooks::TurnState.pending_path(sid).to_s
      Process.run("mkfifo", [pipe]).success?.should be_true

      with_held_recorder do |_dir, recorder|
        hook = start_in_own_group(recorder, IO::Memory.new({"session_id" => sid}.to_json))
        script = %(exec 3>"$0"; kill -s TERM -- "-$1"; printf '%s' "$2" >&3)
        stash = {"user_message" => "queued prompt"}.to_json
        stopper = Process.new("/bin/dash", ["-c", script, pipe, hook.pid.to_s, stash])

        status_of(hook).success?.should be_true
        File.exists?(pipe).should be_false
        stopper.wait.success?.should be_true
        # The stand-in, which nothing has let go.
        group_alive?(hook.pid).should be_true
        GalaxyLedger::Hooks::TurnState.read(sid).not_nil!.user_message.should eq("queued prompt")
      ensure
        stopper.signal(Signal::KILL) if stopper && !stopper.terminated?
      end
    ensure
      if s = sid
        GalaxyLedger::Hooks::TurnState.delete(s)
        GalaxyLedger::Hooks::TurnState.delete_pending(s)
      end
    end
  end

  # Two sends of one prompt delivered together, their queue records holding no
  # text, leave the second set aside. A late hook for the cleared conversation
  # must not open a turn from it.
  describe "after a clear, for a prompt already delivered" do
    it "records no turn" do
      sid = "md-delivered-#{Random.rand(100000)}"
      cleared_sid = "#{sid}-cleared"
      own = "--ledger-session-id #{GalaxyLedger::Database.create_session(sid)} "
      GalaxyLedger::Hooks::TurnState.write(sid, "uuid", "the pointer")
      GalaxyLedger::Hooks::TurnState.write_pending(sid, "the pointer")
      flush_wal_for(sid)

      with_transcript([
        queue_record("enqueue", 0),
        queue_record("enqueue", 1),
        delivered_record("the pointer", 0, 2),
        delivered_record("the pointer", 1, 2),
        reply_record(3),
      ]) do |t|
        with_recorded_timeline do |log|
          run_binary(["on-stop"], stdin: {
            "session_id"             => sid,
            "transcript_path"        => t,
            "last_assistant_message" => "Done.",
          }.to_json)
          wait_for_record(log, "turn:completed", own)

          run_binary(
            ["on-clear"],
            stdin: {"session_id" => cleared_sid, "source" => "clear"}.to_json,
            extra_env: {"CLAUDE_CLI_SESSION_ID" => sid},
          )
          run_binary(["on-message-display"], stdin: {"session_id" => sid}.to_json)
          sleep 300.milliseconds

          GalaxyLedger::Hooks::TurnState.pending?(sid).should be_false
          GalaxyLedger::Hooks::TurnState.exists?(sid).should be_false
          File.read(log).lines
            .select { |line| record_of?(line, "turn:initiated") }
            .should be_empty
        end
      end
    ensure
      if s = sid
        GalaxyLedger::Hooks::TurnState.delete(s)
        GalaxyLedger::Hooks::TurnState.delete_pending(s)
        GalaxyLedger::Hooks::TurnState.clear_closed_by_stop(s)
      end
    end
  end

  describe "when the session cannot be resolved" do
    # No session means no ledger_session_id to record against. Writing
    # state anyway would leave a file that suppresses the real turn
    # when the session does appear.
    it "records nothing" do
      sid = "md-unknown-#{Random.rand(100000)}"

      result = run_binary(
        ["on-message-display"],
        stdin: {"session_id" => sid}.to_json,
      )

      result[:status].should eq(0)
      GalaxyLedger::Hooks::TurnState.exists?(sid).should be_false
    end
  end

  describe "malformed input" do
    it "exits cleanly with no session_id" do
      result = run_binary(
        ["on-message-display"],
        stdin: {"hook_event_name" => "MessageDisplay"}.to_json,
      )
      result[:status].should eq(0)
    end

    it "exits cleanly on unparseable stdin" do
      result = run_binary(
        ["on-message-display"],
        stdin: "not json at all",
      )
      result[:status].should eq(0)
    end
  end
end

describe "OnMessageDisplay hands the waiting prompt to the timeline" do
  it_hands_over_whole do
    sid = "md-whole-#{Random.rand(100000)}"
    lid = GalaxyLedger::Database.create_session(sid)
    flush_wal
    text = long_text
    GalaxyLedger::Hooks::TurnState.write_pending(sid, text)

    Handover.new(
      hook: "on-message-display",
      stdin: {"session_id" => sid}.to_json,
      check: ->(args : Array(String), received : String, _output : String) : Nil do
        uuid = GalaxyLedger::Hooks::TurnState.read(sid).not_nil!.uuid
        args.should eq(["record", "--ledger-session-id", lid.to_s, "--event-type", "turn:initiated",
                        "--source", "galaxy-ledger/message-display", "--duration-identifier", "turn--#{uuid}", "--detail-data-stdin"])
        should_be_detail(received, {"user_message" => text})
      end,
      went_on: ->(_output : String) : Nil do
        (GalaxyLedger::Hooks::TurnState.read(sid).not_nil!.user_message == text).should be_true
      end,
    )
  end
end
