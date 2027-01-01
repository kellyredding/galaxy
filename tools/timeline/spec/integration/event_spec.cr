require "file_utils"
require "socket"
require "../spec_helper"

private def printed_id(result) : Int64
  result[:status].should eq(0)
  JSON.parse(result[:output])["id"].as_i64
end

private def stored(id : Int64) : GalaxyTimeline::Database::Event
  GalaxyTimeline::Database.get_event(id).not_nil!
end

# Every column of a row but its id. A column named in `clocked` must hold a
# time, which differs from one write to the next.
private def row_of(id : Int64, clocked : Array(String)) : Hash(String, String)
  row = {} of String => String
  GalaxyTimeline::Database.open do |db|
    db.query("SELECT * FROM events WHERE id = ?", id) do |rs|
      rs.each do
        rs.column_names.each { |name| row[name] = rs.read.inspect }
      end
    end
  end
  clocked.each do |name|
    row[name] = row[name].sub(/\A"\d{4}-\d\d-\d\d \d\d:\d\d:\d\d"\z/, "a time")
  end
  row.reject("id")
end

describe "CLI event commands", tags: "integration" do
  describe "record" do
    # A watcher of a driven session reads this ref as the event's row id, to
    # page the timeline from where a notification left off.
    it "publishes timeline.<type> carrying the new row id as its ref" do
      dir = "/tmp/gtl-#{Random.rand(1_000_000)}"
      Dir.mkdir_p(dir)
      server = UNIXServer.new("#{dir}/galaxy.sock")
      received = Channel(String).new(1)
      spawn do
        client = server.accept
        received.send(client.gets || "")
        client.close
      end

      begin
        result = run_binary(
          [
            "record", "--ledger-session-id", "1",
            "--event-type", "turn:completed",
            "--source", "test", "--json",
          ],
          extra_env: {"GALAXY_DIR" => dir},
        )
        id = JSON.parse(result[:output])["id"].as_i64

        envelope = JSON.parse(received.receive)
        envelope["event"].as_s.should eq("timeline.turn:completed")
        envelope["ref"].as_s.should eq(id.to_s)
      ensure
        server.close
        FileUtils.rm_rf(dir)
      end
    end

    # Other examples set their events up with `seed_event`.
    it "writes the row seed_event does, with every optional value and with none" do
      required = [
        "record", "--ledger-session-id", "1",
        "--event-type", "context:cleared", "--source", "test-source", "--json",
      ]

      id = printed_id(run_binary(required + [
        "--occurred-at", "2026-01-15 10:30:00",
        "--detail-data", %({"cwd":"/tmp"}),
        "--duration-identifier", "ledger-session-id--1",
      ]))
      seeded = seed_event(
        event_type: "context:cleared",
        source: "test-source",
        occurred_at: "2026-01-15 10:30:00",
        detail_data: %({"cwd":"/tmp"}),
        duration_identifier: "ledger-session-id--1",
      )
      clocked = ["created_at", "updated_at"]
      row_of(id, clocked).should eq(row_of(seeded, clocked))
      event = stored(id)
      event.ledger_session_id.should eq(1)
      event.event_type.should eq("context:cleared")
      event.source.should eq("test-source")
      event.occurred_at.should eq("2026-01-15 10:30:00")
      event.detail_data.should eq(%({"cwd":"/tmp"}))
      event.duration_identifier.should eq("ledger-session-id--1")

      id = printed_id(run_binary(required))
      seeded = seed_event(event_type: "context:cleared", source: "test-source")
      clocked << "occurred_at"
      row_of(id, clocked).should eq(row_of(seeded, clocked))
      stored(id).occurred_at.should eq(stored(id).created_at)
      stored(id).detail_data.should be_nil
      stored(id).duration_identifier.should be_nil
    end

    # One stored format, because readers parse one format. Galaxy
    # decodes a query's events as a batch against a fixed pattern, so a
    # row in any other shape does not cost one event — it empties the
    # view, under an empty state that reads as "nothing happened yet".
    # Sixteen RFC3339 rows across eleven sessions got in before the
    # store started converting what it was handed.
    describe "occurred-at normalization" do
      it "converts RFC3339 to the stored format" do
        run_binary([
          "record",
          "--ledger-session-id", "9101",
          "--event-type", "turn:abandoned",
          "--source", "test",
          "--occurred-at", "2026-01-15T10:30:00Z",
        ])[:status].should eq(0)

        GalaxyTimeline::Database.list_events(9101_i64).map(&.occurred_at)
          .should eq(["2026-01-15 10:30:00"])
      end

      it "converts a zoned RFC3339 value to UTC" do
        run_binary([
          "record",
          "--ledger-session-id", "9102",
          "--event-type", "turn:abandoned",
          "--source", "test",
          "--occurred-at", "2026-01-15T10:30:00-07:00",
        ])[:status].should eq(0)

        GalaxyTimeline::Database.list_events(9102_i64).map(&.occurred_at)
          .should eq(["2026-01-15 17:30:00"])
      end

      it "leaves a value already in the stored format alone" do
        run_binary([
          "record",
          "--ledger-session-id", "9103",
          "--event-type", "turn:abandoned",
          "--source", "test",
          "--occurred-at", "2026-01-15 10:30:00",
        ])[:status].should eq(0)

        GalaxyTimeline::Database.list_events(9103_i64).map(&.occurred_at)
          .should eq(["2026-01-15 10:30:00"])
      end

      it "expands a date to the start of that day" do
        run_binary([
          "record",
          "--ledger-session-id", "9104",
          "--event-type", "turn:abandoned",
          "--source", "test",
          "--occurred-at", "2026-01-15",
        ])[:status].should eq(0)

        GalaxyTimeline::Database.list_events(9104_i64).map(&.occurred_at)
          .should eq(["2026-01-15 00:00:00"])
      end

      # Refused rather than stored: an unreadable row is discovered by
      # a blank view days later, a rejected argument by the caller now.
      it "refuses a value it cannot parse" do
        result = run_binary([
          "record",
          "--ledger-session-id", "9105",
          "--event-type", "turn:abandoned",
          "--source", "test",
          "--occurred-at", "whenever",
        ])

        result[:status].should_not eq(0)
        result[:error].should contain("--occurred-at")
      end
    end

    it "errors when no session identifier provided" do
      result = run_binary([
        "record",
        "--event-type", "session:started",
        "--source", "manual-test",
      ])

      result[:status].should_not eq(0)
      result[:error].should contain("--pid or --ledger-session-id is required")
    end

    it "errors when event-type is missing" do
      result = run_binary([
        "record",
        "--ledger-session-id", "1",
        "--source", "manual-test",
      ])

      result[:status].should_not eq(0)
      result[:error].should contain("--event-type is required")
    end

    it "errors when source is missing" do
      result = run_binary([
        "record",
        "--ledger-session-id", "1",
        "--event-type", "session:started",
      ])

      result[:status].should_not eq(0)
      result[:error].should contain("--source is required")
    end

    it "errors with invalid ledger-session-id" do
      result = run_binary([
        "record",
        "--ledger-session-id", "not-a-number",
        "--event-type", "session:started",
        "--source", "test",
      ])

      result[:status].should_not eq(0)
      result[:error].should contain("invalid")
    end

    it "outputs only JSON with --json (no human text)" do
      result = run_binary([
        "record",
        "--ledger-session-id", "1",
        "--event-type", "session:started",
        "--source", "test-source",
        "--json",
      ])

      result[:status].should eq(0)
      # Should NOT contain human-readable format
      result[:output].should_not contain("recorded")
      result[:output].should_not contain("type:")
      # Should be valid JSON with only an id field
      parsed = JSON.parse(result[:output])
      parsed["id"].as_i.should be > 0
    end

    it "records an event with detail-data via stdin" do
      stdin_data = %({"annotations":[{"line":1,"text":"note"}]})
      result = run_binary(
        [
          "record",
          "--ledger-session-id", "1",
          "--event-type", "snapshot:reviewed",
          "--source", "galaxy-app/views/snapshots",
          "--detail-data-stdin",
        ],
        stdin: stdin_data,
      )

      result[:status].should eq(0)
      result[:output].should contain("recorded")

      # Verify detail_data was stored correctly
      event = GalaxyTimeline::Database.list_events(1_i64).first
      detail = JSON.parse(event.detail_data.not_nil!)
      detail["annotations"].as_a.size.should eq(1)
      detail["annotations"].as_a[0]["line"].as_i.should eq(1)
      detail["annotations"].as_a[0]["text"].as_s.should eq("note")
    end

    it "prefers --detail-data-stdin over --detail-data on record" do
      result = run_binary(
        [
          "record",
          "--ledger-session-id", "1",
          "--event-type", "snapshot:reviewed",
          "--source", "test",
          "--detail-data", %({"from":"arg"}),
          "--detail-data-stdin",
          "--json",
        ],
        stdin: %({"from":"stdin"}),
      )

      detail = JSON.parse(stored(printed_id(result)).detail_data.not_nil!)
      detail["from"].as_s.should eq("stdin")
    end

    it "handles empty stdin with --detail-data-stdin on record" do
      result = run_binary(
        [
          "record",
          "--ledger-session-id", "1",
          "--event-type", "snapshot:reviewed",
          "--source", "test",
          "--detail-data-stdin",
          "--json",
        ],
        stdin: "   ",
      )

      # detail_data should be nil when stdin is empty/whitespace
      stored(printed_id(result)).detail_data.should be_nil
    end

    it "handles large payload via --detail-data-stdin on record" do
      large_content = "x" * 10_000
      payload = {
        snapshot_id:      42,
        annotation_count: 3,
        annotations:      [
          {
            number:       1,
            start_line:   10,
            end_line:     15,
            line_content: large_content,
            annotation:   "review note",
          },
        ],
      }.to_json

      result = run_binary(
        [
          "record",
          "--ledger-session-id", "1",
          "--event-type", "snapshot:reviewed",
          "--source", "galaxy-app/views/snapshots",
          "--detail-data-stdin",
          "--json",
        ],
        stdin: payload,
      )

      detail = JSON.parse(stored(printed_id(result)).detail_data.not_nil!)
      detail["snapshot_id"].as_i.should eq(42)
      ann = detail["annotations"].as_a[0]
      ann["line_content"].as_s.size.should eq(10_000)
    end

    it "errors when --duration-identifier has no value" do
      result = run_binary([
        "record",
        "--ledger-session-id", "1",
        "--event-type", "session:started",
        "--source", "test",
        "--duration-identifier",
      ])

      result[:status].should_not eq(0)
      result[:error].should contain(
        "--duration-identifier requires a value",
      )
    end

    it "shows duration_identifier in human-readable show output" do
      id = seed_event(duration_identifier: "ledger-session-id--7")

      show_result = run_binary(["show", id.to_s])
      show_result[:status].should eq(0)
      show_result[:output].should contain("Duration:")
      show_result[:output].should contain("ledger-session-id--7")
    end

    it "omits Duration line when duration_identifier is nil" do
      id = seed_event

      show_result = run_binary(["show", id.to_s])
      show_result[:status].should eq(0)
      show_result[:output].should_not contain("Duration:")
    end

    it "outputs human-readable format without --json" do
      result = run_binary([
        "record",
        "--ledger-session-id", "1",
        "--event-type", "session:started",
        "--source", "test-source",
      ])

      result[:status].should eq(0)
      result[:output].should contain("recorded")
      result[:output].should contain("session:started")
      result[:output].should contain("test-source")
      # Should NOT be JSON format
      result[:output].should_not start_with("{")
    end
  end

  describe "marker" do
    it "records a marker event with a title" do
      result = run_binary([
        "marker", "Implementation Phase",
        "--ledger-session-id", "1",
      ])

      result[:status].should eq(0)
      result[:output].should contain("Marker")
      result[:output].should contain("recorded")
      result[:output].should contain(
        "Implementation Phase",
      )
    end

    it "stores the title, type and default source, printing the id as JSON" do
      result = run_binary([
        "marker", "Review Iteration 2",
        "--ledger-session-id", "1",
        "--json",
      ])

      id = printed_id(result)
      id.should be > 0
      event = stored(id)
      event.event_type.should eq("timeline:marker")
      event.source.should eq("galaxy-timeline/marker")
      detail = JSON.parse(event.detail_data.not_nil!)
      detail["title"].as_s.should eq("Review Iteration 2")
    end

    it "accepts --source override" do
      result = run_binary([
        "marker", "Security Audit",
        "--ledger-session-id", "1",
        "--source", "my-workflow/review",
        "--json",
      ])

      stored(printed_id(result)).source.should eq("my-workflow/review")
    end

    it "errors when title is missing" do
      result = run_binary([
        "marker",
        "--ledger-session-id", "1",
      ])

      result[:status].should_not eq(0)
      result[:error].should contain("TITLE is required")
    end

    it "errors when no session identifier provided" do
      result = run_binary([
        "marker", "Some Phase",
      ])

      result[:status].should_not eq(0)
      result[:error].should contain(
        "--pid or --ledger-session-id is required",
      )
    end

    it "errors with invalid ledger-session-id" do
      result = run_binary([
        "marker", "Phase",
        "--ledger-session-id", "not-a-number",
      ])

      result[:status].should_not eq(0)
      result[:error].should contain("invalid")
    end
  end

  # One example for each filter the database specs prove. --after-id has no
  # database spec, so all of its proof is here.
  describe "list" do
    it "lists events in human-readable format" do
      seed_event(event_type: "session:started", source: "test-source")
      seed_event(event_type: "context:cleared", source: "test-source-2")

      result = run_binary(["list", "--ledger-session-id", "1"])

      result[:status].should eq(0)
      result[:output].should contain("2 total")
      result[:output].should contain("session:started")
      result[:output].should contain("context:cleared")
    end

    it "lists events in JSON format" do
      seed_event(
        event_type: "session:started",
        source: "test-source",
        occurred_at: "2026-01-15 10:00:00",
        duration_identifier: "ledger-session-id--5",
      )
      seed_event(event_type: "context:cleared", occurred_at: "2026-01-15 11:00:00")

      result = run_binary(["list", "--ledger-session-id", "1", "--json"])

      result[:status].should eq(0)
      parsed = JSON.parse(result[:output])
      events = parsed["events"].as_a
      events.size.should eq(2)
      events[0]["event_type"].as_s.should eq("session:started")
      events[0]["source"].as_s.should eq("test-source")
      events[0]["duration_identifier"].as_s.should eq("ledger-session-id--5")
      events[1]["duration_identifier"].as_s?.should be_nil
    end

    it "filters by event-type" do
      seed_event(event_type: "session:started")
      seed_event(event_type: "context:cleared")

      result = run_binary([
        "list", "--ledger-session-id", "1",
        "--event-type", "session:started", "--json",
      ])

      result[:status].should eq(0)
      parsed = JSON.parse(result[:output])
      parsed["events"].as_a.size.should eq(1)
    end

    it "shows empty message when no events" do
      result = run_binary(["list", "--ledger-session-id", "1"])

      result[:status].should eq(0)
      result[:output].should contain("No events")
    end

    it "returns empty JSON array when no events with --json" do
      result = run_binary(["list", "--ledger-session-id", "1", "--json"])

      result[:status].should eq(0)
      parsed = JSON.parse(result[:output])
      parsed["events"].as_a.size.should eq(0)
    end

    it "errors when no session identifier provided" do
      result = run_binary(["list"])

      result[:status].should_not eq(0)
      result[:error].should contain("--pid")
    end

    it "limits results with --limit" do
      3.times { seed_event }

      result = run_binary([
        "list",
        "--ledger-session-id", "1",
        "--limit", "2",
        "--json",
      ])
      result[:status].should eq(0)
      json = JSON.parse(result[:output])
      json["events"].as_a.size.should eq(2)
    end

    it "returns most recent first with --reverse" do
      seed_event(occurred_at: "2026-01-15 10:00:00")
      seed_event(occurred_at: "2026-01-15 11:00:00")

      result = run_binary([
        "list",
        "--ledger-session-id", "1",
        "--reverse",
        "--json",
      ])
      result[:status].should eq(0)
      json = JSON.parse(result[:output])
      events = json["events"].as_a
      events[0]["occurred_at"].as_s.should contain(
        "11:00:00",
      )
      events[1]["occurred_at"].as_s.should contain(
        "10:00:00",
      )
    end

    it "filters by comma-separated --event-type, with --limit and --reverse" do
      seed_event(event_type: "turn:completed", occurred_at: "2026-01-15 10:00:00")
      seed_event(event_type: "turn:completed", occurred_at: "2026-01-15 10:02:00")
      seed_event(event_type: "turn:failed", occurred_at: "2026-01-15 10:03:00")
      # The newest, so it would lead the two if the types didn't filter.
      seed_event(event_type: "session:started", occurred_at: "2026-01-15 10:04:00")

      result = run_binary([
        "list",
        "--ledger-session-id", "1",
        "--event-type",
        "turn:completed,turn:failed",
        "--limit", "2",
        "--reverse",
        "--json",
      ])
      result[:status].should eq(0)
      json = JSON.parse(result[:output])
      events = json["events"].as_a
      events.size.should eq(2)
      # Most recent first, only turn types
      events[0]["event_type"].as_s.should eq(
        "turn:failed",
      )
      events[1]["event_type"].as_s.should eq(
        "turn:completed",
      )
    end

    it "errors when --limit has no value" do
      result = run_binary([
        "list",
        "--ledger-session-id", "1",
        "--limit",
      ])
      result[:status].should_not eq(0)
      result[:error].should contain("--limit requires a value")
    end

    it "filters by --duration-identifier" do
      seed_event(event_type: "turn:initiated", duration_identifier: "turn--abc-1")
      seed_event(event_type: "turn:completed", duration_identifier: "turn--abc-1")
      seed_event(event_type: "turn:initiated", duration_identifier: "turn--abc-2")

      result = run_binary([
        "list", "--ledger-session-id", "1",
        "--duration-identifier", "turn--abc-1",
        "--json",
      ])

      result[:status].should eq(0)
      events = JSON.parse(
        result[:output],
      )["events"].as_a
      events.size.should eq(2)
      events.map { |e|
        e["duration_identifier"].as_s
      }.uniq.should eq(["turn--abc-1"])
    end

    describe "--after-id" do
      it "returns only events after the id, in id order" do
        ids = ["2026-01-15 12:00:00", "2026-01-15 09:00:00", "2026-01-15 10:00:00"].map do |at|
          seed_event(occurred_at: at)
        end

        result = run_binary([
          "list", "--ledger-session-id", "1",
          "--after-id", ids[0].to_s, "--json",
        ])

        result[:status].should eq(0)
        events = JSON.parse(result[:output])["events"].as_a
        # Id order, though the second event occurred before the third.
        events.map(&.["id"].as_i64).should eq([ids[1], ids[2]])
      end

      it "returns nothing past the newest event" do
        id = seed_event

        result = run_binary([
          "list", "--ledger-session-id", "1",
          "--after-id", id.to_s, "--json",
        ])
        JSON.parse(result[:output])["events"].as_a.should be_empty
      end

      it "combines with --event-type" do
        cursor = seed_event(event_type: "turn:initiated")
        seed_event(event_type: "turn:initiated")
        seed_event(event_type: "turn:completed")

        result = run_binary([
          "list", "--ledger-session-id", "1",
          "--after-id", cursor.to_s,
          "--event-type", "turn:completed", "--json",
        ])
        events = JSON.parse(result[:output])["events"].as_a
        events.map(&.["event_type"].as_s).should eq(["turn:completed"])
      end

      it "errors on a value that is not an id" do
        ["abc", "-3"].each do |value|
          result = run_binary([
            "list", "--ledger-session-id", "1", "--after-id", value,
          ])
          result[:status].should_not eq(0)
          result[:error].should contain("--after-id requires a non-negative event id")
        end
      end
    end

    it "expands --since date-only form to start of day" do
      seed_event(occurred_at: "2026-01-14 23:59:59")
      seed_event(occurred_at: "2026-01-15 00:00:00")
      seed_event(occurred_at: "2026-01-15 12:00:00")

      result = run_binary([
        "list", "--ledger-session-id", "1",
        "--since", "2026-01-15",
        "--json",
      ])

      result[:status].should eq(0)
      events = JSON.parse(
        result[:output],
      )["events"].as_a
      events.size.should eq(2)
      events[0]["occurred_at"].as_s.should eq("2026-01-15 00:00:00")
    end

    it "expands --until date-only form to end of day" do
      seed_event(occurred_at: "2026-01-15 12:00:00")
      seed_event(occurred_at: "2026-01-15 23:59:59")
      seed_event(occurred_at: "2026-01-16 00:00:00")

      result = run_binary([
        "list", "--ledger-session-id", "1",
        "--until", "2026-01-15",
        "--json",
      ])

      result[:status].should eq(0)
      events = JSON.parse(
        result[:output],
      )["events"].as_a
      events.size.should eq(2)
    end

    it "errors on invalid --since format" do
      result = run_binary([
        "list", "--ledger-session-id", "1",
        "--since", "not-a-date",
      ])

      result[:status].should_not eq(0)
      result[:error].should contain(
        "invalid --since value",
      )
      result[:error].should contain("YYYY-MM-DD")
    end

    it "errors on invalid --until format" do
      result = run_binary([
        "list", "--ledger-session-id", "1",
        "--until", "2026/04/17",
      ])

      result[:status].should_not eq(0)
      result[:error].should contain(
        "invalid --until value",
      )
      result[:error].should contain("YYYY-MM-DD")
    end

    it "errors when --duration-identifier has no value" do
      result = run_binary([
        "list", "--ledger-session-id", "1",
        "--duration-identifier",
      ])

      result[:status].should_not eq(0)
      result[:error].should contain(
        "--duration-identifier requires a value",
      )
    end

    it "errors when --since has no value" do
      result = run_binary([
        "list", "--ledger-session-id", "1",
        "--since",
      ])

      result[:status].should_not eq(0)
      result[:error].should contain(
        "--since requires a value",
      )
    end

    it "errors when --until has no value" do
      result = run_binary([
        "list", "--ledger-session-id", "1",
        "--until",
      ])

      result[:status].should_not eq(0)
      result[:error].should contain(
        "--until requires a value",
      )
    end
  end

  describe "show" do
    it "shows event details in human-readable format" do
      event_id = seed_event(
        event_type: "session:started",
        source: "galaxy-ledger/hooks/on_startup",
        detail_data: %({"git_branch":"main"}),
      ).to_s

      result = run_binary(["show", event_id])

      result[:status].should eq(0)
      result[:output].should contain("Event ##{event_id}")
      result[:output].should contain("session:started")
      result[:output].should contain("galaxy-ledger/hooks/on_startup")
      result[:output].should contain("git_branch")
    end

    it "shows event details in JSON format" do
      event_id = seed_event(
        event_type: "session:started",
        source: "test-source",
        occurred_at: "2026-01-15 10:30:00",
        detail_data: %({"git_branch":"main"}),
        duration_identifier: "scrollback--abc-123",
      ).to_s

      result = run_binary(["show", event_id, "--json"])

      result[:status].should eq(0)
      parsed = JSON.parse(result[:output])
      parsed["id"].as_i.to_s.should eq(event_id)
      parsed["event_type"].as_s.should eq("session:started")
      parsed["source"].as_s.should eq("test-source")
      parsed["ledger_session_id"].as_i.should eq(1)
      parsed["occurred_at"].as_s.should eq("2026-01-15 10:30:00")
      parsed["detail_data"].as_s.should eq(%({"git_branch":"main"}))
      parsed["duration_identifier"].as_s.should eq("scrollback--abc-123")
    end

    it "errors when event not found" do
      result = run_binary(["show", "99999"])

      result[:status].should_not eq(0)
      result[:error].should contain("not found")
    end

    it "errors when no ID provided" do
      result = run_binary(["show"])

      result[:status].should_not eq(0)
      result[:error].should contain("event ID is required")
    end
  end

  describe "update" do
    it "updates detail_data on an event" do
      id = seed_event

      result = run_binary([
        "update", id.to_s,
        "--detail-data", %({"updated":"value"}),
      ])

      result[:status].should eq(0)
      result[:output].should contain("Event ##{id} updated")

      stored(id).detail_data.should eq(%({"updated":"value"}))
    end

    it "updates detail_data via --detail-data-stdin" do
      id = seed_event

      stdin_data = %({"enriched":"via-stdin","count":42})
      result = run_binary(
        ["update", id.to_s, "--detail-data-stdin"],
        stdin: stdin_data,
      )

      result[:status].should eq(0)
      result[:output].should contain("updated")

      detail = JSON.parse(stored(id).detail_data.not_nil!)
      detail["enriched"].as_s.should eq("via-stdin")
      detail["count"].as_i.should eq(42)
    end

    it "prefers --detail-data-stdin over --detail-data" do
      id = seed_event

      result = run_binary(
        [
          "update", id.to_s,
          "--detail-data", %({"from":"arg"}),
          "--detail-data-stdin",
        ],
        stdin: %({"from":"stdin"}),
      )

      result[:status].should eq(0)

      detail = JSON.parse(stored(id).detail_data.not_nil!)
      detail["from"].as_s.should eq("stdin")
    end

    it "handles empty stdin with --detail-data-stdin" do
      id = seed_event(detail_data: %({"original":"data"}))

      # Empty stdin — detail_data becomes nil (not set from
      # stdin), update still succeeds
      result = run_binary(
        ["update", id.to_s, "--detail-data-stdin"],
        stdin: "   ",
      )

      result[:status].should eq(0)
      result[:output].should contain("updated")
    end

    it "handles large payload via --detail-data-stdin" do
      id = seed_event(event_type: "context:cleared")

      # Simulate a large handoff payload (~10KB)
      large_content = "x" * 10_000
      payload = {
        handoff_content: large_content,
        decisions_count: 5,
      }.to_json

      result = run_binary(
        ["update", id.to_s, "--detail-data-stdin"],
        stdin: payload,
      )

      result[:status].should eq(0)

      # Verify the large payload was stored correctly
      detail = JSON.parse(stored(id).detail_data.not_nil!)
      detail["handoff_content"].as_s.size.should eq(10_000)
      detail["decisions_count"].as_i.should eq(5)
    end

    it "supports Option C two-phase enrichment workflow" do
      # Phase 1: record with --json to get event ID (synchronous)
      record_result = run_binary([
        "record", "--json",
        "--ledger-session-id", "1",
        "--event-type", "context:cleared",
        "--source", "galaxy-ledger/hooks/on_clear",
        "--detail-data",
        %({"source":"user","cwd":"/tmp","git_branch":"main"}),
      ])
      id = printed_id(record_result)

      # Phase 2: enrich via --detail-data-stdin (fire-and-forget)
      enriched = {
        source:                 "user",
        cwd:                    "/tmp",
        git_branch:             "main",
        decisions_count:        3,
        learnings_count:        2,
        files_edited_count:     8,
        files_read_count:       15,
        exchanges_count:        5,
        snapshot_count:         1,
        snapshot_total_chars:   2500,
        artifact_count:         0,
        handoff_system_message: "Handoff │ 3 decisions",
        handoff_content:        "## Session Context Handoff\n\n...",
      }.to_json

      update_result = run_binary(
        ["update", id.to_s, "--detail-data-stdin"],
        stdin: enriched,
      )
      update_result[:status].should eq(0)

      # Verify: the enriched data replaced the initial data
      event = stored(id)
      event.event_type.should eq("context:cleared")
      event.source.should eq("galaxy-ledger/hooks/on_clear")

      detail = JSON.parse(event.detail_data.not_nil!)
      detail["source"].as_s.should eq("user")
      detail["decisions_count"].as_i.should eq(3)
      detail["learnings_count"].as_i.should eq(2)
      detail["files_edited_count"].as_i.should eq(8)
      detail["files_read_count"].as_i.should eq(15)
      detail["exchanges_count"].as_i.should eq(5)
      detail["snapshot_count"].as_i.should eq(1)
      detail["artifact_count"].as_i.should eq(0)
      detail["handoff_system_message"].as_s.should contain(
        "Handoff",
      )
      detail["handoff_content"].as_s.should contain(
        "Session Context Handoff",
      )
    end

    it "errors when event not found" do
      result = run_binary(["update", "99999", "--detail-data", "{}"])

      result[:status].should_not eq(0)
      result[:error].should contain("not found")
    end

    it "errors when no ID provided" do
      result = run_binary(["update", "--detail-data", "{}"])

      result[:status].should_not eq(0)
    end
  end

  describe "delete" do
    it "deletes an event" do
      id = seed_event

      result = run_binary(["delete", id.to_s])

      result[:status].should eq(0)
      result[:output].should contain("Event ##{id} deleted")

      GalaxyTimeline::Database.get_event(id).should be_nil
    end

    it "errors when event not found" do
      result = run_binary(["delete", "99999"])

      result[:status].should_not eq(0)
      result[:error].should contain("not found")
    end

    it "errors when no ID provided" do
      result = run_binary(["delete"])

      result[:status].should_not eq(0)
      result[:error].should contain("event ID is required")
    end
  end
end
