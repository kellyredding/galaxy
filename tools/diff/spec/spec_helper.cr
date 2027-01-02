require "spec"
require "file_utils"
require "compress/zlib"
require "digest/sha1"

# Use an isolated ~/.claude-equivalent directory for tests
# so skills install/uninstall doesn't touch the real user
# config. The path must contain ".claude/galaxy" for
# SkillsManager.galaxy_symlink? to recognize our symlinks
# as Galaxy-managed (GALAXY_MARKER = ".claude/galaxy").
SPEC_CLAUDE_CONFIG_DIR = Path.new(Dir.tempdir) /
                         "galaxy-diff-test-#{Random.rand(100000)}" /
                         ".claude"
SPEC_GALAXY_DIR = SPEC_CLAUDE_CONFIG_DIR / "galaxy"

# Set env vars BEFORE requiring the module so the
# module-level constants resolve to the test paths.
ENV["GALAXY_CLAUDE_CONFIG_DIR"] = SPEC_CLAUDE_CONFIG_DIR.to_s
ENV["GALAXY_DIR"] = SPEC_GALAXY_DIR.to_s

Dir.mkdir_p(SPEC_CLAUDE_CONFIG_DIR)
Dir.mkdir_p(SPEC_GALAXY_DIR)

# git, here and in every program these specs start, reads no settings but those
# of the repository it is in.
ENV["HOME"] = (SPEC_CLAUDE_CONFIG_DIR / "home").to_s
ENV["GIT_CONFIG_NOSYSTEM"] = "1"
%w[GIT_CONFIG_GLOBAL GIT_CONFIG_PARAMETERS GIT_CONFIG_COUNT XDG_CONFIG_HOME
  GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_OBJECT_DIRECTORY GIT_COMMON_DIR].each { |name| ENV.delete(name) }

# Skip CLI auto-run when loading module for specs.
ENV["GALAXY_DIFF_SKIP_CLI"] = "1"

require "../src/galaxy_diff"

# Helper for running the built binary in integration specs.
# __DIR__ is the spec/ directory, so we go up one level to
# find build/.
BINARY_PATH = Path[__DIR__].parent / "build" / "galaxy-diff"

def run_binary(
  args : Array(String) = [] of String,
  chdir : String? = nil,
  extra_env : Hash(String, String) = {} of String => String,
) : NamedTuple(output: String, error: String, status: Int32)
  unless File.exists?(BINARY_PATH)
    raise "Binary not found at #{BINARY_PATH}. Run 'make dev' first."
  end

  # Unset skip cli if it was set.
  ENV.delete("GALAXY_DIFF_SKIP_CLI")

  base_env = {
    "GALAXY_CLAUDE_CONFIG_DIR" => SPEC_CLAUDE_CONFIG_DIR.to_s,
    "GALAXY_DIR"               => SPEC_GALAXY_DIR.to_s,
    "HOME"                     => ENV["HOME"],
    "PATH"                     => ENV["PATH"],
  }
  merged_env = base_env.merge(extra_env)

  process = Process.new(
    BINARY_PATH.to_s,
    args: args,
    chdir: chdir,
    input: Process::Redirect::Close,
    output: Process::Redirect::Pipe,
    error: Process::Redirect::Pipe,
    env: merged_env,
  )

  output_content = process.output.gets_to_end
  error_content = process.error.gets_to_end
  status = process.wait

  {
    output: output_content,
    error:  error_content,
    status: status.exit_code,
  }
end

lib LibC
  fun dup(fd : Int) : Int
end

# What a command writes when run inside the spec process. Only for one that
# returns, as an `exit` in it ends the specs.
def run_here(args : Array(String)) : String
  output = File.tempfile("galaxy-diff-spec-output")
  STDOUT.flush
  own_stdout = IO::FileDescriptor.new(LibC.dup(STDOUT.fd))
  begin
    STDOUT.reopen(output)
    GalaxyDiff::CLI.run(args.dup)
    STDOUT.flush
    File.read(output.path)
  ensure
    STDOUT.reopen(own_stdout)
    {own_stdout, output}.each(&.close)
    File.delete?(output.path)
  end
end

# A git repository written by hand, so that setting one up starts no program.
# Each file is named by its path and holds the String's bytes.
module SpecRepo
  extend self

  def init(repo : String, origin : String? = nil)
    Dir.mkdir_p(File.join(repo, ".git/objects"))
    Dir.mkdir_p(File.join(repo, ".git/refs/heads"))
    File.write(File.join(repo, ".git/HEAD"), "ref: refs/heads/main\n")
    config = "[core]\n\trepositoryformatversion = 0\n\tfilemode = true\n\tbare = false\n"
    config += %([remote "origin"]\n\turl = #{origin}\n) if origin
    File.write(File.join(repo, ".git/config"), config)
  end

  # `files` written out, staged and committed to `main` as its whole tree.
  def commit(repo : String, files : Hash(String, String))
    files.each do |path, content|
      Dir.mkdir_p(File.dirname(File.join(repo, path)))
      File.write(File.join(repo, path), content)
    end
    main = File.join(repo, ".git/refs/heads/main")
    parent = File.exists?(main) ? File.read(main).strip : nil
    text = String.build do |commit|
      commit << "tree " << tree(repo, files).hexstring << '\n'
      commit << "parent " << parent << '\n' if parent
      commit << "author t <t@t.com> 1700000000 +0000\n"
      commit << "committer t <t@t.com> 1700000000 +0000\n\nc\n"
    end
    File.write(main, object(repo, "commit", text.to_slice).hexstring + "\n")
    stage(repo, files)
  end

  # Makes the index hold exactly `files`, leaving the working tree alone. Its
  # file times and inodes are zero, so git compares each file's content.
  def stage(repo : String, files : Hash(String, String))
    index = IO::Memory.new
    index << "DIRC"
    number(index, 2)
    number(index, files.size)
    files.keys.sort!.each do |path|
      start = index.pos
      6.times { number(index, 0) }
      number(index, 0o100644)
      2.times { number(index, 0) }
      number(index, files[path].bytesize)
      index.write(object(repo, "blob", files[path].to_slice))
      index.write_bytes(path.bytesize.to_u16, IO::ByteFormat::BigEndian)
      index << path
      (8 - (index.pos - start) % 8).times { index.write_byte(0_u8) }
    end
    index.write(Digest::SHA1.digest(index.to_slice))
    File.write(File.join(repo, ".git/index"), index.to_slice)
  end

  private def number(io : IO, value : Int32)
    io.write_bytes(value.to_u32, IO::ByteFormat::BigEndian)
  end

  private def tree(repo : String, files : Hash(String, String)) : Bytes
    folders = {} of String => Hash(String, String)
    # git sorts a folder as though its name ended in "/".
    entries = [] of {String, String, Bytes}
    files.each do |path, content|
      name, _, rest = path.partition('/')
      if rest.empty?
        entries << {name, "100644 #{name}", object(repo, "blob", content.to_slice)}
      else
        (folders[name] ||= {} of String => String)[rest] = content
      end
    end
    folders.each { |name, inner| entries << {"#{name}/", "40000 #{name}", tree(repo, inner)} }

    body = IO::Memory.new
    entries.sort_by!(&.[0]).each do |(_, header, sha)|
      body << header << '\0'
      body.write(sha)
    end
    object(repo, "tree", body.to_slice)
  end

  private def object(repo : String, type : String, body : Bytes) : Bytes
    data = IO::Memory.new
    data << type << ' ' << body.size << '\0'
    data.write(body)
    sha = Digest::SHA1.digest(data.to_slice)
    hex = sha.hexstring
    folder = File.join(repo, ".git/objects", hex[0, 2])
    Dir.mkdir_p(folder)
    File.open(File.join(folder, hex[2..]), "wb") do |file|
      Compress::Zlib::Writer.open(file) { |zlib| zlib.write(data.to_slice) }
    end
    sha
  end
end

# Yields a repository on `main`, holding one commit of app.rb, and removes it
# afterwards.
def with_temp_repo(origin : String? = nil, &)
  dir = (Path.new(Dir.tempdir) /
         "galaxy-diff-repo-#{Random::Secure.hex(6)}").to_s
  begin
    SpecRepo.init(dir, origin)
    SpecRepo.commit(dir, {"app.rb" => "one\ntwo\n"})
    yield dir
  ensure
    FileUtils.rm_rf(dir)
  end
end

# Shaped like a real binary: NUL bytes early, plus high bytes.
#
# The NULs are load-bearing for what this fixture tests. Git
# calls a file binary when it finds a NUL in the first 8000
# bytes, so without them git reports TEXT and only the
# encoding guard in `DiffCapture` ever fires — meaning the
# parser's own binary detection would go untested end to end
# while the specs still passed. A PNG or a Mach-O has NULs;
# so does this.
def binary_content(size : Int32 = 256, high : Int32 = 0x80) : String
  String.new(Bytes.new(size) { |i| i % 4 == 0 ? 0x00_u8 : (high + (i % 0x40)).to_u8 })
end

# High bytes with NO NUL, so git reports TEXT. Only the
# encoding guard catches this one — the complement to
# `binary_content`.
def invalid_utf8_content(size : Int32 = 256) : String
  String.new(Bytes.new(size) { |i| (0x80 + (i % 0x40)).to_u8 })
end

# git calls this TEXT, yet it still cannot be
# embedded: mostly ASCII, with one NUL past git's 8000-byte
# sniff window. `valid_encoding?` accepts NUL, so only the
# explicit NUL check catches this one.
def late_nul_content : String
  "A" * 9000 + "\0tail\n"
end

# Clean up the test directory after all specs run.
Spec.after_suite do
  FileUtils.rm_rf(SPEC_CLAUDE_CONFIG_DIR.to_s) if Dir.exists?(SPEC_CLAUDE_CONFIG_DIR)
end
