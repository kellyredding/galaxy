require "../spec_helper"

private INSTALL = File.expand_path("../../../../install.sh", __DIR__)

# An archive as bin/package writes it, with a stand-in `galaxy` whose doctor
# finds a problem, installed into a home of its own with nothing registered. A
# stand-in codesign and shasum on PATH vouch for the empty app bundle and its
# certificate, since install.sh refuses one the release identity didn't sign.
private def sandboxed_install : {Process::Status, String, String}
  dir = Path.new(Dir.tempdir) / "galaxy-install-spec-#{Random.rand(100000)}"
  pkg = dir / "work" / "galaxy"
  fakes = dir / "fakes"
  home = dir / "home"
  [pkg / "bin", pkg / "Galaxy.app" / "Contents", fakes, home].each { |d| Dir.mkdir_p(d) }

  File.write(pkg / "bin" / "galaxy", "#!/bin/sh\necho \"doctor ran with: $*\"\necho '1 problem.'\nexit 1\n")
  File.chmod(pkg / "bin" / "galaxy", 0o755)
  File.write(pkg / "manifest.json", %({\n  "version": "0.0.0",\n  "commit": "abc123def456",\n  "dirty": false,\n) +
                                    %(  "built_at": "2030-01-01T00:00:00Z",\n  "signing": "op",\n) +
                                    %(  "archs": "arm64 x86_64",\n  "min_macos": "15.0",\n) +
                                    %(  "tools": {\n    "galaxy": "0.0.0"\n  }\n}\n))
  File.write(fakes / "codesign",
    "#!/bin/sh\ncase \"$2\" in --extract-certificates=*) echo cert > \"${2#--extract-certificates=}0\" ;; esac\n" \
    "printf 'Executable=x\\nAuthority=Galaxy Release Signing\\nTeamIdentifier=not set\\n' >&2\n")
  pin = File.read(INSTALL)[/^IDENTITY_SHA1="([0-9A-F]{40})"$/m, 1]
  File.write(fakes / "shasum", "#!/bin/sh\necho '#{pin.downcase}  x'\n")
  {"codesign", "shasum"}.each { |name| File.chmod(fakes / name, 0o755) }

  archive = dir / "galaxy-darwin.tar.gz"
  Process.run("tar", ["-czf", archive.to_s, "-C", (dir / "work").to_s, "galaxy"]).success?.should be_true

  stdout = IO::Memory.new
  stderr = IO::Memory.new
  env = {"PATH" => "#{fakes}:/usr/bin:/bin", "HOME" => home.to_s}
  status = Process.run("bash", [INSTALL, "--from", archive.to_s, "--no-register"],
    env: env, clear_env: true, output: stdout, error: stderr)
  {status, stdout.to_s, stderr.to_s}
ensure
  FileUtils.rm_rf(dir.to_s) if dir
end

describe "install.sh" do
  it "ends with what galaxy doctor finds, and finishes the install whatever it finds" do
    status, stdout, stderr = sandboxed_install
    raise "install.sh failed: #{stderr}" unless status.success?
    installed = stdout.index!("is installed.")
    doctor = stdout.index!("\ngalaxy doctor\ndoctor ran with: doctor\n")
    doctor.should be > installed
    stdout.lines.last.should eq("1 problem.")
  end
end
