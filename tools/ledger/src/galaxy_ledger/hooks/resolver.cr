require "json"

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
    # registered against its session.
    #
    # After resolving (or creating), registers mappings for all available
    # inputs so future lookups from any tier succeed.
    module Resolver
      # Environment variable name for the durable session identity
      # set by Claude Persona via Claude Code's settings env mechanism.
      ENV_SESSION_ID_KEY = "CLAUDE_CLI_SESSION_ID"

      # The session-context key OnStartup records an inherited env var under.
      INHERITED_KEY = "inherited_session_id"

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
        ledger_session_id : Int64? = nil
        if env_id = env_session_id
          ledger_session_id = Database.resolve_session_identifier(env_id) unless env_id.empty?
        end

        # 2. PID (Process.ppid), which outranks the env var only for a claude
        # filed apart from the session that env var names.
        pid_session_id = Database.resolve_claude_pid(claude_pid)
        inherited = !ledger_session_id.nil? && !pid_session_id.nil? &&
                    pid_session_id != ledger_session_id &&
                    filed_apart?(pid_session_id, env_session_id)
        ledger_session_id = pid_session_id if inherited || ledger_session_id.nil?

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
            if env_id = env_session_id
              Database.register_session_identifier(lid, env_id) unless env_id.empty? || inherited
            end
            if sid = stdin_session_id
              Database.register_session_identifier(lid, sid) unless sid.empty?
            end
          end
        end

        ledger_session_id
      end

      # Whether OnStartup filed this session apart from the one the env var
      # names. A stale PID's session carries no such note, so it never wins.
      def self.filed_apart?(ledger_session_id : Int64, env_session_id : String?) : Bool
        return false unless env_session_id
        context = Database.get_session_by_id(ledger_session_id).try(&.context)
        return false unless context
        JSON.parse(context)[INHERITED_KEY]?.try(&.as_s?) == env_session_id
      rescue
        false
      end
    end
  end
end
