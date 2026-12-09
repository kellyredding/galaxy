require "json"
require "db"
require "sqlite3"

module GalaxyAgents
  # Background work a subagent launched and has not yet heard back from.
  #
  # Claude Code fires SubagentStop whenever a subagent ends a turn, including
  # a turn that ends to wait on background work it started; the work's
  # completion notification wakes it and SubagentStart fires again. Work
  # outstanding at a stop is what tells that pause apart from finishing.
  #
  # Launches are read from the subagent's own transcript. Closes are read
  # from it and from every transcript of its session: a subagent that
  # finishes first has its notifications delivered to the parent instead,
  # and the parent may have moved to a new transcript by /clear since. A
  # TaskStop the agent issued closes work too. Of 49 finished subagents that
  # launched background work, 2 still had work no transcript ever closed,
  # which is what reconcile's maximum wait is for.
  module BackgroundWork
    LAUNCH_KEYS = ["backgroundTaskId", "taskId"]
    TASK_ID     = /<task-id>([^<]+)<\/task-id>/
    STOPPED_ID  = /"name":"TaskStop".*?"(?:task_id|shell_id)":"([^"]+)"/

    # One piece of background work: the description its tool call gave it, and
    # when the launch was recorded.
    record Launch, id : String, description : String?, launched_at : Time?

    # Ids of the background work a transcript launched.
    def self.launched(path : String) : Set(String)
      starts(path).keys.to_set
    end

    # The background work a transcript launched, by id, in launch order.
    def self.launches(path : String) : Hash(String, Launch)
      started = starts(path)
      descriptions = descriptions(path, started.values.compact_map(&.[0]).to_set)
      started.to_h do |id, (tool_use_id, at)|
        {id, Launch.new(id, tool_use_id.try { |t| descriptions[t]? }, at)}
      end
    end

    # Each launch's id, with the tool call that made it and when.
    private def self.starts(path : String) : Hash(String, {String?, Time?})
      found = {} of String => {String?, Time?}
      return found unless File.exists?(path)

      File.each_line(path) do |line|
        next unless line.includes?(%("toolUseResult")) &&
                    (line.includes?("backgroundTaskId") ||
                    line.includes?(%("isAsync")) ||
                    line.includes?(%("taskId")))

        entry = begin
          JSON.parse(line).as_h?
        rescue
          nil
        end
        result = entry.try(&.["toolUseResult"]?).try(&.as_h?)
        next unless entry && result

        ids = [] of String
        LAUNCH_KEYS.each do |key|
          if id = result[key]?.try(&.as_s?)
            ids << id unless id.empty?
          end
        end
        if result["isAsync"]?.try(&.as_bool?)
          if id = result["agentId"]?.try(&.as_s?)
            ids << id unless id.empty?
          end
        end
        next if ids.empty?

        tool_use_id = tool_use_id(entry)
        at = entry["timestamp"]?.try(&.as_s?).try do |t|
          Time.parse_rfc3339(t) rescue nil
        end
        ids.each { |id| found[id] = {tool_use_id, at} }
      end
      found
    rescue
      {} of String => {String?, Time?}
    end

    private def self.tool_use_id(entry : Hash(String, JSON::Any)) : String?
      blocks = entry["message"]?.try(&.as_h?).try(&.["content"]?).try(&.as_a?)
      return nil unless blocks
      blocks.each do |block|
        if id = block.as_h?.try(&.["tool_use_id"]?).try(&.as_s?)
          return id
        end
      end
      nil
    end

    # The description each of these tool calls was made with. A second pass,
    # so a transcript that launched nothing is read once, as before.
    private def self.descriptions(path : String, tool_use_ids : Set(String)) : Hash(String, String)
      found = {} of String => String
      return found if tool_use_ids.empty?

      File.each_line(path) do |line|
        next unless line.includes?(%("tool_use")) &&
                    tool_use_ids.any? { |id| line.includes?(id) }

        blocks = begin
          JSON.parse(line).as_h?.try(&.["message"]?).try(&.as_h?)
            .try(&.["content"]?).try(&.as_a?)
        rescue
          nil
        end
        next unless blocks
        blocks.each do |block|
          call = block.as_h?
          next unless call && call["type"]?.try(&.as_s?) == "tool_use"
          id = call["id"]?.try(&.as_s?)
          next unless id && tool_use_ids.includes?(id)
          description = call["input"]?.try(&.as_h?).try(&.["description"]?).try(&.as_s?)
          found[id] = description if description && !description.empty?
        end
        break if found.size == tool_use_ids.size
      end
      found
    rescue
      {} of String => String
    end

    # Ids a transcript records as finished: a task notification, whatever
    # its status, or an explicit TaskStop.
    #
    # Matched rather than parsed: parent transcripts reach several megabytes
    # and the sweep reads them per waiting row, so a line that cannot match
    # must cost a substring check.
    def self.closed(path : String) : Set(String)
      ids = Set(String).new
      return ids unless File.exists?(path)

      File.each_line(path) do |line|
        if line.includes?("task-notification")
          line.scan(TASK_ID) { |m| ids << m[1] }
        end
        if line.includes?(%("TaskStop"))
          line.scan(STOPPED_ID) { |m| ids << m[1] }
        end
      end
      ids
    rescue
      Set(String).new
    end

    # Launched by the subagent and closed in none of its session's
    # transcripts.
    def self.outstanding(
      agent_path : String,
      session_transcripts : Array(String),
    ) : Set(String)
      unclosed(launched(agent_path), [agent_path] + session_transcripts)
    end

    # The same work as `outstanding`, with what it was launched as.
    def self.outstanding_launches(
      agent_path : String,
      session_transcripts : Array(String),
    ) : Array(Launch)
      all = launches(agent_path)
      open = unclosed(all.keys.to_set, [agent_path] + session_transcripts)
      all.values.select { |launch| open.includes?(launch.id) }
    end

    private def self.unclosed(ids : Set(String), paths : Array(String)) : Set(String)
      pending = ids
      paths.each do |path|
        break if pending.empty?
        pending -= closed(path)
      end
      pending
    end

    # Every transcript the subagent's session has had: the parent beside its
    # subagents directory, and one per identifier the ledger holds for the
    # session, which is how a /clear's new transcript is found.
    def self.session_transcripts(
      agent_path : String,
      ledger_session_id : Int64,
    ) : Array(String)
      session_dir = File.dirname(File.dirname(agent_path))
      project_dir = File.dirname(session_dir)
      paths = ["#{session_dir}.jsonl"]

      identifiers(ledger_session_id).each do |identifier|
        paths << File.join(project_dir, "#{identifier}.jsonl")
      end
      paths.uniq.select { |path| File.exists?(path) }
    rescue
      [] of String
    end

    # Whether the transcript has been left alone for at least `grace`. A
    # subagent woken by its work's notification writes within seconds, so a
    # quiet one is not about to be.
    def self.quiet?(path : String, grace : Time::Span) : Bool
      info = File.info?(path)
      return true unless info
      Time.utc - info.modification_time >= grace
    rescue
      false
    end

    private def self.identifiers(ledger_session_id : Int64) : Array(String)
      ledger = Database.ledger_database_path
      return [] of String unless File.exists?(ledger)

      ids = [] of String
      DB.open("sqlite3://#{ledger}?mode=ro") do |db|
        db.query(
          "SELECT session_identifier FROM ledger_session_identifiers " \
          "WHERE ledger_session_id = ?",
          ledger_session_id,
        ) do |rs|
          rs.each { ids << rs.read(String) }
        end
      end
      ids
    rescue
      [] of String
    end
  end
end
