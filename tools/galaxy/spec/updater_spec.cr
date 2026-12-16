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

    it "outlasts Ctrl-C and QUIT, exiting 130 when the helper ends of the interrupt" do
      with_helper_dir do |dir|
        # The terminal signals galaxy and the helper both: here the helper
        # signals galaxy (this process), then itself.
        write_script(dir / "releasekit-update", "kill -INT $PPID\nkill -QUIT $PPID\nkill -INT $$")
        Galaxy::Updater.run([] of String, dir).should eq(130)
      end
    end
  end
end

def write_script(path : Path, body : String)
  File.write(path, "#!/bin/sh\n#{body}\n")
  File.chmod(path, 0o755)
end

def with_helper_dir(&)
  dir = Path.new(Dir.tempdir) / "galaxy-helper-#{Random.rand(100000)}"
  Dir.mkdir_p(dir)
  begin
    yield Path.new(File.realpath(dir))
  ensure
    FileUtils.rm_rf(dir.to_s)
  end
end
