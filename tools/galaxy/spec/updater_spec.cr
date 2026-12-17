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

    it "exits 128 + N when a signal N ends the helper" do
      with_helper_dir do |dir|
        write_script(dir / "releasekit-update", "kill -TERM $$")
        status = Process.run(Galaxy::Updater::BASH, Galaxy::Updater.forward_args("update", (dir / "galaxy").to_s, [] of String))
        Galaxy::CLI.exit_code_for(status).should eq(128 + Signal::TERM.value)
      end
    end
  end

  describe ".update" do
    it "says ReleaseKit's line and returns 1 when bash can't start" do
      with_helper_dir do |dir|
        error = IO::Memory.new
        Galaxy::Updater.update([] of String, (dir / "galaxy").to_s, error, bash: (dir / "no-bash").to_s).should eq(1)
        error.to_s.should eq(NO_BASH)
      end
    end
  end

  describe ".doctor" do
    it "runs the helper beside the program with --doctor alone and returns its status" do
      with_helper_dir do |dir|
        write_script(dir / "releasekit-update", %(echo "helper $*"\nexit 3))
        output = IO::Memory.new
        Galaxy::Updater.doctor((dir / "galaxy").to_s, output, IO::Memory.new).should eq(3)
        output.to_s.should eq("helper --doctor\n")
      end
    end

    it "returns 128 + N when a signal N ends the helper" do
      with_helper_dir do |dir|
        write_script(dir / "releasekit-update", "kill -TERM $$")
        Galaxy::Updater.doctor((dir / "galaxy").to_s, IO::Memory.new, IO::Memory.new).should eq(128 + Signal::TERM.value)
      end
    end

    it "says ReleaseKit's line and returns 1 when bash can't start" do
      with_helper_dir do |dir|
        error = IO::Memory.new
        Galaxy::Updater.doctor((dir / "galaxy").to_s, IO::Memory.new, error, bash: (dir / "no-bash").to_s).should eq(1)
        error.to_s.should eq(NO_BASH)
      end
    end
  end
end
