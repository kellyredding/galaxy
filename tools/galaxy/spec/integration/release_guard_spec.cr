require "../spec_helper"

private REPO      = File.expand_path("../../../..", __DIR__)
private REAL_HOME = ENV["HOME"]

private NO_SOURCE = "Approving at this machine: there's no approval source at ~/lib/approval-source.sh\n"
private REFUSAL   = "bin/release: no approval source could be loaded, so nothing can approve this release; " \
                    "a dry run needs none.\n"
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
# and this machine's keychain search list must be as it was after each run. A
# run names an approval source where HOME holds none, as a signer's profile
# would, unless told not to.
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
  ["bin/release", "bin/lib/app.sh", "bin/lib/static-linking.sh", "bin/lib/signing-env.sh", "releasekit.conf", "install.app.sh", "install.sh", "certificates/release.der"].each do |file|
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

  run = ->(args : Array(String), agent : Bool, source : Bool) do
    stdout = IO::Memory.new
    stderr = IO::Memory.new
    env = {"PATH" => "#{fakes}:/usr/bin:/bin", "HOME" => root.to_s}.merge(git)
    env["CLAUDECODE"] = "1" if agent
    env["RK_APPROVAL_SOURCE_PATH"] = (root / "lib" / "approval-source.sh").to_s if source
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
  it "refuses a real release with no approval source before it runs anything" do
    with_release_copy(["git", "gh", "make", "op", "codesign", "curl", "a-plus"]) do |run, repo, calls|
      [[] of String, ["--fresh"]].each do |args|
        code, stdout, stderr = run.call(args, true, true)
        code.should eq(1), args.inspect
        stdout.should be_empty
        stderr.should eq(NO_SOURCE + REFUSAL)
      end
      File.exists?(calls).should be_false
      Dir.exists?(repo / "dist").should be_false
      tags(repo).should be_empty
    end
  end

  it "lets a dry run go on with no approval source, in an agent's session or not" do
    with_release_copy(["gh", "make", "op", "codesign", "curl", "a-plus"]) do |run, repo, calls|
      [true, false].each do |agent|
        [["--dry-run"], ["--fresh", "--dry-run"]].each do |args|
          code, stdout, stderr = run.call(args, agent, true)
          code.should eq(1), args.inspect
          stdout.should be_empty
          stderr.should eq(NO_SOURCE + OFF_MAIN)
        end
      end
      File.exists?(calls).should be_false
      Dir.exists?(repo / "dist").should be_false
      tags(repo).should be_empty
    end
  end

  it "names no approval source of its own" do
    with_release_copy(["gh", "make", "op", "codesign", "curl", "a-plus"]) do |run, repo, calls|
      code, stdout, stderr = run.call(["--dry-run"], true, false)
      code.should eq(1)
      stdout.should be_empty
      stderr.should eq(OFF_MAIN)
      File.exists?(calls).should be_false
    end
  end
end
