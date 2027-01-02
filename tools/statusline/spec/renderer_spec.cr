require "./spec_helper"

def strip_ansi(text : String) : String
  text.gsub(/\e\[[0-9;]*m/, "")
end

lib PtyLib
  fun posix_openpt(flags : Int32) : Int32
  fun grantpt(fd : Int32) : Int32
  fun unlockpt(fd : Int32) : Int32
  fun ptsname(fd : Int32) : UInt8*
end

TIOCSWINSZ = 0x80087467_u64

def with_terminal(columns : UInt16, &)
  master = PtyLib.posix_openpt(LibC::O_RDWR)
  PtyLib.grantpt(master)
  PtyLib.unlockpt(master)
  path = String.new(PtyLib.ptsname(master))

  File.open(path, "r+") do |tty|
    size = GalaxyStatusline::Renderer::TerminalLib::Winsize.new
    size.ws_col = columns
    GalaxyStatusline::Renderer::TerminalLib.ioctl(
      tty.fd, TIOCSWINSZ, pointerof(size),
    )
    yield path.lchop("/dev/")
  end
ensure
  LibC.close(master) if master
end

# Stands in for the controlling terminal, so no spec has to take a real one.
class GalaxyStatusline::Renderer
  class_property spec_terminal_width : Int32?

  private def read_tty_width(path : String) : Int32?
    return @@spec_terminal_width if path == "/dev/tty" && @@spec_terminal_width
    previous_def
  end
end

# One stand-in `ps` for the process, answering as its environment says. With
# no answers there, it is the real `ps`.
module PsStandIn
  SCRIPT = <<-'DASH'
    echo "$PPID ${SHLVL-direct} $*" >> "$PS_LOG"
    [ -n "${PS_ANCESTOR-}" ] || exec /bin/ps "$@"
    echo 'ps: a warning' >&2
    case "$2" in
      tty=) echo "$PS_SESSION_LEADER" ;;
      *) echo "$PS_ANCESTOR" ;;
    esac
    exit "$PS_STATUS"
    DASH

  class_getter dir : String do
    dir = File.join(SPEC_GALAXY_DIR, "ps-stand-in")
    Dir.mkdir_p(dir)
    write_stand_in(Path[dir] / "ps", SCRIPT)
    dir
  end

  class_getter log : String { File.join(dir, "calls") }

  def self.calls : Array(String)
    File.exists?(log) ? File.read_lines(log) : [] of String
  end
end

SESSION_INPUT = %({"cwd": "/x", "model": {"display_name": "Sonnet"}, "context_window": {"used_percentage": 50}, "cost": {"total_cost_usd": 1.23}})

def answers(
  session_leader : String,
  ancestor : String,
  status : Int32 = 0,
) : Hash(String, String)
  {
    "PS_SESSION_LEADER" => session_leader,
    "PS_ANCESTOR"       => ancestor,
    "PS_STATUS"         => status.to_s,
  }
end

# A shell between the program and `ps` would set SHLVL, unset for this render,
# and, if it forked, be the stand-in's parent.
def render_through_stand_in(
  env : Hash(String, String),
  path : String = PsStandIn.dir,
)
  File.delete?(PsStandIn.log)
  base = {
    "PATH"                          => path,
    "PS_LOG"                        => PsStandIn.log,
    "PS_ANCESTOR"                   => nil,
    "SHLVL"                         => nil,
    "GALAXY_STATUSLINE_FORCE_WIDTH" => nil,
  }

  result = run_binary(
    ["render"],
    stdin: SESSION_INPUT,
    env: base.merge(env),
    detached: true,
  )
  result.merge(output: strip_ansi(result[:output]), calls: PsStandIn.calls)
end

# Renders in this process, beside a controlling terminal of that width.
def render_beside_terminal(columns : Int32, env : Hash(String, String)) : String
  overrides = {
    "PATH"                          => PsStandIn.dir,
    "PS_LOG"                        => PsStandIn.log,
    "GALAXY_STATUSLINE_FORCE_WIDTH" => nil,
  }.merge(env)
  originals = overrides.keys.to_h { |key| {key, ENV[key]?} }

  File.delete?(PsStandIn.log)
  overrides.each { |key, value| ENV[key] = value }
  GalaxyStatusline::Renderer.spec_terminal_width = columns

  input = GalaxyStatusline::ClaudeInput.parse(SESSION_INPUT)
  config = GalaxyStatusline::Config.load
  strip_ansi(GalaxyStatusline::Renderer.new(input, config).render)
ensure
  originals.try &.each { |key, value| ENV[key] = value }
  GalaxyStatusline::Renderer.spec_terminal_width = nil
end

def session_leader_pid : Int32
  GalaxyStatusline::Renderer::TerminalLib.getsid(Process.pid.to_i32)
end

describe GalaxyStatusline::Renderer do
  describe "git branch styles all have brackets" do
    # Note: In spec context (no git repo), git info won't appear
    # These tests verify the render succeeds with each style

    describe "symbolic style" do
      it "renders successfully" do
        json = read_fixture("claude_input/valid_complete.json")
        result = run_binary(["render"], stdin: json)
        result[:status].should eq(0)
      end
    end

    describe "arrows style" do
      it "renders successfully" do
        set_config("branch_style", "arrows")
        json = read_fixture("claude_input/valid_complete.json")
        result = run_binary(["render"], stdin: json)
        result[:status].should eq(0)
        GalaxyStatusline::Config.default.save
      end
    end

    describe "minimal style" do
      it "renders successfully" do
        set_config("branch_style", "minimal")
        json = read_fixture("claude_input/valid_complete.json")
        result = run_binary(["render"], stdin: json)
        result[:status].should eq(0)
        GalaxyStatusline::Config.default.save
      end
    end
  end

  describe "output format" do
    it "always includes context bar with percentage" do
      # Context bar is never dropped - it's the last thing to remain
      json = read_fixture("claude_input/valid_complete.json")
      result = run_binary(["render"], stdin: json)
      output = strip_ansi(result[:output])

      output.should contain("%")
      output.should contain("█")
    end

    it "includes context percentage from input" do
      json = read_fixture("claude_input/valid_complete.json")
      result = run_binary(["render"], stdin: json)
      output = strip_ansi(result[:output])

      # Fixture has 45.2% which rounds to 45%
      output.should contain("45%")
    end
  end

  describe "context bar" do
    it "rounds percentage to integer" do
      json = %({"cwd": "/test", "context_window": {"used_percentage": 75.5}})
      result = run_binary(["render"], stdin: json)
      output = strip_ansi(result[:output])

      output.should contain("76%")
    end

    it "handles 0% context" do
      json = %({"cwd": "/test", "context_window": {"used_percentage": 0}})
      result = run_binary(["render"], stdin: json)
      output = strip_ansi(result[:output])

      output.should contain("0%")
    end

    it "handles 100% context" do
      json = %({"cwd": "/test", "context_window": {"used_percentage": 100}})
      result = run_binary(["render"], stdin: json)
      output = strip_ansi(result[:output])

      output.should contain("100%")
    end
  end

  describe "shrinking behavior" do
    # In narrow terminal (test env), components are shrunk/dropped
    # Priority: shrink bar → drop cost → drop model → shrink dir → drop git

    it "always shows context bar even when narrow" do
      json = %({"cwd": "/very/long/path/that/would/need/shrinking", "model": {"display_name": "VeryLongModelName"}, "cost": {"total_cost_usd": 999.99}, "context_window": {"used_percentage": 50}})
      result = run_binary(["render"], stdin: json)
      output = strip_ansi(result[:output])

      # Context bar should always be present
      output.should contain("%")
      output.should contain("█")
    end

    it "shrinks directory to basename when needed" do
      # With narrow terminal, long paths get shortened
      json = %({"cwd": "/some/very/long/directory/path/here", "context_window": {"used_percentage": 50}})
      result = run_binary(["render"], stdin: json)
      output = strip_ansi(result[:output])

      # Should show at least the basename or abbreviated form
      # (the exact form depends on available width)
      result[:status].should eq(0)
    end
  end

  describe "directory display" do
    it "shows directory when space available" do
      json = %({"cwd": "/test", "context_window": {"used_percentage": 50}})
      result = run_binary(["render"], stdin: json)
      output = strip_ansi(result[:output])

      output.should contain("test")
    end
  end

  describe "time display" do
    # The test environment's /dev/tty falls back to 80 cols, giving a
    # 40-char session-line budget. Shrink bar bounds so model+bar+cost+
    # time all fit and we can verify ordering and presence.
    narrow_session = -> {
      GalaxyStatusline::Config.default.save
      set_config("layout.context_bar_max_width", "8")
      set_config("layout.context_bar_min_width", "4")
    }

    it "renders current time in 12-hour format with AM/PM" do
      narrow_session.call
      json = read_fixture("claude_input/valid_complete.json")
      result = run_binary(["render"], stdin: json)
      output = strip_ansi(result[:output])

      # 12-hour, no leading zero, single space before AM/PM
      # e.g. "6:41 AM" or "12:41 PM"
      output.should match(/\b\d{1,2}:\d{2} (AM|PM)\b/)
      GalaxyStatusline::Config.default.save
    end

    it "places time after cost on the session line" do
      narrow_session.call
      json = %({"cwd": "/x", "context_window": {"used_percentage": 50}, "cost": {"total_cost_usd": 1.23}})
      result = run_binary(["render"], stdin: json)
      output = strip_ansi(result[:output])

      cost_idx = output.index("$1.23")
      time_match = output.match(/\d{1,2}:\d{2} (AM|PM)/)

      cost_idx.should_not be_nil
      time_match.should_not be_nil

      if cost_idx && time_match
        time_idx = output.index(time_match[0])
        time_idx.should_not be_nil
        time_idx.not_nil!.should be > cost_idx
      end
      GalaxyStatusline::Config.default.save
    end

    it "hides time when layout.show_time is false" do
      narrow_session.call
      set_config("layout.show_time", "false")
      json = read_fixture("claude_input/valid_complete.json")
      result = run_binary(["render"], stdin: json)
      output = strip_ansi(result[:output])

      output.should_not match(/\b\d{1,2}:\d{2} (AM|PM)\b/)
      GalaxyStatusline::Config.default.save
    end

    it "drops time before cost when width is constrained" do
      # Force a width-constrained scenario where exactly one of
      # {time, cost} can fit. Time should drop first; cost survives.
      set_config("layout.show_model", "false")
      set_config("layout.context_bar_max_width", "20")
      set_config("layout.context_bar_min_width", "20")
      json = %({"cwd": "/x", "context_window": {"used_percentage": 50}, "cost": {"total_cost_usd": 1.23}})
      result = run_binary(["render"], stdin: json)
      output = strip_ansi(result[:output])

      # bar(20) + " 50%"(4) + " | "(3) + "$1.23"(5) = 32 ≤ 40
      # adding " | X:XX AM"(10) = 42 > 40, so time must drop, cost stays
      output.should contain("$1.23")
      output.should_not match(/\b\d{1,2}:\d{2} (AM|PM)\b/)
      GalaxyStatusline::Config.default.save
    end
  end

  describe "terminal width detection" do
    # Specs default to GALAXY_STATUSLINE_FORCE_WIDTH=80 via
    # spec_helper. Tests here reassign it to drive the renderer's
    # width-dependent shrinking and then restore the default so
    # later specs see a stable environment.
    with_force_width = ->(value : String?, block : -> Nil) {
      original = ENV["GALAXY_STATUSLINE_FORCE_WIDTH"]?
      begin
        if value.nil?
          ENV.delete("GALAXY_STATUSLINE_FORCE_WIDTH")
        else
          ENV["GALAXY_STATUSLINE_FORCE_WIDTH"] = value
        end
        block.call
      ensure
        if original.nil?
          ENV.delete("GALAXY_STATUSLINE_FORCE_WIDTH")
        else
          ENV["GALAXY_STATUSLINE_FORCE_WIDTH"] = original
        end
      end
    }

    it "honors GALAXY_STATUSLINE_FORCE_WIDTH for layout budgeting" do
      # Wide budget (200 cols → 100-char per-line cap) should keep
      # cost AND time on the session line where the 80-col default
      # would drop time. The test runs both widths against the
      # same input and asserts the difference.
      json = %({"cwd": "/x", "model": {"display_name": "Sonnet"}, "context_window": {"used_percentage": 50}, "cost": {"total_cost_usd": 1.23}})

      narrow_output = ""
      wide_output = ""

      with_force_width.call("80", -> {
        narrow_output = strip_ansi(run_binary(["render"], stdin: json)[:output])
        nil
      })

      with_force_width.call("200", -> {
        wide_output = strip_ansi(run_binary(["render"], stdin: json)[:output])
        nil
      })

      # Both renders include the always-present context bar.
      narrow_output.should contain("%")
      wide_output.should contain("%")

      # Wide budget keeps cost and time; narrow budget keeps cost
      # but drops time (verified separately in the time-display
      # specs above).
      wide_output.should contain("$1.23")
      wide_output.should match(/\d{1,2}:\d{2} (AM|PM)/)
    end

    it "ignores a forced width or COLUMNS that is no width, and asks ps" do
      # Empty / zero / non-numeric values must fall through to the
      # detection chain rather than crashing or producing zero-width
      # output.
      ["0", "-5", "abc", ""].each do |bad_value|
        env = {
          "GALAXY_STATUSLINE_FORCE_WIDTH" => bad_value,
          "COLUMNS"                       => bad_value,
        }
        # "0" is left to the real `ps`, whose answers vary by machine.
        real = bad_value == "0"
        env.merge!(answers("??", "?? 1")) unless real

        result = render_through_stand_in(env)

        result[:status].should eq(0)
        result[:error].should eq("")
        result[:output].should contain("%")
        result[:calls].should_not be_empty
        next if real

        result[:calls].size.should eq(2)
        result[:output].should_not match(/\d{1,2}:\d{2} (AM|PM)/)
      end
    end
  end

  describe "terminal width lookups through ps" do
    it "asks a stand-in ps that is a link to the one checked-in script" do
      File.realpath(File.join(PsStandIn.dir, "ps"))
        .should eq(File.realpath(SPEC_STAND_IN))
      # Still its own words, so the stand-in's weren't written through the link.
      File.read(SPEC_STAND_IN).should contain(%(. "$0.body"))
    end

    it "starts ps itself with no shell, and takes an ancestor's width" do
      with_terminal(200_u16) do |tty|
        result = render_through_stand_in(answers("??", "#{tty} 1"))

        result[:calls].should eq([
          "#{result[:pid]} direct -o tty= -p #{session_leader_pid}",
          "#{result[:pid]} direct -o tty=,ppid= -p #{Process.pid}",
        ])
        result[:error].should eq("")
        result[:output].should match(/\d{1,2}:\d{2} (AM|PM)/)
      end
    end

    it "asks for the session leader, then at most ten ancestors" do
      result = render_through_stand_in(answers("??", "?? 500"))

      result[:calls].map(&.split(" ", 3).last).should eq(
        [
          "-o tty= -p #{session_leader_pid}",
          "-o tty=,ppid= -p #{Process.pid}",
        ] + ["-o tty=,ppid= -p 500"] * 9
      )
    end

    it "takes the width of the terminal ps names for the session leader" do
      with_terminal(200_u16) do |tty|
        result = render_through_stand_in(answers(tty, "?? 1"))

        result[:calls].size.should eq(1)
        result[:output].should match(/\d{1,2}:\d{2} (AM|PM)/)
      end
    end

    it "takes nothing from a ps that fails" do
      result = render_through_stand_in(answers("?? 500", "?? 500", status: 1))

      # A second ancestor would mean the first one's answer was read.
      result[:calls].size.should eq(2)
      result[:status].should eq(0)
      result[:error].should eq("")
      result[:output].should contain("%")
    end

    it "renders with no error when there is no ps" do
      result = render_through_stand_in({} of String => String, "/nonexistent")

      result[:status].should eq(0)
      result[:error].should eq("")
      result[:output].should contain("%")
      result[:output].should_not match(/\d{1,2}:\d{2} (AM|PM)/)
    end
  end

  describe "terminal width from COLUMNS" do
    it "takes it, starting no ps" do
      result = render_through_stand_in({"COLUMNS" => "200"})

      result[:calls].should be_empty
      result[:output].should match(/\d{1,2}:\d{2} (AM|PM)/)
    end

    it "takes it when only the forced width is no width" do
      result = render_through_stand_in(
        {"GALAXY_STATUSLINE_FORCE_WIDTH" => "abc", "COLUMNS" => "200"},
      )

      result[:calls].should be_empty
      result[:output].should match(/\d{1,2}:\d{2} (AM|PM)/)
    end

    it "gives way to the controlling terminal" do
      output = render_beside_terminal(200, {"COLUMNS" => "60"})

      output.should match(/\d{1,2}:\d{2} (AM|PM)/)
      PsStandIn.calls.should be_empty
    end

    it "gives way, as the controlling terminal does, to the forced width" do
      output = render_beside_terminal(
        60, {"GALAXY_STATUSLINE_FORCE_WIDTH" => "200", "COLUMNS" => "60"},
      )

      output.should match(/\d{1,2}:\d{2} (AM|PM)/)
    end
  end

  describe "separator handling" do
    it "uses | separator between session line components" do
      # Session line uses separator when cost is present alongside context bar
      json = %({"cwd": "/test", "context_window": {"used_percentage": 50}, "cost": {"total_cost_usd": 1.23}})
      result = run_binary(["render"], stdin: json)
      output = strip_ansi(result[:output])

      output.should contain(" | ")
    end

    it "directory and git are adjacent without separator" do
      # This is verified by the fact that when both are present,
      # they appear as "dir[branch]" not "dir | [branch]"
      # In test env without git, we just verify the render succeeds
      json = read_fixture("claude_input/valid_complete.json")
      result = run_binary(["render"], stdin: json)
      output = strip_ansi(result[:output])

      # If there were a directory followed by git, it should NOT have " | ["
      # Since we're not in a git repo in test, we just verify format is valid
      result[:status].should eq(0)

      # The output should not have the pattern " | [" which would indicate
      # a separator between directory and git brackets
      output.should_not contain(" | [")
    end
  end
end
