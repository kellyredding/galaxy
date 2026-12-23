require "./spec_helper"

# Reading a death the agent declared about itself.
#
# Every example that is not an explicit, final, api-error record must answer
# nil. `stop_agent` will not move a terminal row back, so a false positive
# here is permanent — nil is the safe answer and the default one.
describe GalaxyAgents::AgentOutcome do
  before_each do
    root = SPEC_CLAUDE_CONFIG_DIR / "projects"
    FileUtils.rm_rf(root.to_s) if Dir.exists?(root.to_s)
  end

  describe ".transcript_path" do
    it "finds a transcript nested under project and session" do
      write_transcript("find-me", [clean_record])

      path = GalaxyAgents::AgentOutcome
        .transcript_path("find-me")
      path.should_not be_nil
      path.not_nil!.should end_with(
        "subagents/agent-find-me.jsonl",
      )
    end

    it "finds nothing for an unknown agent" do
      GalaxyAgents::AgentOutcome
        .transcript_path("never-existed").should be_nil
    end

    it "refuses an empty agent id rather than globbing" do
      GalaxyAgents::AgentOutcome
        .transcript_path("").should be_nil
    end

    # A session resumed under a new id carries its agents' transcripts along,
    # and the old copies, which end at the old stop, stay behind.
    it "takes the newest copy when an agent has more than one" do
      project = SPEC_CLAUDE_CONFIG_DIR / "projects" / "-Users-someone-projects"
      paths = ["aaaaaaaa", "bbbbbbbb", "cccccccc"].map do |session|
        Dir.mkdir_p(project / session / "subagents")
        (project / session / "subagents" / "agent-moved.jsonl").to_s
      end
      paths.each { |path| File.write(path, clean_record + "\n") }
      paths.each { |path| File.touch(path, Time.utc - 1.hour) }
      File.touch(paths[1], Time.utc)

      GalaxyAgents::AgentOutcome
        .transcript_path("moved").should eq(paths[1])
    end
  end

  describe ".transcript_beside" do
    it "names the transcript from its session's" do
      GalaxyAgents::AgentOutcome
        .transcript_beside("/p/session.jsonl", "abc")
        .should eq("/p/session/subagents/agent-abc.jsonl")
    end

    it "names nothing for a path that isn't a transcript" do
      GalaxyAgents::AgentOutcome
        .transcript_beside("/p/session", "abc").should be_nil
    end
  end

  describe ".error_death" do
    it "reads a declared death and why" do
      write_transcript("dead-1", [clean_record, error_record])

      death = GalaxyAgents::AgentOutcome
        .error_death("dead-1")
      death.should_not be_nil
      death.not_nil!.message.should eq(
        "API Error: Connection lost mid-response.",
      )
      # RFC3339 in the transcript, database shape out.
      death.not_nil!.died_at.should eq(
        "2026-08-13 19:45:10",
      )
    end

    it "ignores an agent that finished cleanly" do
      write_transcript("clean-1", [clean_record, clean_record])

      GalaxyAgents::AgentOutcome
        .error_death("clean-1").should be_nil
    end

    # An error mid-run is not a death: the agent carried on and
    # wrote afterwards. Only the LAST record decides.
    it "ignores an error the agent recovered from" do
      write_transcript(
        "recovered-1", [error_record, clean_record],
      )

      GalaxyAgents::AgentOutcome
        .error_death("recovered-1").should be_nil
    end

    it "ignores a transcript that is not there" do
      GalaxyAgents::AgentOutcome
        .error_death("absent-1").should be_nil
    end

    it "ignores an empty transcript" do
      write_transcript("empty-1", [] of String)

      GalaxyAgents::AgentOutcome
        .error_death("empty-1").should be_nil
    end

    it "ignores a trailing line that will not parse" do
      write_transcript(
        "garbage-1", [error_record, "{not json at all"],
      )

      GalaxyAgents::AgentOutcome
        .error_death("garbage-1").should be_nil
    end

    # Writing `failed` is only worth more than `abandoned` if it
    # carries a reason, so a reason is always produced.
    it "falls back to the error field with no text block" do
      write_transcript("nofield-1", [
        {
          "type"              => "assistant",
          "isApiErrorMessage" => true,
          "error"             => "overloaded_error",
          "timestamp"         => "2026-08-13T19:45:10.130Z",
        }.to_json,
      ])

      GalaxyAgents::AgentOutcome
        .error_death("nofield-1").not_nil!
        .message.should eq("API error: overloaded_error")
    end

    it "still reports a death with no usable timestamp" do
      write_transcript("notime-1", [
        error_record(timestamp: "not-a-timestamp"),
      ])

      death = GalaxyAgents::AgentOutcome
        .error_death("notime-1").not_nil!
      death.died_at.should be_nil
      death.message.should_not be_empty
    end
  end

  describe ".duration_ms" do
    it "measures from start to the declared death" do
      GalaxyAgents::AgentOutcome.duration_ms(
        started_at: "2026-08-13 19:22:24",
        died_at: "2026-08-13 19:45:10",
      ).should eq(1_366_000_i64)
    end

    it "declines rather than invent one" do
      GalaxyAgents::AgentOutcome.duration_ms(
        started_at: "2026-08-13 19:22:24", died_at: nil,
      ).should be_nil
      GalaxyAgents::AgentOutcome.duration_ms(
        started_at: "nonsense",
        died_at: "2026-08-13 19:45:10",
      ).should be_nil
    end

    # A death recorded before the start is a clock we cannot
    # trust, not a negative duration to store.
    it "declines a death that precedes the start" do
      GalaxyAgents::AgentOutcome.duration_ms(
        started_at: "2026-08-13 19:45:10",
        died_at: "2026-08-13 19:22:24",
      ).should be_nil
    end
  end

  # Reading a cancellation the parent declared.
  #
  # `SubagentStop` never fires for one, so the parent transcript is the only
  # record that it happened. Same standard as a death the agent wrote down:
  # a marker naming this agent is proof, and every uncertain answer is nil.
  describe ".cancellation" do
    it "reads a cancellation the parent recorded" do
      write_transcript("aaa111", [clean_record])
      write_parent_transcript([
        %({"type":"user","timestamp":"2026-08-14T21:00:00.000Z"}),
        cancel_record("aaa111"),
      ])

      result = GalaxyAgents::AgentOutcome
        .cancellation("aaa111")
      result.should_not be_nil
      result.not_nil!.died_at
        .should eq("2026-08-14 21:05:00")
    end

    # The marker names one agent. A sibling cancelled in the
    # same session must not close this row.
    it "ignores a cancellation naming another agent" do
      write_transcript("aaa111", [clean_record])
      write_parent_transcript([cancel_record("bbb222")])

      GalaxyAgents::AgentOutcome
        .cancellation("aaa111").should be_nil
    end

    # A prefix is not a name. Cancelling `abcdef` must not close
    # `abc`, which a plain substring match does — and
    # `stop_agent` will not move a terminal row back.
    it "ignores a cancellation whose id merely contains this one" do
      write_transcript("abc", [clean_record])
      write_parent_transcript([cancel_record("abcdef")])

      GalaxyAgents::AgentOutcome
        .cancellation("abc").should be_nil
    end

    it "ignores a cancellation this id merely contains" do
      write_transcript("abcdef", [clean_record])
      write_parent_transcript([cancel_record("abc")])

      GalaxyAgents::AgentOutcome
        .cancellation("abcdef").should be_nil
    end

    # The suffix half of the same trap.
    it "ignores a cancellation whose id ends with this one" do
      write_transcript("cdef", [clean_record])
      write_parent_transcript([cancel_record("abcdef")])

      GalaxyAgents::AgentOutcome
        .cancellation("cdef").should be_nil
    end

    # And the real shape still matches once the guard is in.
    it "still matches the exact id among longer siblings" do
      write_transcript("abcdef", [clean_record])
      write_parent_transcript([
        cancel_record("abc"),
        cancel_record("abcdef"),
      ])

      GalaxyAgents::AgentOutcome
        .cancellation("abcdef").should_not be_nil
    end

    it "answers nil when the parent records no cancellation" do
      write_transcript("aaa111", [clean_record])
      write_parent_transcript([
        %({"type":"user","timestamp":"2026-08-14T21:00:00.000Z"}),
      ])

      GalaxyAgents::AgentOutcome
        .cancellation("aaa111").should be_nil
    end

    it "answers nil when the parent transcript is absent" do
      write_transcript("aaa111", [clean_record])

      GalaxyAgents::AgentOutcome
        .cancellation("aaa111").should be_nil
    end

    it "answers nil for an agent with no transcript" do
      write_parent_transcript([cancel_record("aaa111")])

      GalaxyAgents::AgentOutcome
        .cancellation("never-existed").should be_nil
    end

    it "answers nil for an empty agent id" do
      GalaxyAgents::AgentOutcome.cancellation("")
        .should be_nil
    end

    # A stop that can't be ordered against a resume proves nothing.
    it "ignores a cancellation with no readable time" do
      write_transcript("aaa111", [clean_record])
      write_parent_transcript([
        cancel_record("aaa111", timestamp: "not-a-timestamp"),
        %(Successfully stopped task: "aaa111" (not json)),
      ])

      GalaxyAgents::AgentOutcome
        .cancellation("aaa111").should be_nil
    end

    # An agent's launch record holds its id and its whole prompt, and a saved
    # API request holds the whole conversation; neither stopped anything.
    it "ignores the marker's text in a record that isn't a stop" do
      write_transcript("aaa111", [clean_record])
      write_parent_transcript([
        {
          "type"          => "user",
          "timestamp"     => "2026-08-14T21:05:00.000Z",
          "toolUseResult" => {
            "agentId" => "aaa111",
            "prompt"  => "Look for \"Successfully stopped task\"",
          },
        }.to_json,
        {
          "type" => "api-request-blob",
          "blob" => cancel_record("aaa111"),
        }.to_json,
      ])

      GalaxyAgents::AgentOutcome
        .cancellation("aaa111").should be_nil
    end

    it "takes the newest of several stops" do
      write_transcript("aaa111", [clean_record])
      write_parent_transcript([
        cancel_record(
          "aaa111", timestamp: "2026-08-14T21:05:00.000Z"),
        cancel_record(
          "aaa111", timestamp: "2026-08-14T22:00:00.000Z"),
      ])

      GalaxyAgents::AgentOutcome
        .cancellation("aaa111").not_nil!.died_at
        .should eq("2026-08-14 22:00:00")
    end

    it "ignores a stop the agent was active after" do
      write_transcript("aaa111", [
        clean_record,
        clean_record(timestamp: "2026-08-14T21:23:20.000Z"),
      ])
      write_parent_transcript([cancel_record("aaa111")])

      GalaxyAgents::AgentOutcome
        .cancellation("aaa111").should be_nil
    end

    it "reads a second stop after a resume" do
      write_transcript("aaa111", [
        clean_record,
        clean_record(timestamp: "2026-08-14T21:23:20.000Z"),
      ])
      write_parent_transcript([
        cancel_record("aaa111"),
        cancel_record(
          "aaa111", timestamp: "2026-08-14T21:30:00.000Z"),
      ])

      GalaxyAgents::AgentOutcome
        .cancellation("aaa111", last_seen: "2026-08-14 21:23:19")
        .not_nil!.died_at.should eq("2026-08-14 21:30:00")
    end

    # Resumed, and nothing written yet: only the row says so.
    it "ignores a stop the row started again after" do
      write_transcript("aaa111", [clean_record])
      write_parent_transcript([cancel_record("aaa111")])

      {"2026-08-14 21:05:00", "2026-08-14 21:05:01"}.each do |seen|
        GalaxyAgents::AgentOutcome
          .cancellation("aaa111", last_seen: seen).should be_nil
      end
      GalaxyAgents::AgentOutcome
        .cancellation("aaa111", last_seen: "2026-08-14 21:04:59")
        .should_not be_nil
    end

    # The interruption is written just after the parent's record of it.
    it "doesn't take the stop's own last records for activity" do
      write_transcript("aaa111", [
        clean_record,
        clean_record(timestamp: "2026-08-14T21:05:00.044Z"),
      ])
      write_parent_transcript([cancel_record("aaa111")])

      GalaxyAgents::AgentOutcome
        .cancellation("aaa111").should_not be_nil
    end

    it "keeps an agent whose transcript ends mid-record" do
      write_transcript("aaa111", [clean_record, %({"type":"user","time)])
      write_parent_transcript([cancel_record("aaa111")])

      GalaxyAgents::AgentOutcome
        .cancellation("aaa111").should be_nil
    end
  end
end
