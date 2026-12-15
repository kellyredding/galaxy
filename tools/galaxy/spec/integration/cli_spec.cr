require "../spec_helper"

# Integration tests that run the actual CLI binary
# These test the full CLI behavior end-to-end

# Helper module for CLI integration tests
module CLITestHelper
  # Path to the dev binary (built by `make dev`)
  BINARY_PATH = File.expand_path(File.join(__DIR__, "../../build/galaxy"))

  # Run CLI with minimal env — no claude-persona findable.
  # HOME points to a temp dir (so ~/.local/bin/claude-persona won't exist),
  # PATH is empty (so `which` fallback also fails).
  # Used for: graceful degradation tests, vanilla-only behavior.
  def self.run_cli(
    args : Array(String) = [] of String,
    env_overrides : Hash(String, String) = {} of String => String,
  ) : {Int32, String, String}
    env = {"HOME" => SPEC_EMPTY_HOME.to_s, "PATH" => ""}
    env_overrides.each { |k, v| env[k] = v }
    run_binary(args, env)
  end

  # Run CLI with full env — claude-persona findable on PATH.
  # Used for: delegation tests, persona-aware behavior.
  def self.run_cli_with_env(
    args : Array(String) = [] of String,
    env_overrides : Hash(String, String) = {} of String => String,
  ) : {Int32, String, String}
    env = ENV.to_h
    env.delete("GALAXY_SKIP_CLI")
    env_overrides.each { |k, v| env[k] = v }
    run_binary(args, env)
  end

  private def self.run_binary(
    args : Array(String),
    env : Hash(String, String),
  ) : {Int32, String, String}
    stdout = IO::Memory.new
    stderr = IO::Memory.new

    status = Process.run(
      BINARY_PATH,
      args: args,
      output: stdout,
      error: stderr,
      env: env,
      clear_env: true
    )

    {status.exit_code, stdout.to_s, stderr.to_s}
  end

  def self.binary_exists? : Bool
    File.exists?(BINARY_PATH)
  end

  # A stand-in `open`, first on PATH, that records its arguments instead of
  # opening Galaxy. Yields the PATH to run with and the log it writes.
  def self.with_fake_open(&)
    dir = File.tempname("galaxy-fake-open")
    Dir.mkdir_p(dir)
    log = File.join(dir, "open-calls.log")
    fake = File.join(dir, "open")
    File.write(fake, "#!/bin/sh\necho \"$*\" >> \"#{log}\"\n")
    File.chmod(fake, 0o755)
    yield "#{dir}:#{ENV["PATH"]}", log
  ensure
    FileUtils.rm_rf(dir) if dir
  end

  def self.claude_persona_available? : Bool
    Process.run("which", args: ["claude-persona"],
      output: Process::Redirect::Close,
      error: Process::Redirect::Close).success?
  end
end

describe "galaxy CLI" do
  describe "help" do
    it "shows help with --help flag" do
      pending!("Binary not built. Run `make dev` first.") unless CLITestHelper.binary_exists?

      exit_code, stdout, stderr = CLITestHelper.run_cli_with_env(["--help"])

      exit_code.should eq(0)
      stderr.should be_empty
      stdout.should contain("Galaxy v")
      stdout.should contain("Claude Code session manager")
      stdout.should contain("Usage:")
    end

    it "shows help with -h flag" do
      pending!("Binary not built. Run `make dev` first.") unless CLITestHelper.binary_exists?

      exit_code, stdout, stderr = CLITestHelper.run_cli_with_env(["-h"])

      exit_code.should eq(0)
      stderr.should be_empty
      stdout.should contain("Galaxy v")
    end

    it "shows help with help command" do
      pending!("Binary not built. Run `make dev` first.") unless CLITestHelper.binary_exists?

      exit_code, stdout, stderr = CLITestHelper.run_cli_with_env(["help"])

      exit_code.should eq(0)
      stderr.should be_empty
      stdout.should contain("Galaxy v")
    end
  end

  describe "dynamic help" do
    context "with claude-persona installed" do
      it "shows persona commands in help" do
        pending!("Binary not built. Run `make dev` first.") unless CLITestHelper.binary_exists?
        pending!("claude-persona not installed") unless CLITestHelper.claude_persona_available?

        exit_code, stdout, stderr = CLITestHelper.run_cli_with_env(["--help"])

        exit_code.should eq(0)
        stdout.should contain("galaxy <persona>")
        stdout.should contain("galaxy generate")
        stdout.should contain("claude-persona help")
      end
    end

    context "without claude-persona installed" do
      it "shows vanilla-only help with persona install hint" do
        pending!("Binary not built. Run `make dev` first.") unless CLITestHelper.binary_exists?

        # run_cli uses minimal env — claude-persona not findable
        exit_code, stdout, stderr = CLITestHelper.run_cli(["--help"])

        exit_code.should eq(0)
        stdout.should contain("Galaxy v")
        stdout.should_not contain("galaxy <persona>")
        stdout.should contain("Persona features require claude-persona")
        stdout.should contain("github.com/kellyredding/claude-persona")
      end
    end
  end

  describe "version" do
    it "shows version with --version flag" do
      pending!("Binary not built. Run `make dev` first.") unless CLITestHelper.binary_exists?

      exit_code, stdout, stderr = CLITestHelper.run_cli_with_env(["--version"])

      exit_code.should eq(0)
      stderr.should be_empty
      stdout.strip.should match(/^galaxy \d+\.\d+\.\d+$/)
    end

    it "shows version with -v flag" do
      pending!("Binary not built. Run `make dev` first.") unless CLITestHelper.binary_exists?

      exit_code, stdout, stderr = CLITestHelper.run_cli_with_env(["-v"])

      exit_code.should eq(0)
      stderr.should be_empty
      stdout.strip.should match(/^galaxy \d+\.\d+\.\d+$/)
    end

    it "shows version with version command" do
      pending!("Binary not built. Run `make dev` first.") unless CLITestHelper.binary_exists?

      exit_code, stdout, stderr = CLITestHelper.run_cli_with_env(["version"])

      exit_code.should eq(0)
      stderr.should be_empty
      stdout.strip.should match(/^galaxy \d+\.\d+\.\d+$/)
    end

    it "version matches Galaxy::VERSION constant" do
      pending!("Binary not built. Run `make dev` first.") unless CLITestHelper.binary_exists?

      exit_code, stdout, _ = CLITestHelper.run_cli_with_env(["version"])

      exit_code.should eq(0)
      stdout.strip.should eq("galaxy #{Galaxy::VERSION}")
    end
  end

  describe "unknown flag" do
    it "shows error for unknown flag" do
      pending!("Binary not built. Run `make dev` first.") unless CLITestHelper.binary_exists?

      exit_code, stdout, stderr = CLITestHelper.run_cli_with_env(["--unknown"])

      exit_code.should eq(1)
      stdout.should be_empty
      stderr.should contain("Error: Unknown flag '--unknown'")
      stderr.should contain("Run 'galaxy --help' for usage")
    end
  end

  # A stand-in helper in a sandboxed GALAXY_DIR, never the installed one: it
  # prints the words it was given and answers a usage error as the real one does.
  describe "update" do
    it "hands update help to the helper" do
      pending!("Binary not built. Run `make dev` first.") unless CLITestHelper.binary_exists?

      with_installed_helper(%(echo "helper $*")) do |env|
        exit_code, stdout, stderr = CLITestHelper.run_cli(["update", "help"], env)

        exit_code.should eq(0)
        stderr.should be_empty
        stdout.should eq("helper help\n")
      end
    end

    it "hands --local and --version, which the main option parser would reject, to the helper" do
      pending!("Binary not built. Run `make dev` first.") unless CLITestHelper.binary_exists?

      with_installed_helper(%(echo "helper $*"\nexit 2)) do |env|
        exit_code, stdout, _ = CLITestHelper.run_cli(["update", "--local", "--version", "0.1.0"], env)

        exit_code.should eq(2)
        stdout.should eq("helper --local --version 0.1.0\n")
      end
    end
  end

  describe "graceful degradation" do
    it "shows install hint when delegating without claude-persona" do
      pending!("Binary not built. Run `make dev` first.") unless CLITestHelper.binary_exists?

      # run_cli uses minimal env — no claude-persona findable
      # "list" is not a Galaxy command and not a persona TOML,
      # so it falls through to delegation which fails
      exit_code, stdout, stderr = CLITestHelper.run_cli(["list"])

      exit_code.should eq(1)
      stderr.should contain("Claude Persona is not installed")
      stderr.should contain("github.com/kellyredding/claude-persona")
    end

    it "shows install hint for persona launch without claude-persona" do
      pending!("Binary not built. Run `make dev` first.") unless CLITestHelper.binary_exists?

      # "test-basic" TOML exists in fixtures, so it's detected as a persona.
      # But claude-persona binary is not findable → install hint.
      exit_code, stdout, stderr = CLITestHelper.run_cli(
        ["test-basic"],
        {"CLAUDE_PERSONA_DIR" => SPEC_FIXTURES.to_s}
      )

      exit_code.should eq(1)
      stderr.should contain("Claude Persona is not installed")
    end
  end

  describe "delegation to claude-persona" do
    it "delegates list command" do
      pending!("Binary not built. Run `make dev` first.") unless CLITestHelper.binary_exists?
      pending!("claude-persona not installed") unless CLITestHelper.claude_persona_available?

      exit_code, stdout, stderr = CLITestHelper.run_cli_with_env(["list"])

      # claude-persona list should exit 0 (even if no personas found)
      exit_code.should eq(0)
    end

    it "delegates show command for unknown persona" do
      pending!("Binary not built. Run `make dev` first.") unless CLITestHelper.binary_exists?
      pending!("claude-persona not installed") unless CLITestHelper.claude_persona_available?

      exit_code, stdout, stderr = CLITestHelper.run_cli_with_env(["show", "nonexistent-persona-xyz"])

      # claude-persona show <nonexistent> should exit 1
      exit_code.should eq(1)
      stderr.should contain("not found")
    end

    it "passes through exit codes from claude-persona" do
      pending!("Binary not built. Run `make dev` first.") unless CLITestHelper.binary_exists?
      pending!("claude-persona not installed") unless CLITestHelper.claude_persona_available?

      # "show" with no args triggers claude-persona's usage error (exit 1)
      exit_code, stdout, stderr = CLITestHelper.run_cli_with_env(["show"])

      exit_code.should eq(1)
    end
  end

  describe "non-interactive flag detection" do
    it "delegates --dry-run locally" do
      pending!("Binary not built. Run `make dev` first.") unless CLITestHelper.binary_exists?
      pending!("claude-persona not installed") unless CLITestHelper.claude_persona_available?

      exit_code, stdout, stderr = CLITestHelper.run_cli_with_env(
        ["test-basic", "--dry-run"],
        {
          "CLAUDE_PERSONA_DIR"        => SPEC_FIXTURES.to_s,
          "CLAUDE_PERSONA_CONFIG_DIR" => SPEC_FIXTURES.to_s,
        }
      )

      # Dry-run should output the claude command
      exit_code.should eq(0)
      stdout.should contain("claude")
    end
  end

  describe "inside a shell read loop" do
    # A driver watching a session runs `galaxy session read` for each line it
    # reads. The command inherits the loop's stdin, and must leave it blocking.
    # Each line is written only after galaxy has run for the one before, so the
    # loop's next read always meets an empty pipe, however long galaxy takes.
    it "leaves the loop's stdin pipe readable" do
      pending!("Binary not built. Run `make dev` first.") unless CLITestHelper.binary_exists?

      script = <<-SH
        ran=$(mktemp -d)
        for line in one two three; do
          echo "$line"
          for _ in $(seq 100); do [ -e "$ran/$line" ] && break; sleep 0.05; done
          sleep 0.2
        done |
          while IFS= read -r line; do
            echo "got $line"; "$GX" --version > /dev/null; touch "$ran/$line"
          done
        rm -rf "${ran:?}"
        SH
      stdout = IO::Memory.new
      stderr = IO::Memory.new
      # GALAXY_SKIP_CLI is the spec process's own; the binary must run its CLI.
      env = {"GX" => CLITestHelper::BINARY_PATH, "GALAXY_SKIP_CLI" => nil} of String => String?
      Process.run("/bin/bash", ["-c", script], env: env, output: stdout, error: stderr)

      stdout.to_s.should eq("got one\ngot two\ngot three\n")
      stderr.to_s.should_not contain("read error")
    end
  end

  describe "--dry-run never opens Galaxy" do
    it "opens Galaxy through `open` without --dry-run" do
      pending!("Binary not built. Run `make dev` first.") unless CLITestHelper.binary_exists?

      CLITestHelper.with_fake_open do |path, log|
        exit_code, _, _ = CLITestHelper.run_cli_with_env(["--vibe"], {"PATH" => path})

        exit_code.should eq(0)
        File.read(log).should contain("galaxy://new-session?")
      end
    end

    it "prints a plain launch" do
      pending!("Binary not built. Run `make dev` first.") unless CLITestHelper.binary_exists?

      CLITestHelper.with_fake_open do |path, log|
        exit_code, stdout, _ = CLITestHelper.run_cli_with_env(["--vibe", "--dry-run"], {"PATH" => path})

        exit_code.should eq(0)
        stdout.should start_with("open galaxy://new-session?path=")
        stdout.should contain("&vibe=true")
        File.exists?(log).should be_false
      end
    end

    it "prints a plain resume" do
      pending!("Binary not built. Run `make dev` first.") unless CLITestHelper.binary_exists?

      CLITestHelper.with_fake_open do |path, log|
        exit_code, stdout, _ = CLITestHelper.run_cli_with_env(
          ["--resume", "abc123", "--vibe", "--dry-run"], {"PATH" => path})

        exit_code.should eq(0)
        stdout.should contain("&vibe=true&resume=abc123")
        File.exists?(log).should be_false
      end
    end

    it "hands a persona launch and a persona resume to claude-persona's dry run" do
      pending!("Binary not built. Run `make dev` first.") unless CLITestHelper.binary_exists?
      pending!("claude-persona not installed") unless CLITestHelper.claude_persona_available?

      CLITestHelper.with_fake_open do |path, log|
        env = {
          "PATH"                      => path,
          "CLAUDE_PERSONA_DIR"        => SPEC_FIXTURES.to_s,
          "CLAUDE_PERSONA_CONFIG_DIR" => SPEC_FIXTURES.to_s,
        }
        [["test-basic", "--dry-run"], ["test-basic", "--resume", "abc123", "--dry-run"]].each do |args|
          exit_code, stdout, _ = CLITestHelper.run_cli_with_env(args, env)

          exit_code.should eq(0)
          stdout.should contain("claude")
        end
        File.exists?(log).should be_false
      end
    end
  end
end
