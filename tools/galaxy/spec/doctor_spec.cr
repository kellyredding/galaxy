require "./spec_helper"

describe Galaxy::Doctor do
  describe ".tool_versions" do
    it "reads the tools table from an install manifest" do
      manifest = JSON.parse(%({"version": "0.1.0", "tools": {"galaxy": "0.1.0", "galaxy-ledger": "0.7.1"}}))
      Galaxy::Doctor.tool_versions(manifest).should eq(
        {"galaxy" => "0.1.0", "galaxy-ledger" => "0.7.1"})
    end
  end

  describe ".installed_tool_versions" do
    it "takes the last word of --version, in either output style" do
      dir = Path.new(Dir.tempdir) / "galaxy-doctor-bin-#{Random.rand(100000)}"
      Dir.mkdir_p(dir)
      File.write(dir / "galaxy", "#!/bin/sh\necho 0.1.0\n")
      File.write(dir / "galaxy-ledger", "#!/bin/sh\necho galaxy-ledger 0.7.1\n")
      File.chmod(dir / "galaxy", 0o755)
      File.chmod(dir / "galaxy-ledger", 0o755)
      begin
        Galaxy::Doctor.installed_tool_versions(%w[galaxy galaxy-ledger galaxy-diff], dir).should eq(
          {"galaxy" => "0.1.0", "galaxy-ledger" => "0.7.1", "galaxy-diff" => nil})
      ensure
        FileUtils.rm_rf(dir.to_s)
      end
    end
  end

  describe ".compare_tools" do
    it "passes a match and names a mismatch and a missing tool" do
      findings = Galaxy::Doctor.compare_tools(
        {"galaxy" => "0.1.0", "galaxy-ledger" => "0.7.1", "galaxy-diff" => "0.1.0"},
        {"galaxy" => "0.1.0", "galaxy-ledger" => "0.7.0", "galaxy-diff" => nil} of String => String?,
      )
      findings.map(&.ok).should eq([true, false, false])
      findings[1].text.should contain("0.7.0 installed, 0.7.1 expected")
      findings[2].text.should contain("missing")
    end
  end

  describe ".app_findings" do
    it "flags an app that is a link into a build folder" do
      dir = Path.new(Dir.tempdir) / "galaxy-doctor-app-#{Random.rand(100000)}"
      Dir.mkdir_p(dir)
      link = dir / "Galaxy.app"
      File.symlink("/nonexistent/Galaxy.app", link)
      begin
        findings = Galaxy::Doctor.app_findings(nil, link)
        findings.size.should eq(1)
        findings.first.ok.should be_false
        findings.first.text.should contain("link into a build folder")
      ensure
        FileUtils.rm_rf(dir.to_s)
      end
    end

    it "flags a missing app" do
      missing = Path.new(Dir.tempdir) / "galaxy-no-app-#{Random.rand(100000)}" / "Galaxy.app"
      Galaxy::Doctor.app_findings(nil, missing).first.text.should contain("not installed")
    end
  end

  describe ".registration_findings" do
    app = Path.new("/Users/x/Applications/Galaxy.app")

    it "passes when only the installed app is registered" do
      findings = Galaxy::Doctor.registration_findings([app.to_s], app)
      findings.all?(&.ok).should be_true
    end

    it "names every other registered copy" do
      build = "/src/galaxy/GalaxyApp/build/Build/Products/Debug/Galaxy.app"
      findings = Galaxy::Doctor.registration_findings([app.to_s, build], app)
      findings.count { |f| !f.ok }.should eq(1)
      findings.last.text.should contain(build)
    end

    it "fails when the installed app is not registered" do
      Galaxy::Doctor.registration_findings([] of String, app).first.ok.should be_false
    end
  end

  describe ".backup_finding" do
    today = Time.local(2026, 12, 1, 15, 0, 0)

    it "is fine with a backup from today or two days ago" do
      Galaxy::Doctor.backup_finding(true, ["2026-12-01"], today).ok.should be_true
      Galaxy::Doctor.backup_finding(true, ["2026-11-29"], today).ok.should be_true
    end

    it "fails when the newest backup is older than two days" do
      finding = Galaxy::Doctor.backup_finding(true, ["2026-11-25", "2026-11-26"], today)
      finding.ok.should be_false
      finding.text.should contain("5 days old (2026-11-26)")
    end

    it "fails when there are no backups, ignoring anything that isn't a day folder" do
      Galaxy::Doctor.backup_finding(true, [".DS_Store", "notes"], today).ok.should be_false
    end

    it "says nothing is wrong when backups are turned off" do
      Galaxy::Doctor.backup_finding(false, [] of String, today).ok.should be_true
    end
  end

  describe ".full_disk_access_finding" do
    header = "Timestamp               Ty Process[PID:TID]\n"
    failure = ->(at : String, service : String) {
      "#{at}.840 Df tccd[443:19a5fec7] [com.apple.TCC:access] Failed to match existing code " \
      "requirement for subject com.kellyredding.Galaxy and service #{service}\n" \
      "\tidentifier \"com.kellyredding.Galaxy\" and certificate leaf = H\"00\"\n"
    }

    it "reports a stale grant, at its newest failure, with the fix" do
      log = header +
            failure.call("2026-12-09 14:01:02", "kTCCServiceSystemPolicyAllFiles") +
            failure.call("2026-12-09 14:21:02", "kTCCServiceSystemPolicyAllFiles")
      finding = Galaxy::Doctor.full_disk_access_finding(-> { log.as(String?) })
      finding.ok.should be_false
      finding.unknown.should be_false
      finding.text.should contain("stale")
      finding.text.should contain("2026-12-09 14:21:02")
      finding.text.should contain("Privacy & Security › Full Disk Access")
    end

    it "passes when the log holds no failed match" do
      finding = Galaxy::Doctor.full_disk_access_finding(-> { header.as(String?) })
      finding.ok.should be_true
      finding.unknown.should be_false
      finding.text.should contain("No stale Full Disk Access grant")
    end

    it "ignores another service's failed match" do
      log = header + failure.call("2026-12-09 14:21:02", "kTCCServiceScreenCapture")
      Galaxy::Doctor.full_disk_access_finding(-> { log.as(String?) }).ok.should be_true
    end

    it "says it can't tell, without failing, when the log can't be read" do
      finding = Galaxy::Doctor.full_disk_access_finding(-> { nil.as(String?) })
      finding.ok.should be_true
      finding.unknown.should be_true
      finding.text.should contain("can't tell")
    end
  end
end
