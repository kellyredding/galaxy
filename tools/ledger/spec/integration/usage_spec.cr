require "../spec_helper"

describe "CLI Integration - read-usage" do
  it "counts the transcript's tokens onto the session's 'transcripts' record, silently" do
    with_transcript_dir do |dir|
      lid = GalaxyLedger::Database.create_session("spec-conv")
      flush_wal
      path = (dir / "spec-conv.jsonl").to_s
      File.write(path, usage_record("req-1", Time.local - 1.minute, [40, 1200, 6800, 392000]) + "\n")

      result = run_binary(["read-usage", "--ledger-session-id", lid.to_s, "--transcript", path])

      result[:status].should eq(0)
      result[:output].should eq("")
      transcript_tokens(lid).should eq([40, 1200, 6800, 392000])
    end
  end

  it "exits 1 without --transcript" do
    result = run_binary(["read-usage", "--ledger-session-id", "1"])
    result[:status].should eq(1)
    result[:error].should contain("Error:")
  end
end

private def set_lead_cost(*flags : String)
  run_here(["set-lead-cost"] + flags.to_a)
end

private def lead_cost(lid : Int64, date : String) : {Float64, Float64, Float64}
  GalaxyLedger::Database.open do |db|
    db.query_one(
      "SELECT cumulative_cost_usd, current_cost_usd, baseline_cost_usd FROM ledger_session_daily_usages " \
      "WHERE ledger_session_id = ? AND date = ? AND process_key = 'a-plus-lead'",
      lid, date, as: {Float64, Float64, Float64})
  end
end

describe "CLI Integration - set-lead-cost" do
  it "sets the day's cost by conversation id and prints JSON" do
    lid = GalaxyLedger::Database.create_session("lead-conv-a")
    flush_wal

    result = run_binary(["set-lead-cost", "--session", "lead-conv-a", "--date", "2026-12-14", "--cost", "12.7953674", "--total", "30"])

    result[:status].should eq(0)
    json = JSON.parse(result[:output])
    json["ledger_session_id"].as_i64.should eq(lid)
    json["session"].as_s.should eq("lead-conv-a")
    json["date"].as_s.should eq("2026-12-14")
    json["cost_usd"].as_f.should eq(12.7953674)
    json["total_cost_usd"].as_f.should eq(30.0)
    json["changed"].as_bool.should be_true
    lead_cost(lid, "2026-12-14").should eq({12.7953674, 30.0, 30.0})
  end

  it "prints changed false on a repeat and leaves the figures" do
    lid = GalaxyLedger::Database.create_session("lead-conv-b")
    flush_wal
    flags = {"--session", "lead-conv-b", "--date", "2026-12-14", "--cost", "1.25", "--total", "1.25"}

    set_lead_cost(*flags)
    result = set_lead_cost(*flags)

    result[:status].should eq(0)
    JSON.parse(result[:output])["changed"].as_bool.should be_false
    lead_cost(lid, "2026-12-14").should eq({1.25, 1.25, 1.25})
  end

  it "sets rather than adds when called with a new figure" do
    lid = GalaxyLedger::Database.create_session("lead-conv-c")
    flush_wal

    set_lead_cost("--session", "lead-conv-c", "--date", "2026-12-14", "--cost", "1.00", "--total", "1.00")
    set_lead_cost("--session", "lead-conv-c", "--date", "2026-12-14", "--cost", "1.75", "--total", "1.75")

    lead_cost(lid, "2026-12-14").should eq({1.75, 1.75, 1.75})
  end

  it "accepts --ledger-session-id" do
    lid = GalaxyLedger::Database.create_session("lead-conv-d")
    flush_wal

    result = set_lead_cost("--ledger-session-id", lid.to_s, "--date", "2026-12-14", "--cost", "2", "--total", "3")

    result[:status].should eq(0)
    JSON.parse(result[:output])["session"].raw.should be_nil
    lead_cost(lid, "2026-12-14").should eq({2.0, 3.0, 3.0})
  end

  it "exits 2 for a conversation the ledger doesn't know" do
    result = run_binary(["set-lead-cost", "--session", "lead-conv-unknown", "--date", "2026-12-14", "--cost", "1", "--total", "1"])
    result[:status].should eq(2)
    result[:error].should contain("Error:")
  end

  it "exits 1 for a missing --date, a bad date, a negative cost, and a total below the cost" do
    GalaxyLedger::Database.create_session("lead-conv-e")
    flush_wal

    [
      ["--session", "lead-conv-e", "--cost", "1", "--total", "1"],
      ["--session", "lead-conv-e", "--date", "2026-13-45", "--cost", "1", "--total", "1"],
      ["--session", "lead-conv-e", "--date", "2026-12-14", "--cost", "-1", "--total", "1"],
      ["--session", "lead-conv-e", "--date", "2026-12-14", "--cost", "2", "--total", "1"],
    ].each do |flags|
      result = run_binary(["set-lead-cost"] + flags)
      result[:status].should eq(1)
      result[:error].should contain("Error:")
    end
  end

  it "is counted by spend" do
    lid = GalaxyLedger::Database.create_session("lead-conv-f")
    today = GalaxyLedger::LedgerTime.today_str
    status = GalaxyLedger::ContextStatus.from_json(%({"session_id":"spec-proc","context":{"tokens_used":5000},"cost":{"usd":5.00}}))
    GalaxyLedger::Database.update_session_metrics(lid, status)
    flush_wal

    set_lead_cost("--session", "lead-conv-f", "--date", today, "--cost", "2.50", "--total", "2.50")[:status].should eq(0)

    run_here(["spend", "#{today}..#{today}"])[:output].should contain("Total Cost:       $7.50")
  end
end

# A known conversation with one request on 2026-12-05, before a floor of
# 2026-12-10, in a projects folder under `dir`.
private def seed_backfill_fixture(dir : Path) : Int64
  lid = GalaxyLedger::Database.create_session("backfill-conv")
  GalaxyLedger::Database.set_transcript_floor("2026-12-10")
  flush_wal
  Dir.mkdir_p(dir / "proj")
  at = Time.local(2026, 12, 5, 10, 0, 0)
  line = usage_record("req-1", at, [40_232, 12_035_787, 68_966_747, 3_927_295_662_i64], session: "backfill-conv")
  File.write(dir / "proj" / "backfill-conv.jsonl", line + "\n")
  lid
end

describe "CLI Integration - backfill-usage" do
  it "prints each day's counts on a dry run and writes nothing" do
    with_transcript_dir do |dir|
      lid = seed_backfill_fixture(dir)

      result = run_binary(["backfill-usage", "--since", "2026-12-01", "--dry-run", "--projects-dir", dir.to_s])

      result[:status].should eq(0)
      result[:output].should contain("(dry run: nothing written)")
      result[:output].should match(/^  2026-12-05\s+1 requests   in 40,232 · out 12,035,787 · writes 68,966,747 · reads 3,927,295,662 = 4,008,338,428$/m)
      result[:output].should contain("Spend would count transcript tokens from 2026-12-01 (now 2026-12-10)")
      transcript_tokens(lid).should eq([0, 0, 0, 0])
      GalaxyLedger::Database.transcript_floor.should eq("2026-12-10")
    end
  end

  it "books the counts, moves the floor, and spend prints them" do
    with_transcript_dir do |dir|
      seed_backfill_fixture(dir)

      result = run_here(["backfill-usage", "--since", "2026-12-01", "--projects-dir", dir.to_s])

      result[:status].should eq(0)
      result[:output].should contain("1 files in 1 sessions")
      result[:output].should contain("Spend counts transcript tokens from 2026-12-01 (was 2026-12-10)")
      run_here(["spend", "2026-12-05..2026-12-05"])[:output].should contain("Total Tokens:     4,008,338,428")
    end
  end

  it "exits 1 for a bad --since" do
    result = run_binary(["backfill-usage", "--since", "Dec 1"])
    result[:status].should eq(1)
    result[:error].should contain("Error:")
  end
end
