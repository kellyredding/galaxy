require "./spec_helper"

describe Galaxy::Doctor do
  # Given the helper's status by ReleaseKit's forwarder, once its doctor ended.
  describe ".own_checks" do
    fine = -> { [Galaxy::Doctor::Finding.new(true, "Newest backup: 2026-12-01")] }
    stale = -> { [Galaxy::Doctor::Finding.new(false, "No backups yet.")] }

    it "says each of its own checks after the helper's lines, and passes when all are fine" do
      output = IO::Memory.new
      Galaxy::Doctor.own_checks(0, output, fine).should eq(0)
      output.to_s.should eq("\nok   Newest backup: 2026-12-01\n")
    end

    it "fails when one of its own checks is off" do
      output = IO::Memory.new
      Galaxy::Doctor.own_checks(0, output, stale).should eq(1)
      output.to_s.should contain("off  No backups yet.")
    end

    it "exits with the helper's status when it isn't 0, its own checks run, off or not" do
      [fine, stale].each do |findings|
        output = IO::Memory.new
        Galaxy::Doctor.own_checks(3, output, findings).should eq(3)
        output.to_s.should contain(findings.call.first.text)
      end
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
end
