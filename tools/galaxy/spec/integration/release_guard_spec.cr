require "../spec_helper"

private REPO      = File.expand_path("../../../..", __DIR__)
private REAL_HOME = ENV["HOME"]

private AGENT_REFUSAL = "bin/release: a release is Kelly's: no agent runs bin/release without his word. Run " \
                        "bin/release --dry-run, which needs none, and show him what it prints.\n" \
                        "On his word to a project's lead, its worker runs it relayed: bin/release --relayed-by LEAD " \
                        "--message m-… --words \"his words\", or --relayed-by LEAD --decision d-… (bin/release --help).\n" \
                        "bin/release: not approved; nothing was tagged or published.\n"
private OFF_MAIN = "bin/release: releases are made from main (currently on spec). Merge into main, then release from it.\n"

private def real_keychain_list : String
  output = IO::Memory.new
  Process.run("/usr/bin/security", ["list-keychains", "-d", "user"], env: {"HOME" => REAL_HOME}, output: output)
  output.to_s
end

# bin/release and what it sources, copied into a repository of its own on a
# branch that isn't main, so a run that gets past the guard stops at "releases
# are made from main" before it fetches, checks, packages or publishes
# anything. Stand-ins first on PATH record every call to what a release would
# reach for, and fail it. HOME is a sandbox holding a real login keychain file,
# and this machine's keychain search list must be as it was after each run.
private def with_release_copy(stand_ins : Array(String), &)
  root = Path.new(Dir.tempdir) / "galaxy-release-spec-#{Random.rand(100000)}"
  repo = root / "repo"
  fakes = root / "fakes"
  calls = root / "calls.log"
  Dir.mkdir_p(repo / "bin" / "lib")
  Dir.mkdir_p(repo / "tools" / "galaxy")
  Dir.mkdir_p(repo / "vendor")
  Dir.mkdir_p(root / "Library" / "Keychains")
  File.write(root / "Library" / "Keychains" / "login.keychain-db", "")
  Dir.mkdir_p(fakes)
  Dir.mkdir_p(repo / "certificates")
  ["bin/release", "bin/lib/app.sh", "bin/lib/static-linking.sh", "bin/lib/signing-env.sh", "bin/lib/relay.sh",
   "releasekit.conf", "install.app.sh", "install.sh", "certificates/galaxy-release.der"].each do |file|
    File.copy(File.join(REPO, file), repo / file)
  end
  FileUtils.cp_r(File.join(REPO, "vendor", "ReleaseKit"), (repo / "vendor" / "ReleaseKit").to_s)
  File.write(repo / "VERSION", "0.0.0\n")
  File.write(repo / "tools" / "galaxy" / "shard.yml", "name: galaxy\nversion: \"0.0.0\"\n")
  git = {"GIT_CONFIG_GLOBAL" => "/dev/null", "GIT_CONFIG_NOSYSTEM" => "1"}
  [["init", "-q", "-b", "spec"], ["add", "-A"],
   ["-c", "user.name=Spec", "-c", "user.email=spec@example.com", "commit", "-q", "-m", "spec"]].each do |args|
    Process.run("git", args, env: git, chdir: repo.to_s).success?.should be_true
  end
  stand_ins.each do |name|
    File.write(fakes / name, "#!/bin/sh\necho \"#{name} $*\" >> '#{calls}'\nexit 1\n")
    File.chmod(fakes / name, 0o755)
  end

  run = ->(args : Array(String), agent : Bool) do
    stdout = IO::Memory.new
    stderr = IO::Memory.new
    env = {"PATH" => "#{fakes}:/usr/bin:/bin", "HOME" => root.to_s}.merge(git)
    env["CLAUDECODE"] = "1" if agent
    list_before = real_keychain_list
    status = Process.run((repo / "bin" / "release").to_s, args, env: env, clear_env: true,
      output: stdout, error: stderr)
    real_keychain_list.should eq(list_before)
    {status.exit_code? || 1, stdout.to_s, stderr.to_s}
  end
  yield run, repo, calls
ensure
  FileUtils.rm_rf(root.to_s) if root
end

private def tags(repo : Path) : String
  output = IO::Memory.new
  Process.run("git", ["tag", "--list"], output: output, chdir: repo.to_s)
  output.to_s
end

describe "bin/release" do
  it "refuses a real release in an agent's session before it runs anything" do
    with_release_copy(["git", "gh", "make", "op", "codesign", "curl", "a-plus"]) do |run, repo, calls|
      [[] of String, ["--fresh"]].each do |args|
        code, stdout, stderr = run.call(args, true)
        code.should eq(1), args.inspect
        stdout.should be_empty
        stderr.should eq(AGENT_REFUSAL)
      end
      File.exists?(calls).should be_false
      Dir.exists?(repo / "dist").should be_false
      tags(repo).should be_empty
    end
  end

  # Never run without --dry-run outside an agent's session: that path is a
  # real release, and only its refusal is exercised here.
  it "lets a dry run past the guard, in an agent's session or not" do
    with_release_copy(["gh", "make", "op", "codesign", "curl", "a-plus"]) do |run, repo, calls|
      [true, false].each do |agent|
        [["--dry-run"], ["--fresh", "--dry-run"]].each do |args|
          code, stdout, stderr = run.call(args, agent)
          code.should eq(1), args.inspect
          stdout.should be_empty
          stderr.should eq(OFF_MAIN)
        end
      end
      File.exists?(calls).should be_false
      Dir.exists?(repo / "dist").should be_false
      tags(repo).should be_empty
    end
  end
end
