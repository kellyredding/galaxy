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
    File.write(fake, "#!/bin/dash\necho \"$*\" >> \"#{log}\"\n")
    File.chmod(fake, 0o755)
    yield "#{dir}:#{ENV["PATH"]}", log
  ensure
    FileUtils.rm_rf(dir) if dir
  end

  # Runs a copy of the binary beside a stand-in releasekit-update, which finds
  # its one check off unless HELPER_EXIT is 0; Galaxy's own check finds a
  # backup from today, or none.
  def self.run_doctor(args : Array(String), helper_exit : Int32, backed_up : Bool) : {Int32, String, String}
    with_helper_dir do |dir|
      File.copy(BINARY_PATH, dir / "galaxy")
      level = helper_exit == 0 ? "ok " : "off"
      write_script(dir / "releasekit-update", "echo '#{level}  the install record'\nexit #{helper_exit}", shell: "/bin/dash")
      galaxy_dir = dir / "galaxy-dir"
      Dir.mkdir_p(galaxy_dir / "data" / "backups" / Time.local.to_s("%Y-%m-%d")) if backed_up
      stdout = IO::Memory.new
      stderr = IO::Memory.new
      env = {"HOME" => dir.to_s, "PATH" => "/usr/bin:/bin", "GALAXY_DIR" => galaxy_dir.to_s}
      status = Process.run((dir / "galaxy").to_s, args, env: env, clear_env: true, output: stdout, error: stderr)
      {status.exit_code, stdout.to_s, stderr.to_s}
    end
  end

  def self.claude_persona_available? : Bool
    Process.run("which", args: ["claude-persona"],
      output: Process::Redirect::Close,
      error: Process::Redirect::Close).success?
  end

  # A scratch HOME, a folder to launch from and a stand-in `open` that keeps the
  # link it is given and exits with the `open_exit` argument.
  record Launcher, root : Path do
    def home : Path
      root / "home"
    end

    def token_dir : Path
      home / ".claude" / "galaxy" / "link-tokens"
    end

    def tokens : Array(String)
      Dir.exists?(token_dir) ? Dir.children(token_dir) : [] of String
    end

    def session(token : String) : JSON::Any
      JSON.parse(File.read(token_dir / token))
    end

    def links : Array(String)
      log = root / "open-calls.log"
      File.exists?(log) ? File.read_lines(log) : [] of String
    end

    # The folder launched from, made if need be, by its real path.
    def folder(name = "project") : String
      Dir.mkdir_p(root / name)
      File.realpath(root / name)
    end

    def launch(args = [] of String, from = folder) : {Int32, String, String}
      stdout = IO::Memory.new
      stderr = IO::Memory.new
      env = {
        "HOME"               => home.to_s,
        "PATH"               => "#{root / "bin"}:/usr/bin:/bin",
        "GALAXY_DIR"         => (root / "elsewhere").to_s,
        "CLAUDE_PERSONA_DIR" => SPEC_FIXTURES.to_s,
      }
      status = Process.run(BINARY_PATH, args,
        env: env, clear_env: true, chdir: from, output: stdout, error: stderr)
      {status.exit_code, stdout.to_s, stderr.to_s}
    end
  end

  def self.with_launcher(open_exit = 0, &)
    with_helper_dir do |root|
      Dir.mkdir_p(root / "home")
      Dir.mkdir_p(root / "elsewhere")
      Dir.mkdir_p(root / "bin")
      write_script(root / "bin" / "open",
        %(echo "$1" >> "#{root / "open-calls.log"}"\necho "can't open $1" >&2\nexit #{open_exit}),
        shell: "/bin/dash")
      # A persona launch only checks that claude-persona is there.
      write_script(root / "bin" / "claude-persona", "exit 0", shell: "/bin/dash")
      yield Launcher.new(root)
    end
  end
end

describe "a launch's link and its one-use file" do
  it "holds the folder, persona, vibe and resume as JSON, in HOME wherever GALAXY_DIR is" do
    pending!("Binary not built. Run `make dev` first.") unless CLITestHelper.binary_exists?

    CLITestHelper.with_launcher do |launcher|
      launcher.launch(["test-basic", "--vibe", "--resume", "abc-123"])

      launcher.session(launcher.tokens.first).should eq(JSON.parse(
        {path: launcher.folder, persona: "test-basic", vibe: true, resume: "abc-123"}.to_json))
      Dir.children(launcher.root / "elsewhere").should be_empty
    end

    CLITestHelper.with_launcher do |launcher|
      launcher.launch

      launcher.session(launcher.tokens.first).should eq(JSON.parse(
        {path: launcher.folder, persona: nil, vibe: false, resume: nil}.to_json))
    end
  end

  it "makes the folder 0700 and the file 0600" do
    pending!("Binary not built. Run `make dev` first.") unless CLITestHelper.binary_exists?

    CLITestHelper.with_launcher do |launcher|
      launcher.launch

      File.info(launcher.token_dir).permissions.value.should eq(0o700)
      File.info(launcher.token_dir / launcher.tokens.first).permissions.value.should eq(0o600)

      File.chmod(launcher.token_dir, 0o755)
      launcher.launch

      File.info(launcher.token_dir).permissions.value.should eq(0o700)
    end
  end

  it "keeps the folder, persona, vibe and resume in the link, and adds the token that names the file" do
    pending!("Binary not built. Run `make dev` first.") unless CLITestHelper.binary_exists?

    CLITestHelper.with_launcher do |launcher|
      launcher.launch(["test-basic", "--vibe", "--resume", "abc 123"])
      token = launcher.tokens.first

      token.should match(/\A[0-9a-f]{32}\z/)
      launcher.links.should eq(["galaxy://new-session?path=#{URI.encode_path(launcher.folder)}" \
                                "&persona=test-basic&vibe=true&resume=abc%20123&token=#{token}"])
    end
  end

  it "opens a folder named with `&`, `=`, a space and a line break as itself" do
    pending!("Binary not built. Run `make dev` first.") unless CLITestHelper.binary_exists?

    CLITestHelper.with_launcher do |launcher|
      folder = launcher.folder("a&b=c d\ne")
      launcher.launch(from: folder)
      link = launcher.links.first

      launcher.session(launcher.tokens.first)["path"].as_s.should eq(folder)
      link.should contain("/a%26b%3Dc%20d%0Ae&token=")
      URI.parse(link).query_params["path"].should eq(folder)
    end
  end

  it "writes nothing and shows no token with --dry-run" do
    pending!("Binary not built. Run `make dev` first.") unless CLITestHelper.binary_exists?

    CLITestHelper.with_launcher do |launcher|
      exit_code, stdout, stderr = launcher.launch(["--vibe", "--dry-run"])

      exit_code.should eq(0)
      stdout.should eq("open galaxy://new-session?path=#{URI.encode_path(launcher.folder)}&vibe=true\n")
      stderr.should be_empty
      Dir.children(launcher.home).should be_empty
      launcher.links.should be_empty
    end
  end

  it "says so, opens nothing and exits 1 when the file can't be written" do
    pending!("Binary not built. Run `make dev` first.") unless CLITestHelper.binary_exists?

    CLITestHelper.with_launcher do |launcher|
      refused = -> do
        exit_code, stdout, stderr = launcher.launch

        exit_code.should eq(1)
        stderr.should contain("Error: Couldn't write the session's file in #{launcher.token_dir}: Permission denied")
        (stdout + stderr).should_not match(/[0-9a-f]{32}/)
        launcher.links.should be_empty
        launcher.tokens.should be_empty
      end

      # The folder can't be made.
      parent = launcher.token_dir.parent
      Dir.mkdir_p(parent)
      File.chmod(parent, 0o500)
      begin
        refused.call
      ensure
        File.chmod(parent, 0o700)
      end

      # The folder takes no new file: an ACL, which setting its mode leaves be.
      Dir.mkdir_p(launcher.token_dir)
      Process.run("/bin/chmod", ["+a", "everyone deny add_file", launcher.token_dir.to_s]).success?.should be_true
      begin
        refused.call
      ensure
        Process.run("/bin/chmod", ["-N", launcher.token_dir.to_s])
      end
    end
  end

  it "removes the file and shows no token when `open` fails" do
    pending!("Binary not built. Run `make dev` first.") unless CLITestHelper.binary_exists?

    CLITestHelper.with_launcher(open_exit: 1) do |launcher|
      exit_code, stdout, stderr = launcher.launch
      token = launcher.links.first.split("&token=").last

      exit_code.should eq(1)
      token.size.should eq(32)
      launcher.tokens.should be_empty
      stderr.should contain("can't open galaxy://new-session?")
      stderr.should contain("Error: Failed to open Galaxy.app")
      (stdout + stderr).should_not contain(token)
    end
  end

  it "clears files over an hour old and keeps newer ones" do
    pending!("Binary not built. Run `make dev` first.") unless CLITestHelper.binary_exists?

    CLITestHelper.with_launcher do |launcher|
      Dir.mkdir_p(launcher.token_dir)
      old = launcher.token_dir / ("a" * 32)
      recent = launcher.token_dir / ("b" * 32)
      {old => 61.minutes, recent => 59.minutes}.each do |file, age|
        File.write(file, "{}")
        File.touch(file, Time.utc - age)
      end

      launcher.launch

      File.exists?(old).should be_false
      File.exists?(recent).should be_true
      launcher.tokens.size.should eq(2)
    end
  end

  it "launches and clears the rest when an old entry can't be cleared" do
    pending!("Binary not built. Run `make dev` first.") unless CLITestHelper.binary_exists?

    CLITestHelper.with_launcher do |launcher|
      # A folder, which deleting a file can't remove, among several old files.
      stuck = launcher.token_dir / "stuck"
      Dir.mkdir_p(stuck)
      old = (0..7).map { |i| launcher.token_dir / (i.to_s * 32) }
      old.each { |file| File.write(file, "{}") }
      (old + [stuck]).each { |entry| File.touch(entry, Time.utc - 61.minutes) }

      exit_code, _, _ = launcher.launch

      exit_code.should eq(0)
      launcher.links.size.should eq(1)
      token = launcher.links.first.split("&token=").last
      launcher.tokens.sort.should eq([token, "stuck"].sort)
    end
  end

  it "makes the file new, never writing over one" do
    with_helper_dir do |dir|
      file = dir / "token"
      Galaxy::LinkToken.create(file, "first")

      expect_raises(File::AlreadyExistsError) { Galaxy::LinkToken.create(file, "second") }
      File.read(file).should eq("first")
    end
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

  describe "doctor" do
    it "prints the helper's check, then Galaxy's own, and exits 1 when Galaxy's is off" do
      pending!("Binary not built. Run `make dev` first.") unless CLITestHelper.binary_exists?

      exit_code, stdout, stderr = CLITestHelper.run_doctor(["doctor"], helper_exit: 0, backed_up: false)

      stderr.should be_empty
      stdout.should eq("ok   the install record\n\noff  No backups yet. Run `galaxy backups create`.\n")
      exit_code.should eq(1)
    end

    it "prints both as one JSON object with --json, nothing else on stdout, with the plain doctor's exit status" do
      pending!("Binary not built. Run `make dev` first.") unless CLITestHelper.binary_exists?

      [{0, true, 0}, {0, false, 1}, {3, true, 3}, {3, false, 3}].each do |helper_exit, backed_up, want|
        plain_exit, _, _ = CLITestHelper.run_doctor(["doctor"], helper_exit, backed_up)
        exit_code, stdout, stderr = CLITestHelper.run_doctor(["doctor", "--json"], helper_exit, backed_up)

        stderr.should be_empty
        doctor = JSON.parse(stdout)
        doctor["app"].should eq("Galaxy")
        doctor["ok"].should eq(want == 0)
        # A check ReleaseKit couldn't read is one more, or "checked": false,
        # and "ok" can be true beside it.
        checks = doctor["checks"].as_a
        checks.size.should eq(2)
        install, own = checks
        install.should eq({"part" => "install", "level" => helper_exit == 0 ? "ok" : "off", "detail" => "the install record"})
        own.as_h.keys.should eq(["part", "level", "detail"])
        own["part"].should eq("app")
        own["level"].should eq(backed_up ? "ok" : "off")
        own["detail"].as_s.should start_with(backed_up ? "Newest backup: " : "No backups yet.")
        {plain_exit, exit_code}.should eq({want, want})
      end
    end

    it "names --json in the help" do
      pending!("Binary not built. Run `make dev` first.") unless CLITestHelper.binary_exists?

      _, stdout, _ = CLITestHelper.run_cli(["--help"])

      stdout.should match(/--json\s+With doctor:/)
    end

    it "is the only command that takes --json" do
      pending!("Binary not built. Run `make dev` first.") unless CLITestHelper.binary_exists?

      [["--json"], ["version", "--json"], ["list", "--json"]].each do |args|
        exit_code, stdout, stderr = CLITestHelper.run_cli(args)

        exit_code.should eq(1)
        stdout.should be_empty
        stderr.should contain("Error: Unknown flag '--json'")
      end
    end
  end

  # What ReleaseKit's forwarder runs once the doctor's helper has ended.
  describe "the doctor's entry" do
    env = {"GALAXY_DIR" => (SPEC_GALAXY_DIR / "doctor-entry").to_s}

    it "runs Galaxy's own checks and exits with the helper's status, else 1 with one off" do
      pending!("Binary not built. Run `make dev` first.") unless CLITestHelper.binary_exists?

      [{"3", 3}, {"0", 1}].each do |given, want|
        exit_code, stdout, _ = CLITestHelper.run_cli([Galaxy::Doctor::ENTRY, given], env)

        exit_code.should eq(want)
        stdout.should contain("off  No backups yet.")
      end
    end

    it "is left out of the help" do
      pending!("Binary not built. Run `make dev` first.") unless CLITestHelper.binary_exists?

      _, stdout, _ = CLITestHelper.run_cli(["--help"])

      stdout.should_not contain(Galaxy::Doctor::ENTRY)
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
      # BASH_ENV goes too, so bash reads no settings file before the script.
      env = {"GX" => CLITestHelper::BINARY_PATH, "GALAXY_SKIP_CLI" => nil, "BASH_ENV" => nil} of String => String?
      Process.run("/bin/bash", ["-c", script], env: env, output: stdout, error: stderr)

      stdout.to_s.should eq("got one\ngot two\ngot three\n")
      stderr.to_s.should_not contain("read error")
    end
  end

  describe "--dry-run never opens Galaxy" do
    it "opens Galaxy through `open` without --dry-run" do
      pending!("Binary not built. Run `make dev` first.") unless CLITestHelper.binary_exists?

      CLITestHelper.with_fake_open do |path, log|
        # A launch writes its file under HOME, so this one gets a scratch one.
        env = {"PATH" => path, "HOME" => File.dirname(log)}
        exit_code, _, _ = CLITestHelper.run_cli_with_env(["--vibe"], env)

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
