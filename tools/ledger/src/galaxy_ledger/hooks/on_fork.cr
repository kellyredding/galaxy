require "json"

module GalaxyLedger
  module Hooks
    # Handles the SessionStart(fork) hook.
    #
    # Claude Code moves a conversation to a background worker by forking it
    # under a new session id in a new process. When the fork replaced its
    # parent, the ledger session follows it: the fork's id and pid become
    # current, as on resume. A fork that left its parent running is not
    # adopted — the current id is what every per-turn hook checks, so taking
    # it would silence the parent.
    #
    # A fork `claude --resume --fork-session` makes under an env var it
    # inherited is filed apart as a session of its own.
    class OnFork
      # The parent's transcript gained its continued-in record 1.5 s before
      # this hook ran, the one time it was measured.
      HANDOFF_WAIT_MS = 5_000
      HANDOFF_POLL    = 250.milliseconds
      SYSTEM_MESSAGE  = "Forked │ Ledger tracking follows the background session"

      @stdin_session_identifier : String?
      @transcript_path : String?

      def run
        return if ENV["GALAXY_SKIP_HOOKS"]? == "1"

        parse_hook_input
        sid = @stdin_session_identifier
        transcript = @transcript_path
        return output_empty unless sid && !sid.empty? && transcript

        ledger_session_id, apart = resolve_parent(sid, transcript)
        return output_empty unless ledger_session_id && ledger_session_id > 0

        previous_sid = Database.get_session_by_id(ledger_session_id)
          .try(&.current_session_identifier)
        return output_empty unless previous_sid
        return puts(Helpers.output_json(SYSTEM_MESSAGE, "")) if previous_sid == sid

        unless handed_off?(transcript, previous_sid, sid)
          STDERR.puts "[galaxy-ledger] on_fork: #{sid} forked from session " \
                      "#{ledger_session_id} without replacing " \
                      "#{previous_sid}; not adopted"
          if apart
            # A nested claude's worker reaches its session by pid, as the root's
            # own reaches the root through the env var.
            Database.register_claude_pid(ledger_session_id, Process.ppid.to_i64)
          elsif env_id = inherited_fork(ledger_session_id, sid, transcript)
            return file_apart(sid, env_id)
          end
          return output_empty
        end

        Database.update_session(
          ledger_session_id,
          session_identifier: sid,
          claude_pid: Process.ppid.to_i64,
        )
        record_timeline_event(ledger_session_id, previous_sid, sid)

        puts Helpers.output_json(SYSTEM_MESSAGE, "")

        # The parent's turn state is stranded under an id the session has
        # moved on from; the sweep closes it as abandoned.
        TurnState.sweep_orphans
      end

      private def parse_hook_input
        input = STDIN.gets_to_end
        return if input.empty?

        json = JSON.parse(input)
        @stdin_session_identifier = json["session_id"]?.try(&.as_s?)
        @transcript_path = json["transcript_path"]?.try(&.as_s?)
      rescue
        # Silently ignore parse errors
      end

      # Env var, then the fork transcript's record of its parent; the record
      # first when it names a session filed apart from the env var's, a nested
      # claude's, with whether it was. Never the pid: the worker is a process
      # the ledger has not seen.
      private def resolve_parent(sid : String, transcript : String) : {Int64?, Bool}
        parent = TranscriptScanner.forked_from(transcript, sid)
          .try { |id| Database.resolve_session_identifier(id) }

        if env_id = ENV[Resolver::ENV_SESSION_ID_KEY]?
          unless env_id.empty?
            lid = Database.resolve_session_identifier(env_id)
            if lid && parent && parent != lid
              apart = Resolver.filed_apart?(parent, env_id)
              return {nil, false} if apart.nil?
              return {parent, true} if apart
            end
            return {lid, false} if lid
          end
        end

        {parent, false}
      end

      # The env var, for a fork that no background worker runs and the env
      # var's session's own process didn't make: `claude --resume --fork-session`
      # under an inherited id, whose transcript doesn't exist yet (2.1.353).
      private def inherited_fork(ledger_session_id : Int64, sid : String, transcript : String) : String?
        env_id = ENV[Resolver::ENV_SESSION_ID_KEY]?
        return nil if env_id.nil? || env_id.empty?
        return nil if TranscriptScanner.forked_from(transcript, sid)
        claude_pid = Process.ppid.to_i64
        return nil if hosted_as_worker?(claude_pid)
        return nil unless Database.lookup_session_identifier(env_id) == ledger_session_id
        return nil if Database.lookup_claude_pid(claude_pid) == ledger_session_id
        env_id
      rescue
        nil
      end

      # Under a claude, as the daemon's host for a background session is
      # whatever it's named, or unknown.
      private def hosted_as_worker?(claude_pid : Int64) : Bool
        host = NestedSession.lookup.call(claude_pid).try { |info| NestedSession.lookup.call(info.ppid) }
        host.nil? || NestedSession.claude?(host.comm)
      end

      # A session of its own that notes the inherited id in its insert, as
      # OnStartup files one, so Resolver keeps the fork's later hooks there.
      private def file_apart(sid : String, env_id : String)
        ledger_session_id = Database.create_session(
          sid,
          claude_pid: Process.ppid.to_i64,
          cwd: Dir.current,
          context: {Resolver::INHERITED_KEY => env_id}.to_json,
        )
        record_started(ledger_session_id, sid, env_id) if ledger_session_id > 0
        output_empty
      end

      private def record_started(ledger_session_id : Int64, sid : String, env_id : String)
        Process.new(
          TIMELINE_BIN.to_s,
          args: [
            "record",
            "--ledger-session-id",
            ledger_session_id.to_s,
            "--event-type", "session:started",
            "--source", "galaxy-ledger/hooks/on_fork",
            "--duration-identifier",
            "ledger-session-id--#{ledger_session_id}",
            "--detail-data",
            {cwd: Dir.current, session_identifier: sid, env_session_id: env_id}.to_json,
          ],
          input: Process::Redirect::Close,
          output: Process::Redirect::Close,
          error: Process::Redirect::Close,
        )
      rescue
        # Best-effort — timeline unavailable is not fatal
      end

      # The parent transcript sits beside the fork's: Claude Code launches
      # the fork in the parent's original working directory.
      private def handed_off?(
        transcript : String,
        previous_sid : String,
        sid : String,
      ) : Bool
        parent = (Path[transcript].parent / "#{previous_sid}.jsonl").to_s
        deadline = Time.monotonic + handoff_wait

        loop do
          return true if TranscriptScanner.continued_in(parent) == sid
          return false if Time.monotonic >= deadline
          sleep HANDOFF_POLL
        end
      end

      # Overridable so specs of the not-adopted path need not wait it out.
      private def handoff_wait : Time::Span
        ms = ENV["GALAXY_FORK_HANDOFF_WAIT_MS"]?.try(&.to_i?) || HANDOFF_WAIT_MS
        ms.milliseconds
      end

      private def record_timeline_event(
        ledger_session_id : Int64,
        from : String,
        to : String,
      )
        Process.new(
          TIMELINE_BIN.to_s,
          args: [
            "record",
            "--ledger-session-id",
            ledger_session_id.to_s,
            "--event-type", "session:forked",
            "--source", "galaxy-ledger/hooks/on_fork",
            "--detail-data",
            {from: from, to: to, cwd: Dir.current}.to_json,
          ],
          input: Process::Redirect::Close,
          output: Process::Redirect::Close,
          error: Process::Redirect::Close,
        )
      rescue
        # Best-effort — timeline unavailable is not fatal
      end

      private def output_empty
        puts Helpers.output_json("Forked", "")
      end
    end
  end
end
