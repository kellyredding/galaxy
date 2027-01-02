require "./spec_helper"

private LONG_AGO = Time.utc(2001, 2, 3, 4, 5, 6)

private def other_hook(name : String) : JSON::Any
  JSON.parse({"type" => "command", "command" => "/opt/made-up/#{name}"}.to_json)
end

private def ledger_hook(subcommand : String, timeout : Int32 = 10, async : Bool = false) : JSON::Any
  hook = {} of String => String | Int32 | Bool
  hook["type"] = "command"
  hook["command"] = "~/.claude/galaxy/bin/galaxy-ledger #{subcommand}"
  hook["timeout"] = timeout
  hook["async"] = true if async
  JSON.parse(hook.to_json)
end

private def group_of(matcher : String, hooks : Array(JSON::Any)) : JSON::Any
  JSON.parse({"matcher" => matcher, "hooks" => hooks}.to_json)
end

private def other_group(name : String) : JSON::Any
  group_of(name, [other_hook(name)])
end

private def own_groups(event : String) : Array(JSON::Any)
  GalaxyLedger::HooksManager::LEDGER_HOOKS[event].map { |group| JSON.parse(group.to_json) }
end

# The same groups as Claude Code 2.1.139 and later get them.
private def dash_groups(event : String) : Array(JSON::Any)
  own_groups(event).map do |group|
    hook = group["hooks"][0].as_h
    args = ["-n", "0", "/bin/dash", "-c", "exec #{hook["command"]}"]
    JSON.parse(group.as_h.merge({"hooks" => [hook.merge({"command" => "/usr/bin/nice", "args" => args})]}).to_json)
  end
end

private def dash_hook(script : String) : JSON::Any
  hook_with("/usr/bin/nice", ["-n", "0", "/bin/dash", "-c", script])
end

private def hook_with(command : String, args : Array(String)) : JSON::Any
  JSON.parse({"type" => "command", "command" => command, "args" => args}.to_json)
end

# Hooks that start `nice` or dash, or name the ledger, and aren't the ledger's own.
private def others_like_it : Array(JSON::Any)
  ledger = "~/.claude/galaxy/bin/galaxy-ledger"
  bare = %({"type": "command", "command": "/usr/bin/nice")
  dash = %("-n", "0", "/bin/dash", "-c")
  [
    hook_with("/bin/dash", ["-c", "exec #{ledger} on-stop"]),
    hook_with("/bin/dash", ["-n", "0", "/bin/dash", "-c", "exec #{ledger} on-stop"]),
    hook_with("/usr/bin/nice", ["/bin/dash", "-c", "exec #{ledger} on-stop"]),
    hook_with("/usr/bin/nice", ["-n", "5", "/bin/dash", "-c", "exec #{ledger} on-stop"]),
    hook_with("/usr/bin/nice", ["-n", "0", "/bin/sh", "-c", "exec #{ledger} on-stop"]),
    hook_with("/usr/bin/nice", ["-n", "0", "/opt/made-up"]),
    dash_hook("exec ~/bin/made-up on-stop"),
    dash_hook("exec ~/bin/made-up galaxy-ledger on-stop"),
    dash_hook("exec ~/bin/galaxy-ledger on-stop"),
    dash_hook("#{ledger} on-stop"),
    dash_hook("exec #{ledger} on-stop | exec ~/bin/made-up"),
    dash_hook("exec #{ledger} sessions --json"),
    dash_hook("exec ~/bin/made-up\nexec #{ledger} on-stop"),
    JSON.parse(%(#{bare}})),
    JSON.parse(%(#{bare}, "args": "exec #{ledger} on-stop"})),
    JSON.parse(%(#{bare}, "args": []})),
    JSON.parse(%(#{bare}, "args": [#{dash}]})),
    JSON.parse(%(#{bare}, "args": [#{dash}, 1]})),
    JSON.parse(%(#{bare}, "args": ["-n", 0, "/bin/dash", "-c", "exec #{ledger} on-stop"]})),
    JSON.parse(%(#{bare}, "args": ["-n", "0", "/bin/dash", "-e", "exec #{ledger} on-stop"]})),
    JSON.parse(%(#{bare}, "args": [#{dash}, "exec #{ledger} on-stop", "more"]})),
    hook_with("/opt/made-up", ["-n", "0", "/bin/dash", "-c", "exec #{ledger} on-stop"]),
  ]
end

private def written_hooks : Hash(String, Array(JSON::Any))
  JSON.parse(File.read(GalaxyLedger::SETTINGS_FILE))["hooks"].as_h.transform_values(&.as_a)
end

# Every ledger hook right, with another tool's either side in two events.
private def right_hooks(dash : Bool = false) : Hash(String, Array(JSON::Any))
  events = GalaxyLedger::HooksManager::LEDGER_HOOKS.keys.to_h do |event|
    {event, dash ? dash_groups(event) : own_groups(event)}
  end
  ["PostToolUse", "SessionStart"].each do |event|
    events[event] = [other_group("before")] + events[event] + [other_group("after")]
  end
  events
end

private def keys_reversed(value : JSON::Any) : JSON::Any
  case raw = value.raw
  when Hash
    JSON::Any.new(raw.to_a.reverse!.to_h.transform_values { |v| keys_reversed(v) })
  when Array
    JSON::Any.new(raw.map { |v| keys_reversed(v) })
  else
    value
  end
end

# Right hooks as the ledger would not write them: tabs, keys backwards and no
# last newline.
private def hand_formatted_settings : String
  settings = JSON.parse({"model" => "made-up", "hooks" => right_hooks}.to_json)
  keys_reversed(settings).to_pretty_json(indent: "\t")
end

private def write_hooks(events : Hash(String, Array(JSON::Any)))
  File.write(GalaxyLedger::SETTINGS_FILE, {"hooks" => events}.to_json)
end

private def read_groups(event : String) : Array(JSON::Any)
  JSON.parse(File.read(GalaxyLedger::SETTINGS_FILE))["hooks"][event].as_a
end

describe GalaxyLedger::HooksManager do
  describe ".install" do
    it "creates hooks section in empty settings.json" do
      # Settings file should be in the test directory
      File.write(GalaxyLedger::SETTINGS_FILE, "{}")

      result = GalaxyLedger::HooksManager.install
      result.should be_true

      # Verify hooks were added
      settings = JSON.parse(File.read(GalaxyLedger::SETTINGS_FILE))
      hooks = settings["hooks"]?.should_not be_nil
      hooks = settings["hooks"].as_h

      hooks.has_key?("UserPromptSubmit").should be_true
      hooks.has_key?("PostToolUse").should be_true
      hooks.has_key?("Stop").should be_true
      hooks.has_key?("SessionStart").should be_true
      hooks.has_key?("SessionEnd").should be_true
      hooks.has_key?("PermissionRequest").should be_true
      # PreCompact hook is not used (direct DB writes)
      hooks.has_key?("PreCompact").should be_false
    end

    it "routes each SessionStart source to its own hook, fork included" do
      File.write(GalaxyLedger::SETTINGS_FILE, "{}")
      GalaxyLedger::HooksManager.install.should be_true

      settings = JSON.parse(File.read(GalaxyLedger::SETTINGS_FILE))
      routes = settings["hooks"]["SessionStart"].as_a.to_h do |group|
        {group["matcher"].as_s, group["hooks"].as_a.first["command"].as_s}
      end

      routes.keys.sort.should eq(%w[clear compact fork resume startup])
      routes["fork"].should end_with("galaxy-ledger on-fork")
    end

    it "preserves existing non-ledger hooks" do
      existing_settings = {
        "hooks" => {
          "Stop" => [
            {
              "hooks" => [
                {
                  "type"    => "command",
                  "command" => "my-custom-hook",
                  "timeout" => 10,
                },
              ],
            },
          ],
        },
      }
      File.write(GalaxyLedger::SETTINGS_FILE, existing_settings.to_json)

      result = GalaxyLedger::HooksManager.install
      result.should be_true

      settings = JSON.parse(File.read(GalaxyLedger::SETTINGS_FILE))
      stop_hooks = settings["hooks"]["Stop"].as_a

      # Should have both custom hook and ledger hook
      stop_hooks.size.should eq(2)

      commands = stop_hooks.map do |hook|
        hook["hooks"].as_a.first["command"].as_s
      end

      commands.should contain("my-custom-hook")
      commands.any?(&.includes?("galaxy-ledger")).should be_true
    end

    it "updates existing ledger hooks (no duplicates)" do
      # Install once
      File.write(GalaxyLedger::SETTINGS_FILE, "{}")
      GalaxyLedger::HooksManager.install

      # Install again
      result = GalaxyLedger::HooksManager.install
      result.should be_true

      settings = JSON.parse(File.read(GalaxyLedger::SETTINGS_FILE))
      stop_hooks = settings["hooks"]["Stop"].as_a

      # Should only have one ledger hook, not two
      ledger_hooks = stop_hooks.select do |hook|
        hook["hooks"].as_a.any? do |h|
          h["command"]?.try(&.as_s?).try(&.includes?("galaxy-ledger")) || false
        end
      end

      ledger_hooks.size.should eq(1)
    end

    it "preserves other settings" do
      existing_settings = {
        "model"       => "claude-sonnet",
        "permissions" => {"allow" => ["Read"]},
      }
      File.write(GalaxyLedger::SETTINGS_FILE, existing_settings.to_json)

      GalaxyLedger::HooksManager.install

      settings = JSON.parse(File.read(GalaxyLedger::SETTINGS_FILE))
      settings["model"].as_s.should eq("claude-sonnet")
      settings["permissions"]["allow"].as_a.first.as_s.should eq("Read")
    end

    it "creates settings file if it doesn't exist" do
      File.delete(GalaxyLedger::SETTINGS_FILE) if File.exists?(GalaxyLedger::SETTINGS_FILE)

      result = GalaxyLedger::HooksManager.install
      result.should be_true

      File.exists?(GalaxyLedger::SETTINGS_FILE).should be_true
    end

    it "leaves a file whose hooks are right byte for byte, and unwritten" do
      text = hand_formatted_settings
      File.write(GalaxyLedger::SETTINGS_FILE, text)
      File.touch(GalaxyLedger::SETTINGS_FILE, LONG_AGO)

      GalaxyLedger::HooksManager.install.should be_true

      File.read(GalaxyLedger::SETTINGS_FILE).should eq(text)
      File.info(GalaxyLedger::SETTINGS_FILE).modification_time.should eq(LONG_AGO)
    end

    it "updates outdated groups where they stand" do
      session = own_groups("SessionStart")
      write_hooks({
        "PostToolUse" => [
          other_group("before"),
          group_of("Edit|Write", [ledger_hook("on-post-tool-use", timeout: 99)]),
          other_group("after"),
        ],
        "SessionStart" => [
          other_group("before"),
          group_of("startup|resume", [ledger_hook("on-startup")]),
          group_of("resume", [ledger_hook("on-resume", timeout: 99)]),
          other_group("between"),
          group_of("clear", [ledger_hook("on-clear", timeout: 30, async: true)]),
          session[3],
          session[4],
          other_group("after"),
        ],
      })

      GalaxyLedger::HooksManager.install.should be_true

      read_groups("PostToolUse").should eq(
        [other_group("before")] + own_groups("PostToolUse") + [other_group("after")],
      )
      read_groups("SessionStart").should eq([
        other_group("before"),
        session[0],
        session[1],
        other_group("between"),
        session[2],
        session[3],
        session[4],
        other_group("after"),
      ])
    end

    it "writes for a change to the matcher, the timeout or async alone" do
      matcher = "Edit|Write|Read|Grep|Glob"
      [
        group_of("Edit", [ledger_hook("on-post-tool-use", async: true)]),
        group_of(matcher, [ledger_hook("on-post-tool-use", timeout: 99, async: true)]),
        group_of(matcher, [ledger_hook("on-post-tool-use")]),
      ].each do |outdated|
        events = right_hooks
        events["PostToolUse"] = [other_group("before"), outdated, other_group("after")]
        write_hooks(events)

        GalaxyLedger::HooksManager.install.should be_true

        read_groups("PostToolUse").should eq(right_hooks["PostToolUse"])
      end
    end

    it "adds a missing group at the end of its event, and a missing event" do
      session = own_groups("SessionStart")
      write_hooks({
        "PostToolUse"  => [other_group("before"), other_group("after")],
        "SessionStart" => [other_group("before"), session[1], other_group("after")],
      })

      GalaxyLedger::HooksManager.install.should be_true

      read_groups("PostToolUse").should eq(
        [other_group("before"), other_group("after")] + own_groups("PostToolUse"),
      )
      read_groups("SessionStart").should eq([
        other_group("before"),
        session[1],
        other_group("after"),
        session[0],
        session[2],
        session[3],
        session[4],
      ])
      read_groups("Stop").should eq(own_groups("Stop"))
    end

    it "takes out duplicates and retired subcommands, in the events it names only" do
      post = own_groups("PostToolUse")
      session = own_groups("SessionStart")
      retired = group_of("old", [ledger_hook("on-retired")])
      write_hooks({
        "PostToolUse" => [other_group("before"), retired] + post +
                         [other_group("between")] + post + [other_group("after")],
        "SessionStart" => [other_group("before")] + session +
                          [retired, session[2], other_group("after")],
        "PreCompact" => [retired],
      })

      GalaxyLedger::HooksManager.install.should be_true

      read_groups("PostToolUse").should eq(
        [other_group("before")] + post + [other_group("between"), other_group("after")],
      )
      read_groups("SessionStart").should eq(
        [other_group("before")] + session + [other_group("after")],
      )
      read_groups("PreCompact").should eq([retired])
    end

    it "takes only its own hook out of a group shared with another tool" do
      linter = other_hook("linter")
      notifier = other_hook("notifier")
      session = own_groups("SessionStart")
      write_hooks({
        "PostToolUse" => [
          other_group("before"),
          group_of("Bash", [linter, ledger_hook("on-post-tool-use"), notifier]),
          group_of("Read", [ledger_hook("on-retired"), linter]),
          group_of("Write", [notifier, ledger_hook("on-post-tool-use")]),
          other_group("after"),
        ],
        "SessionStart" => [
          other_group("before"),
          session[0],
          session[1],
          group_of("clear", [ledger_hook("on-clear"), notifier]),
          session[3],
          session[4],
          other_group("after"),
        ],
      })

      GalaxyLedger::HooksManager.install.should be_true

      read_groups("PostToolUse").should eq(
        [other_group("before"), group_of("Bash", [linter, notifier])] +
        own_groups("PostToolUse") +
        [group_of("Read", [linter]), group_of("Write", [notifier]), other_group("after")],
      )
      read_groups("SessionStart").should eq([
        other_group("before"),
        session[0],
        session[1],
        group_of("clear", [notifier]),
        session[2],
        session[3],
        session[4],
        other_group("after"),
      ])
    end

    it "changes nothing when run again straight after any first install" do
      untidy = {
        "hooks" => {
          "PostToolUse" => [
            other_group("before"),
            group_of("Bash", [other_hook("linter"), ledger_hook("on-post-tool-use")]),
            group_of("old", [ledger_hook("on-retired")]),
            other_group("after"),
          ],
          "SessionStart" => [
            other_group("before"),
            group_of("clear", [ledger_hook("on-clear", timeout: 99)]),
            group_of("clear", [ledger_hook("on-clear"), other_hook("notifier")]),
            other_group("after"),
          ],
        },
      }.to_json

      # nil stands for no settings file at all.
      [nil, "{}", hand_formatted_settings, untidy].each do |start|
        File.delete(GalaxyLedger::SETTINGS_FILE) if File.exists?(GalaxyLedger::SETTINGS_FILE)
        File.write(GalaxyLedger::SETTINGS_FILE, start) if start

        GalaxyLedger::HooksManager.install.should be_true
        first = File.read(GalaxyLedger::SETTINGS_FILE)
        File.touch(GalaxyLedger::SETTINGS_FILE, LONG_AGO)
        GalaxyLedger::HooksManager.install.should be_true

        File.read(GalaxyLedger::SETTINGS_FILE).should eq(first)
        File.info(GalaxyLedger::SETTINGS_FILE).modification_time.should eq(LONG_AGO)
      end
    end

    it "writes a first install into an empty file in the order the hooks are listed" do
      File.write(GalaxyLedger::SETTINGS_FILE, "{}")

      GalaxyLedger::HooksManager.install.should be_true

      File.read(GalaxyLedger::SETTINGS_FILE).should eq(
        {"hooks" => GalaxyLedger::HooksManager::LEDGER_HOOKS}.to_pretty_json + "\n",
      )
    end

    it "keeps every matcher, limit and async in both forms" do
      expected = [
        {"UserPromptSubmit", nil, "on-user-prompt-submit", 10, true},
        {"PostToolUse", "Edit|Write|Read|Grep|Glob", "on-post-tool-use", 10, true},
        {"Stop", nil, "on-stop", 30, nil},
        {"StopFailure", nil, "on-stop-failure", 10, true},
        {"MessageDisplay", nil, "on-message-display", 5, true},
        {"Notification", "idle_prompt", "on-idle", 10, true},
        {"SessionEnd", nil, "on-session-end", 10, nil},
        {"SubagentStart", nil, "on-subagent-start", 10, true},
        {"SubagentStop", nil, "on-subagent-stop", 10, true},
        {"PermissionRequest", nil, "on-permission-request", 10, nil},
        {"SessionStart", "startup", "on-startup", 10, nil},
        {"SessionStart", "resume", "on-resume", 30, nil},
        {"SessionStart", "clear", "on-clear", 30, nil},
        {"SessionStart", "compact", "on-compact", 30, nil},
        {"SessionStart", "fork", "on-fork", 30, nil},
      ]

      [false, true].each do |dash|
        File.write(GalaxyLedger::SETTINGS_FILE, "{}")
        GalaxyLedger::HooksManager.install(hook_args: dash).should be_true

        written = written_hooks.flat_map do |event, groups|
          groups.map do |group|
            group["hooks"].as_a.size.should eq(1)
            hook = group["hooks"][0]
            command = hook["command"].as_s
            if dash
              command.should eq("/usr/bin/nice")
              args = hook["args"].as_a.map(&.as_s)
              args[...-1].should eq(["-n", "0", "/bin/dash", "-c"])
              command = args.last.lchop("exec ")
              command.should_not eq(args.last)
            else
              hook["args"]?.should be_nil
            end
            {
              event, group["matcher"]?.try(&.as_s), command.lchop("~/.claude/galaxy/bin/galaxy-ledger "),
              hook["timeout"].as_i, hook["async"]?.try(&.as_bool),
            }
          end
        end
        written.should eq(expected)
      end
    end

    it "writes each kind of entry for dash exactly so" do
      File.write(GalaxyLedger::SETTINGS_FILE, "{}")
      GalaxyLedger::HooksManager.install(hook_args: true).should be_true
      hooks = written_hooks

      hooks["StopFailure"][0].to_json.should eq(
        %({"hooks":[{"type":"command","command":"/usr/bin/nice",) +
        %("args":["-n","0","/bin/dash","-c","exec ~/.claude/galaxy/bin/galaxy-ledger on-stop-failure"],) +
        %("async":true,"timeout":10}]}),
      )
      hooks["SessionStart"][0].to_json.should eq(
        %({"matcher":"startup","hooks":[{"type":"command","command":"/usr/bin/nice",) +
        %("args":["-n","0","/bin/dash","-c","exec ~/.claude/galaxy/bin/galaxy-ledger on-startup"],"timeout":10}]}),
      )
    end

    it "starts the ledger with its `args`, and without them runs nothing it is given" do
      home = GalaxyLedger::CLAUDE_CONFIG_DIR / "made up home"
      ledger = home / ".claude/galaxy/bin/galaxy-ledger"
      Dir.mkdir_p(ledger.parent)
      write_stand_in(ledger, "echo \"$*\"\ncat\nexit 7\n")
      ran = home / "ran"
      prompt = {"prompt" => "$(: > '#{ran}') `: > '#{ran}'`"}.to_json
      File.write(home / "prompt", prompt)
      File.write(GalaxyLedger::SETTINGS_FILE, "{}")
      GalaxyLedger::HooksManager.install(hook_args: true).should be_true
      hook = written_hooks["UserPromptSubmit"][0]["hooks"][0]

      said = IO::Memory.new
      started = File.open(home / "prompt") do |input|
        Process.run(hook["command"].as_s, hook["args"].as_a.map(&.as_s),
          env: {"HOME" => home.to_s}, input: input, output: said)
      end
      {said.to_s, started.exit_code}.should eq({"on-user-prompt-submit\n#{prompt}", 7})

      alone = File.open(home / "prompt") { |input| Process.run(hook["command"].as_s, input: input) }
      {alone.exit_code, File.exists?(ran)}.should eq({1, false})
    ensure
      FileUtils.rm_rf(home.to_s) if home
    end

    it "changes each form into the other where it stands, then writes no more" do
      [true, false].each do |dash|
        write_hooks(right_hooks(dash: !dash))

        GalaxyLedger::HooksManager.install(hook_args: dash).should be_true
        written_hooks.should eq(right_hooks(dash: dash))

        File.touch(GalaxyLedger::SETTINGS_FILE, LONG_AGO)
        GalaxyLedger::HooksManager.install(hook_args: dash).should be_true
        File.info(GalaxyLedger::SETTINGS_FILE).modification_time.should eq(LONG_AGO)
      end
    end

    it "keeps one of each hook that is there in both forms" do
      [true, false].each do |dash|
        events = right_hooks(dash: true)
        right_hooks.each { |event, groups| events[event] += groups }
        write_hooks(events)

        GalaxyLedger::HooksManager.install(hook_args: dash).should be_true

        expected = right_hooks(dash: dash)
        ["PostToolUse", "SessionStart"].each do |event|
          expected[event] += [other_group("before"), other_group("after")]
        end
        written_hooks.should eq(expected)
      end
    end

    it "never takes another tool's hook that starts nice or dash, or names the ledger, for its own" do
      others = others_like_it.map { |hook| group_of("", [hook]) }

      [true, false].each do |dash|
        write_hooks({"Stop" => others, "PreToolUse" => others})
        GalaxyLedger::HooksManager.status.hook_events.should be_empty

        GalaxyLedger::HooksManager.install(hook_args: dash).should be_true
        read_groups("Stop").should eq(others + right_hooks(dash: dash)["Stop"])
        read_groups("PreToolUse").should eq(others)

        GalaxyLedger::HooksManager.uninstall.should be_true
        written_hooks.should eq({"Stop" => others, "PreToolUse" => others})
      end
    end

    it "changes only how the rest of the file is spelled" do
      hook = other_hook("linter").to_json
      File.write(GalaxyLedger::SETTINGS_FILE, <<-'JSON'.sub("HOOK", hook))
        {"z": [], "a": {}, "text": "caf\u00e9 \/ \"q\" \\ \t <&> é 😀", "none": null,
         "numbers": [1, -2, 0.5, 1.50, 1e3, 9223372036854775807],
         "hooks": {"PreToolUse": [], "Made-up": [{"matcher": "", "hooks": [HOOK], "extra": [1]}]},
         "last": {"y": false, "b": [[], {}]}}


        JSON

      GalaxyLedger::HooksManager.install(hook_args: true).should be_true

      text = File.read(GalaxyLedger::SETTINGS_FILE)
      settings = JSON.parse(text).as_h
      settings.keys.should eq(["z", "a", "text", "none", "numbers", "hooks", "last"])
      hooks = settings["hooks"].as_h
      hooks.keys.first(2).should eq(["PreToolUse", "Made-up"])
      hooks["PreToolUse"].as_a.should be_empty
      hooks["Made-up"].to_json.should eq(%([{"matcher":"","hooks":[#{hook}],"extra":[1]}]))
      settings.delete("hooks")
      settings.to_json.should eq(
        %({"z":[],"a":{},"text":"café / \\"q\\" \\\\ \\t <&> é 😀","none":null,) +
        %("numbers":[1,-2,0.5,1.5,1000.0,9223372036854775807],"last":{"y":false,"b":[[],{}]}}),
      )
      text.should start_with("{\n  \"z\": [],\n  \"a\": {},\n")
      text.should end_with("}\n}\n")
    end

    it "writes through a symlink, and keeps the file's permissions" do
      real = GalaxyLedger::CLAUDE_CONFIG_DIR / "shared-settings.json"
      File.write(real, "{}")
      File.chmod(real, 0o600)
      File.delete(GalaxyLedger::SETTINGS_FILE) if File.exists?(GalaxyLedger::SETTINGS_FILE)
      File.symlink(real, GalaxyLedger::SETTINGS_FILE)

      GalaxyLedger::HooksManager.install(hook_args: true).should be_true

      File.symlink?(GalaxyLedger::SETTINGS_FILE).should be_true
      File.info(real).permissions.value.should eq(0o600)
      JSON.parse(File.read(real))["hooks"]["Stop"].as_a.should eq(dash_groups("Stop"))
    ensure
      File.delete?(GalaxyLedger::SETTINGS_FILE)
      File.delete?(GalaxyLedger::CLAUDE_CONFIG_DIR / "shared-settings.json")
    end

    it "leaves a file it can't read as it was" do
      ["", "{\n// a comment\n}", %({"a": 9223372036854775808}), "[1]"].each do |text|
        File.write(GalaxyLedger::SETTINGS_FILE, text)

        GalaxyLedger::HooksManager.install(hook_args: true).should be_false

        File.read(GalaxyLedger::SETTINGS_FILE).should eq(text)
      end
    end
  end

  describe ".uninstall" do
    it "takes out both forms, and nothing of another tool's" do
      events = right_hooks(dash: true)
      right_hooks.each { |event, groups| events[event] += groups }
      events["PreCompact"] = [group_of("", [dash_hook("exec ~/.claude/galaxy/bin/galaxy-ledger on-retired")])]
      write_hooks(events)

      GalaxyLedger::HooksManager.uninstall.should be_true

      others = [other_group("before"), other_group("after")]
      written_hooks.should eq({"PostToolUse" => others + others, "SessionStart" => others + others})
    end

    it "removes ledger hooks" do
      File.write(GalaxyLedger::SETTINGS_FILE, "{}")
      GalaxyLedger::HooksManager.install

      # Verify hooks exist
      status = GalaxyLedger::HooksManager.status
      status.installed.should be_true

      # Uninstall
      result = GalaxyLedger::HooksManager.uninstall
      result.should be_true

      # Verify hooks are gone
      status = GalaxyLedger::HooksManager.status
      status.installed.should be_false
      status.hook_events.should be_empty
    end

    it "preserves non-ledger hooks" do
      existing_settings = {
        "hooks" => {
          "Stop" => [
            {
              "hooks" => [
                {"type" => "command", "command" => "my-custom-hook"},
              ],
            },
          ],
        },
      }
      File.write(GalaxyLedger::SETTINGS_FILE, existing_settings.to_json)

      # Install ledger hooks
      GalaxyLedger::HooksManager.install

      # Uninstall
      GalaxyLedger::HooksManager.uninstall

      settings = JSON.parse(File.read(GalaxyLedger::SETTINGS_FILE))
      stop_hooks = settings["hooks"]["Stop"].as_a

      # Custom hook should remain
      stop_hooks.size.should eq(1)
      stop_hooks.first["hooks"].as_a.first["command"].as_s.should eq("my-custom-hook")
    end

    it "takes only ledger hooks out, from any event, keeping another tool's in place" do
      linter = other_hook("linter")
      notifier = other_hook("notifier")
      write_hooks({
        "PostToolUse" => [
          other_group("before"),
          group_of("Bash", [linter, ledger_hook("on-post-tool-use"), notifier]),
          group_of("Edit", [ledger_hook("on-post-tool-use")]),
          other_group("after"),
        ],
        "PreCompact" => [group_of("old", [ledger_hook("on-retired")])],
        "PreToolUse" => [group_of("Write", [ledger_hook("on-retired"), linter])],
      })

      GalaxyLedger::HooksManager.uninstall.should be_true

      hooks = JSON.parse(File.read(GalaxyLedger::SETTINGS_FILE))["hooks"].as_h
      hooks.keys.should eq(["PostToolUse", "PreToolUse"])
      read_groups("PostToolUse").should eq([
        other_group("before"),
        group_of("Bash", [linter, notifier]),
        other_group("after"),
      ])
      read_groups("PreToolUse").should eq([group_of("Write", [linter])])
    end

    it "removes empty hooks section" do
      File.write(GalaxyLedger::SETTINGS_FILE, "{}")
      GalaxyLedger::HooksManager.install
      GalaxyLedger::HooksManager.uninstall

      settings = JSON.parse(File.read(GalaxyLedger::SETTINGS_FILE))
      settings["hooks"]?.should be_nil
    end

    it "handles missing settings file" do
      File.delete(GalaxyLedger::SETTINGS_FILE) if File.exists?(GalaxyLedger::SETTINGS_FILE)

      result = GalaxyLedger::HooksManager.uninstall
      result.should be_true
    end

    it "handles empty settings file" do
      File.write(GalaxyLedger::SETTINGS_FILE, "{}")

      result = GalaxyLedger::HooksManager.uninstall
      result.should be_true
    end
  end

  describe ".status" do
    it "reports not installed when settings is empty" do
      File.write(GalaxyLedger::SETTINGS_FILE, "{}")

      status = GalaxyLedger::HooksManager.status
      status.installed.should be_false
      status.hook_events.should be_empty
    end

    it "reports fully installed after install" do
      File.write(GalaxyLedger::SETTINGS_FILE, "{}")
      GalaxyLedger::HooksManager.install

      status = GalaxyLedger::HooksManager.status
      status.installed.should be_true
      status.hook_events.size.should eq(GalaxyLedger::HooksManager::LEDGER_HOOKS.keys.size)
    end

    it "counts either form, and a mix of them" do
      mixed = right_hooks(dash: true)
      ["Stop", "SessionStart"].each { |event| mixed[event] = own_groups(event) }

      [right_hooks(dash: true), mixed].each do |events|
        write_hooks(events)
        GalaxyLedger::HooksManager.status.installed.should be_true
      end
    end

    # Asserted by name rather than left to the count above: a hook
    # registered under the wrong event, or with a matcher the event
    # does not support, installs cleanly and simply never fires.
    it "registers MessageDisplay with no matcher" do
      entries = GalaxyLedger::HooksManager::LEDGER_HOOKS["MessageDisplay"]
      entries.size.should eq(1)

      entry = entries.first
      # MessageDisplay supports no matcher — supplying one would stop
      # it matching anything at all.
      entry.has_key?("matcher").should be_false

      hooks = entry["hooks"].as(Array)
      command = hooks.first.as(Hash)["command"].to_s
      command.should contain("on-message-display")
    end

    it "reports partial installation" do
      # Install just one hook manually
      partial_settings = {
        "hooks" => {
          "Stop" => [
            {
              "hooks" => [
                {"type" => "command", "command" => "~/.claude/galaxy/bin/galaxy-ledger on-stop"},
              ],
            },
          ],
        },
      }
      File.write(GalaxyLedger::SETTINGS_FILE, partial_settings.to_json)

      status = GalaxyLedger::HooksManager.status
      status.installed.should be_false
      status.hook_events.should eq(["Stop"])
    end

    it "counts a ledger hook that shares a group, is retired or names no subcommand" do
      bare = JSON.parse(%({"type": "command", "command": "galaxy-ledger"}))
      write_hooks({
        "PostToolUse" => [group_of("Bash", [other_hook("linter"), ledger_hook("on-post-tool-use")])],
        "Stop"        => [group_of("", [ledger_hook("on-retired")])],
        "StopFailure" => [other_group("before")],
        "SessionEnd"  => [group_of("", [bare])],
      })

      status = GalaxyLedger::HooksManager.status
      status.hook_events.should eq(["PostToolUse", "Stop", "SessionEnd"])
    end

    it "returns correct settings path" do
      File.write(GalaxyLedger::SETTINGS_FILE, "{}")

      status = GalaxyLedger::HooksManager.status
      status.settings_path.should eq(GalaxyLedger::SETTINGS_FILE)
    end
  end
end

describe "CLI install commands" do
  # Clean up skills before each CLI install test
  before_each do
    skills_dir = GalaxyLedger::SKILLS_DIR
    claude_skills_dir = GalaxyLedger::CLAUDE_SKILLS_DIR
    FileUtils.rm_rf(skills_dir.to_s) if Dir.exists?(skills_dir)
    FileUtils.rm_rf(claude_skills_dir.to_s) if Dir.exists?(claude_skills_dir)
  end

  describe "install" do
    it "installs hooks and skills" do
      File.write(GalaxyLedger::SETTINGS_FILE, "{}")

      result = run_binary(["install"])
      result[:status].should eq(0)
      result[:output].should contain("Hooks installed successfully")
      result[:output].should contain("Skills installed successfully")
      result[:output].should contain("handoff")
    end

    it "writes the form the Claude Code it finds can take" do
      claude = SPEC_GALAXY_DIR / "bin" / "stand-in-claude"
      write_hooks(right_hooks)

      {"2.1.139" => true, "2.1.138" => false}.each do |version, dash|
        write_stand_in(claude, "echo '#{version} (Claude Code)'\n")

        result = run_here(["install"], extra_env: {"GALAXY_CLAUDE_BIN" => claude.to_s})

        result[:status].should eq(0)
        written_hooks.should eq(right_hooks(dash: dash))
      end
    ensure
      File.delete?(SPEC_GALAXY_DIR / "bin" / "stand-in-claude")
      File.delete?(SPEC_GALAXY_DIR / "bin" / "stand-in-claude.body")
    end

    it "leaves settings that already hold its hooks byte for byte" do
      File.write(GalaxyLedger::SETTINGS_FILE, "{}")
      writing = run_here(["install"])

      text = hand_formatted_settings
      File.write(GalaxyLedger::SETTINGS_FILE, text)
      result = run_here(["install"])

      result[:status].should eq(0)
      result[:output].should eq(writing[:output])
      File.read(GalaxyLedger::SETTINGS_FILE).should eq(text)
    end
  end

  describe "uninstall" do
    it "removes hooks and skills" do
      File.write(GalaxyLedger::SETTINGS_FILE, "{}")
      GalaxyLedger::InstallManager.install

      result = run_binary(["uninstall"])
      result[:status].should eq(0)
      result[:output].should contain("Hooks removed")
      result[:output].should contain("Skills removed")
    end
  end

  describe "install status" do
    it "shows not installed status" do
      File.write(GalaxyLedger::SETTINGS_FILE, "{}")

      result = run_here(["install", "status"])
      result[:status].should eq(0)
      result[:output].should contain("Not installed")
      result[:output].should contain("Not fully installed")
    end

    it "shows fully installed after install" do
      File.write(GalaxyLedger::SETTINGS_FILE, "{}")
      GalaxyLedger::InstallManager.install

      result = run_here(["install", "status"])
      result[:status].should eq(0)
      result[:output].should contain("All installed")
      result[:output].should contain("Fully installed")
    end
  end

  describe "install help" do
    it "shows help with --help flag" do
      result = run_here(["install", "--help"])
      result[:status].should eq(0)
      result[:output].should contain("Install Galaxy Ledger")
      result[:output].should contain("install status")
    end
  end

  describe "uninstall help" do
    it "shows help with --help flag" do
      result = run_here(["uninstall", "--help"])
      result[:status].should eq(0)
      result[:output].should contain("Remove Galaxy Ledger")
    end
  end

  describe "hooks subcommand removed" do
    it "rejects the old hooks subcommand" do
      result = run_binary(["hooks"])
      result[:status].should_not eq(0)
      result[:error].should contain("Unknown command")
    end
  end
end
