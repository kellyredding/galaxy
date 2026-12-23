require "json"

module GalaxyAgents
  # Whether an agent recorded its own death.
  #
  # A subagent that dies on an API error writes a final record saying so and
  # then stops. `SubagentStop` never lands for these: measured across the 500
  # most recent transcripts, no error death has ever reached `stopped`, while
  # 486 clean completions all did. The dispatcher drops silently on any of
  # four conditions and from this side "never fired" and "fired without the
  # fields" look identical, so the transcript is the only place that outcome
  # exists, and reading it is the only recovery available.
  #
  # Deliberately narrow. This reports a death the agent itself declared; it
  # does not guess about silence. A transcript that stopped growing might
  # belong to an agent that died or to one that is thinking, and telling those
  # apart needs a threshold — which `stop_agent` would then make permanent,
  # because it will not move a terminal row back.
  module AgentOutcome
    # A death the agent wrote down, with the moment it happened.
    record ErrorDeath, message : String, died_at : String?

    # A cancellation the parent wrote down, with the moment it happened.
    record Cancellation, died_at : String

    DEFAULT_MESSAGE   = "Agent ended on an API error"
    CANCELLED_MESSAGE = "Agent stopped by request"

    # The marker a cancellation leaves in the parent transcript. Matched as a
    # literal before any line is parsed: these sessions reach several megabytes
    # and the sweep reads one per running row on every tick, so the common
    # answer — no match anywhere — has to cost a substring scan rather than a
    # parse of every record in the session.
    CANCEL_MARKER = "Successfully stopped task"

    # The stop writes the interruption into the agent's own transcript up to
    # 44 ms after the parent's record of it, over the 37 stops measured.
    STOP_TRAILS = 1.second

    DB_TIME = "%Y-%m-%d %H:%M:%S"

    # The transcript of an agent whose session transcript is known. It may not
    # exist yet: SubagentStart fires at about the moment it is created.
    def self.transcript_beside(
      parent_transcript_path : String, agent_id : String,
    ) : String?
      return nil unless parent_transcript_path.ends_with?(".jsonl")
      "#{parent_transcript_path.rchop(".jsonl")}/subagents/agent-#{agent_id}.jsonl"
    end

    def self.transcript_path(agent_id : String) : String?
      find_transcripts([agent_id])[agent_id]?
    end

    # projects/<project>/<session-uuid>/subagents/agent-<id>.jsonl, by agent id.
    # Several sessions can hold a copy; only the newest is still written to.
    def self.find_transcripts(agent_ids : Array(String)) : Hash(String, String)
      found = {} of String => String
      ids = agent_ids.reject(&.empty?)
      return found if ids.empty?

      root = GalaxyAgents::CLAUDE_CONFIG_DIR / "projects"
      dirs = Dir.glob("#{root}/*/*/subagents")
      ids.each do |id|
        copies = dirs.compact_map do |dir|
          path = "#{dir}/agent-#{id}.jsonl"
          File.info?(path).try { |info| {info.modification_time, path} }
        end
        if newest = copies.max_by?(&.[0])
          found[id] = newest[1]
        end
      end
      found
    rescue
      {} of String => String
    end

    # The death the agent declared, or nil for anything else.
    #
    # Every uncertain answer is nil — a clean final record, a missing file, an
    # unreadable one, a line that will not parse. Each of those means "not
    # proven dead", and the caller keeps the row.
    def self.error_death(
      agent_id : String,
      path : String? = transcript_path(agent_id),
    ) : ErrorDeath?
      return nil unless path

      last = last_line(path)
      return nil if last.nil? || last.empty?

      json = JSON.parse(last)
      return nil unless json["isApiErrorMessage"]?.try(&.as_bool?)

      ErrorDeath.new(
        message: error_text(json),
        died_at: normalized_timestamp(
          json["timestamp"]?.try(&.as_s?),
        ),
      )
    rescue
      nil
    end

    # Whether the parent recorded stopping this agent, and nothing happened to
    # the agent since. `last_seen` is when its row last started or waited.
    #
    # `SubagentStop` does not fire for a cancellation — spawning an agent,
    # killing it, and polling for eighteen seconds leaves the row `running`
    # with no stop event — so the database is never told and the row waits for
    # the owning process to die, a median of four days on measured data. The
    # parent's own transcript is the only place that outcome exists, which is
    # the situation `error_death` answers and the same remedy.
    #
    # Positive evidence, deliberately. A missing marker means "not proven
    # cancelled" and the caller keeps the row, exactly as for an unreadable
    # transcript. Nothing here infers a stop from silence, which is what rules
    # transcript staleness out: an agent cancelled a minute ago and one
    # thinking for a minute leave identical files.
    def self.cancellation(
      agent_id : String,
      path : String? = transcript_path(agent_id),
      last_seen : String? = nil,
    ) : Cancellation?
      return nil if agent_id.empty? || path.nil?

      parent = parent_transcript_path(path)
      return nil unless parent && File.exists?(parent)

      stopped = last_stop(parent, agent_id)
      return nil unless stopped

      # The row keeps whole seconds, so a tie can't be ordered and is kept.
      died_at = stopped.to_s(DB_TIME)
      return nil if last_seen && last_seen >= died_at
      return nil if active_after?(path, stopped + STOP_TRAILS)

      Cancellation.new(died_at: died_at)
    rescue
      nil
    end

    # When the parent last stopped this agent.
    #
    # Read from the TaskStop's own result: the marker's text and an agent's id
    # also share a line in a prompt that quotes both, or in a saved API request.
    private def self.last_stop(parent : String, agent_id : String) : Time?
      quoted_id = agent_id.to_json
      latest : Time? = nil

      File.each_line(parent) do |line|
        next unless line.includes?(CANCEL_MARKER) && line.includes?(quoted_id)

        entry = parse_object(line)
        result = entry.try(&.["toolUseResult"]?).try(&.as_h?)
        next unless entry && result
        next unless result["task_id"]?.try(&.as_s?) == agent_id
        next unless result["message"]?.try(&.as_s?).try(&.starts_with?(CANCEL_MARKER))

        at = record_time(entry)
        latest = at if at && (latest.nil? || at > latest)
      end
      latest
    end

    # Whether the agent wrote anything later than `time`. A record that can't
    # be read counts, since it may be one being written now.
    private def self.active_after?(path : String, time : Time) : Bool
      File.each_line(path) do |line|
        next if line.blank?
        entry = parse_object(line)
        return true unless entry
        at = record_time(entry)
        return true if at && at > time
      end
      false
    end

    private def self.parse_object(line : String) : Hash(String, JSON::Any)?
      JSON.parse(line).as_h?
    rescue JSON::ParseException
      nil
    end

    private def self.record_time(entry : Hash(String, JSON::Any)) : Time?
      entry["timestamp"]?.try(&.as_s?).try { |raw| Time.parse_rfc3339(raw).to_utc }
    rescue Time::Format::Error
      nil
    end

    # The session transcript that owns a subagent transcript.
    #
    # `…/<session>/subagents/agent-<id>.jsonl` sits beside `…/<session>.jsonl`,
    # so the parent is two directories up with the extension put back.
    private def self.parent_transcript_path(
      agent_path : String,
    ) : String?
      session_dir = File.dirname(File.dirname(agent_path))
      return nil if session_dir.empty? || session_dir == "."
      "#{session_dir}.jsonl"
    rescue
      nil
    end

    # Milliseconds from `started_at` to the declared death.
    #
    # Nil when either end is unreadable, so the caller falls back to its own
    # derivation rather than recording a number nothing supports.
    def self.duration_ms(
      started_at : String?, died_at : String?,
    ) : Int64?
      return nil unless started_at && died_at

      from = parse_db_time(started_at)
      to = parse_db_time(died_at)
      return nil unless from && to

      span = ((to - from).total_milliseconds).to_i64
      span < 0 ? nil : span
    rescue
      nil
    end

    # The last non-empty line, streamed.
    #
    # These transcripts reach several megabytes, and the sweep reads one per
    # running row on every tick, so the whole file must never be held.
    private def self.last_line(path : String) : String?
      last : String? = nil
      File.each_line(path) do |line|
        stripped = line.strip
        last = stripped unless stripped.empty?
      end
      last
    rescue
      nil
    end

    # What the agent said went wrong.
    #
    # Never nil: writing `failed` instead of `abandoned` is only worth doing
    # if it carries a reason, so this falls back rather than giving up.
    private def self.error_text(json : JSON::Any) : String
      if content = json["message"]?.try(&.["content"]?).try(&.as_a?)
        content.each do |block|
          next unless block["type"]?.try(&.as_s?) == "text"
          text = block["text"]?.try(&.as_s?)
          return text.strip if text && !text.strip.empty?
        end
      end

      if err = json["error"]?.try(&.as_s?)
        return "API error: #{err}" unless err.empty?
      end

      DEFAULT_MESSAGE
    end

    # Transcripts stamp RFC3339; the database stores
    # `YYYY-MM-DD HH:MM:SS` in UTC. Nil rather than a guess when it will not
    # parse, so the caller stamps its own time instead.
    private def self.normalized_timestamp(
      raw : String?,
    ) : String?
      return nil unless raw

      Time.parse_rfc3339(raw).to_utc.to_s(DB_TIME)
    rescue
      nil
    end

    private def self.parse_db_time(value : String) : Time?
      Time.parse_utc(value, DB_TIME)
    rescue
      nil
    end
  end
end
