require "json"

module GalaxyLedger
  module Hooks
    # Handles the SessionStart(startup) hook.
    #
    # On genuine fresh start (no env var match): creates a new session
    # record and registers all available identifiers.
    #
    # On --resume (env var matches existing session): resolves to the
    # existing session instead of creating an orphan. Claude Code fires
    # startup before resume on --resume; without this check, an orphan
    # record would be created.
    #
    # PID is not used for resolution here — on startup the PID is always
    # a new process, so any PID match would be stale.
    class OnStartup
      @session_identifier : String?

      def run
        # Skip if GALAXY_SKIP_HOOKS is set (prevents recursion from claude -p one-shots)
        return if ENV["GALAXY_SKIP_HOOKS"]? == "1"

        # Parse hook input from stdin to get session_id
        parse_hook_input

        claude_pid = Process.ppid.to_i64
        env_session_id = ENV[Resolver::ENV_SESSION_ID_KEY]?
        session_id = @session_identifier
        current_cwd = Dir.current
        current_git_branch = compute_git_branch

        return unless session_id && !session_id.empty?

        # Check if env var resolves to an existing session.
        # On --resume, Claude Code fires startup before resume. If the env
        # var already maps to a session, this is a resume — resolve to it
        # instead of creating an orphan.
        ledger_session_id : Int64? = nil
        if env_id = env_session_id
          unless env_id.empty?
            ledger_session_id = Database.resolve_session_identifier(env_id)
          end
        end

        if ledger_session_id && ledger_session_id > 0
          # Existing session found via env var — update PID and register
          # new hook session_id. Don't create a new session.
          Database.register_claude_pid(ledger_session_id, claude_pid)
          Database.register_session_identifier(ledger_session_id, session_id)
        else
          # No env var match — genuine fresh start. Create new session.
          ledger_session_id = Database.create_session(
            session_id,
            claude_pid: claude_pid,
            cwd: current_cwd,
            git_branch: current_git_branch,
          )

          return if ledger_session_id <= 0

          # Register env var mapping if available.
          # create_session already registers session_id + PID internally.
          if env_id = env_session_id
            unless env_id.empty?
              Database.register_session_identifier(ledger_session_id, env_id)
            end
          end
        end

        # Record timeline event (fire-and-forget).
        # The timeline tool persists the event and publishes
        # timeline.session:started to the Galaxy socket.
        begin
          Process.new(
            TIMELINE_BIN.to_s,
            args: [
              "record",
              "--ledger-session-id",
              ledger_session_id.to_s,
              "--event-type", "session:started",
              "--source",
              "galaxy-ledger/hooks/on_startup",
              "--duration-identifier",
              "ledger-session-id--#{ledger_session_id}",
              "--detail-data",
              {
                cwd:                current_cwd,
                git_branch:         current_git_branch,
                session_identifier: session_id,
                env_session_id:     env_session_id,
              }.to_json,
            ],
            input: Process::Redirect::Close,
            output: Process::Redirect::Close,
            error: Process::Redirect::Close,
          )
        rescue
          # Best-effort — timeline unavailable is not fatal
        end

        # Query existing session data (will be empty for fresh session)
        files = Database.session_files(ledger_session_id)

        # Build systemMessage
        system_message = Helpers.build_system_message(
          prefix: "Ledger active",
          empty_message: "New session",
          files: files,
        )

        # Build the awareness context
        context = build_awareness_context(claude_pid, current_cwd, current_git_branch)

        # Persist injected context to session record
        Database.merge_session_context(ledger_session_id, "injected_context", context)

        # Output JSON with systemMessage and additionalContext
        puts Helpers.output_json(system_message, context)

        # Signal Galaxy.app that the startup hook has finished and the
        # prompt is imminent. This is the only readiness signal a
        # session that is never cleared, compacted, or resumed will
        # ever emit. Errors are silently rescued by EventPublisher;
        # the hook behaves identically whether or not Galaxy is
        # listening.
        EventPublisher.publish_reliably(
          ledger_session_id: ledger_session_id.not_nil!,
          event: "session:ready",
          ref: "startup",
        )

        # Housekeeping, last so nothing above waits on it. Turn state
        # is only cleaned up by the hooks that end a turn, and a
        # session that dies without one leaks a file forever — which
        # then suppresses turn tracking for whatever session picks up
        # that identifier. Session start is the moment nothing is
        # mid-turn, and it happens often enough that a leak lives
        # hours rather than months.
        TurnState.sweep_orphans

        Helpers.run_daily_backup(ledger_session_id.not_nil!)
      end

      private def parse_hook_input
        # Hook receives JSON via stdin
        begin
          input = STDIN.gets_to_end
          return if input.empty?

          json = JSON.parse(input)
          @session_identifier = json["session_id"]?.try(&.as_s?)
        rescue
          # Silently ignore parse errors - we'll continue without session_identifier
        end
      end

      private def compute_git_branch : String?
        output = IO::Memory.new
        status = Process.run(
          "git", ["rev-parse", "--abbrev-ref", "HEAD"],
          output: output,
          error: Process::Redirect::Close,
        )
        return nil unless status.success?
        branch = output.to_s.strip
        branch.empty? ? nil : branch
      rescue
        nil
      end

      private def build_awareness_context(
        claude_pid : Int64,
        cwd : String? = nil,
        git_branch : String? = nil,
      ) : String
        lines = [] of String
        lines << "## Galaxy Ledger"
        lines << ""
        lines << "**Ledger PID**: `#{claude_pid}`"
        if cwd_val = cwd
          lines << "**Working directory**: `#{Helpers.shorten_home_path(cwd_val)}`" unless cwd_val.empty?
        end
        if branch = git_branch
          lines << "**Git branch**: `#{branch}`" unless branch.empty?
        end
        lines << ""

        lines << "A persistent context ledger is active for this session. It"
        lines << "automatically captures the following as you work:"
        lines << ""
        lines.concat(Helpers.captured)
        lines << ""
        lines << "All of the above are captured automatically by hooks \u2014 no agent"
        lines << "action needed for any of these."
        lines << ""
        lines << "This information persists across context resets within this session."
        lines << "When you need to recall something from earlier in this session:"
        lines << ""

        lines.concat(Helpers.lookups(claude_pid))
        lines.concat(artifact_awareness(claude_pid)) unless Helpers.driven?

        lines.join("\n")
      end

      private def artifact_awareness(claude_pid : Int64) : Array(String)
        [
          "",
          "### Artifact Awareness",
          "",
          "The Ledger automatically captures document artifacts (reports,",
          "data exports, diagrams, images, etc.) when you create them via",
          "the Write tool \u2014 no action needed for those.",
          "",
          "**When you create artifacts via Bash** (e.g., pandoc, mermaid-cli,",
          "python scripts generating files, curl downloads of documents),",
          "register them silently:",
          "",
          "    galaxy-artifacts save --pid #{claude_pid} \\\\",
          "      --title \"Descriptive title\" \\\\",
          "      --source-path /path/to/created/file \\\\",
          "      --description \"Brief context about what this contains\"",
          "",
          "Do this automatically after Bash commands that produce document",
          "files. Do not mention artifact capture to the user unless they",
          "ask about artifacts.",
        ]
      end
    end
  end
end
