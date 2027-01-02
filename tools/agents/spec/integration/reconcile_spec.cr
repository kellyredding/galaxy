require "../spec_helper"

private def agent_transcript(agent_id : String) : String
  (SPEC_CLAUDE_CONFIG_DIR / "projects" / "-Users-someone-projects" /
    "11111111-2222-3333-4444-555555555555" / "subagents" /
    "agent-#{agent_id}.jsonl").to_s
end

# Where an agent's transcript carries on after a /clear.
private def moved_transcript(agent_id : String) : String
  agent_transcript(agent_id).sub("11111111", "22222222")
end

private def write_moved(agent_id : String, lines : Array(String), written : Time)
  path = moved_transcript(agent_id)
  Dir.mkdir_p(File.dirname(path))
  File.write(path, lines.join("\n") + "\n")
  File.touch(path, written)
end

# Starts an agent whose row names `agent_transcript`, last written at `written`.
private def start_written(agent_id : String, lsid : Int64, written : Time)
  seed_start(
    agent_id, lsid,
    parent_transcript_path: "#{File.dirname(File.dirname(agent_transcript(agent_id)))}.jsonl",
  )
  write_transcript(agent_id, [clean_record])
  File.touch(agent_transcript(agent_id), written)
end

# An agent whose turn ended with background work "ci" outstanding.
private def put_waiting(agent_id : String, lsid : Int64)
  seed_start(agent_id, lsid, "fork")
  write_transcript(agent_id, [launch_record("ci")])
  seed_wait(agent_id, lsid, "CI is still running", agent_transcript(agent_id))
end

# Sets an agent's pause and its transcript's last write back two seconds, as
# waiting that out would: reconcile reads both, in whole seconds, against now.
private def age_waiting(agent_id : String, lsid : Int64)
  GalaxyAgents::Database.open do |db|
    db.exec("UPDATE agents SET completed_at = datetime(completed_at, '-2 seconds') " \
            "WHERE agent_id = ? AND ledger_session_id = ?", agent_id, lsid)
  end
  File.touch(agent_transcript(agent_id), Time.utc - 2.seconds)
end

private def live_env(grace : String) : Hash(String, String)
  {
    "GALAXY_AGENTS_CLAUDE_COMMAND"        => SPEC_LIVE_PROCESS_COMMAND,
    "GALAXY_AGENTS_WAITING_GRACE_SECONDS" => grace,
  }
end

private def reconcile_live(grace : String) : JSON::Any
  JSON.parse(run_here(["reconcile"], extra_env: live_env(grace))[:output])
end

private TIMELINE_RECORD = SPEC_GALAXY_DIR / "swept_timeline.log"

# The row and transcript a stop leaves a waiting agent with, its prompt
# included, written without running the program.
private def save_waiting(agent_id : String, lsid : Int64)
  seed_start(agent_id, lsid, "fork")
  prompt = {"type" => "user", "message" => {"role" => "user", "content" => "Watch CI"}}.to_json
  write_transcript(agent_id, [prompt, launch_record("ci")])
  GalaxyAgents::Database.wait_agent(
    lsid, agent_id,
    prompt: "Watch CI", last_message: "CI is still running",
    transcript_path: agent_transcript(agent_id), duration_ms: 4_000_i64,
  ).should be_true
end

# Reconciles once with the recording timeline, and returns what reconcile
# reported and the record it published.
private def reconcile_recording : {JSON::Any, String}
  # A timeline stand-in that writes down each record it is given.
  recorder = write_stand_in(SPEC_GALAXY_DIR / "bin" / "timeline-recorder", <<-SH)
  IFS= read -r detail
  printf '%s %s\\n' "$*" "$detail" >> "#{TIMELINE_RECORD}"
  SH
  File.delete?(TIMELINE_RECORD)
  # The publish is detached, so every record is in only once it has ended.
  result = run_binary_to_the_last_child(["reconcile"], extra_env: {
    "GALAXY_AGENTS_CLAUDE_COMMAND"        => SPEC_LIVE_PROCESS_COMMAND,
    "GALAXY_AGENTS_WAITING_GRACE_SECONDS" => "0",
    "GALAXY_TIMELINE_BIN"                 => recorder,
  })
  {JSON.parse(result[:output]), File.read(TIMELINE_RECORD).chomp}
end

private def published_record(event : String, agent_id : String, lsid : Int64, detail : String) : String
  "record --ledger-session-id #{lsid} --event-type #{event} --source galaxy-agents " \
  "--detail-data-stdin --duration-identifier agent--#{agent_id} #{detail}"
end

describe "CLI reconcile command", tags: "integration" do
  before_each do
    ledger = SPEC_LEDGER_DATABASE_PATH.to_s
    File.delete(ledger) if File.exists?(ledger)
  end

  it "sweeps an agent whose owner is gone" do
    gone = dead_pid
    seed_start("r1", 1_i64)
    build_ledger_db(
      [{1_i64, gone}],
      [{1_i64, gone, "2026-01-01 00:00:00"}],
    )
    flush_wal

    result = run_binary(["reconcile"])
    result[:status].should eq(0)

    parsed = JSON.parse(result[:output])
    parsed["skipped"].as_bool.should be_false
    parsed["dry_run"].as_bool.should be_false
    parsed["swept"].as_a.size.should eq(1)
    parsed["swept"][0]["agent_id"].as_s.should eq("r1")

    # Counts are read after the sweep, so the session it
    # emptied must not appear at all.
    parsed["running"].as_h.has_key?("1").should be_false

    saved_row("r1", 1_i64).status.should eq("abandoned")
  end

  it "writes nothing under --dry-run" do
    gone = dead_pid
    seed_start("r3", 3_i64)
    build_ledger_db(
      [{3_i64, gone}],
      [{3_i64, gone, "2026-01-01 00:00:00"}],
    )
    flush_wal

    result = run_here(["reconcile", "--dry-run"])
    parsed = JSON.parse(result[:output])

    parsed["dry_run"].as_bool.should be_true
    parsed["swept"].as_a.size.should eq(1)

    # Reported as sweepable, but still running on disk — and
    # the counts are honestly pre-sweep, which is what dry_run
    # announces.
    parsed["running"]["3"].as_i.should eq(1)

    saved_row("r3", 3_i64).status.should eq("running")
  end

  it "reports being disabled rather than doing nothing" do
    gone = dead_pid
    seed_start("r4", 4_i64)
    build_ledger_db(
      [{4_i64, gone}],
      [{4_i64, gone, "2026-01-01 00:00:00"}],
    )
    flush_wal

    result = run_here(
      ["reconcile"],
      extra_env: {
        "GALAXY_AGENTS_SKIP_RECONCILE" => "1",
      },
    )
    result[:status].should eq(0)

    parsed = JSON.parse(result[:output])
    parsed["skipped"].as_bool.should be_true
    parsed["swept"].as_a.should be_empty
    parsed["waiting"].as_h.should be_empty
    parsed["waiting_on"].as_h.should be_empty
    parsed["last_write"].as_h.should be_empty

    saved_row("r4", 4_i64).status.should eq("running")
  end

  it "succeeds with nothing to do" do
    build_ledger_db([] of Tuple(Int64, Int64?))
    GalaxyAgents::Database.open { }

    result = run_here(["reconcile"])
    result[:status].should eq(0)

    parsed = JSON.parse(result[:output])
    parsed["swept"].as_a.should be_empty
    parsed["running"].as_h.should be_empty
    parsed["last_write"].as_h.should be_empty
  end

  it "reports a database it can't read, and prints no counts" do
    build_ledger_db([{1_i64, 4242_i64}])

    with_unreadable_database do
      [["reconcile"], ["reconcile", "--dry-run"]].each do |args|
        result = run_binary(args)

        result[:status].should eq(1)
        result[:output].should be_empty
        result[:error].should contain("Error: could not read agents")
      end
    end
  end

  it "counts no agents when there is no database yet" do
    remove_database

    result = run_here(["reconcile"])

    result[:status].should eq(0)
    JSON.parse(result[:output])["running"].as_h.should be_empty
  end

  it "documents itself in its own help" do
    result = run_here(["reconcile", "--help"])
    result[:status].should eq(0)
    result[:output].should contain("--dry-run")
    result[:output].should contain(
      "GALAXY_AGENTS_SKIP_RECONCILE",
    )
    result[:output].should contain(%("last_write" gives, for each session))
    result[:output].should contain("in milliseconds since the epoch")
    result[:output].should contain(%("last_write":{"2":1796856338000}))
  end

  it "rejects an unknown option" do
    result = run_binary(["reconcile", "--nonsense"])
    result[:status].should eq(1)
    result[:error].should contain("Unknown option")
  end

  # A declared death closes as failed, carrying its reason and the time it
  # actually died.
  it "closes a declared death as failed, with the reason" do
    with_live_process do |owner|
      seed_start("e1", 8_i64)
      build_ledger_db([{8_i64, owner}])
      write_transcript("e1", [error_record])
      flush_wal

      result = run_here(
        ["reconcile"],
        extra_env: {
          "GALAXY_AGENTS_CLAUDE_COMMAND" => SPEC_LIVE_PROCESS_COMMAND,
        },
      )
      result[:status].should eq(0)

      parsed = JSON.parse(result[:output])
      parsed["failed"].as_a.size.should eq(1)
      parsed["failed"][0]["agent_id"].as_s.should eq("e1")
      parsed["failed"][0]["message"].as_s
        .should contain("Connection lost")
      # Not swept: the owner is alive, so only the transcript
      # could have closed this.
      parsed["swept"].as_a.should be_empty
      parsed["running"].as_h.has_key?("8").should be_false

      detail = saved_row("e1", 8_i64)
      detail.status.should eq("failed")
      detail.last_message.not_nil!.should contain("API Error")
    end
  end

  it "closes a cancellation the parent recorded" do
    with_live_process do |owner|
      seed_start("c1", 20_i64)
      seen_at("c1")
      build_ledger_db([{20_i64, owner}])
      write_transcript("c1", [clean_record])
      write_parent_transcript([cancel_record("c1")])
      flush_wal

      result = run_here(
        ["reconcile"],
        extra_env: {
          "GALAXY_AGENTS_CLAUDE_COMMAND" => SPEC_LIVE_PROCESS_COMMAND,
        },
      )
      result[:status].should eq(0)

      parsed = JSON.parse(result[:output])
      parsed["cancelled"].as_a.size.should eq(1)
      parsed["cancelled"][0]["agent_id"].as_s.should eq("c1")
      # The record's own moment, not the sweep's.
      parsed["cancelled"][0]["died_at"].as_s
        .should eq("2026-08-14 21:05:00")
      # Neither other rule fired: the owner is alive and the
      # agent declared no death.
      parsed["failed"].as_a.should be_empty
      parsed["swept"].as_a.should be_empty
      parsed["running"].as_h.has_key?("20").should be_false

      detail = saved_row("c1", 20_i64)
      detail.status.should eq("canceled")
      detail.completed_at
        .should eq("2026-08-14 21:05:00")
      detail.last_message.not_nil!
        .should contain("stopped by request")
    end
  end

  it "reports a cancellation under --dry-run without writing" do
    with_live_process do |owner|
      seed_start("c2", 21_i64)
      seen_at("c2")
      build_ledger_db([{21_i64, owner}])
      write_transcript("c2", [clean_record])
      write_parent_transcript([cancel_record("c2")])
      flush_wal

      result = run_here(
        ["reconcile", "--dry-run"],
        extra_env: {
          "GALAXY_AGENTS_CLAUDE_COMMAND" => SPEC_LIVE_PROCESS_COMMAND,
        },
      )
      parsed = JSON.parse(result[:output])
      parsed["cancelled"].as_a.size.should eq(1)
      # Still counted as running, because nothing was written.
      parsed["running"]["21"].as_i.should eq(1)

      saved_row("c2", 21_i64).status.should eq("running")
    end
  end

  # A cancellation naming a sibling must not take this row with
  # it — the marker is matched against one agent id.
  it "leaves a healthy agent alone when a sibling was cancelled" do
    with_live_process do |owner|
      seed_start("keep-me", 22_i64)
      build_ledger_db([{22_i64, owner}])
      write_transcript("keep-me", [clean_record])
      write_parent_transcript([cancel_record("some-other")])
      flush_wal

      # Liveness is judged by name, so reconcile is told
      # which name this live process actually has.
      result = run_here(
        ["reconcile"],
        extra_env: {
          "GALAXY_AGENTS_CLAUDE_COMMAND" => SPEC_LIVE_PROCESS_COMMAND,
        },
      )
      parsed = JSON.parse(result[:output])
      parsed["cancelled"].as_a.should be_empty
      parsed["failed"].as_a.should be_empty
      parsed["swept"].as_a.should be_empty
      parsed["running"]["22"].as_i.should eq(1)
    end
  end

  # Both signals present. The death the agent wrote about itself
  # wins, because it can say why.
  it "prefers a declared death over a cancellation" do
    with_live_process do |owner|
      seed_start("b1", 23_i64)
      build_ledger_db([{23_i64, owner}])
      write_transcript("b1", [error_record])
      write_parent_transcript([cancel_record("b1")])
      flush_wal

      result = run_here(
        ["reconcile"],
        extra_env: {
          "GALAXY_AGENTS_CLAUDE_COMMAND" => SPEC_LIVE_PROCESS_COMMAND,
        },
      )
      parsed = JSON.parse(result[:output])
      parsed["failed"].as_a.size.should eq(1)
      parsed["cancelled"].as_a.should be_empty

      saved_row("b1", 23_i64).status.should eq("failed")
    end
  end

  # A cancelled agent whose owner also died: the cancellation is
  # the better answer, since it knows when and the sweep does
  # not.
  it "prefers a cancellation over sweeping a dead owner" do
    seed_start("c3", 24_i64)
    seen_at("c3")
    build_ledger_db([{24_i64, dead_pid}])
    write_transcript("c3", [clean_record])
    write_parent_transcript([cancel_record("c3")])
    flush_wal

    result = run_here(["reconcile"])
    parsed = JSON.parse(result[:output])
    parsed["cancelled"].as_a.size.should eq(1)
    parsed["swept"].as_a.should be_empty

    saved_row("c3", 24_i64).status.should eq("canceled")
  end

  describe "an agent waiting on its background work" do
    before_each do
      FileUtils.rm_rf((SPEC_CLAUDE_CONFIG_DIR / "projects").to_s)
    end

    it "is finished once the work reported back and the agent stayed quiet" do
      with_live_process do |owner|
        put_waiting("wf1", 30_i64)
        build_ledger_db([{30_i64, owner}])
        write_parent_transcript([notification_record("ci")])
        age_waiting("wf1", 30_i64)
        flush_wal
        paused_at = saved_row("wf1", 30_i64).completed_at.not_nil!

        parsed = reconcile_live(grace: "0")
        parsed["finished"].as_a.map(&.["agent_id"].as_s).should eq(["wf1"])
        parsed["running"].as_h.has_key?("30").should be_false
        parsed["waiting"].as_h.has_key?("30").should be_false
        parsed["waiting_on"].as_h.has_key?("30").should be_false

        detail = saved_row("wf1", 30_i64)
        detail.status.should eq("stopped")
        # Timed from the pause, not from the sweep seconds later.
        detail.completed_at.should eq(paused_at)
      end
    end

    it "keeps waiting while the work is outstanding" do
      with_live_process do |owner|
        put_waiting("wf2", 31_i64)
        build_ledger_db([{31_i64, owner}])
        flush_wal

        parsed = reconcile_live(grace: "0")
        parsed["finished"].as_a.should be_empty
        parsed["running"]["31"].as_i.should eq(1)
        saved_row("wf2", 31_i64).status.should eq("waiting")
      end
    end

    # The agent's last turn ended with a Monitor and a background Bash it never
    # stopped. It still counts as running, and is reported apart as waiting,
    # naming the work it waits on.
    it "reports a finished agent's unclosed Monitor and Bash as what it waits on" do
      with_live_process do |owner|
        seed_start("wf6", 35_i64, "general-purpose")
        write_transcript("wf6",
          described_launch("b1bly7l1d", "post-rebase make check finishing",
            tool: "Monitor", timestamp: "2026-12-09T22:45:34.743Z") +
          described_launch("bu39b3uvr", "Wait until make check exits",
            timestamp: "2026-12-09T22:45:38.610Z") +
          [clean_record])
        seed_wait("wf6", 35_i64, "Landed; the checks passed.", agent_transcript("wf6"))
        build_ledger_db([{35_i64, owner}])
        flush_wal

        parsed = reconcile_live(grace: "0")
        parsed["finished"].as_a.should be_empty
        parsed["running"]["35"].as_i.should eq(1)
        parsed["waiting"]["35"].as_i.should eq(1)

        tasks = parsed["waiting_on"]["35"].as_a
        tasks.map(&.["agent_id"].as_s).uniq.should eq(["wf6"])
        tasks.map(&.["task_id"].as_s).should eq(["b1bly7l1d", "bu39b3uvr"])
        tasks.map(&.["description"].as_s).should eq([
          "post-rebase make check finishing", "Wait until make check exits",
        ])
        tasks[1]["launched_at"].as_s.should eq("2026-12-09T22:45:38Z")
        tasks[1]["age_s"].as_i64.should be >= 0

        saved_row("wf6", 35_i64).status.should eq("waiting")
      end
    end

    it "keeps waiting while a just-woken agent may still be starting" do
      with_live_process do |owner|
        put_waiting("wf3", 32_i64)
        build_ledger_db([{32_i64, owner}])
        File.write(agent_transcript("wf3"), notification_record("ci") + "\n", mode: "a")
        flush_wal

        # A grace no slow start can use up.
        parsed = reconcile_live(grace: "3600")
        parsed["finished"].as_a.should be_empty
        saved_row("wf3", 32_i64).status.should eq("waiting")
      end
    end

    it "is finished once it has waited longer than anything should" do
      with_live_process do |owner|
        put_waiting("wf5", 34_i64)
        build_ledger_db([{34_i64, owner}])
        age_waiting("wf5", 34_i64)
        flush_wal

        parsed = JSON.parse(run_here(
          ["reconcile"],
          extra_env: {
            "GALAXY_AGENTS_CLAUDE_COMMAND"   => SPEC_LIVE_PROCESS_COMMAND,
            "GALAXY_AGENTS_MAX_WAIT_SECONDS" => "1",
          },
        )[:output])
        parsed["finished"].as_a.map(&.["agent_id"].as_s).should eq(["wf5"])
        saved_row("wf5", 34_i64).status.should eq("stopped")
      end
    end

    it "is swept when its owner is gone" do
      put_waiting("wf4", 33_i64)
      build_ledger_db([{33_i64, dead_pid}])
      flush_wal

      parsed = JSON.parse(run_here(["reconcile"])[:output])
      parsed["swept"].as_a.map(&.["agent_id"].as_s).should eq(["wf4"])
      saved_row("wf4", 33_i64).status.should eq("abandoned")
    end
  end

  # Each example checks the text last, so that losing it doesn't hide whether
  # the rest of the close is as it should be.
  describe "closing a waiting agent" do
    before_each do
      FileUtils.rm_rf((SPEC_CLAUDE_CONFIG_DIR / "projects").to_s)
    end

    it "finishes it, keeping its prompt and last message" do
      with_live_process do |owner|
        save_waiting("cw1", 70_i64)
        build_ledger_db([{70_i64, owner}])
        write_parent_transcript([notification_record("ci")])
        age_waiting("cw1", 70_i64)
        flush_wal
        paused = saved_row("cw1", 70_i64)
        {paused.prompt, paused.last_message}.should eq({"Watch CI", "CI is still running"})

        parsed, published = reconcile_recording

        parsed["finished"].as_a.size.should eq(1)
        closed = saved_row("cw1", 70_i64)
        closed.status.should eq("stopped")
        closed.completed_at.should eq(paused.completed_at)
        closed.duration_ms.should eq(paused.duration_ms)
        closed.transcript_path.should eq(agent_transcript("cw1"))
        published.should eq(published_record("agent:stopped", "cw1", 70_i64,
          %({"agent_id":"cw1","agent_type":"fork","duration_ms":#{paused.duration_ms},"prompt":null,"last_message":null})))
        {closed.prompt, closed.last_message}.should eq({"Watch CI", "CI is still running"})
      end
    end

    it "fails it, keeping its prompt and taking the error" do
      with_live_process do |owner|
        save_waiting("cw2", 71_i64)
        build_ledger_db([{71_i64, owner}])
        seen_at("cw2", "2026-08-13 19:45:00")
        File.write(agent_transcript("cw2"), error_record + "\n", mode: "a")
        flush_wal
        paused = saved_row("cw2", 71_i64)
        {paused.prompt, paused.last_message}.should eq({"Watch CI", "CI is still running"})

        parsed, published = reconcile_recording

        parsed["failed"].as_a.size.should eq(1)
        closed = saved_row("cw2", 71_i64)
        closed.status.should eq("failed")
        closed.completed_at.should eq("2026-08-13 19:45:10")
        closed.duration_ms.should eq(10_000)
        closed.transcript_path.should eq(agent_transcript("cw2"))
        published.should eq(published_record("agent:failed", "cw2", 71_i64,
          %({"agent_id":"cw2","agent_type":"fork","duration_ms":10000,"prompt":null,"last_message":"API Error: Connection lost mid-response."})))
        {closed.prompt, closed.last_message}.should eq({"Watch CI", "API Error: Connection lost mid-response."})
      end
    end

    it "cancels it, keeping its prompt and saying it was stopped" do
      with_live_process do |owner|
        save_waiting("cw3", 72_i64)
        build_ledger_db([{72_i64, owner}])
        seen_at("cw3")
        write_parent_transcript([cancel_record("cw3")])
        flush_wal
        paused = saved_row("cw3", 72_i64)
        {paused.prompt, paused.last_message}.should eq({"Watch CI", "CI is still running"})

        parsed, published = reconcile_recording

        parsed["cancelled"].as_a.size.should eq(1)
        closed = saved_row("cw3", 72_i64)
        closed.status.should eq("canceled")
        closed.completed_at.should eq("2026-08-14 21:05:00")
        closed.duration_ms.should eq(300_000)
        closed.transcript_path.should eq(agent_transcript("cw3"))
        published.should eq(published_record("agent:failed", "cw3", 72_i64,
          %({"agent_id":"cw3","agent_type":"fork","duration_ms":300000,"prompt":null,"last_message":"Agent stopped by request"})))
        {closed.prompt, closed.last_message}.should eq({"Watch CI", "Agent stopped by request"})
      end
    end
  end

  describe "the last write of each session's running agents" do
    before_each do
      FileUtils.rm_rf((SPEC_CLAUDE_CONFIG_DIR / "projects").to_s)
    end

    it "is the newest among them, in milliseconds since the epoch" do
      with_live_process do |owner|
        newest = Time.utc(2026, 8, 14, 21, 30, 0, nanosecond: 123_000_000)
        {
          {"lw1", 50_i64, newest},
          {"lw2", 50_i64, newest - 10.minutes},
          {"lw3", 51_i64, newest - 1.hour},
        }.each do |(agent_id, lsid, written)|
          seed_start(agent_id, lsid)
          write_transcript(agent_id, [clean_record])
          File.touch(agent_transcript(agent_id), written)
        end
        build_ledger_db([{50_i64, owner}, {51_i64, owner}])
        flush_wal

        parsed = reconcile_live(grace: "30")
        parsed["last_write"].as_h.transform_values(&.as_i64).should eq({
          "50" => newest.to_unix_ms,
          "51" => (newest - 1.hour).to_unix_ms,
        })
      end
    end

    it "leaves out a waiting agent, closed ones and a transcript it can't read" do
      with_live_process do |owner|
        working = Time.utc(2026, 8, 14, 21, 0, 0)
        # Every agent left out wrote later than the one that counts.
        later = working + 1.hour

        put_waiting("waits", 52_i64)
        File.touch(agent_transcript("waits"), later)
        {
          {"works", 52_i64, clean_record, working},
          {"died", 52_i64, error_record, later},
          {"stopped", 52_i64, clean_record, later},
          {"locked", 53_i64, clean_record, later},
          {"orphan", 54_i64, clean_record, later},
        }.each do |(agent_id, lsid, record, written)|
          seed_start(agent_id, lsid)
          seen_at(agent_id)
          write_transcript(agent_id, [record])
          File.touch(agent_transcript(agent_id), written)
        end
        seed_start("nowhere", 53_i64)
        write_parent_transcript([cancel_record("stopped")])
        File.chmod(agent_transcript("locked"), 0o000)
        build_ledger_db([{52_i64, owner}, {53_i64, owner}, {54_i64, dead_pid}])
        flush_wal

        expected = {"52" => working.to_unix_ms}
        dry = JSON.parse(run_here(
          ["reconcile", "--dry-run"],
          extra_env: {"GALAXY_AGENTS_CLAUDE_COMMAND" => SPEC_LIVE_PROCESS_COMMAND},
        )[:output])
        dry["last_write"].as_h.transform_values(&.as_i64).should eq(expected)

        parsed = reconcile_live(grace: "30")
        parsed["failed"].as_a.map(&.["agent_id"].as_s).should eq(["died"])
        parsed["cancelled"].as_a.map(&.["agent_id"].as_s).should eq(["stopped"])
        parsed["swept"].as_a.map(&.["agent_id"].as_s).should eq(["orphan"])
        parsed["waiting"]["52"].as_i.should eq(1)
        parsed["running"]["53"].as_i.should eq(2)
        parsed["last_write"].as_h.transform_values(&.as_i64).should eq(expected)
      end
    end
  end

  describe "an agent stopped and then resumed" do
    it "stays live, though its session still records the stop" do
      with_live_process do |owner|
        start = [
          "start", "--ledger-session-id", "40",
          "--agent-id", "rs1", "--agent-type", "Explore",
        ]
        seed_start("rs1", 40_i64)
        seen_at("rs1")
        build_ledger_db([{40_i64, owner}])
        write_transcript("rs1", [clean_record])
        write_parent_transcript([cancel_record("rs1")])
        run_here(start)
        flush_wal

        parsed = reconcile_live(grace: "0")
        parsed["cancelled"].as_a.should be_empty
        parsed["running"]["40"].as_i.should eq(1)
        saved_row("rs1", 40_i64).status.should eq("running")
      end
    end

    # Holds the sweep on the first row with a pipe, and resumes the second
    # while the sweep still has it as it was.
    it "stays live when it is resumed during the sweep" do
      pipe = (SPEC_GALAXY_DIR / "held.jsonl").to_s
      Process.run("/usr/bin/mkfifo", [pipe]).success?.should be_true
      start = ["start", "--ledger-session-id", "47", "--agent-type", "Explore", "--agent-id"]
      ["held", "rs3"].each do |agent_id|
        seed_start(agent_id, 47_i64)
        seen_at(agent_id)
      end
      GalaxyAgents::Database.save_transcript_path(47_i64, "held", pipe)
      write_transcript("rs3", [clean_record])
      write_parent_transcript([cancel_record("rs3")])

      with_live_process do |owner|
        build_ledger_db([{47_i64, owner}])
        flush_wal

        # The shell's open returns once the sweep opens the pipe to read it.
        writer = Process.new(
          "/bin/dash", ["-c", %(exec 3>"$1"; echo opened; read -r go; echo '{}' >&3), "dash", pipe],
          input: Process::Redirect::Pipe, output: Process::Redirect::Pipe,
        )
        resumed = Channel(Nil).new
        spawn do
          writer.output.gets
          run_binary(start + ["rs3"])
          writer.input.puts "go"
          resumed.send(nil)
        end
        # A program, as the sweep has to run beside the resume.
        parsed = JSON.parse(run_binary(["reconcile"], extra_env: live_env("0"))[:output])
        resumed.receive
        writer.wait

        parsed["cancelled"].as_a.should be_empty
        saved_row("rs3", 47_i64).status.should eq("running")
      end
    ensure
      File.delete(pipe) if pipe && File.exists?(pipe)
    end

    it "leaves the count once it is stopped again" do
      with_live_process do |owner|
        seed_start("rs2", 41_i64)
        seen_at("rs2", "2026-08-14 21:23:19")
        build_ledger_db([{41_i64, owner}])
        write_transcript("rs2", [
          clean_record, clean_record(timestamp: "2026-08-14T21:23:20.000Z"),
        ])
        write_parent_transcript([
          cancel_record("rs2"),
          cancel_record("rs2", timestamp: "2026-08-14T21:30:00.000Z"),
        ])
        flush_wal

        parsed = reconcile_live(grace: "0")
        parsed["running"].as_h.has_key?("41").should be_false
        detail = saved_row("rs2", 41_i64)
        detail.status.should eq("canceled")
        detail.completed_at.should eq("2026-08-14 21:30:00")
      end
    end
  end

  describe "an agent's transcript path" do
    before_each do
      FileUtils.rm_rf((SPEC_CLAUDE_CONFIG_DIR / "projects").to_s)
    end

    it "is saved when the agent starts, before the file exists" do
      path = agent_transcript("tp1")
      run_here([
        "start", "--ledger-session-id", "42",
        "--agent-id", "tp1", "--agent-type", "Explore",
        "--parent-transcript-path", "#{File.dirname(File.dirname(path))}.jsonl",
      ])
      saved_row("tp1", 42_i64).transcript_path.should eq(path)
    end

    it "is found for a row without one, and kept until it goes quiet beside a newer copy" do
      with_live_process do |owner|
        seed_start("tp2", 43_i64)
        seen_at("tp2")
        build_ledger_db([{43_i64, owner}])
        write_transcript("tp2", [clean_record])
        flush_wal
        saved_row("tp2", 43_i64).transcript_path.should be_nil

        reconcile_live(grace: "0")
        path = agent_transcript("tp2")
        saved_row("tp2", 43_i64).transcript_path.should eq(path)
        saved_row("tp2", 43_i64).updated_at.should eq("2026-08-14 21:00:00")

        # A search would take this newer copy.
        newer = path.sub("11111111", "22222222")
        Dir.mkdir_p(File.dirname(newer))
        File.write(newer, clean_record + "\n")

        reconcile_live(grace: "0")
        saved_row("tp2", 43_i64).transcript_path.should eq(path)

        File.touch(path, Time.utc - 1.hour)
        reconcile_live(grace: "0")
        saved_row("tp2", 43_i64).transcript_path.should eq(newer)
        saved_row("tp2", 43_i64).updated_at.should eq("2026-08-14 21:00:00")
      end
    end

    it "follows a moved transcript to its copy, and the copy's later writes" do
      with_live_process do |owner|
        written = Time.unix_ms(Time.utc.to_unix_ms) - 2.hours
        start_written("mv1", 60_i64, written)
        build_ledger_db([{60_i64, owner}])
        flush_wal
        reconcile_live(grace: "30")["last_write"]["60"].as_i64.should eq(written.to_unix_ms)

        write_moved("mv1", [clean_record, clean_record], written + 1.hour)
        parsed = reconcile_live(grace: "30")
        parsed["last_write"]["60"].as_i64.should eq((written + 1.hour).to_unix_ms)
        saved_row("mv1", 60_i64).transcript_path.should eq(moved_transcript("mv1"))

        File.touch(moved_transcript("mv1"), written + 90.minutes)
        reconcile_live(grace: "30")["last_write"]["60"].as_i64
          .should eq((written + 90.minutes).to_unix_ms)
      end
    end

    it "follows a moved transcript under --dry-run, leaving the row alone" do
      with_live_process do |owner|
        written = Time.unix_ms(Time.utc.to_unix_ms) - 2.hours
        start_written("mv2", 61_i64, written)
        write_moved("mv2", [clean_record], written + 1.hour)
        build_ledger_db([{61_i64, owner}])
        flush_wal

        dry = JSON.parse(run_here(
          ["reconcile", "--dry-run"],
          extra_env: {"GALAXY_AGENTS_CLAUDE_COMMAND" => SPEC_LIVE_PROCESS_COMMAND},
        )[:output])
        dry["last_write"]["61"].as_i64.should eq((written + 1.hour).to_unix_ms)
        saved_row("mv2", 61_i64).transcript_path.should eq(agent_transcript("mv2"))
      end
    end

    it "keeps one written within 5 minutes, even beside a newer copy" do
      # Held here, as the example's transcript is well inside it.
      GalaxyAgents::CLI::MOVED_AFTER.should eq(5.minutes)
      with_live_process do |owner|
        written = Time.unix_ms(Time.utc.to_unix_ms) - 1.minute
        start_written("mv3", 62_i64, written)
        write_moved("mv3", [clean_record], written + 30.seconds)
        build_ledger_db([{62_i64, owner}])
        flush_wal

        reconcile_live(grace: "30")["last_write"]["62"].as_i64.should eq(written.to_unix_ms)
        saved_row("mv3", 62_i64).transcript_path.should eq(agent_transcript("mv3"))
      end
    end

    it "keeps a quiet one when no copy is newer" do
      with_live_process do |owner|
        written = Time.unix_ms(Time.utc.to_unix_ms) - 1.hour
        start_written("mv4", 63_i64, written)
        write_moved("mv4", [clean_record], written - 1.hour)

        # One the search can't come across, so all it finds is older.
        apart = (SPEC_GALAXY_DIR / "mv5.jsonl").to_s
        File.write(apart, clean_record + "\n")
        File.touch(apart, written)
        start_written("mv5", 64_i64, written - 1.hour)
        GalaxyAgents::Database.save_transcript_path(64_i64, "mv5", apart)

        build_ledger_db([{63_i64, owner}, {64_i64, owner}])
        flush_wal

        parsed = reconcile_live(grace: "30")
        parsed["last_write"].as_h.transform_values(&.as_i64).should eq({
          "63" => written.to_unix_ms,
          "64" => written.to_unix_ms,
        })
        saved_row("mv4", 63_i64).transcript_path.should eq(agent_transcript("mv4"))
        saved_row("mv5", 64_i64).transcript_path.should eq(apart)
      end
    end

    it "doesn't look again for a waiting agent's" do
      with_live_process do |owner|
        put_waiting("mv6", 65_i64)
        written = Time.utc - 1.hour
        File.touch(agent_transcript("mv6"), written)
        write_moved("mv6", [clean_record], written + 30.minutes)
        build_ledger_db([{65_i64, owner}])
        flush_wal

        reconcile_live(grace: "30")["waiting"]["65"].as_i.should eq(1)
        saved_row("mv6", 65_i64).transcript_path.should eq(agent_transcript("mv6"))
      end
    end

    it "closes a stop recorded by the session the transcript moved to" do
      with_live_process do |owner|
        written = Time.utc - 2.hours
        start_written("mv7", 66_i64, written)
        seen_at("mv7")
        write_moved("mv7", [
          clean_record, clean_record(timestamp: "2026-08-14T21:02:00.000Z"),
        ], written + 1.hour)
        session = File.dirname(File.dirname(moved_transcript("mv7")))
        File.write("#{session}.jsonl", cancel_record("mv7") + "\n")
        build_ledger_db([{66_i64, owner}])
        flush_wal

        parsed = reconcile_live(grace: "30")
        parsed["cancelled"].as_a.map(&.["agent_id"].as_s).should eq(["mv7"])
        saved_row("mv7", 66_i64).status.should eq("canceled")
      end
    end

    it "is looked for again when the saved one isn't there" do
      with_live_process do |owner|
        seed_start("tp3", 44_i64, parent_transcript_path: "/nowhere/session.jsonl")
        build_ledger_db([{44_i64, owner}])
        write_transcript("tp3", [clean_record])
        flush_wal

        JSON.parse(run_here(["reconcile", "--dry-run"])[:output])
        saved_row("tp3", 44_i64).transcript_path
          .should eq("/nowhere/session/subagents/agent-tp3.jsonl")

        reconcile_live(grace: "0")
        saved_row("tp3", 44_i64).transcript_path
          .should eq(agent_transcript("tp3"))
      end
    end
  end

  # A database an earlier version wrote: its live rows name no transcript, and
  # nothing in it needs changing first.
  it "closes a stop in a database from before transcript paths were saved" do
    ["", "-wal", "-shm"].each do |suffix|
      file = "#{SPEC_DATABASE_PATH}#{suffix}"
      File.delete(file) if File.exists?(file)
    end
    GalaxyAgents::Database.create_schema
    DB.open("sqlite3://#{SPEC_DATABASE_PATH}") do |db|
      db.exec("UPDATE schema_info SET value = '0.1.0' WHERE key = 'version'")
      ["old1", "old2"].each do |agent_id|
        db.exec("INSERT INTO agents (ledger_session_id, agent_id, agent_type, status, started_at, updated_at) " \
                "VALUES (45, ?, 'Explore', 'running', '2026-08-14 21:00:00', '2026-08-14 21:00:00')", agent_id)
      end
    end

    with_live_process do |owner|
      build_ledger_db([{45_i64, owner}])
      write_transcript("old1", [clean_record])
      write_transcript("old2", [clean_record])
      write_parent_transcript([cancel_record("old1")])

      parsed = reconcile_live(grace: "0")
      parsed["cancelled"].as_a.map(&.["agent_id"].as_s).should eq(["old1"])
      parsed["running"]["45"].as_i.should eq(1)

      closed = saved_row("old1", 45_i64)
      closed.status.should eq("canceled")
      closed.transcript_path.should eq(agent_transcript("old1"))
      saved_row("old2", 45_i64).transcript_path.should eq(agent_transcript("old2"))
    end
  end

  it "keeps what it had found when it runs out of time" do
    # Reading a pipe nobody writes to never ends.
    pipe = (SPEC_GALAXY_DIR / "never-ends.jsonl").to_s
    Process.run("/usr/bin/mkfifo", [pipe]).success?.should be_true
    writer = File.open(pipe, "r+")

    ["ot1", "ot2"].each do |agent_id|
      seed_start(agent_id, 46_i64)
      seen_at(agent_id)
    end
    GalaxyAgents::Database.save_transcript_path(46_i64, "ot2", pipe)
    write_transcript("ot1", [clean_record])
    write_parent_transcript([cancel_record("ot1")])

    with_live_process do |owner|
      build_ledger_db([{46_i64, owner}])
      flush_wal

      sweep = Process.new(
        BINARY_PATH.to_s, ["reconcile"],
        # The spec process's own flag would stop the program running.
        env: {"GALAXY_AGENTS_CLAUDE_COMMAND" => SPEC_LIVE_PROCESS_COMMAND, "GALAXY_AGENTS_SKIP_CLI" => nil},
        output: Process::Redirect::Close,
        error: Process::Redirect::Close,
      )
      begin
        deadline = Time.monotonic + 1.minute
        until saved_row("ot1", 46_i64).status == "canceled" || Time.monotonic > deadline
          sleep 25.milliseconds
        end
        sweep.terminated?.should be_false
      ensure
        sweep.terminate rescue nil
        sweep.wait
      end

      saved_row("ot1", 46_i64).status.should eq("canceled")
      saved_row("ot2", 46_i64).status.should eq("running")
    end
  ensure
    writer.try(&.close)
    File.delete(pipe) if pipe && File.exists?(pipe)
  end

  it "reports a declared death under --dry-run without writing" do
    with_live_process do |owner|
      seed_start("d1", 10_i64)
      build_ledger_db([{10_i64, owner}])
      write_transcript("d1", [error_record])
      flush_wal

      parsed = JSON.parse(run_here(
        ["reconcile", "--dry-run"],
        extra_env: {
          "GALAXY_AGENTS_CLAUDE_COMMAND" => SPEC_LIVE_PROCESS_COMMAND,
        },
      )[:output])
      parsed["failed"].as_a.size.should eq(1)

      saved_row("d1", 10_i64).status.should eq("running")
    end
  end
end
