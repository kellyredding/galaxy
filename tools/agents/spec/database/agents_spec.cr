require "../spec_helper"

describe GalaxyAgents::Database do
  before_each do
    db_path = GalaxyAgents::Database.database_path
    File.delete(db_path) if File.exists?(db_path)
  end

  describe ".start_agent" do
    it "inserts a new running agent" do
      result = GalaxyAgents::Database.start_agent(
        1_i64, "abc123", "Explore", "Find files",
      )
      result.should_not be_nil

      agent = GalaxyAgents::Database.get_agent(
        1_i64, "abc123",
      )
      agent.should_not be_nil
      a = agent.not_nil!
      a.agent_id.should eq("abc123")
      a.agent_type.should eq("Explore")
      a.status.should eq("running")
      a.description.should eq("Find files")
    end

    it "upserts duplicate agent_id and returns id" do
      r1 = GalaxyAgents::Database.start_agent(
        1_i64, "abc123", "Explore", "First desc",
      )
      r1.should_not be_nil

      r2 = GalaxyAgents::Database.start_agent(
        1_i64, "abc123", "Explore", "Updated desc",
      )
      r2.should_not be_nil
      r2.should eq(r1)
    end

    it "updates description on duplicate start" do
      GalaxyAgents::Database.start_agent(
        1_i64, "abc123", "Explore", "First desc",
      )
      GalaxyAgents::Database.start_agent(
        1_i64, "abc123", "Explore", "Updated desc",
      )

      agent = GalaxyAgents::Database.get_agent(
        1_i64, "abc123",
      )
      agent.not_nil!.description.should eq(
        "Updated desc",
      )
    end

    it "keeps the description when a later start has none" do
      GalaxyAgents::Database.start_agent(
        1_i64, "abc123", "Explore", "First desc",
      )
      GalaxyAgents::Database.start_agent(
        1_i64, "abc123", "Explore", nil,
      )

      agent = GalaxyAgents::Database.get_agent(
        1_i64, "abc123",
      )
      agent.not_nil!.description.should eq(
        "First desc",
      )
    end

    it "fills in a description a later start supplies" do
      GalaxyAgents::Database.start_agent(
        1_i64, "abc123", "Explore", nil,
      )
      GalaxyAgents::Database.start_agent(
        1_i64, "abc123", "Explore", "Late desc",
      )

      agent = GalaxyAgents::Database.get_agent(
        1_i64, "abc123",
      )
      agent.not_nil!.description.should eq(
        "Late desc",
      )
    end

    it "keeps status running on duplicate start" do
      GalaxyAgents::Database.start_agent(
        1_i64, "abc123", "Explore", "First desc",
      )
      GalaxyAgents::Database.start_agent(
        1_i64, "abc123", "Explore", "Updated desc",
      )

      agent = GalaxyAgents::Database.get_agent(
        1_i64, "abc123",
      )
      agent.not_nil!.status.should eq("running")
    end

    it "returns a resumed agent to running" do
      GalaxyAgents::Database.start_agent(
        1_i64, "abc123", "Explore", "First desc",
      )
      GalaxyAgents::Database.stop_agent(
        1_i64, "abc123",
        status: "stopped",
        duration_ms: 1234_i64,
      )

      GalaxyAgents::Database.start_agent(
        1_i64, "abc123", "Explore", nil,
      )

      agent = GalaxyAgents::Database.get_agent(
        1_i64, "abc123",
      ).not_nil!
      agent.status.should eq("running")
      agent.completed_at.should be_nil
      agent.duration_ms.should be_nil
    end

    it "preserves other fields on duplicate start" do
      GalaxyAgents::Database.start_agent(
        1_i64, "abc123", "Explore", "First desc",
      )
      original = GalaxyAgents::Database.get_agent(
        1_i64, "abc123",
      ).not_nil!

      GalaxyAgents::Database.start_agent(
        1_i64, "abc123", "Explore", "Updated desc",
      )
      updated = GalaxyAgents::Database.get_agent(
        1_i64, "abc123",
      ).not_nil!

      updated.agent_type.should eq(
        original.agent_type,
      )
      updated.started_at.should eq(
        original.started_at,
      )
    end

    it "keeps the transcript path, and takes a resume's new one" do
      GalaxyAgents::Database.start_agent(
        1_i64, "abc123", "Explore", nil, "/a.jsonl",
      )
      GalaxyAgents::Database.start_agent(
        1_i64, "abc123", "Explore",
      )
      GalaxyAgents::Database.get_agent(1_i64, "abc123")
        .not_nil!.transcript_path.should eq("/a.jsonl")

      GalaxyAgents::Database.start_agent(
        1_i64, "abc123", "Explore", nil, "/b.jsonl",
      )
      GalaxyAgents::Database.get_agent(1_i64, "abc123")
        .not_nil!.transcript_path.should eq("/b.jsonl")
    end

    it "moves updated_at on a resume" do
      GalaxyAgents::Database.start_agent(1_i64, "abc123", "Explore")
      seen_at("abc123")

      GalaxyAgents::Database.start_agent(1_i64, "abc123", "Explore")
      agent = GalaxyAgents::Database.get_agent(1_i64, "abc123").not_nil!
      agent.updated_at.should_not eq("2026-08-14 21:00:00")
      agent.started_at.should eq("2026-08-14 21:00:00")
    end

    it "returns nil for invalid session" do
      result = GalaxyAgents::Database.start_agent(
        0_i64, "abc123", "Explore",
      )
      result.should be_nil
    end

    it "allows same agent_id in different sessions" do
      r1 = GalaxyAgents::Database.start_agent(
        1_i64, "abc123", "Explore",
      )
      r2 = GalaxyAgents::Database.start_agent(
        2_i64, "abc123", "Explore",
      )
      r1.should_not be_nil
      r2.should_not be_nil
    end
  end

  describe ".save_transcript_path" do
    it "keeps the path without moving updated_at" do
      GalaxyAgents::Database.start_agent(1_i64, "abc123", "Explore")
      seen_at("abc123")

      GalaxyAgents::Database.save_transcript_path(1_i64, "abc123", "/a.jsonl")
      agent = GalaxyAgents::Database.get_agent(1_i64, "abc123").not_nil!
      agent.transcript_path.should eq("/a.jsonl")
      agent.updated_at.should eq("2026-08-14 21:00:00")
    end
  end

  describe ".stop_agent" do
    it "keeps the saved transcript path when the stop names none" do
      GalaxyAgents::Database.start_agent(
        1_i64, "abc123", "Explore", nil, "/a.jsonl",
      )
      GalaxyAgents::Database.stop_agent(1_i64, "abc123", "canceled")

      GalaxyAgents::Database.get_agent(1_i64, "abc123")
        .not_nil!.transcript_path.should eq("/a.jsonl")
    end

    it "updates a running agent to stopped" do
      GalaxyAgents::Database.start_agent(
        1_i64, "abc123", "Explore",
      )

      result = GalaxyAgents::Database.stop_agent(
        1_i64, "abc123",
        status: "stopped",
        prompt: "Search for files",
        last_message: "Found 15 files",
        transcript_path: "/tmp/transcript.jsonl",
        duration_ms: 12_450_i64,
      )
      result.should be_true

      agent = GalaxyAgents::Database.get_agent(
        1_i64, "abc123",
      )
      agent.should_not be_nil
      a = agent.not_nil!
      a.status.should eq("stopped")
      a.prompt.should eq("Search for files")
      a.last_message.should eq("Found 15 files")
      a.transcript_path.should eq(
        "/tmp/transcript.jsonl",
      )
      a.duration_ms.should eq(12_450_i64)
      a.completed_at.should_not be_nil
    end

    it "updates a running agent to failed" do
      GalaxyAgents::Database.start_agent(
        1_i64, "abc123", "Explore",
      )

      result = GalaxyAgents::Database.stop_agent(
        1_i64, "abc123",
        status: "failed",
        duration_ms: 3_200_i64,
      )
      result.should be_true

      agent = GalaxyAgents::Database.get_agent(
        1_i64, "abc123",
      )
      agent.should_not be_nil
      agent.not_nil!.status.should eq("failed")
    end

    it "returns false if agent not found" do
      result = GalaxyAgents::Database.stop_agent(
        1_i64, "nonexistent",
        status: "stopped",
      )
      result.should be_false
    end

    it "returns true on already-stopped agent" do
      GalaxyAgents::Database.start_agent(
        1_i64, "abc123", "Explore",
      )
      GalaxyAgents::Database.stop_agent(
        1_i64, "abc123",
        status: "stopped",
        last_message: "First msg",
      )

      result = GalaxyAgents::Database.stop_agent(
        1_i64, "abc123", status: "stopped")
      result.should be_true
    end

    it "updates non-blank fields on stopped agent" do
      GalaxyAgents::Database.start_agent(
        1_i64, "abc123", "Explore",
      )
      GalaxyAgents::Database.stop_agent(
        1_i64, "abc123",
        status: "stopped",
        last_message: "First msg",
      )

      GalaxyAgents::Database.stop_agent(
        1_i64, "abc123",
        status: "stopped",
        prompt: "New prompt",
        last_message: "Second msg",
      )

      a = GalaxyAgents::Database.get_agent(
        1_i64, "abc123",
      ).not_nil!
      a.prompt.should eq("New prompt")
      a.last_message.should eq("Second msg")
    end

    it "does not blank existing values on stop" do
      GalaxyAgents::Database.start_agent(
        1_i64, "abc123", "Explore",
      )
      GalaxyAgents::Database.stop_agent(
        1_i64, "abc123",
        status: "stopped",
        prompt: "Original prompt",
        last_message: "Original msg",
        transcript_path: "/tmp/t.jsonl",
      )

      # Second stop with blank fields
      GalaxyAgents::Database.stop_agent(
        1_i64, "abc123",
        status: "stopped",
        prompt: nil,
        last_message: nil,
        transcript_path: nil,
      )

      a = GalaxyAgents::Database.get_agent(
        1_i64, "abc123",
      ).not_nil!
      a.prompt.should eq("Original prompt")
      a.last_message.should eq("Original msg")
      a.transcript_path.should eq("/tmp/t.jsonl")
    end

    it "does not change status on idempotent stop" do
      GalaxyAgents::Database.start_agent(
        1_i64, "abc123", "Explore",
      )
      GalaxyAgents::Database.stop_agent(
        1_i64, "abc123", status: "stopped")

      GalaxyAgents::Database.stop_agent(
        1_i64, "abc123", status: "failed")

      a = GalaxyAgents::Database.get_agent(
        1_i64, "abc123",
      ).not_nil!
      a.status.should eq("stopped")
    end

    it "returns true on already-failed agent" do
      GalaxyAgents::Database.start_agent(
        1_i64, "abc123", "Explore",
      )
      GalaxyAgents::Database.stop_agent(
        1_i64, "abc123", status: "failed")

      result = GalaxyAgents::Database.stop_agent(
        1_i64, "abc123",
        status: "stopped",
        prompt: "New prompt",
      )
      result.should be_true

      a = GalaxyAgents::Database.get_agent(
        1_i64, "abc123",
      ).not_nil!
      a.status.should eq("failed")
      a.prompt.should eq("New prompt")
    end

    it "returns true on already-abandoned agent" do
      GalaxyAgents::Database.start_agent(
        1_i64, "abc123", "Explore",
      )
      GalaxyAgents::Database.abandon_running(1_i64)

      result = GalaxyAgents::Database.stop_agent(
        1_i64, "abc123",
        status: "stopped",
        last_message: "Late msg",
      )
      result.should be_true

      a = GalaxyAgents::Database.get_agent(
        1_i64, "abc123",
      ).not_nil!
      a.status.should eq("abandoned")
      a.last_message.should eq("Late msg")
    end

    it "returns false on non-existent agent" do
      result = GalaxyAgents::Database.stop_agent(
        1_i64, "nonexistent",
        status: "stopped",
      )
      result.should be_false
    end

    # The session id is resolved again at stop time and can land
    # somewhere other than where the start recorded it. Before
    # the agent_id fallback the keyed update matched nothing,
    # the caller's stderr was closed, and the row stayed running
    # forever with nothing recording the miss.
    it "completes a row whose session id has moved" do
      GalaxyAgents::Database.start_agent(
        1_i64, "abc123", "Explore",
      )

      result = GalaxyAgents::Database.stop_agent(
        99_i64, "abc123",
        status: "stopped",
        last_message: "done",
      )
      result.should be_true

      a = GalaxyAgents::Database.get_agent(
        1_i64, "abc123",
      ).not_nil!
      a.status.should eq("stopped")
      a.last_message.should eq("done")
      a.completed_at.should_not be_nil
    end

    # The unique key is (ledger_session_id, agent_id), so the
    # schema alone does not forbid one agent_id under two
    # sessions. Being unambiguous is what makes the fallback
    # safe, so when it is not, it must decline rather than pick.
    it "declines to guess when an agent id is ambiguous" do
      GalaxyAgents::Database.start_agent(
        1_i64, "dupe", "Explore",
      )
      GalaxyAgents::Database.start_agent(
        2_i64, "dupe", "Explore",
      )

      result = GalaxyAgents::Database.stop_agent(
        99_i64, "dupe",
        status: "stopped",
        last_message: "done",
      )
      result.should be_false

      GalaxyAgents::Database.get_agent(
        1_i64, "dupe",
      ).not_nil!.status.should eq("running")
      GalaxyAgents::Database.get_agent(
        2_i64, "dupe",
      ).not_nil!.status.should eq("running")
    end

    # A start that landed under one session and a stop that
    # resolves to another must not create a second row.
    it "does not insert a row when the id is unknown" do
      GalaxyAgents::Database.stop_agent(
        7_i64, "never-started",
        status: "stopped",
        last_message: "done",
      ).should be_false

      GalaxyAgents::Database.get_agent(
        7_i64, "never-started",
      ).should be_nil
    end

    it "keeps a waiting agent's prompt and last message when the close brings none" do
      GalaxyAgents::Database.start_agent(1_i64, "abc123", "fork")
      GalaxyAgents::Database.wait_agent(
        1_i64, "abc123", prompt: "Watch CI", last_message: "CI is still running")

      GalaxyAgents::Database.stop_agent(1_i64, "abc123", "stopped").should be_true

      a = GalaxyAgents::Database.get_agent(1_i64, "abc123").not_nil!
      {a.prompt, a.last_message}.should eq({"Watch CI", "CI is still running"})
    end

    it "replaces a waiting agent's prompt and last message with the close's" do
      GalaxyAgents::Database.start_agent(1_i64, "abc123", "fork")
      GalaxyAgents::Database.wait_agent(
        1_i64, "abc123", prompt: "Watch CI", last_message: "CI is still running")

      GalaxyAgents::Database.stop_agent(
        1_i64, "abc123", "stopped", prompt: "Watch the deploy", last_message: "All green").should be_true

      a = GalaxyAgents::Database.get_agent(1_i64, "abc123").not_nil!
      {a.prompt, a.last_message}.should eq({"Watch the deploy", "All green"})
    end

    it "keeps them when a close that brings none finds a moved session id" do
      GalaxyAgents::Database.start_agent(1_i64, "abc123", "fork")
      GalaxyAgents::Database.wait_agent(
        1_i64, "abc123", prompt: "Watch CI", last_message: "CI is still running")

      GalaxyAgents::Database.stop_agent(99_i64, "abc123", "stopped").should be_true

      a = GalaxyAgents::Database.get_agent(1_i64, "abc123").not_nil!
      {a.prompt, a.last_message}.should eq({"Watch CI", "CI is still running"})
    end

    it "replaces them when a close that finds a moved session id brings new ones" do
      GalaxyAgents::Database.start_agent(1_i64, "abc123", "fork")
      GalaxyAgents::Database.wait_agent(
        1_i64, "abc123", prompt: "Watch CI", last_message: "CI is still running")

      GalaxyAgents::Database.stop_agent(
        99_i64, "abc123", "stopped", prompt: "Watch the deploy", last_message: "All green").should be_true

      a = GalaxyAgents::Database.get_agent(1_i64, "abc123").not_nil!
      {a.prompt, a.last_message}.should eq({"Watch the deploy", "All green"})
    end

    # A resume leaves the earlier stop's text on the row, so a close that
    # brings nothing ends the new life with it.
    it "keeps a resumed agent's earlier text until a close brings new" do
      GalaxyAgents::Database.start_agent(1_i64, "abc123", "Explore")
      GalaxyAgents::Database.stop_agent(
        1_i64, "abc123", "stopped", prompt: "Find files", last_message: "Found 15")

      GalaxyAgents::Database.start_agent(1_i64, "abc123", "Explore")
      a = GalaxyAgents::Database.get_agent(1_i64, "abc123").not_nil!
      {a.status, a.prompt, a.last_message}.should eq({"running", "Find files", "Found 15"})

      GalaxyAgents::Database.stop_agent(1_i64, "abc123", "failed")
      a = GalaxyAgents::Database.get_agent(1_i64, "abc123").not_nil!
      {a.status, a.prompt, a.last_message}.should eq({"failed", "Find files", "Found 15"})

      GalaxyAgents::Database.start_agent(1_i64, "abc123", "Explore")
      GalaxyAgents::Database.stop_agent(1_i64, "abc123", "stopped", last_message: "Found 20")
      a = GalaxyAgents::Database.get_agent(1_i64, "abc123").not_nil!
      {a.status, a.prompt, a.last_message}.should eq({"stopped", "Find files", "Found 20"})
    end
  end

  describe ".abandon_running" do
    it "marks all running agents as abandoned" do
      GalaxyAgents::Database.start_agent(
        1_i64, "a1", "Explore",
      )
      GalaxyAgents::Database.start_agent(
        1_i64, "a2", "general-purpose",
      )
      # Stop one so it shouldn't be abandoned
      GalaxyAgents::Database.stop_agent(
        1_i64, "a2", status: "stopped")
      GalaxyAgents::Database.start_agent(
        1_i64, "a3", "Explore",
      )

      abandoned = GalaxyAgents::Database.abandon_running(
        1_i64,
      )
      abandoned.size.should eq(2)

      ids = abandoned.map(&.agent_id).sort
      ids.should eq(["a1", "a3"])

      # Verify in DB
      a1 = GalaxyAgents::Database.get_agent(
        1_i64, "a1",
      )
      a1.not_nil!.status.should eq("abandoned")

      a2 = GalaxyAgents::Database.get_agent(
        1_i64, "a2",
      )
      a2.not_nil!.status.should eq("stopped")

      a3 = GalaxyAgents::Database.get_agent(
        1_i64, "a3",
      )
      a3.not_nil!.status.should eq("abandoned")
    end

    it "returns empty array when no running agents" do
      abandoned = GalaxyAgents::Database.abandon_running(
        1_i64,
      )
      abandoned.should be_empty
    end

    it "returns empty for invalid session" do
      abandoned = GalaxyAgents::Database.abandon_running(
        0_i64,
      )
      abandoned.should be_empty
    end
  end

  describe ".abandon_agent" do
    it "marks a single running agent as abandoned" do
      GalaxyAgents::Database.start_agent(
        1_i64, "a1", "Explore",
      )
      GalaxyAgents::Database.start_agent(
        1_i64, "a2", "general-purpose",
      )

      result = GalaxyAgents::Database.abandon_agent(
        1_i64, "a1",
      )
      result.should_not be_nil
      result.not_nil!.agent_id.should eq("a1")

      a1 = GalaxyAgents::Database.get_agent(
        1_i64, "a1",
      )
      a1.not_nil!.status.should eq("abandoned")

      # a2 is untouched
      a2 = GalaxyAgents::Database.get_agent(
        1_i64, "a2",
      )
      a2.not_nil!.status.should eq("running")
    end

    it "writes completed_at and duration_ms" do
      GalaxyAgents::Database.start_agent(
        1_i64, "a1", "Explore",
      )

      GalaxyAgents::Database.abandon_agent(
        1_i64, "a1",
      )

      a = GalaxyAgents::Database.get_agent(
        1_i64, "a1",
      ).not_nil!
      a.completed_at.should_not be_nil
      a.duration_ms.should_not be_nil
    end

    it "returns nil when agent is already terminal" do
      GalaxyAgents::Database.start_agent(
        1_i64, "a1", "Explore",
      )
      GalaxyAgents::Database.stop_agent(
        1_i64, "a1", status: "stopped")

      result = GalaxyAgents::Database.abandon_agent(
        1_i64, "a1",
      )
      result.should be_nil

      # Status unchanged
      a = GalaxyAgents::Database.get_agent(
        1_i64, "a1",
      )
      a.not_nil!.status.should eq("stopped")
    end

    it "returns nil when agent does not exist" do
      result = GalaxyAgents::Database.abandon_agent(
        1_i64, "missing",
      )
      result.should be_nil
    end

    it "returns nil for invalid session" do
      result = GalaxyAgents::Database.abandon_agent(
        0_i64, "a1",
      )
      result.should be_nil
    end

    it "keeps a waiting agent's prompt and last message" do
      GalaxyAgents::Database.start_agent(1_i64, "a1", "fork")
      GalaxyAgents::Database.wait_agent(
        1_i64, "a1", prompt: "Watch CI", last_message: "CI is still running")

      GalaxyAgents::Database.abandon_agent(1_i64, "a1").should_not be_nil

      a = GalaxyAgents::Database.get_agent(1_i64, "a1").not_nil!
      {a.status, a.prompt, a.last_message}.should eq(
        {"abandoned", "Watch CI", "CI is still running"},
      )
    end
  end

  describe ".list_agents" do
    it "returns agents ordered by started_at" do
      GalaxyAgents::Database.start_agent(
        1_i64, "a1", "Explore", "First",
      )
      GalaxyAgents::Database.start_agent(
        1_i64, "a2", "general-purpose", "Second",
      )

      agents = GalaxyAgents::Database.list_agents(1_i64)
      agents.size.should eq(2)
      agents[0].agent_id.should eq("a1")
      agents[1].agent_id.should eq("a2")
    end

    it "respects limit" do
      3.times do |i|
        GalaxyAgents::Database.start_agent(
          1_i64, "a#{i}", "Explore",
        )
      end

      agents = GalaxyAgents::Database.list_agents(
        1_i64, limit: 2)
      agents.size.should eq(2)
    end

    it "returns all agents when no limit given" do
      60.times do |i|
        GalaxyAgents::Database.start_agent(
          1_i64, "a#{i}", "Explore",
        )
      end

      agents = GalaxyAgents::Database.list_agents(
        1_i64,
      )
      agents.size.should eq(60)
    end

    it "returns empty for no agents" do
      agents = GalaxyAgents::Database.list_agents(
        999_i64,
      )
      agents.should be_empty
    end

    it "returns empty for invalid session" do
      agents = GalaxyAgents::Database.list_agents(
        0_i64,
      )
      agents.should be_empty
    end
  end

  describe ".get_agent" do
    it "retrieves an agent by session and agent_id" do
      GalaxyAgents::Database.start_agent(
        1_i64, "abc123", "Explore", "Find files",
      )

      agent = GalaxyAgents::Database.get_agent(
        1_i64, "abc123",
      )
      agent.should_not be_nil
      a = agent.not_nil!
      a.agent_type.should eq("Explore")
      a.description.should eq("Find files")
    end

    it "returns nil when not found" do
      agent = GalaxyAgents::Database.get_agent(
        1_i64, "nonexistent",
      )
      agent.should be_nil
    end

    it "returns nil for invalid session" do
      agent = GalaxyAgents::Database.get_agent(
        0_i64, "abc123",
      )
      agent.should be_nil
    end
  end

  describe ".agent_count" do
    it "returns count of agents for a session" do
      GalaxyAgents::Database.start_agent(
        1_i64, "a1", "Explore",
      )
      GalaxyAgents::Database.start_agent(
        1_i64, "a2", "Explore",
      )

      count = GalaxyAgents::Database.agent_count(1_i64)
      count.should eq(2)
    end

    it "returns 0 for empty session" do
      count = GalaxyAgents::Database.agent_count(
        999_i64,
      )
      count.should eq(0)
    end
  end

  describe ".running_count" do
    it "returns count of running agents" do
      GalaxyAgents::Database.start_agent(
        1_i64, "a1", "Explore",
      )
      GalaxyAgents::Database.start_agent(
        1_i64, "a2", "Explore",
      )
      GalaxyAgents::Database.stop_agent(
        1_i64, "a2", status: "stopped")

      count = GalaxyAgents::Database.running_count(
        1_i64,
      )
      count.should eq(1)
    end

    it "returns 0 when no running agents" do
      count = GalaxyAgents::Database.running_count(
        999_i64,
      )
      count.should eq(0)
    end
  end

  describe ".status_counts" do
    it "returns counts grouped by status" do
      GalaxyAgents::Database.start_agent(
        1_i64, "a1", "Explore",
      )
      GalaxyAgents::Database.start_agent(
        1_i64, "a2", "Explore",
      )
      GalaxyAgents::Database.stop_agent(
        1_i64, "a2", status: "stopped")
      GalaxyAgents::Database.start_agent(
        1_i64, "a3", "Explore",
      )
      GalaxyAgents::Database.stop_agent(
        1_i64, "a3", status: "failed")

      counts = GalaxyAgents::Database.status_counts(
        1_i64,
      )
      counts["running"].should eq(1)
      counts["stopped"].should eq(1)
      counts["failed"].should eq(1)
      counts["abandoned"].should eq(0)
    end
  end
end
