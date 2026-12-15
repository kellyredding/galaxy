require "./spec_helper"

describe Galaxy::Updater do
  describe ".helper_path" do
    it "finds the helper beside the executable" do
      with_helper_dir do |dir|
        write_script(dir / "bin" / "releasekit-update", "exit 0")
        Galaxy::Updater.helper_path((dir / "bin" / "galaxy").to_s, dir / "elsewhere")
          .should eq(dir / "bin" / "releasekit-update")
      end
    end

    it "falls back to the installed bin folder" do
      with_helper_dir do |dir|
        write_script(dir / "installed" / "releasekit-update", "exit 0")
        Galaxy::Updater.helper_path((dir / "build" / "galaxy").to_s, dir / "installed")
          .should eq(dir / "installed" / "releasekit-update")
      end
    end

    it "is nil when neither place has an executable helper" do
      with_helper_dir do |dir|
        File.write(dir / "bin" / "releasekit-update", "#!/bin/sh\n")
        Galaxy::Updater.helper_path((dir / "bin" / "galaxy").to_s, dir / "installed").should be_nil
      end
    end
  end

  describe ".run" do
    it "passes every word to the helper as given and exits with its status" do
      with_helper_dir do |dir|
        helper = dir / "bin" / "releasekit-update"
        write_script(helper, %(printf '%s\\n' "$@" > '#{dir}/words'\nexit 5))

        words = ["--local", "/tmp/my checkout", "preview", "--version", "v1.2.3"]
        Galaxy::Updater.run(words, helper).should eq(5)
        File.read(dir / "words").should eq(words.join("\n") + "\n")
      end
    end

    it "passes on the helper's usage error, 2" do
      with_helper_dir do |dir|
        helper = dir / "bin" / "releasekit-update"
        write_script(helper, "exit 2")
        Galaxy::Updater.run(["--everything"], helper).should eq(2)
      end
    end

    it "reports a helper killed by a signal as 128 + the signal" do
      with_helper_dir do |dir|
        helper = dir / "bin" / "releasekit-update"
        write_script(helper, "kill -TERM $$")
        Galaxy::Updater.run([] of String, helper).should eq(143)
      end
    end

    it "refuses with 1 when there is no helper" do
      Galaxy::Updater.run([] of String, nil).should eq(1)
    end
  end

  describe "galaxy update (the dev binary, with a stand-in helper)" do
    it "runs the installed helper with the words after update" do
      pending!("Binary not built") unless File.exists?(UPDATE_BINARY)
      with_installed_helper(%(echo "helper $*"\nexit 7)) do |env|
        code, stdout, stderr = run_update(["--version", "v0.2.0", "preview"], env)
        stdout.should eq("helper --version v0.2.0 preview\n")
        stderr.should be_empty
        code.should eq(7)
      end
    end

    it "refuses in one line, running nothing, when no helper is installed" do
      pending!("Binary not built") unless File.exists?(UPDATE_BINARY)
      with_installed_helper(nil) do |env|
        code, stdout, stderr = run_update(["force"], env)
        code.should eq(1)
        stdout.should be_empty
        stderr.lines.size.should eq(1)
        stderr.should contain("Error: galaxy update runs releasekit-update, which isn't beside galaxy or in #{env["GALAXY_DIR"]}/bin")
        stderr.should contain("curl -fsSL #{Galaxy::INSTALL_SCRIPT_URL} | bash")
      end
    end
  end
end

UPDATE_BINARY = File.expand_path(File.join(__DIR__, "../build/galaxy"))

def run_update(args : Array(String), env : Hash(String, String)) : {Int32, String, String}
  stdout = IO::Memory.new
  stderr = IO::Memory.new
  status = Process.run(UPDATE_BINARY, ["update"] + args,
    output: stdout, error: stderr, env: env, clear_env: true)
  {Galaxy::CLI.exit_code_for(status), stdout.to_s, stderr.to_s}
end

def write_script(path : Path, body : String)
  File.write(path, "#!/bin/sh\n#{body}\n")
  File.chmod(path, 0o755)
end

def with_helper_dir(&)
  dir = Path.new(Dir.tempdir) / "galaxy-helper-#{Random.rand(100000)}"
  Dir.mkdir_p(dir / "bin")
  Dir.mkdir_p(dir / "installed")
  begin
    yield dir
  ensure
    FileUtils.rm_rf(dir.to_s)
  end
end
