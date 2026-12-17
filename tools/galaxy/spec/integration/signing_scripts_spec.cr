require "../spec_helper"

private REPO            = File.expand_path("../../../..", __DIR__)
private REAL_HOME       = ENV["HOME"]
private SIGNING_ACCOUNT = "example.1password.com"

# ReleaseKit's words, by Galaxy's variable names.
private ACCOUNT_GUIDANCE = "GALAXY_SIGNING_OP_ACCOUNT is not set. Set it in your shell profile to the 1Password " \
                           "account that holds the signing keys, its sign-in address or account ID:\n" \
                           "  export GALAXY_SIGNING_OP_ACCOUNT='<account>.1password.com'\n"
private ITEM_GUIDANCE = "GALAXY_SIGNING_OP_ITEM is not set. Set it in your shell profile to the 1Password item " \
                        "(bin/signing-identity create prints it):\n  export GALAXY_SIGNING_OP_ITEM='op://<vault>/<item>'\n"
private MALFORMED_GUIDANCE = "GALAXY_SIGNING_OP_ITEM must be a 1Password item, op://VAULT/ITEM, with no field:\n" \
                             "  export GALAXY_SIGNING_OP_ITEM='op://<vault>/<item>'\n"
private ADHOC_HINT = "bin/package --local --sign adhoc"
# The malformed shapes ReleaseKit's own specs don't try.
private MALFORMED_ITEMS = ["Example Vault/Example Signing", "op://Example Vault/", "op:// /Example Signing",
                           "op://Example Vault/ "]

# Stand-ins every run gets: an Apple Silicon Mac on macOS 26 with every tool
# bin/package's preflight wants, each failing if called; a signed-in gh; a make
# that fails, so a run past the checks stops before it builds; and a security
# that lists the sandbox's own login keychain and refuses anything else.
private STAND_INS = {
  "uname"      => "echo arm64",
  "sw_vers"    => "echo 26.0",
  "gh"         => "[ \"$1 $2\" = \"auth status\" ]",
  "make"       => "exit 1",
  "xcodebuild" => "[ \"$1\" = -showComponent ] && echo 'Status: installed'",
  "xcodegen"   => "exit 1",
  "ast-grep"   => "exit 1",
  "crystal"    => "exit 1",
  "shards"     => "exit 1",
  "node"       => "exit 1",
  "security"   => "[ \"$*\" = \"list-keychains -d user\" ] && echo \"    \\\"$HOME/Library/Keychains/login.keychain-db\\\"\"",
}

private def real_keychain_list : String
  output = IO::Memory.new
  Process.run("/usr/bin/security", ["list-keychains", "-d", "user"], env: {"HOME" => REAL_HOME}, output: output)
  output.to_s
end

# Runs a script from bin/ with only the signing variables given, HOME a sandbox
# holding a real login keychain file, and the stand-ins first on PATH. This
# machine's keychain search list must be as it was afterwards.
private def run_script(path : String, args : Array(String), signing : Hash(String, String),
                       stand_ins = {} of String => String) : {Int32, String, String}
  fakes = Path.new(Dir.tempdir) / "galaxy-signing-spec-#{Random.rand(100000)}"
  Dir.mkdir_p(fakes / "Library" / "Keychains")
  File.write(fakes / "Library" / "Keychains" / "login.keychain-db", "")
  STAND_INS.merge(stand_ins).each do |name, body|
    File.write(fakes / name, "#!/bin/sh\n#{body}\n")
    File.chmod(fakes / name, 0o755)
  end
  stdout = IO::Memory.new
  stderr = IO::Memory.new
  env = {"PATH" => "#{fakes}:/usr/bin:/bin", "HOME" => fakes.to_s, "TMPDIR" => fakes.to_s}.merge(signing)
  list_before = real_keychain_list
  status = Process.run(File.join(REPO, path), args, env: env, clear_env: true, output: stdout, error: stderr)
  real_keychain_list.should eq(list_before)
  {status.exit_code? || 1, stdout.to_s, stderr.to_s}
ensure
  FileUtils.rm_rf(fakes.to_s) if fakes
end

private OP_SIGNED_OUT = "echo '[ERROR] You are not currently signed in. Please run `op signin --help`' >&2\nexit 1"

# ReleaseKit's own specs cover the signing variables' refusals; these hold the
# scripts to Galaxy's variable names, and keep what those specs don't try.
describe "the signing scripts" do
  account = {"GALAXY_SIGNING_OP_ACCOUNT" => SIGNING_ACCOUNT}

  # create refuses first while certificates/release.der pins the identity.
  it "signing-identity exits 2 naming an unset account, or an item that isn't op://VAULT/ITEM" do
    code, stdout, stderr = run_script("bin/signing-identity", ["show"], {} of String => String)
    code.should eq(2)
    stderr.should eq("bin/signing-identity: #{ACCOUNT_GUIDANCE}")
    stdout.should be_empty

    MALFORMED_ITEMS.each do |reference|
      code, _, stderr = run_script("bin/signing-identity", ["show"], account.merge({"GALAXY_SIGNING_OP_ITEM" => reference}))
      code.should eq(2), reference
      stderr.should eq("bin/signing-identity: #{MALFORMED_GUIDANCE}"), reference
    end
  end

  it "bin/package exits 2 naming each unset variable, offering ad hoc" do
    code, stdout, stderr = run_script("bin/package", ["--local", "--out", "/nonexistent/dist"],
      {} of String => String, {"op" => OP_SIGNED_OUT})
    code.should eq(2)
    stderr.should start_with("bin/package: #{ACCOUNT_GUIDANCE}bin/package: #{ITEM_GUIDANCE}")
    stderr.should contain(ADHOC_HINT)
    stdout.should be_empty
  end

  # ReleaseKit's specs have no case for this refusal.
  it "bin/package refuses an Intel Mac before any check, signing either way" do
    [["--local", "--out", "/nonexistent/dist"], ["--local", "--sign", "adhoc", "--out", "/nonexistent/dist"]].each do |args|
      code, _, stderr = run_script("bin/package", args, {} of String => String, {"uname" => "echo x86_64"})
      code.should eq(1), args.inspect
      stderr.should eq("bin/package: Galaxy releases are built on Apple Silicon (arm64) only.\n")
    end
  end
end
