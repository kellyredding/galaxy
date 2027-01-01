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
  run_binary([
    "start", "--ledger-session-id", lsid.to_s,
    "--agent-id", agent_id, "--agent-type", "Explore",
    "--parent-transcript-path", "#{File.dirname(File.dirname(agent_transcript(agent_id)))}.jsonl",
  ])
  write_transcript(agent_id, [clean_record])
  File.touch(agent_transcript(agent_id), written)
end

# An agent whose turn ended with background work "ci" outstanding.
private def put_waiting(agent_id : String, lsid : Int64)
  run_binary([
    "start", "--ledger-session-id", lsid.to_s,
    "--agent-id", agent_id, "--agent-type", "fork",
  ])
  write_transcript(agent_id, [launch_record("ci")])
  run_binary([
    "stop", "--ledger-session-id", lsid.to_s, "--agent-id", agent_id,
    "--agent-transcript-path", agent_transcript(agent_id),
    "--last-message-stdin",
  ], stdin: "CI is still running")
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

private def reconcile_live(grace : String) : JSON::Any
  JSON.parse(run_binary(
    ["reconcile"],
    extra_env: {
      "GALAXY_AGENTS_CLAUDE_COMMAND"        => SPEC_LIVE_PROCESS_COMMAND,
      "GALAXY_AGENTS_WAITING_GRACE_SECONDS" => grace,
    },
  )[:output])
end

private def show_agent(agent_id : String, lsid : String) : JSON::Any
  JSON.parse(run_binary([
    "show", "--ledger-session-id", lsid, "--agent-id", agent_id, "--json",
  ])[:output])
end

describe "CLI reconcile command", tags: "integration" do
  before_each do
    ledger = SPEC_LEDGER_DATABASE_PATH.to_s
    File.delete(ledger) if File.exists?(ledger)
  end

  it "sweeps an agent whose owner is gone" do
    gone = dead_pid
    run_binary([
      "start", "--ledger-session-id", "1",
      "--agent-id", "r1", "--agent-type", "Explore",
    ])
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

    detail = run_binary([
      "show", "--ledger-session-id", "1",
      "--agent-id", "r1", "--json",
    ])
    JSON.parse(detail[:output])["status"]
      .as_s.should eq("abandoned")
  end

  it "keeps an agent whose owner is a live claude" do
    with_live_process do |pid|
      run_binary([
        "start", "--ledger-session-id", "2",
        "--agent-id", "r2", "--agent-type", "Explore",
      ])
      build_ledger_db(
        [{2_i64, pid}],
        [{2_i64, pid, "2026-01-01 00:00:00"}],
      )
      flush_wal

      # The binary judges liveness by name, so it is told
      # which name this live process actually has.
      result = run_binary(
        ["reconcile"],
        extra_env: {
          "GALAXY_AGENTS_CLAUDE_COMMAND" => SPEC_LIVE_PROCESS_COMMAND,
        },
      )
      parsed = JSON.parse(result[:output])

      parsed["swept"].as_a.should be_empty
      parsed["running"]["2"].as_i.should eq(1)
    end
  end

  it "writes nothing under --dry-run" do
    gone = dead_pid
    run_binary([
      "start", "--ledger-session-id", "3",
      "--agent-id", "r3", "--agent-type", "Explore",
    ])
    build_ledger_db(
      [{3_i64, gone}],
      [{3_i64, gone, "2026-01-01 00:00:00"}],
    )
    flush_wal

    result = run_binary(["reconcile", "--dry-run"])
    parsed = JSON.parse(result[:output])

    parsed["dry_run"].as_bool.should be_true
    parsed["swept"].as_a.size.should eq(1)

    # Reported as sweepable, but still running on disk — and
    # the counts are honestly pre-sweep, which is what dry_run
    # announces.
    parsed["running"]["3"].as_i.should eq(1)

    detail = run_binary([
      "show", "--ledger-session-id", "3",
      "--agent-id", "r3", "--json",
    ])
    JSON.parse(detail[:output])["status"]
      .as_s.should eq("running")
  end

  it "reports being disabled rather than doing nothing" do
    gone = dead_pid
    run_binary([
      "start", "--ledger-session-id", "4",
      "--agent-id", "r4", "--agent-type", "Explore",
    ])
    build_ledger_db(
      [{4_i64, gone}],
      [{4_i64, gone, "2026-01-01 00:00:00"}],
    )
    flush_wal

    result = run_binary(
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

    detail = run_binary([
      "show", "--ledger-session-id", "4",
      "--agent-id", "r4", "--json",
    ])
    JSON.parse(detail[:output])["status"]
      .as_s.should eq("running")
  end

  it "succeeds with nothing to do" do
    build_ledger_db([] of Tuple(Int64, Int64?))

    result = run_binary(["reconcile"])
    result[:status].should eq(0)

    parsed = JSON.parse(result[:output])
    parsed["swept"].as_a.should be_empty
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

  it "counts no agents in a database that has none" do
    GalaxyAgents::Database.open { }

    result = run_binary(["reconcile"])

    result[:status].should eq(0)
    JSON.parse(result[:output])["running"].as_h.should be_empty
  end

  it "counts no agents when there is no database yet" do
    remove_database

    result = run_binary(["reconcile"])

    result[:status].should eq(0)
    JSON.parse(result[:output])["running"].as_h.should be_empty
  end

  it "documents itself in its own help" do
    result = run_binary(["reconcile", "--help"])
    result[:status].should eq(0)
    result[:output].should contain("--dry-run")
    result[:output].should contain(
      "GALAXY_AGENTS_SKIP_RECONCILE",
    )
    result[:output].should contain(%("last_write" gives, for each session))
    result[:output].should contain("in milliseconds since the epoch")
    result[:output].should contain(%("last_write":{"2":1796856338000}))
  end

  it "appears in the top-level command list" do
    result = run_binary(["--help"])
    result[:output].should contain("reconcile")
  end

  it "rejects an unknown option" do
    result = run_binary(["reconcile", "--nonsense"])
    result[:status].should eq(1)
    result[:error].should contain("Unknown option")
  end

  # End to end through the real binary: a declared death closes as
  # failed, carrying its reason and the time it actually died.
  it "closes a declared death as failed, with the reason" do
    with_live_process do |owner|
      run_binary([
        "start", "--ledger-session-id", "8",
        "--agent-id", "e1", "--agent-type", "Explore",
      ])
      build_ledger_db([{8_i64, owner}])
      write_transcript("e1", [error_record])
      flush_wal

      result = run_binary(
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

      detail = JSON.parse(run_binary([
        "show", "--ledger-session-id", "8",
        "--agent-id", "e1", "--json",
      ])[:output])
      detail["status"].as_s.should eq("failed")
      detail["last_message"].as_s.should contain("API Error")
    end
  end

  it "closes a cancellation the parent recorded" do
    with_live_process do |owner|
      run_binary([
        "start", "--ledger-session-id", "20",
        "--agent-id", "c1", "--agent-type", "Explore",
      ])
      seen_at("c1")
      build_ledger_db([{20_i64, owner}])
      write_transcript("c1", [clean_record])
      write_parent_transcript([cancel_record("c1")])
      flush_wal

      result = run_binary(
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

      detail = JSON.parse(run_binary([
        "show", "--ledger-session-id", "20",
        "--agent-id", "c1", "--json",
      ])[:output])
      detail["status"].as_s.should eq("canceled")
      detail["completed_at"].as_s
        .should eq("2026-08-14 21:05:00")
      detail["last_message"].as_s
        .should contain("stopped by request")
    end
  end

  it "reports a cancellation under --dry-run without writing" do
    with_live_process do |owner|
      run_binary([
        "start", "--ledger-session-id", "21",
        "--agent-id", "c2", "--agent-type", "Explore",
      ])
      seen_at("c2")
      build_ledger_db([{21_i64, owner}])
      write_transcript("c2", [clean_record])
      write_parent_transcript([cancel_record("c2")])
      flush_wal

      result = run_binary(
        ["reconcile", "--dry-run"],
        extra_env: {
          "GALAXY_AGENTS_CLAUDE_COMMAND" => SPEC_LIVE_PROCESS_COMMAND,
        },
      )
      parsed = JSON.parse(result[:output])
      parsed["cancelled"].as_a.size.should eq(1)
      # Still counted as running, because nothing was written.
      parsed["running"]["21"].as_i.should eq(1)

      detail = JSON.parse(run_binary([
        "show", "--ledger-session-id", "21",
        "--agent-id", "c2", "--json",
      ])[:output])
      detail["status"].as_s.should eq("running")
    end
  end

  # A cancellation naming a sibling must not take this row with
  # it — the marker is matched against one agent id.
  it "leaves an agent alone when a sibling was cancelled" do
    with_live_process do |owner|
      run_binary([
        "start", "--ledger-session-id", "22",
        "--agent-id", "keep-me", "--agent-type", "Explore",
      ])
      build_ledger_db([{22_i64, owner}])
      write_transcript("keep-me", [clean_record])
      write_parent_transcript([cancel_record("some-other")])
      flush_wal

      result = run_binary(
        ["reconcile"],
        extra_env: {
          "GALAXY_AGENTS_CLAUDE_COMMAND" => SPEC_LIVE_PROCESS_COMMAND,
        },
      )
      parsed = JSON.parse(result[:output])
      parsed["cancelled"].as_a.should be_empty
      parsed["running"]["22"].as_i.should eq(1)
    end
  end

  # Both signals present. The death the agent wrote about itself
  # wins, because it can say why.
  it "prefers a declared death over a cancellation" do
    with_live_process do |owner|
      run_binary([
        "start", "--ledger-session-id", "23",
        "--agent-id", "b1", "--agent-type", "Explore",
      ])
      build_ledger_db([{23_i64, owner}])
      write_transcript("b1", [error_record])
      write_parent_transcript([cancel_record("b1")])
      flush_wal

      result = run_binary(
        ["reconcile"],
        extra_env: {
          "GALAXY_AGENTS_CLAUDE_COMMAND" => SPEC_LIVE_PROCESS_COMMAND,
        },
      )
      parsed = JSON.parse(result[:output])
      parsed["failed"].as_a.size.should eq(1)
      parsed["cancelled"].as_a.should be_empty

      detail = JSON.parse(run_binary([
        "show", "--ledger-session-id", "23",
        "--agent-id", "b1", "--json",
      ])[:output])
      detail["status"].as_s.should eq("failed")
    end
  end

  # A cancelled agent whose owner also died: the cancellation is
  # the better answer, since it knows when and the sweep does
  # not.
  it "prefers a cancellation over sweeping a dead owner" do
    run_binary([
      "start", "--ledger-session-id", "24",
      "--agent-id", "c3", "--agent-type", "Explore",
    ])
    seen_at("c3")
    build_ledger_db([{24_i64, dead_pid}])
    write_transcript("c3", [clean_record])
    write_parent_transcript([cancel_record("c3")])
    flush_wal

    result = run_binary(["reconcile"])
    parsed = JSON.parse(result[:output])
    parsed["cancelled"].as_a.size.should eq(1)
    parsed["swept"].as_a.should be_empty

    detail = JSON.parse(run_binary([
      "show", "--ledger-session-id", "24",
      "--agent-id", "c3", "--json",
    ])[:output])
    detail["status"].as_s.should eq("canceled")
  end

  it "leaves a healthy agent alone under --dry-run and for real" do
    with_live_process do |owner|
      run_binary([
        "start", "--ledger-session-id", "9",
        "--agent-id", "h1", "--agent-type", "Explore",
      ])
      build_ledger_db([{9_i64, owner}])
      write_transcript("h1", [clean_record])
      flush_wal

      result = run_binary(
        ["reconcile"],
        extra_env: {
          "GALAXY_AGENTS_CLAUDE_COMMAND" => SPEC_LIVE_PROCESS_COMMAND,
        },
      )
      parsed = JSON.parse(result[:output])
      parsed["failed"].as_a.should be_empty
      parsed["swept"].as_a.should be_empty
      parsed["running"]["9"].as_i.should eq(1)
    end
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
        paused_at = show_agent("wf1", "30")["completed_at"].as_s

        parsed = reconcile_live(grace: "0")
        parsed["finished"].as_a.map(&.["agent_id"].as_s).should eq(["wf1"])
        parsed["running"].as_h.has_key?("30").should be_false

        detail = show_agent("wf1", "30")
        detail["status"].as_s.should eq("stopped")
        # Timed from the pause, not from the sweep seconds later.
        detail["completed_at"].as_s.should eq(paused_at)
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
        show_agent("wf2", "31")["status"].as_s.should eq("waiting")
      end
    end

    # The agent's last turn ended with a Monitor and a background Bash it never
    # stopped. It still counts as running, and is reported apart as waiting,
    # naming the work it waits on.
    it "reports a finished agent's unclosed Monitor and Bash as what it waits on" do
      with_live_process do |owner|
        run_binary([
          "start", "--ledger-session-id", "35",
          "--agent-id", "wf6", "--agent-type", "general-purpose",
        ])
        write_transcript("wf6",
          described_launch("b1bly7l1d", "post-rebase make check finishing",
            tool: "Monitor", timestamp: "2026-12-09T22:45:34.743Z") +
          described_launch("bu39b3uvr", "Wait until make check exits",
            timestamp: "2026-12-09T22:45:38.610Z") +
          [clean_record])
        run_binary([
          "stop", "--ledger-session-id", "35", "--agent-id", "wf6",
          "--agent-transcript-path", agent_transcript("wf6"),
          "--last-message-stdin",
        ], stdin: "Landed; the checks passed.")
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

        show_agent("wf6", "35")["status"].as_s.should eq("waiting")
      end
    end

    it "reports no waiting work once the agent is finished" do
      with_live_process do |owner|
        put_waiting("wf7", 36_i64)
        build_ledger_db([{36_i64, owner}])
        write_parent_transcript([notification_record("ci")])
        age_waiting("wf7", 36_i64)
        flush_wal

        parsed = reconcile_live(grace: "0")
        parsed["waiting"].as_h.has_key?("36").should be_false
        parsed["waiting_on"].as_h.has_key?("36").should be_false
      end
    end

    it "keeps waiting while a just-woken agent may still be starting" do
      with_live_process do |owner|
        put_waiting("wf3", 32_i64)
        build_ledger_db([{32_i64, owner}])
        File.write(agent_transcript("wf3"), notification_record("ci") + "\n", mode: "a")
        flush_wal

        parsed = reconcile_live(grace: "30")
        parsed["finished"].as_a.should be_empty
        show_agent("wf3", "32")["status"].as_s.should eq("waiting")
      end
    end

    it "is finished once it has waited longer than anything should" do
      with_live_process do |owner|
        put_waiting("wf5", 34_i64)
        build_ledger_db([{34_i64, owner}])
        age_waiting("wf5", 34_i64)
        flush_wal

        parsed = JSON.parse(run_binary(
          ["reconcile"],
          extra_env: {
            "GALAXY_AGENTS_CLAUDE_COMMAND"   => SPEC_LIVE_PROCESS_COMMAND,
            "GALAXY_AGENTS_MAX_WAIT_SECONDS" => "1",
          },
        )[:output])
        parsed["finished"].as_a.map(&.["agent_id"].as_s).should eq(["wf5"])
        show_agent("wf5", "34")["status"].as_s.should eq("stopped")
      end
    end

    it "is swept when its owner is gone" do
      put_waiting("wf4", 33_i64)
      build_ledger_db([{33_i64, dead_pid}])
      flush_wal

      parsed = JSON.parse(run_binary(["reconcile"])[:output])
      parsed["swept"].as_a.map(&.["agent_id"].as_s).should eq(["wf4"])
      show_agent("wf4", "33")["status"].as_s.should eq("abandoned")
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
          run_binary([
            "start", "--ledger-session-id", lsid.to_s,
            "--agent-id", agent_id, "--agent-type", "Explore",
          ])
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
          run_binary([
            "start", "--ledger-session-id", lsid.to_s,
            "--agent-id", agent_id, "--agent-type", "Explore",
          ])
          seen_at(agent_id)
          write_transcript(agent_id, [record])
          File.touch(agent_transcript(agent_id), written)
        end
        run_binary([
          "start", "--ledger-session-id", "53",
          "--agent-id", "nowhere", "--agent-type", "Explore",
        ])
        write_parent_transcript([cancel_record("stopped")])
        File.chmod(agent_transcript("locked"), 0o000)
        build_ledger_db([{52_i64, owner}, {53_i64, owner}, {54_i64, dead_pid}])
        flush_wal

        expected = {"52" => working.to_unix_ms}
        dry = JSON.parse(run_binary(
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

    it "is empty when nothing runs" do
      build_ledger_db([] of Tuple(Int64, Int64?))
      GalaxyAgents::Database.open { }

      reconcile_live(grace: "30")["last_write"].as_h.should be_empty
    end
  end

  describe "an agent stopped and then resumed" do
    it "stays live, though its session still records the stop" do
      with_live_process do |owner|
        start = [
          "start", "--ledger-session-id", "40",
          "--agent-id", "rs1", "--agent-type", "Explore",
        ]
        run_binary(start)
        seen_at("rs1")
        build_ledger_db([{40_i64, owner}])
        write_transcript("rs1", [clean_record])
        write_parent_transcript([cancel_record("rs1")])
        run_binary(start)
        flush_wal

        parsed = reconcile_live(grace: "0")
        parsed["cancelled"].as_a.should be_empty
        parsed["running"]["40"].as_i.should eq(1)
        show_agent("rs1", "40")["status"].as_s.should eq("running")
      end
    end

    # Holds the sweep on the first row with a pipe, and resumes the second
    # while the sweep still has it as it was.
    it "stays live when it is resumed during the sweep" do
      pipe = (SPEC_GALAXY_DIR / "held.jsonl").to_s
      Process.run("/usr/bin/mkfifo", [pipe]).success?.should be_true
      start = ["start", "--ledger-session-id", "47", "--agent-type", "Explore", "--agent-id"]
      ["held", "rs3"].each do |agent_id|
        run_binary(start + [agent_id])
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
        parsed = reconcile_live(grace: "0")
        resumed.receive
        writer.wait

        parsed["cancelled"].as_a.should be_empty
        show_agent("rs3", "47")["status"].as_s.should eq("running")
      end
    ensure
      File.delete(pipe) if pipe && File.exists?(pipe)
    end

    it "leaves the count once it is stopped again" do
      with_live_process do |owner|
        run_binary([
          "start", "--ledger-session-id", "41",
          "--agent-id", "rs2", "--agent-type", "Explore",
        ])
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
        detail = show_agent("rs2", "41")
        detail["status"].as_s.should eq("canceled")
        detail["completed_at"].as_s.should eq("2026-08-14 21:30:00")
      end
    end
  end

  describe "an agent's transcript path" do
    before_each do
      FileUtils.rm_rf((SPEC_CLAUDE_CONFIG_DIR / "projects").to_s)
    end

    it "is saved when the agent starts, before the file exists" do
      path = agent_transcript("tp1")
      run_binary([
        "start", "--ledger-session-id", "42",
        "--agent-id", "tp1", "--agent-type", "Explore",
        "--parent-transcript-path", "#{File.dirname(File.dirname(path))}.jsonl",
      ])
      show_agent("tp1", "42")["transcript_path"].as_s.should eq(path)
    end

    it "is found for a row without one, and kept until it goes quiet beside a newer copy" do
      with_live_process do |owner|
        run_binary([
          "start", "--ledger-session-id", "43",
          "--agent-id", "tp2", "--agent-type", "Explore",
        ])
        seen_at("tp2")
        build_ledger_db([{43_i64, owner}])
        write_transcript("tp2", [clean_record])
        flush_wal
        show_agent("tp2", "43")["transcript_path"].raw.should be_nil

        reconcile_live(grace: "0")
        path = agent_transcript("tp2")
        show_agent("tp2", "43")["transcript_path"].as_s.should eq(path)
        GalaxyAgents::Database.get_agent(43_i64, "tp2")
          .not_nil!.updated_at.should eq("2026-08-14 21:00:00")

        # A search would take this newer copy.
        newer = path.sub("11111111", "22222222")
        Dir.mkdir_p(File.dirname(newer))
        File.write(newer, clean_record + "\n")

        reconcile_live(grace: "0")
        show_agent("tp2", "43")["transcript_path"].as_s.should eq(path)

        File.touch(path, Time.utc - 1.hour)
        reconcile_live(grace: "0")
        show_agent("tp2", "43")["transcript_path"].as_s.should eq(newer)
        GalaxyAgents::Database.get_agent(43_i64, "tp2")
          .not_nil!.updated_at.should eq("2026-08-14 21:00:00")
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
        show_agent("mv1", "60")["transcript_path"].as_s.should eq(moved_transcript("mv1"))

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

        dry = JSON.parse(run_binary(
          ["reconcile", "--dry-run"],
          extra_env: {"GALAXY_AGENTS_CLAUDE_COMMAND" => SPEC_LIVE_PROCESS_COMMAND},
        )[:output])
        dry["last_write"]["61"].as_i64.should eq((written + 1.hour).to_unix_ms)
        show_agent("mv2", "61")["transcript_path"].as_s.should eq(agent_transcript("mv2"))
      end
    end

    it "keeps one written within 5 minutes, even beside a newer copy" do
      with_live_process do |owner|
        written = Time.unix_ms(Time.utc.to_unix_ms) - 4.minutes
        start_written("mv3", 62_i64, written)
        write_moved("mv3", [clean_record], written + 3.minutes)
        build_ledger_db([{62_i64, owner}])
        flush_wal

        reconcile_live(grace: "30")["last_write"]["62"].as_i64.should eq(written.to_unix_ms)
        show_agent("mv3", "62")["transcript_path"].as_s.should eq(agent_transcript("mv3"))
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
        show_agent("mv4", "63")["transcript_path"].as_s.should eq(agent_transcript("mv4"))
        show_agent("mv5", "64")["transcript_path"].as_s.should eq(apart)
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
        show_agent("mv6", "65")["transcript_path"].as_s.should eq(agent_transcript("mv6"))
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
        show_agent("mv7", "66")["status"].as_s.should eq("canceled")
      end
    end

    it "is looked for again when the saved one isn't there" do
      with_live_process do |owner|
        run_binary([
          "start", "--ledger-session-id", "44",
          "--agent-id", "tp3", "--agent-type", "Explore",
          "--parent-transcript-path", "/nowhere/session.jsonl",
        ])
        build_ledger_db([{44_i64, owner}])
        write_transcript("tp3", [clean_record])
        flush_wal

        JSON.parse(run_binary(["reconcile", "--dry-run"])[:output])
        show_agent("tp3", "44")["transcript_path"].as_s
          .should eq("/nowhere/session/subagents/agent-tp3.jsonl")

        reconcile_live(grace: "0")
        show_agent("tp3", "44")["transcript_path"].as_s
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

      closed = show_agent("old1", "45")
      closed["status"].as_s.should eq("canceled")
      closed["transcript_path"].as_s.should eq(agent_transcript("old1"))
      show_agent("old2", "45")["transcript_path"].as_s.should eq(agent_transcript("old2"))
    end
  end

  it "keeps what it had found when it runs out of time" do
    # Reading a pipe nobody writes to never ends.
    pipe = (SPEC_GALAXY_DIR / "never-ends.jsonl").to_s
    Process.run("/usr/bin/mkfifo", [pipe]).success?.should be_true
    writer = File.open(pipe, "r+")

    ["ot1", "ot2"].each do |agent_id|
      run_binary([
        "start", "--ledger-session-id", "46",
        "--agent-id", agent_id, "--agent-type", "Explore",
      ])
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
        env: {"GALAXY_AGENTS_CLAUDE_COMMAND" => SPEC_LIVE_PROCESS_COMMAND},
        output: Process::Redirect::Close,
        error: Process::Redirect::Close,
      )
      begin
        deadline = Time.monotonic + 1.minute
        until show_agent("ot1", "46")["status"].as_s == "canceled" || Time.monotonic > deadline
          sleep 25.milliseconds
        end
        sweep.terminated?.should be_false
      ensure
        sweep.terminate rescue nil
        sweep.wait
      end

      show_agent("ot1", "46")["status"].as_s.should eq("canceled")
      show_agent("ot2", "46")["status"].as_s.should eq("running")
    end
  ensure
    writer.try(&.close)
    File.delete(pipe) if pipe && File.exists?(pipe)
  end

  it "reports a declared death under --dry-run without writing" do
    with_live_process do |owner|
      run_binary([
        "start", "--ledger-session-id", "10",
        "--agent-id", "d1", "--agent-type", "Explore",
      ])
      build_ledger_db([{10_i64, owner}])
      write_transcript("d1", [error_record])
      flush_wal

      parsed = JSON.parse(run_binary(
        ["reconcile", "--dry-run"],
        extra_env: {
          "GALAXY_AGENTS_CLAUDE_COMMAND" => SPEC_LIVE_PROCESS_COMMAND,
        },
      )[:output])
      parsed["failed"].as_a.size.should eq(1)

      detail = JSON.parse(run_binary([
        "show", "--ledger-session-id", "10",
        "--agent-id", "d1", "--json",
      ])[:output])
      detail["status"].as_s.should eq("running")
    end
  end
end
