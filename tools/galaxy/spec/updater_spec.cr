require "./spec_helper"

# Galaxy's own call into the helper. What every app's update must do, run
# against the built program, is ReleaseKit's forwarder test (make
# forwarder-test).
describe Galaxy::Updater do
  describe ".run" do
    it "runs the helper beside it with the words as given and exits with its status" do
      with_helper_dir do |dir|
        write_script(dir / "releasekit-update", %(printf '%s\\n' "$@" > '#{dir}/words'\nexit 5))

        words = ["--local", "/tmp/my checkout", "", "preview"]
        Galaxy::Updater.run(words, dir).should eq(5)
        File.read(dir / "words").should eq(words.join("\n") + "\n")
      end
    end

    it "says ReleaseKit's line, exiting 1, when there is no helper beside it" do
      with_helper_dir do |dir|
        error = IO::Memory.new
        Galaxy::Updater.run(["force"], dir, error).should eq(1)
        error.to_s.should eq(
          "Error: there's no releasekit-update in #{dir}, so this copy of Galaxy can't update itself; " \
          "run the installed copy's update, or install Galaxy again.\n")
      end
    end

    it "says ReleaseKit's first line for a link to nothing" do
      with_helper_dir do |dir|
        File.symlink(dir / "gone", dir / "releasekit-update")
        error = IO::Memory.new
        Galaxy::Updater.run([] of String, dir, error).should eq(1)
        error.to_s.should start_with("Error: there's no releasekit-update in #{dir}, ")
      end
    end

    # Crystal's Process.run would run a file that isn't a program through a shell.
    it "says ReleaseKit's second line, exiting 1 and running nothing, for a helper that can't be run" do
      with_helper_dir do |dir|
        helper = dir / "releasekit-update"
        {"isn't executable" => {"#!/bin/sh\ntouch '#{dir}/ran'\n", 0o644},
         "isn't a program"  => {"touch '#{dir}/ran'\n", 0o755}}.each do |what, (body, mode)|
          File.write(helper, body)
          File.chmod(helper, mode)
          error = IO::Memory.new
          Galaxy::Updater.run([] of String, dir, error).should eq(1), what
          error.to_s.should eq(
            "Error: #{helper} is there but can't be run, so this copy of Galaxy can't update itself; " \
            "install Galaxy again.\n"), what
          File.exists?(dir / "ran").should be_false, what
        end
      end
    end

    it "runs a Mach-O helper" do
      with_helper_dir do |dir|
        File.copy("/usr/bin/true", dir / "releasekit-update")
        File.chmod(dir / "releasekit-update", 0o755)
        Galaxy::Updater.run([] of String, dir).should eq(0)
      end
    end

    it "outlasts Ctrl-C and QUIT, exiting 130 when the helper ends of the interrupt" do
      with_helper_dir do |dir|
        # The terminal signals galaxy and the helper both: here the helper
        # signals galaxy (this process), then itself.
        write_script(dir / "releasekit-update", "kill -INT $PPID\nkill -QUIT $PPID\nkill -INT $$")
        Galaxy::Updater.run([] of String, dir).should eq(130)
      end
    end

    it "outlasts a hang-up and TERM, exiting 128 + N when the helper ends of one" do
      with_helper_dir do |dir|
        {"HUP" => 129, "TERM" => 143}.each do |signal, status|
          write_script(dir / "releasekit-update", "kill -HUP $PPID\nkill -TERM $PPID\nkill -#{signal} $$")
          Galaxy::Updater.run([] of String, dir).should eq(status), signal
        end
      end
    end
  end
end
