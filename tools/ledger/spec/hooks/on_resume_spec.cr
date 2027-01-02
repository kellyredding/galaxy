require "../spec_helper"

describe "OnResume GALAXY_SKIP_HOOKS" do
  it "returns early when GALAXY_SKIP_HOOKS=1 is set" do
    test_session_id = "skip-hooks-resume-#{Random.rand(10000)}"
    hook_input = {"session_id" => test_session_id}.to_json

    result = run_here(["on-resume"], stdin: hook_input, extra_env: {"GALAXY_SKIP_HOOKS" => "1"})
    result[:status].should eq(0)
    result[:output].strip.should eq("")
  end
end

describe GalaxyLedger::Hooks::OnResume do
  describe "#run" do
    it "creates instance successfully" do
      handler = GalaxyLedger::Hooks::OnResume.new
      handler.should be_a(GalaxyLedger::Hooks::OnResume)
    end
  end
end

describe "OnResume JSON output" do
  it "outputs clean JSON with systemMessage and hookSpecificOutput" do
    test_session_id = "resume-json-#{Random.rand(10000)}"
    GalaxyLedger::Database.create_session(test_session_id)

    hook_input = {"session_id" => test_session_id}.to_json

    result = run_here(["on-resume"], stdin: hook_input)
    result[:status].should eq(0)

    output = JSON.parse(result[:output])
    output["systemMessage"].should be_a(JSON::Any)
    output["hookSpecificOutput"]["hookEventName"].should eq("SessionStart")
    output["hookSpecificOutput"]["additionalContext"].should be_a(JSON::Any)
  end
end

describe "OnResume systemMessage" do
  it "shows 'Resumed' prefix" do
    test_session_id = "resume-sm-#{Random.rand(10000)}"
    GalaxyLedger::Database.create_session(test_session_id)

    hook_input = {"session_id" => test_session_id}.to_json

    result = run_here(["on-resume"], stdin: hook_input)
    output = JSON.parse(result[:output])
    msg = output["systemMessage"].as_s
    msg.should contain("Resumed")
  end

  it "shows data counts when session has data" do
    test_session_id = "resume-sm-data-#{Random.rand(10000)}"
    ledger_id = GalaxyLedger::Database.create_session(test_session_id)

    2.times do |i|
      GalaxyLedger::Database.upsert_session_file(ledger_id, "/work/user/resume-#{i}.cr", :read)
    end

    hook_input = {"session_id" => test_session_id}.to_json

    result = run_here(["on-resume"], stdin: hook_input)
    output = JSON.parse(result[:output])
    msg = output["systemMessage"].as_s
    msg.should contain("Resumed")
    msg.should contain("2 session files")
  end
end

describe "OnResume additionalContext" do
  it "includes Galaxy Ledger heading" do
    test_session_id = "resume-ctx-#{Random.rand(10000)}"
    GalaxyLedger::Database.create_session(test_session_id)

    hook_input = {"session_id" => test_session_id}.to_json

    result = run_here(["on-resume"], stdin: hook_input)
    output = JSON.parse(result[:output])
    ctx = output["hookSpecificOutput"]["additionalContext"].as_s
    ctx.should contain("## Galaxy Ledger")
  end

  it "includes Ledger PID" do
    test_session_id = "resume-ctx-pid-#{Random.rand(10000)}"
    GalaxyLedger::Database.create_session(test_session_id)

    hook_input = {"session_id" => test_session_id}.to_json

    result = run_here(["on-resume"], stdin: hook_input)
    output = JSON.parse(result[:output])
    ctx = output["hookSpecificOutput"]["additionalContext"].as_s
    ctx.should contain("**Ledger PID**:")
  end

  it "says in one line what the ledger saves, without listing what it captures" do
    test_session_id = "resume-ctx-aware-#{Random.rand(10000)}"
    GalaxyLedger::Database.create_session(test_session_id)

    hook_input = {"session_id" => test_session_id}.to_json

    result = run_here(["on-resume"], stdin: hook_input)
    output = JSON.parse(result[:output])
    ctx = output["hookSpecificOutput"]["additionalContext"].as_s
    ctx.should contain("The Galaxy Ledger saves this session's messages and file activity")
    ctx.should_not contain("persistent context ledger")
    ctx.should_not contain("captured automatically by hooks")
    ctx.should_not contain("action needed for any of these")
  end

  it "mentions no decisions or learnings" do
    test_session_id = "resume-ctx-notes-#{Random.rand(10000)}"
    ledger_id = GalaxyLedger::Database.create_session(test_session_id)
    GalaxyLedger::Database.upsert_session_file(ledger_id, "/work/user/app.cr", :read)

    result = run_here(["on-resume"], stdin: {"session_id" => test_session_id}.to_json)
    result[:output].downcase.should_not contain("decision")
    result[:output].downcase.should_not contain("learning")
  end

  it "points at list-files with --pid and the recall skill, and no general lookups" do
    test_session_id = "resume-ctx-lookup-#{Random.rand(10000)}"
    GalaxyLedger::Database.create_session(test_session_id)

    hook_input = {"session_id" => test_session_id}.to_json

    result = run_here(["on-resume"], stdin: hook_input)
    output = JSON.parse(result[:output])
    ctx = output["hookSpecificOutput"]["additionalContext"].as_s
    ctx.should contain("galaxy-ledger list-files --pid")
    ctx.should contain("galaxy:recall")
    ctx.should_not contain("git diff")
    ctx.should_not contain("Normal exploration")
  end

  it "leaves out the resumed session note and file counts, whatever the data" do
    test_session_id = "resume-ctx-note-#{Random.rand(10000)}"
    ledger_id = GalaxyLedger::Database.create_session(test_session_id)

    GalaxyLedger::Database.upsert_session_file(ledger_id, "/work/user/app.cr", :read)
    GalaxyLedger::Database.upsert_session_file(
      ledger_id, "/work/user/guidelines/ruby.md", :read,
      file_type: "guideline",
    )

    hook_input = {"session_id" => test_session_id}.to_json

    result = run_here(["on-resume"], stdin: hook_input)
    output = JSON.parse(result[:output])
    ctx = output["hookSpecificOutput"]["additionalContext"].as_s
    ctx.should_not contain("resumed session")
    ctx.should_not contain("conversation history is already")
    ctx.should_not contain("session files tracked")
    ctx.should_not contain("1 guideline")
  end

  it "keeps the counts in the system message" do
    test_session_id = "resume-ctx-counts-#{Random.rand(10000)}"
    ledger_id = GalaxyLedger::Database.create_session(test_session_id)

    # Add guideline file (counted from file_type)
    GalaxyLedger::Database.upsert_session_file(
      ledger_id, "/work/user/guidelines/ruby.md", :read,
      file_type: "guideline",
    )

    GalaxyLedger::Database.upsert_session_file(ledger_id, "/work/user/app.cr", :read)

    hook_input = {"session_id" => test_session_id}.to_json

    result = run_here(["on-resume"], stdin: hook_input)
    output = JSON.parse(result[:output])
    msg = output["systemMessage"].as_s
    msg.should contain("1 guideline")
    msg.should contain("2 session files")
  end
end

describe "OnResume cwd and git_branch in additionalContext" do
  it "includes working directory when session has cwd" do
    test_session_id = "resume-cwd-#{Random.rand(10000)}"
    ledger_id = GalaxyLedger::Database.create_session(test_session_id)
    GalaxyLedger::Database.update_session(ledger_id, cwd: "#{Path.home}/projects/my-app")

    hook_input = {"session_id" => test_session_id}.to_json

    result = run_here(["on-resume"], stdin: hook_input)
    output = JSON.parse(result[:output])
    ctx = output["hookSpecificOutput"]["additionalContext"].as_s
    ctx.should contain("**Working directory**: `~/projects/my-app`")
  end

  it "includes git branch when session has git_branch" do
    test_session_id = "resume-branch-#{Random.rand(10000)}"
    ledger_id = GalaxyLedger::Database.create_session(test_session_id)
    GalaxyLedger::Database.update_session(ledger_id, git_branch: "kr/feature-branch")

    hook_input = {"session_id" => test_session_id}.to_json

    result = run_here(["on-resume"], stdin: hook_input)
    output = JSON.parse(result[:output])
    ctx = output["hookSpecificOutput"]["additionalContext"].as_s
    ctx.should contain("**Git branch**: `kr/feature-branch`")
  end

  it "omits working directory and git branch when nil" do
    test_session_id = "resume-no-cwd-#{Random.rand(10000)}"
    GalaxyLedger::Database.create_session(test_session_id)

    hook_input = {"session_id" => test_session_id}.to_json

    result = run_here(["on-resume"], stdin: hook_input)
    output = JSON.parse(result[:output])
    ctx = output["hookSpecificOutput"]["additionalContext"].as_s
    ctx.should_not contain("**Working directory**:")
    ctx.should_not contain("**Git branch**:")
  end

  it "includes both cwd and git_branch together" do
    test_session_id = "resume-both-#{Random.rand(10000)}"
    ledger_id = GalaxyLedger::Database.create_session(test_session_id)
    GalaxyLedger::Database.update_session(
      ledger_id,
      cwd: "#{Path.home}/projects/galaxy",
      git_branch: "main",
    )

    hook_input = {"session_id" => test_session_id}.to_json

    result = run_here(["on-resume"], stdin: hook_input)
    output = JSON.parse(result[:output])
    ctx = output["hookSpecificOutput"]["additionalContext"].as_s
    ctx.should contain("**Working directory**: `~/projects/galaxy`")
    ctx.should contain("**Git branch**: `main`")
  end

  it "leaves out a cd directive when cwd is present" do
    test_session_id = "resume-cwd-directive-#{Random.rand(10000)}"
    ledger_id = GalaxyLedger::Database.create_session(test_session_id)
    GalaxyLedger::Database.update_session(
      ledger_id,
      cwd: "#{Path.home}/projects/my-app",
    )

    hook_input = {"session_id" => test_session_id}.to_json

    result = run_here(["on-resume"], stdin: hook_input)
    output = JSON.parse(result[:output])
    ctx = output["hookSpecificOutput"]["additionalContext"].as_s
    ctx.should contain("**Working directory**: `~/projects/my-app`")
    ctx.should_not contain("**REQUIRED**")
    ctx.should_not contain("`cd`")
  end

  it "prefers last_stop_cwd over cwd column via best_cwd" do
    test_session_id = "resume-best-cwd-#{Random.rand(10000)}"
    ledger_id = GalaxyLedger::Database.create_session(test_session_id)

    # Set the cwd column to the project root
    GalaxyLedger::Database.update_session(
      ledger_id,
      cwd: "#{Path.home}/projects/galaxy",
    )

    # Stamp last_stop_cwd to a deeper subdirectory
    GalaxyLedger::Database.stamp_stop_cwd(
      ledger_id,
      "#{Path.home}/projects/galaxy/tools/ledger",
    )

    hook_input = {"session_id" => test_session_id}.to_json

    result = run_here(["on-resume"], stdin: hook_input)
    output = JSON.parse(result[:output])
    ctx = output["hookSpecificOutput"]["additionalContext"].as_s
    ctx.should contain("~/projects/galaxy/tools/ledger")
  end
end

describe "OnResume resolves to original session via env var" do
  it "resolves existing session and registers new hook session_id" do
    # Setup: create original session with env var
    original_hook_id = "resume-resolve-orig-#{Random.rand(10000)}"
    env_id = "resume-resolve-env-#{Random.rand(10000)}"
    original_ledger_id = GalaxyLedger::Database.create_session(original_hook_id)
    GalaxyLedger::Database.register_session_identifier(original_ledger_id, env_id)

    # Add data to verify we resolve to the right session
    GalaxyLedger::Database.upsert_session_file(original_ledger_id, "/original/session.cr", :read)

    # Resume: new hook session_id, same env var
    new_hook_id = "resume-resolve-new-#{Random.rand(10000)}"
    hook_input = {"session_id" => new_hook_id}.to_json

    result = run_here(
      ["on-resume"],
      stdin: hook_input,
      extra_env: {"CLAUDE_CLI_SESSION_ID" => env_id},
    )
    result[:status].should eq(0)

    # New hook_id should map to the original session
    GalaxyLedger::Database.resolve_session_identifier(new_hook_id).should eq(original_ledger_id)

    output = JSON.parse(result[:output])
    output["systemMessage"].as_s.should contain("1 session file")
  end

  it "resolves a nested claude's own id to the session filed apart for it, not the env var's" do
    root_id = "resume-nested-root-#{Random.rand(10000)}"
    root = GalaxyLedger::Database.create_session(root_id, claude_pid: 99995_i64)
    nested_id = "resume-nested-own-#{Random.rand(10000)}"
    nested = GalaxyLedger::Database.create_session(nested_id, context: {"inherited_session_id" => root_id}.to_json)

    result = run_here(
      ["on-resume"],
      stdin: {"session_id" => nested_id}.to_json,
      extra_env: {"CLAUDE_CLI_SESSION_ID" => root_id},
    )
    result[:status].should eq(0)

    GalaxyLedger::Database.resolve_session_identifier(nested_id).should eq(nested)
    GalaxyLedger::Database.resolve_claude_pid(Process.pid.to_i64).should eq(nested)
    GalaxyLedger::Database.session_identifiers(root).should eq([root_id])
    GalaxyLedger::Database.session_pids(root).should eq([99995_i64])
    GalaxyLedger::Database.get_session_by_id(root).not_nil!
      .current_session_identifier.should eq(root_id)
  end

  it "resolves nothing when the note of the id's session can't be read" do
    root_id = "resume-unread-root-#{Random.rand(10000)}"
    root = GalaxyLedger::Database.create_session(root_id)
    nested_id = "resume-unread-nested-#{Random.rand(10000)}"
    GalaxyLedger::Database.create_session(nested_id, context: {"inherited_session_id" => 5}.to_json)

    result = run_here(
      ["on-resume"],
      stdin: {"session_id" => nested_id}.to_json,
      extra_env: {"CLAUDE_CLI_SESSION_ID" => root_id},
    )
    result[:status].should eq(0)
    JSON.parse(result[:output])["systemMessage"].as_s.should contain("Resumed")

    GalaxyLedger::Database.resolve_claude_pid(Process.pid.to_i64).should be_nil
    GalaxyLedger::Database.session_identifiers(root).should eq([root_id])
    GalaxyLedger::Database.get_session_by_id(root).not_nil!
      .current_session_identifier.should eq(root_id)
  end

  it "still resumes into the env var's session when the lookup of its id fails after a claude was filed apart" do
    root_id = "resume-idfail-root-#{Random.rand(10000)}"
    root = GalaxyLedger::Database.create_session(root_id, claude_pid: 99994_i64)
    GalaxyLedger::Database.upsert_session_file(root, "/original/idfail-root.cr", :read)
    GalaxyLedger::Database.create_session(
      "resume-idfail-nested-#{Random.rand(10000)}",
      context: {"inherited_session_id" => root_id}.to_json,
    )
    resumed_id = "resume-idfail-root-new-#{Random.rand(10000)}"
    GalaxyLedger::Database.register_session_identifier(root, resumed_id)
    unreadable_identifier(resumed_id)

    result = run_here(
      ["on-resume"],
      stdin: {"session_id" => resumed_id}.to_json,
      extra_env: {"CLAUDE_CLI_SESSION_ID" => root_id},
    )
    result[:status].should eq(0)

    JSON.parse(result[:output])["systemMessage"].as_s.should contain("1 session file")
    GalaxyLedger::Database.resolve_claude_pid(Process.pid.to_i64).should eq(root)
    GalaxyLedger::Database.get_session_by_id(root).not_nil!
      .current_session_identifier.should eq(resumed_id)
  end

  it "still resumes into the env var's session when the lookup of its id fails and nothing was filed apart" do
    env_id = "resume-idfail-alone-env-#{Random.rand(10000)}"
    ledger_id = GalaxyLedger::Database.create_session(env_id)
    GalaxyLedger::Database.upsert_session_file(ledger_id, "/original/idfail.cr", :read)
    new_hook_id = "resume-idfail-alone-new-#{Random.rand(10000)}"
    GalaxyLedger::Database.register_session_identifier(ledger_id, new_hook_id)
    unreadable_identifier(new_hook_id)

    result = run_here(
      ["on-resume"],
      stdin: {"session_id" => new_hook_id}.to_json,
      extra_env: {"CLAUDE_CLI_SESSION_ID" => env_id},
    )
    result[:status].should eq(0)

    JSON.parse(result[:output])["systemMessage"].as_s.should contain("1 session file")
    GalaxyLedger::Database.resolve_claude_pid(Process.pid.to_i64).should eq(ledger_id)
  end
end

describe "OnResume with stale PID collision" do
  it "resolves via env var, ignoring stale PID" do
    # Session A: correct session, with env var
    session_a_id = "resume-stale-a-#{Random.rand(10000)}"
    env_id = "resume-stale-env-#{Random.rand(10000)}"
    ledger_a = GalaxyLedger::Database.create_session(session_a_id)
    GalaxyLedger::Database.register_session_identifier(ledger_a, env_id)

    GalaxyLedger::Database.upsert_session_file(ledger_a, "/session-a/data.cr", :read)

    new_hook_id = "resume-stale-new-#{Random.rand(10000)}"
    hook_input = {"session_id" => new_hook_id}.to_json

    result = run_here(
      ["on-resume"],
      stdin: hook_input,
      extra_env: {"CLAUDE_CLI_SESSION_ID" => env_id},
    )
    result[:status].should eq(0)

    # Should resolve to session A via env var
    GalaxyLedger::Database.resolve_session_identifier(new_hook_id).should eq(ledger_a)
  end
end

describe "OnResume resolves via stdin session_id when no env var" do
  it "finds original session by hook session_id" do
    # Setup: create session with session_id registered
    original_id = "resume-stdin-orig-#{Random.rand(10000)}"
    original_ledger_id = GalaxyLedger::Database.create_session(original_id)

    GalaxyLedger::Database.upsert_session_file(original_ledger_id, "/original/stdin.cr", :read)

    # Resume: stdin = original session_id, no env var
    hook_input = {"session_id" => original_id}.to_json

    result = run_here(["on-resume"], stdin: hook_input)
    result[:status].should eq(0)

    output = JSON.parse(result[:output])
    msg = output["systemMessage"].as_s
    msg.should contain("Resumed")
    msg.should contain("1 session file")
  end
end

describe "OnResume returns output_empty when nothing resolves" do
  it "returns output_empty instead of creating a session" do
    new_hook_id = "resume-noresolve-#{Random.rand(10000)}"
    hook_input = {"session_id" => new_hook_id}.to_json

    result = run_here(["on-resume"], stdin: hook_input)
    result[:status].should eq(0)

    # Should NOT have created a new session
    ledger_id = GalaxyLedger::Database.resolve_session_identifier(new_hook_id)
    ledger_id.should be_nil

    # Output should still be valid JSON
    output = JSON.parse(result[:output])
    output["systemMessage"].as_s.should contain("Resumed")
  end
end

describe "OnResume orphan cleanup" do
  it "deletes orphan session created by OnStartup" do
    # Setup: create original session (session A)
    original_id = "resume-orphan-orig-#{Random.rand(10000)}"
    original_ledger_id = GalaxyLedger::Database.create_session(original_id)

    # Simulate OnStartup orphan: create session B with same PID as subprocess
    orphan_id = "resume-orphan-orphan-#{Random.rand(10000)}"
    # We need to use the PID that the subprocess will see as its ppid.
    # In tests, the subprocess's ppid is the Crystal spec runner PID.
    spec_runner_pid = Process.pid.to_i64
    orphan_ledger_id = GalaxyLedger::Database.create_session(orphan_id, claude_pid: spec_runner_pid)

    # Resume: stdin session_id resolves to session A
    hook_input = {"session_id" => original_id}.to_json

    # As a program: the orphan is found by the parent the hook reads.
    result = run_binary(["on-resume"], stdin: hook_input)
    result[:status].should eq(0)
    output = JSON.parse(result[:output])
    output["systemMessage"].as_s.should contain("Resumed")
    output["hookSpecificOutput"]["hookEventName"].should eq("SessionStart")
    output["hookSpecificOutput"]["additionalContext"].as_s
      .should contain("**Ledger PID**: `#{spec_runner_pid}`")

    # Orphan should be deleted
    GalaxyLedger::Database.get_session_by_id(orphan_ledger_id).should be_nil

    # Original should still exist
    GalaxyLedger::Database.get_session_by_id(original_ledger_id).should_not be_nil

    # PID should now map to original session
    GalaxyLedger::Database.resolve_claude_pid(spec_runner_pid).should eq(original_ledger_id)
  end

  it "re-registers all orphan identifier mappings against original" do
    original_id = "resume-orphan-ids-orig-#{Random.rand(10000)}"
    original_ledger_id = GalaxyLedger::Database.create_session(original_id)

    # Create orphan with two identifiers
    orphan_id = "resume-orphan-ids-orphan-#{Random.rand(10000)}"
    extra_orphan_id = "resume-orphan-ids-extra-#{Random.rand(10000)}"
    spec_runner_pid = Process.pid.to_i64
    orphan_ledger_id = GalaxyLedger::Database.create_session(orphan_id, claude_pid: spec_runner_pid)
    GalaxyLedger::Database.register_session_identifier(orphan_ledger_id, extra_orphan_id)

    # Resume: resolves to original via stdin
    hook_input = {"session_id" => original_id}.to_json

    result = run_here(["on-resume"], stdin: hook_input)
    result[:status].should eq(0)

    # Both orphan identifiers should now resolve to original session
    GalaxyLedger::Database.resolve_session_identifier(orphan_id).should eq(original_ledger_id)
    GalaxyLedger::Database.resolve_session_identifier(extra_orphan_id).should eq(original_ledger_id)
  end

  it "re-registers all orphan PID mappings against original" do
    original_id = "resume-orphan-pids-orig-#{Random.rand(10000)}"
    original_ledger_id = GalaxyLedger::Database.create_session(original_id)

    # Create orphan with PID
    orphan_id = "resume-orphan-pids-orphan-#{Random.rand(10000)}"
    spec_runner_pid = Process.pid.to_i64
    orphan_ledger_id = GalaxyLedger::Database.create_session(orphan_id, claude_pid: spec_runner_pid)

    # Resume: resolves to original via stdin
    hook_input = {"session_id" => original_id}.to_json

    result = run_here(["on-resume"], stdin: hook_input)
    result[:status].should eq(0)

    # PID should map to original
    GalaxyLedger::Database.resolve_claude_pid(spec_runner_pid).should eq(original_ledger_id)
  end

  it "preserves a session with accumulated files (guardrail)" do
    # An OnStartup-created orphan never has files — they come from
    # PostToolUse hooks running during real work. A session with files
    # whose PID happens to match ours is almost certainly a real
    # long-running session whose PID got recycled by the OS, not an
    # orphan. The guardrail must refuse to CASCADE-delete it.
    resolved_id = "resume-guardrail-files-resolved-#{Random.rand(10000)}"
    resolved_ledger_id = GalaxyLedger::Database.create_session(resolved_id)

    stale_id = "resume-guardrail-files-stale-#{Random.rand(10000)}"
    spec_runner_pid = Process.pid.to_i64
    stale_ledger_id = GalaxyLedger::Database.create_session(stale_id, claude_pid: spec_runner_pid)

    GalaxyLedger::Database.upsert_session_file(stale_ledger_id, "/real/file.cr", :read)

    hook_input = {"session_id" => resolved_id}.to_json

    result = run_here(["on-resume"], stdin: hook_input)
    result[:status].should eq(0)

    # The "stale" session must be untouched — row and files preserved.
    GalaxyLedger::Database.get_session_by_id(stale_ledger_id).should_not be_nil
    GalaxyLedger::Database.session_files(stale_ledger_id).size.should eq(1)

    # The recycled PID should now point at the resolved session
    # (register_claude_pid updates the row in place on line 52 of
    # on_resume.cr).
    GalaxyLedger::Database.resolve_claude_pid(spec_runner_pid).should eq(resolved_ledger_id)
  end

  it "preserves a session someone has spoken to (guardrail)" do
    resolved_id = "resume-guardrail-talk-resolved-#{Random.rand(10000)}"
    resolved = GalaxyLedger::Database.create_session(resolved_id)
    talked_to = GalaxyLedger::Database.create_session(
      "resume-guardrail-talk-#{Random.rand(10000)}", claude_pid: Process.pid.to_i64)
    GalaxyLedger::Database.merge_session_context(talked_to, "initial_message", "Please fix the header")

    run_here(["on-resume"], stdin: {"session_id" => resolved_id}.to_json)[:status].should eq(0)

    GalaxyLedger::Database.get_session_by_id(talked_to).should_not be_nil
    # The hook saw the pid, so it had the session to delete.
    GalaxyLedger::Database.resolve_claude_pid(Process.pid.to_i64).should eq(resolved)
  end

  it "preserves a session whose only message was too short to save (guardrail)" do
    resolved_id = "resume-guardrail-turn-resolved-#{Random.rand(10000)}"
    resolved = GalaxyLedger::Database.create_session(resolved_id)
    talked_to = GalaxyLedger::Database.create_session(
      "resume-guardrail-turn-#{Random.rand(10000)}", claude_pid: Process.pid.to_i64)
    script = <<-SH
    #!/bin/dash
    case "$*" in
      "list --ledger-session-id #{talked_to} --event-type turn:initiated "*) echo '{"events":[{"id":1}]}' ;;
    esac
    SH

    with_stand_in(SPEC_TIMELINE_NOOP, script) do
      run_here(["on-resume"], stdin: {"session_id" => resolved_id}.to_json)[:status].should eq(0)
      GalaxyLedger::Database.get_session_by_id(talked_to).should_not be_nil
      GalaxyLedger::Database.resolve_claude_pid(Process.pid.to_i64).should eq(resolved)
    end
  end

  it "preserves a session older than the fresh-orphan window (guardrail)" do
    resolved_id = "resume-guardrail-age-resolved-#{Random.rand(10000)}"
    resolved_ledger_id = GalaxyLedger::Database.create_session(resolved_id)

    stale_id = "resume-guardrail-age-stale-#{Random.rand(10000)}"
    spec_runner_pid = Process.pid.to_i64
    stale_ledger_id = GalaxyLedger::Database.create_session(stale_id, claude_pid: spec_runner_pid)

    # Backdate started_at by an hour — well outside the
    # FRESH_ORPHAN_MAX_AGE_SECONDS (300s) window.
    GalaxyLedger::Database.open do |db|
      db.exec(
        "UPDATE ledger_sessions SET started_at = datetime('now', '-1 hour') WHERE id = ?",
        stale_ledger_id,
      )
    end

    hook_input = {"session_id" => resolved_id}.to_json

    result = run_here(["on-resume"], stdin: hook_input)
    result[:status].should eq(0)

    GalaxyLedger::Database.get_session_by_id(stale_ledger_id).should_not be_nil
    GalaxyLedger::Database.resolve_claude_pid(spec_runner_pid).should eq(resolved_ledger_id)
  end

  it "preserves a session with multiple PID registrations (guardrail)" do
    # OnStartup registers exactly one PID per orphan. Finding >1 PID
    # attached means the candidate is a real session that has seen
    # multiple processes over its lifetime.
    resolved_id = "resume-guardrail-pids-resolved-#{Random.rand(10000)}"
    resolved_ledger_id = GalaxyLedger::Database.create_session(resolved_id)

    stale_id = "resume-guardrail-pids-stale-#{Random.rand(10000)}"
    spec_runner_pid = Process.pid.to_i64
    stale_ledger_id = GalaxyLedger::Database.create_session(stale_id, claude_pid: spec_runner_pid)

    # Add a second PID to the "stale" session — simulates a real
    # session that saw multiple claude processes over time.
    GalaxyLedger::Database.register_claude_pid(stale_ledger_id, spec_runner_pid + 1_i64)

    hook_input = {"session_id" => resolved_id}.to_json

    result = run_here(["on-resume"], stdin: hook_input)
    result[:status].should eq(0)

    GalaxyLedger::Database.get_session_by_id(stale_ledger_id).should_not be_nil
    # The non-recycled PID stays attached to the stale session.
    GalaxyLedger::Database
      .resolve_claude_pid(spec_runner_pid + 1_i64)
      .should eq(stale_ledger_id)
    # The recycled PID moves to the resolved session.
    GalaxyLedger::Database.resolve_claude_pid(spec_runner_pid).should eq(resolved_ledger_id)
  end

  it "preserves a session with tracked files (guardrail)" do
    resolved_id = "resume-guardrail-files-resolved-#{Random.rand(10000)}"
    resolved_ledger_id = GalaxyLedger::Database.create_session(resolved_id)

    stale_id = "resume-guardrail-files-stale-#{Random.rand(10000)}"
    spec_runner_pid = Process.pid.to_i64
    stale_ledger_id = GalaxyLedger::Database.create_session(stale_id, claude_pid: spec_runner_pid)

    GalaxyLedger::Database.upsert_session_file(stale_ledger_id, "/real/work.cr", :edited)

    hook_input = {"session_id" => resolved_id}.to_json

    result = run_here(["on-resume"], stdin: hook_input)
    result[:status].should eq(0)

    GalaxyLedger::Database.get_session_by_id(stale_ledger_id).should_not be_nil
    GalaxyLedger::Database.session_files(stale_ledger_id).size.should eq(1)
    GalaxyLedger::Database.resolve_claude_pid(spec_runner_pid).should eq(resolved_ledger_id)
  end

  it "no-ops when PID already points to resolved session" do
    # OnStartup resolved correctly via env var, so PID → resolved session
    original_id = "resume-orphan-noop-#{Random.rand(10000)}"
    env_id = "resume-orphan-noop-env-#{Random.rand(10000)}"
    spec_runner_pid = Process.pid.to_i64
    original_ledger_id = GalaxyLedger::Database.create_session(original_id, claude_pid: spec_runner_pid)
    GalaxyLedger::Database.register_session_identifier(original_ledger_id, env_id)

    hook_input = {"session_id" => original_id}.to_json

    # Count sessions before
    sessions_before = GalaxyLedger::Database.list_sessions.size

    result = run_here(
      ["on-resume"],
      stdin: hook_input,
      extra_env: {"CLAUDE_CLI_SESSION_ID" => env_id},
    )
    result[:status].should eq(0)

    # Session count should be unchanged
    GalaxyLedger::Database.list_sessions.size.should eq(sessions_before)
  end

  it "no-ops when PID has no mapping" do
    # First-ever session, no prior PID mapping
    original_id = "resume-orphan-nopid-#{Random.rand(10000)}"
    original_ledger_id = GalaxyLedger::Database.create_session(original_id)

    hook_input = {"session_id" => original_id}.to_json

    sessions_before = GalaxyLedger::Database.list_sessions.size

    result = run_here(["on-resume"], stdin: hook_input)
    result[:status].should eq(0)

    # Session count should be unchanged
    GalaxyLedger::Database.list_sessions.size.should eq(sessions_before)
  end
end

describe "OnResume timeline recording" do
  it "succeeds even when galaxy-timeline is unavailable" do
    test_session_id = "resume-timeline-#{Random.rand(10000)}"
    GalaxyLedger::Database.create_session(test_session_id)

    hook_input = {"session_id" => test_session_id}.to_json

    result = run_here(["on-resume"], stdin: hook_input)
    result[:status].should eq(0)

    output = JSON.parse(result[:output])
    output["systemMessage"].as_s.should contain("Resumed")
    ctx = output["hookSpecificOutput"]["additionalContext"].as_s
    ctx.should contain("## Galaxy Ledger")
  end

  it "does not affect session data output" do
    test_session_id = "resume-timeline-data-#{Random.rand(10000)}"
    ledger_id = GalaxyLedger::Database.create_session(test_session_id)

    GalaxyLedger::Database.upsert_session_file(ledger_id, "/timeline/test.cr", :read)

    hook_input = {"session_id" => test_session_id}.to_json

    result = run_here(["on-resume"], stdin: hook_input)
    result[:status].should eq(0)

    output = JSON.parse(result[:output])
    msg = output["systemMessage"].as_s
    msg.should contain("1 session file")
  end
end

describe "OnResume edge cases" do
  it "handles empty stdin gracefully" do
    result = run_here(["on-resume"], stdin: "")
    result[:status].should eq(0)
    # With empty stdin, no session_id is parsed — nothing resolves → output_empty
    output = JSON.parse(result[:output])
    output["hookSpecificOutput"].should_not be_nil
  end

  it "handles malformed JSON stdin gracefully" do
    result = run_here(["on-resume"], stdin: "not valid json")
    result[:status].should eq(0)
    output = JSON.parse(result[:output])
    output["hookSpecificOutput"].should_not be_nil
  end
end
