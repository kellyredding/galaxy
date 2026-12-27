require "../spec_helper"

private def with_driven(value : String?, &)
  original = ENV["GALAXY_DRIVEN"]?
  if value
    ENV["GALAXY_DRIVEN"] = value
  else
    ENV.delete("GALAXY_DRIVEN")
  end
  yield
ensure
  if original
    ENV["GALAXY_DRIVEN"] = original
  else
    ENV.delete("GALAXY_DRIVEN")
  end
end

describe GalaxyLedger::Hooks::Helpers do
  describe ".driven?" do
    it "is true when GALAXY_DRIVEN is 1" do
      with_driven("1") { GalaxyLedger::Hooks::Helpers.driven?.should be_true }
    end

    it "is false when GALAXY_DRIVEN is unset" do
      with_driven(nil) { GalaxyLedger::Hooks::Helpers.driven?.should be_false }
    end

    it "is false for any other value" do
      ["0", "", "true", "yes"].each do |value|
        with_driven(value) { GalaxyLedger::Hooks::Helpers.driven?.should be_false }
      end
    end
  end

  describe ".shorten_home_path" do
    it "replaces home directory prefix with ~" do
      home = Path.home.to_s
      path = "#{home}/projects/myapp/src/file.cr"
      GalaxyLedger::Hooks::Helpers.shorten_home_path(path).should eq("~/projects/myapp/src/file.cr")
    end

    it "returns path unchanged when not under home" do
      path = "/tmp/other/file.cr"
      GalaxyLedger::Hooks::Helpers.shorten_home_path(path).should eq("/tmp/other/file.cr")
    end

    it "handles home directory exactly" do
      home = Path.home.to_s
      GalaxyLedger::Hooks::Helpers.shorten_home_path(home).should eq("~")
    end
  end

  describe ".truncate" do
    it "returns text unchanged when within limit" do
      GalaxyLedger::Hooks::Helpers.truncate("hello", 10).should eq("hello")
    end

    it "truncates text exceeding limit" do
      result = GalaxyLedger::Hooks::Helpers.truncate("hello world", 8)
      result.should eq("hello...")
      result.size.should eq(8)
    end

    it "uses custom suffix" do
      result = GalaxyLedger::Hooks::Helpers.truncate("hello world", 9, suffix: "..")
      result.should eq("hello w..")
    end

    it "handles text exactly at limit" do
      GalaxyLedger::Hooks::Helpers.truncate("hello", 5).should eq("hello")
    end

    it "handles very short limit" do
      result = GalaxyLedger::Hooks::Helpers.truncate("hello world", 3)
      result.should eq("...")
    end
  end

  describe ".build_system_message" do
    it "returns empty state with prefix when no data" do
      msg = GalaxyLedger::Hooks::Helpers.build_system_message(
        prefix: "Handoff",
        empty_message: "No previous context to hand off."
      )
      msg.should eq("Handoff │ No previous context to hand off.")
    end

    it "returns empty state for startup" do
      msg = GalaxyLedger::Hooks::Helpers.build_system_message(
        prefix: "Ledger active",
        empty_message: "New session"
      )
      msg.should eq("Ledger active │ New session")
    end

    it "counts guidelines and plans from files" do
      files = [
        make_session_file("/path/agent-guidelines/ruby.md", file_type: "guideline"),
        make_session_file("/path/agent-guidelines/rspec.md", file_type: "guideline"),
        make_session_file("/path/agent-guidelines/git.md", file_type: "guideline"),
        make_session_file("/path/plans/feature.md", file_type: "implementation_plan"),
        make_session_file("/path/src/app.cr", file_type: "source"),
      ]

      msg = GalaxyLedger::Hooks::Helpers.build_system_message(
        prefix: "Handoff",
        empty_message: "No previous context to hand off.",
        files: files
      )
      msg.should eq("Handoff │ 3 guidelines, 1 plan │ 5 session files")
    end

    it "counts a guide only agents opened as a session file, not as a guideline" do
      files = [
        make_session_file("/path/agent-guidelines/ruby.md", file_type: "guideline"),
        make_session_file(
          "/path/agent-guidelines/rspec.md", file_type: "guideline", by_session: false),
      ]

      msg = GalaxyLedger::Hooks::Helpers.build_system_message(
        prefix: "Handoff",
        empty_message: "No previous context to hand off.",
        files: files
      )
      msg.should eq("Handoff │ 1 guideline │ 2 session files")
    end

    it "counts artifacts" do
      msg = GalaxyLedger::Hooks::Helpers.build_system_message(
        prefix: "Handoff",
        empty_message: "No data.",
        artifact_count: 2
      )
      msg.should eq("Handoff │ 2 artifacts")
    end

    it "includes file count" do
      files = [make_session_file("/path/a.rb"), make_session_file("/path/b.rb")]

      msg = GalaxyLedger::Hooks::Helpers.build_system_message(
        prefix: "Handoff",
        empty_message: "No data.",
        files: files
      )
      msg.should contain("2 session files")
    end

    it "uses singular forms correctly" do
      files = [
        make_session_file("/path/agent-guidelines/ruby.md", file_type: "guideline"),
      ]

      msg = GalaxyLedger::Hooks::Helpers.build_system_message(
        prefix: "Handoff",
        empty_message: "No data.",
        files: files
      )
      msg.should contain("1 guideline")
      msg.should_not contain("1 guidelines")
      msg.should contain("1 session file")
      msg.should_not contain("1 session files")
    end

    it "shows zero guidelines when no guideline files exist" do
      files = [make_session_file("/path/src/app.cr", file_type: "source")]

      msg = GalaxyLedger::Hooks::Helpers.build_system_message(
        prefix: "Handoff",
        empty_message: "No data.",
        files: files
      )
      msg.should_not contain("guideline")
      msg.should_not contain("plan")
      msg.should eq("Handoff │ 1 session file")
    end
  end

  describe ".best_cwd" do
    it "returns nil for nil session_record" do
      GalaxyLedger::Hooks::Helpers.best_cwd(nil).should be_nil
    end

    it "prefers last_stop_cwd over previous_cwd and cwd" do
      ctx = {
        "last_stop_cwd" => "/work/user/deep/subdir",
        "previous_cwd"  => "/work/user/projects",
      }.to_json
      record = make_session_record(
        context_json: ctx,
        cwd: "/work/user",
      )

      result = GalaxyLedger::Hooks::Helpers.best_cwd(record)
      result.should eq("/work/user/deep/subdir")
    end

    it "falls back to previous_cwd when last_stop_cwd missing" do
      ctx = {"previous_cwd" => "/work/user/projects"}.to_json
      record = make_session_record(
        context_json: ctx,
        cwd: "/work/user",
      )

      result = GalaxyLedger::Hooks::Helpers.best_cwd(record)
      result.should eq("/work/user/projects")
    end

    it "falls back to cwd column when context has neither key" do
      record = make_session_record(
        context_json: "{}",
        cwd: "/work/user/fallback",
      )

      result = GalaxyLedger::Hooks::Helpers.best_cwd(record)
      result.should eq("/work/user/fallback")
    end

    it "skips empty last_stop_cwd and uses previous_cwd" do
      ctx = {
        "last_stop_cwd" => "",
        "previous_cwd"  => "/work/user/projects",
      }.to_json
      record = make_session_record(
        context_json: ctx,
        cwd: "/work/user",
      )

      result = GalaxyLedger::Hooks::Helpers.best_cwd(record)
      result.should eq("/work/user/projects")
    end

    it "skips empty previous_cwd and uses cwd column" do
      ctx = {
        "last_stop_cwd" => "",
        "previous_cwd"  => "",
      }.to_json
      record = make_session_record(
        context_json: ctx,
        cwd: "/work/user/fallback",
      )

      result = GalaxyLedger::Hooks::Helpers.best_cwd(record)
      result.should eq("/work/user/fallback")
    end

    it "handles invalid context JSON gracefully" do
      record = make_session_record(
        context_json: "not valid json",
        cwd: "/work/user/rescue",
      )

      result = GalaxyLedger::Hooks::Helpers.best_cwd(record)
      result.should eq("/work/user/rescue")
    end

    it "returns nil when all sources are nil/empty" do
      record = make_session_record(
        context_json: "{}",
        cwd: nil,
      )

      result = GalaxyLedger::Hooks::Helpers.best_cwd(record)
      result.should be_nil
    end
  end

  describe ".output_json" do
    it "produces valid JSON with expected structure" do
      json_str = GalaxyLedger::Hooks::Helpers.output_json("status line", "context here")
      parsed = JSON.parse(json_str)
      parsed["systemMessage"].as_s.should eq("status line")
      parsed["hookSpecificOutput"]["hookEventName"].as_s.should eq("SessionStart")
      parsed["hookSpecificOutput"]["additionalContext"].as_s.should eq("context here")
    end
  end
end

# Helper to build a SessionRecord with specific context and cwd
def make_session_record(
  context_json : String = "{}",
  cwd : String? = nil,
) : GalaxyLedger::Database::SessionRecord
  GalaxyLedger::Database::SessionRecord.new(
    id: 1_i64,
    suggested_name: nil,
    suggested_name_data: "{}",
    current_session_identifier: nil,
    current_claude_pid: nil,
    started_at: nil,
    updated_at: nil,
    cwd: cwd,
    project_dir: nil,
    git_branch: nil,
    model_id: nil,
    model_display_name: nil,
    claude_version: nil,
    context_percentage: 0.0,
    tokens_used: 0_i64,
    tokens_max: 0_i64,
    cost_usd: 0.0,
    lines_added: 0_i64,
    lines_removed: 0_i64,
    context: context_json,
  )
end

# Helper to create a SessionFile for testing
def make_session_file(
  path : String,
  file_type : String = "other",
  by_session : Bool = true,
) : GalaxyLedger::Database::SessionFile
  GalaxyLedger::Database::SessionFile.new(
    id: Random.rand(10000).to_i64,
    ledger_session_id: 1_i64,
    file_path: path,
    search_pattern: "",
    is_read: true,
    is_edited: false,
    is_written: false,
    is_searched: false,
    first_seen_at: "2026-01-01T00:00:00Z",
    last_seen_at: "2026-01-01T00:00:00Z",
    access_count: 1_i64,
    metadata: nil,
    file_type: file_type,
    by_session: by_session,
  )
end
