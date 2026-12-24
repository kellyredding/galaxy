require "./spec_helper"

private VENDORED_FORWARD = File.expand_path("../../../vendor/ReleaseKit/scripts/update-forward.sh", __DIR__)
private NO_BASH          = "Error: /bin/bash can't be started, so this copy of Galaxy can't update itself or check its install.\n"

# Galaxy's hand-off alone: what the forwarder does is held to the built
# program by ReleaseKit's forwarder test (make forwarder-test).
describe Galaxy::Updater do
  describe ".forward_args" do
    it "gives bash the vendored forwarder, the command, Galaxy's name, the program and the words as given" do
      words = ["--local", "/tmp/my checkout", "", "preview"]
      Galaxy::Updater.forward_args("update", "/x/galaxy", words).should eq(
        ["-c", File.read(VENDORED_FORWARD), "releasekit-forward", "update", "Galaxy", "/x/galaxy"] + words)
    end

    it "puts the doctor's entry back into Galaxy after doctor, ahead of Galaxy's name, and its words last" do
      Galaxy::Updater.forward_args("doctor", "/x/galaxy", ["--json"], own_checks: "doctor-own-checks").should eq(
        ["-c", File.read(VENDORED_FORWARD), "releasekit-forward", "doctor", "--own-checks", "doctor-own-checks", "Galaxy", "/x/galaxy", "--json"])
    end
  end

  # The update execs bash, so its status is bash's: run here as a child.
  describe "the update's hand-off" do
    it "runs the helper beside the program with the words as given and exits with its status" do
      with_helper_dir do |dir|
        write_script(dir / "releasekit-update", %(printf '%s\\n' "$@" > '#{dir}/words'\nexit 5))
        words = ["--local", "/tmp/my checkout", "", "preview"]
        status = Process.run(Galaxy::Updater::BASH, Galaxy::Updater.forward_args("update", (dir / "galaxy").to_s, words))
        Galaxy::CLI.exit_code_for(status).should eq(5)
        File.read(dir / "words").should eq(words.join("\n") + "\n")
      end
    end
  end

  # Its SIGPIPE reset comes just before the exec, so only the built program
  # shows it, held there by the forwarder test's check 2.
  describe ".update" do
    it "says ReleaseKit's line and returns 1 when bash can't start" do
      with_helper_dir do |dir|
        error = IO::Memory.new
        begin
          Galaxy::Updater.update([] of String, (dir / "galaxy").to_s, error, bash: (dir / "no-bash").to_s).should eq(1)
        ensure
          Signal::PIPE.ignore
        end
        error.to_s.should eq(NO_BASH)
      end
    end
  end

  # Execs bash as the update does, so only the built program shows the rest,
  # held there by the forwarder test's checks 4 and 6 to 8.
  describe ".doctor" do
    it "says ReleaseKit's line and returns 1 when bash can't start" do
      with_helper_dir do |dir|
        error = IO::Memory.new
        begin
          Galaxy::Updater.doctor([] of String, (dir / "galaxy").to_s, error, bash: (dir / "no-bash").to_s).should eq(1)
        ensure
          Signal::PIPE.ignore
        end
        error.to_s.should eq(NO_BASH)
      end
    end
  end
end
