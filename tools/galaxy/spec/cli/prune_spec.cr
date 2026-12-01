require "../spec_helper"

describe "Galaxy::CLI.prune_stale_date_dirs" do
  it "reads a folder's date in local time, as it was named" do
    dir = Path.new(File.tempname("galaxy-prune"))
    begin
      Dir.mkdir_p(dir / "2026-11-28")
      Dir.mkdir_p(dir / "2026-11-26")
      # 2 days 21 hours after the 28th began in Chicago: inside three days
      # there, but past them if the folder's date were read as UTC.
      now = Time.local(2026, 11, 30, 21, 0, 0, location: Time::Location.load("America/Chicago"))

      Galaxy::CLI.prune_stale_date_dirs(dir, 3, now: now)

      Dir.exists?(dir / "2026-11-28").should be_true
      Dir.exists?(dir / "2026-11-26").should be_false
    ensure
      FileUtils.rm_rf(dir.to_s) if dir
    end
  end
end
