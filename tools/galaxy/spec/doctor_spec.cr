require "./spec_helper"

# Stand-in helpers only: the real releasekit-update --doctor unregisters Xcode
# builds' Launch Services copies.
describe Galaxy::Doctor do
  describe ".run" do
    fine = -> { [Galaxy::Doctor::Finding.new(true, "Newest backup: 2026-12-01")] }
    stale = -> { [Galaxy::Doctor::Finding.new(false, "No backups yet.")] }

    it "runs the helper beside it with --doctor alone, then its own checks" do
      with_helper_dir do |dir|
        write_script(dir / "releasekit-update", %(echo "helper $*"))
        output = IO::Memory.new
        Galaxy::Doctor.run(dir, output, IO::Memory.new, fine).should eq(0)
        output.to_s.should eq("helper --doctor\n\nok   Newest backup: 2026-12-01\n")
      end
    end

    it "fails when the helper finds the install off" do
      with_helper_dir do |dir|
        write_script(dir / "releasekit-update", "exit 1")
        Galaxy::Doctor.run(dir, IO::Memory.new, IO::Memory.new, fine).should eq(1)
      end
    end

    it "fails when one of its own checks is off" do
      with_helper_dir do |dir|
        write_script(dir / "releasekit-update", "exit 0")
        output = IO::Memory.new
        Galaxy::Doctor.run(dir, output, IO::Memory.new, stale).should eq(1)
        output.to_s.should contain("off  No backups yet.")
      end
    end

    it "says ReleaseKit's doctor line when there is no helper beside it, then its own checks" do
      with_helper_dir do |dir|
        output = IO::Memory.new
        error = IO::Memory.new
        Galaxy::Doctor.run(dir, output, error, fine).should eq(1)
        error.to_s.should eq(
          "Error: there's no releasekit-update in #{dir}, so this copy of Galaxy can't check its install; " \
          "run the installed copy's doctor, or install Galaxy again.\n")
        output.to_s.should contain("ok   Newest backup")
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
