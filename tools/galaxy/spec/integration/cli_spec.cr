require "../spec_helper"

# Integration tests that run the actual CLI binary
# These test the full CLI behavior end-to-end

# Helper module for CLI integration tests
module CLITestHelper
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
      galaxy_binary,
      args: args,
      output: stdout,
      error: stderr,
      env: env,
      clear_env: true
    )

    {status.exit_code, stdout.to_s, stderr.to_s}
  end

  # A HOME whose claude-persona is a stand-in, found ahead of any installed one.
  # It says the args and env it was handed, and exits STAND_IN_EXIT.
  def self.persona_home : String
    stand_in("persona-home/.local/bin/claude-persona", <<-SH)
      printf 'arg %s\\n' "$@"
      export -p
      echo "from claude-persona" >&2
      exit "${STAND_IN_EXIT:-0}"
      SH
    (STAND_INS / "persona-home").to_s
  end

  # Records the link it is given instead of opening Galaxy.
  def self.open_stand_in : String
    stand_in("open/open", <<-SH)
      echo "$1" >> "$STAND_IN_LOG"
      echo "can't open $1" >&2
      exit "${STAND_IN_EXIT:-0}"
      SH
  end

  # Runs galaxy from the stand-in's HOME with only the env named here, the
  # stand-in `open` first on PATH. Also returns what the stand-in claude-persona
  # says when handed exactly these args and this env (dash adds PWD).
  def self.delegate(
    args : Array(String),
    env_overrides : Hash(String, String) = {} of String => String,
  ) : {Int32, String, String, String}
    home = persona_home
    env = {"HOME" => home, "PATH" => "#{File.dirname(open_stand_in)}:/usr/bin:/bin"}.merge(env_overrides)
    stdout = IO::Memory.new
    stderr = IO::Memory.new
    status = Process.run(galaxy_binary, args, env: env, clear_env: true, chdir: home, output: stdout, error: stderr)

    handed = args.map { |arg| "arg #{arg}\n" }.join +
             env.merge({"PWD" => home}).to_a.sort.map { |name, value| "export #{name}='#{value}'\n" }.join
    {status.exit_code, stdout.to_s, stderr.to_s, handed}
  end

  @@doctor_program : String? = nil

  # A copy of the binary beside a stand-in releasekit-update, both made once for
  # each spec process: a new copy costs several times more to start.
  def self.doctor_program : String
    @@doctor_program ||= begin
      helper = stand_in("doctor/releasekit-update", <<-SH)
        level=off
        [ "$STAND_IN_EXIT" != 0 ] || level="ok "
        echo "$level  the install record"
        exit "$STAND_IN_EXIT"
        SH
      program = File.join(File.dirname(helper), "galaxy")
      File.copy(galaxy_binary, program)
      program
    end
  end

  # Runs that copy. Its releasekit-update finds its one check off unless
  # helper_exit is 0; Galaxy's own check finds a backup from today, or none.
  def self.run_doctor(args : Array(String), helper_exit : Int32, backed_up : Bool) : {Int32, String, String}
    with_helper_dir do |dir|
      galaxy_dir = dir / "galaxy-dir"
      Dir.mkdir_p(galaxy_dir / "data" / "backups" / Time.local.to_s("%Y-%m-%d")) if backed_up
      stdout = IO::Memory.new
      stderr = IO::Memory.new
      env = {"HOME" => dir.to_s, "PATH" => "/usr/bin:/bin", "GALAXY_DIR" => galaxy_dir.to_s,
             "STAND_IN_EXIT" => helper_exit.to_s}
      status = Process.run(doctor_program, args, env: env, clear_env: true, output: stdout, error: stderr)
      {status.exit_code, stdout.to_s, stderr.to_s}
    end
  end

  # A scratch HOME, a folder to launch from and a stand-in `open` that keeps the
  # link it is given and exits with the `open_exit` argument.
  record Launcher, root : Path, open_exit : Int32 do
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
      # A persona launch only checks that claude-persona is there.
      path = [File.dirname(CLITestHelper.open_stand_in), "#{CLITestHelper.persona_home}/.local/bin", "/usr/bin", "/bin"]
      env = {
        "HOME"               => home.to_s,
        "PATH"               => path.join(':'),
        "GALAXY_DIR"         => (root / "elsewhere").to_s,
        "CLAUDE_PERSONA_DIR" => SPEC_FIXTURES.to_s,
        "STAND_IN_LOG"       => (root / "open-calls.log").to_s,
        "STAND_IN_EXIT"      => open_exit.to_s,
      }
      status = Process.run(galaxy_binary, args,
        env: env, clear_env: true, chdir: from, output: stdout, error: stderr)
      {status.exit_code, stdout.to_s, stderr.to_s}
    end
  end

  def self.with_launcher(open_exit = 0, &)
    with_helper_dir do |root|
      Dir.mkdir_p(root / "home")
      Dir.mkdir_p(root / "elsewhere")
      yield Launcher.new(root, open_exit)
    end
  end
end

describe "the built program" do
  it "says to run `make dev` when it isn't there" do
    expect_raises(Exception, "Run `make dev` first.") { galaxy_binary("/nonexistent/galaxy") }
  end
end

describe "a spec's stand-ins" do
  it "are links to the one checked-in dash script, never programs written anew" do
    script = File.read(SPEC_STAND_IN)
    paths = [stand_in("check/program", "exit 0"), CLITestHelper.open_stand_in,
             "#{CLITestHelper.persona_home}/.local/bin/claude-persona"]

    paths.each { |path| File.realpath(path).should eq(File.realpath(SPEC_STAND_IN)) }
    File.read(SPEC_STAND_IN).should eq(script)
    script.lines.first.should eq("#!/bin/dash")
    File::Info.executable?(SPEC_STAND_IN).should be_true
  end
end

describe "a launch's link and its one-use file" do
  it "holds the folder, persona, vibe and resume as JSON, in HOME wherever GALAXY_DIR is" do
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
    with_scratch_home do
      dir = Galaxy::LinkToken.dir
      token = Galaxy::LinkToken.write("/tmp", nil, false, nil)

      File.info(dir).permissions.value.should eq(0o700)
      File.info(dir / token).permissions.value.should eq(0o600)

      File.chmod(dir, 0o755)
      Galaxy::LinkToken.write("/tmp", nil, false, nil)

      File.info(dir).permissions.value.should eq(0o700)
    end
  end

  it "keeps the folder, persona, vibe and resume in the link, and adds the token that names the file" do
    CLITestHelper.with_launcher do |launcher|
      exit_code, _, _ = launcher.launch(["test-basic", "--vibe", "--resume", "abc 123"])
      token = launcher.tokens.first

      exit_code.should eq(0)
      File.info(launcher.token_dir).permissions.value.should eq(0o700)
      File.info(launcher.token_dir / token).permissions.value.should eq(0o600)
      token.should match(/\A[0-9a-f]{32}\z/)
      launcher.links.should eq(["galaxy://new-session?path=#{URI.encode_path(launcher.folder)}" \
                                "&persona=test-basic&vibe=true&resume=abc%20123&token=#{token}"])
    end
  end

  it "opens a folder named with `&`, `=`, a space and a line break as itself" do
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
    with_scratch_home do
      dir = Galaxy::LinkToken.dir
      Dir.mkdir_p(dir)
      old = dir / ("a" * 32)
      recent = dir / ("b" * 32)
      {old => 61.minutes, recent => 59.minutes}.each do |file, age|
        File.write(file, "{}")
        File.touch(file, Time.utc - age)
      end

      Galaxy::LinkToken.write("/tmp", nil, false, nil)

      File.exists?(old).should be_false
      File.exists?(recent).should be_true
      Dir.children(dir).size.should eq(2)
    end
  end

  it "writes the file and clears the rest when an old entry can't be cleared" do
    with_scratch_home do
      dir = Galaxy::LinkToken.dir
      # A folder, which deleting a file can't remove, among several old files.
      stuck = dir / "stuck"
      Dir.mkdir_p(stuck)
      old = (0..7).map { |i| dir / (i.to_s * 32) }
      old.each { |file| File.write(file, "{}") }
      (old + [stuck]).each { |entry| File.touch(entry, Time.utc - 61.minutes) }

      token = Galaxy::LinkToken.write("/tmp", nil, false, nil)

      Dir.children(dir).sort.should eq([token, "stuck"].sort)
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
      exit_code, stdout, stderr = CLITestHelper.run_cli_with_env(["--help"])

      exit_code.should eq(0)
      stderr.should be_empty
      stdout.should contain("Galaxy v")
      stdout.should contain("Claude Code session manager")
      stdout.should contain("Usage:")
    end

    it "shows help with -h flag" do
      exit_code, stdout, stderr = CLITestHelper.run_cli_with_env(["-h"])

      exit_code.should eq(0)
      stderr.should be_empty
      stdout.should contain("Galaxy v")
    end

    it "shows help with help command" do
      exit_code, stdout, stderr = CLITestHelper.run_cli_with_env(["help"])

      exit_code.should eq(0)
      stderr.should be_empty
      stdout.should contain("Galaxy v")
    end
  end

  describe "dynamic help" do
    context "with claude-persona installed" do
      it "shows persona commands in help" do
        exit_code, stdout, stderr = CLITestHelper.run_cli(["--help"], {"HOME" => CLITestHelper.persona_home})

        exit_code.should eq(0)
        stdout.should contain("galaxy <persona>")
        stdout.should contain("galaxy generate")
        stdout.should contain("claude-persona help")
      end
    end

    context "without claude-persona installed" do
      it "shows vanilla-only help with persona install hint" do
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
      exit_code, stdout, stderr = CLITestHelper.run_cli_with_env(["--version"])

      exit_code.should eq(0)
      stderr.should be_empty
      stdout.strip.should match(/^galaxy \d+\.\d+\.\d+$/)
    end

    it "shows version with -v flag" do
      exit_code, stdout, stderr = CLITestHelper.run_cli_with_env(["-v"])

      exit_code.should eq(0)
      stderr.should be_empty
      stdout.strip.should match(/^galaxy \d+\.\d+\.\d+$/)
    end

    it "shows version with version command" do
      exit_code, stdout, stderr = CLITestHelper.run_cli_with_env(["version"])

      exit_code.should eq(0)
      stderr.should be_empty
      stdout.strip.should eq("galaxy #{Galaxy::VERSION}")
    end
  end

  describe "unknown flag" do
    it "shows error for unknown flag" do
      exit_code, stdout, stderr = CLITestHelper.run_cli_with_env(["--unknown"])

      exit_code.should eq(1)
      stdout.should be_empty
      stderr.should contain("Error: Unknown flag '--unknown'")
      stderr.should contain("Run 'galaxy --help' for usage")
    end
  end

  describe "doctor" do
    it "prints the helper's check, then Galaxy's own, and exits 1 when Galaxy's is off" do
      exit_code, stdout, stderr = CLITestHelper.run_doctor(["doctor"], helper_exit: 0, backed_up: false)

      stderr.should be_empty
      stdout.should eq("ok   the install record\n\noff  No backups yet. Run `galaxy backups create`.\n")
      exit_code.should eq(1)
    end

    it "prints both as one JSON object with --json, nothing else on stdout, with the plain doctor's exit status" do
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
      _, stdout, _ = CLITestHelper.run_cli(["--help"])

      stdout.should match(/--json\s+With doctor:/)
    end

    it "is the only command that takes --json" do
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
      [{"3", 3}, {"0", 1}].each do |given, want|
        exit_code, stdout, _ = CLITestHelper.run_cli([Galaxy::Doctor::ENTRY, given], env)

        exit_code.should eq(want)
        stdout.should contain("off  No backups yet.")
      end
    end

    it "is left out of the help" do
      _, stdout, _ = CLITestHelper.run_cli(["--help"])

      stdout.should_not contain(Galaxy::Doctor::ENTRY)
    end
  end

  describe "graceful degradation" do
    it "shows install hint when delegating without claude-persona" do
      # run_cli uses minimal env — no claude-persona findable
      # "list" is not a Galaxy command and not a persona TOML,
      # so it falls through to delegation which fails
      exit_code, stdout, stderr = CLITestHelper.run_cli(["list"])

      exit_code.should eq(1)
      stderr.should contain("Claude Persona is not installed")
      stderr.should contain("github.com/kellyredding/claude-persona")
    end

    it "shows install hint for persona launch without claude-persona" do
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
      exit_code, stdout, stderr, handed = CLITestHelper.delegate(["list"])

      exit_code.should eq(0)
      stdout.should eq(handed)
      stderr.should eq("from claude-persona\n")
    end

    it "delegates show command for unknown persona" do
      exit_code, stdout, stderr, handed = CLITestHelper.delegate(
        ["show", "nonexistent-persona-xyz"], {"STAND_IN_EXIT" => "1"})

      exit_code.should eq(1)
      stdout.should eq(handed)
      stderr.should eq("from claude-persona\n")
    end

    it "passes through exit codes from claude-persona" do
      exit_code, _, _, _ = CLITestHelper.delegate(["show"], {"STAND_IN_EXIT" => "7"})

      exit_code.should eq(7)
    end
  end

  describe "non-interactive flag detection" do
    it "delegates --dry-run locally" do
      exit_code, stdout, _, handed = CLITestHelper.delegate(
        ["test-basic", "--dry-run"],
        {
          "CLAUDE_PERSONA_DIR"        => SPEC_FIXTURES.to_s,
          "CLAUDE_PERSONA_CONFIG_DIR" => SPEC_FIXTURES.to_s,
        }
      )

      exit_code.should eq(0)
      stdout.should eq(handed)
    end
  end

  describe "inside a shell read loop" do
    # A driver watching a session runs `galaxy session read` for each line it
    # reads. The command inherits the loop's stdin, and must leave it blocking,
    # a flag the spec's end of the pipe shares, read before the next line is sent.
    it "leaves the loop's stdin pipe readable" do
      reader, writer = IO.pipe
      script = %(while IFS= read -r line; do "$GX" --version > /dev/null; echo "got $line"; done)
      # GALAXY_SKIP_CLI is the spec process's own; the binary must run its CLI.
      # BASH_ENV goes too, so bash reads no settings file before the script.
      env = {"GX" => galaxy_binary, "GALAXY_SKIP_CLI" => nil, "BASH_ENV" => nil} of String => String?
      shell = Process.new("/bin/bash", ["-c", script], env: env, input: reader, output: :pipe, error: :pipe)
      shell.output.read_timeout = 60.seconds

      ["one", "two", "three"].each do |line|
        writer.puts line
        writer.flush
        shell.output.gets.should eq("got #{line}")
        IO::FileDescriptor.get_blocking(reader.fd).should be_true
      end
      writer.close

      shell.error.gets_to_end.should_not contain("read error")
      shell.wait.success?.should be_true
    ensure
      writer.try(&.close)
      reader.try(&.close)
    end
  end

  describe "--dry-run never opens Galaxy" do
    it "prints a plain resume" do
      CLITestHelper.with_launcher do |launcher|
        exit_code, stdout, _ = launcher.launch(["--resume", "abc123", "--vibe", "--dry-run"])

        exit_code.should eq(0)
        stdout.should contain("&vibe=true&resume=abc123")
        launcher.links.should be_empty
      end
    end

    it "hands a persona launch and a persona resume to claude-persona's dry run" do
      with_helper_dir do |dir|
        log = (dir / "open-calls.log").to_s
        env = {
          "CLAUDE_PERSONA_DIR"        => SPEC_FIXTURES.to_s,
          "CLAUDE_PERSONA_CONFIG_DIR" => SPEC_FIXTURES.to_s,
          "STAND_IN_LOG"              => log,
        }
        [["test-basic", "--dry-run"], ["test-basic", "--resume", "abc123", "--dry-run"]].each do |args|
          exit_code, stdout, _, handed = CLITestHelper.delegate(args, env)

          exit_code.should eq(0)
          stdout.should eq(handed)
        end
        File.exists?(log).should be_false
      end
    end
  end
end
