require "./spec_helper"

# Starts now, but reaches the timeline binary only once `gate` exists, as a
# hook's detached recorder can on a busy machine.
private def start_slow_recorder(gate : Path, name : String) : Process
  script = %(until [ -e "$1" ]; do sleep 0.02; done; exec "$GALAXY_TIMELINE_BIN" record "$2")
  Process.new("/bin/dash", ["-c", script, "dash", gate.to_s, name], env: binary_env)
end

describe "with_recorded_timeline" do
  it "logs what its own block records, and nothing an earlier example left running" do
    with_transcript_dir do |dir|
      gate = dir / "go"
      slow = [start_slow_recorder(gate, "left-by-an-unrecorded-example")]
      begin
        with_recorded_timeline { |_| slow << start_slow_recorder(gate, "left-by-a-recorded-example") }

        with_recorded_timeline do |log|
          slow << start_slow_recorder(gate, "own")
          File.write(gate, "")
          slow.each(&.wait.success?.should(be_true))

          File.read(log).lines.reject(&.empty?).should eq(["record own"])
        end
      ensure
        slow.each { |process| process.signal(Signal::KILL) rescue nil }
      end
    end
  end
end
