module Galaxy
  # Which ledger sessions the calling process could be running in, nearest
  # first, for `galaxy session whoami`. Galaxy picks the first that is one of
  # its open sessions, so a candidate here is a lead to check, not an answer.
  module SelfLocator
    # Far more than any real process tree; stops a cycle in a bad answer.
    MAX_HOPS = 64

    # Each Claude Code process above the caller, then the session id the
    # caller's environment carries. The ledger maps a pid it ever saw, so only
    # a live process that is Claude Code counts: its pid is re-registered to
    # its session every time that session starts or resumes.
    def self.candidates(
      start_pid : Int64,
      env_session_id : String?,
      process : Int64 -> {Int64, String}?,
      resolve : (String, String) -> Int64?,
    ) : Array(Int64)
      found = [] of Int64
      pid = start_pid
      MAX_HOPS.times do
        break if pid <= 1
        info = process.call(pid)
        break unless info
        parent, command = info
        if claude?(command)
          resolve.call("--pid", pid.to_s).try { |id| found << id unless found.includes?(id) }
        end
        pid = parent
      end
      if (env_id = env_session_id) && !env_id.empty?
        resolve.call("--session", env_id).try { |id| found << id unless found.includes?(id) }
      end
      found
    end

    # Claude Code runs as `claude`, or from its versioned binary path.
    def self.claude?(command : String) : Bool
      command == "claude" || command.ends_with?("/claude") || command.includes?("/claude/versions/")
    end

    # The parent and command of a live process, or nil once there is none.
    def self.process_info(pid : Int64) : {Int64, String}?
      output = IO::Memory.new
      status = Process.run("/bin/ps", ["-o", "ppid=,comm=", "-p", pid.to_s],
        output: output, error: Process::Redirect::Close)
      return nil unless status.success?
      line = output.to_s.strip
      parent, _, command = line.partition(/\s+/)
      parent.to_i64?.try { |p| {p, command.strip} }
    rescue File::NotFoundError
      nil
    end

    # The ledger session a pid or session identifier maps to, or nil.
    def self.ledger_lookup(flag : String, value : String) : Int64?
      output = IO::Memory.new
      status = Process.run(LEDGER_BIN.to_s, ["resolve-session", flag, value],
        output: output, error: Process::Redirect::Close)
      status.success? ? output.to_s.strip.to_i64? : nil
    rescue File::NotFoundError
      nil
    end
  end
end
