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
        @driven : Bool,
      )
      end

      # Required Reading and the command that prints the conversation are
      # always whole. The lists give way.
      def to_s : String
        text = ""
        LIST_CAPS.each do |cap|
          text = render(cap)
          return text if fits?(text)
        end
        text
      end

      private def fits?(text : String) : Bool
        text.each_char.sum { |c| c.ord > 0xFFFF ? 2 : 1 } <= LIMIT
      end

      private def render(cap : Int32) : String
        String.build do |io|
          place(io)
          required_reading(io)
          conversation(io)
          plans(io, cap)
          artifacts(io, cap) unless @driven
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
        return if guides[:found].empty? && guides[:gone] == 0
        unless guides[:found].empty?
          io << <<-TEXT
            ### Required Reading

            You MUST re-read every file below using the Read tool before
            responding. Summaries and memory are not substitutes for reading
            the source files — they contain rules, conventions, and constraints
            you are expected to follow exactly.


            TEXT
          guides[:found].each { |path| io << "- `" << Helpers.shorten_home_path(path) << "`\n" }
        end
        gone_guides(io, guides[:gone])
        io << '\n'
      end

      private def gone_guides(io : IO, count : Int32)
        case count
        when 0
          return
        when 1
          io << "1 guideline file this session had open no longer exists, so it isn't listed. Don't look for it or bring it back.\n"
        else
          io << count << " guideline files this session had open no longer exist, so they aren't listed. Don't look for them or bring them back.\n"
        end
      end

      private def conversation(io : IO)
        io << <<-TEXT
          ### Recent Conversation

          You MUST run this before responding. It prints the latest messages
          to this session, word for word, and your last replies in full:

              #{"galaxy-timeline conversation --pid #{@claude_pid}"}


          TEXT
      end

      private def plans(io : IO, cap : Int32)
        plans = @files.select { |f| f.file_type == "implementation_plan" }.map(&.file_path).uniq!
        return if plans.empty?
        io << "### Implementation Plans (" << plans.size << ")\n\n"
        paths(io, plans, cap)
        more(io, plans.size, cap, "galaxy-ledger list-files --pid #{@claude_pid}",
          note: " (`--limit N` past #{CLI::LIST_FILES_LIMIT})")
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
        io << "The " << CLI::LIST_FILES_LIMIT << " touched most recently: "
        io << "`galaxy-ledger list-files --pid " << @claude_pid << "` (`--limit N` shows more)\n\n"
      end

      private def paths(io : IO, paths : Array(String), cap : Int32)
        paths.first(cap).each { |path| io << "- `" << Helpers.shorten_home_path(path) << "`\n" }
      end

      private def more(io : IO, total : Int32, shown : Int32, command : String, note = "")
        return if total <= shown
        io << total - shown << (shown > 0 ? " more: `" : ": `") << command << '`' << note << '\n'
      end

      private def directives(io : IO)
        step = 1
        io << "### Before Your Next Response\n\n"
        unless guides[:found].empty?
          io << "1. **Re-read all guideline files** in Required Reading above — this is not optional\n"
          step = 2
        end
        io << step << ". **Read the recent conversation** with the command above\n"
        io << step + 1 << ". **Check recent code changes**: `git diff` and `git log --oneline -20`\n"
        io << "\nFor anything else from this session, invoke the `galaxy:recall` skill.\n"
        artifact_capture(io) unless @driven
      end

      private def artifact_capture(io : IO)
        io << <<-TEXT

          ### Artifact Capture

          Files the Write tool makes are captured automatically. A document made
          with Bash needs saving. Do this silently:

              #{"galaxy-artifacts save --pid #{@claude_pid} --title \"Title\" --source-path /path/to/file --description \"Brief context\""}
          TEXT
      end

      # What to reread, one path for each file, and how many guides are gone.
      # @files is newest first, so the path that stays is the one used last.
      private getter guides : {found: Array(String), gone: Int32} do
        paths = @files.select(&.required_reading?).map(&.file_path).uniq!
        real = paths.to_h { |path| {path, real_path(path)} }
        gone, found = paths.partition { |path| real[path].nil? }
        {
          found: found.uniq! { |path| real[path] }.sort!,
          gone:  gone.uniq! { |path| place_of(path) }.size,
        }
      end

      # Nil only when nothing is at an absolute path. A relative or ~ path that
      # isn't found stays as written.
      private def real_path(path : String) : String?
        File.realpath(path)
      rescue File::NotFoundError
        path unless Path[path].absolute?
      rescue File::Error
        path
      end

      # Where a gone guide was, so two paths to one folder count once.
      private def place_of(path : String) : String
        folder = File.dirname(path)
        File.join(real_path(folder) || folder, File.basename(path))
      end
    end
  end
end
