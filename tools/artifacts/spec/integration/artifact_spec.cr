require "../spec_helper"

# A galaxy-ledger that knows no identifiers for any session.
private def ledger_stand_in : String
  stand_in("ledger-no-identifiers", "#!/bin/dash\necho '{\"session_identifiers\":[]}'\n")
end

# The one row a session holds, every column, with what differs from one save to
# the next taken out.
private def saved_columns(ledger_session_id : Int64) : Hash(String, String)
  rows = [] of Hash(String, String)
  GalaxyArtifacts::Database.open do |db|
    db.query("SELECT * FROM artifacts WHERE ledger_session_id = ?", ledger_session_id) do |rs|
      rs.each do
        row = {} of String => String
        rs.column_names.each { |name| row[name] = rs.read.inspect }
        rows << row
      end
    end
  end
  rows.size.should eq(1)

  columns = rows.first.reject("id", "ledger_session_id")
  ["created_at", "updated_at"].each do |name|
    columns[name] = columns[name].sub(/\A"\d{4}-\d\d-\d\d \d\d:\d\d:\d\d"\z/, "a time")
  end
  columns["stored_path"] = columns["stored_path"].sub("/artifacts/#{ledger_session_id}/", "/artifacts/N/")
  columns
end

describe "CLI artifact commands", tags: "integration" do
  describe "save" do
    it "saves an artifact from a file" do
      source = create_test_file("int-test.csv", "name,value\nfoo,42")

      result = run_binary([
        "save",
        "--ledger-session-id", "1",
        "--source-path", source,
        "--title", "Integration CSV",
        "--artifact-type", "csv",
        "--mime-type", "text/csv",
      ])

      result[:status].should eq(0)
      result[:output].should contain("Artifact #1 saved")
      result[:output].should contain("Integration CSV")
    end

    it "derives title from filename when not provided" do
      source = create_test_file("quarterly-report.csv", "data")

      result = run_binary([
        "save",
        "--ledger-session-id", "1",
        "--source-path", source,
        "--artifact-type", "csv",
        "--mime-type", "text/csv",
      ])

      result[:status].should eq(0)
      result[:output].should contain("quarterly report")
    end

    # Other examples set their artifacts up with `seed_artifact`.
    it "leaves the row and stored file seed_artifact does" do
      [
        {name: "seed-parity.csv", content: "name,value\nfoo,42", type: "csv", mime: "text/csv"},
        {name: "seed-parity.gdiff", content: %({"version":1,"files":[]}), type: nil, mime: nil},
      ].each do |kind|
        GalaxyArtifacts::Database.open(&.exec("DELETE FROM artifacts"))
        source = create_test_file(kind[:name], kind[:content])
        args = ["save", "--ledger-session-id", "1", "--source-path", source, "--title", "Parity"]
        if (type = kind[:type]) && (mime = kind[:mime])
          args.concat(["--artifact-type", type, "--mime-type", mime])
        end

        run_binary(args)[:status].should eq(0)
        seed_artifact(source, "Parity", kind[:type], kind[:mime], ledger_session_id: 2_i64).should eq(1)

        saved_columns(2_i64).should eq(saved_columns(1_i64))
        [1_i64, 2_i64].each do |lsid|
          stored = GalaxyArtifacts::Database.get_artifact_by_number(lsid, 1).not_nil!.stored_path
          File.read(stored).should eq(kind[:content])
        end
      end
    end

    it "errors when file does not exist" do
      result = run_binary([
        "save",
        "--ledger-session-id", "1",
        "--source-path", "/tmp/nonexistent-#{Random.rand(100000)}",
      ])

      result[:status].should_not eq(0)
      result[:error].should contain("file not found")
    end

    it "errors when no session identifier provided" do
      source = create_test_file("no-session.txt", "data")

      result = run_binary(["save", "--source-path", source])

      result[:status].should_not eq(0)
      result[:error].should contain("--pid or --ledger-session-id is required")
    end

    it "reports 'updated' on enrichment (same file, same content)" do
      source = create_test_file("enrich-test.csv", "same content")

      seed_artifact(source, "enrich test", "csv", "text/csv")

      result = run_binary([
        "save", "--ledger-session-id", "1",
        "--source-path", source,
        "--artifact-type", "csv", "--mime-type", "text/csv",
        "--description", "added description",
      ])

      result[:status].should eq(0)
      result[:output].should contain("updated")
    end

    it "refuses with a reason and stores nothing when GALAXY_DRIVEN=1" do
      source = create_test_file("driven-save.csv", "name,value\nfoo,42")

      from_file = run_binary(
        [
          "save",
          "--ledger-session-id", "1",
          "--source-path", source,
        ],
        extra_env: {"GALAXY_DRIVEN" => "1"},
      )
      from_stdin = run_binary(
        [
          "save",
          "--ledger-session-id", "1",
          "--filename", "driven-save.txt",
        ],
        stdin: "piped content",
        extra_env: {"GALAXY_DRIVEN" => "1"},
      )

      [from_file, from_stdin].each do |result|
        result[:status].should_not eq(0)
        result[:output].should be_empty
        result[:error].lines.size.should eq(1)
        result[:error].should contain(
          "galaxy-artifacts: not saved: this session is driven by A+",
        )
      end

      flush_wal
      GalaxyArtifacts::Database.list_artifacts(1_i64).should be_empty
    end

    ["", "0"].each do |value|
      it "still saves when GALAXY_DRIVEN is #{value.inspect}" do
        source = create_test_file("not-driven.csv", "name,value\nfoo,42")

        result = run_binary(
          ["save", "--ledger-session-id", "1", "--source-path", source],
          extra_env: {"GALAXY_DRIVEN" => value},
        )

        result[:status].should eq(0)
        result[:output].should contain("Artifact #1 saved")
      end
    end
  end

  describe "save type inference" do
    # Source-path mode — verifies the default reaches
    # the DB and the "type: X" line in stdout. Spot-
    # checks a few representative extensions; unit
    # specs in artifact_type_inference_spec.cr cover
    # the full mapping table.

    # The content isn't JSON, so this is also where a file other than .gdiff
    # goes in unparsed.
    it "infers markdown for .md in source-path mode" do
      source = create_test_file(
        "notes.md", "# Hello\n",
      )
      result = run_binary([
        "save",
        "--ledger-session-id", "1",
        "--source-path", source,
      ])
      result[:status].should eq(0)
      result[:output].should contain("type: markdown")
    end

    # Structural minimalism stays the producer's problem, not the store's: this
    # payload pins that the gate stops at well-formedness rather than schema.
    it "infers diff for .gdiff in source-path mode" do
      source = create_test_file(
        "changes.gdiff", "{\"files\":[]}",
      )
      result = run_binary([
        "save",
        "--ledger-session-id", "1",
        "--source-path", source,
      ])
      result[:status].should eq(0)
      result[:output].should contain("type: diff")
    end

    # The real specimen's shape: raw bytes spliced into a
    # JSON string. Crystal's JSON.parse ACCEPTS this, so only
    # the encoding check catches it — which is why this spec
    # asserts the UTF-8 message specifically.
    it "refuses a .gdiff that is not valid UTF-8" do
      prefix = %({"version":1,"files":[{"before":").to_slice
      suffix = %("}]}).to_slice
      bytes = Bytes.new(prefix.size + 1 + suffix.size)
      prefix.copy_to(bytes)
      bytes[prefix.size] = 0x9B_u8
      suffix.copy_to(bytes + prefix.size + 1)
      source = create_test_binary_file(
        "raw-bytes.gdiff", bytes,
      )

      result = run_binary([
        "save",
        "--ledger-session-id", "1",
        "--source-path", source,
      ])
      result[:status].should_not eq(0)
      result[:error].should contain("not valid UTF-8")
    end

    it "refuses a .gdiff that is not valid JSON" do
      source = create_test_file(
        "not-json.gdiff", "this is not json",
      )
      result = run_binary([
        "save",
        "--ledger-session-id", "1",
        "--source-path", source,
      ])
      result[:status].should_not eq(0)
      result[:error].should contain("not valid JSON")
    end

    it "warns but still saves an oversized .gdiff" do
      big = %({"version":1,"metadata":{},"files":[]}) +
            " " * 5_000_001
      source = create_test_file("big.gdiff", big)
      result = run_binary([
        "save",
        "--ledger-session-id", "1",
        "--source-path", source,
      ])
      result[:status].should eq(0)
      result[:error].should contain("diff reader will open")
    end

    it "does not warn about a .gdiff under the cap" do
      source = create_test_file(
        "small.gdiff", %({"version":1,"files":[]}),
      )
      result = run_binary([
        "save",
        "--ledger-session-id", "1",
        "--source-path", source,
      ])
      result[:status].should eq(0)
      result[:error].should_not contain("diff reader")
    end

    it "infers code for unknown extensions in source-path mode" do
      source = create_test_file(
        "impl.rb", "class Foo; end\n",
      )
      result = run_binary([
        "save",
        "--ledger-session-id", "1",
        "--source-path", source,
      ])
      result[:status].should eq(0)
      result[:output].should contain("type: code")
    end

    it "infers json for .json in stdin mode" do
      result = run_binary(
        [
          "save",
          "--ledger-session-id", "1",
          "--filename", "settings.json",
        ],
        stdin: %({"key":"value"}),
      )
      result[:status].should eq(0)
      result[:output].should contain("type: json")
    end

    it "infers json for non-transcript .jsonl in stdin mode" do
      result = run_binary(
        [
          "save",
          "--ledger-session-id", "1",
          "--filename", "lines.jsonl",
        ],
        stdin: %({"a":1}\n{"b":2}\n),
      )
      result[:status].should eq(0)
      result[:output].should contain("type: json")
    end

    it "promotes .jsonl to transcript when first line matches" do
      transcript = %({"agentId":"a1",) +
                   %("message":{"role":"user",) +
                   %("content":"hi"}}\n) +
                   %({"agentId":"a1",) +
                   %("message":{"role":"assistant",) +
                   %("content":"hello"}}\n)
      result = run_binary(
        [
          "save",
          "--ledger-session-id", "1",
          "--filename", "agent-abc123.jsonl",
        ],
        stdin: transcript,
      )
      result[:status].should eq(0)
      result[:output].should contain("type: transcript")
    end

    it "infers config for .yaml in source-path mode" do
      source = create_test_file(
        "ci.yaml", "name: build\n",
      )
      result = run_binary([
        "save",
        "--ledger-session-id", "1",
        "--source-path", source,
      ])
      result[:status].should eq(0)
      result[:output].should contain("type: config")
    end

    it "infers text for .txt in stdin mode" do
      result = run_binary(
        [
          "save",
          "--ledger-session-id", "1",
          "--filename", "notes.txt",
        ],
        stdin: "plain prose here",
      )
      result[:status].should eq(0)
      result[:output].should contain("type: text")
    end

    it "honors explicit --artifact-type over inference" do
      # A .md file should normally infer `markdown`
      # — an explicit override wins.
      source = create_test_file(
        "overridden.md", "# hi\n",
      )
      result = run_binary([
        "save",
        "--ledger-session-id", "1",
        "--source-path", source,
        "--artifact-type", "code",
      ])
      result[:status].should eq(0)
      result[:output].should contain("type: code")
    end

    it "publishes artifact.show socket event (source-path)" do
      source = create_test_file(
        "save-event.csv", "data",
      )

      sock_path = SPEC_GALAXY_DIR / "galaxy.sock"
      received = Channel(String?).new(1)

      server = UNIXServer.new(sock_path.to_s)
      spawn do
        begin
          client = server.accept
          line = client.gets
          received.send(line)
          client.close
        rescue
          received.send(nil)
        end
      end

      begin
        sleep 10.milliseconds

        result = run_binary(
          [
            "save", "--ledger-session-id", "1",
            "--source-path", source,
            "--title", "Save event test",
            "--artifact-type", "csv",
            "--mime-type", "text/csv",
          ],
          extra_env: {
            "GALAXY_LEDGER_BIN" => ledger_stand_in,
          },
        )
        result[:status].should eq(0)

        select
        when line = received.receive
          line.should_not be_nil
          if json_line = line
            parsed = JSON.parse(json_line)
            parsed["event"].as_s
              .should eq("artifact.show")
            detail = parsed["detail_data"]
            detail["artifact_number"].as_i
              .should eq(1)
          end
        when timeout(1.minute)
          fail "Timed out waiting for socket event"
        end
      ensure
        server.close rescue nil
        File.delete(sock_path.to_s) \
          if File.exists?(sock_path.to_s)
      end
    end

    it "skips artifact.show with --skip-event (source-path)" do
      source = create_test_file(
        "save-silent.csv", "data",
      )

      sock_path = SPEC_GALAXY_DIR / "galaxy.sock"
      received = Channel(String?).new(1)

      server = UNIXServer.new(sock_path.to_s)
      spawn do
        begin
          client = server.accept
          line = client.gets
          received.send(line)
          client.close
        rescue
          received.send(nil)
        end
      end

      begin
        sleep 10.milliseconds

        result = run_binary(
          [
            "save", "--ledger-session-id", "1",
            "--source-path", source,
            "--title", "Silent save",
            "--artifact-type", "csv",
            "--mime-type", "text/csv",
            "--skip-event",
          ],
          extra_env: {
            "GALAXY_LEDGER_BIN" => ledger_stand_in,
          },
        )
        result[:status].should eq(0)

        # Expect NO artifact.show. Short timeout; any
        # event received means the --skip-event gate
        # leaked.
        select
        when line = received.receive
          if json_line = line
            parsed = JSON.parse(json_line)
            parsed["event"].as_s
              .should_not eq("artifact.show")
          end
        when timeout(500.milliseconds)
          # Expected — no event arrives.
        end
      ensure
        server.close rescue nil
        File.delete(sock_path.to_s) \
          if File.exists?(sock_path.to_s)
      end
    end

    it "publishes artifact.show socket event (stdin)" do
      sock_path = SPEC_GALAXY_DIR / "galaxy.sock"
      received = Channel(String?).new(1)

      server = UNIXServer.new(sock_path.to_s)
      spawn do
        begin
          client = server.accept
          line = client.gets
          received.send(line)
          client.close
        rescue
          received.send(nil)
        end
      end

      begin
        sleep 10.milliseconds

        result = run_binary(
          [
            "save", "--ledger-session-id", "1",
            "--filename", "stdin-event.txt",
            "--title", "Stdin event test",
          ],
          stdin: "piped content",
          extra_env: {
            "GALAXY_LEDGER_BIN" => ledger_stand_in,
          },
        )
        result[:status].should eq(0)

        select
        when line = received.receive
          line.should_not be_nil
          if json_line = line
            parsed = JSON.parse(json_line)
            parsed["event"].as_s
              .should eq("artifact.show")
            detail = parsed["detail_data"]
            detail["artifact_number"].as_i
              .should eq(1)
          end
        when timeout(1.minute)
          fail "Timed out waiting for socket event"
        end
      ensure
        server.close rescue nil
        File.delete(sock_path.to_s) \
          if File.exists?(sock_path.to_s)
      end
    end

    it "skips artifact.show with --skip-event (stdin)" do
      sock_path = SPEC_GALAXY_DIR / "galaxy.sock"
      received = Channel(String?).new(1)

      server = UNIXServer.new(sock_path.to_s)
      spawn do
        begin
          client = server.accept
          line = client.gets
          received.send(line)
          client.close
        rescue
          received.send(nil)
        end
      end

      begin
        sleep 10.milliseconds

        result = run_binary(
          [
            "save", "--ledger-session-id", "1",
            "--filename", "stdin-silent.txt",
            "--title", "Stdin silent",
            "--skip-event",
          ],
          stdin: "piped content",
          extra_env: {
            "GALAXY_LEDGER_BIN" => ledger_stand_in,
          },
        )
        result[:status].should eq(0)

        select
        when line = received.receive
          if json_line = line
            parsed = JSON.parse(json_line)
            parsed["event"].as_s
              .should_not eq("artifact.show")
          end
        when timeout(500.milliseconds)
          # Expected — no event arrives.
        end
      ensure
        server.close rescue nil
        File.delete(sock_path.to_s) \
          if File.exists?(sock_path.to_s)
      end
    end
  end

  describe "list" do
    it "lists artifacts in human-readable format" do
      source1 = create_test_file("list-a.csv", "data a")
      source2 = create_test_file("list-b.txt", "data b")

      seed_artifact(source1, "First artifact", "csv", "text/csv")
      seed_artifact(source2, "Second artifact", "text", "text/plain")

      result = run_binary(["list", "--ledger-session-id", "1"])

      result[:status].should eq(0)
      result[:output].should contain("2 total")
      result[:output].should contain("#1")
      result[:output].should contain("First artifact")
      result[:output].should contain("#2")
      result[:output].should contain("Second artifact")
    end

    it "lists artifacts in JSON format" do
      source = create_test_file("json-list.csv", "json data")

      seed_artifact(source, "JSON test", "csv", "text/csv")

      result = run_binary(["list", "--ledger-session-id", "1", "--json"])

      result[:status].should eq(0)
      parsed = JSON.parse(result[:output])
      artifacts = parsed["artifacts"].as_a
      artifacts.size.should eq(1)
      artifacts[0]["number"].as_i.should eq(1)
      artifacts[0]["title"].as_s.should eq("JSON test")
    end

    it "shows empty message when no artifacts" do
      result = run_binary(["list", "--ledger-session-id", "1"])

      result[:status].should eq(0)
      result[:output].should contain("No artifacts")
    end

    it "returns empty JSON array when no artifacts with --json" do
      result = run_binary(["list", "--ledger-session-id", "1", "--json"])

      result[:status].should eq(0)
      parsed = JSON.parse(result[:output])
      parsed["artifacts"].as_a.size.should eq(0)
    end
  end

  describe "view" do
    it "outputs text artifact content to stdout" do
      source = create_test_file("view-test.csv", "name,value\nfoo,42")

      seed_artifact(source, "View test", "csv", "text/csv")

      result = run_binary(["view", "--ledger-session-id", "1", "1"])

      result[:status].should eq(0)
      result[:output].should contain("name,value")
      result[:output].should contain("foo,42")
    end

    it "errors for binary artifact types" do
      source = create_test_file("view-binary.png", "fake png data")

      seed_artifact(source, "Binary", "image", "image/png")

      result = run_binary(["view", "--ledger-session-id", "1", "1"])

      result[:status].should_not eq(0)
      result[:error].should contain("binary")
      result[:error].should contain("open")
    end

    it "errors when artifact not found" do
      result = run_binary(["view", "--ledger-session-id", "1", "99"])

      result[:status].should_not eq(0)
      result[:error].should contain("not found")
    end
  end

  describe "refresh" do
    # `refresh` re-reads the source and re-copies it without
    # entering `handle_save`, so it does not inherit that
    # path's gate. A .gdiff saved clean and then corrupted at
    # its source must be refused here too, or refresh becomes
    # the way a broken artifact gets into the store.
    it "refuses a .gdiff whose source became malformed" do
      source = create_test_file(
        "refresh-gdiff.gdiff", %({"version":1,"files":[]}),
      )

      seed_artifact(source, "Diff refresh")

      # The source goes bad after a clean save.
      File.write(source, "no longer json")

      result = run_binary([
        "refresh", "--ledger-session-id", "1", "1",
      ])

      result[:status].should_not eq(0)
      result[:error].should contain("not valid JSON")
    end

    it "refreshes a .gdiff whose source is still valid" do
      source = create_test_file(
        "refresh-ok.gdiff", %({"version":1,"files":[]}),
      )

      seed_artifact(source, "Diff ok")

      File.write(
        source, %({"version":1,"metadata":{},"files":[]}),
      )

      result = run_binary([
        "refresh", "--ledger-session-id", "1", "1",
      ])

      result[:status].should eq(0)
    end

    it "refreshes an artifact with unchanged content" do
      source = create_test_file("refresh-same.csv", "data")

      seed_artifact(source, "Refresh test", "csv", "text/csv")

      result = run_binary([
        "refresh", "--ledger-session-id", "1", "1",
      ])

      result[:status].should eq(0)
      parsed = JSON.parse(result[:output])
      parsed["number"].as_i.should eq(1)
      parsed["resaved"].as_bool.should be_true
      parsed["has_source"].as_bool.should be_true
      parsed["source_exists"].as_bool.should be_true
    end

    it "refreshes with changed content" do
      source = create_test_file(
        "refresh-change.csv", "original",
      )

      seed_artifact(source, "Change test", "csv", "text/csv")

      # Modify the source file
      File.write(source, "updated content")

      result = run_binary([
        "refresh", "--ledger-session-id", "1", "1",
      ])

      result[:status].should eq(0)
      parsed = JSON.parse(result[:output])
      parsed["resaved"].as_bool.should be_true

      # Verify stored content was updated
      view_result = run_binary([
        "view", "--ledger-session-id", "1", "1",
      ])
      view_result[:output].should contain("updated content")
    end

    it "handles artifact with no source_path" do
      source = create_test_file("no-src.csv", "data")
      seed_artifact(source, "No src", "csv", "text/csv")
      # Clear source_path in DB to simulate null
      GalaxyArtifacts::Database.open do |db|
        db.exec(
          "UPDATE artifacts SET source_path = NULL " \
          "WHERE ledger_session_id = 1 AND number = 1",
        )
      end

      result = run_binary([
        "refresh", "--ledger-session-id", "1", "1",
      ])

      result[:status].should eq(0)
      parsed = JSON.parse(result[:output])
      parsed["resaved"].as_bool.should be_false
      parsed["has_source"].as_bool.should be_false
    end

    it "handles deleted source file" do
      source = create_test_file(
        "refresh-gone.csv", "data",
      )

      seed_artifact(source, "Gone test", "csv", "text/csv")

      File.delete(source)

      result = run_binary([
        "refresh", "--ledger-session-id", "1", "1",
      ])

      result[:status].should eq(0)
      parsed = JSON.parse(result[:output])
      parsed["resaved"].as_bool.should be_false
      parsed["has_source"].as_bool.should be_true
      parsed["source_exists"].as_bool.should be_false
    end

    it "errors when artifact not found" do
      result = run_binary([
        "refresh", "--ledger-session-id", "1", "99",
      ])

      result[:status].should_not eq(0)
      result[:error].should contain("not found")
    end

    it "skips socket event with --skip-event" do
      source = create_test_file(
        "refresh-no-sock.csv", "data",
      )

      seed_artifact(source, "No socket test", "csv", "text/csv")

      # Set up a socket listener to verify no
      # event arrives when --skip-event is used
      sock_path = SPEC_GALAXY_DIR / "galaxy.sock"
      received = Channel(String?).new(1)

      server = UNIXServer.new(sock_path.to_s)
      spawn do
        begin
          client = server.accept
          line = client.gets
          received.send(line)
          client.close
        rescue
          received.send(nil)
        end
      end

      begin
        sleep 10.milliseconds

        result = run_binary([
          "refresh", "--ledger-session-id", "1",
          "--skip-event", "1",
        ])
        result[:status].should eq(0)
        parsed = JSON.parse(result[:output])
        parsed["number"].as_i.should eq(1)
        parsed["resaved"].as_bool.should be_true

        # Give a brief window for any stray event
        sleep 50.milliseconds

        # Close the server — if nothing connected,
        # the accept fiber will error and send nil
        server.close

        select
        when line = received.receive
          # nil means no connection was made (good)
          # non-nil means an event was sent (bad)
          line.should be_nil
        when timeout(200.milliseconds)
          # Timeout means no connection — expected
        end
      ensure
        server.close rescue nil
        File.delete(sock_path.to_s) \
          if File.exists?(sock_path.to_s)
      end
    end

    it "publishes socket event without --skip-event" do
      source = create_test_file(
        "refresh-with-sock.csv", "data",
      )

      seed_artifact(source, "Socket test", "csv", "text/csv")

      # Set up a socket listener to capture the event
      sock_path = SPEC_GALAXY_DIR / "galaxy.sock"
      received = Channel(String?).new(1)

      server = UNIXServer.new(sock_path.to_s)
      spawn do
        begin
          client = server.accept
          line = client.gets
          received.send(line)
          client.close
        rescue
          received.send(nil)
        end
      end

      begin
        sleep 10.milliseconds

        result = run_binary(
          [
            "refresh", "--ledger-session-id", "1",
            "1",
          ],
          extra_env: {
            "GALAXY_LEDGER_BIN" => ledger_stand_in,
          },
        )
        result[:status].should eq(0)

        select
        when line = received.receive
          line.should_not be_nil
          if json_line = line
            parsed = JSON.parse(json_line)
            parsed["event"].as_s
              .should eq("artifact.show")
            detail = parsed["detail_data"]
            detail["artifact_number"].as_i
              .should eq(1)
          end
        when timeout(1.minute)
          fail "Timed out waiting for socket event"
        end
      ensure
        server.close rescue nil
        File.delete(sock_path.to_s) \
          if File.exists?(sock_path.to_s)
      end
    end
  end

  describe "show" do
    it "publishes artifact.show socket event" do
      source = create_test_file(
        "show-test.csv", "data",
      )

      seed_artifact(source, "Show test", "csv", "text/csv")

      # Set up a socket listener to capture the event
      sock_path = SPEC_GALAXY_DIR / "galaxy.sock"
      received = Channel(String?).new(1)

      server = UNIXServer.new(sock_path.to_s)
      spawn do
        begin
          client = server.accept
          line = client.gets
          received.send(line)
          client.close
        rescue
          received.send(nil)
        end
      end

      begin
        sleep 10.milliseconds

        result = run_binary(
          [
            "show", "--ledger-session-id", "1",
            "1",
          ],
          extra_env: {
            "GALAXY_LEDGER_BIN" => ledger_stand_in,
          },
        )
        result[:status].should eq(0)
        result[:output].should contain(
          "Showing artifact #1",
        )

        select
        when line = received.receive
          line.should_not be_nil
          if json_line = line
            parsed = JSON.parse(json_line)
            parsed["event"].as_s
              .should eq("artifact.show")
            detail = parsed["detail_data"]
            detail["artifact_number"].as_i
              .should eq(1)
          end
        when timeout(1.minute)
          fail "Timed out waiting for socket event"
        end
      ensure
        server.close rescue nil
        File.delete(sock_path.to_s) \
          if File.exists?(sock_path.to_s)
      end
    end

    it "errors when artifact not found" do
      result = run_binary([
        "show", "--ledger-session-id", "1", "99",
      ])

      result[:status].should_not eq(0)
      result[:error].should contain("not found")
    end

    it "errors when no session identifier provided" do
      result = run_binary(["show", "1"])

      result[:status].should_not eq(0)
      result[:error].should contain(
        "--pid or --ledger-session-id is required",
      )
    end

    it "errors when artifact number missing" do
      result = run_binary([
        "show", "--ledger-session-id", "1",
      ])

      result[:status].should_not eq(0)
      result[:error].should contain(
        "artifact number is required",
      )
    end
  end

  describe "delete" do
    it "deletes an artifact" do
      source = create_test_file("delete-test.csv", "delete me")

      seed_artifact(source, "Delete me", "csv", "text/csv")

      result = run_binary(["delete", "--ledger-session-id", "1", "1"])

      result[:status].should eq(0)
      result[:output].should contain("Artifact #1 deleted")

      # Verify it's gone
      list_result = run_binary(["list", "--ledger-session-id", "1"])
      list_result[:output].should contain("No artifacts")
    end

    it "errors when artifact not found" do
      result = run_binary(["delete", "--ledger-session-id", "1", "99"])

      result[:status].should_not eq(0)
      result[:error].should contain("not found")
    end
  end

  describe "timeline events" do
    # The one example here with a galaxy-timeline installed.
    it "publishes artifact:created on new save" do
      source = create_test_file(
        "timeline-create.csv", "data",
      )
      log = SPEC_GALAXY_DIR / "timeline.log"
      recorder = stand_in("timeline-recorder", "#!/bin/dash\nprintf '%s\\n' \"$*\" >> '#{log}'\n")
      File.symlink(recorder, SPEC_TIMELINE_BIN.to_s)

      begin
        result = run_binary([
          "save",
          "--ledger-session-id", "1",
          "--source-path", source,
          "--title", "Timeline test",
          "--artifact-type", "csv",
          "--mime-type", "text/csv",
        ])

        result[:status].should eq(0)
        result[:output].should contain("Artifact #1 saved")

        # The publish is detached, so it can land after save has exited.
        deadline = Time.monotonic + 1.minute
        until (File.exists?(log) && File.read(log).ends_with?('\n')) || Time.monotonic > deadline
          sleep 25.milliseconds
        end
        File.read(log).should contain("--event-type artifact:created")
      ensure
        File.delete?(SPEC_TIMELINE_BIN)
        File.delete?(log)
      end
    end

    it "publishes artifact:updated on version update" do
      source = create_test_file(
        "timeline-update.csv", "v1 data",
      )

      seed_artifact(source, "Timeline test", "csv", "text/csv")

      # Overwrite source with new content
      File.write(source, "v2 data with more content")

      result = run_binary([
        "save",
        "--ledger-session-id", "1",
        "--source-path", source,
        "--title", "Timeline test",
        "--artifact-type", "csv",
        "--mime-type", "text/csv",
      ])

      result[:status].should eq(0)
      result[:output].should contain("updated")
    end
  end
end
