require "../spec_helper"

private def seed_review(detail : String?) : Int64
  seed_event(
    event_type: "scrollback:reviewed",
    source: "spec",
    detail_data: detail,
    ledger_session_id: 4242_i64,
  )
end

describe "CLI message command", tags: "integration" do
  it "prints the stored message verbatim" do
    message = "Summary first.\n\n\n[1]\n> quoted \"line\" — ✓\nmy note"
    id = seed_review({message: message, note_count: 1}.to_json)

    result = run_binary(["message", id.to_s])

    result[:status].should eq(0)
    result[:output].should eq(message + "\n")
    result[:error].should be_empty
  end

  it "prints the message of a driven session's input event" do
    message = "Summary.\n\n\n[1]\n> the worker's line\nthe lead's note"
    id = seed_event(
      event_type: "session.input:sent",
      source: "galaxy-app/driven",
      detail_data: {message: message, owner: "Atlas lead", note_count: 1}.to_json,
      ledger_session_id: 4242_i64,
    )

    result = run_binary(["message", id.to_s])

    result[:status].should eq(0)
    result[:output].should eq(message + "\n")
  end

  it "ends with exactly one newline" do
    id = seed_review({message: "ends with newlines\n\n"}.to_json)

    result = run_binary(["message", id.to_s])

    result[:status].should eq(0)
    result[:output].should eq("ends with newlines\n")
  end

  it "prints a message too large for a command argument" do
    message = (1..2000).map { |n| "line #{n} of a long review" }.join("\n")
    id = seed_review({message: message}.to_json)

    result = run_binary(["message", id.to_s])

    result[:status].should eq(0)
    result[:output].should eq(message + "\n")
  end

  it "errors on an event that does not exist" do
    result = run_binary(["message", "999999"])

    result[:status].should_not eq(0)
    result[:output].should be_empty
    result[:error].should contain("event #999999 not found")
  end

  it "errors on an event with no detail" do
    id = seed_review(nil)

    result = run_binary(["message", id.to_s])

    result[:status].should_not eq(0)
    result[:output].should be_empty
    result[:error].should contain("has no message")
  end

  it "errors on detail without a message" do
    id = seed_review({note_count: 3}.to_json)

    result = run_binary(["message", id.to_s])

    result[:status].should_not eq(0)
    result[:error].should contain("has no message")
    result[:error].should contain("scrollback:reviewed")
  end

  it "errors on a message that is not a string" do
    id = seed_review(%({"message":{"text":"nested"}}))

    result = run_binary(["message", id.to_s])

    result[:status].should_not eq(0)
    result[:error].should contain("has no message")
  end

  it "errors without an event id" do
    result = run_binary(["message"])

    result[:status].should_not eq(0)
    result[:error].should contain("event ID is required")
  end

  it "errors on an unknown option" do
    result = run_binary(["message", "--json"])

    result[:status].should_not eq(0)
    result[:error].should contain("Unknown option '--json'")
  end

  it "describes itself with --help" do
    result = run_binary(["message", "--help"])

    result[:status].should eq(0)
    result[:output].should contain("galaxy-timeline message ID")
    result[:output].should contain("plain text")
  end
end
