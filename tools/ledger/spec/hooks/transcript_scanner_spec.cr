require "../spec_helper"

describe GalaxyLedger::Hooks::TranscriptScanner do
  test_session_id = "transcript-test-session"

  # What the turn now ending took, read from these records.
  follow_ups = ->(lines : Array(String), prompt : String?) do
    with_transcript(lines) do |path|
      GalaxyLedger::Hooks::TranscriptScanner
        .follow_up_messages(path, test_session_id, prompt)
    end
  end

  taken = ->(lines : Array(String), prompt : String?) do
    follow_ups.call(lines, prompt).map(&.content)
  end

  enqueue = ->(at : Int32, content : String?) do
    queue_record("enqueue", at, content, session: test_session_id)
  end

  remove = ->(at : Int32, content : String, reason : String) do
    queue_record("remove", at, content, session: test_session_id, reason: reason)
  end

  describe ".follow_up_messages" do
    it "lists what the turn took, with when each was queued" do
      messages = follow_ups.call([
        typed_record("start", 0),
        reply_record(1),
        enqueue.call(2, "also check the tests"),
        enqueue.call(3, "and the docs too"),
        folded_record("also check the tests", 2, 4),
        delivered_record("and the docs too", 3, 5),
      ], "start")

      messages.map(&.content)
        .should eq(["also check the tests", "and the docs too"])
      messages.map(&.timestamp)
        .should eq([transcript_stamp(2), transcript_stamp(3)])
    end

    it "lists an enqueue with no text, with the text its delivery holds" do
      messages = follow_ups.call([
        reply_record(0),
        enqueue.call(1, nil),
        enqueue.call(2, nil),
        folded_record("folded in", 1, 3),
        delivered_record("delivered after", 2, 4),
      ], nil)

      messages.map(&.content).should eq(["folded in", "delivered after"])
      messages.map(&.timestamp)
        .should eq([transcript_stamp(1), transcript_stamp(2)])
    end

    it "leaves out a message still waiting in the queue" do
      taken.call([
        enqueue.call(0, "taken"),
        enqueue.call(1, "still waiting"),
        enqueue.call(2, nil),
        folded_record("taken", 0, 3),
      ], nil).should eq(["taken"])
    end

    it "leaves the waiting one when the words taken arrived with no enqueued text" do
      messages = follow_ups.call([
        enqueue.call(0, nil),
        enqueue.call(1, "same words"),
        remove.call(2, "same words", "absorbed_mid_turn"),
        folded_record("same words", 0, 2),
      ], nil)

      messages.map(&.timestamp).should eq([transcript_stamp(0)])
    end

    ["turn_duration", "stop_hook_summary"].each do |subtype|
      it "leaves out what an earlier turn took, ended by #{subtype}" do
        taken.call([
          enqueue.call(0, "the last turn's"),
          delivered_record("the last turn's", 0, 1),
          reply_record(2),
          enqueue.call(3, "queued then, taken now"),
          turn_end_record(4, subtype),
          delivered_record("queued then, taken now", 3, 5),
          reply_record(6),
        ], nil).should eq(["queued then, taken now"])
      end
    end

    it "takes an interrupt as the end of a turn" do
      taken.call([
        enqueue.call(0, "the interrupted turn's"),
        folded_record("the interrupted turn's", 0, 1),
        typed_record("[Request interrupted by user]", 2),
        enqueue.call(3, "this turn's"),
        folded_record("this turn's", 3, 4),
      ], nil).should eq(["this turn's"])
    end

    it "keeps a failed turn's own while its error is the last record" do
      taken.call([
        enqueue.call(0, "sent mid-turn"),
        folded_record("sent mid-turn", 0, 1),
        reply_record(2, api_error: true),
      ], nil).should eq(["sent mid-turn"])
    end

    it "leaves a failed turn's to that turn once another follows" do
      taken.call([
        enqueue.call(0, "the failed turn's"),
        folded_record("the failed turn's", 0, 1),
        reply_record(2, api_error: true),
        typed_record("try again", 3),
        reply_record(4),
      ], "try again").should be_empty
    end

    it "doesn't take a removal alone as a message taken" do
      taken.call([
        enqueue.call(0, "removed alone"),
        remove.call(1, "removed alone", "absorbed_mid_turn"),
      ], nil).should be_empty
    end

    # Claude Code can stamp an enqueue well after the time its delivery names.
    it "lists one whose enqueue is stamped later than its delivery names" do
      messages = follow_ups.call([
        queue_record("enqueue", 5.081, "stamped late", session: test_session_id),
        folded_record("stamped late\n", 5, 6),
        queue_record("enqueue", 7.5, "and as a prompt", session: test_session_id),
        delivered_record("and as a prompt", 7, 8),
      ], nil)

      messages.map(&.content).should eq(["stamped late", "and as a prompt"])
      messages.map(&.timestamp)
        .should eq([transcript_stamp(5.081), transcript_stamp(7.5)])
    end

    it "takes the nearest in time of two enqueues with the words delivered" do
      messages = follow_ups.call([
        enqueue.call(0, "same words"),
        queue_record("enqueue", 5.081, "same words", session: test_session_id),
        folded_record("same words", 5, 6),
      ], nil)

      messages.map(&.timestamp).should eq([transcript_stamp(5.081)])
    end

    it "doesn't go by the words of an enqueue written after the delivery" do
      taken.call([
        folded_record("sent again", 0, 1),
        enqueue.call(2, "sent again"),
      ], nil).should be_empty
    end

    # The second delivery is nearer the first enqueue, which is already taken.
    it "matches each enqueue to one delivery" do
      messages = follow_ups.call([
        enqueue.call(0, "again"),
        enqueue.call(3, "again"),
        folded_record("again", 0, 4),
        folded_record("again", 1, 5),
      ], nil)

      messages.map(&.timestamp)
        .should eq([transcript_stamp(0), transcript_stamp(3)])
    end

    # A StopFailure reads the file after Claude Code has written past the
    # error, so what follows says nothing about the turn that failed.
    {
      "nothing"              => [] of String,
      "the turn's end mark"  => [turn_end_record(7)],
      "the next turn's work" => [
        turn_end_record(7),
        delivered_record("the next turn's prompt", 4, 8),
        reply_record(9),
        queue_record("enqueue", 10, "folded into the next turn", session: test_session_id),
        folded_record("folded into the next turn", 10, 11),
      ],
    }.each do |what, after|
      it "lists the failed turn's when its error is followed by #{what}" do
        lines = [
          enqueue.call(0, "the turn before's"),
          folded_record("the turn before's", 0, 1),
          turn_end_record(2),
          enqueue.call(3, "the failed turn's"),
          enqueue.call(4, "the next turn's prompt"),
          folded_record("the failed turn's", 3, 5),
          reply_record(6, api_error: true),
        ] + after

        with_transcript(lines) do |path|
          GalaxyLedger::Hooks::TranscriptScanner
            .follow_up_messages(path, test_session_id, "go", failed_since: transcript_stamp(3))
            .map(&.content)
            .should eq(["the failed turn's"])
        end
      end
    end

    # The turn now failing began at 4, and its own error isn't written yet.
    earlier = [
      enqueue.call(0, "the earlier turn's"),
      folded_record("the earlier turn's", 0, 1),
      reply_record(2, api_error: true),
    ]
    {
      "it has written some" => {[
        typed_record("go", 4),
        enqueue.call(5, "this turn's"),
        folded_record("this turn's", 5, 6),
      ], ["this turn's"]},
      "it has written nothing" => {[] of String, [] of String},
    }.each do |what, (current, expected)|
      it "never lists an earlier failed turn's under this one when #{what}" do
        with_transcript(earlier + current) do |path|
          GalaxyLedger::Hooks::TranscriptScanner
            .follow_up_messages(path, test_session_id, "go", failed_since: transcript_stamp(4))
            .map(&.content)
            .should eq(expected)
        end
      end
    end

    it "counts no error where either stamp can't be read" do
      lines = ->(error : String) do
        [
          enqueue.call(0, "taken"),
          folded_record("taken", 0, 1),
          error,
          turn_end_record(3),
        ]
      end
      unstamped = reply_record(2, api_error: true).sub(transcript_stamp(2), "garbled")

      {
        {unstamped, transcript_stamp(0)},
        {reply_record(2, api_error: true), "garbled"},
      }.each do |(error, began)|
        with_transcript(lines.call(error)) do |path|
          GalaxyLedger::Hooks::TranscriptScanner
            .follow_up_messages(path, test_session_id, "go", failed_since: began)
            .should be_empty
        end
      end
    end

    # Words typed again after the error belong to the next turn, and mustn't
    # make the failed turn's queued prompt look typed.
    it "leaves out a failed turn's queued prompt, typed again after its error" do
      lines = [
        enqueue.call(0, "go"),
        delivered_record("go", 0, 1),
        reply_record(2, api_error: true),
        turn_end_record(3),
        typed_record("go", 4),
        reply_record(5),
      ]

      with_transcript(lines) do |path|
        GalaxyLedger::Hooks::TranscriptScanner
          .follow_up_messages(path, test_session_id, "go", failed_since: transcript_stamp(0))
          .should be_empty
      end
    end

    it "lists words folded in before any reply that repeat the typed prompt" do
      taken.call([
        typed_record("yes", 0),
        enqueue.call(1, "yes"),
        folded_record("yes", 1, 2),
        reply_record(3),
      ], "yes").should eq(["yes"])
    end

    it "lists two sends of the same words as the two they were" do
      taken.call([
        enqueue.call(0, "again"),
        enqueue.call(1, "again"),
        remove.call(2, "again", "absorbed_mid_turn"),
        folded_record("again", 0, 2),
        remove.call(3, "again", "absorbed_mid_turn"),
        folded_record("again", 1, 3),
      ], nil).should eq(["again", "again"])
    end

    it "leaves out a message handed to a subagent" do
      taken.call([
        enqueue.call(0, "for the helper"),
        remove.call(1, "for the helper", "delivered_to_agent"),
      ], nil).should be_empty
    end

    it "doesn't list the queued prompt that started the turn" do
      taken.call([
        turn_end_record(0),
        enqueue.call(1, "go"),
        enqueue.call(2, "and this"),
        delivered_record("go", 1, 3),
        delivered_record("and this", 2, 3),
        reply_record(4),
      ], "go").should eq(["and this"])
    end

    it "knows the prompt by the text delivered, when the enqueue differs" do
      taken.call([
        enqueue.call(0, nil),
        delivered_record("go", 0, 1),
        reply_record(2),
      ], "go").should be_empty

      taken.call([
        enqueue.call(0, "hello"),
        delivered_record("<agent-message>hello</agent-message>", 0, 1, meta: true),
        reply_record(2),
      ], "<agent-message>hello</agent-message>").should be_empty
    end

    it "lists words sent mid-turn that repeat the typed prompt" do
      taken.call([
        typed_record("yes", 0),
        reply_record(1),
        enqueue.call(2, "yes"),
        folded_record("yes", 2, 3),
      ], "yes").should eq(["yes"])
    end

    it "filters out task-notification entries, with or without text" do
      notice = "<task-notification>\n<task-id>abc</task-id>\n</task-notification>"

      taken.call([
        enqueue.call(0, "real user message"),
        enqueue.call(1, notice),
        enqueue.call(2, nil),
        folded_record("real user message", 0, 3),
        folded_record(notice, 1, 3),
        delivered_record(notice, 2, 3),
      ], nil).should eq(["real user message"])
    end

    it "filters by session ID" do
      taken.call([
        enqueue.call(0, "matching session"),
        queue_record("enqueue", 1, "wrong session", session: "other-session-id"),
        folded_record("matching session", 0, 2),
        folded_record("wrong session", 1, 2),
      ], nil).should eq(["matching session"])
    end

    it "returns empty array for missing file" do
      messages =
        GalaxyLedger::Hooks::TranscriptScanner
          .follow_up_messages(
            "/tmp/nonexistent-transcript.jsonl",
            test_session_id,
          )

      messages.should be_empty
    end

    it "returns empty array for empty file" do
      follow_ups.call([] of String, nil).should be_empty
    end

    it "skips malformed JSONL lines gracefully" do
      taken.call([
        "not valid json at all",
        "[1,2,3]",
        enqueue.call(0, "valid entry"),
        folded_record("valid entry", 0, 1),
        %|{"incomplete": true|,
      ], nil).should eq(["valid entry"])
    end

    it "serializes FollowUpMessage to JSON correctly" do
      messages = follow_ups.call([
        enqueue.call(0, "test message"),
        folded_record("test message", 0, 1),
      ], nil)

      parsed = JSON.parse(messages.to_json)
      parsed[0].as_h.keys.should eq(["content", "timestamp"])
      parsed[0]["content"].as_s.should eq("test message")
      parsed[0]["timestamp"].as_s.should eq(transcript_stamp(0))
    end
  end

  # What separates a queued message that becomes its own turn from one
  # that never will. Nothing at submit time can tell them apart — only
  # these records, written afterwards, can.
  describe ".queue_state" do
    state_of = ->(lines : Array(String), prompt : String, ended_at : Time) do
      with_transcript(lines) do |path|
        GalaxyLedger::Hooks::TranscriptScanner
          .queue_state(path, prompt, ended_at)
      end
    end

    it "is gone for a delivered prompt whose enqueue had no text" do
      state_of.call([
        queue_record("enqueue", 0),
        queue_record("dequeue", 1),
        delivered_record("the prompt", 0, 2),
      ], "the prompt", Time.utc)
        .should eq(GalaxyLedger::Hooks::TranscriptScanner::QueueState::Gone)
    end

    it "is gone for one with no text folded into the running turn" do
      state_of.call([
        queue_record("enqueue", 0),
        folded_record("the prompt", 0, 2),
      ], "the prompt", Time.utc)
        .should eq(GalaxyLedger::Hooks::TranscriptScanner::QueueState::Gone)
    end

    it "doesn't count a delivery written after the turn ended" do
      state_of.call([
        queue_record("enqueue", 0),
        delivered_record("the prompt", 0, 2),
      ], "the prompt", TRANSCRIPT_BASE + 1.second)
        .should eq(GalaxyLedger::Hooks::TranscriptScanner::QueueState::Unknown)
    end

    it "doesn't count a delivery of other words" do
      state_of.call([
        queue_record("enqueue", 0),
        delivered_record("something else", 0, 1),
      ], "the prompt", Time.utc)
        .should eq(GalaxyLedger::Hooks::TranscriptScanner::QueueState::Unknown)
    end

    it "can't say while a later enqueue with no text is still out" do
      state_of.call([
        queue_record("enqueue", 0),
        delivered_record("same words", 0, 1),
        queue_record("enqueue", 2),
      ], "same words", Time.utc)
        .should eq(GalaxyLedger::Hooks::TranscriptScanner::QueueState::Unknown)
    end

    it "is queued for the same words waiting again under their text" do
      state_of.call([
        queue_record("enqueue", 0),
        delivered_record("same words", 0, 1),
        queue_record("enqueue", 2, "same words"),
      ], "same words", Time.utc)
        .should eq(GalaxyLedger::Hooks::TranscriptScanner::QueueState::Queued)
    end

    it "is queued for a message still waiting" do
      with_queue_transcript([{"enqueue", "still waiting"}]) do |t|
        GalaxyLedger::Hooks::TranscriptScanner
          .queue_state(t, "still waiting")
          .should eq(
            GalaxyLedger::Hooks::TranscriptScanner::QueueState::Queued
          )
      end
    end

    # Two notifications delivered together: the second was set aside
    # behind the first one's fresh turn, then dequeued into that same
    # turn — answered, and never a turn of its own.
    it "is gone once a dequeue took it before the turn ended" do
      with_queue_transcript([
        {"enqueue", "first notification"},
        {"enqueue", "second notification"},
        {"dequeue", ""},
        {"dequeue", ""},
      ]) do |t|
        GalaxyLedger::Hooks::TranscriptScanner
          .queue_state(t, "second notification")
          .should eq(
            GalaxyLedger::Hooks::TranscriptScanner::QueueState::Gone
          )
      end
    end

    # A dequeue after the turn ended is the message starting its own
    # turn, which is exactly what an opener is for.
    it "is queued when the dequeue comes after the turn ended" do
      t0 = Time.utc - 1.minute
      with_queue_transcript([
        {"enqueue", "picked up", t0},
        {"dequeue", "", t0 + 2.seconds},
      ]) do |t|
        GalaxyLedger::Hooks::TranscriptScanner
          .queue_state(t, "picked up", t0 + 1.second)
          .should eq(
            GalaxyLedger::Hooks::TranscriptScanner::QueueState::Queued
          )
      end
    end

    # Milliseconds apart, because that is where real ones land: most
    # dequeue within the second their turn ended.
    it "tells a dequeue just before the end from one just after" do
      t0 = Time.utc - 1.minute
      ended = t0 + 500.milliseconds

      with_queue_transcript([
        {"enqueue", "early", t0},
        {"dequeue", "", ended - 5.milliseconds},
      ]) do |t|
        GalaxyLedger::Hooks::TranscriptScanner
          .queue_state(t, "early", ended)
          .should eq(
            GalaxyLedger::Hooks::TranscriptScanner::QueueState::Gone
          )
      end

      with_queue_transcript([
        {"enqueue", "late", t0},
        {"dequeue", "", ended + 5.milliseconds},
      ]) do |t|
        GalaxyLedger::Hooks::TranscriptScanner
          .queue_state(t, "late", ended)
          .should eq(
            GalaxyLedger::Hooks::TranscriptScanner::QueueState::Queued
          )
      end
    end

    # A dequeue from before the prompt was queued drained something
    # else; it says nothing about this one.
    it "ignores a dequeue that came before it was queued" do
      with_queue_transcript([
        {"dequeue", ""},
        {"enqueue", "queued after"},
      ]) do |t|
        GalaxyLedger::Hooks::TranscriptScanner
          .queue_state(t, "queued after")
          .should eq(
            GalaxyLedger::Hooks::TranscriptScanner::QueueState::Queued
          )
      end
    end

    it "is gone for a message folded into the running turn" do
      with_queue_transcript([
        {"enqueue", "absorbed"},
        {"remove", "absorbed"},
      ]) do |t|
        GalaxyLedger::Hooks::TranscriptScanner
          .queue_state(t, "absorbed")
          .should eq(
            GalaxyLedger::Hooks::TranscriptScanner::QueueState::Gone
          )
      end
    end

    it "is gone when the whole queue was discarded" do
      with_queue_transcript([
        {"enqueue", "cleared"},
        {"popAll", "cleared"},
      ]) do |t|
        GalaxyLedger::Hooks::TranscriptScanner
          .queue_state(t, "cleared")
          .should eq(
            GalaxyLedger::Hooks::TranscriptScanner::QueueState::Gone
          )
      end
    end

    # popAll empties the queue, and a message that was never in it is
    # not something this transcript can speak to either way.
    it "stays unknown when popAll clears a queue it was not in" do
      with_queue_transcript([{"popAll", "someone else's"}]) do |t|
        GalaxyLedger::Hooks::TranscriptScanner
          .queue_state(t, "never queued here")
          .should eq(
            GalaxyLedger::Hooks::TranscriptScanner::QueueState::Unknown
          )
      end
    end

    it "is unknown for a transcript that never mentions it" do
      with_queue_transcript([{"enqueue", "another message"}]) do |t|
        GalaxyLedger::Hooks::TranscriptScanner
          .queue_state(t, "not in here")
          .should eq(
            GalaxyLedger::Hooks::TranscriptScanner::QueueState::Unknown
          )
      end
    end

    it "is unknown with no transcript to read" do
      GalaxyLedger::Hooks::TranscriptScanner
        .queue_state(nil, "anything")
        .should eq(
          GalaxyLedger::Hooks::TranscriptScanner::QueueState::Unknown
        )

      GalaxyLedger::Hooks::TranscriptScanner
        .queue_state("/nonexistent/transcript.jsonl", "anything")
        .should eq(
          GalaxyLedger::Hooks::TranscriptScanner::QueueState::Unknown
        )
    end

    # Re-queued after being absorbed once: the later enqueue is what
    # counts, or a message sent twice could never open a turn again.
    it "follows the last word on a message queued twice" do
      with_queue_transcript([
        {"enqueue", "same text"},
        {"remove", "same text"},
        {"enqueue", "same text"},
      ]) do |t|
        GalaxyLedger::Hooks::TranscriptScanner
          .queue_state(t, "same text")
          .should eq(
            GalaxyLedger::Hooks::TranscriptScanner::QueueState::Queued
          )
      end
    end
  end

  describe ".forked_from" do
    it "names the parent's launch id from the first copied record" do
      with_jsonl([
        %|{"type":"mode","sessionId":"fork-1"}|,
        %|{"type":"attachment","sessionId":"fork-1","session_id":"launch-1"}|,
        %|{"type":"user","sessionId":"fork-1","session_id":"fork-1"}|,
      ]) do |t|
        GalaxyLedger::Hooks::TranscriptScanner
          .forked_from(t, "fork-1").should eq("launch-1")
      end
    end

    it "is nil when every record is the fork's own" do
      with_jsonl([
        %|{"type":"user","sessionId":"fork-1","session_id":"fork-1"}|,
      ]) do |t|
        GalaxyLedger::Hooks::TranscriptScanner
          .forked_from(t, "fork-1").should be_nil
      end
    end

    it "is nil for a missing transcript" do
      GalaxyLedger::Hooks::TranscriptScanner
        .forked_from("/nonexistent/fork.jsonl", "fork-1").should be_nil
    end
  end

  describe ".continued_in" do
    it "names the session a trailing continued-in record hands off to" do
      with_jsonl([
        %|{"type":"assistant","sessionId":"parent-1"}|,
        %|{"type":"system","subtype":"turn_duration"}|,
        %|{"type":"continued-in","sessionId":"parent-1","continuedInSessionId":"fork-1"}|,
      ]) do |t|
        GalaxyLedger::Hooks::TranscriptScanner
          .continued_in(t).should eq("fork-1")
      end
    end

    it "ignores a hand-off the conversation came back from" do
      with_jsonl([
        %|{"type":"continued-in","sessionId":"parent-1","continuedInSessionId":"fork-1"}|,
        %|{"type":"user","sessionId":"parent-1"}|,
      ]) do |t|
        GalaxyLedger::Hooks::TranscriptScanner
          .continued_in(t).should be_nil
      end
    end

    it "is nil when nothing was handed off" do
      with_jsonl([%|{"type":"assistant","sessionId":"parent-1"}|]) do |t|
        GalaxyLedger::Hooks::TranscriptScanner
          .continued_in(t).should be_nil
      end
    end

    it "reads only the tail of a long transcript" do
      filler = %|{"type":"assistant","sessionId":"parent-1","pad":"#{"x" * 1000}"}|
      lines = Array.new(200, filler)
      lines << %|{"type":"continued-in","sessionId":"parent-1","continuedInSessionId":"fork-1"}|
      with_jsonl(lines) do |t|
        GalaxyLedger::Hooks::TranscriptScanner
          .continued_in(t).should eq("fork-1")
      end
    end
  end
end

private def with_jsonl(lines : Array(String), &)
  file = File.tempfile("transcript", ".jsonl")
  lines.each { |line| file.puts(line) }
  file.close
  begin
    yield file.path
  ensure
    File.delete(file.path)
  end
end
