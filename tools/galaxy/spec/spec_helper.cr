require "file_utils"

ENV["GALAXY_SKIP_CLI"] = "1"

# Use a temporary directory for Galaxy config during tests.
# This prevents specs from reading or writing the real
# ~/.claude/galaxy/config.json.
SPEC_GALAXY_DIR = Path.new(Dir.tempdir) /
                  "galaxy-test-#{Random.rand(100000)}"
ENV["GALAXY_DIR"] = SPEC_GALAXY_DIR.to_s

Dir.mkdir_p(SPEC_GALAXY_DIR)

# A HOME holding nothing, so no claude-persona is found under it. Never
# created, and per run, so specs run side by side never share one.
SPEC_EMPTY_HOME = SPEC_GALAXY_DIR / "empty-home"

# Fixtures are copied into the temp directory and used from there, so nothing
# a run does can rewrite the committed ones.
# Set before requiring galaxy so CLAUDE_PERSONA_DIR picks it up.
SPEC_FIXTURES = SPEC_GALAXY_DIR / "fixtures"
FileUtils.cp_r((Path[__DIR__] / "fixtures").to_s, SPEC_FIXTURES.to_s)
ENV["CLAUDE_PERSONA_DIR"] = SPEC_FIXTURES.to_s

require "spec"
require "../src/galaxy"

def galaxy_binary(path : String = File.expand_path("../build/galaxy", __DIR__)) : String
  raise "The galaxy program isn't built (no #{path}). Run `make dev` first." unless File.exists?(path)
  path
end

STAND_INS = Path.new(File.realpath(SPEC_GALAXY_DIR)) / "stand-ins"

# Every stand-in is a link to this one checked-in script, which runs the file
# beside the link. macOS checks a newly written program at its first start, for
# over a second on a busy Mac; a new link to one it has run isn't checked.
SPEC_STAND_IN = File.join(__DIR__, "fixtures", "stand-in")

# Writing to `path` itself would follow the link into the checked-in script.
def write_stand_in(path : Path, body : String)
  Dir.mkdir_p(path.parent)
  File.write("#{path}.body", "#{START_CHECK}\n#{body}\n")
  File.delete?(path)
  File.symlink(SPEC_STAND_IN, path.to_s)
end

# The stand-in of this name, made once for each spec process. What differs comes
# from its env or args.
def stand_in(name : String, body : String) : String
  path = STAND_INS / name
  write_stand_in(path, body) unless File.symlink?(path)
  path.to_s
end

def with_scratch_home(&)
  with_helper_dir do |home|
    was = ENV["HOME"]?
    ENV["HOME"] = home.to_s
    begin
      yield home
    ensure
      ENV["HOME"] = was
    end
  end
end

# A folder of its own, links resolved, for a program's stand-in
# releasekit-update (write_script), never the installed one.
def with_helper_dir(&)
  dir = Path.new(Dir.tempdir) / "galaxy-helper-#{Random.rand(100000)}"
  Dir.mkdir_p(dir)
  begin
    yield Path.new(File.realpath(dir))
  ensure
    FileUtils.rm_rf(dir.to_s)
  end
end

# Answers --start-check alone, as the real helper does, before BODY runs.
START_CHECK = %(if [ "$#" = 1 ] && [ "$1" = --start-check ]; then\n) +
              %(  echo "releasekit-update starts"\n  exit 0\nfi)

# Callers pass /bin/dash, because on a busy machine /bin/sh can take seconds to
# start; the default stays for the updater's specs.
def write_script(path : Path, body : String, shell : String = "/bin/sh")
  File.write(path, "#!#{shell}\n#{START_CHECK}\n#{body}\n")
  File.chmod(path, 0o755)
end

# Clean up entire test directory after all specs
Spec.after_suite do
  if Dir.exists?(SPEC_GALAXY_DIR)
    FileUtils.rm_rf(SPEC_GALAXY_DIR.to_s)
  end
end
