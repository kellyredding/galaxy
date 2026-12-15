require "../spec_helper"

private alias Counts = GalaxyLedger::TranscriptUsage::Counts
private alias Marker = GalaxyLedger::TranscriptUsage::Marker

private def scan_lines(lines : Array(String), start = Marker.new, floor : String? = nil, seen : Set(String)? = nil)
  text = lines.join("\n") + "\n"
  GalaxyLedger::TranscriptUsage.scan(text, start, "spec-conv", floor, text.bytesize.to_i64, seen: seen)
end

private def day_of(t : Time) : String
  t.to_s("%Y-%m-%d")
end

describe GalaxyLedger::TranscriptUsage do
  describe ".scan" do
    it "counts a request written as three lines once" do
      at = Time.local(2026, 12, 14, 10, 0, 0)
      line = usage_record("req-1", at, [1, 2, 3, 4])
      result = scan_lines([line, line, line])

      result.by_day.should eq({day_of(at) => Counts.new(1, 2, 3, 4)})
      result.requests.should eq(1)
    end

    it "books each request on its own local day" do
      late = Time.local(2026, 12, 14, 23, 59, 0)
      early = Time.local(2026, 12, 15, 0, 1, 0)
      result = scan_lines([usage_record("req-1", late, [1, 1, 1, 1]), usage_record("req-2", early, [2, 2, 2, 2])])

      result.by_day.should eq({
        "2026-12-14" => Counts.new(1, 1, 1, 1),
        "2026-12-15" => Counts.new(2, 2, 2, 2),
      })
    end

    it "skips a fork's copies of its parent's records" do
      at = Time.local(2026, 12, 14, 10, 0, 0)
      result = scan_lines([usage_record("req-1", at, [1, 2, 3, 4], session: "parent-conv")])

      result.by_day.should be_empty
      result.copies.should eq(1)
    end

    it "skips <synthetic> records" do
      at = Time.local(2026, 12, 14, 10, 0, 0)
      result = scan_lines([usage_record("req-1", at, [1, 2, 3, 4], model: "<synthetic>")])

      result.by_day.should be_empty
      result.synthetic.should eq(1)
    end

    it "adds only what grew when a later line of the last request carries more" do
      at = Time.local(2026, 12, 14, 10, 0, 0)
      start = Marker.new(offset: 0_i64, last_id: "req-1", last_day: day_of(at), last_at: at.to_utc.to_rfc3339,
        booked: [1_i64, 2_i64, 3_i64, 4_i64])
      result = scan_lines([usage_record("req-1", at, [1, 5, 3, 4])], start)

      result.by_day.should eq({day_of(at) => Counts.new(0, 3, 0, 0)})
      result.marker.booked.should eq([1_i64, 5_i64, 3_i64, 4_i64])
      result.requests.should eq(0)
    end

    it "moves the marker past requests before the floor but books none" do
      at = Time.local(2026, 12, 14, 10, 0, 0)
      result = scan_lines([usage_record("req-1", at, [1, 2, 3, 4])], floor: "2026-12-15")

      result.by_day.should be_empty
      result.marker.last_id.should eq("req-1")
      result.marker.offset.should be > 0
    end

    it "skips request ids already in seen" do
      at = Time.local(2026, 12, 14, 10, 0, 0)
      result = scan_lines([usage_record("req-1", at, [1, 2, 3, 4])], seen: Set{"req-1"})

      result.by_day.should be_empty
      result.repeats.should eq(1)
    end
  end

  describe ".read" do
    it "books new lines and leaves a line still being written for the next read" do
      with_transcript_dir do |dir|
        lid = GalaxyLedger::Database.create_session("spec-conv")
        path = (dir / "spec-conv.jsonl").to_s
        at = Time.local - 1.minute
        File.write(path, usage_record("req-1", at, [1, 2, 3, 4]) + "\n" + usage_record("req-2", at, [10, 20, 30, 40]))

        GalaxyLedger::TranscriptUsage.read(lid, path).should be_true
        transcript_tokens(lid).should eq([1, 2, 3, 4])

        File.open(path, "a", &.print("\n"))
        GalaxyLedger::TranscriptUsage.read(lid, path)
        transcript_tokens(lid).should eq([11, 22, 33, 44])
      end
    end

    it "reads its subagents' files with a main file" do
      with_transcript_dir do |dir|
        lid = GalaxyLedger::Database.create_session("spec-conv")
        path = (dir / "spec-conv.jsonl").to_s
        at = Time.local - 1.minute
        File.write(path, usage_record("req-1", at, [1, 1, 1, 1]) + "\n")
        Dir.mkdir_p(dir / "spec-conv" / "subagents")
        File.write(dir / "spec-conv" / "subagents" / "agent-a1.jsonl", usage_record("req-2", at, [2, 2, 2, 2]) + "\n")

        GalaxyLedger::TranscriptUsage.read(lid, path)
        transcript_tokens(lid).should eq([3, 3, 3, 3])
      end
    end

    it "returns false and writes nothing for a missing file" do
      with_transcript_dir do |dir|
        lid = GalaxyLedger::Database.create_session("spec-conv")
        GalaxyLedger::TranscriptUsage.read(lid, (dir / "spec-conv.jsonl").to_s).should be_false
        transcript_tokens(lid).should eq([0, 0, 0, 0])
      end
    end

    it "re-reads a replaced file, counting only requests after the last one booked" do
      with_transcript_dir do |dir|
        lid = GalaxyLedger::Database.create_session("spec-conv")
        path = (dir / "spec-conv.jsonl").to_s
        base = Time.local - 10.minutes
        first = usage_record("req-1", base + 1.minute, [1, 1, 1, 1])
        second = usage_record("req-2", base + 2.minutes, [2, 2, 2, 2])
        File.write(path, [first, second].join("\n") + "\n")
        GalaxyLedger::TranscriptUsage.read(lid, path)

        earlier = usage_record("req-0", base, [100, 100, 100, 100])
        third = usage_record("req-3", base + 3.minutes, [3, 3, 3, 3])
        File.write(path, [earlier, first, second, third].join("\n") + "\n")
        GalaxyLedger::TranscriptUsage.read(lid, path)

        transcript_tokens(lid).should eq([6, 6, 6, 6])
      end
    end

    it "books nothing on a second read of an unchanged file" do
      with_transcript_dir do |dir|
        lid = GalaxyLedger::Database.create_session("spec-conv")
        path = (dir / "spec-conv.jsonl").to_s
        File.write(path, usage_record("req-1", Time.local - 1.minute, [1, 2, 3, 4]) + "\n")

        GalaxyLedger::TranscriptUsage.read(lid, path)
        GalaxyLedger::TranscriptUsage.read(lid, path)
        transcript_tokens(lid).should eq([1, 2, 3, 4])
      end
    end
  end

  describe ".own_session_id" do
    it "is a main file's name" do
      GalaxyLedger::TranscriptUsage.own_session_id("/p/proj/abc-123.jsonl").should eq("abc-123")
    end

    it "is a subagent's conversation folder" do
      GalaxyLedger::TranscriptUsage.own_session_id("/p/proj/abc-123/subagents/agent-a1.jsonl").should eq("abc-123")
    end
  end
end
