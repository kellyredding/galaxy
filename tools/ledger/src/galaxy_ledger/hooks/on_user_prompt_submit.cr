require "json"
require "uuid"

module GalaxyLedger
  module Hooks
    # Handles the UserPromptSubmit hook — RESOLVE MODE
    # - Resolves session by Claude Code PID
    # - Publishes socket-only turn:initiated for task
    #   notifications (no timeline record, no TurnState)
    # - Records turn:initiated timeline event and writes
    #   TurnState for ALL user prompts (including short)
    # - Persists initial message and spawns extraction
    #   only for prompts >= 10 chars
    # - Async, non-blocking
    class OnUserPromptSubmit
      @stdin_session_identifier : String?
      @prompt : String?

      def run
        # Skip if GALAXY_SKIP_HOOKS is set (prevents
        # recursion from extraction subprocesses)
        return if ENV["GALAXY_SKIP_HOOKS"]? == "1"

        # Parse hook input from stdin
        parse_hook_input

        prompt = @prompt
        return unless prompt
        return if prompt.strip.empty?

        # Resolve session (needed for all paths).
        # No creation — bail if nothing resolves.
        claude_pid = Process.ppid.to_i64
        env_session_id = ENV[Resolver::ENV_SESSION_ID_KEY]?

        ledger_session_id = Resolver.resolve_session(
          claude_pid: claude_pid,
          env_session_id: env_session_id,
          stdin_session_id: @stdin_session_identifier,
        )
        return unless ledger_session_id

        is_task_notification =
          prompt.starts_with?("<task-notification>")

        # Get current session_identifier for extraction
        # subprocess --session flag
        session_record = Database.get_session_by_id(
          ledger_session_id,
        )
        current_sid = session_record
          .try(&.current_session_identifier) ||
                      @stdin_session_identifier
        return unless current_sid

        # Record turn:initiated timeline event and write
        # TurnState file for ALL user prompts (no size
        # filter, including task-notifications). The
        # timeline record also publishes to the socket as
        # timeline.turn:initiated.
        #
        # Task-notifications use a distinct source so the
        # timeline view can distinguish agent-response
        # turns from user-authored turns. The TurnState
        # guard inside record_turn_initiated still skips
        # recording when a turn is already in progress
        # (prevents overwriting an active user turn's
        # initiated_at when a fast background agent
        # completes mid-turn).
        turn_source = if is_task_notification
                        "galaxy-ledger/task-notification"
                      else
                        "galaxy-ledger"
                      end

        record_turn_initiated(
          ledger_session_id,
          current_sid,
          prompt,
          source: turn_source,
        )

        # Task-notifications are auto-injected agent results,
        # not user-authored prompts. Skip extraction +
        # initial-message persistence (which interpret the
        # prompt as something the user wrote).
        return if is_task_notification

        # Short prompts: skip extraction + persistence.
        # Turn tracking above still runs — Galaxy needs
        # the turn:initiated signal for short answers
        # like "yes", "ok", "continue".
        return if prompt.strip.size < 10

        # Persist the initial message to session context
        # (write_once so only the first prompt is stored)
        Database.merge_session_context(
          ledger_session_id,
          "initial_message",
          prompt,
          write_once: true,
        )

        return unless Config.load.extraction.enabled

        # Spawn async extraction for user directions.
        # NOTE: extraction subprocesses use --session
        # (not --pid) because their PPID is the hook
        # process, not Claude Code.
        spawn_extraction_async(current_sid, prompt)
      end

      private def record_turn_initiated(
        ledger_session_id : Int64,
        current_sid : String,
        prompt : String,
        source : String = "galaxy-ledger",
      )
        stdin_sid = @stdin_session_identifier
        return unless stdin_sid

        # Filter: session_id must match the ledger's
        # current session identifier (skip extraction
        # sub-sessions)
        return unless stdin_sid == current_sid

        # Set aside rather than dropped when a turn is
        # already in progress.
        #
        # A follow-up typed while Claude works usually
        # belongs to the running turn, which is why no
        # event is recorded here — opening one would
        # orphan the original turn:initiated. But Claude
        # Code queues the message and never fires this
        # hook again when it dequeues, so discarding the
        # prompt is what leaves the turn it becomes with
        # no beginning and no text. Whichever path opens
        # the next turn claims it.
        if TurnState.exists?(stdin_sid)
          TurnState.write_pending(stdin_sid, prompt)
          return
        end

        # Generate UUID for duration pairing
        uuid = UUID.random.to_s

        # Record turn:initiated timeline event
        # (fire-and-forget)
        detail_data = {
          "user_message" => prompt,
        }.to_json
        begin
          Process.new(
            TIMELINE_BIN.to_s,
            args: [
              "record",
              "--ledger-session-id",
              ledger_session_id.to_s,
              "--event-type", "turn:initiated",
              "--source", source,
              "--duration-identifier",
              "turn--#{uuid}",
              "--detail-data-stdin",
            ],
            input: IO::Memory.new(detail_data),
            output: Process::Redirect::Close,
            error: Process::Redirect::Close,
          )
        rescue
          # Best-effort — timeline unavailable is not
          # fatal
        end

        # Write turn state file for Stop hook to consume
        TurnState.write(stdin_sid, uuid, prompt)

        # Any prompt still set aside is superseded: this one
        # opened the turn, so a queued message either was
        # already claimed or was never dequeued. Leaving it
        # would let a later turn be labelled with a message
        # the user sent long before it.
        TurnState.delete_pending(stdin_sid)
      rescue
        # Best-effort — turn tracking failure is not
        # fatal
      end

      private def spawn_extraction_async(
        session_identifier : String,
        prompt : String,
      )
        begin
          binary = Process.executable_path ||
                   "galaxy-ledger"

          # Pass the prompt via stdin
          Process.new(
            binary,
            args: [
              "extract-user",
              "--session",
              session_identifier,
            ],
            input: IO::Memory.new(prompt),
            output: Process::Redirect::Close,
            error: Process::Redirect::Close,
          )
        rescue
          # Silently fail - extraction is best-effort
        end
      end

      private def parse_hook_input
        # Hook receives JSON via stdin:
        # {
        #   "session_id": "abc123",
        #   "prompt": "User's message content",
        #   ...
        # }
        begin
          input = STDIN.gets_to_end
          return if input.empty?

          json = JSON.parse(input)
          @stdin_session_identifier =
            json["session_id"]?.try(&.as_s?)
          @prompt = json["prompt"]?.try(&.as_s?)
        rescue
          # Silently ignore parse errors
        end
      end
    end
  end
end
