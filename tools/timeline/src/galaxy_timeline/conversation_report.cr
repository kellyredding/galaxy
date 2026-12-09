module GalaxyTimeline
  # Prints a session's recent conversation for an agent that has lost its
  # context, within the size Claude Code shows of a command's output.
  class ConversationReport
    # Claude Code shows 30,000 characters of a command's output and saves the
    # rest to a file, so this leaves room for the shell's own lines.
    DEFAULT_MAX = 28_000

    # Earlier messages kept whole for as long as anything else can give.
    NEWEST_KEPT = 5

    # How short a text is cut, step by step, while the report is too long.
    MESSAGE_CUT    = 300
    EXCHANGE_CUTS  = [8000, 5000, 3000, 2000]
    LAST_DITCH_CUT = [1200, 700, 400]

    @exchanges : Array(Conversation::Turn)
    @latest : Conversation::Turn?
    @earlier : Array(Conversation::Message)

    # `max` of zero prints everything. `selector` names the session in the
    # command the report gives for seeing what it cut.
    def initialize(
      turns : Array(Conversation::Turn),
      exchanges : Int32,
      messages : Int32,
      @max : Int32,
      @selector : String,
    )
      @exchanges = turns.select(&.exchange?).last(exchanges)
      replied = turns.reverse.find { |t| t.reply && !t.check_in? }
      @latest = replied unless replied && @exchanges.includes?(replied)
      shown = @exchanges.flat_map { |t| Conversation.to_the_session(t) }
      recent = turns.flat_map { |t| Conversation.to_the_session(t) }.last(messages)
      @earlier = recent - shown
      @dropped = 0
      @cut_messages = 0
      @exchange_cut = nil.as(Int32?)
      @shortened = 0
    end

    def to_s(io : IO)
      io << fitted
    end

    private def fitted : String
      text = ""
      each_squeeze do
        text = render
        return text if @max <= 0 || utf16_size(text) <= @max
      end
      text
    end

    # The order things give way in: the oldest messages first, then the
    # longest parts of the exchanges.
    private def each_squeeze(&)
      yield
      while @cut_messages < @earlier.size - NEWEST_KEPT
        @cut_messages += 1
        yield
      end
      while @earlier.size - @dropped > NEWEST_KEPT
        @dropped += 1
        yield
      end
      EXCHANGE_CUTS.each { |cut| @exchange_cut = cut; yield }
      @cut_messages = @earlier.size
      yield
      while @dropped < @earlier.size
        @dropped += 1
        yield
      end
      LAST_DITCH_CUT.each { |cut| @exchange_cut = cut; yield }
    end

    private def render : String
      @shortened = 0
      body = String.build do |io|
        earlier(io)
        exchanges(io)
        latest(io)
      end
      return "No conversation is saved for this session yet.\n" if body.empty?

      String.build do |io|
        io << "# Recent conversation\n\n"
        io << "Oldest first, times local. Lines starting with > are what was said to you.\n\n"
        io << body.rstrip << '\n'
        cuts(io)
      end
    end

    private def earlier(io : IO)
      kept = @earlier.skip(@dropped)
      return if kept.empty?
      io << "## Earlier messages to you\n\n"
      kept.each_with_index do |message, i|
        cut = @dropped + i < @cut_messages ? MESSAGE_CUT : nil
        say(io, message, cut, dated: true)
      end
    end

    private def exchanges(io : IO)
      return if @exchanges.empty?
      count = @exchanges.size
      io << (count == 1 ? "## The last exchange\n\n" : "## The last #{count} exchanges\n\n")
      @exchanges.each_with_index do |turn, i|
        newest = @latest.nil? && i == count - 1
        io << "===== " << i + 1 << " of " << count << ", " << clock(turn.at, dated: true) << " =====\n\n"
        turn.messages.select(&.from.spoken?).each { |m| say(io, m, @exchange_cut, dated: false) }
        reply(io, turn, newest)
      end
    end

    private def latest(io : IO)
      return unless turn = @latest
      started = turn.messages.first?
      why =
        case started.try(&.from)
        when .nil?    then "with no prompt"
        when .notice? then "after a background notice"
        else               "to #{started.try(&.text.lines.first?)}"
        end
      io << "## Your latest reply\n\n" << clock(turn.replied_at, dated: true) << ", " << why << ".\n\n"
      reply(io, turn, newest: true)
    end

    private def say(io : IO, message : Conversation::Message, cut : Int32?, dated : Bool)
      io << "**" << speaker(message) << "**"
      io << ", while you worked" if message.mid_turn
      io << ", " << clock(message.at, dated) if dated || message.mid_turn
      io << ":\n"
      shorten(message.text, cut).each_line { |line| io << "> " << line << '\n' }
      io << '\n'
    end

    private def speaker(message : Conversation::Message) : String
      name = message.name
      case message.from
      when .owner? then "#{name || "The owner"} (drives this session)"
      when .agent? then name ? "Another agent (#{name})" : "Another agent"
      else              "The user"
      end
    end

    private def reply(io : IO, turn : Conversation::Turn, newest : Bool)
      if text = turn.reply
        cut = @exchange_cut.try { |c| newest ? c * 3 : c }
        io << "----- your reply, " << clock(turn.replied_at, dated: false) << " -----\n\n"
        io << shorten(text, cut) << "\n\n"
      else
        io << (turn.ended ? "(No reply: #{turn.ended.to_s.lchop("turn:")}.)" : "(No reply yet.)") << "\n\n"
      end
    end

    private def cuts(io : IO)
      return if @dropped == 0 && @shortened == 0
      left_out = [] of String
      left_out << "#{@dropped} earlier message#{"s" if @dropped != 1} left out" if @dropped > 0
      left_out << "#{@shortened} text#{"s" if @shortened != 1} shortened" if @shortened > 0
      io << "\nCut to fit: " << left_out.join(", ") << ". For all of it:\n"
      io << "galaxy-timeline conversation " << @selector << " --max-chars 0\n"
    end

    # Keeps the start and the end: an ask is usually at one or the other.
    private def shorten(text : String, cut : Int32?) : String
      return text if cut.nil? || text.size <= cut
      @shortened += 1
      head = cut * 2 // 3
      tail = cut - head
      "#{text[0, head].rstrip} [... #{text.size - cut} characters cut ...] #{text[-tail..].lstrip}"
    end

    private def clock(time : Time?, dated : Bool) : String
      return "time unknown" unless time
      time.to_local.to_s(dated ? "%b %-d %H:%M" : "%H:%M")
    end

    # Claude Code counts as JavaScript does, so an emoji is two.
    private def utf16_size(text : String) : Int32
      text.each_char.sum { |c| c.ord > 0xFFFF ? 2 : 1 }
    end
  end
end
