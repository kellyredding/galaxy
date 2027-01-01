require "./spec_helper"

# Starts now, but reaches the timeline binary only once `gate` exists, as a
# hook's detached recorder can on a busy machine.
private def start_slow_recorder(gate : Path, name : String) : Process
  script = %(until [ -e "$1" ]; do sleep 0.02; done; exec "$GALAXY_TIMELINE_BIN" record "$2")
  Process.new("/bin/dash", ["-c", script, "dash", gate.to_s, name], env: binary_env)
end

# Starts the stand-in as a hook would, with a PATH that holds no program.
private def start_record(name : String, text : String) : Process
  Process.new(SPEC_TIMELINE_NOOP.to_s, ["record", name],
    input: IO::Memory.new(text), env: binary_env.merge({"PATH" => "/nonexistent"}))
end

describe "the programs a hook may start" do
  it "has none installed until an example installs one" do
    [SPEC_TIMELINE_NOOP, SPEC_AGENTS_NOOP, SPEC_ARTIFACTS_NOOP, SPEC_GALAXY_NOOP].each do |path|
      File.exists?(path).should be_false
    end
  end

  it "takes an installed stand-in away again, or puts back the one it replaced" do
    with_silent_timeline do
      silent = stand_in_script(SPEC_TIMELINE_NOOP).should_not be_nil
      with_recorded_timeline { |_| stand_in_script(SPEC_TIMELINE_NOOP).should_not eq(silent) }
      stand_in_script(SPEC_TIMELINE_NOOP).should eq(silent)
      File::Info.executable?(SPEC_TIMELINE_NOOP).should be_true
    end
    File.exists?(SPEC_TIMELINE_NOOP).should be_false
  end

  # A newly written program is checked at its first start, which on a busy Mac
  # takes over a second.
  it "is a link to the one checked-in script, never a program written anew" do
    script = File.read(SPEC_STAND_IN)
    checked_in = File.realpath(SPEC_STAND_IN)

    with_silent_timeline do
      File.realpath(SPEC_TIMELINE_NOOP).should eq(checked_in)
      with_recorded_timeline { |_| File.realpath(SPEC_TIMELINE_NOOP).should eq(checked_in) }
    end
    StandIn.open { |program| File.realpath(program.bin).should eq(checked_in) }

    File.read(SPEC_STAND_IN).should eq(script)
  end
end

describe "with_recorded_timeline" do
  it "logs what its own block records, and nothing an earlier example left running" do
    with_transcript_dir do |dir|
      gate = dir / "go"
      slow = [start_slow_recorder(gate, "left-by-an-unrecorded-example")]
      begin
        with_silent_timeline do
          with_recorded_timeline { |_| slow << start_slow_recorder(gate, "left-by-a-recorded-example") }

          with_recorded_timeline do |log|
            slow << start_slow_recorder(gate, "own")
            File.write(gate, "")
            slow.each(&.wait.success?.should(be_true))

            File.read(log).lines.reject(&.empty?).should eq(["record own"])
          end
        end
      ensure
        slow.each { |process| process.signal(Signal::KILL) rescue nil }
      end
    end
  end

  it "keeps each record's text whole, in the order made, starting no other program" do
    texts = [
      "  spaces either side  ",
      "\nblank lines\n\nand a \\n backslash, \"quotes\", $HOME, `ticks` and é — 漢字 🌌",
      "",
      {"text" => long_text}.to_json,
    ]
    with_recorded_timeline do |log|
      texts.each_with_index { |text, i| start_record("number-#{i}", text).wait.success?.should be_true }

      expected = texts.map_with_index { |text, i| "record number-#{i}\n#{text}\n" }.join
      (File.read(log) == expected).should be_true
    end
  end

  it "keeps records made at once apart" do
    # Each far more than a pipe holds at once.
    texts = (0..3).map { |i| "#{i}" * 100_000 }
    with_recorded_timeline do |log|
      texts.map_with_index { |text, i| start_record("at-once-#{i}", text) }
        .each(&.wait.success?.should(be_true))

      records = File.read(log).lines.each_slice(2).to_a.sort_by!(&.first)
      records.map(&.first).should eq((0..3).map { |i| "record at-once-#{i}" })
      (records.map(&.last) == texts).should be_true
    end
  end

  it "takes the lock for each record and gives it back" do
    with_recorded_timeline do |log|
      lock = File.new("#{log}.lock", "r+")
      begin
        # Behind the lock's one line, so taking and returning it moves it last.
        lock.puts("behind")
        lock.flush
        start_record("one", "").wait.success?.should be_true

        lock.gets.should eq("behind")
        lock.gets.should eq("lock")
      ensure
        lock.close
      end
    end
  end
end
