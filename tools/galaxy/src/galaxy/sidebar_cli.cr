require "json"
require "option_parser"

module Galaxy
  # `galaxy session layout`, `galaxy session move` and `galaxy marker`: read
  # Galaxy's sidebar and arrange it. Open to every agent, with a speed bump:
  # an item the caller didn't make or doesn't drive needs --force, which the
  # refusal says to use only once the user has said yes.
  #
  # CONTRACT with Galaxy.app, on galaxy.sock like `galaxy session`:
  #   sidebar.layout        {as?}                    -> {ok, items:[item]}
  #     item: {kind:"marker", id, name, emoji, created_by, yours}
  #         | {kind:"session", id, name, owner, marker_id, yours, running,
  #            in_turn, running_agents, waiting_agents, locked, persona, cwd,
  #            git_branch, ledger_session_id, turn_started_at}
  #     created_by/owner null = the user's; marker_id null = above every marker;
  #     yours = owner equals `as` (a hint; only a token decides).
  #     locked null = never driven; persona, git_branch, ledger_session_id
  #     null = none known; git_branch HEAD = detached;
  #     turn_started_at null = no turn running.
  #   sidebar.marker.create {owner, name?, emoji?, placement?}
  #                         -> {ok, id, token, name, emoji, created_by, index, after_id}
  #   sidebar.marker.rename {id, name?, emoji?, token?, force, as?}
  #                         -> {ok, id, name, emoji, forced}
  #   sidebar.marker.move   {id, placement, token?, force, as?}
  #                         -> {ok, id, moved, index, after_id, forced}
  #   sidebar.marker.remove {id, token?, force, as?}
  #                         -> {ok, id, removed:true, sessions:[id], now_under, forced}
  #   sidebar.session.move  {id, placement, token?, force, as?}
  #                         -> {ok, id, moved, index, marker_id, after_id, forced}
  #   session.create gains placement: {"under": "<marker id>"}, and answers marker_id.
  #   placement: {"at":"first"|"last"} | {"after":"<id>"}
  #            | {"under":"<marker id>","at"?:"first"|"last"} (at defaults to last)
  #   A refusal for want of --force: {ok:false, error, error_type:"not_yours"};
  #   while the user drags in the sidebar for over 2s: error_type "sidebar_busy".
  module SidebarCLI
    GUIDANCE = <<-TEXT
      Read `galaxy session layout` before moving anything in the sidebar. Ask
      the user before a sweeping change (several moves, or rearranging sections
      you didn't make) and before any --force.
      TEXT

    # Looks up short ids among the sidebar's items, asking Galaxy at most once.
    class Resolver
      @items : Array(JSON::Any)?

      def items : Array(JSON::Any)
        @items ||= SessionCLI.request("sidebar.layout", {} of String => JSON::Any)["items"]?
          .try(&.as_a?) || [] of JSON::Any
      end

      # A full id as given; a shorter one must be the head or tail of exactly
      # one item of `kind` (any kind when nil).
      def id(raw : String, kind : String?, flag : String) : String
        return raw if raw.matches?(SessionCLI::FULL_ID)
        if raw.size < SessionCLI::MIN_SHORT_ID
          SessionCLI.fail("#{flag}: a short id needs at least #{SessionCLI::MIN_SHORT_ID} characters: '#{raw}'")
        end
        ids = items.select { |i| kind.nil? || i["kind"]?.try(&.as_s?) == kind }
          .compact_map(&.["id"]?.try(&.as_s?))
        matches = SessionCLI.matching(raw, ids)
        what = kind ? "#{kind}'s" : "sidebar item's"
        case matches.size
        when 1 then matches.first
        when 0 then SessionCLI.fail("#{flag}: no #{what} id starts or ends with '#{raw}'")
        else        SessionCLI.fail("#{flag}: '#{raw}' matches #{matches.size} items (#{matches.join(", ")}); give more of the id")
        end
      end
    end

    # Flags every change shares: the token, --force and the caller's name.
    private class Change
      property token : String?
      property force = false
      property as_name : String?

      def initialize(@token : String?)
      end

      def on(p : OptionParser, env : String)
        p.on("--token=TOKEN", "The item's token (or #{env})") { |v| @token = v }
        p.on("--force", "Change it although it isn't yours: only once the user has said yes") { @force = true }
        p.on("--as=NAME", "Your name, for the record") { |v| @as_name = v }
      end

      def detail(id : String) : Hash(String, JSON::Any)
        detail = {"id" => JSON::Any.new(id), "force" => JSON::Any.new(force)}
        token.try { |t| detail["token"] = JSON::Any.new(t) unless t.empty? }
        as_name.try { |n| detail["as"] = JSON::Any.new(n) }
        detail
      end
    end

    # Where a flag set puts an item, or nil when none was given.
    private class Place
      property under : String?
      property after : String?
      property first = false
      property last = false

      def on(p : OptionParser, under : Bool)
        if under
          p.on("--under=MARKER", "In this marker's section (last, or first with --first)") { |v| @under = v }
        end
        p.on("--after=ITEM", "Straight after this session or marker") { |v| @after = v }
        p.on("--first", under ? "Top of the sidebar, or of --under's section" : "Top of the sidebar") { @first = true }
        p.on("--last", under ? "Bottom of the sidebar, or of --under's section" : "Bottom of the sidebar") { @last = true }
      end

      def to_json_any(resolver : Resolver) : JSON::Any?
        SessionCLI.fail("give --first or --last, not both") if first && last
        SessionCLI.fail("give --under or --after, not both") if under && after
        at = first ? "first" : (last ? "last" : nil)
        if marker = under
          place = {"under" => JSON::Any.new(resolver.id(marker, "marker", "--under"))}
          at.try { |a| place["at"] = JSON::Any.new(a) }
          JSON::Any.new(place)
        elsif item = after
          SessionCLI.fail("--after places it already; drop --first/--last") if at
          JSON::Any.new({"after" => JSON::Any.new(resolver.id(item, nil, "--after"))})
        elsif a = at
          JSON::Any.new({"at" => JSON::Any.new(a)})
        end
      end
    end

    # --- galaxy session layout ---

    def self.layout(args : Array(String))
      as_name : String? = nil
      json = false
      SessionCLI.parse(args, "layout") do |p|
        p.on("--as=NAME", "Mark the items whose owner is NAME as yours") { |v| as_name = v }
        p.on("--json", "Print JSON") { json = true }
      end
      detail = {} of String => JSON::Any
      as_name.try { |n| detail["as"] = JSON::Any.new(n) }
      items = SessionCLI.request("sidebar.layout", detail)["items"]?.try(&.as_a?) || [] of JSON::Any
      if json
        puts({"items" => items}.to_json)
      else
        puts render(items)
      end
    end

    # The sidebar as an outline: each marker, then the sessions under it.
    def self.render(items : Array(JSON::Any)) : String
      return "The sidebar is empty." if items.empty?
      String.build do |io|
        if items.first["kind"]?.try(&.as_s?) == "session"
          io << "(above every marker)\n"
        end
        items.each do |item|
          short = (item["id"]?.try(&.as_s?) || "")[0, 8]
          yours = item["yours"]?.try(&.as_bool?) ? " · yours" : ""
          if item["kind"]?.try(&.as_s?) == "marker"
            label = [item["emoji"]?.try(&.as_s?), item["name"]?.try(&.as_s?)].compact.reject(&.empty?).join(" ")
            label = "(unnamed)" if label.empty?
            maker = item["created_by"]?.try(&.as_s?)
            whose = maker ? "made by #{maker}" : "the user's"
            io << "── " << label << " ──  marker " << short << " · " << whose << yours << '\n'
          else
            owner = item["owner"]?.try(&.as_s?)
            whose = owner ? "driven by #{owner}" : "the user's"
            io << "   " << (item["name"]?.try(&.as_s?) || "") << "  session " << short << " · " << whose << yours << '\n'
          end
        end
      end.chomp
    end

    # --- galaxy session move ---

    def self.session_move(args : Array(String))
      change = Change.new(ENV["GALAXY_SESSION_TOKEN"]?)
      place = Place.new
      positional = [] of String
      SessionCLI.parse(args, "move", positional) do |p|
        place.on(p, under: true)
        change.on(p, "GALAXY_SESSION_TOKEN")
      end
      raw = positional.first? || SessionCLI.fail("move needs a session id")
      resolver = Resolver.new
      id = resolver.id(raw, "session", "move")
      placement = place.to_json_any(resolver) ||
                  SessionCLI.fail("move needs a place: --under MARKER, --after ITEM, --first or --last")
      detail = change.detail(id)
      detail["placement"] = placement
      SessionCLI.print_reply(SessionCLI.request("sidebar.session.move", detail))
    end

    # --- galaxy marker ---

    def self.marker(args : Array(String))
      sub = args.first?
      rest = args.size > 1 ? args[1..] : [] of String
      case sub
      when nil, "help", "-h", "--help" then puts marker_help
      when "new"                       then marker_new(rest)
      when "rename"                    then marker_rename(rest)
      when "move"                      then marker_move(rest)
      when "remove"                    then marker_remove(rest)
      else
        SessionCLI.fail("unknown marker command '#{sub}'. Run 'galaxy marker help' for usage")
      end
    rescue ex : SessionCLI::Failure
      STDERR.puts "Error: #{ex.message}"
      exit(ex.exit_code)
    end

    private def self.marker_new(args : Array(String))
      owner : String? = nil
      name : String? = nil
      emoji : String? = nil
      place = Place.new
      SessionCLI.parse(args, "new", command: "marker") do |p|
        p.on("--as=OWNER", "Your name, recorded as its maker (required)") { |v| owner = v }
        p.on("--name=NAME", "The marker's text") { |v| name = v }
        p.on("--emoji=EMOJI", "One emoji shown before the text") { |v| emoji = v }
        place.on(p, under: false)
      end
      maker = owner.try(&.strip)
      SessionCLI.fail("marker new needs --as OWNER") if maker.nil? || maker.empty?
      if name.try(&.strip).to_s.empty? && emoji.try(&.strip).to_s.empty?
        SessionCLI.fail("marker new needs --name or --emoji")
      end
      detail = {"owner" => JSON::Any.new(maker)}
      name.try { |v| detail["name"] = JSON::Any.new(v) }
      emoji.try { |v| detail["emoji"] = JSON::Any.new(v) }
      place.to_json_any(Resolver.new).try { |v| detail["placement"] = v }
      SessionCLI.print_reply(SessionCLI.request("sidebar.marker.create", detail))
    end

    private def self.marker_rename(args : Array(String))
      change = Change.new(ENV["GALAXY_MARKER_TOKEN"]?)
      name : String? = nil
      emoji : String? = nil
      positional = [] of String
      SessionCLI.parse(args, "rename", positional, command: "marker") do |p|
        p.on("--name=NAME", "The new text (\"\" for none)") { |v| name = v }
        p.on("--emoji=EMOJI", "The new emoji (\"\" for none)") { |v| emoji = v }
        change.on(p, "GALAXY_MARKER_TOKEN")
      end
      SessionCLI.fail("marker rename needs --name or --emoji") if name.nil? && emoji.nil?
      detail = change.detail(marker_id(positional, "rename", Resolver.new))
      name.try { |v| detail["name"] = JSON::Any.new(v) }
      emoji.try { |v| detail["emoji"] = JSON::Any.new(v) }
      SessionCLI.print_reply(SessionCLI.request("sidebar.marker.rename", detail))
    end

    private def self.marker_move(args : Array(String))
      change = Change.new(ENV["GALAXY_MARKER_TOKEN"]?)
      place = Place.new
      positional = [] of String
      SessionCLI.parse(args, "move", positional, command: "marker") do |p|
        place.on(p, under: false)
        change.on(p, "GALAXY_MARKER_TOKEN")
      end
      resolver = Resolver.new
      detail = change.detail(marker_id(positional, "move", resolver))
      detail["placement"] = place.to_json_any(resolver) ||
                            SessionCLI.fail("marker move needs a place: --after ITEM, --first or --last")
      SessionCLI.print_reply(SessionCLI.request("sidebar.marker.move", detail))
    end

    private def self.marker_remove(args : Array(String))
      change = Change.new(ENV["GALAXY_MARKER_TOKEN"]?)
      positional = [] of String
      SessionCLI.parse(args, "remove", positional, command: "marker") do |p|
        change.on(p, "GALAXY_MARKER_TOKEN")
      end
      detail = change.detail(marker_id(positional, "remove", Resolver.new))
      SessionCLI.print_reply(SessionCLI.request("sidebar.marker.remove", detail))
    end

    private def self.marker_id(positional : Array(String), name : String, resolver : Resolver) : String
      raw = positional.first? || SessionCLI.fail("marker #{name} needs a marker id")
      resolver.id(raw, "marker", "marker #{name}")
    end

    def self.marker_help : String
      <<-HELP
      galaxy marker - Arrange the markers that divide Galaxy's sidebar

      #{GUIDANCE}

      USAGE:
        galaxy marker new    --as OWNER [--name NAME] [--emoji E] [--after ITEM | --first | --last]
        galaxy marker rename <id> [--name NAME] [--emoji E] [--token T] [--force] [--as NAME]
        galaxy marker move   <id> (--after ITEM | --first | --last) [--token T] [--force] [--as NAME]
        galaxy marker remove <id> [--token T] [--force] [--as NAME]

      A marker is a row heading a section of the sidebar: the sessions below
      it, down to the next marker. `galaxy session layout` shows them all, and
      `galaxy session move` files a session under one.

      YOUR MARKERS:
        new makes a marker (last unless placed) and prints, once,
          {"id","token","name","emoji","created_by","index","after_id"}
        Galaxy keeps only a digest of the token, so a lost one is gone. With it
        (--token, or GALAXY_MARKER_TOKEN) you rename, move and remove your
        marker freely. --name and --emoji may each be "" in a rename; new needs
        one of them. --emoji takes one emoji.

      ANOTHER'S MARKER:
        A marker the user made in Galaxy, or another agent made, isn't yours.
        Changing it is refused with exit #{SessionCLI::EXIT_NOT_YOURS}:
          Error: marker "🔧 Fixes" (1A2B3C4D, the user's) isn't yours: ask the user first, then run it again with --force
        Ask the user. Once they say yes, run it again with --force; --as NAME
        puts your name on the record.

      MOVE AND REMOVE:
        move moves the marker row alone: the sessions below it stay where they
        sit, and now belong to whatever marker is above them. remove falls
        through the same way: its sessions stay, under the marker above, and
        the reply lists them: {"id","removed","sessions","now_under","forced"}.
        rename answers {"id","name","emoji","forced"}; move answers
        {"id","moved","index","after_id","forced"}, moved false when it was
        already there.

      PLACES:
        --after ITEM  straight after a session or marker
        --first       the top of the sidebar, above every marker
        --last        the bottom of the sidebar
        <id> and ITEM are ids from `galaxy session layout --json`, or a unique
        head or tail of one, at least #{SessionCLI::MIN_SHORT_ID} characters.

      EVENTS:
        Every change, an agent's or the user's in the window, is
        sidebar:marker-created, -renamed, -moved or -removed, with
        {"marker_id","name","emoji","created_by","initiated_by","forced","by"}
        and the change's own fields. Follow them with
          galaxy session watch sidebar

      OUTPUT:
        Every command prints JSON. Errors go to stderr as "Error: ..." with
        exit status 1; #{SessionCLI::EXIT_NOT_YOURS} when --force is needed, #{SessionCLI::EXIT_BUSY} when the user is
        mid-drag in the sidebar (try again in a moment).
      HELP
    end
  end
end
