require "../spec_helper"

describe "OnStartup GALAXY_SKIP_HOOKS" do
  it "returns early when GALAXY_SKIP_HOOKS=1 is set" do
    test_session_id = "skip-hooks-test-#{Random.rand(10000)}"

    hook_input = {
      "session_id" => test_session_id,
    }.to_json

    result = run_here(["on-startup"], stdin: hook_input, extra_env: {"GALAXY_SKIP_HOOKS" => "1"})
    result[:status].should eq(0)

    # Should return empty output (no hookSpecificOutput)
    result[:output].strip.should eq("")
  end
end

describe GalaxyLedger::Hooks::OnStartup do
  describe "#run" do
    it "outputs JSON with hookSpecificOutput" do
      handler = GalaxyLedger::Hooks::OnStartup.new

      # Basic instantiation test - handler creates successfully
      handler.should be_a(GalaxyLedger::Hooks::OnStartup)
    end
  end
end

describe "OnStartup JSON output" do
  it "outputs clean JSON with systemMessage and hookSpecificOutput" do
    test_session_id = "startup-json-#{Random.rand(10000)}"
    hook_input = {"session_id" => test_session_id}.to_json

    result = run_here(["on-startup"], stdin: hook_input)
    result[:status].should eq(0)

    output = JSON.parse(result[:output])
    output["systemMessage"].should be_a(JSON::Any)
    output["hookSpecificOutput"]["hookEventName"].should eq("SessionStart")
    output["hookSpecificOutput"]["additionalContext"].should be_a(JSON::Any)
  end
end

describe "OnStartup systemMessage" do
  it "shows 'New session' for fresh starts" do
    test_session_id = "startup-sm-#{Random.rand(10000)}"
    hook_input = {"session_id" => test_session_id}.to_json

    result = run_here(["on-startup"], stdin: hook_input)
    output = JSON.parse(result[:output])
    msg = output["systemMessage"].as_s
    msg.should contain("Ledger active")
    msg.should contain("New session")
  end
end

describe "OnStartup additionalContext" do
  it "includes Galaxy Ledger heading" do
    test_session_id = "startup-ctx-#{Random.rand(10000)}"
    hook_input = {"session_id" => test_session_id}.to_json

    result = run_here(["on-startup"], stdin: hook_input)
    output = JSON.parse(result[:output])
    ctx = output["hookSpecificOutput"]["additionalContext"].as_s
    ctx.should contain("## Galaxy Ledger")
  end

  it "says in one line what the ledger saves" do
    test_session_id = "startup-ctx-desc-#{Random.rand(10000)}"
    hook_input = {"session_id" => test_session_id}.to_json

    result = run_here(["on-startup"], stdin: hook_input)
    output = JSON.parse(result[:output])
    ctx = output["hookSpecificOutput"]["additionalContext"].as_s
    ctx.should contain("The Galaxy Ledger saves this session's messages and file activity")
  end

  it "includes Ledger PID" do
    test_session_id = "startup-ctx-pid-#{Random.rand(10000)}"
    hook_input = {"session_id" => test_session_id}.to_json

    result = run_here(["on-startup"], stdin: hook_input)
    output = JSON.parse(result[:output])
    ctx = output["hookSpecificOutput"]["additionalContext"].as_s
    ctx.should contain("**Ledger PID**:")
  end

  it "uses --pid in command examples" do
    test_session_id = "startup-ctx-pidcmd-#{Random.rand(10000)}"
    hook_input = {"session_id" => test_session_id}.to_json

    result = run_here(["on-startup"], stdin: hook_input)
    output = JSON.parse(result[:output])
    ctx = output["hookSpecificOutput"]["additionalContext"].as_s
    ctx.should contain("--pid")
    ctx.should_not contain("--session")
  end

  it "leaves out the list of what the ledger captures" do
    test_session_id = "startup-ctx-what-#{Random.rand(10000)}"
    hook_input = {"session_id" => test_session_id}.to_json

    result = run_here(["on-startup"], stdin: hook_input)
    output = JSON.parse(result[:output])
    ctx = output["hookSpecificOutput"]["additionalContext"].as_s
    ctx.should_not contain("persistent context ledger")
    ctx.should_not contain("Implementation plans")
    ctx.should_not contain("captured automatically by hooks")
    ctx.should_not contain("action needed for any of these")
  end

  it "promises no decisions or learnings" do
    hook_input = {"session_id" => "startup-ctx-notes-#{Random.rand(10000)}"}.to_json
    output = run_here(["on-startup"], stdin: hook_input)[:output].downcase

    output.should_not contain("decision")
    output.should_not contain("learning")
  end

  it "points at list-files and the recall skill, and no general lookups" do
    test_session_id = "startup-ctx-lookup-#{Random.rand(10000)}"
    hook_input = {"session_id" => test_session_id}.to_json

    result = run_here(["on-startup"], stdin: hook_input)
    output = JSON.parse(result[:output])
    ctx = output["hookSpecificOutput"]["additionalContext"].as_s
    ctx.should contain("galaxy-ledger list-files --pid")
    ctx.should contain("galaxy:recall")
    ctx.should_not contain("git diff")
    ctx.should_not contain("Normal exploration")
  end

  it "includes working directory from Dir.current" do
    test_session_id = "startup-ctx-cwd-#{Random.rand(10000)}"
    hook_input = {"session_id" => test_session_id}.to_json

    result = run_here(["on-startup"], stdin: hook_input)
    output = JSON.parse(result[:output])
    ctx = output["hookSpecificOutput"]["additionalContext"].as_s
    ctx.should contain("**Working directory**:")
  end

  it "includes git branch when in a git repo" do
    test_session_id = "startup-ctx-branch-#{Random.rand(10000)}"
    hook_input = {"session_id" => test_session_id}.to_json

    result = run_here(["on-startup"], stdin: hook_input, extra_env: {"PATH" => ENV["PATH"]})
    output = JSON.parse(result[:output])
    ctx = output["hookSpecificOutput"]["additionalContext"].as_s
    # The spec runs inside a git repo, so git branch should be present
    ctx.should contain("**Git branch**:")
  end

  it "stores git_branch on session record" do
    test_session_id = "startup-ctx-stored-branch-#{Random.rand(10000)}"
    hook_input = {"session_id" => test_session_id}.to_json

    result = run_here(["on-startup"], stdin: hook_input, extra_env: {"PATH" => ENV["PATH"]})
    result[:status].should eq(0)

    session = GalaxyLedger::Database.get_session(test_session_id)
    session.should_not be_nil
    # git_branch should be stored on the session record
    session.not_nil!.git_branch.should_not be_nil
  end

  it "includes artifact awareness with Bash capture directive" do
    test_session_id = "startup-ctx-artifact-#{Random.rand(10000)}"
    hook_input = {"session_id" => test_session_id}.to_json

    result = run_here(["on-startup"], stdin: hook_input)
    output = JSON.parse(result[:output])
    ctx = output["hookSpecificOutput"]["additionalContext"].as_s
    ctx.should contain("### Artifact Awareness")
    ctx.should contain("galaxy-artifacts save --pid")
    ctx.should contain("--source-path")
    ctx.should contain("it silently:")
    ctx.should contain("Do not mention artifact capture")
  end

  it "leaves out artifact awareness when GALAXY_DRIVEN=1, keeping the rest" do
    hook_input = {"session_id" => "startup-ctx-driven-#{Random.rand(10000)}"}.to_json

    result = run_here(["on-startup"], stdin: hook_input, extra_env: {"GALAXY_DRIVEN" => "1"})
    result[:status].should eq(0)

    ctx = JSON.parse(result[:output])["hookSpecificOutput"]["additionalContext"].as_s
    ctx.should_not contain("Artifact Awareness")
    ctx.should_not contain("galaxy-artifacts")
    ctx.should contain("**Ledger PID**:")
    ctx.should contain("galaxy-ledger list-files")
    ctx.should contain("galaxy:recall")
  end

  it "keeps artifact awareness when GALAXY_DRIVEN is not 1" do
    ["0", ""].each do |value|
      hook_input = {"session_id" => "startup-ctx-undriven-#{Random.rand(10000)}"}.to_json

      result = run_here(["on-startup"], stdin: hook_input, extra_env: {"GALAXY_DRIVEN" => value})

      ctx = JSON.parse(result[:output])["hookSpecificOutput"]["additionalContext"].as_s
      ctx.should contain("### Artifact Awareness")
    end
  end

  it "does not include cross-session stats" do
    test_session_id = "startup-ctx-no-stats-#{Random.rand(10000)}"
    hook_input = {"session_id" => test_session_id}.to_json

    result = run_here(["on-startup"], stdin: hook_input)
    output = JSON.parse(result[:output])
    ctx = output["hookSpecificOutput"]["additionalContext"].as_s
    ctx.should_not contain("Sessions tracked")
    ctx.should_not contain("Total entries")
    ctx.should_not contain("Ledger Stats")
  end

  it "stores PID on session record" do
    test_session_id = "startup-pid-store-#{Random.rand(10000)}"
    hook_input = {"session_id" => test_session_id}.to_json

    result = run_here(["on-startup"], stdin: hook_input)
    result[:status].should eq(0)

    session = GalaxyLedger::Database.get_session(test_session_id)
    session.should_not be_nil
    session.not_nil!.current_claude_pid.should eq(Process.pid.to_i64)
  end
end

describe "OnStartup stale PID handling (no env var)" do
  it "creates a new session even when a stale PID mapping exists" do
    # Setup: create an old session with a known PID
    old_session_id = "stale-pid-old-#{Random.rand(10000)}"
    old_ledger_id = GalaxyLedger::Database.create_session(
      old_session_id,
      claude_pid: 99998_i64, # some PID
    )

    # Run on-startup with a new session_id (no env var)
    new_session_id = "stale-pid-new-#{Random.rand(10000)}"
    hook_input = {"session_id" => new_session_id}.to_json

    result = run_here(["on-startup"], stdin: hook_input)
    result[:status].should eq(0)

    # A NEW session should have been created for the new session_id
    new_ledger_id = GalaxyLedger::Database.resolve_session_identifier(new_session_id)
    new_ledger_id.should_not be_nil
    new_ledger_id.should_not eq(old_ledger_id)
  end
end

describe "OnStartup with env var matching existing session (relaunch under the same id)" do
  it "resolves to existing session instead of creating a new one" do
    # Galaxy relaunches claude with --session-id and the env var both set to
    # an id the session already holds.
    old_session_id = "startup-env-old-#{Random.rand(10000)}"
    env_id = "startup-env-durable-#{Random.rand(10000)}"
    old_ledger_id = GalaxyLedger::Database.create_session(old_session_id)
    GalaxyLedger::Database.register_session_identifier(old_ledger_id, env_id)

    hook_input = {"session_id" => env_id}.to_json

    result = run_here(
      ["on-startup"],
      stdin: hook_input,
      extra_env: {"CLAUDE_CLI_SESSION_ID" => env_id},
    )
    result[:status].should eq(0)

    # Only 1 session should exist (the original)
    sessions = GalaxyLedger::Database.list_sessions
    sessions.size.should eq(1)
    sessions[0].id.should eq(old_ledger_id)
    GalaxyLedger::Database.resolve_session_identifier(env_id).should eq(old_ledger_id)
  end

  it "registers the new PID against existing session" do
    old_session_id = "startup-env-reg-old-#{Random.rand(10000)}"
    env_id = "startup-env-reg-durable-#{Random.rand(10000)}"
    old_ledger_id = GalaxyLedger::Database.create_session(old_session_id, claude_pid: 99997_i64)
    GalaxyLedger::Database.register_session_identifier(old_ledger_id, env_id)

    hook_input = {"session_id" => env_id}.to_json

    # As a program: the pid it files is the parent it reads.
    result = run_binary(
      ["on-startup"],
      stdin: hook_input,
      extra_env: {"CLAUDE_CLI_SESSION_ID" => env_id},
    )
    result[:status].should eq(0)

    GalaxyLedger::Database.resolve_claude_pid(Process.pid.to_i64).should eq(old_ledger_id)
    GalaxyLedger::Database.session_pids(old_ledger_id).size.should eq(2)
  end

  it "outputs awareness context with correct PID" do
    old_session_id = "startup-env-ctx-old-#{Random.rand(10000)}"
    env_id = "startup-env-ctx-durable-#{Random.rand(10000)}"
    old_ledger_id = GalaxyLedger::Database.create_session(old_session_id)
    GalaxyLedger::Database.register_session_identifier(old_ledger_id, env_id)

    hook_input = {"session_id" => env_id}.to_json

    result = run_here(
      ["on-startup"],
      stdin: hook_input,
      extra_env: {"CLAUDE_CLI_SESSION_ID" => env_id},
    )
    result[:status].should eq(0)

    output = JSON.parse(result[:output])
    ctx = output["hookSpecificOutput"]["additionalContext"].as_s
    ctx.should contain("**Ledger PID**:")
    ctx.should contain("## Galaxy Ledger")
  end

  it "files a claude that inherited the env var as a session of its own" do
    root_id = "startup-inherit-root-#{Random.rand(10000)}"
    root_ledger_id = GalaxyLedger::Database.create_session(root_id, claude_pid: 99996_i64)

    nested_id = "startup-inherit-nested-#{Random.rand(10000)}"
    # As a program: the pid it files is the parent it reads.
    result = run_binary(
      ["on-startup"],
      stdin: {"session_id" => nested_id}.to_json,
      extra_env: {"CLAUDE_CLI_SESSION_ID" => root_id},
    )
    result[:status].should eq(0)
    JSON.parse(result[:output])["hookSpecificOutput"]["hookEventName"].should eq("SessionStart")

    nested_ledger_id = GalaxyLedger::Database.resolve_session_identifier(nested_id)
    nested_ledger_id.should_not be_nil
    nested_ledger_id.should_not eq(root_ledger_id)
    GalaxyLedger::Database.resolve_claude_pid(Process.pid.to_i64).should eq(nested_ledger_id)

    # The root keeps its id, its pid and its current identifier.
    GalaxyLedger::Database.resolve_session_identifier(root_id).should eq(root_ledger_id)
    GalaxyLedger::Database.session_identifiers(root_ledger_id).should eq([root_id])
    GalaxyLedger::Database.session_pids(root_ledger_id).should eq([99996_i64])
    GalaxyLedger::Database.get_session_by_id(root_ledger_id).not_nil!
      .current_session_identifier.should eq(root_id)

    context = JSON.parse(GalaxyLedger::Database.get_session_by_id(nested_ledger_id.not_nil!).not_nil!.context)
    context["inherited_session_id"].as_s.should eq(root_id)
  end
end

describe "OnStartup with env var not matching any session (fresh start)" do
  it "creates a new session and registers env var" do
    env_id = "startup-fresh-env-#{Random.rand(10000)}"
    new_session_id = "startup-fresh-#{Random.rand(10000)}"
    hook_input = {"session_id" => new_session_id}.to_json

    result = run_here(
      ["on-startup"],
      stdin: hook_input,
      extra_env: {"CLAUDE_CLI_SESSION_ID" => env_id},
    )
    result[:status].should eq(0)

    # New session should be created
    ledger_id = GalaxyLedger::Database.resolve_session_identifier(new_session_id)
    ledger_id.should_not be_nil

    # Env var should also resolve to the new session
    GalaxyLedger::Database.resolve_session_identifier(env_id).should eq(ledger_id)
  end
end

describe "OnStartup without env var (no persona)" do
  it "creates a new session" do
    new_session_id = "startup-noenv-#{Random.rand(10000)}"
    hook_input = {"session_id" => new_session_id}.to_json

    result = run_here(["on-startup"], stdin: hook_input)
    result[:status].should eq(0)

    ledger_id = GalaxyLedger::Database.resolve_session_identifier(new_session_id)
    ledger_id.should_not be_nil

    sessions = GalaxyLedger::Database.list_sessions
    sessions.size.should eq(1)
  end
end

describe "OnStartup timeline recording" do
  it "succeeds even when galaxy-timeline is unavailable" do
    # The fire-and-forget Process.new to galaxy-timeline may fail
    # (binary not in PATH) — the hook must still complete normally.
    test_session_id = "startup-timeline-#{Random.rand(10000)}"
    hook_input = {"session_id" => test_session_id}.to_json

    result = run_here(["on-startup"], stdin: hook_input)
    result[:status].should eq(0)

    output = JSON.parse(result[:output])
    output["systemMessage"].as_s.should contain("Ledger active")
    ctx = output["hookSpecificOutput"]["additionalContext"].as_s
    ctx.should contain("## Galaxy Ledger")
  end

  it "does not affect session creation" do
    test_session_id = "startup-timeline-create-#{Random.rand(10000)}"
    hook_input = {"session_id" => test_session_id}.to_json

    result = run_here(["on-startup"], stdin: hook_input)
    result[:status].should eq(0)

    session = GalaxyLedger::Database.get_session(test_session_id)
    session.should_not be_nil
  end
end
