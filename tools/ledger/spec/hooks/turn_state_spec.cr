require "../spec_helper"

describe GalaxyLedger::Hooks::TurnState do
  test_session_id = "turn-state-test-#{Random.rand(100000)}"

  after_each do
    GalaxyLedger::Hooks::TurnState.delete(test_session_id)
  end

  describe ".write and .read" do
    it "round-trips uuid, user_message, and initiated_at" do
      GalaxyLedger::Hooks::TurnState.write(
        test_session_id,
        "test-uuid-123",
        "Hello, how are you?",
      )

      state = GalaxyLedger::Hooks::TurnState.read(
        test_session_id,
      )
      state.should_not be_nil
      state = state.not_nil!

      state.uuid.should eq("test-uuid-123")
      state.user_message.should eq("Hello, how are you?")
      state.initiated_at.should_not be_empty
    end

    it "generates a valid RFC3339 initiated_at timestamp" do
      GalaxyLedger::Hooks::TurnState.write(
        test_session_id,
        "uuid-ts-test",
        "test message",
      )

      state = GalaxyLedger::Hooks::TurnState.read(
        test_session_id,
      ).not_nil!

      # Should parse without error
      time = Time.parse_rfc3339(state.initiated_at)
      time.should be_a(Time)
    end
  end

  describe ".read" do
    it "returns nil when file does not exist" do
      state = GalaxyLedger::Hooks::TurnState.read(
        "nonexistent-session-id",
      )
      state.should be_nil
    end

    it "returns nil for malformed JSON" do
      path = GalaxyLedger::Hooks::TurnState.state_path(
        test_session_id,
      )
      Dir.mkdir_p(path.parent)
      File.write(path, "not valid json")

      state = GalaxyLedger::Hooks::TurnState.read(
        test_session_id,
      )
      state.should be_nil
    end

    it "returns nil for JSON missing required fields" do
      path = GalaxyLedger::Hooks::TurnState.state_path(
        test_session_id,
      )
      Dir.mkdir_p(path.parent)
      File.write(path, %({"uuid": "abc"}))

      state = GalaxyLedger::Hooks::TurnState.read(
        test_session_id,
      )
      state.should be_nil
    end
  end

  describe ".write (overwrite)" do
    it "overwrites existing state file" do
      GalaxyLedger::Hooks::TurnState.write(
        test_session_id,
        "first-uuid",
        "first message",
      )
      GalaxyLedger::Hooks::TurnState.write(
        test_session_id,
        "second-uuid",
        "second message",
      )

      state = GalaxyLedger::Hooks::TurnState.read(
        test_session_id,
      ).not_nil!

      state.uuid.should eq("second-uuid")
      state.user_message.should eq("second message")
    end
  end

  describe ".delete" do
    it "removes the state file" do
      GalaxyLedger::Hooks::TurnState.write(
        test_session_id,
        "delete-test",
        "will be deleted",
      )

      GalaxyLedger::Hooks::TurnState.exists?(
        test_session_id,
      ).should be_true

      GalaxyLedger::Hooks::TurnState.delete(test_session_id)

      GalaxyLedger::Hooks::TurnState.exists?(
        test_session_id,
      ).should be_false
    end

    it "does not raise when file does not exist" do
      GalaxyLedger::Hooks::TurnState.delete(
        "nonexistent-session-id",
      )
      # Should not raise
    end
  end

  describe ".exists?" do
    it "returns false when file does not exist" do
      GalaxyLedger::Hooks::TurnState.exists?(
        "nonexistent-session-id",
      ).should be_false
    end

    it "returns true when file exists" do
      GalaxyLedger::Hooks::TurnState.write(
        test_session_id,
        "exists-test",
        "test",
      )

      GalaxyLedger::Hooks::TurnState.exists?(
        test_session_id,
      ).should be_true
    end
  end

  describe ".close_orphan" do
    around_each { |example| with_silent_timeline { example.run } }

    it "deletes the state file when present" do
      GalaxyLedger::Hooks::TurnState.write(
        test_session_id,
        "orphan-uuid-123",
        "orphan message",
      )

      GalaxyLedger::Hooks::TurnState.exists?(
        test_session_id,
      ).should be_true

      GalaxyLedger::Hooks::TurnState.close_orphan(
        test_session_id,
        999_i64,
      )

      GalaxyLedger::Hooks::TurnState.exists?(
        test_session_id,
      ).should be_false
    end

    it "is a no-op when no state file exists" do
      GalaxyLedger::Hooks::TurnState.exists?(
        test_session_id,
      ).should be_false

      # Should not raise
      GalaxyLedger::Hooks::TurnState.close_orphan(
        test_session_id,
        999_i64,
      )
    end

    it "does not raise when galaxy-timeline is unavailable" do
      GalaxyLedger::Hooks::TurnState.write(
        test_session_id,
        "orphan-uuid-456",
        "orphan message 2",
      )

      # Should not raise even if galaxy-timeline fails
      GalaxyLedger::Hooks::TurnState.close_orphan(
        test_session_id,
        999_i64,
      )

      # State file should still be deleted (cleanup
      # happens after the Process.run call)
      GalaxyLedger::Hooks::TurnState.exists?(
        test_session_id,
      ).should be_false
    end
  end

  describe "pending prompts" do
    pending_sid = "pending-test-#{Random.rand(100000)}"

    after_each do
      GalaxyLedger::Hooks::TurnState.delete_pending(pending_sid)
    end

    it "returns nil when nothing is set aside" do
      GalaxyLedger::Hooks::TurnState
        .take_pending(pending_sid).should be_nil
    end

    it "returns the prompt that was set aside" do
      GalaxyLedger::Hooks::TurnState.write_pending(
        pending_sid, "queued while busy",
      )

      GalaxyLedger::Hooks::TurnState
        .take_pending(pending_sid)
        .should eq("queued while busy")
    end

    # Two openers can race on one session. A prompt claimed twice
    # would label two turns with the same message.
    it "yields the prompt to one caller only" do
      GalaxyLedger::Hooks::TurnState.write_pending(
        pending_sid, "claimed once",
      )

      GalaxyLedger::Hooks::TurnState
        .take_pending(pending_sid).should eq("claimed once")
      GalaxyLedger::Hooks::TurnState
        .take_pending(pending_sid).should be_nil
    end

    it "discards without claiming" do
      GalaxyLedger::Hooks::TurnState.write_pending(
        pending_sid, "superseded",
      )
      GalaxyLedger::Hooks::TurnState.delete_pending(pending_sid)

      GalaxyLedger::Hooks::TurnState
        .take_pending(pending_sid).should be_nil
    end

    it "keeps the stash apart from turn state" do
      GalaxyLedger::Hooks::TurnState.write_pending(
        pending_sid, "set aside",
      )

      # A stashed prompt is not a turn — `exists?` must stay false or
      # the guard that reads it would think a turn were running.
      GalaxyLedger::Hooks::TurnState
        .exists?(pending_sid).should be_false
    end
  end

  describe "the closed-by-Stop marker" do
    closed_sid = "closed-test-#{Random.rand(100000)}"

    after_each do
      GalaxyLedger::Hooks::TurnState.delete(closed_sid)
      GalaxyLedger::Hooks::TurnState.clear_closed_by_stop(closed_sid)
    end

    it "is absent until marked, and gone once cleared" do
      state = GalaxyLedger::Hooks::TurnState
      state.closed_by_stop?(closed_sid).should be_false
      state.mark_closed_by_stop(closed_sid)
      state.closed_by_stop?(closed_sid).should be_true
      state.clear_closed_by_stop(closed_sid)
      state.closed_by_stop?(closed_sid).should be_false
    end

    # Every path that opens a turn writes state, so this is what makes
    # the marker mean "nothing has opened since".
    it "is cleared by the next turn opening" do
      GalaxyLedger::Hooks::TurnState.mark_closed_by_stop(closed_sid)
      GalaxyLedger::Hooks::TurnState.write(closed_sid, "u", "next turn")

      GalaxyLedger::Hooks::TurnState.closed_by_stop?(closed_sid)
        .should be_false
    end

    # The marker says a turn ended, so it must never read as one open.
    it "keeps the marker apart from turn state" do
      GalaxyLedger::Hooks::TurnState.mark_closed_by_stop(closed_sid)

      GalaxyLedger::Hooks::TurnState.exists?(closed_sid).should be_false
    end
  end

  describe ".open_pending" do
    open_sid = "open-pending-#{Random.rand(100000)}"

    around_each { |example| with_silent_timeline { example.run } }

    after_each do
      GalaxyLedger::Hooks::TurnState.delete(open_sid)
      GalaxyLedger::Hooks::TurnState.delete_pending(open_sid)
    end

    # The guard that keeps a prediction honest: with nothing set aside
    # there is no evidence a message is waiting, and a turn opened on a
    # guess has nothing coming to close it.
    it "opens nothing when no prompt is set aside" do
      with_queue_transcript([{"enqueue", "queued prompt"}]) do |t|
        GalaxyLedger::Hooks::TurnState.open_pending(
          open_sid, 999_i64, source: "spec",
          transcript_path: t).should be_false

        GalaxyLedger::Hooks::TurnState
          .exists?(open_sid).should be_false
      end
    end

    # Overwriting here would strand the running turn's turn:initiated
    # and hand its close to the wrong UUID.
    it "leaves a tracked turn alone, stash included" do
      with_queue_transcript([{"enqueue", "still waiting"}]) do |t|
        GalaxyLedger::Hooks::TurnState.write(
          open_sid, "running-uuid", "running",
        )
        GalaxyLedger::Hooks::TurnState.write_pending(
          open_sid, "still waiting",
        )

        GalaxyLedger::Hooks::TurnState.open_pending(
          open_sid, 999_i64, source: "spec",
          transcript_path: t).should be_false

        GalaxyLedger::Hooks::TurnState.read(open_sid).not_nil!
          .uuid.should eq("running-uuid")
        GalaxyLedger::Hooks::TurnState
          .take_pending(open_sid).should eq("still waiting")
      end
    end

    it "opens a turn carrying the stashed prompt" do
      with_queue_transcript([{"enqueue", "queued prompt"}]) do |t|
        GalaxyLedger::Hooks::TurnState.write_pending(
          open_sid, "queued prompt",
        )

        GalaxyLedger::Hooks::TurnState.open_pending(
          open_sid, 999_i64, source: "spec",
          transcript_path: t).should be_true

        GalaxyLedger::Hooks::TurnState.read(open_sid).not_nil!
          .user_message.should eq("queued prompt")
        # Claimed, so no later opener can label a second turn with it.
        GalaxyLedger::Hooks::TurnState
          .take_pending(open_sid).should be_nil
      end
    end

    # The message this whole path exists for: queued, then picked up as
    # its own turn once the previous one ended.
    it "opens a turn when the queue drains after the turn ended" do
      t0 = Time.utc - 1.minute
      with_queue_transcript([
        {"enqueue", "queued prompt", t0},
        {"dequeue", "", t0 + 2.seconds},
      ]) do |t|
        GalaxyLedger::Hooks::TurnState.write_pending(
          open_sid, "queued prompt",
        )

        GalaxyLedger::Hooks::TurnState.open_pending(
          open_sid, 999_i64, source: "spec",
          transcript_path: t, ended_at: t0 + 1.second).should be_true
      end
    end

    # Two notifications delivered as one turn. The second was set aside
    # behind the first one's fresh turn and answered inside it, so a
    # turn opened for it would have nothing behind it.
    it "opens nothing for a prompt delivered into the turn that ended" do
      with_queue_transcript([
        {"enqueue", "first notification"},
        {"enqueue", "second notification"},
        {"dequeue", ""},
        {"dequeue", ""},
      ]) do |t|
        GalaxyLedger::Hooks::TurnState.write_pending(
          open_sid, "second notification",
        )

        GalaxyLedger::Hooks::TurnState.open_pending(
          open_sid, 999_i64, source: "spec",
          transcript_path: t).should be_false

        GalaxyLedger::Hooks::TurnState
          .exists?(open_sid).should be_false
        GalaxyLedger::Hooks::TurnState
          .take_pending(open_sid).should be_nil
      end
    end

    # The case that makes the stash alone an unsafe trigger, and the
    # majority case for a message typed mid-turn: Claude Code folds it
    # into the turn already running, which answers it. A turn opened
    # for it would have no work behind it and nothing to close it, and
    # would swallow the next real prompt into its own stash.
    it "opens nothing for a message the running turn absorbed" do
      with_queue_transcript([
        {"enqueue", "absorbed prompt"},
        {"remove", "absorbed prompt"},
      ]) do |t|
        GalaxyLedger::Hooks::TurnState.write_pending(
          open_sid, "absorbed prompt",
        )

        GalaxyLedger::Hooks::TurnState.open_pending(
          open_sid, 999_i64, source: "spec",
          transcript_path: t).should be_false

        GalaxyLedger::Hooks::TurnState
          .exists?(open_sid).should be_false
        # Discarded, not left to label some later turn.
        GalaxyLedger::Hooks::TurnState
          .take_pending(open_sid).should be_nil
      end
    end

    it "opens nothing when the queue was cleared" do
      with_queue_transcript([
        {"enqueue", "cleared prompt"},
        {"popAll", "cleared prompt"},
      ]) do |t|
        GalaxyLedger::Hooks::TurnState.write_pending(
          open_sid, "cleared prompt",
        )

        GalaxyLedger::Hooks::TurnState.open_pending(
          open_sid, 999_i64, source: "spec",
          transcript_path: t).should be_false

        GalaxyLedger::Hooks::TurnState
          .take_pending(open_sid).should be_nil
      end
    end

    # Silence is not the same as a no. Without the transcript nothing
    # opens, but the prompt text survives for whatever opens the turn
    # later — losing it would leave that turn anonymous.
    it "keeps the stash when the transcript cannot vouch for it" do
      GalaxyLedger::Hooks::TurnState.write_pending(
        open_sid, "unverifiable prompt",
      )

      GalaxyLedger::Hooks::TurnState.open_pending(
        open_sid, 999_i64, source: "spec",
        transcript_path: nil).should be_false

      GalaxyLedger::Hooks::TurnState
        .exists?(open_sid).should be_false
      GalaxyLedger::Hooks::TurnState
        .take_pending(open_sid).should eq("unverifiable prompt")
    end

    it "records turn:initiated under the caller's source" do
      with_queue_transcript([{"enqueue", "queued prompt"}]) do |t|
        with_recorded_timeline do |log|
          GalaxyLedger::Hooks::TurnState.write_pending(
            open_sid, "queued prompt",
          )
          GalaxyLedger::Hooks::TurnState.open_pending(
            open_sid, 42_i64, source: "galaxy-app/interrupt",
            transcript_path: t)

          File.read(log).should contain("--ledger-session-id 42 --event-type turn:initiated --source galaxy-app/interrupt ")
          recorded_detail(log, "turn:initiated")["user_message"]
            .should eq("queued prompt")
        end
      end
    end

    # The event and the file have to name the same turn, or the Stop
    # that closes it pairs with nothing.
    it "pairs the event with the state file it writes" do
      with_queue_transcript([{"enqueue", "queued prompt"}]) do |t|
        with_recorded_timeline do |log|
          GalaxyLedger::Hooks::TurnState.write_pending(
            open_sid, "queued prompt",
          )
          GalaxyLedger::Hooks::TurnState.open_pending(
            open_sid, 42_i64, source: "spec", transcript_path: t)

          uuid = GalaxyLedger::Hooks::TurnState
            .read(open_sid).not_nil!.uuid
          File.read(log).should contain("turn--#{uuid}")
        end
      end
    end
  end

  describe ".drop_taken_pending" do
    drop_sid = "drop-taken-#{Random.rand(100000)}"

    after_each do
      GalaxyLedger::Hooks::TurnState.delete_pending(drop_sid)
    end

    # The pipe holds the reader until another message has replaced the file.
    it "keeps a message set aside while the taken one is being judged" do
      state = GalaxyLedger::Hooks::TurnState
      with_queue_transcript([{"enqueue", "taken mid-turn"}, {"remove", "taken mid-turn"}]) do |t|
        state.write_pending(drop_sid, "set aside later")
        later = File.tempname("pending-later", ".json")
        File.copy(state.pending_path(drop_sid), later)
        state.write_pending(drop_sid, "taken mid-turn")

        pipe = File.tempname("drop-transcript", ".pipe")
        Process.run("mkfifo", [pipe]).success?.should be_true
        script = %(exec 3>"$0"; cat "$1" > "$2"; cat "$3" >&3)
        stash = state.pending_path(drop_sid).to_s
        writer = Process.new("/bin/dash", ["-c", script, pipe, later, stash, t])
        begin
          state.drop_taken_pending(drop_sid, pipe, Time.utc)

          state.peek_pending(drop_sid).should eq("set aside later")
          writer.wait.success?.should be_true
        ensure
          writer.signal(Signal::KILL) unless writer.terminated?
          File.delete?(later)
          File.delete?(pipe)
        end
      end
    end

    it "drops the message the ending turn took" do
      state = GalaxyLedger::Hooks::TurnState
      with_queue_transcript([{"enqueue", "taken mid-turn"}, {"remove", "taken mid-turn"}]) do |t|
        state.write_pending(drop_sid, "taken mid-turn")

        state.drop_taken_pending(drop_sid, t, Time.utc)

        state.pending?(drop_sid).should be_false
      end
    end

    it "keeps a message the transcript can't speak for" do
      state = GalaxyLedger::Hooks::TurnState
      state.write_pending(drop_sid, "unverifiable")

      state.drop_taken_pending(drop_sid, nil, Time.utc)

      state.peek_pending(drop_sid).should eq("unverifiable")
    end

    # A dequeue after the turn ended is the message starting its own.
    it "judges as of the turn's end, not as of now" do
      state = GalaxyLedger::Hooks::TurnState
      t0 = Time.utc - 1.minute
      with_queue_transcript([{"enqueue", "next up", t0}, {"dequeue", "", t0 + 2.seconds}]) do |t|
        state.write_pending(drop_sid, "next up")

        state.drop_taken_pending(drop_sid, t, t0 + 1.second)

        state.peek_pending(drop_sid).should eq("next up")
      end
    end
  end

  describe ".claude_process?" do
    it "is false for a pid that is gone" do
      # Reaped, so the number is free — the closest thing to a
      # guaranteed-dead pid without inventing one.
      proc = Process.new("/bin/echo", args: ["-n"],
        output: Process::Redirect::Close)
      dead_pid = proc.pid.to_i64
      proc.wait

      GalaxyLedger::Hooks::TurnState
        .claude_process?(dead_pid).should be_false
    end

    # The reason the command name is checked rather than mere
    # existence: the OS recycles pids, and a dead session whose
    # number was reused would otherwise read as alive forever.
    it "is false for a live pid running something else" do
      GalaxyLedger::Hooks::TurnState
        .claude_process?(1_i64).should be_false
    end

    it "is true for a live process named claude" do
      with_fake_claude do |pid|
        GalaxyLedger::Hooks::TurnState
          .claude_process?(pid).should be_true
      end
    end
  end

  describe ".sweep_orphans" do
    it "keeps state whose identifier is current and alive" do
      with_fake_claude do |pid|
        sid = "sweep-live-#{Random.rand(100000)}"
        GalaxyLedger::Database.create_session(sid, claude_pid: pid)
        GalaxyLedger::Hooks::TurnState.write(sid, "u", "live turn")

        GalaxyLedger::Hooks::TurnState.sweep_orphans

        GalaxyLedger::Hooks::TurnState.exists?(sid).should be_true
        GalaxyLedger::Hooks::TurnState.delete(sid)
      end
    end

    # The case liveness alone gets wrong: a resume mints a new
    # identifier, so the session is alive while this file belongs to
    # an incarnation it has moved on from.
    it "sweeps state under a superseded identifier" do
      with_fake_claude do |pid|
        current = "sweep-current-#{Random.rand(100000)}"
        old = "sweep-old-#{Random.rand(100000)}"
        lsid = GalaxyLedger::Database.create_session(
          current, claude_pid: pid)
        GalaxyLedger::Database.register_session_identifier(lsid, old)
        GalaxyLedger::Hooks::TurnState.write(old, "u", "stranded")

        GalaxyLedger::Hooks::TurnState.sweep_orphans

        GalaxyLedger::Hooks::TurnState.exists?(old).should be_false
      end
    end

    it "sweeps state whose session has no live process" do
      sid = "sweep-dead-#{Random.rand(100000)}"
      GalaxyLedger::Database.create_session(sid, claude_pid: 1_i64)
      GalaxyLedger::Hooks::TurnState.write(sid, "u", "dead session")

      GalaxyLedger::Hooks::TurnState.sweep_orphans

      GalaxyLedger::Hooks::TurnState.exists?(sid).should be_false
    end

    # The hole an unresolvable identifier would otherwise leave: it
    # cannot be current, so it must sweep, or it lives forever.
    it "sweeps state for an identifier it cannot resolve" do
      sid = "sweep-unknown-#{Random.rand(100000)}"
      GalaxyLedger::Hooks::TurnState.write(sid, "u", "no session")

      GalaxyLedger::Hooks::TurnState.sweep_orphans

      GalaxyLedger::Hooks::TurnState.exists?(sid).should be_false
    end

    it "discards the stashed prompt alongside the state" do
      sid = "sweep-stash-#{Random.rand(100000)}"
      GalaxyLedger::Hooks::TurnState.write(sid, "u", "orphan")
      GalaxyLedger::Hooks::TurnState.write_pending(sid, "orphaned too")

      GalaxyLedger::Hooks::TurnState.sweep_orphans

      GalaxyLedger::Hooks::TurnState.exists?(sid).should be_false
      GalaxyLedger::Hooks::TurnState.take_pending(sid).should be_nil
    end

    it "keeps the closed-by-Stop marker of a live session" do
      with_fake_claude do |pid|
        sid = "sweep-livemark-#{Random.rand(100000)}"
        GalaxyLedger::Database.create_session(sid, claude_pid: pid)
        GalaxyLedger::Hooks::TurnState.mark_closed_by_stop(sid)

        GalaxyLedger::Hooks::TurnState.sweep_orphans

        GalaxyLedger::Hooks::TurnState.closed_by_stop?(sid).should be_true
        GalaxyLedger::Hooks::TurnState.clear_closed_by_stop(sid)
      end
    end

    # A session that ended after its last Stop leaves only the marker, with
    # no state file for the pass above to find it by.
    it "sweeps the closed-by-Stop marker of a session that is gone" do
      sid = "sweep-deadmark-#{Random.rand(100000)}"
      GalaxyLedger::Database.create_session(sid, claude_pid: 1_i64)
      GalaxyLedger::Hooks::TurnState.mark_closed_by_stop(sid)

      GalaxyLedger::Hooks::TurnState.sweep_orphans

      GalaxyLedger::Hooks::TurnState.closed_by_stop?(sid).should be_false
    end
  end

  describe ".dir" do
    it "creates the directory if it does not exist" do
      dir = GalaxyLedger::Hooks::TurnState.dir
      Dir.exists?(dir).should be_true
    end

    it "returns a path under GALAXY_DIR" do
      dir = GalaxyLedger::Hooks::TurnState.dir
      dir.to_s.should contain("galaxy")
      dir.to_s.should contain("turn-state")
    end
  end
end
