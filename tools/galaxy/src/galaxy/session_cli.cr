require "json"
require "option_parser"

module Galaxy
  # `galaxy session`: lets another program create, drive and watch Galaxy
  # sessions. Galaxy only delivers input, publishes events and enforces the
  # owner's lock; everything a driver decides stays with the driver.
  #
  # CONTRACT with Galaxy.app (the Swift side implements against this).
  #
  # Requests: one envelope line on galaxy.sock, one reply line back.
  #   {"v":1,"event":"session.<op>","ledger_session_id":0,
  #    "session_identifiers":[],"ts":<unix>,"detail_data":{...}}
  # Every reply is a JSON object: {"ok":true,...} or {"ok":false,"error":"…"}.
  # The envelope also carries "ack":true, "accept_by_ms" and "request_id":
  # Galaxy answers {"ack":true} first when it reads the request by then, and
  # otherwise refuses it unrun with error_type "expired" (socket_client.cr).
  #   session.create  {directory, persona?, name?, owner, placement?, settings?}
  #                   -> {ok, id, token, name, owner, marker_id?}
  #       settings is a JSON object as a string, kept as written: Galaxy
  #       merges it into the session's Claude Code settings on every launch.
  #       placement {"under": "<marker id>"} files it there (sidebar_cli.cr
  #       holds the sidebar's own requests: layout, move and markers).
  #   session.lock    {id, token}               -> {ok, id, locked:true}
  #       Already locked: the same answer, nothing recorded.
  #   session.release {id, token}               -> {ok, id, locked:false}
  #   session.send    {id, token, input}        -> {ok, id, input_id, duplicate}
  #       input: {"id": s, "message": s}
  #            | {"id": s, "summary"?: s, "notes": [{"quote","note"}]}
  #       Answered on acceptance (token, lock, input, id checked); recording
  #       and delivery follow, reported on the watch stream as
  #       session.input:sent (detail carries input_id) or
  #       session.input:failed {input_id}. A sent one with no sign the session
  #       took it records session.input:unconfirmed {input_id, sent_event_id},
  #       then session.input:confirmed (same fields) if one comes late.
  #       A resent id with the same content is a duplicate (nothing happens);
  #       with different content, refused.
  #   session.discard {id, token, input_id}     -> {ok, id, input_id}
  #       Needs the lock. Takes an unconfirmed message the owner sent out of
  #       the session's inbox; any other is refused, one the session has since
  #       taken as already taken. Recorded as
  #       session.input:discarded {input_id, sent_event_id}.
  #   session.clear   {id, token}               -> {ok, id}
  #   session.resume  {id, token, stop_holder}  -> {ok, id, accepted:true}
  #       held elsewhere, no stop_holder -> {ok:false, error, holder_pid}
  #       Answered once decided; the resume follows, reported as
  #       session:resumed or session.resume:failed {error}.
  #   session.stop    {id, token}               -> {ok, id}
  #   session.dismiss {id, token}               -> {ok, id, dismissed:true}
  #       Needs the lock and a stopped session; already dismissed answers
  #       the same. Recorded as session:dismissed {initiated_by}; watchers
  #       get that line, then Galaxy hangs up.
  #   session.restore {id, token}               -> {ok, id, dismissed:false}
  #       Back in the sidebar, stopped, still locked, without taking focus;
  #       already open answers the same. Recorded as session:restored.
  #   session.rename  {id, token, name}         -> {ok, id, name}
  #       Token only, no lock: a name is a label, not input or the process.
  #       Recorded as session:renamed {name, previous_name, initiated_by},
  #       unless the name is the one it already has.
  #   session.whoami  {ledger_session_ids}      -> {ok, session}
  #       The caller's own session: the first open session, driven or not,
  #       holding one of these ledger sessions (nearest first). Lists nothing.
  #   session.status  {id}                      -> {ok, session}
  #   session.list    {owner?, include_dismissed} -> {ok, sessions:[session]}
  #   session: {id, name, owner, locked, last_locked_at, last_released_at,
  #     last_released_by ("owner"|"user"|null), running, in_turn,
  #     running_agents, waiting_agents, waiting_on [{agent, task, age_s}],
  #     inbox_depth, context_percentage, directory, persona,
  #     ledger_session_id, claude_session_id, dismissed}; times ISO 8601 UTC.
  #   status answers for a dismissed session too, with dismissed:true.
  #
  # Input ready: a driven session records session:input-ready {opening_event_id
  # (row id|null), released_by_hand?, released_by? ("user"|"owner")} the first
  # time after each launch it can take a prompt: after a persona's opening turn
  # or Galaxy's /galaxy:resume turn, at once otherwise. A locked one whose
  # /galaxy:resume was not taken records session:input-held {reason:
  # "resume_started_no_turn", submit_outcome: "unconfirmed"|"abandoned"}
  # instead and holds its inbox until a turn starts or its lock is released
  # (then input-ready with released_by, its queue paused until it is locked
  # again). new and resume wait for input-ready, input-held or session:exited
  # on the watch socket unless --no-wait.
  #
  # A reset not typed: Galaxy blanks the terminal before a /clear or /compact,
  # and with nothing drawn back types nothing and records
  # session:reset-failed {command, reason: "nothing_drawn",
  # inbox: "released"|"held"}: released when the session is locked (the reset
  # and its /handoff dropped), else held until it is run in its terminal.
  #
  # Watching: galaxy-watch.sock, one connection per subscriber.
  #   client -> {"v":1,"subscribe":"<galaxy session id>"}   (then only reads)
  #   server -> {"v":1,"subscribed":"<id>"}  or  {"v":1,"error":"…"}, close
  #     ("session dismissed <id>" when the session has been dismissed)
  #   server -> one WatchLine per event for that session:
  #   {"v":1,"event_id":<row id|null>,"type":"turn:completed",
  #    "session_id":"<id>","occurred_at":"2026-11-20T19:39:20Z"}
  #   type is the envelope event with any "timeline." prefix removed;
  #   event_id is that envelope's ref (the row id) for timeline.* events,
  #   null otherwise. Events with no row to read carry "detail":{...}.
  #   A slow subscriber may be disconnected; it reconnects and backfills,
  #   so dropping is always safe.
  #   In place of an id, {"v":1,"subscribe":"sidebar"|"layout"} follows one
  #   stream. "layout" sends "layout:changed" when sidebar.layout's answer
  #   changes; layout:connected and layout:disconnected are the command's own.
  #   A named stream has nothing to backfill, so its reader reads again instead.
  module SessionCLI
    class Failure < Exception
      getter exit_code : Int32

      def initialize(message : String, @exit_code : Int32 = 1)
        super(message)
      end
    end

    EXIT_TIMEOUT   = 2
    EXIT_DISMISSED = 3
    # Refusals a program acts on, by the reply's error_type.
    EXIT_NOT_YOURS = 4
    EXIT_BUSY      = 5
    ERROR_EXITS    = {"not_yours" => EXIT_NOT_YOURS, "sidebar_busy" => EXIT_BUSY}
    # new and resume, when the resume started no turn and Galaxy holds input.
    EXIT_HELD = ReadyWait::EXIT_HELD
    # Galaxy never took the request (nothing done), or took it and didn't
    # answer (it will still run).
    EXIT_NOT_TAKEN    = SocketClient::NotTaken::EXIT_CODE
    EXIT_NOT_ANSWERED = SocketClient::NotAnswered::EXIT_CODE

    FULL_ID      = /\A[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}\z/
    MIN_SHORT_ID = 6

    # The ids a short id could mean: those starting or ending with it, in any
    # case. A+ shows a session by the last 8 characters of its id.
    def self.matching(short : String, ids : Array(String)) : Array(String)
      wanted = short.upcase
      ids.select { |id| id.upcase.starts_with?(wanted) || id.upcase.ends_with?(wanted) }
    end

    def self.run(args : Array(String))
      sub = args.first?
      rest = args.size > 1 ? args[1..] : [] of String
      case sub
      when nil, "help", "-h", "--help" then puts help
      when "new"                       then cmd_new(rest)
      when "lock"                      then cmd_token_op("lock", rest)
      when "release"                   then cmd_token_op("release", rest)
      when "clear"                     then cmd_token_op("clear", rest)
      when "stop"                      then cmd_token_op("stop", rest)
      when "dismiss"                   then cmd_token_op("dismiss", rest)
      when "restore"                   then cmd_token_op("restore", rest)
      when "rename"                    then cmd_rename(rest)
      when "resume"                    then cmd_resume(rest)
      when "send"                      then cmd_send(rest)
      when "discard"                   then cmd_discard(rest)
      when "status"                    then cmd_status(rest)
      when "whoami"                    then cmd_whoami(rest)
      when "list"                      then cmd_list(rest)
      when "layout"                    then SidebarCLI.layout(rest)
      when "move"                      then SidebarCLI.session_move(rest)
      when "read"                      then cmd_read(rest)
      when "wait"                      then cmd_watch(rest, stop_on_first: true)
      when "watch"                     then cmd_watch(rest, stop_on_first: false)
      else
        fail("unknown session command '#{sub}'. Run 'galaxy session help' for usage")
      end
    rescue ex : Failure
      STDERR.puts "Error: #{ex.message}"
      exit(ex.exit_code)
    end

    # --- commands ---

    private def self.cmd_new(args : Array(String))
      dir = Dir.current
      persona : String? = nil
      name : String? = nil
      owner : String? = nil
      wait = true
      timeout : Time::Span? = nil
      under : String? = nil
      settings : String? = nil
      parse(args, "new") do |p|
        p.on("--dir=DIR", "Working directory (default: current)") { |v| dir = v }
        p.on("--persona=NAME", "claude-persona persona") { |v| persona = v }
        p.on("--name=NAME", "Session name shown in Galaxy") { |v| name = v }
        p.on("--as=OWNER", "Owner name (required)") { |v| owner = v }
        p.on("--under=MARKER", "File it at the end of this marker's section") { |v| under = v }
        p.on("--settings=JSON", "Claude Code settings, a JSON object, merged into the session's own") { |v| settings = v }
        p.on("--no-wait", "Answer at once, without waiting for the session to take input") { wait = false }
        p.on("--timeout=SECONDS", "Stop waiting after this long (exit #{EXIT_TIMEOUT})") { |v| timeout = seconds(v) }
      end

      owner_name = owner.try(&.strip)
      fail("--as OWNER is required") if owner_name.nil? || owner_name.empty?
      directory = Path[dir].expand(home: true).to_s
      fail("no such directory: #{directory}") unless Dir.exists?(directory)
      if p = persona
        fail("no persona named '#{p}'") unless CLI.persona_file_exists?(p)
      end

      settings.try { |v| fail("--settings needs a JSON object") unless json_object?(v) }

      detail = {"directory" => JSON::Any.new(directory), "owner" => JSON::Any.new(owner_name)}
      persona.try { |v| detail["persona"] = JSON::Any.new(v) }
      settings.try { |v| detail["settings"] = JSON::Any.new(v) }
      name.try { |v| detail["name"] = JSON::Any.new(v) }
      if marker = under
        marker_id = SidebarCLI::Resolver.new.id(marker, "marker", "--under")
        detail["placement"] = JSON::Any.new({"under" => JSON::Any.new(marker_id)})
      end
      reply = request("session.create", detail)
      return print_reply(reply) unless wait
      # A new session has no earlier rows, so everything it records counts.
      finish_waiting(reply, reply["id"].as_s, 0_i64, timeout)
    end

    private def self.json_object?(text : String) : Bool
      !JSON.parse(text).as_h?.nil?
    rescue JSON::ParseException
      false
    end

    private def self.cmd_token_op(op : String, args : Array(String))
      id, token = id_and_token(args, op)
      print_reply(request("session.#{op}", token_detail(id, token)))
    end

    private def self.cmd_rename(args : Array(String))
      name : String? = nil
      id, token = id_and_token(args, "rename") do |p|
        p.on("--name=NAME", "The new name shown in Galaxy (required)") { |v| name = v }
      end
      new_name = name.try(&.strip)
      fail("rename needs --name") if new_name.nil? || new_name.empty?
      detail = token_detail(id, token)
      detail["name"] = JSON::Any.new(new_name)
      print_reply(request("session.rename", detail))
    end

    private def self.cmd_resume(args : Array(String))
      stop_holder = false
      wait = true
      timeout : Time::Span? = nil
      id, token = id_and_token(args, "resume") do |p|
        p.on("--stop-holder", "Stop a process still holding the conversation") { stop_holder = true }
        p.on("--no-wait", "Answer at once, without waiting for the session to take input") { wait = false }
        p.on("--timeout=SECONDS", "Stop waiting after this long (exit #{EXIT_TIMEOUT})") { |v| timeout = seconds(v) }
      end
      # Taken before asking, so the earlier launches' input-ready rows can't
      # end the wait.
      cursor = wait ? resume_cursor(id) : 0_i64
      detail = token_detail(id, token)
      detail["stop_holder"] = JSON::Any.new(stop_holder)
      reply = request("session.resume", detail)
      return print_reply(reply) unless wait
      finish_waiting(reply, id, cursor, timeout)
    end

    private def self.cmd_send(args : Array(String))
      positional = [] of String
      id, token = id_and_token(args, "send", positional)
      path = positional.first? || fail("send needs a JSON file: galaxy session send <id> --token T <file.json>")
      fail("no such file: #{path}") unless File.file?(path)

      case parsed = InputFile.parse(File.read(path))
      in Array(String)
        STDERR.puts "Error: #{path} is not a valid input file:"
        parsed.each { |problem| STDERR.puts "  #{problem}" }
        STDERR.puts InputFile::SHAPES
        exit(1)
      in InputFile::Parsed
        detail = token_detail(id, token)
        detail["input"] = JSON::Any.new(parsed.to_detail)
        print_reply(request("session.send", detail))
      end
    end

    private def self.cmd_discard(args : Array(String))
      input : String? = nil
      id, token = id_and_token(args, "discard") do |p|
        p.on("--input=INPUT_ID", "The unconfirmed message's input id (required)") { |v| input = v }
      end
      input_id = input.try(&.strip)
      fail("discard needs --input") if input_id.nil? || input_id.empty?
      detail = token_detail(id, token)
      detail["input_id"] = JSON::Any.new(input_id)
      print_reply(request("session.discard", detail))
    end

    private def self.cmd_status(args : Array(String))
      id = single_id(args, "status")
      reply = request("session.status", {"id" => JSON::Any.new(id)})
      puts (reply["session"]? || reply).to_json
    end

    private def self.cmd_whoami(args : Array(String))
      parse(args, "whoami") { }
      candidates = SelfLocator.candidates(
        Process.pid.to_i64,
        ENV["CLAUDE_CLI_SESSION_ID"]?,
        ->SelfLocator.process_info(Int64),
        ->SelfLocator.ledger_lookup(String, String),
      )
      if candidates.empty?
        fail("not running inside a Claude Code session the ledger knows")
      end
      ids = JSON::Any.new(candidates.map { |c| JSON::Any.new(c) })
      reply = request("session.whoami", {"ledger_session_ids" => ids})
      puts (reply["session"]? || reply).to_json
    end

    private def self.cmd_list(args : Array(String))
      owner : String? = nil
      include_dismissed = false
      parse(args, "list") do |p|
        p.on("--owner=NAME", "Only sessions this owner created") { |v| owner = v }
        p.on("--include-dismissed", "Include dismissed sessions") { include_dismissed = true }
      end
      detail = {"include_dismissed" => JSON::Any.new(include_dismissed)}
      owner.try { |v| detail["owner"] = JSON::Any.new(v) }
      reply = request("session.list", detail)
      puts({"sessions" => reply["sessions"]? || JSON::Any.new([] of JSON::Any)}.to_json)
    end

    private def self.cmd_read(args : Array(String))
      after = 0_i64
      limit = TimelineReader::DEFAULT_LIMIT
      ledger_id : Int64? = nil
      positional = [] of String
      parse(args, "read", positional) do |p|
        p.on("--after=EVENT_ID", "Only events after this id") { |v| after = event_id(v, "--after") }
        p.on("--limit=N", "Most events to return (default #{limit})") do |v|
          n = v.to_i?
          fail("--limit needs a positive number") if n.nil? || n <= 0
          limit = n
        end
        p.on("--ledger-session-id=N", "Read without asking Galaxy (works while it is down)") do |v|
          ledger_id = v.to_i64? || fail("--ledger-session-id needs a number")
        end
      end
      id = positional.first? || fail("read needs a session id")

      # With --ledger-session-id the id is never looked up, so it isn't resolved
      # either: that path works while Galaxy is down.
      lsid = ledger_id || ledger_session_id(resolve_id(id))
      events = if l = lsid
                 TimelineReader.events(l, after, limit) || fail("could not read the timeline (is galaxy-timeline installed at #{TIMELINE_BIN}?)")
               else
                 [] of JSON::Any # Claude Code has not started yet: nothing recorded
               end
      puts({"events" => events.map { |e| TimelineReader.readable(e) }}.to_json)
    end

    private def self.cmd_watch(args : Array(String), stop_on_first : Bool)
      name = stop_on_first ? "wait" : "watch"
      after : Int64? = nil
      events : String? = nil
      timeout : Time::Span? = nil
      positional = [] of String
      parse(args, name, positional) do |p|
        p.on("--after=EVENT_ID", "Backfill events after this id first") { |v| after = event_id(v, "--after") }
        p.on("--events=TYPES", "Comma list of types; a trailing * matches a prefix") { |v| events = v }
        if stop_on_first
          p.on("--timeout=SECONDS", "Give up after this long (exit #{EXIT_TIMEOUT})") do |v|
            seconds = v.to_f? || fail("--timeout needs a number of seconds")
            timeout = seconds.seconds
          end
        end
      end
      raw = positional.first? || fail("#{name} needs a session id")
      client = if raw.in?(SIDEBAR, LAYOUT)
                 fail("--after doesn't apply to the #{raw}, which has no timeline") if after
                 stream_watch_client(raw, STDOUT, EventFilter.new(events), stop_on_first, timeout)
               else
                 watch_client(resolve_id(raw), STDOUT, EventFilter.new(events), stop_on_first, timeout)
               end
      case client.run(after)
      in WatchClient::Outcome::Matched      then exit(0)
      in WatchClient::Outcome::OutputClosed then exit(0)
      in WatchClient::Outcome::TimedOut     then exit(EXIT_TIMEOUT)
      in WatchClient::Outcome::Failed       then exit(1)
      in WatchClient::Outcome::Dismissed    then exit(stop_on_first ? EXIT_DISMISSED : 0)
      end
    end

    # --- waiting for input ---

    # Prints the reply with what the wait found: opening_event_id once the
    # session can take its first prompt, or input_ready:false and a reason
    # (the reply still carries the id and token a driver needs).
    private def self.finish_waiting(reply : JSON::Any, id : String, after : Int64, timeout : Time::Span?)
      case result = await_input_ready(id, after, timeout)
      in ReadyWait::Ready
        opening = result.opening_event_id.try { |v| JSON::Any.new(v) } || JSON::Any.new(nil)
        print_reply(reply, {"opening_event_id" => opening})
      in ReadyWait::NotReady
        print_reply(reply, {"input_ready" => JSON::Any.new(false)})
        STDERR.puts "Error: #{result.message}"
        exit(result.exit_code)
      end
    end

    private def self.await_input_ready(id : String, after : Int64, timeout : Time::Span?) : ReadyWait::Ready | ReadyWait::NotReady
      output = IO::Memory.new
      client = watch_client(id, output, EventFilter.new(ReadyWait::FILTER), true, timeout)
      case client.run(after)
      in WatchClient::Outcome::Matched
        line = output.to_s.lines.last?.try { |l| WatchLine.parse?(l) }
        return ReadyWait::NotReady.new("could not read the event that ended the wait", 1) unless line
        ReadyWait.decide(line.type, line.detail || row_detail(id, line.event_id))
      in WatchClient::Outcome::TimedOut
        ReadyWait::NotReady.new("timed out waiting for the session to be ready for input", EXIT_TIMEOUT)
      in WatchClient::Outcome::Dismissed
        ReadyWait::NotReady.new("the session was dismissed before it was ready for input", EXIT_DISMISSED)
      in WatchClient::Outcome::Failed, WatchClient::Outcome::OutputClosed
        ReadyWait::NotReady.new("could not watch the session to see it become ready for input", 1)
      end
    end

    # The newest row before a resume, so the wait counts only what this
    # launch records.
    private def self.resume_cursor(id : String) : Int64
      lsid = session_status?(id).try(&.["ledger_session_id"]?).try(&.as_i64?)
      return 0_i64 unless lsid
      TimelineReader.latest_id(lsid) ||
        fail("could not read the session's timeline to tell this resume's events from earlier ones; pass --no-wait to skip waiting")
    end

    # A timeline row's detail, for a line that arrived without one.
    private def self.row_detail(id : String, event_id : Int64?) : JSON::Any?
      return nil unless event_id
      lsid = session_status?(id).try(&.["ledger_session_id"]?).try(&.as_i64?)
      return nil unless lsid
      row = TimelineReader.events(lsid, event_id - 1, 1).try(&.first?)
      row.try { |r| TimelineReader.readable(r)["detail"] }
    end

    # The ledger session id is looked up lazily and kept: a brand-new session
    # has none until Claude Code starts.
    private def self.watch_client(
      id : String,
      output : IO,
      filter : EventFilter,
      stop_on_first : Bool,
      timeout : Time::Span?,
    ) : WatchClient
      lsid : Int64? = nil
      resolve = -> { lsid ||= session_status?(id).try(&.["ledger_session_id"]?).try(&.as_i64?) }
      backfill = ->(cursor : Int64) do
        if l = resolve.call
          TimelineReader.events(l, cursor, WatchClient::BACKFILL_PAGE).try(&.compact_map { |e| WatchLine.from_timeline(e, id) })
        else
          [] of WatchLine # no ledger session yet: nothing recorded to fill in
        end
      end
      # 0 when Galaxy says nothing has been recorded yet, so a later
      # reconnect fills in from the start rather than from whatever is
      # newest by then; nil when that cannot be told.
      latest = -> do
        if l = resolve.call
          TimelineReader.latest_id(l)
        elsif status = session_status?(id)
          status["ledger_session_id"]?.try(&.raw.nil?) ? 0_i64 : nil
        end
      end

      WatchClient.new(
        id, output, filter, backfill, latest,
        stop_on_first: stop_on_first,
        deadline: timeout.try { |t| Time.monotonic + t },
      )
    end

    # A named stream is live only, since nothing records it to fill a gap from.
    private def self.stream_watch_client(
      name : String,
      output : IO,
      filter : EventFilter,
      stop_on_first : Bool,
      timeout : Time::Span?,
    ) : WatchClient
      WatchClient.new(
        name, output, filter,
        ->(_cursor : Int64) { ([] of WatchLine).as(Array(WatchLine)?) },
        -> { nil.as(Int64?) },
        stop_on_first: stop_on_first,
        deadline: timeout.try { |t| Time.monotonic + t },
        announces_connection: name == LAYOUT,
      )
    end

    # --- plumbing ---

    # Names `watch` and `wait` take in place of a session id.
    SIDEBAR = "sidebar"
    LAYOUT  = "layout"

    private def self.seconds(value : String) : Time::Span
      s = value.to_f?
      fail("--timeout needs a positive number of seconds") if s.nil? || s <= 0
      s.seconds
    end

    def self.request(
      event : String,
      detail : Hash(String, JSON::Any),
      timing : SocketClient::Timing = SocketClient::Timing.new,
      path : String = SocketClient.socket_path,
    ) : JSON::Any
      reply = begin
        SocketClient.request(event, detail, timing, path)
      rescue ex : SocketClient::NotRunning
        fail(ex.message.to_s)
      rescue ex : SocketClient::NotTaken
        raise Failure.new(ex.message.to_s, ex.exit_code)
      rescue ex : SocketClient::NotAnswered
        raise Failure.new(ex.message.to_s, ex.exit_code)
      rescue SocketClient::NoReply
        fail("Galaxy did not answer #{event}: this Galaxy may not support driven sessions")
      end
      unless reply["ok"]?.try(&.as_bool?)
        code = reply["error_type"]?.try(&.as_s?).try { |t| ERROR_EXITS[t]? } || 1
        raise Failure.new(reply["error"]?.try(&.as_s?) || "Galaxy refused #{event}", code)
      end
      reply
    end

    # The reply minus its ok flag: what a driver acts on.
    def self.print_reply(reply : JSON::Any, extra = {} of String => JSON::Any)
      fields = reply.as_h.reject { |k, _| k == "ok" }.merge(extra)
      puts fields.to_json
    end

    private def self.ledger_session_id(id : String) : Int64?
      request("session.status", {"id" => JSON::Any.new(id)})["session"]?
        .try(&.["ledger_session_id"]?).try(&.as_i64?)
    end

    # For a watcher that keeps going through a Galaxy restart: the session's
    # status, or nil when Galaxy cannot answer.
    private def self.session_status?(id : String) : JSON::Any?
      reply = SocketClient.request?("session.status", {"id" => JSON::Any.new(id)})
      return nil unless reply && reply["ok"]?.try(&.as_bool?)
      reply["session"]?
    end

    private def self.token_detail(id : String, token : String) : Hash(String, JSON::Any)
      {"id" => JSON::Any.new(id), "token" => JSON::Any.new(token)}
    end

    private def self.id_and_token(
      args : Array(String),
      name : String,
      positional : Array(String) = [] of String,
      &extra : OptionParser ->
    ) : {String, String}
      token = ENV["GALAXY_SESSION_TOKEN"]?
      parse(args, name, positional) do |p|
        p.on("--token=TOKEN", "The token session new returned (or GALAXY_SESSION_TOKEN)") { |v| token = v }
        extra.call(p)
      end
      raw = positional.shift? || fail("#{name} needs a session id")
      t = token
      fail("#{name} needs --token (or GALAXY_SESSION_TOKEN)") if t.nil? || t.empty?
      {resolve_id(raw), t}
    end

    # A full id as given; a shorter one is looked up among the driven sessions,
    # dismissed ones included, and must name exactly one.
    private def self.resolve_id(raw : String) : String
      return raw if raw.matches?(FULL_ID)
      if raw.size < MIN_SHORT_ID
        fail("a short session id needs at least #{MIN_SHORT_ID} characters: '#{raw}'")
      end
      reply = request("session.list", {"include_dismissed" => JSON::Any.new(true)})
      ids = reply["sessions"]?.try(&.as_a?).try(&.compact_map(&.["id"]?.try(&.as_s?))) || [] of String
      matches = matching(raw, ids)
      case matches.size
      when 1 then matches.first
      when 0 then fail("no driven session's id starts or ends with '#{raw}'")
      else        fail("'#{raw}' matches #{matches.size} sessions (#{matches.join(", ")}); give more of the id")
      end
    end

    private def self.id_and_token(args : Array(String), name : String, positional : Array(String) = [] of String) : {String, String}
      id_and_token(args, name, positional) { }
    end

    private def self.single_id(args : Array(String), name : String) : String
      positional = [] of String
      parse(args, name, positional) { }
      resolve_id(positional.first? || fail("#{name} needs a session id"))
    end

    def self.parse(
      args : Array(String),
      name : String,
      positional : Array(String) = [] of String,
      command : String = "session",
      &block : OptionParser ->
    )
      parser = OptionParser.new do |p|
        p.banner = "Usage: galaxy #{command} #{name} [options]"
        block.call(p)
        p.on("-h", "--help", "Show this help") do
          puts p
          exit(0)
        end
        p.invalid_option { |flag| fail("unknown flag '#{flag}' for #{command} #{name}") }
        p.missing_option { |flag| fail("#{flag} needs a value") }
        p.unknown_args { |before, after| positional.concat(before).concat(after) }
      end
      parser.parse(args.dup)
    end

    private def self.event_id(value : String, flag : String) : Int64
      id = value.to_i64?
      fail("#{flag} needs an event id") if id.nil? || id < 0
      id
    end

    def self.fail(message : String) : NoReturn
      raise Failure.new(message)
    end

    def self.help : String
      <<-HELP
      galaxy session - Drive Galaxy sessions from another program

      #{SidebarCLI::GUIDANCE}

      USAGE:
        galaxy session new --as OWNER [--dir DIR] [--persona NAME] [--name NAME]
                               [--under MARKER] [--settings JSON] [--no-wait]
                               [--timeout SECONDS]
        galaxy session send   <id> --token T <file.json>
        galaxy session discard <id> --token T --input INPUT_ID
        galaxy session lock    <id> --token T
        galaxy session release <id> --token T
        galaxy session clear   <id> --token T
        galaxy session resume  <id> --token T [--stop-holder] [--no-wait] [--timeout SECONDS]
        galaxy session stop    <id> --token T
        galaxy session dismiss <id> --token T
        galaxy session restore <id> --token T
        galaxy session rename  <id> --token T --name NAME
        galaxy session status  <id>
        galaxy session whoami
        galaxy session list    [--owner NAME] [--include-dismissed]
        galaxy session layout  [--as NAME] [--json]
        galaxy session move    <id> (--under MARKER [--first|--last] | --after ITEM | --first | --last)
                               [--token T] [--force] [--as NAME]
        galaxy session read    <id> [--after EVENT_ID] [--limit N]
        galaxy session wait    <id> [--after EVENT_ID] [--events TYPES] [--timeout SECONDS]
        galaxy session watch   <id> [--after EVENT_ID] [--events TYPES]
        galaxy session watch   sidebar [--events TYPES]
        galaxy session watch   layout [--events TYPES]

      A session made by `new` is driven: it is locked to its owner from the
      start, launches in vibe mode with no permission prompts, question UI or
      plan mode, and keeps that through /clear, handoff and resume. Only the
      owner, holding the token `new` printed, can lock, release, send, discard,
      clear, resume, stop, dismiss, restore or rename it, and send, discard,
      clear, resume, stop and dismiss also need the lock. `new` and `resume`
      refuse a start folder (--dir) Claude Code hasn't trusted: nobody can
      answer the trust dialog in a locked session. A folder counts as trusted
      by its own entry; inside a git repo, by its top level or a trusted
      folder between; outside one, by a trusted folder above it but below ~,
      unless it holds .mcp.json or .claude/settings*.json.
      The user can force the lock open from Galaxy's Ledger tab; lock again
      with the same token afterwards. lock on a session you already hold
      answers the same and records nothing. --token may come from
      GALAXY_SESSION_TOKEN.
      <id> is the full id `new` printed, or a unique head or tail of it of
      at least #{MIN_SHORT_ID} characters, such as the 8 A+ shows; one that matches
      several sessions is refused.

      SETTINGS:
        new --settings JSON gives the session's Claude Code extra settings,
        for example --settings '{"permissions":{"deny":["Artifact"]}}'. The
        value must be a JSON object; anything else exits 1 before Galaxy is
        asked. Galaxy merges it with its own driven settings into the one
        --settings Claude Code gets, on every launch (resume, clear and a
        restart of Galaxy included). Lists such as permissions.deny are
        joined; where both set the same other key, Galaxy's value wins.

      STARTING UP:
        new and resume wait until the session can take its first prompt,
        then print their reply with "opening_event_id". A persona with an
        opening message runs it first, and a resume runs /galaxy:resume
        first; opening_event_id is that turn's row. After a persona's
        opening, read it and make your first message respond to it:
          galaxy session read <id> --after <opening_event_id - 1> --limit 1
        null means the session started quietly. The moment is recorded as
        session:input-ready. If the session exits first, the reply carries
        "input_ready": false, the reason goes to stderr and the exit status
        is 1 (#{EXIT_TIMEOUT} on --timeout, #{EXIT_HELD} when a resume started no
        turn: see RESUME). The id and token are printed
        either way. --no-wait answers at once, as before; a send made then
        still waits in Galaxy until the session can take it.

      SEND FILE (JSON, validated; every problem is reported):
        {"id": "lead-0007", "message": "Plain text, any length."}
        {"id": "lead-0008", "summary": "Optional overall comment.",
         "notes": [{"quote": "text being answered", "note": "the reply"}]}
      id is yours to choose: 1-128 characters of A-Z a-z 0-9 . _ : -, unique
      per session. send answers as soon as Galaxy accepts the input, before
      it is recorded: {"id","input_id","duplicate"}. Retrying is always safe:
      resend the same file, and a repeat of an id already accepted answers
      "duplicate": true without sending anything again. After exit
      #{EXIT_NOT_ANSWERED} (Galaxy took it but hasn't answered) retry with the same file,
      never a new id. Reusing an id for different content is refused. The outcome arrives as an event:
      session.input:sent (its detail carries input_id) once it is recorded
      and handed to the session, or session.input:failed with
      {"input_id"} if it could not be, after which the id may be sent again.
      The session reads it through a short pointer, never typed raw.

      UNCONFIRMED INPUT:
        sent means handed to the session, not read by it. Galaxy types the
        pointer in once and looks for Claude Code to take it, pressing submit
        again if it must. With no sign of that in about 19 seconds it records
        session.input:unconfirmed
        with {"input_id","sent_event_id"}, and never types it again by itself.

        Claude Code is often only slow to record it. Galaxy looks again at the
        session's next turn event or idle report, and at a discard. Once the
        transcript shows the message was taken, it leaves the inbox and
        session.input:confirmed is recorded, with the same two fields. If that
        never shows, the mark stays; nothing more happens by itself.

        Until then the session may have the message all the same, so see what
        it did before sending it again:
          galaxy session read <id> --after <sent_event_id>
        A turn whose user_message names `galaxy-timeline message
        <sent_event_id>` got it, as did one whose turn:completed, turn:failed
        or turn:continued names it in follow_up_messages. A message in neither
        may still have been received. If it must go, send it again under a new
        id: the old one only answers "duplicate". Messages sent since still go
        out.

        An unconfirmed message stays in the session's inbox, where the user
        can't delete it while you hold the lock. Take it out yourself:
          galaxy session discard <id> --token T --input <input_id>
        Only a message you sent, and only once it's unconfirmed: one still
        waiting to go out is refused. So is one that turned out to be taken,
        with exit 1 and "input <input_id> was already taken; there is nothing
        to discard". It answers {"id","input_id"} and is recorded as
        session.input:discarded with {"input_id","sent_event_id"}.
        It doesn't recall a message the session did take.

      RESUME:
        resume is refused with holder_pid when another process holds the
        conversation (unless --stop-holder), and as new is when its start
        folder isn't trusted. Otherwise it waits as above and prints
        {"accepted": true, "opening_event_id": ...}; with --no-wait it
        answers {"accepted": true} at once, and the resume is reported as
        session:resumed, or session.resume:failed with {"error"}.

        If Claude Code doesn't take /galaxy:resume (it may be showing a
        prompt nobody can answer while the session is locked), no turn
        starts and Galaxy records session:input-held with {"reason":
        "resume_started_no_turn", "submit_outcome"} in place of
        session:input-ready. It holds the inbox: sends are still accepted
        and queued, in order, but none is typed in. The wait ends there with
        "input_ready": false and exit #{EXIT_HELD}. The hold lifts when a
        turn starts, and that turn's end is recorded as session:input-ready
        naming it, after which the queue drains. It also lifts when the lock
        is released (Force release, or your own release): after lock:revoked
        or lock:released, session:input-ready is recorded with
        "opening_event_id": null and "released_by" ("user" or "owner"), and
        nothing is typed in. What was queued stays paused, through any turn
        the session's user starts, until you lock the session again; then it
        goes out in order.

      A RESET THAT ISN'T TYPED:
        Galaxy blanks the terminal before it types /clear or /compact. If
        Claude Code draws nothing back in about 5s, nothing is typed and Galaxy
        records session:reset-failed with {"command", "reason":
        "nothing_drawn", "inbox"}. "released": the session is locked, so the
        reset and its /handoff are dropped and what was queued goes out into
        the uncleared conversation; clear again if you still need it.
        "held": it isn't, so the queue waits until the command is run in its
        terminal.
        A held session that you lock again stays held until it is stopped and
        resumed.

      STOPPING:
        A driven session's process exiting is reported as session:exited,
        once Galaxy has marked it stopped: {"initiated_by"} names "user" or
        "driver" when someone asked for the stop and is absent for a crash,
        with {"exit_code"} when known. Wait for session:exited, not
        session:ended, before dismiss or resume:
          galaxy session stop <id> --token T
          galaxy session wait <id> --events session:exited
          galaxy session dismiss <id> --token T
        Quitting Galaxy produces no session:exited; after a restart, status is
        what says a session is stopped.

      AGENTS:
        status and list report running_agents, the session's subagents
        still alive, and waiting_agents, how many of those have ended their
        turn with background work they launched still open: a background
        Bash, a Monitor or an async agent. waiting_on names that work:
          [{"agent": "<agent id>", "task": "Wait until make check exits",
            "age_s": 840}]
        task is the description it was launched with, age_s how long ago.
        running_agents counts waiting agents too, so running_agents minus
        waiting_agents is what is still working. A restart of Galaxy kills
        waiting work as well, so before calling a restart safe check both
        fields. waiting_on is refreshed about once a minute and can trail a
        new waiting_agents count by that much.

      DISMISS AND RESTORE (the menu's Dismiss session / Restore Session...):
        dismiss takes a stopped session out of the sidebar into the dismissed
        archive, keeping its owner, lock and token; stop it first. restore
        brings it back, stopped and still locked, without taking focus; then
        resume it. Both answer {"id","dismissed"} and are safe to repeat.
        A dismissal, yours or the user's from the menu, is reported as
        session:dismissed with {"initiated_by"}: watch prints it and exits 0,
        wait exits #{EXIT_DISMISSED} unless it was waiting for that event.
        status and list --include-dismissed still report a dismissed session.

      RENAME:
        rename sets the name Galaxy shows for the session, as the user can by
        hand, so it can say what the session is working on now. Free text,
        emoji included; surrounding space is trimmed. It needs the token but
        not the lock, so it works after the user has taken the session over,
        and their own renames keep working too. Answers {"id","name"}; recorded
        as session:renamed with {"name","previous_name","initiated_by":"driver"}.
        Renaming it to the name it already has changes and records nothing.

      THE SIDEBAR:
        layout prints the sidebar in order: each marker, then the sessions
        under it, with ids, owners and makers (the user's when there is none).
        --as NAME marks the items NAME owns as yours; it's a hint, and only a
        token decides. --json prints
          {"items":[{"kind":"marker","id","name","emoji","created_by","yours"},
                    {"kind":"session","id","name","owner","marker_id","yours",
                     "running","in_turn","running_agents","waiting_agents",
                     "locked","persona","cwd","git_branch",
                     "ledger_session_id","turn_started_at"}]}
        with created_by, owner and marker_id null for the user's, the user's and
        above every marker. Markers themselves: galaxy marker --help.

        Every session, driven or not, also says what its row is drawn from:
        running, in_turn, running_agents and waiting_agents, as status has them;
        locked, null for one never driven; persona, null without one; cwd, the
        ledger's latest, else the folder it started in; git_branch, null when
        none is known and HEAD for a detached checkout; ledger_session_id, null
        until the ledger names the session; turn_started_at, UTC, null outside a
        turn. git_branch is the one the session's status line last reported, so
        it can trail the row.

        move puts one session somewhere else, in one step: --under MARKER at
        the end of its section (or straight below it with --first), --after
        ITEM straight after a session or marker, or --first/--last alone at
        the top or bottom of the sidebar. Your own driven session moves with
        its token (--token or GALAXY_SESSION_TOKEN), lock or no lock. Any
        other session, another agent's or the user's, is refused with exit #{EXIT_NOT_YOURS}:
          Error: session "notes" (1A2B3C4D, the user's) isn't yours: ask the user first, then run it again with --force
        Ask the user. Once they say yes, run it again with --force; --as NAME
        puts your name on the record. It answers
          {"id","moved","index","marker_id","after_id","forced"}
        moved false when it was already there. <id>, MARKER and ITEM are ids
        from layout, or a unique head or tail of one.

        new --under MARKER files the new session at the end of that marker's
        section as it's made, and adds "marker_id" to the reply.

        Every move, an agent's or the user's drag (recorded once, where it
        ended), is session:moved in the session's timeline, with
        {"session_id","name","owner","marker_id","previous_marker_id",
         "after_id","index","previous_index","initiated_by","forced","by"}.
        initiated_by is "driver" or "user"; by is the name the change is
        recorded under, null for the user's. watch sidebar prints every sidebar
        change, session moves and marker changes alike, live only, each line
        with "session_id":"sidebar" and its facts in "detail". While the user
        is dragging in the sidebar a change waits up to 2s, then exits #{EXIT_BUSY}; try
        again in a moment.

      WATCHING THE LAYOUT:
        watch layout prints a line whenever layout --json would answer
        differently, so a script needn't keep asking. Its lines have an event's
        form (EVENTS), with "session_id":"layout" and no "detail":
          layout:connected     it's listening to Galaxy
          layout:changed       the layout's answer differs
          layout:disconnected  the connection is lost; it keeps trying
        A line carries no state: read the layout on layout:connected and
        layout:changed. watch ends with 0 when whoever reads its output has
        gone, noticed at its next line, and with 1 when Galaxy refuses it (a
        Galaxy without this stream, or too many watchers). wait layout ends
        with 0 on the first layout:changed, never on the other two, and with
        #{EXIT_TIMEOUT} on --timeout. wait layout sees only changes made while it's
        connected; to miss none, use watch layout. --events filters all three;
        --after doesn't apply.

      WHOAMI:
        whoami prints the Galaxy session the command runs inside, driven or
        not, in the same JSON as status: its id, name and the rest. It looks
        for Claude Code among the command's parent processes, then at
        CLAUDE_CLI_SESSION_ID, and asks Galaxy which of its open sessions that
        is, so it lists no other session. Outside a Galaxy session it fails.
        Pair it with a link: galaxy://session?id=<id>.

      LINKING TO A SESSION:
        galaxy://session?id=<id> brings Galaxy forward and selects the
        session, as clicking it in the sidebar does; use it to let someone
        open a worker from another app. An unknown or dismissed id selects
        nothing.

      EVENTS:
        watch prints one JSON line per event and reconnects on its own; wait
        exits 0 after the first match, #{EXIT_TIMEOUT} on --timeout, #{EXIT_DISMISSED} if the
        session is dismissed first. Each line:
          {"v":1,"event_id":171809,"type":"turn:completed",
           "session_id":"<id>","occurred_at":"2026-11-20T19:39:20Z"}
        event_id is null for events with no timeline row; those Galaxy raises
        itself carry a "detail" object instead. Read details with
        `galaxy session read <id> --after <event_id>`. --events takes exact
        types or prefixes ending in *, e.g. turn:completed,lock:*,session:*

        Keep your own place in a session by what `read` returns, never by
        notification ids: notifications can arrive out of order, and the
        timeline cannot. Treat each notification as the signal to read.

      OUTPUT:
        Every command prints JSON, except layout without --json. Errors go to
        stderr as "Error: ..." with exit status 1; #{EXIT_NOT_YOURS} when --force is needed,
        #{EXIT_BUSY} when the user is mid-drag in the sidebar.
        #{EXIT_NOT_TAKEN} when Galaxy didn't take the request, after trying three times
        a second apart: nothing was done, so running the same command again is
        safe. #{EXIT_NOT_ANSWERED} when Galaxy took it but hasn't answered in 60s: it will
        still be carried out, and the error says what to check before running it again.
      HELP
    end
  end
end
