require "../spec_helper"

private REPO            = File.expand_path("../../../..", __DIR__)
private SIGNING_ACCOUNT = "example.1password.com"
private SIGNING_ITEM    = "op://Example Vault/Example Signing"

private ACCOUNT_GUIDANCE = "GALAXY_SIGNING_OP_ACCOUNT is not set. Set it in your shell profile to the 1Password " \
                           "account that holds the signing identity, its sign-in address or account ID:\n" \
                           "  export GALAXY_SIGNING_OP_ACCOUNT='<account>.1password.com'\n"
private ITEM_GUIDANCE = "GALAXY_SIGNING_OP_ITEM is not set. Set it in your shell profile to the signing identity's " \
                        "1Password item:\n  export GALAXY_SIGNING_OP_ITEM='op://<vault>/<item>'\n"
private MALFORMED_GUIDANCE = "GALAXY_SIGNING_OP_ITEM must be the signing identity's 1Password item, op://VAULT/ITEM, " \
                             "with no field:\n  export GALAXY_SIGNING_OP_ITEM='op://<vault>/<item>'\n"
private MALFORMED_ITEMS = ["Example Vault/Example Signing", "op://Example Vault", "op://Example Vault/",
                           "op://Example Vault/Example Signing/signing/p12", "op:// /Example Signing",
                           "op://Example Vault/ "]

# Runs a script from bin/ with only the signing variables given. PATH holds no
# `op`, so a check that let a run through fails rather than reaching 1Password,
# and a stand-in `uname` reports Intel, so bin/package stops at its first
# preflight check instead of building.
private def run_script(path : String, args : Array(String), signing : Hash(String, String),
                       stand_ins = {} of String => String) : {Int32, String, String}
  fakes = Path.new(Dir.tempdir) / "galaxy-signing-spec-#{Random.rand(100000)}"
  Dir.mkdir_p(fakes)
  {"uname" => "echo x86_64"}.merge(stand_ins).each do |name, body|
    File.write(fakes / name, "#!/bin/sh\n#{body}\n")
    File.chmod(fakes / name, 0o755)
  end
  stdout = IO::Memory.new
  stderr = IO::Memory.new
  env = {"PATH" => "#{fakes}:/usr/bin:/bin", "HOME" => fakes.to_s}.merge(signing)
  status = Process.run(File.join(REPO, path), args, env: env, clear_env: true, output: stdout, error: stderr)
  {status.exit_code? || 1, stdout.to_s, stderr.to_s}
ensure
  FileUtils.rm_rf(fakes.to_s) if fakes
end

describe "the signing scripts" do
  account = {"GALAXY_SIGNING_OP_ACCOUNT" => SIGNING_ACCOUNT}
  item = {"GALAXY_SIGNING_OP_ITEM" => SIGNING_ITEM}

  {
    "sign-app.sh op"          => {"bin/lib/sign-app.sh", ["op", "/nonexistent/Galaxy.app"], "sign-app.sh"},
    "signing-identity show"   => {"bin/signing-identity", ["show"], "bin/signing-identity"},
    "signing-identity create" => {"bin/signing-identity", ["create"], "bin/signing-identity"},
    "bin/package"             => {"bin/package", ["--local", "--out", "/nonexistent/dist"], "bin/package"},
  }.each do |name, (path, args, who)|
    it "#{name} exits 2 naming each variable that is unset or empty" do
      code, stdout, stderr = run_script(path, args, {} of String => String)
      code.should eq(2)
      stderr.should eq("#{who}: #{ACCOUNT_GUIDANCE}#{who}: #{ITEM_GUIDANCE}")
      stdout.should be_empty

      code, _, stderr = run_script(path, args, item.merge({"GALAXY_SIGNING_OP_ACCOUNT" => ""}))
      code.should eq(2)
      stderr.should eq("#{who}: #{ACCOUNT_GUIDANCE}")

      code, _, stderr = run_script(path, args, account.merge({"GALAXY_SIGNING_OP_ITEM" => ""}))
      code.should eq(2)
      stderr.should eq("#{who}: #{ITEM_GUIDANCE}")
    end

    it "#{name} exits 2 on an item that is not op://VAULT/ITEM, without quoting it" do
      MALFORMED_ITEMS.each do |reference|
        code, stdout, stderr = run_script(path, args, account.merge({"GALAXY_SIGNING_OP_ITEM" => reference}))
        code.should eq(2), reference
        stderr.should eq("#{who}: #{MALFORMED_GUIDANCE}"), reference
        stderr.should_not contain("Example")
        stdout.should_not contain("Example")
      end
    end

    it "#{name} gets past the check when both are set" do
      code, _, stderr = run_script(path, args, account.merge(item))
      code.should eq(1)
      stderr.should_not contain("GALAXY_SIGNING_OP")
    end
  end

  it "bin/package stops at its preflight, past the signing check, once both are set" do
    _, _, stderr = run_script("bin/package", ["--local", "--out", "/nonexistent/dist"], account.merge(item))
    stderr.should eq("bin/package: Galaxy releases are built on Apple Silicon (arm64) only.\n")
  end

  it "bin/package --sign adhoc needs neither variable" do
    code, _, stderr = run_script("bin/package", ["--local", "--sign", "adhoc", "--out", "/nonexistent/dist"],
      {} of String => String)
    code.should eq(1)
    stderr.should eq("bin/package: Galaxy releases are built on Apple Silicon (arm64) only.\n")
  end

  it "sign-app.sh op says to relaunch Galaxy when op isn't signed in, and never signs ad hoc" do
    scratch = Path.new(Dir.tempdir) / "galaxy-signing-spec-op-#{Random.rand(100000)}"
    Dir.mkdir_p(scratch / "Galaxy.app")
    calls = scratch / "calls"
    begin
      code, _, stderr = run_script("bin/lib/sign-app.sh", ["op", (scratch / "Galaxy.app").to_s], account.merge(item), {
        "op" => "echo op >> '#{calls}'\n" \
                "echo '[ERROR] You are not currently signed in. Please run `op signin --help`' >&2\nexit 1",
        "codesign" => "echo codesign >> '#{calls}'",
        "security" => "echo security >> '#{calls}'",
      })
      code.should eq(1)
      stderr.should contain("relaunch Galaxy, then run again")
      File.read(calls).lines.should eq(["op", "op"])
    ensure
      FileUtils.rm_rf(scratch.to_s)
    end
  end

  # A missing bundle stops it before codesign, so nothing is signed.
  it "sign-app.sh adhoc needs neither variable" do
    code, _, stderr = run_script("bin/lib/sign-app.sh", ["adhoc", "/nonexistent/Galaxy.app"], {} of String => String)
    code.should eq(1)
    stderr.should eq("sign-app.sh: no such file: /nonexistent/Galaxy.app\n")
  end
end
