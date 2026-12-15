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
