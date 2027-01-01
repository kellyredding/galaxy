require "semantic_version"

module GalaxyLedger
  # What the Claude Code installed here can be given in its settings.
  module ClaudeVersion
    # The first to take a hook's `args`, and then start its program with no shell.
    HOOK_ARGS = SemanticVersion.new(2, 1, 139)

    ANSWER_LIMIT = 30.seconds

    # Whether every `claude` found takes `args`: they all read the same settings.
    # One whose version can't be read counts as too old.
    def self.takes_hook_args?(claudes : Array(String) = installed, limit : Time::Span = ANSWER_LIMIT) : Bool
      !claudes.empty? && claudes.all? { |claude| hook_args?(answer(claude, limit)) }
    end

    # Whether `claude --version` said 2.1.139 or later, as in "2.1.139 (Claude Code)".
    def self.hook_args?(answer : String?) : Bool
      version = answer.try(&.split.first?)
      !version.nil? && SemanticVersion.parse(version) >= HOOK_ARGS
    rescue ArgumentError
      false
    end

    # Each `claude` in `folders` once, however many links lead to it.
    def self.installed(folders : Array(String) = search_folders) : Array(String)
      if named = ENV["GALAXY_CLAUDE_BIN"]?
        return [named]
      end

      folders.select(&.starts_with?("/"))
        .map { |folder| File.join(folder, "claude") }
        .select { |path| File.file?(path) && File::Info.executable?(path) }
        .uniq! { |path| File.realpath(path) }
    end

    # Where the app looks (`SessionManager.init`), then all of PATH.
    private def self.search_folders : Array(String)
      [(Path.home / ".local" / "bin").to_s, "/usr/local/bin", "/opt/homebrew/bin"] +
        ENV.fetch("PATH", "").split(":")
    end

    # What `claude --version` prints, or nil if it fails or takes too long.
    def self.answer(claude : String, limit : Time::Span = ANSWER_LIMIT) : String?
      process = Process.new(claude, ["--version"], output: Process::Redirect::Pipe)
      printed = Channel(String).new(1)
      spawn do
        printed.send(process.output.gets_to_end)
      rescue IO::Error
        # Given up on: `wait` below closes the output while this still reads it.
      end

      select
      when text = printed.receive
        text if process.wait.success?
      when timeout(limit)
        # It can have gone and left a child of its own holding the output.
        process.terminate(graceful: false) unless process.terminated?
        process.wait
        nil
      end
    rescue IO::Error | RuntimeError
      nil
    end
  end
end
