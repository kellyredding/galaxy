require "json"

module GalaxyLedger
  # Every token a session's requests used, read from Claude Code's
  # transcripts and booked on the local day of each request, on the
  # session's 'transcripts' record (Database.book_transcript_usage).
  #
  # A request is written as one line per content block, every line with the
  # same request id, so a request counts once by its id. A fork's file opens
  # with copies of its parent's records, which keep the parent's sessionId: a
  # record whose sessionId isn't the file's own was counted in the file it
  # came from.
  #
  # Hooks name the files a live read takes (Stop, SubagentStop, SessionEnd);
  # nothing scans a folder for them, since Syncthing copies the other
  # machine's transcripts here.
  module TranscriptUsage
    extend self

    # The four token kinds, named as the API's usage names them.
    record Counts,
      input : Int64 = 0_i64,
      output : Int64 = 0_i64,
      cache_write : Int64 = 0_i64,
      cache_read : Int64 = 0_i64 do
      def self.from(usage : Hash(String, JSON::Any)) : Counts
        new(
          count(usage, "input_tokens"),
          count(usage, "output_tokens"),
          count(usage, "cache_creation_input_tokens"),
          count(usage, "cache_read_input_tokens"),
        )
      end

      private def self.count(usage : Hash(String, JSON::Any), key : String) : Int64
        usage[key]?.try(&.as_i64?) || 0_i64
      end

      def self.from_a(a : Array(Int64)) : Counts
        new(a[0]? || 0_i64, a[1]? || 0_i64, a[2]? || 0_i64, a[3]? || 0_i64)
      end

      def to_a : Array(Int64)
        [input, output, cache_write, cache_read]
      end

      def +(other : Counts) : Counts
        Counts.new(input + other.input, output + other.output,
          cache_write + other.cache_write, cache_read + other.cache_read)
      end

      # What `other` holds beyond these counts, kind by kind, never below 0:
      # a later line of a request already booked adds only what grew.
      def excess(other : Counts) : Counts
        Counts.new({other.input - input, 0_i64}.max, {other.output - output, 0_i64}.max,
          {other.cache_write - cache_write, 0_i64}.max, {other.cache_read - cache_read, 0_i64}.max)
      end

      def max(other : Counts) : Counts
        Counts.new({input, other.input}.max, {output, other.output}.max,
          {cache_write, other.cache_write}.max, {cache_read, other.cache_read}.max)
      end

      def total : Int64
        input + output + cache_write + cache_read
      end

      def zero? : Bool
        total == 0
      end
    end

    # How far one file has been read: kept in ledger_sessions.context under
    # $.transcript_reads."<path>", moved in the same write as the counts.
    struct Marker
      include JSON::Serializable

      getter head : String = ""      # Sha256 of the file's first line, once complete
      getter offset : Int64 = 0_i64  # bytes read, always at a line end
      getter last_id : String? = nil # the last request counted
      getter last_day : String? = nil
      getter last_at : String? = nil
      getter booked : Array(Int64) = [0_i64, 0_i64, 0_i64, 0_i64] # counts booked for last_id

      def initialize(@head = "", @offset = 0_i64, @last_id = nil, @last_day = nil, @last_at = nil,
                     @booked = [0_i64, 0_i64, 0_i64, 0_i64])
      end

      def with_head(head : String) : Marker
        Marker.new(head, @offset, @last_id, @last_day, @last_at, @booked)
      end
    end

    # One pass over a file's lines: what to book per day, where the marker
    # moves, and what was passed over (fork copies by session id, repeats by
    # request id, synthetic records).
    record Scan,
      by_day : Hash(String, Counts),
      marker : Marker,
      requests_by_day : Hash(String, Int32),
      copies : Int32,
      repeats : Int32,
      synthetic : Int32 do
      def requests : Int32
        requests_by_day.values.sum
      end
    end

    # Reads what's new in `path` and books it. A main transcript also sweeps
    # its subagents' files. True when anything was read.
    def read(ledger_session_id : Int64, path : String) : Bool
      floor = Database.transcript_floor
      files = [path]
      files.concat(subagent_files(path)) unless subagent?(path)
      files.map { |f| read_file(ledger_session_id, f, floor) }.any?
    end

    # Counts the complete lines in `text`, which ends at byte `read_to` of
    # the file. Requests dated before `floor` move the marker and book
    # nothing; `after` (a rewritten file) skips requests stamped at or before
    # it; `seen` (the backfill) skips request ids any file already gave.
    def scan(text : String, start : Marker, own_session_id : String, floor : String?, read_to : Int64,
             after : Time? = nil, seen : Set(String)? = nil) : Scan
      by_day = Hash(String, Counts).new(Counts.new)
      requests_by_day = Hash(String, Int32).new(0)
      last_id, last_day, last_at = start.last_id, start.last_day, start.last_at
      booked = Counts.from_a(start.booked)
      copies = repeats = synthetic = 0

      text.each_line(chomp: true) do |line|
        next unless line.includes?(%("usage")) && line.includes?(%("assistant"))
        entry = parse_line(line) || next
        next unless entry["type"]?.try(&.as_s?) == "assistant"
        message = entry["message"]?.try(&.as_h?) || next
        usage = message["usage"]?.try(&.as_h?) || next
        if message["model"]?.try(&.as_s?) == "<synthetic>"
          synthetic += 1
          next
        end
        unless entry["sessionId"]?.try(&.as_s?) == own_session_id
          copies += 1
          next
        end
        id = entry["requestId"]?.try(&.as_s?) || message["id"]?.try(&.as_s?) || next
        counts = Counts.from(usage)

        if id == last_id
          extra = booked.excess(counts)
          booked = booked.max(counts)
          day = last_day
        else
          at = entry["timestamp"]?.try(&.as_s?) || next
          stamped = parse_time(at) || next
          next if after && stamped <= after
          if seen
            if seen.includes?(id)
              repeats += 1
              next
            end
            seen << id
          end
          last_id, last_at, booked, extra = id, at, counts, counts
          day = last_day = stamped.in(Time::Location.local).to_s("%Y-%m-%d")
          requests_by_day[day] += 1
        end
        by_day[day] += extra if day && (floor.nil? || day >= floor)
      end

      marker = Marker.new(start.head, read_to, last_id, last_day, last_at, booked.to_a)
      Scan.new(by_day.reject { |_, c| c.zero? }, marker, requests_by_day, copies, repeats, synthetic)
    end

    # What a backfill booked (or, on a dry run, would book), for its report.
    record Backfill,
      since : String,
      floor_before : String,
      floor_after : String,
      by_day : Hash(String, Counts),
      requests_by_day : Hash(String, Int32),
      files : Int32,
      sessions : Int32,
      copies : Int32,
      repeats : Int32,
      synthetic : Int32,
      unreadable : Int32

    # Counts every transcript on disk of a conversation this ledger knows,
    # from `since` on. Days before the floor are booked with no marker, since
    # no live read books them. A file no live read has marked also books its
    # days from the floor on and is marked through its end in the same write;
    # a marked file leaves those days to the live reader. Then the floor moves
    # back to `since`.
    def backfill(since : String, projects_dir : Path, dry_run : Bool) : Backfill
      floor = Database.transcript_floor || LedgerTime.today_str
      by_day = Hash(String, Counts).new(Counts.new)
      requests_by_day = Hash(String, Int32).new(0)
      seen = Set(String).new
      files = sessions = copies = repeats = synthetic = unreadable = 0

      mains = Hash(String, Array(String)).new
      Dir.glob((projects_dir / "*" / "*.jsonl").to_s).sort.each do |path|
        (mains[File.basename(path, ".jsonl")] ||= [] of String) << path
      end

      Database.session_identifier_map.each do |conversation_id, ledger_session_id|
        paths = mains[conversation_id]?
        next unless paths
        sessions += 1
        paths.flat_map { |p| [p] + subagent_files(p) }.each do |path|
          files += 1
          result = scan_whole(path, seen)
          unless result
            unreadable += 1
            next
          end
          copies += result.copies
          repeats += result.repeats
          synthetic += result.synthetic

          in_range = result.by_day.select { |day, _| day >= since }
          older = in_range.select { |day, _| day < floor }
          unmarked = Database.transcript_marker(ledger_session_id, path).nil?
          booked = unmarked ? in_range : older
          unless dry_run
            if !unmarked || !Database.book_transcript_usage(ledger_session_id, path, nil, result.marker.to_json, in_range)
              booked = older
              Database.add_transcript_usage(ledger_session_id, older) unless older.empty?
            end
          end

          booked.each { |day, c| by_day[day] += c }
          result.requests_by_day.each { |day, n| requests_by_day[day] += n if booked.has_key?(day) }
        end
      end

      floor_after = since < floor ? since : floor
      Database.set_transcript_floor(since) if !dry_run && since < floor
      Backfill.new(since, floor, floor_after, by_day, requests_by_day,
        files, sessions, copies, repeats, synthetic, unreadable)
    end

    # The whole file up to its last complete line, with no floor, its marker
    # at that line's end; nil when it can't be read.
    private def scan_whole(path : String, seen : Set(String)) : Scan?
      size = File.size(path).to_i64
      chunk = read_bytes(path, 0_i64, size)
      complete = (chunk.rindex(10_u8) || -1) + 1
      scan(String.new(chunk[0, complete]), Marker.new.with_head(head_of(path)), own_session_id(path), nil,
        complete.to_i64, seen: seen)
    rescue File::Error | IO::Error
      nil
    end

    private def read_file(ledger_session_id : Int64, path : String, floor : String?) : Bool
      return false unless File.file?(path)
      3.times do
        stored = Database.transcript_marker(ledger_session_id, path)
        start = stored.try { |s| parse_marker(s) } || Marker.new
        size = File.size(path).to_i64
        head = head_of(path)
        after = nil
        if start.offset > size || (!start.head.empty? && !head.empty? && head != start.head)
          # Cut short or replaced: read it all again, counting only requests
          # stamped after the last one booked.
          after = start.last_at.try { |at| parse_time(at) }
          start = Marker.new
        end
        start = start.with_head(head) if start.head.empty?
        return true if size == start.offset

        chunk = read_bytes(path, start.offset, size)
        complete = (chunk.rindex(10_u8) || -1) + 1
        return true if complete == 0

        result = scan(String.new(chunk[0, complete]), start, own_session_id(path), floor,
          start.offset + complete, after)
        return true if Database.book_transcript_usage(ledger_session_id, path, stored, result.marker.to_json, result.by_day)
      end
      false
    rescue File::Error | IO::Error
      false
    end

    # A main file's subagents, beside it: <dir>/<id>/subagents/*.jsonl.
    def subagent_files(path : String) : Array(String)
      dir = Path[path].parent / File.basename(path, ".jsonl") / "subagents"
      Dir.exists?(dir) ? Dir.glob((dir / "*.jsonl").to_s).sort : [] of String
    end

    def subagent?(path : String) : Bool
      Path[path].parent.basename == "subagents"
    end

    # The sessionId a file's own records carry: its name, or for a
    # subagent's file the conversation folder it sits in.
    def own_session_id(path : String) : String
      subagent?(path) ? Path[path].parent.parent.basename : File.basename(path, ".jsonl")
    end

    private def read_bytes(path : String, from : Int64, to : Int64) : Bytes
      File.open(path, "rb") do |f|
        f.seek(from)
        Bytes.new((to - from).to_i).tap { |b| f.read_fully(b) }
      end
    end

    # Sha256 of the first line, or of its first 4 KiB when it runs longer;
    # "" while a shorter first line is still being written.
    private def head_of(path : String) : String
      File.open(path, "rb") do |f|
        bytes = Bytes.new(4096)
        n = f.read(bytes)
        cut = bytes[0, n].index(10_u8) || (n == bytes.size ? n : nil)
        cut ? SHA256.hexdigest(bytes[0, cut]) : ""
      end
    end

    private def parse_line(line : String) : Hash(String, JSON::Any)?
      JSON.parse(line).as_h?
    rescue JSON::ParseException
      nil
    end

    private def parse_marker(text : String) : Marker?
      Marker.from_json(text)
    rescue JSON::ParseException | JSON::SerializableError
      nil
    end

    private def parse_time(at : String) : Time?
      Time.parse_rfc3339(at)
    rescue Time::Format::Error
      nil
    end
  end
end
