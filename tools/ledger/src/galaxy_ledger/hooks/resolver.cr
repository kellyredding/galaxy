module GalaxyLedger
  module Hooks
    # Shared session resolution and mapping registration.
    #
    # Resolution order (env var preferred over PID to avoid stale PID
    # collisions from OS PID recycling):
    #   1. CLAUDE_CLI_SESSION_ID env var → resolve_session_identifier
    #   2. PID (Process.ppid) → resolve_claude_pid
    #   3. Hook's stdin session_id → resolve_session_identifier
    #
    # One exception to the order: a claude that OnStartup filed apart because
    # it inherited the env var resolves by its PID, and the env var is never
    # registered against its session. When that note can't be read while the
    # env var names another session, nothing resolves; nor when the PID can't
    # be read, a claude filed apart from the env var's session still runs, and
    # the hook's own id can't say which of the two fired it.
    #
    # After resolving (or creating), registers mappings for all available
    # inputs so future lookups from any tier succeed.
    module Resolver
      # Environment variable name for the durable session identity
      # set by Claude Persona via Claude Code's settings env mechanism.
      ENV_SESSION_ID_KEY = "CLAUDE_CLI_SESSION_ID"

      # The session-context key OnStartup records an inherited env var under.
      INHERITED_KEY = "inherited_session_id"

      # The pause before each retry of a PID read that failed.
      PID_READ_RETRIES = [50.milliseconds, 200.milliseconds]

      # Swappable so specs can fail a read once without breaking the database.
      class_property pid_reader : Proc(Int64, Int64?) = ->(pid : Int64) { Database.lookup_claude_pid(pid) }

      # Resolve to an existing ledger_session_id, optionally creating a new
      # session as a last resort.
      #
      # - create_if_missing: when true, creates a new session if all
      #   resolution tiers fail.
      # - cwd: passed to create_session when creating.
      #
      # Returns nil if nothing resolves and create_if_missing is false.
      def self.resolve_session(
        claude_pid : Int64,
        env_session_id : String? = nil,
        stdin_session_id : String? = nil,
        create_if_missing : Bool = false,
        cwd : String? = nil,
      ) : Int64?
        # 1. Env var (CLAUDE_CLI_SESSION_ID) — durable identity from persona
        env_ledger_session_id : Int64? = nil
        if env_id = env_session_id
          env_ledger_session_id = Database.resolve_session_identifier(env_id) unless env_id.empty?
        end
        ledger_session_id = env_ledger_session_id

        # 2. PID (Process.ppid), which outranks the env var only for a claude
        # filed apart from the session that env var names.
        pid_session_id = begin
          read_claude_pid(claude_pid)
        rescue
          if (lid = ledger_session_id) && (env_id = env_session_id)
            ledger_session_id = without_pid(lid, env_id, stdin_session_id)
            return nil unless ledger_session_id
          end
          nil
        end
        apart = false
        if pid_session_id && pid_session_id != ledger_session_id
          apart = filed_apart?(pid_session_id, env_session_id)
          # Unread, the note can't say whether the pid or the env var is this claude's.
          return nil if apart.nil? && ledger_session_id
          ledger_session_id = pid_session_id if apart || ledger_session_id.nil?
        end

        # 3. Hook session_id
        unless ledger_session_id
          if sid = stdin_session_id
            ledger_session_id = Database.resolve_session_identifier(sid) unless sid.empty?
          end
        end

        # 4. Create if requested
        if create_if_missing && !ledger_session_id
          current_session_id = stdin_session_id
          if current_session_id && !current_session_id.empty?
            ledger_session_id = Database.create_session(
              current_session_id,
              claude_pid: claude_pid,
              cwd: cwd,
            )
          end
        end

        # Register all available mappings.
        # create_session already registers the hook session_id and PID internally;
        # the subsequent register_* calls are harmless (INSERT OR IGNORE/REPLACE).
        # The env var registration is the net-new mapping create_session doesn't know about.
        if lid = ledger_session_id
          if lid > 0
            Database.register_claude_pid(lid, claude_pid)
            if (env_id = env_session_id) && !env_id.empty? && lid != env_ledger_session_id
              # Never against a session filed apart from the one it names.
              noted = lid == pid_session_id ? apart : filed_apart?(lid, env_id)
              Database.register_session_identifier(lid, env_id) if noted == false
            end
            if sid = stdin_session_id
              Database.register_session_identifier(lid, sid) unless sid.empty?
            end
          end
        end

        ledger_session_id
      end

      # Whether OnStartup filed this session apart from the one the env var
      # names, or nil when its note can't be read. A stale PID's session
      # carries no such note, so it never wins.
      def self.filed_apart?(ledger_session_id : Int64, env_session_id : String?) : Bool?
        return false if env_session_id.nil? || env_session_id.empty?
        Database.session_context_value(ledger_session_id, INHERITED_KEY) == env_session_id
      rescue
        nil
      end

      # Whether no session was filed apart from the one the env var names, so
      # the env var can mean only that one. False when that can't be read.
      def self.nothing_filed_apart?(env_session_id : String) : Bool
        !Database.session_context_holds?(INHERITED_KEY, env_session_id)
      rescue
        false
      end

      # Whether no claude filed apart from the env var's session still runs, so
      # a hook can only be that session's. True when that can't be read, as it
      # was before any claude was filed apart.
      def self.nothing_running_apart?(env_session_id : String) : Bool
        Database.context_claude_pids(INHERITED_KEY, env_session_id)
          .none? { |pid| TurnState.claude_process?(pid) }
      rescue
        true
      end

      # Each attempt may also wait out the database's busy timeout, so the
      # retries stay few.
      private def self.read_claude_pid(claude_pid : Int64) : Int64?
        PID_READ_RETRIES.each do |pause|
          begin
            return pid_reader.call(claude_pid)
          rescue
            sleep pause
          end
        end
        pid_reader.call(claude_pid)
      end

      # The session of a hook whose PID couldn't be read: the env var's, unless
      # a claude filed apart from it still runs, when only the hook's own id can
      # say which of them fired it. Nil when that can't either.
      private def self.without_pid(
        env_ledger_session_id : Int64,
        env_session_id : String,
        stdin_session_id : String?,
      ) : Int64?
        if (sid = stdin_session_id) && !sid.empty?
          return env_ledger_session_id if sid == env_session_id
          own = Database.lookup_session_identifier(sid)
          return env_ledger_session_id if own == env_ledger_session_id
          if own
            apart = filed_apart?(own, env_session_id)
            return nil if apart.nil?
            return own if apart
          end
        end
        nothing_running_apart?(env_session_id) ? env_ledger_session_id : nil
      rescue
        nil
      end
    end
  end
end
