require "json"

module GalaxyTimeline
  # A session's saved turns read back as a conversation: who said what to the
  # agent, and what it replied.
  module Conversation
    # Whose words a message is.
    enum From
      # Typed by the person using the session.
      User
      # Sent by the program that owns a driven session.
      Owner
      # Sent by another agent.
      Agent
      # Something Claude Code reported, such as a background task ending.
      Notice
      # A slash command on its own.
      Command

      def spoken? : Bool
        user? || owner? || agent?
      end
    end

    record Part, from : From, text : String, name : String? = nil

    record Message,
      from : From,
      text : String,
      name : String?,
      at : Time?,
      mid_turn : Bool

    record Turn,
      at : Time?,
      messages : Array(Message),
      reply : String?,
      replied_at : Time?,
      ended : String? do
      # Someone spoke to the agent, rather than a notice or a command starting it.
      def exchange? : Bool
        messages.any?(&.from.spoken?)
      end

      # Galaxy's own check-ins after a reset or a resume. Their replies say
      # nothing about the work.
      def check_in? : Bool
        messages.any? && messages.all? { |m| m.from.command? && CHECK_INS.includes?(m.text) }
      end
    end

    CHECK_INS  = ["/handoff", "/galaxy:resume"]
    TURN_TYPES = [
      "turn:initiated", "turn:completed", "turn:continued",
      "turn:failed", "turn:interrupted", "turn:abandoned",
    ]

    # What joins several inbox messages into one prompt.
    SEPARATOR = "\n\n---\n\n"

    AGENT_TAGS   = /\A<(cross-session-message|agent-message)\b([^>]*)>/
    AGENT_INTRO  = /\AAnother Claude session sent a message|\A<system-reminder\b.*?(?:<cross-session-message|<agent-message|Another Claude session sent)/m
    NOTICE       = /\A<(?:task-notification|local-command-\w+|bash-\w+)\b|\A\[(?:SYSTEM NOTIFICATION|Cross-session )/
    REMINDER_TAG = /\A<system-reminder\b[^>]*>/
    COMMAND_TAG  = /\A<command-(?:name|message)>/

    LONE_COMMAND  = /\A\/[a-z][\w:-]*\z/i
    RESET_COMMAND = /\A\/(?:clear|compact|handoff|resume|galaxy:resume)\b/

    OWNER_POINTER = /\A(.+?) sent you (?:a message|1 note|\d+ notes)\. Read (?:it|them) with `galaxy-timeline message (\d+)`(?:, then quote (?:the|each) note before you respond to it)?\.\z/

    REVIEW_POINTER = /I've sent \d+ (?:scrollback|file) review notes?\. Read (?:it|them) with `galaxy-timeline message (\d+)`, then quote (?:the|each) note before you respond to it\./

    CUT_OFF_POINTER = /\AThe message I just sent you arrived cut off: .* Read the full text with `galaxy-timeline message (\d+)` and work from that instead of what you received\.\z/

    # Looks up a stored message by event id, given the event types allowed.
    alias Lookup = Proc(Int64, Array(String), JSON::Any?)

    # A session's recent turns, oldest first: enough to hold `exchanges`
    # exchanges and `messages` messages, when it has that many.
    def self.read(ledger_session_id : Int64, exchanges : Int32, messages : Int32) : Array(Turn)
      lookup = lookup_in(ledger_session_id)
      [500, 3000, 20_000].each do |limit|
        events = Database.list_events(
          ledger_session_id, event_types: TURN_TYPES, limit: limit, reverse: true)
        # Times are to the second, so events that share one go in the order saved.
        turns = turns_from(events.sort_by { |e| {e.occurred_at, e.id} }, lookup)
        return turns if events.size < limit
        next if turns.count(&.exchange?) < exchanges
        next if turns.sum { |t| to_the_session(t).size } < messages
        return turns
      end
      [] of Turn
    end

    # What the user or the session's owner said in a turn.
    def self.to_the_session(turn : Turn) : Array(Message)
      turn.messages.select { |m| m.from.user? || m.from.owner? }
    end

    # Only a message this same session was sent: a pointer naming any other
    # event is just text someone typed.
    private def self.lookup_in(ledger_session_id : Int64) : Lookup
      Lookup.new do |id, types|
        event = Database.get_event(id)
        if event && event.ledger_session_id == ledger_session_id && types.includes?(event.event_type)
          parse_detail(event.detail_data)
        end
      end
    end

    private def self.parse_detail(detail : String?) : JSON::Any?
      JSON.parse(detail) if detail
    rescue JSON::ParseException
      nil
    end

    # ----- turns -----

    private class Draft
      property at : Time?
      property prompt = ""
      property follow_ups = [] of {String, Time?}
      property reply : String?
      property replied_at : Time?
      property ended : String?
    end

    def self.turns_from(events : Array(Database::Event), lookup : Lookup) : Array(Turn)
      drafts = [] of Draft
      by_key = {} of String => Draft

      events.each do |event|
        key = event.duration_identifier
        draft = key ? by_key[key]? : nil
        unless draft
          draft = Draft.new
          draft.at = stamp(event.occurred_at)
          drafts << draft
          by_key[key] = draft if key
        end
        fill(draft, event)
      end

      drafts.map_with_index do |draft, i|
        later = drafts[i + 1, 3]? || [] of Draft
        Turn.new(
          at: draft.at,
          messages: messages_of(draft, later.map(&.prompt), lookup),
          reply: draft.reply,
          replied_at: draft.replied_at,
          ended: draft.ended,
        )
      end
    end

    private def self.fill(draft : Draft, event : Database::Event)
      detail = parse_detail(event.detail_data)
      prompt = detail.try(&.["user_message"]?).try(&.as_s?)
      draft.prompt = prompt if prompt && draft.prompt.empty?
      return if event.event_type == "turn:initiated"

      draft.ended = event.event_type
      draft.replied_at = stamp(event.occurred_at)
      reply = detail.try(&.["assistant_response"]?).try(&.as_s?)
      draft.reply = reply.strip if reply && !reply.blank?
      detail.try(&.["follow_up_messages"]?).try(&.as_a?).try &.each do |follow_up|
        content = follow_up["content"]?.try(&.as_s?)
        next unless content
        draft.follow_ups << {content, stamp(follow_up["timestamp"]?.try(&.as_s?))}
      end
    end

    # A message typed mid-turn is often saved again: as the turn's own prompt,
    # or as the prompt of a turn it was queued for.
    private def self.messages_of(
      draft : Draft, later_prompts : Array(String), lookup : Lookup,
    ) : Array(Message)
      messages = parts(draft.prompt, lookup).map do |part|
        Message.new(part.from, part.text, part.name, draft.at, mid_turn: false)
      end

      seen = (later_prompts << draft.prompt).map { |text| bare(text) }.to_set
      draft.follow_ups.each do |(content, at)|
        next unless seen.add?(bare(content))
        parts(content, lookup).each do |part|
          messages << Message.new(part.from, part.text, part.name, at, mid_turn: true)
        end
      end
      messages
    end

    private def self.bare(text : String) : String
      text.strip.gsub(/<\/?(?:cross-session-message|agent-message)\b[^>]*>/, "").strip
    end

    private def self.stamp(text : String?) : Time?
      return nil unless text
      return Time.parse_rfc3339(text) if text.includes?('T')
      Time.parse_utc(text, "%Y-%m-%d %H:%M:%S")
    rescue Time::Format::Error
      nil
    end

    # ----- whose words -----

    # A prompt split into whose words it holds. Claude Code puts an agent's
    # message or a notice in a tag at the start, and everything after such a
    # tag is taken as its own: text in it can imitate the closing tag, and an
    # agent's words must never read as the user's.
    def self.parts(prompt : String, lookup : Lookup) : Array(Part)
      return [Part.new(From::Agent, prompt.strip)] if AGENT_INTRO.matches?(prompt.strip)

      text = without_reminders(prompt)
      return [] of Part if text.empty?

      if tag = AGENT_TAGS.match(text)
        return [Part.new(From::Agent, inside(text, tag), sender(tag[2]))]
      end
      return [Part.new(From::Notice, text)] if NOTICE.matches?(text)

      text = command_line(text) if COMMAND_TAG.matches?(text)
      if LONE_COMMAND.matches?(text) || RESET_COMMAND.matches?(text)
        return [Part.new(From::Command, text)]
      end

      if cut_off = CUT_OFF_POINTER.match(text)
        if whole = lookup.call(cut_off[1].to_i64, ["prompt:truncated"]).try(&.["message"]?).try(&.as_s?)
          return own_words(whole, lookup)
        end
      end
      own_words(text, lookup)
    end

    # The user's words, and any pointers the session's owner sent among them.
    private def self.own_words(text : String, lookup : Lookup) : Array(Part)
      segments = text.split(SEPARATOR)
      unless segments.any? { |s| OWNER_POINTER.matches?(s.strip) }
        return [Part.new(From::User, with_reviews(text, lookup).strip)]
      end

      parts = [] of Part
      segments.each do |segment|
        if pointer = OWNER_POINTER.match(segment.strip)
          parts << owner_part(segment.strip, pointer, lookup)
        elsif (last = parts.last?) && last.from.user?
          parts[-1] = Part.new(From::User, last.text + SEPARATOR + with_reviews(segment, lookup).strip)
        else
          parts << Part.new(From::User, with_reviews(segment, lookup).strip)
        end
      end
      parts
    end

    private def self.owner_part(text : String, pointer : Regex::MatchData, lookup : Lookup) : Part
      detail = pointer[2].to_i64?.try { |id| lookup.call(id, ["session.input:sent"]) }
      message = detail.try(&.["message"]?).try(&.as_s?)
      owner = detail.try(&.["owner"]?).try(&.as_s?)
      Part.new(From::Owner, message.try(&.strip) || text, one_line(owner || pointer[1]))
    end

    # A review's notes are the user's own words, kept on the timeline.
    private def self.with_reviews(text : String, lookup : Lookup) : String
      text.gsub(REVIEW_POINTER) do |pointer, match|
        id = match[1].to_i64?
        detail = id.try { |i| lookup.call(i, ["scrollback:reviewed", "files:reviewed"]) }
        detail.try(&.["message"]?).try(&.as_s?) || pointer
      end
    end

    private def self.without_reminders(prompt : String) : String
      text = prompt.strip
      while REMINDER_TAG.matches?(text)
        close = text.index("</system-reminder>")
        return "" unless close
        text = text[(close + "</system-reminder>".size)..].strip
      end
      text
    end

    private def self.inside(text : String, tag : Regex::MatchData) : String
      body = text[tag[0].size..]
      if close = body.rindex("</#{tag[1]}>")
        body = body[0, close]
      end
      body.strip
    end

    private def self.sender(attributes : String) : String?
      name = attributes.match(/\bfrom-name="([^"]*)"/) || attributes.match(/\bfrom="([^"]*)"/)
      name.try { |m| one_line(m[1]) }
    end

    # `<command-name>/x</command-name>` and its arguments, as it was typed.
    private def self.command_line(text : String) : String
      name = text.match(/<command-name>\s*(.*?)\s*<\/command-name>/m).try(&.[1])
      return text unless name
      args = text.match(/<command-args>\s*(.*?)\s*<\/command-args>/m).try(&.[1]) || ""
      "/#{name.lchop('/')} #{args}".strip
    end

    private def self.one_line(name : String) : String
      name.gsub(/\s+/, " ").strip[0, 60]
    end
  end
end
