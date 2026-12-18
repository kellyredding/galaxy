require "../spec_helper"

private REPO      = File.expand_path("../../../..", __DIR__)
private REAL_HOME = ENV["HOME"]

# ReleaseKit's words, by Galaxy's variable names.
private ACCOUNT_GUIDANCE = "GALAXY_SIGNING_OP_ACCOUNT is not set. Set it in your shell profile to the 1Password " \
                           "account that holds the signing keys, its sign-in address or account ID:\n" \
                           "  export GALAXY_SIGNING_OP_ACCOUNT='<account>.1password.com'\n"

private def real_keychain_list : String
  output = IO::Memory.new
  Process.run("/usr/bin/security", ["list-keychains", "-d", "user"], env: {"HOME" => REAL_HOME}, output: output)
  output.to_s
end

# Runs a script from bin/ with only the signing variables given and HOME a
# sandbox holding a real login keychain file. This machine's keychain search
# list must be as it was afterwards.
private def run_script(path : String, args : Array(String), signing : Hash(String, String)) : {Int32, String, String}
  fakes = Path.new(Dir.tempdir) / "galaxy-signing-spec-#{Random.rand(100000)}"
  Dir.mkdir_p(fakes / "Library" / "Keychains")
  File.write(fakes / "Library" / "Keychains" / "login.keychain-db", "")
  stdout = IO::Memory.new
  stderr = IO::Memory.new
  env = {"PATH" => "/usr/bin:/bin", "HOME" => fakes.to_s, "TMPDIR" => fakes.to_s}.merge(signing)
  list_before = real_keychain_list
  status = Process.run(File.join(REPO, path), args, env: env, clear_env: true, output: stdout, error: stderr)
  real_keychain_list.should eq(list_before)
  {status.exit_code? || 1, stdout.to_s, stderr.to_s}
ensure
  FileUtils.rm_rf(fakes.to_s) if fakes
end

# ReleaseKit's own specs cover the signing variables' refusals; this holds
# bin/signing-identity to Galaxy's variable names.
describe "the signing scripts" do
  # create refuses first while certificates/release.der pins the identity.
  it "signing-identity exits 2 naming an unset account" do
    code, stdout, stderr = run_script("bin/signing-identity", ["show"], {} of String => String)
    code.should eq(2)
    stderr.should eq("bin/signing-identity: #{ACCOUNT_GUIDANCE}")
    stdout.should be_empty
  end
end
