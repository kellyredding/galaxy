module GalaxyLedger
  module Hooks
    # The text an agent is given when its context is reset.
    #
    # MEASURED (Claude Code 2.1.340): a hook's context over 10,000 UTF-16 units
    # is saved to a file, and the agent is shown only its first 2,000.
    class HandoffText
      LIMIT = 9_500

      # How many entries each list shows, tried in turn until it all fits.
      LIST_CAPS = [10, 7, 5, 3, 2, 1, 0]

      TITLE_LENGTH = 80

      def initialize(
        @claude_pid : Int64,
        @cwd : String?,
        @git_branch : String?,
        @files : Array(Database::SessionFile),
        @artifacts : Array(JSON::Any),
        @restoration : Database::RestorationResult,
      )
      end

      # Required Reading and the command that prints the conversation are
      # always whole. The lists give way first, then the notes.
      def to_s : String
        all = notes.size
        text = ""
        LIST_CAPS.each do |cap|
          text = render(cap, all)
          return text if fits?(text)
        end
        (all - 1).downto(0) do |kept|
          text = render(LIST_CAPS.last, kept)
          return text if fits?(text)
        end
        text
      end

      private def fits?(text : String) : Bool
        text.each_char.sum { |c| c.ord > 0xFFFF ? 2 : 1 } <= LIMIT
      end

      private def render(cap : Int32, notes_kept : Int32) : String
        String.build do |io|
          place(io)
          required_reading(io)
          conversation(io)
          notes_section(io, notes_kept)
          plans(io, cap)
          artifacts(io, cap)
          file_manifest(io, cap)
          directives(io)
        end.strip
      end

      private def place(io : IO)
        io << "## Session Context Handoff\n\n"
        io << "**Ledger PID**: `" << @claude_pid << "`\n"
        @cwd.presence.try { |cwd| io << "**Working directory**: `" << Helpers.shorten_home_path(cwd) << "`\n" }
        @git_branch.presence.try { |branch| io << "**Git branch**: `" << branch << "`\n" }
        io << <<-TEXT

          Your context was just reset. The user will carry on as if it never
          happened, and expects you to have full awareness of what was said,
          decided and done in this session.


          TEXT
      end

      private def required_reading(io : IO)
        return if guidelines.empty?
        io << <<-TEXT
          ### Required Reading

          You MUST re-read every file below using the Read tool before
          responding. Summaries and memory are not substitutes for reading
          the source files — they contain rules, conventions, and constraints
          you are expected to follow exactly.


          TEXT
        guidelines.each { |path| io << "- `" << Helpers.shorten_home_path(path) << "`\n" }
        io << '\n'
      end

      private def conversation(io : IO)
        io << <<-TEXT
          ### Recent Conversation

          You MUST run this before responding. It prints the latest messages
          to this session, word for word, and your last replies in full:

              #{"galaxy-timeline conversation --pid #{@claude_pid}"}


          TEXT
      end

      private def notes : Array(String)
        @restoration.tier1.high_importance_decisions.map { |e| "- #{e.content} (high)" } +
          @restoration.tier2.medium_decisions.map { |e| "- #{e.content} (medium)" } +
          @restoration.tier2.learnings.reverse.map { |e| "- #{e.content}" }
      end

      private def notes_section(io : IO, kept : Int32)
        decisions = @restoration.tier1.high_importance_decisions.size +
                    @restoration.tier2.medium_decisions.size
        shown = notes.first(kept)
        note_list(io, "Key Decisions", shown.first(decisions))
        note_list(io, "Recent Learnings", shown.skip(decisions))
      end

      private def note_list(io : IO, title : String, lines : Array(String))
        return if lines.empty?
        io << "### " << title << "\n\n"
        lines.each { |line| io << line << '\n' }
        io << '\n'
      end

      private def plans(io : IO, cap : Int32)
        plans = @files.select { |f| f.file_type == "implementation_plan" }.map(&.file_path).uniq!
        return if plans.empty?
        io << "### Implementation Plans (" << plans.size << ")\n\n"
        paths(io, plans, cap)
        more(io, plans.size, cap, "galaxy-ledger list-files --pid #{@claude_pid}")
        io << '\n'
      end

      private def artifacts(io : IO, cap : Int32)
        return if @artifacts.empty?
        io << "### Session Artifacts (" << @artifacts.size << " saved)\n\n"
        @artifacts.sort_by { |a| -a["number"].as_i }.first(cap).each do |artifact|
          title = Helpers.truncate(artifact["title"].as_s.gsub(/\s+/, " "), TITLE_LENGTH)
          io << "- #" << artifact["number"].as_i << " " << title
          io << " (" << artifact["artifact_type"].as_s << ")\n"
        end
        more(io, @artifacts.size, cap, "galaxy-artifacts list --pid #{@claude_pid}")
        io << "Read one: `galaxy-artifacts view --pid " << @claude_pid << " NUMBER`\n\n"
      end

      private def file_manifest(io : IO, cap : Int32)
        changed = @files.select { |f| f.is_edited || f.is_written }.map(&.file_path).uniq!
        read = @files.select { |f| f.is_read && !f.is_edited && !f.is_written && !f.is_searched }.map(&.file_path).uniq! - changed
        return if changed.empty? && read.empty?

        io << "### Session File Manifest (" << changed.size << " edited or written, "
        io << read.size << " read)\n\n"
        {"Edited/Written" => {changed, cap}, "Read" => {read, (cap + 1) // 2}}.each do |title, (files, shown)|
          next if files.empty? || shown == 0
          io << "**" << title << ":**\n"
          paths(io, files, shown)
        end
        io << "All of them: `galaxy-ledger list-files --pid " << @claude_pid << "`\n\n"
      end

      private def paths(io : IO, paths : Array(String), cap : Int32)
        paths.first(cap).each { |path| io << "- `" << Helpers.shorten_home_path(path) << "`\n" }
      end

      private def more(io : IO, total : Int32, shown : Int32, command : String)
        return if total <= shown
        io << total - shown << (shown > 0 ? " more: `" : ": `") << command << "`\n"
      end

      private def directives(io : IO)
        step = 1
        io << "### Before Your Next Response\n\n"
        unless guidelines.empty?
          io << "1. **Re-read all guideline files** in Required Reading above — this is not optional\n"
          step = 2
        end
        io << step << ". **Read the recent conversation** with the command above\n"
        io << step + 1 << ". **Check recent code changes**: `git diff` and `git log --oneline -20`\n"
        io << <<-TEXT

          For anything else from this session, invoke the `galaxy:recall` skill.

          ### Artifact Capture

          Files the Write tool makes are captured automatically. A document made
          with Bash needs saving. Do this silently:

              #{"galaxy-artifacts save --pid #{@claude_pid} --title \"Title\" --source-path /path/to/file --description \"Brief context\""}
          TEXT
      end

      private def guidelines : Array(String)
        @files.select { |f| f.file_type == "guideline" }.map(&.file_path).uniq!.sort!
      end
    end
  end
end
