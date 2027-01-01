module GalaxyLedger
  module Hooks
    module Helpers
      extend self

      def driven? : Bool
        ENV["GALAXY_DRIVEN"]? == "1"
      end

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

      # Starts a program with `text` as its input, without waiting. It goes in a
      # file, not a pipe: a hook exits before a long text is through a pipe, so
      # the pipe is only the last resort, when no file can be written.
      def start_with_input(command : String, args : Array(String), text : String) : Process
        file = unnamed_file(text)
        Process.new(
          command,
          args: args,
          input: file || IO::Memory.new(text),
          output: Process::Redirect::Close,
          error: Process::Redirect::Close,
        )
      ensure
        file.try(&.close)
      end

      private def unnamed_file(text : String) : File?
        # Made readable by its owner alone.
        file = File.tempfile("galaxy-ledger-input", nil)
        file.delete
        file.print(text)
        file.rewind
        file
      rescue
        # On a full disk, close flushes again and raises again.
        file.try(&.close) rescue nil
        nil
      end

      # Counts what a turn added to a session's transcripts, in a child of its
      # own: the Stop hook holds the turn's end until it returns.
      def read_usage_async(ledger_session_id : Int64, transcript_path : String?)
        return if transcript_path.nil? || transcript_path.empty?
        Process.new(
          Process.executable_path || "galaxy-ledger",
          args: ["read-usage", "--ledger-session-id", ledger_session_id.to_s, "--transcript", transcript_path],
          input: Process::Redirect::Close,
          output: Process::Redirect::Close,
          error: Process::Redirect::Close,
        )
      rescue
        # The next turn's read catches up.
      end

      # What an agent is told at the start of a session about recalling
      # earlier content.
      def recall_lines(claude_pid : Int64) : Array(String)
        [
          "The Galaxy Ledger saves this session's messages and file activity",
          "across context resets. To recall earlier content:",
          "",
          "- Files touched: `galaxy-ledger list-files --pid #{claude_pid}`",
          "- What was said: invoke the `galaxy:recall` skill",
        ]
      end

      # Build the systemMessage status line for hook JSON output.
      #
      # Format:  {prefix} | {counts} | {file_count} session files
      # Empty:   {prefix} | {empty_message}
      def build_system_message(
        prefix : String,
        empty_message : String,
        files : Array(Database::SessionFile)? = nil,
        artifact_count : Int32 = 0,
      ) : String
        parts = [] of String

        counts = [] of String
        gl = files ? files.count(&.required_reading?) : 0
        ip = files ? files.count { |f| f.file_type == "implementation_plan" } : 0
        counts << "#{gl} guideline#{gl == 1 ? "" : "s"}" if gl > 0
        counts << "#{ip} plan#{ip == 1 ? "" : "s"}" if ip > 0
        counts << "#{artifact_count} artifact#{artifact_count == 1 ? "" : "s"}" if artifact_count > 0
        parts << counts.join(", ") if counts.any?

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
