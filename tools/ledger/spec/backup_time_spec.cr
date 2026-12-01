require "./spec_helper"

describe "GalaxyLedger::CLI.backup_time" do
  it "shows a UTC modification time as the clock time in the given zone" do
    made = Time.utc(2026, 12, 1, 19, 45)
    GalaxyLedger::CLI.backup_time(made, Time::Location.load("America/Chicago")).should eq("1:45 pm")
  end
end
