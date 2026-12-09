module GalaxyLedger
  module Hooks
    # Shared context restoration logic used by OnClear and OnCompact.
    #
    # Resolves the session, queries restoration data, and builds the
    # full handoff markdown for context restoration after a reset.
    # Stateless — receives all inputs as parameters, outputs result
    # directly to stdout.
    module ContextHandoff
      # Runs the full context handoff flow. Called by OnClear and
      # OnCompact with the parsed hook input. Returns the resolved
      # ledger_session_id (used by the caller to publish a
      # `session:ready` event after handoff completes), or nil if
      # session resolution failed.
      def self.run(
        stdin_session_identifier : String?,
        source : String?,
        transcript_path : String? = nil,
        timeline_event_id : Int64? = nil,
      ) : Int64?
        # Resolve session via 3-tier chain (env var → PID → hook session_id),
        # creating a new session as last resort.
        claude_pid = Process.ppid.to_i64
        env_session_id = ENV[Resolver::ENV_SESSION_ID_KEY]?

        ledger_session_id = Resolver.resolve_session(
          claude_pid: claude_pid,
          env_session_id: env_session_id,
          stdin_session_id: stdin_session_identifier,
          create_if_missing: true,
          cwd: Dir.current,
        )

        unless ledger_session_id && ledger_session_id > 0
          output_empty
          return nil
        end

        # Register the new stdin session_id against the existing session.
        # On /clear, Claude generates a new UUID — register it so it maps
        # to the same logical session.
        if stdin_id = stdin_session_identifier
          unless stdin_id.empty?
            Database.register_session_identifier(ledger_session_id, stdin_id)
            Database.update_session(ledger_session_id, session_identifier: stdin_id)
          end
        end

        # Fetch session record for cwd/git_branch
        session_record = Database.get_session_by_id(ledger_session_id)

        # Query restoration data using the resolved ledger_session_id
        restoration = Database.query_for_restoration(ledger_session_id)
        files = Database.session_files(ledger_session_id)

        # Query artifact count via standalone artifacts CLI
        artifact_count = query_artifact_count(ledger_session_id)

        # Build systemMessage and additionalContext
        system_message = Helpers.build_system_message(
          prefix: "Handoff",
          empty_message: "No previous context to hand off.",
          restoration: restoration,
          files: files,
          artifact_count: artifact_count,
        )

        context = HandoffText.new(
          claude_pid: claude_pid,
          cwd: handoff_cwd(session_record),
          git_branch: session_record.try(&.git_branch),
          files: files,
          artifacts: artifact_count > 0 ? query_artifacts_metadata(ledger_session_id) : [] of JSON::Any,
          restoration: restoration,
        ).to_s

        # Enrich timeline event with full handoff data
        if tl_id = timeline_event_id
          enrich_timeline_event(
            tl_id,
            source: source,
            restoration: restoration,
            files: files,
            artifact_count: artifact_count,
            cwd: handoff_cwd(session_record),
            git_branch: session_record.try(&.git_branch),
            handoff_system_message: system_message,
            handoff_content: context,
          )
        end

        puts Helpers.output_json(system_message, context)
        ledger_session_id
      end

      # Determines the working directory to report in the handoff.
      # Delegates to Helpers.best_cwd for the 3-tier preference chain
      # (last_stop_cwd → previous_cwd → cwd column).
      private def self.handoff_cwd(
        session_record : Database::SessionRecord?,
      ) : String?
        Helpers.best_cwd(session_record)
      end

      private def self.query_artifact_count(
        ledger_session_id : Int64,
      ) : Int32
        artifacts_bin = (
          GalaxyLedger::GALAXY_DIR / "bin" / "galaxy-artifacts"
        ).to_s
        return 0 unless File.exists?(artifacts_bin)

        output = IO::Memory.new
        status = Process.run(
          artifacts_bin,
          args: [
            "stats",
            "--ledger-session-id", ledger_session_id.to_s,
            "--json",
          ],
          output: output,
          error: Process::Redirect::Close,
        )
        return 0 unless status.success?

        json = JSON.parse(output.to_s)
        json["count"].as_i
      rescue
        0
      end

      private def self.query_artifacts_metadata(
        ledger_session_id : Int64,
      ) : Array(JSON::Any)
        artifacts_bin = (
          GalaxyLedger::GALAXY_DIR / "bin" / "galaxy-artifacts"
        ).to_s

        output = IO::Memory.new
        status = Process.run(
          artifacts_bin,
          args: [
            "list",
            "--ledger-session-id", ledger_session_id.to_s,
            "--json",
          ],
          output: output,
          error: Process::Redirect::Close,
        )
        return [] of JSON::Any unless status.success?

        json = JSON.parse(output.to_s)
        json["artifacts"].as_a
      rescue
        [] of JSON::Any
      end

      private def self.enrich_timeline_event(
        event_id : Int64,
        source : String?,
        restoration : Database::RestorationResult,
        files : Array(Database::SessionFile),
        artifact_count : Int32,
        cwd : String?,
        git_branch : String?,
        handoff_system_message : String,
        handoff_content : String,
      )
        edited = files.count { |f|
          f.is_edited || f.is_written
        }
        read_only = files.count { |f|
          f.is_read && !f.is_edited &&
            !f.is_written && !f.is_searched
        }
        decisions = restoration.tier1
          .high_importance_decisions.size +
                    restoration.tier2.medium_decisions.size
        learnings = restoration.tier2.learnings.size

        enriched = {
          source:                 source,
          cwd:                    cwd,
          git_branch:             git_branch,
          decisions_count:        decisions,
          learnings_count:        learnings,
          files_edited_count:     edited,
          files_read_count:       read_only,
          artifact_count:         artifact_count,
          handoff_system_message: handoff_system_message,
          handoff_content:        handoff_content,
        }.to_json

        # Fire-and-forget update via stdin to avoid arg
        # length limits (handoff_content can be 8-10KB+)
        begin
          Process.new(
            TIMELINE_BIN.to_s,
            args: [
              "update",
              event_id.to_s,
              "--detail-data-stdin",
            ],
            input: IO::Memory.new(enriched),
            output: Process::Redirect::Close,
            error: Process::Redirect::Close,
          )
        rescue
          # Best-effort — enrichment failure is not fatal
        end
      end

      private def self.output_empty
        puts Helpers.output_json(
          "Handoff \u2502 No previous context to hand off.",
          ""
        )
      end
    end
  end
end
