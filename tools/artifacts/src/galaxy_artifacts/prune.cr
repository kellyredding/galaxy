require "json"

module GalaxyArtifacts
  # Clears whole sessions' artifacts through the index: each artifact's
  # row and file go together, and nothing the index does not know is
  # touched. Only sessions named by ledger id, or reported by Galaxy.app
  # as driven, are ever selected.
  module Prune
    extend self

    enum Kind
      All
      AgentTranscripts

      def label : String
        agent_transcripts? ? "agent-transcripts" : "all"
      end
    end

    # The title and description galaxy-agents saves a transcript with
    # (`save_transcript_artifact`); change them there and they change here.
    AGENT_TRANSCRIPT_TITLE_PREFIX = "Agent: "
    AGENT_TRANSCRIPT_DESCRIPTION  = "Agent transcript"

    struct Target
      getter ledger_session_id : Int64
      getter name : String?
      getter owner : String?
      getter dismissed : Bool?

      def initialize(
        @ledger_session_id,
        @name = nil,
        @owner = nil,
        @dismissed = nil,
      )
      end
    end

    struct UnindexedFile
      getter path : String
      getter size : Int64

      def initialize(@path, @size)
      end
    end

    class SessionReport
      getter target : Target
      property artifact_count = 0
      property total_bytes = 0_i64
      property missing_files = 0
      property removed_count = 0
      property removed_bytes = 0_i64
      property failed_count = 0
      property folder_removed = false
      property unindexed = [] of UnindexedFile

      def initialize(@target)
      end
    end

    struct Report
      getter sessions : Array(SessionReport)
      # Files an interrupted run had taken out of the index but not off
      # disk: listed by a dry run, finished by a real one.
      getter interrupted : Array(String)

      def initialize(@sessions, @interrupted)
      end
    end

    struct DrivenSessions
      getter targets : Array(Target)
      getter without_ledger_id : Int32

      def initialize(@targets, @without_ledger_id)
      end
    end

    def agent_transcript?(artifact : Database::Artifact) : Bool
      artifact.title.starts_with?(AGENT_TRANSCRIPT_TITLE_PREFIX) &&
        artifact.description == AGENT_TRANSCRIPT_DESCRIPTION
    end

    def journal_path : Path
      Database.database_path.parent / "artifacts-prune.pending"
    end

    # Driven sessions as Galaxy.app reports them, dismissed ones included.
    # A session is driven only when an owner made it with
    # `galaxy session new`, so one the person opened never appears here.
    def driven_sessions : DrivenSessions
      output = IO::Memory.new
      error = IO::Memory.new
      status = begin
        Process.run(
          GALAXY_BIN.to_s,
          args: ["session", "list", "--include-dismissed"],
          output: output,
          error: error,
        )
      rescue ex
        raise "could not run #{GALAXY_BIN}: #{ex.message}"
      end
      unless status.success?
        message = error.to_s.strip
        raise message.empty? ? "galaxy session list failed" : message
      end

      targets = [] of Target
      without_ledger_id = 0
      JSON.parse(output.to_s)["sessions"].as_a.each do |session|
        owner = session["owner"]?.try(&.as_s?)
        next if owner.nil? || owner.strip.empty?

        ledger_session_id = session["ledger_session_id"]?.try(&.as_i64?)
        unless ledger_session_id && ledger_session_id > 0
          without_ledger_id += 1
          next
        end

        targets << Target.new(
          ledger_session_id,
          name: session["name"]?.try(&.as_s?),
          owner: owner,
          dismissed: session["dismissed"]?.try(&.as_bool?),
        )
      end
      DrivenSessions.new(targets, without_ledger_id)
    rescue JSON::ParseException | TypeCastError | KeyError
      raise "galaxy session list returned something unreadable"
    end

    # The explicit ids, named from the driven list where they are on it,
    # and every driven session: one entry per id, in id order.
    def targets(ids : Array(Int64), driven : Array(Target)) : Array(Target)
      by_id = {} of Int64 => Target
      driven.each { |t| by_id[t.ledger_session_id] ||= t }

      selected = {} of Int64 => Target
      ids.each do |id|
        selected[id] ||= by_id[id]? || Target.new(id)
      end
      driven.each { |t| selected[t.ledger_session_id] ||= t }
      selected.values.sort_by(&.ledger_session_id)
    end

    # What a prune would remove. Reads only, through a connection that
    # refuses writes.
    def plan(targets : Array(Target), kind : Kind) : Report
      reports = targets.map { |t| SessionReport.new(t) }
      interrupted = [] of String
      Database.open_read_only do |db|
        interrupted = read_journal.select do |path|
          File.file?(path) && !Database.indexed_path?(db, path)
        end
        reports.each do |report|
          artifacts = selected(db, report.target.ledger_session_id, kind)
          count(report, artifacts)
          report.unindexed = unindexed_files(
            db, report.target.ledger_session_id,
          ).reject { |f| interrupted.includes?(f.path) }
        end
      end
      Report.new(reports, interrupted)
    end

    def run(targets : Array(Target), kind : Kind) : Report
      interrupted = finish_interrupted
      reports = targets.map { |t| SessionReport.new(t) }

      Database.open do |db|
        File.open(journal_path, "a") do |journal|
          reports.each do |report|
            remove_session(db, journal, report, kind)
          end
        end
      end
      clear_journal

      Report.new(reports, interrupted)
    end

    private def remove_session(
      db, journal : File, report : SessionReport, kind : Kind,
    )
      ledger_session_id = report.target.ledger_session_id
      folder = session_folder(ledger_session_id)
      had_folder = Dir.exists?(folder)

      artifacts = selected(db, ledger_session_id, kind)
      count(report, artifacts)

      artifacts.each do |artifact|
        journal.puts(artifact.stored_path)
        journal.flush
        removed = begin
          Database.remove_artifact(db, artifact)
        rescue
          false
        end
        if removed
          report.removed_count += 1
          report.removed_bytes += artifact.file_size
        else
          report.failed_count += 1
        end
      end

      if Dir.exists?(folder) && Dir.empty?(folder)
        Dir.delete(folder)
      end
      report.folder_removed = had_folder && !Dir.exists?(folder)
      report.unindexed = unindexed_files(db, ledger_session_id)
    end

    private def selected(db, ledger_session_id : Int64, kind : Kind)
      artifacts = Database.session_artifacts(db, ledger_session_id)
      return artifacts if kind.all?
      artifacts.select { |a| agent_transcript?(a) }
    end

    private def count(report : SessionReport, artifacts)
      report.artifact_count = artifacts.size
      report.total_bytes = artifacts.sum(0_i64, &.file_size)
      report.missing_files = artifacts.count do |a|
        a.stored_path.empty? || !File.exists?(a.stored_path)
      end
    end

    private def session_folder(ledger_session_id : Int64) : Path
      ArtifactStorage::ARTIFACTS_DIR / ledger_session_id.to_s
    end

    private def unindexed_files(db, ledger_session_id : Int64) : Array(UnindexedFile)
      folder = session_folder(ledger_session_id)
      return [] of UnindexedFile unless Dir.exists?(folder)

      known = Database.indexed_paths_under(db, folder.to_s)
      Dir.children(folder).sort.compact_map do |name|
        path = (folder / name).to_s
        next unless File.file?(path)
        next if known.includes?(path)
        UnindexedFile.new(path, File.size(path).to_i64)
      end
    end

    private def read_journal : Array(String)
      return [] of String unless File.exists?(journal_path)
      File.read_lines(journal_path).reject(&.empty?).uniq
    end

    private def clear_journal
      File.delete(journal_path) if File.exists?(journal_path)
    end

    # A path in the journal was indexed when this tool chose to remove it.
    # If no row names it now, its row went and the run stopped before the
    # file did.
    private def finish_interrupted : Array(String)
      paths = read_journal
      return paths if paths.empty?

      finished = [] of String
      Database.open do |db|
        paths.each do |path|
          next unless File.file?(path)
          next if Database.indexed_path?(db, path)
          File.delete(path)
          folder = Path.new(path).parent
          Dir.delete(folder) if Dir.exists?(folder) && Dir.empty?(folder)
          finished << path
        end
      end
      clear_journal
      finished
    end
  end
end
