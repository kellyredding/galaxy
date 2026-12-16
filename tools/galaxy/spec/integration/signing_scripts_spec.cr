require "../spec_helper"

private REPO            = File.expand_path("../../../..", __DIR__)
private REAL_HOME       = ENV["HOME"]
private SIGNING_ACCOUNT = "example.1password.com"
private SIGNING_ITEM    = "op://Example Vault/Example Signing"

# ReleaseKit's words, by Galaxy's variable names.
private ACCOUNT_GUIDANCE = "GALAXY_SIGNING_OP_ACCOUNT is not set. Set it in your shell profile to the 1Password " \
                           "account that holds the signing keys, its sign-in address or account ID:\n" \
                           "  export GALAXY_SIGNING_OP_ACCOUNT='<account>.1password.com'\n"
private ITEM_GUIDANCE = "GALAXY_SIGNING_OP_ITEM is not set. Set it in your shell profile to the 1Password item " \
                        "(bin/signing-identity create prints it):\n  export GALAXY_SIGNING_OP_ITEM='op://<vault>/<item>'\n"
private MALFORMED_GUIDANCE = "GALAXY_SIGNING_OP_ITEM must be a 1Password item, op://VAULT/ITEM, with no field:\n" \
                             "  export GALAXY_SIGNING_OP_ITEM='op://<vault>/<item>'\n"
private ADHOC_HINT      = "bin/package --local --sign adhoc"
private MALFORMED_ITEMS = ["Example Vault/Example Signing", "op://Example Vault", "op://Example Vault/",
                           "op://Example Vault/Example Signing/signing/p12", "op:// /Example Signing",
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

# A bundle to sign, in a folder of its own, removed after.
private def with_app(&)
  scratch = Path.new(Dir.tempdir) / "galaxy-signing-spec-app-#{Random.rand(100000)}"
  Dir.mkdir_p(scratch / "Galaxy.app")
  yield scratch
ensure
  FileUtils.rm_rf(scratch.to_s) if scratch
end

private OP_SIGNED_OUT = "echo '[ERROR] You are not currently signed in. Please run `op signin --help`' >&2\nexit 1"

describe "the signing scripts" do
  account = {"GALAXY_SIGNING_OP_ACCOUNT" => SIGNING_ACCOUNT}
  item = {"GALAXY_SIGNING_OP_ITEM" => SIGNING_ITEM}

  it "sign-app.sh op exits 2 naming each variable that is unset or empty, or an item that isn't op://VAULT/ITEM" do
    with_app do |scratch|
      args = ["op", (scratch / "Galaxy.app").to_s]
      code, stdout, stderr = run_script("bin/lib/sign-app.sh", args, {} of String => String)
      code.should eq(2)
      stderr.should eq("sign.sh: #{ACCOUNT_GUIDANCE}sign.sh: #{ITEM_GUIDANCE}")
      stdout.should be_empty

      code, _, stderr = run_script("bin/lib/sign-app.sh", args, item.merge({"GALAXY_SIGNING_OP_ACCOUNT" => ""}))
      code.should eq(2)
      stderr.should eq("sign.sh: #{ACCOUNT_GUIDANCE}")

      code, _, stderr = run_script("bin/lib/sign-app.sh", args, account.merge({"GALAXY_SIGNING_OP_ITEM" => ""}))
      code.should eq(2)
      stderr.should eq("sign.sh: #{ITEM_GUIDANCE}")

      MALFORMED_ITEMS.each do |reference|
        code, stdout, stderr = run_script("bin/lib/sign-app.sh", args, account.merge({"GALAXY_SIGNING_OP_ITEM" => reference}))
        code.should eq(2), reference
        stderr.should eq("sign.sh: #{MALFORMED_GUIDANCE}"), reference
        stderr.should_not contain("Example")
        stdout.should_not contain("Example")
      end
    end
  end

  it "sign-app.sh op gets past the check when both are set" do
    with_app do |scratch|
      code, _, stderr = run_script("bin/lib/sign-app.sh", ["op", (scratch / "Galaxy.app").to_s], account.merge(item),
        {"op" => OP_SIGNED_OUT})
      code.should eq(1)
      stderr.should_not contain("GALAXY_SIGNING_OP")
    end
  end

  # create refuses first while certificates/galaxy-release.der pins the identity.
  it "signing-identity exits 2 naming an unset or empty account, or an item that isn't op://VAULT/ITEM" do
    ["show"].each do |command|
      code, stdout, stderr = run_script("bin/signing-identity", [command], {} of String => String)
      code.should eq(2), command
      stderr.should eq("bin/signing-identity: #{ACCOUNT_GUIDANCE}"), command
      stdout.should be_empty

      code, _, stderr = run_script("bin/signing-identity", [command], item.merge({"GALAXY_SIGNING_OP_ACCOUNT" => ""}))
      code.should eq(2), command
      stderr.should eq("bin/signing-identity: #{ACCOUNT_GUIDANCE}"), command

      MALFORMED_ITEMS.each do |reference|
        code, _, stderr = run_script("bin/signing-identity", [command], account.merge({"GALAXY_SIGNING_OP_ITEM" => reference}))
        code.should eq(2), reference
        stderr.should eq("bin/signing-identity: #{MALFORMED_GUIDANCE}"), reference
        stderr.should_not contain("Example")
      end
    end
  end

  # PATH holds no op, so a run past the check stops there rather than reaching 1Password.
  it "signing-identity gets past the check with the account alone, or both" do
    ["show"].each do |command|
      [account, account.merge(item)].each do |signing|
        code, _, stderr = run_script("bin/signing-identity", [command], signing)
        code.should eq(1), command
        stderr.should eq("bin/signing-identity: the 1Password CLI (op) is not installed.\n")
      end
    end
  end

  # Galaxy's local_sign=op: a local build signs with the release identity or not at all.
  it "bin/package refuses a local build without op before any check, offering ad hoc" do
    code, stdout, stderr = run_script("bin/package", ["--local", "--out", "/nonexistent/dist"], account.merge(item))
    code.should eq(1)
    stderr.should start_with("bin/package: local_sign=op signs a local build with the release identity, and the " \
                             "1Password CLI (op) is not installed.\n")
    stderr.should contain(ADHOC_HINT)
    stdout.should be_empty
  end

  it "bin/package exits 2 naming each variable that is unset or empty, offering ad hoc" do
    args = ["--local", "--out", "/nonexistent/dist"]
    op = {"op" => OP_SIGNED_OUT}
    code, stdout, stderr = run_script("bin/package", args, {} of String => String, op)
    code.should eq(2)
    stderr.should start_with("bin/package: #{ACCOUNT_GUIDANCE}bin/package: #{ITEM_GUIDANCE}")
    stderr.should contain(ADHOC_HINT)
    stdout.should be_empty

    code, _, stderr = run_script("bin/package", args, item.merge({"GALAXY_SIGNING_OP_ACCOUNT" => ""}), op)
    code.should eq(2)
    stderr.should start_with("bin/package: #{ACCOUNT_GUIDANCE}")
    stderr.should_not contain("GALAXY_SIGNING_OP_ITEM")

    MALFORMED_ITEMS.each do |reference|
      code, _, stderr = run_script("bin/package", args, account.merge({"GALAXY_SIGNING_OP_ITEM" => reference}), op)
      code.should eq(2), reference
      stderr.should start_with("bin/package: #{MALFORMED_GUIDANCE}"), reference
    end
  end

  it "bin/package gets past the check when both are set, stopping at its checks" do
    code, _, stderr = run_script("bin/package", ["--local", "--out", "/nonexistent/dist"], account.merge(item),
      {"op" => OP_SIGNED_OUT})
    code.should eq(1)
    stderr.should_not contain("GALAXY_SIGNING_OP")
    # The sweep and the build fail side by side, either first.
    stderr.should match(/^bin\/package: [a-z, -]+ failed; nothing was packaged or signed\.$/m)
  end

  it "bin/package refuses an Intel Mac before any check, signing either way" do
    [["--local", "--out", "/nonexistent/dist"], ["--local", "--sign", "adhoc", "--out", "/nonexistent/dist"]].each do |args|
      code, _, stderr = run_script("bin/package", args, {} of String => String, {"uname" => "echo x86_64"})
      code.should eq(1), args.inspect
      stderr.should eq("bin/package: Galaxy releases are built on Apple Silicon (arm64) only.\n")
    end
  end

  it "sign-app.sh op says op isn't signed in, in ReleaseKit's words, and never signs ad hoc" do
    with_app do |scratch|
      calls = scratch / "calls"
      code, _, stderr = run_script("bin/lib/sign-app.sh", ["op", (scratch / "Galaxy.app").to_s], account.merge(item), {
        "op"       => "echo op >> '#{calls}'\n#{OP_SIGNED_OUT}",
        "codesign" => "echo codesign >> '#{calls}'",
      })
      code.should eq(1)
      stderr.should contain("Nothing was signed: 1Password's CLI isn't signed in at this machine")
      File.read(calls).lines.should eq(["op"])
    end
  end

  # A missing bundle stops it before codesign, so nothing is signed.
  it "sign-app.sh adhoc needs neither variable" do
    code, _, stderr = run_script("bin/lib/sign-app.sh", ["adhoc", "/nonexistent/Galaxy.app"], {} of String => String)
    code.should eq(2)
    stderr.should eq("sign.sh: not a binary or a .app bundle: /nonexistent/Galaxy.app\n")
  end
end
