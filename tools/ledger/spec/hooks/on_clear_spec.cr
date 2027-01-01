require "../spec_helper"

describe "OnClear GALAXY_SKIP_HOOKS" do
  it "returns early when GALAXY_SKIP_HOOKS=1 is set" do
    ENV["GALAXY_SKIP_HOOKS"] = "1"

    test_session_id = "skip-hooks-test-#{Random.rand(10000)}"

    # Ensure session record exists
    ledger_session_id = GalaxyLedger::Database.create_session(test_session_id)

    hook_input = {
      "session_id" => test_session_id,
      "source"     => "clear",
    }.to_json

    result = run_binary(["on-clear"], stdin: hook_input)
    result[:status].should eq(0)

    # Should return empty output (no terminal display, no hookSpecificOutput)
    result[:output].strip.should eq("")
  ensure
    ENV.delete("GALAXY_SKIP_HOOKS")
  end
end

describe GalaxyLedger::Hooks::OnClear do
  describe "#run" do
    it "creates instance successfully" do
      handler = GalaxyLedger::Hooks::OnClear.new
      handler.should be_a(GalaxyLedger::Hooks::OnClear)
    end
  end
end

describe "OnClear JSON output" do
  test_session_id = "clear-json-#{Random.rand(10000)}"
  ledger_session_id = 0_i64

  before_each do
    GalaxyLedger::Database.delete_session(test_session_id)
    # Pass spec runner PID so the binary's Process.ppid resolves to this
    # session via PID (tier 2), preventing stale PID mappings from a
    # previous test from resolving to the wrong session.
    ledger_session_id = GalaxyLedger::Database.create_session(
      test_session_id, claude_pid: Process.pid.to_i64)
  end

  after_each do
    GalaxyLedger::Database.delete_session(test_session_id)
  end

  it "outputs clean JSON with systemMessage and hookSpecificOutput" do
    hook_input = {
      "session_id" => test_session_id,
      "source"     => "clear",
    }.to_json

    result = run_binary(["on-clear"], stdin: hook_input)
    result[:status].should eq(0)

    # Must be valid JSON
    output = JSON.parse(result[:output])
    output["systemMessage"].should be_a(JSON::Any)
    output["hookSpecificOutput"]["hookEventName"].should eq("SessionStart")
    output["hookSpecificOutput"]["additionalContext"].should be_a(JSON::Any)
  end

  it "outputs no non-JSON text on stdout" do
    hook_input = {
      "session_id" => test_session_id,
      "source"     => "clear",
    }.to_json

    result = run_binary(["on-clear"], stdin: hook_input)
    result[:status].should eq(0)

    # The entire stdout should be a single JSON object
    JSON.parse(result[:output].strip) # Should not raise
  end
end

describe "OnClear systemMessage" do
  test_session_id = "clear-sm-#{Random.rand(10000)}"
  ledger_session_id = 0_i64

  before_each do
    GalaxyLedger::Database.delete_session(test_session_id)
    ledger_session_id = GalaxyLedger::Database.create_session(
      test_session_id, claude_pid: Process.pid.to_i64)
  end

  after_each do
    GalaxyLedger::Database.delete_session(test_session_id)
  end

  it "includes session file count" do
    # Add a session file
    GalaxyLedger::Database.upsert_session_file(
      ledger_session_id, "/work/user/app.rb", :read
    )

    hook_input = {
      "session_id" => test_session_id,
      "source"     => "clear",
    }.to_json

    result = run_binary(["on-clear"], stdin: hook_input)
    output = JSON.parse(result[:output])
    msg = output["systemMessage"].as_s
    msg.should contain("1 session file")
  end

  it "omits exchange snippet from system message" do
    hook_input = {
      "session_id" => test_session_id,
      "source"     => "clear",
    }.to_json

    result = run_binary(["on-clear"], stdin: hook_input)
    output = JSON.parse(result[:output])
    msg = output["systemMessage"].as_s
    # Exchange snippet is no longer included — agent reads
    # recent turns from the timeline CLI instead
    msg.should_not contain("Last:")
  end

  it "combines counts and files in status line" do
    # Add a guideline file (counted from file_type)
    GalaxyLedger::Database.upsert_session_file(
      ledger_session_id, "/work/user/guidelines/ruby.md", :read,
      file_type: "guideline",
    )

    GalaxyLedger::Database.upsert_session_file(ledger_session_id, "/work/user/app.rb", :edit)

    hook_input = {
      "session_id" => test_session_id,
      "source"     => "clear",
    }.to_json

    result = run_binary(["on-clear"], stdin: hook_input)
    output = JSON.parse(result[:output])
    msg = output["systemMessage"].as_s
    msg.should contain("1 guideline")
    msg.should contain("2 session file")
    msg.should_not contain("decision")
  end
end

describe "OnClear additionalContext" do
  test_session_id = "clear-ctx-#{Random.rand(10000)}"
  ledger_session_id = 0_i64
  guides = File.join(File.tempname("galaxy-on-clear-guides", ""), "agent-guidelines")

  before_each do
    GalaxyLedger::Database.delete_session(test_session_id)
    ledger_session_id = GalaxyLedger::Database.create_session(
      test_session_id, claude_pid: Process.pid.to_i64)
    Dir.mkdir_p(guides)
  end

  after_each do
    GalaxyLedger::Database.delete_session(test_session_id)
    FileUtils.rm_rf(File.dirname(guides))
  end

  it "includes header and Ledger PID" do
    hook_input = {
      "session_id" => test_session_id,
      "source"     => "clear",
    }.to_json

    result = run_binary(["on-clear"], stdin: hook_input)
    output = JSON.parse(result[:output])
    ctx = output["hookSpecificOutput"]["additionalContext"].as_s
    ctx.should contain("## Session Context Handoff")
    ctx.should contain("**Ledger PID**:")
  end

  it "uses --pid in command examples" do
    hook_input = {
      "session_id" => test_session_id,
      "source"     => "clear",
    }.to_json

    result = run_binary(["on-clear"], stdin: hook_input)
    output = JSON.parse(result[:output])
    ctx = output["hookSpecificOutput"]["additionalContext"].as_s
    ctx.should contain("--pid")
    ctx.should_not contain("--session")
  end

  it "includes orientation paragraph when data exists" do
    # Add a session file so has_any_data is true
    GalaxyLedger::Database.upsert_session_file(
      ledger_session_id, "/tmp/test.cr", :read,
    )

    hook_input = {
      "session_id" => test_session_id,
      "source"     => "clear",
    }.to_json

    result = run_binary(["on-clear"], stdin: hook_input)
    output = JSON.parse(result[:output])
    ctx = output["hookSpecificOutput"]["additionalContext"].as_s
    ctx.should contain("Your context was just reset")
    ctx.should contain("full awareness")
  end

  it "includes proactive and fallback directives with PID-scoped commands" do
    # Add a session file so has_any_data is true
    GalaxyLedger::Database.upsert_session_file(
      ledger_session_id, "/tmp/test.cr", :read,
    )

    hook_input = {
      "session_id" => test_session_id,
      "source"     => "clear",
    }.to_json

    result = run_binary(["on-clear"], stdin: hook_input)
    output = JSON.parse(result[:output])
    ctx = output["hookSpecificOutput"]["additionalContext"].as_s
    pid = ctx.match!(/\*\*Ledger PID\*\*: `(\d+)`/)[1]
    ctx.should contain("### Before Your Next Response")
    ctx.should contain("    galaxy-timeline conversation --pid #{pid}\n")
    ctx.should contain("git diff")
    ctx.should contain("galaxy-ledger list-files --pid #{pid}")
    ctx.should contain("galaxy:recall")
  end

  it "gives the conversation command even when nothing else was recorded" do
    hook_input = {"session_id" => test_session_id, "source" => "clear"}.to_json

    result = run_binary(["on-clear"], stdin: hook_input)
    ctx = JSON.parse(result[:output])["hookSpecificOutput"]["additionalContext"].as_s
    ctx.should contain("galaxy-timeline conversation --pid")
  end

  it "includes guideline re-read directives with file paths" do
    # Guideline files are now tracked via file_type on session files
    {"ruby-style.md", "rspec-style.md"}.each do |name|
      path = File.join(guides, name)
      File.write(path, "")
      GalaxyLedger::Database.upsert_session_file(
        ledger_session_id, path, :read, file_type: "guideline")
    end

    hook_input = {
      "session_id" => test_session_id,
      "source"     => "clear",
    }.to_json

    result = run_binary(["on-clear"], stdin: hook_input)
    output = JSON.parse(result[:output])
    ctx = output["hookSpecificOutput"]["additionalContext"].as_s
    ctx.should contain("### Required Reading")
    ctx.should contain("MUST re-read every file below using the Read tool")
    ctx.should contain("ruby-style.md")
    ctx.should contain("rspec-style.md")
    # Proactive directive should reference Required Reading
    ctx.should contain("Re-read all guideline files")
  end

  it "requires only the guide the session opened itself, not an agent's" do
    {"own.md" => {} of String => String, "agents.md" => {"agent_id" => "a1b2c3"}}.each do |name, extra|
      File.write(File.join(guides, name), "")
      input = {
        "session_id"      => test_session_id,
        "tool_name"       => "Read",
        "tool_input"      => {"file_path" => File.join(guides, name)},
        "hook_event_name" => "PostToolUse",
      }.merge(extra)
      run_binary(["on-post-tool-use"], stdin: input.to_json)
    end

    hook_input = {"session_id" => test_session_id, "source" => "clear"}.to_json
    output = JSON.parse(run_binary(["on-clear"], stdin: hook_input)[:output])

    ctx = output["hookSpecificOutput"]["additionalContext"].as_s
    required = ctx.split("### Recent Conversation").first
    required.should contain("- `#{File.join(guides, "own.md")}`\n")
    required.should_not contain("agents.md")
    output["systemMessage"].as_s.should contain("1 guideline \u2502 2 session files")
  end

  it "lists a guide once whichever path it was read by, and leaves out one that is gone" do
    root = File.tempname("galaxy-guides", "")
    Dir.mkdir_p(File.join(root, "kept", "agent-guidelines"))
    File.symlink(File.join(root, "kept", "agent-guidelines"), File.join(root, "agent-guidelines"))
    linked = File.join(root, "agent-guidelines", "style.md")
    real = File.join(root, "kept", "agent-guidelines", "style.md")
    gone = File.join(root, "kept", "agent-guidelines", "gone.md")
    File.write(real, "")

    begin
      {linked, real, gone}.each do |path|
        input = {
          "session_id"      => test_session_id,
          "tool_name"       => "Read",
          "tool_input"      => {"file_path" => path},
          "hook_event_name" => "PostToolUse",
        }
        run_binary(["on-post-tool-use"], stdin: input.to_json)
      end
      GalaxyLedger::Database.open do |db|
        db.exec("UPDATE ledger_session_files SET last_seen_at = '2026-01-01 00:00:00' WHERE file_path = ?", real)
      end

      hook_input = {"session_id" => test_session_id, "source" => "clear"}.to_json
      result = run_binary(["on-clear"], stdin: hook_input)
      result[:status].should eq(0)
      output = JSON.parse(result[:output])

      ctx = output["hookSpecificOutput"]["additionalContext"].as_s
      required = ctx.split("### Recent Conversation").first
      required.scan(/- `([^`]+)`/).map(&.[1]).should eq([linked])
      required.should contain("1 guideline file this session had open no longer exists")
      # The one-line message counts the records, not the list.
      output["systemMessage"].as_s.should contain("3 guidelines \u2502 3 session files")
      run_binary(["list-files", "--session", test_session_id])[:output].should contain(gone)
    ensure
      FileUtils.rm_rf(root)
    end
  end

  it "requires a guide the session only searched, but not one only an agent searched" do
    {"searched.md" => {} of String => String, "agents.md" => {"agent_id" => "a1b2c3"}}.each do |name, extra|
      File.write(File.join(guides, name), "")
      input = {
        "session_id"      => test_session_id,
        "tool_name"       => "Grep",
        "tool_input"      => {"pattern" => "## Rules", "path" => File.join(guides, name)},
        "hook_event_name" => "PostToolUse",
      }.merge(extra)
      run_binary(["on-post-tool-use"], stdin: input.to_json)
    end

    hook_input = {"session_id" => test_session_id, "source" => "clear"}.to_json
    output = JSON.parse(run_binary(["on-clear"], stdin: hook_input)[:output])

    ctx = output["hookSpecificOutput"]["additionalContext"].as_s
    required = ctx.split("### Recent Conversation").first
    required.should contain("- `#{File.join(guides, "searched.md")}`\n")
    required.should_not contain("agents.md")
  end

  it "has no notes section" do
    GalaxyLedger::Database.upsert_session_file(ledger_session_id, "/tmp/test.cr", :read)

    hook_input = {"session_id" => test_session_id, "source" => "clear"}.to_json

    output = run_binary(["on-clear"], stdin: hook_input)[:output]
    output.should contain("1 session file")
    output.should_not contain("Key Decisions")
    output.should_not contain("Recent Learnings")
  end

  it "includes session file manifest split by operation" do
    GalaxyLedger::Database.upsert_session_file(ledger_session_id, "/work/user/src/app.cr", :edit)
    GalaxyLedger::Database.upsert_session_file(ledger_session_id, "/work/user/src/app.cr", :read)
    GalaxyLedger::Database.upsert_session_file(ledger_session_id, "/work/user/README.md", :read)

    hook_input = {
      "session_id" => test_session_id,
      "source"     => "clear",
    }.to_json

    result = run_binary(["on-clear"], stdin: hook_input)
    output = JSON.parse(result[:output])
    ctx = output["hookSpecificOutput"]["additionalContext"].as_s
    ctx.should contain("### Session File Manifest")
    ctx.should contain("**Edited/Written:**")
    ctx.should contain("src/app.cr")
    ctx.should contain("**Read:**")
    ctx.should contain("README.md")
  end

  it "includes artifact capture directive with PID-scoped command" do
    # Add a session file so has_any_data is true
    GalaxyLedger::Database.upsert_session_file(
      ledger_session_id, "/tmp/test.cr", :read,
    )

    hook_input = {
      "session_id" => test_session_id,
      "source"     => "clear",
    }.to_json

    result = run_binary(["on-clear"], stdin: hook_input)
    output = JSON.parse(result[:output])
    ctx = output["hookSpecificOutput"]["additionalContext"].as_s
    ctx.should contain("### Artifact Capture")
    ctx.should contain("galaxy-artifacts save --pid")
    ctx.should contain("--source-path")
    ctx.should contain("Do this silently")
  end

  it "asks galaxy-artifacts for nothing and offers no artifact text when GALAXY_DRIVEN=1" do
    GalaxyLedger::Database.upsert_session_file(
      ledger_session_id, "/tmp/test.cr", :edit,
    )
    stub = SPEC_GALAXY_DIR / "bin" / "galaxy-artifacts"
    log = SPEC_GALAXY_DIR / "artifacts_invocations.log"
    File.delete(log) if File.exists?(log)
    File.write(stub, <<-SH)
      #!/bin/dash
      echo "$@" >> "#{log}"
      echo '{"count":1,"artifacts":[{"number":1,"artifact_type":"csv","title":"Data"}]}'
      SH
    File.chmod(stub, 0o755)

    begin
      hook_input = {
        "session_id" => test_session_id,
        "source"     => "clear",
      }.to_json

      driven = run_binary(["on-clear"], stdin: hook_input, extra_env: {"GALAXY_DRIVEN" => "1"})
      output = JSON.parse(driven[:output])
      ctx = output["hookSpecificOutput"]["additionalContext"].as_s
      ctx.should_not contain("Artifact")
      ctx.should contain("### Session File Manifest")
      output["systemMessage"].as_s.should_not contain("artifact")
      File.exists?(log).should be_false

      plain = run_binary(["on-clear"], stdin: hook_input)
      ctx = JSON.parse(plain[:output])["hookSpecificOutput"]["additionalContext"].as_s
      ctx.should contain("### Session Artifacts (1 saved)")
      ctx.should contain("### Artifact Capture")
    ensure
      File.delete?(stub)
      File.delete(log) if File.exists?(log)
    end
  end

  # A galaxy-snapshots binary left installed, answering as if this session had
  # saved one, must not bring the old section back.
  it "never includes snapshots, even when a snapshots binary is installed" do
    GalaxyLedger::Database.upsert_session_file(
      ledger_session_id, "/tmp/test.cr", :read,
    )
    stub = SPEC_GALAXY_DIR / "bin" / "galaxy-snapshots"
    File.write(
      stub,
      %(#!/bin/dash\necho '{"count":1,"total_chars":10,"snapshots":[]}'\n),
    )
    File.chmod(stub, 0o755)

    begin
      hook_input = {
        "session_id" => test_session_id,
        "source"     => "clear",
      }.to_json

      result = run_binary(["on-clear"], stdin: hook_input)
      output = JSON.parse(result[:output])
      ctx = output["hookSpecificOutput"]["additionalContext"].as_s
      ctx.should_not contain("Snapshot")
      output["systemMessage"].as_s.should_not contain("snapshot")
    ensure
      File.delete(stub) if File.exists?(stub)
    end
  end
end

describe "OnClear cwd and git_branch in additionalContext" do
  it "includes working directory when session has cwd" do
    test_session_id = "clear-cwd-#{Random.rand(10000)}"
    ledger_session_id = GalaxyLedger::Database.create_session(test_session_id)
    GalaxyLedger::Database.update_session(ledger_session_id, cwd: "#{Path.home}/projects/my-app")

    # Add data so we get full context (not empty)
    GalaxyLedger::Database.upsert_session_file(ledger_session_id, "/tmp/test.cr", :read)

    hook_input = {"session_id" => test_session_id, "source" => "clear"}.to_json

    result = run_binary(["on-clear"], stdin: hook_input)
    output = JSON.parse(result[:output])
    ctx = output["hookSpecificOutput"]["additionalContext"].as_s
    ctx.should contain("**Working directory**: `~/projects/my-app`")
  end

  it "uses previous_cwd from context JSON when status line has overwritten cwd" do
    test_session_id = "clear-prev-cwd-#{Random.rand(10000)}"
    ledger_session_id = GalaxyLedger::Database.create_session(test_session_id,
      cwd: "#{Path.home}/projects/galaxy",
    )

    # Simulate the timing issue: status line fires after reset and overwrites
    # cwd to the project root, but previous_cwd is preserved in context JSON.
    status = GalaxyLedger::ContextStatus.from_json(%({"cwd":"#{Path.home}/projects/my-app","context":{"percentage":5.0}}))
    GalaxyLedger::Database.update_session_metrics(ledger_session_id, status)

    # Add data so we get full context (not empty)
    GalaxyLedger::Database.upsert_session_file(ledger_session_id, "/tmp/test.cr", :read)

    hook_input = {"session_id" => test_session_id, "source" => "clear"}.to_json

    result = run_binary(["on-clear"], stdin: hook_input)
    output = JSON.parse(result[:output])
    ctx = output["hookSpecificOutput"]["additionalContext"].as_s
    # Should show the PREVIOUS cwd (where user was working), not the current
    # cwd (project root after reset)
    ctx.should contain("**Working directory**: `~/projects/galaxy`")
    ctx.should_not contain("**Working directory**: `~/projects/my-app`")
  end

  it "includes git branch when session has git_branch" do
    test_session_id = "clear-branch-#{Random.rand(10000)}"
    ledger_session_id = GalaxyLedger::Database.create_session(test_session_id)
    GalaxyLedger::Database.update_session(ledger_session_id, git_branch: "kr/feature-branch")

    GalaxyLedger::Database.upsert_session_file(ledger_session_id, "/tmp/test.cr", :read)

    hook_input = {"session_id" => test_session_id, "source" => "clear"}.to_json

    result = run_binary(["on-clear"], stdin: hook_input)
    output = JSON.parse(result[:output])
    ctx = output["hookSpecificOutput"]["additionalContext"].as_s
    ctx.should contain("**Git branch**: `kr/feature-branch`")
  end

  it "omits working directory and git branch when nil" do
    test_session_id = "clear-no-cwd-#{Random.rand(10000)}"
    ledger_session_id = GalaxyLedger::Database.create_session(test_session_id)

    GalaxyLedger::Database.upsert_session_file(ledger_session_id, "/tmp/test.cr", :read)

    hook_input = {"session_id" => test_session_id, "source" => "clear"}.to_json

    result = run_binary(["on-clear"], stdin: hook_input)
    output = JSON.parse(result[:output])
    ctx = output["hookSpecificOutput"]["additionalContext"].as_s
    ctx.should_not contain("**Working directory**:")
    ctx.should_not contain("**Git branch**:")
  end

  it "includes both cwd and git_branch together" do
    test_session_id = "clear-both-#{Random.rand(10000)}"
    ledger_session_id = GalaxyLedger::Database.create_session(test_session_id)
    GalaxyLedger::Database.update_session(
      ledger_session_id,
      cwd: "#{Path.home}/projects/galaxy",
      git_branch: "main",
    )

    GalaxyLedger::Database.upsert_session_file(ledger_session_id, "/tmp/test.cr", :read)

    hook_input = {"session_id" => test_session_id, "source" => "clear"}.to_json

    result = run_binary(["on-clear"], stdin: hook_input)
    output = JSON.parse(result[:output])
    ctx = output["hookSpecificOutput"]["additionalContext"].as_s
    ctx.should contain("**Working directory**: `~/projects/galaxy`")
    ctx.should contain("**Git branch**: `main`")
  end
end

describe "OnClear edge cases" do
  it "handles empty session_id gracefully" do
    hook_input = {
      "session_id" => "",
      "source"     => "clear",
    }.to_json

    result = run_binary(["on-clear"], stdin: hook_input)
    result[:status].should eq(0)
    output = JSON.parse(result[:output])
    output["hookSpecificOutput"].should_not be_nil
  end

  it "handles empty stdin gracefully" do
    result = run_binary(["on-clear"], stdin: "")
    result[:status].should eq(0)
    output = JSON.parse(result[:output])
    output["hookSpecificOutput"].should_not be_nil
  end

  it "handles malformed JSON stdin gracefully" do
    result = run_binary(["on-clear"], stdin: "not valid json {{{")
    result[:status].should eq(0)
    output = JSON.parse(result[:output])
    output["hookSpecificOutput"].should_not be_nil
  end
end

describe "OnClear cwd reset timing regression" do
  # End-to-end test for the cwd timing issue:
  # 1. Session starts in /projects/galaxy (status line updates cwd)
  # 2. /clear fires → Claude resets to project root
  # 3. Status line fires → overwrites cwd to /projects/my-app
  # 4. Handoff should still report /projects/galaxy (from previous_cwd)

  it "full cycle: status line updates, cwd changes on reset, handoff reports previous" do
    session_id = "e2e-cwd-reset-#{Random.rand(100000)}"
    ledger_session_id = GalaxyLedger::Database.create_session(session_id,
      cwd: "#{Path.home}/projects/my-app",
    )

    begin
      # Step 1: Status line updates cwd to where user cd'd during session
      status1 = GalaxyLedger::ContextStatus.from_json(
        %({"cwd":"#{Path.home}/projects/galaxy","context":{"percentage":25.0}})
      )
      GalaxyLedger::Database.update_session_metrics(ledger_session_id, status1)

      # Verify: cwd is now galaxy, previous_cwd is my-app
      s1 = GalaxyLedger::Database.get_session(session_id).not_nil!
      s1.cwd.should eq("#{Path.home}/projects/galaxy")
      JSON.parse(s1.context)["previous_cwd"].as_s.should eq("#{Path.home}/projects/my-app")

      # Step 2: More status line ticks with same cwd (previous_cwd stays put)
      status2 = GalaxyLedger::ContextStatus.from_json(
        %({"cwd":"#{Path.home}/projects/galaxy","context":{"percentage":40.0}})
      )
      GalaxyLedger::Database.update_session_metrics(ledger_session_id, status2)

      s2 = GalaxyLedger::Database.get_session(session_id).not_nil!
      JSON.parse(s2.context)["previous_cwd"].as_s.should eq("#{Path.home}/projects/my-app")

      # Step 3: /clear happens → Claude resets → status line pushes project root
      status3 = GalaxyLedger::ContextStatus.from_json(
        %({"cwd":"#{Path.home}/projects/my-app","context":{"percentage":5.0}})
      )
      GalaxyLedger::Database.update_session_metrics(ledger_session_id, status3)

      # Verify: cwd is now my-app (wrong), but previous_cwd is galaxy (correct)
      s3 = GalaxyLedger::Database.get_session(session_id).not_nil!
      s3.cwd.should eq("#{Path.home}/projects/my-app")
      JSON.parse(s3.context)["previous_cwd"].as_s.should eq("#{Path.home}/projects/galaxy")

      # Step 4: Handoff runs — should use previous_cwd, not cwd
      GalaxyLedger::Database.upsert_session_file(ledger_session_id, "/tmp/test.cr", :read)

      hook_input = {"session_id" => session_id, "source" => "clear"}.to_json
      result = run_binary(["on-clear"], stdin: hook_input)
      result[:status].should eq(0)

      output = JSON.parse(result[:output])
      ctx = output["hookSpecificOutput"]["additionalContext"].as_s
      ctx.should contain("**Working directory**: `~/projects/galaxy`")
      ctx.should_not contain("**Working directory**: `~/projects/my-app`")
    ensure
      GalaxyLedger::Database.delete_session(session_id)
    end
  end

  it "falls back to live cwd when no previous_cwd exists" do
    session_id = "e2e-cwd-no-prev-#{Random.rand(100000)}"
    ledger_session_id = GalaxyLedger::Database.create_session(session_id,
      cwd: "#{Path.home}/projects/my-app",
    )

    begin
      # No status line updates — no previous_cwd in context JSON
      GalaxyLedger::Database.upsert_session_file(ledger_session_id, "/tmp/test.cr", :read)

      hook_input = {"session_id" => session_id, "source" => "clear"}.to_json
      result = run_binary(["on-clear"], stdin: hook_input)
      result[:status].should eq(0)

      output = JSON.parse(result[:output])
      ctx = output["hookSpecificOutput"]["additionalContext"].as_s
      ctx.should contain("**Working directory**: `~/projects/my-app`")
    ensure
      GalaxyLedger::Database.delete_session(session_id)
    end
  end
end

describe "OnClear last_stop_cwd handoff preference" do
  # Regression tests for the handoff CWD preference chain:
  #   last_stop_cwd > previous_cwd > cwd (live column)
  #
  # The Stop hook stamps last_stop_cwd at end-of-turn. The handoff should
  # prefer this over the status-line-driven previous_cwd and the live cwd
  # (which may already reflect the post-reset project root).

  it "prefers last_stop_cwd over previous_cwd in handoff" do
    session_id = "clear-stop-cwd-pref-#{Random.rand(100000)}"
    ledger_session_id = GalaxyLedger::Database.create_session(session_id,
      cwd: "#{Path.home}/projects/my-app",
    )

    begin
      # Status line updates cwd → previous_cwd captures old value
      status = GalaxyLedger::ContextStatus.from_json(
        %({"cwd":"#{Path.home}/projects/galaxy","context":{"percentage":30.0}})
      )
      GalaxyLedger::Database.update_session_metrics(ledger_session_id, status)

      # Stop hook stamps last_stop_cwd (the real working dir)
      GalaxyLedger::Database.stamp_stop_cwd(ledger_session_id, "#{Path.home}/projects/galaxy-poc")

      # Add data so handoff renders full context
      GalaxyLedger::Database.upsert_session_file(ledger_session_id, "/tmp/test.cr", :read)

      hook_input = {"session_id" => session_id, "source" => "clear"}.to_json
      result = run_binary(["on-clear"], stdin: hook_input)
      result[:status].should eq(0)

      output = JSON.parse(result[:output])
      ctx = output["hookSpecificOutput"]["additionalContext"].as_s
      # Should use last_stop_cwd, NOT previous_cwd or live cwd
      ctx.should contain("**Working directory**: `~/projects/galaxy-poc`")
      ctx.should_not contain("**Working directory**: `~/projects/galaxy`")
      ctx.should_not contain("**Working directory**: `~/projects/my-app`")
    ensure
      GalaxyLedger::Database.delete_session(session_id)
    end
  end

  it "falls back to previous_cwd when last_stop_cwd is absent" do
    session_id = "clear-no-stop-cwd-#{Random.rand(100000)}"
    ledger_session_id = GalaxyLedger::Database.create_session(session_id,
      cwd: "#{Path.home}/projects/my-app",
    )

    begin
      # Status line updates but no Stop hook stamps last_stop_cwd
      status = GalaxyLedger::ContextStatus.from_json(
        %({"cwd":"#{Path.home}/projects/galaxy","context":{"percentage":30.0}})
      )
      GalaxyLedger::Database.update_session_metrics(ledger_session_id, status)

      GalaxyLedger::Database.upsert_session_file(ledger_session_id, "/tmp/test.cr", :read)

      hook_input = {"session_id" => session_id, "source" => "clear"}.to_json
      result = run_binary(["on-clear"], stdin: hook_input)
      result[:status].should eq(0)

      output = JSON.parse(result[:output])
      ctx = output["hookSpecificOutput"]["additionalContext"].as_s
      # Should fall back to previous_cwd (my-app was the cwd before galaxy)
      ctx.should contain("**Working directory**: `~/projects/my-app`")
    ensure
      GalaxyLedger::Database.delete_session(session_id)
    end
  end

  it "full cycle: stop stamps cwd, status line clobbers after reset, handoff still correct" do
    session_id = "clear-full-cycle-#{Random.rand(100000)}"
    ledger_session_id = GalaxyLedger::Database.create_session(session_id,
      cwd: "#{Path.home}/projects/my-app",
    )

    begin
      # Step 1: User cd's to galaxy-poc during session (status line updates)
      status1 = GalaxyLedger::ContextStatus.from_json(
        %({"cwd":"#{Path.home}/projects/galaxy-poc","context":{"percentage":25.0}})
      )
      GalaxyLedger::Database.update_session_metrics(ledger_session_id, status1)

      # Step 2: Claude briefly cd's to galaxy to read a file (status line updates)
      status2 = GalaxyLedger::ContextStatus.from_json(
        %({"cwd":"#{Path.home}/projects/galaxy","context":{"percentage":30.0}})
      )
      GalaxyLedger::Database.update_session_metrics(ledger_session_id, status2)

      # Step 3: Claude cd's back to galaxy-poc (status line updates)
      status3 = GalaxyLedger::ContextStatus.from_json(
        %({"cwd":"#{Path.home}/projects/galaxy-poc","context":{"percentage":35.0}})
      )
      GalaxyLedger::Database.update_session_metrics(ledger_session_id, status3)

      # Step 4: Stop hook fires at end of turn — stamps galaxy-poc
      GalaxyLedger::Database.stamp_stop_cwd(ledger_session_id, "#{Path.home}/projects/galaxy-poc")

      # Step 5: /clear happens → Claude resets → status line pushes project root
      status4 = GalaxyLedger::ContextStatus.from_json(
        %({"cwd":"#{Path.home}/projects/my-app","context":{"percentage":5.0}})
      )
      GalaxyLedger::Database.update_session_metrics(ledger_session_id, status4)

      # Verify intermediate state: cwd is my-app (wrong), previous_cwd is
      # galaxy-poc (would be correct by luck here), but last_stop_cwd is
      # galaxy-poc (deterministically correct)
      s = GalaxyLedger::Database.get_session(session_id).not_nil!
      s.cwd.should eq("#{Path.home}/projects/my-app")
      ctx = JSON.parse(s.context)
      ctx["last_stop_cwd"].as_s.should eq("#{Path.home}/projects/galaxy-poc")

      # Step 6: Handoff runs
      GalaxyLedger::Database.upsert_session_file(ledger_session_id, "/tmp/test.cr", :read)

      hook_input = {"session_id" => session_id, "source" => "clear"}.to_json
      result = run_binary(["on-clear"], stdin: hook_input)
      result[:status].should eq(0)

      output = JSON.parse(result[:output])
      handoff_ctx = output["hookSpecificOutput"]["additionalContext"].as_s
      handoff_ctx.should contain("**Working directory**: `~/projects/galaxy-poc`")
      handoff_ctx.should_not contain("**Working directory**: `~/projects/my-app`")
      handoff_ctx.should_not contain("**Working directory**: `~/projects/galaxy`")
    ensure
      GalaxyLedger::Database.delete_session(session_id)
    end
  end

  it "full cycle: multi-repo drift where previous_cwd would be wrong" do
    # This is the exact scenario from the bug report:
    # User works in galaxy-poc, Claude briefly visits galaxy,
    # previous_cwd captures galaxy (wrong), but last_stop_cwd is galaxy-poc.
    session_id = "clear-drift-#{Random.rand(100000)}"
    ledger_session_id = GalaxyLedger::Database.create_session(session_id,
      cwd: "#{Path.home}/projects/my-app",
    )

    begin
      # Status line ticks: my-app → galaxy-poc
      status1 = GalaxyLedger::ContextStatus.from_json(
        %({"cwd":"#{Path.home}/projects/galaxy-poc","context":{"percentage":20.0}})
      )
      GalaxyLedger::Database.update_session_metrics(ledger_session_id, status1)

      # Status line ticks: galaxy-poc → galaxy (Claude checks something)
      status2 = GalaxyLedger::ContextStatus.from_json(
        %({"cwd":"#{Path.home}/projects/galaxy","context":{"percentage":25.0}})
      )
      GalaxyLedger::Database.update_session_metrics(ledger_session_id, status2)

      # Status line ticks: galaxy → galaxy-poc (Claude goes back)
      status3 = GalaxyLedger::ContextStatus.from_json(
        %({"cwd":"#{Path.home}/projects/galaxy-poc","context":{"percentage":30.0}})
      )
      GalaxyLedger::Database.update_session_metrics(ledger_session_id, status3)
      # At this point: cwd=galaxy-poc, previous_cwd=galaxy (WRONG for handoff)

      # Stop hook stamps the correct working directory
      GalaxyLedger::Database.stamp_stop_cwd(ledger_session_id, "#{Path.home}/projects/galaxy-poc")

      # /clear → status line pushes project root
      status4 = GalaxyLedger::ContextStatus.from_json(
        %({"cwd":"#{Path.home}/projects/my-app","context":{"percentage":5.0}})
      )
      GalaxyLedger::Database.update_session_metrics(ledger_session_id, status4)
      # Now: cwd=my-app, previous_cwd=galaxy-poc, last_stop_cwd=galaxy-poc
      # Without last_stop_cwd, if previous_cwd had drifted to galaxy,
      # handoff would report the wrong directory.

      GalaxyLedger::Database.upsert_session_file(ledger_session_id, "/tmp/test.cr", :read)

      hook_input = {"session_id" => session_id, "source" => "clear"}.to_json
      result = run_binary(["on-clear"], stdin: hook_input)
      result[:status].should eq(0)

      output = JSON.parse(result[:output])
      handoff_ctx = output["hookSpecificOutput"]["additionalContext"].as_s
      handoff_ctx.should contain("**Working directory**: `~/projects/galaxy-poc`")
    ensure
      GalaxyLedger::Database.delete_session(session_id)
    end
  end
end

describe "OnClear timeline recording" do
  it "succeeds even when galaxy-timeline is unavailable" do
    # OnClear calls galaxy-timeline record --json synchronously.
    # When the binary is unavailable, record_timeline_event returns nil
    # and ContextHandoff receives timeline_event_id: nil — both the
    # initial record and the enrichment are skipped gracefully.
    test_session_id = "clear-timeline-#{Random.rand(10000)}"
    ledger_session_id = GalaxyLedger::Database.create_session(
      test_session_id, claude_pid: Process.pid.to_i64)

    hook_input = {
      "session_id" => test_session_id,
      "source"     => "clear",
    }.to_json

    result = run_binary(["on-clear"], stdin: hook_input)
    result[:status].should eq(0)

    output = JSON.parse(result[:output])
    output["systemMessage"].as_s.should contain("Handoff")
    ctx = output["hookSpecificOutput"]["additionalContext"].as_s
    ctx.should contain("## Session Context Handoff")
  end

  it "still produces full handoff with session data" do
    test_session_id = "clear-timeline-data-#{Random.rand(10000)}"
    ledger_session_id = GalaxyLedger::Database.create_session(
      test_session_id, claude_pid: Process.pid.to_i64)

    GalaxyLedger::Database.upsert_session_file(
      ledger_session_id, "/tmp/test.cr", :edit,
    )

    hook_input = {
      "session_id" => test_session_id,
      "source"     => "clear",
    }.to_json

    result = run_binary(["on-clear"], stdin: hook_input)
    result[:status].should eq(0)

    output = JSON.parse(result[:output])
    ctx = output["hookSpecificOutput"]["additionalContext"].as_s
    ctx.should contain("### Session File Manifest")
  end
end

describe "OnClear orphan turn cleanup" do
  around_each { |example| with_silent_timeline { example.run } }

  it "deletes orphaned turn state file during clear" do
    test_session_id = "clear-orphan-#{Random.rand(10000)}"
    ledger_session_id = GalaxyLedger::Database.create_session(
      test_session_id, claude_pid: Process.pid.to_i64)

    # Create an orphaned turn state file
    GalaxyLedger::Hooks::TurnState.write(
      test_session_id,
      "orphan-uuid-clear",
      "orphan message from clear",
    )

    GalaxyLedger::Hooks::TurnState.exists?(
      test_session_id,
    ).should be_true

    hook_input = {
      "session_id" => test_session_id,
      "source"     => "clear",
    }.to_json

    result = run_binary(["on-clear"], stdin: hook_input)
    result[:status].should eq(0)

    # The orphaned turn state file should be cleaned up
    GalaxyLedger::Hooks::TurnState.exists?(
      test_session_id,
    ).should be_false
  end

  it "succeeds when no orphaned turn state exists" do
    test_session_id = "clear-no-orphan-#{Random.rand(10000)}"
    GalaxyLedger::Database.create_session(
      test_session_id, claude_pid: Process.pid.to_i64)

    GalaxyLedger::Hooks::TurnState.exists?(
      test_session_id,
    ).should be_false

    hook_input = {
      "session_id" => test_session_id,
      "source"     => "clear",
    }.to_json

    result = run_binary(["on-clear"], stdin: hook_input)
    result[:status].should eq(0)

    output = JSON.parse(result[:output])
    output["systemMessage"].should be_a(JSON::Any)
  end
end

# The hand-off's event is filled in by a second run of the timeline program. A
# long working directory makes its text long.
describe "OnClear hands the hand-off to the timeline" do
  it_hands_over_whole do
    sid = "clear-whole-#{Random.rand(100000)}"
    lid = GalaxyLedger::Database.create_session(sid)
    text = "/#{long_text}"
    GalaxyLedger::Database.stamp_stop_cwd(lid, text)
    flush_wal

    Handover.new(
      hook: "on-clear",
      stdin: {"session_id" => sid, "source" => "clear"}.to_json,
      runs_it_first: true,
      check: ->(args : Array(String), received : String, output : String) : Nil do
        args.should eq(["update", "1", "--detail-data-stdin"])
        detail = JSON.parse(received)
        detail.as_h.keys.should eq(["source", "cwd", "git_branch", "files_edited_count", "files_read_count",
                                    "artifact_count", "handoff_system_message", "handoff_content"])
        (detail["cwd"].as_s == text).should be_true
        handed_off = JSON.parse(output)["hookSpecificOutput"]["additionalContext"].as_s
        (detail["handoff_content"].as_s == handed_off).should be_true
        handed_off.bytesize.should be > 200 * 1024
      end,
      went_on: ->(output : String) : Nil do
        JSON.parse(output)["hookSpecificOutput"]["additionalContext"].as_s
          .should contain("## Session Context Handoff")
      end,
    )
  end
end
