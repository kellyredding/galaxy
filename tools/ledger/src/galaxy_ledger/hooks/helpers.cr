module GalaxyLedger
  module Hooks
    module Helpers
      extend self

      # Back up every Galaxy database, at most once a day. Called from each
      # hook that starts or restarts a session: tied to fresh sessions alone,
      # a stretch of only resumes went five days without a backup.
      def run_daily_backup(ledger_session_id : Int64)
        Process.run(
          GALAXY_BIN.to_s,
          ["backups", "create", "--if-due", "--session-id", ledger_session_id.to_s],
          output: Process::Redirect::Close,
          error: Process::Redirect::Pipe,
        ) do |proc|
          stderr = proc.error.gets_to_end
          unless proc.wait.success?
            STDERR.puts "[galaxy-ledger] Backup failed: #{stderr.strip}"
          end
        end
      rescue ex
        STDERR.puts "[galaxy-ledger] Backup error: #{ex.message}"
      end

      # A session's notes, or none while extraction is off: whatever it saved
      # before then only goes out of date.
      def notes(ledger_session_id : Int64) : Database::RestorationResult
        return Database.query_for_restoration(ledger_session_id) if Config.load.extraction.enabled
        none = [] of Database::StoredEntry
        Database::RestorationResult.new(
          Database::Tier1Result.new(none), Database::Tier2Result.new(none, none))
      end

      # What the ledger captures, as an agent is told at the start of a session.
      def captured : Array(String)
        lines = [
          "- **Conversation**: Every message and reply, turn by turn",
          "- **Guidelines**: Guideline files tracked by file type when read",
          "- **Implementation plans**: Plan files tracked by file type when read",
        ]
        if Config.load.extraction.enabled
          lines << "- **Decisions**: Key choices and their rationale"
          lines << "- **Learnings**: Insights and discoveries"
        end
        lines << "- **Session files**: Every file read, edited, written, or searched"
      end

      # Where an agent looks for something from earlier in its session.
      def lookups(claude_pid : Int64) : Array(String)
        [
          "1. **List session files**: `galaxy-ledger list-files --pid #{claude_pid}`",
          "2. **Check code state**: `git diff` and `git log --oneline -20`",
          "3. **Session recall**: invoke the `galaxy:recall` skill to search",
          "   what was said: keywords, whole turns, time windows",
          "4. **Normal exploration**: Grep, Glob, Read as usual",
        ]
      end

      # Build the systemMessage status line for hook JSON output.
      #
      # Format:  {prefix} | {counts} | {file_count} session files
      # Empty:   {prefix} | {empty_message}
      def build_system_message(
        prefix : String,
        empty_message : String,
        restoration : Database::RestorationResult? = nil,
        files : Array(Database::SessionFile)? = nil,
        artifact_count : Int32 = 0,
      ) : String
        parts = [] of String

        if restoration
          counts = [] of String
          gl = if files
                 files.count { |f| f.file_type == "guideline" }
               else
                 0
               end
          ip = if files
                 files.count { |f| f.file_type == "implementation_plan" }
               else
                 0
               end
          hd = restoration.tier1.high_importance_decisions.size
          md = restoration.tier2.medium_decisions.size
          lr = restoration.tier2.learnings.size

          total_decisions = hd + md
          counts << "#{gl} guideline#{gl == 1 ? "" : "s"}" if gl > 0
          counts << "#{ip} plan#{ip == 1 ? "" : "s"}" if ip > 0
          counts << "#{artifact_count} artifact#{artifact_count == 1 ? "" : "s"}" if artifact_count > 0
          counts << "#{total_decisions} decision#{total_decisions == 1 ? "" : "s"}" if total_decisions > 0
          counts << "#{lr} learning#{lr == 1 ? "" : "s"}" if lr > 0

          parts << counts.join(", ") if counts.any?
        end

        if files && files.size > 0
          parts << "#{files.size} session file#{files.size == 1 ? "" : "s"}"
        end

        if parts.empty?
          "#{prefix} \u2502 #{empty_message}"
        else
          "#{prefix} \u2502 #{parts.join(" \u2502 ")}"
        end
      end

      # Replace the home directory prefix with ~ for readability.
      def shorten_home_path(path : String) : String
        home = Path.home.to_s
        if path.starts_with?(home)
          "~#{path[home.size..]}"
        else
          path
        end
      end

      # Determine the best working directory from a session record.
      #
      # Preference chain:
      #   1. last_stop_cwd  — stamped by Stop hook at turn boundary
      #   2. previous_cwd   — saved by status line before overwrite
      #   3. cwd column     — live value (may reflect post-reset root)
      def best_cwd(
        session_record : Database::SessionRecord?,
      ) : String?
        return nil unless session_record

        begin
          ctx = JSON.parse(session_record.context)

          if stop_cwd = ctx["last_stop_cwd"]?.try(&.as_s?)
            return stop_cwd unless stop_cwd.empty?
          end

          if prev = ctx["previous_cwd"]?.try(&.as_s?)
            return prev unless prev.empty?
          end
        rescue
        end

        session_record.cwd
      end

      # Truncate text to a maximum length, appending a suffix if truncated.
      def truncate(text : String, max : Int32, suffix : String = "...") : String
        return text if text.size <= max
        cutoff = max - suffix.size
        cutoff = 0 if cutoff < 0
        "#{text[0, cutoff]}#{suffix}"
      end

      # Build the final JSON output hash with systemMessage and additionalContext.
      def output_json(system_message : String, additional_context : String) : String
        output = {
          "systemMessage"      => system_message,
          "hookSpecificOutput" => {
            "hookEventName"     => "SessionStart",
            "additionalContext" => additional_context,
          },
        }
        output.to_json
      end
    end
  end
end
