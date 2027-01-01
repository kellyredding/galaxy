require "json"

module GalaxyLedger
  # Manages installation and removal of ledger hooks in Claude Code settings.json
  module HooksManager
    # Each hook in the form every Claude Code takes; `started_by_dash` gives the other.
    LEDGER_HOOKS = {
      "UserPromptSubmit" => [
        {
          "hooks" => [
            {
              "type"    => "command",
              "command" => "~/.claude/galaxy/bin/galaxy-ledger on-user-prompt-submit",
              "async"   => true,
              "timeout" => 10,
            },
          ],
        },
      ],
      "PostToolUse" => [
        {
          "matcher" => "Edit|Write|Read|Grep|Glob",
          "hooks"   => [
            {
              "type"    => "command",
              "command" => "~/.claude/galaxy/bin/galaxy-ledger on-post-tool-use",
              "async"   => true,
              "timeout" => 10,
            },
          ],
        },
      ],
      "Stop" => [
        {
          "hooks" => [
            {
              "type"    => "command",
              "command" => "~/.claude/galaxy/bin/galaxy-ledger on-stop",
              "timeout" => 30,
            },
          ],
        },
      ],
      "StopFailure" => [
        {
          "hooks" => [
            {
              "type"    => "command",
              "command" => "~/.claude/galaxy/bin/galaxy-ledger on-stop-failure",
              "async"   => true,
              "timeout" => 10,
            },
          ],
        },
      ],
      # No matcher, because the event supports none — it fires several
      # times per assistant message and the handler's own fast path
      # (a file check, then exit) is what keeps that affordable.
      #
      # Async because nothing downstream waits on it, and the timeout
      # is short: a slow one is better abandoned than left queued
      # behind the next delta.
      "MessageDisplay" => [
        {
          "hooks" => [
            {
              "type"    => "command",
              "command" => "~/.claude/galaxy/bin/galaxy-ledger on-message-display",
              "async"   => true,
              "timeout" => 5,
            },
          ],
        },
      ],
      # Matched to `idle_prompt` alone, and the matcher is load-bearing:
      # unmatched, Notification also fires for permission prompts, which is
      # the opposite of the idleness this reports.
      "Notification" => [
        {
          "matcher" => "idle_prompt",
          "hooks"   => [
            {
              "type"    => "command",
              "command" => "~/.claude/galaxy/bin/galaxy-ledger on-idle",
              "async"   => true,
              "timeout" => 10,
            },
          ],
        },
      ],
      "SessionEnd" => [
        {
          "hooks" => [
            {
              "type"    => "command",
              "command" => "~/.claude/galaxy/bin/galaxy-ledger on-session-end",
              "timeout" => 10,
            },
          ],
        },
      ],
      "SubagentStart" => [
        {
          "hooks" => [
            {
              "type"    => "command",
              "command" => "~/.claude/galaxy/bin/galaxy-ledger on-subagent-start",
              "async"   => true,
              "timeout" => 10,
            },
          ],
        },
      ],
      "SubagentStop" => [
        {
          "hooks" => [
            {
              "type"    => "command",
              "command" => "~/.claude/galaxy/bin/galaxy-ledger on-subagent-stop",
              "async"   => true,
              "timeout" => 10,
            },
          ],
        },
      ],
      "PermissionRequest" => [
        {
          "hooks" => [
            {
              "type"    => "command",
              "command" => "~/.claude/galaxy/bin/galaxy-ledger on-permission-request",
              "timeout" => 10,
            },
          ],
        },
      ],
      "SessionStart" => [
        {
          "matcher" => "startup",
          "hooks"   => [
            {
              "type"    => "command",
              "command" => "~/.claude/galaxy/bin/galaxy-ledger on-startup",
              "timeout" => 10,
            },
          ],
        },
        {
          "matcher" => "resume",
          "hooks"   => [
            {
              "type"    => "command",
              "command" => "~/.claude/galaxy/bin/galaxy-ledger on-resume",
              "timeout" => 30,
            },
          ],
        },
        {
          "matcher" => "clear",
          "hooks"   => [
            {
              "type"    => "command",
              "command" => "~/.claude/galaxy/bin/galaxy-ledger on-clear",
              "timeout" => 30,
            },
          ],
        },
        {
          "matcher" => "compact",
          "hooks"   => [
            {
              "type"    => "command",
              "command" => "~/.claude/galaxy/bin/galaxy-ledger on-compact",
              "timeout" => 30,
            },
          ],
        },
        {
          "matcher" => "fork",
          "hooks"   => [
            {
              "type"    => "command",
              "command" => "~/.claude/galaxy/bin/galaxy-ledger on-fork",
              "timeout" => 30,
            },
          ],
        },
      ],
    }

    # Marker to identify ledger-managed hooks
    LEDGER_MARKER = "galaxy-ledger"

    # Started by Claude Code in place of `/bin/sh`, which is slow to start on some Macs.
    DASH = "/bin/dash"

    # Here for a Claude Code that ignores `args`: `nice` alone runs nothing, where
    # dash alone would run a `$(…)` in the prompt or reply it is given.
    NICE      = "/usr/bin/nice"
    NICE_ARGS = ["-n", "0", DASH, "-c"]

    struct HookStatus
      getter installed : Bool
      getter hook_events : Array(String)
      getter settings_path : Path

      def initialize(@installed : Bool, @hook_events : Array(String), @settings_path : Path)
      end
    end

    # Install ledger hooks into settings.json.
    #
    # `hook_args` only for a Claude Code that takes them: in one that ignores them,
    # every hook fails.
    def self.install(hook_args : Bool = ClaudeVersion.takes_hook_args?) : Bool
      settings = load_settings
      current = settings["hooks"]?.try(&.as_h?) || {} of String => JSON::Any
      hooks = current.dup

      LEDGER_HOOKS.each do |event_name, event_hooks|
        existing = current[event_name]?.try(&.as_a?) || [] of JSON::Any
        own_groups = event_hooks.map { |group| JSON.parse(group.to_json) }
        own_groups.each { |group| started_by_dash(group["hooks"][0]) } if hook_args

        hooks[event_name] = JSON::Any.new(replace_ledger_hooks(existing, own_groups))
      end

      # Any write reformats the whole file, which people keep under version control.
      return true if hooks == current

      settings_hash = settings.as_h
      settings_hash["hooks"] = JSON.parse(hooks.to_json)

      save_settings(JSON.parse(settings_hash.to_json))
      true
    rescue ex
      STDERR.puts "Error installing hooks: #{ex.message}"
      false
    end

    # Uninstall ledger hooks from settings.json
    def self.uninstall : Bool
      settings = load_settings
      hooks = settings["hooks"]?.try(&.as_h?) || {} of String => JSON::Any

      return true if hooks.empty?

      modified_hooks = {} of String => JSON::Any

      hooks.each do |event_name, event_hooks_json|
        event_hooks = event_hooks_json.as_a? || [] of JSON::Any

        # Remove ledger hooks
        filtered = replace_ledger_hooks(event_hooks, [] of JSON::Any)

        # Only include if there are remaining hooks
        unless filtered.empty?
          modified_hooks[event_name] = JSON.parse(filtered.to_json)
        end
      end

      settings_hash = settings.as_h
      if modified_hooks.empty?
        settings_hash.delete("hooks")
      else
        settings_hash["hooks"] = JSON.parse(modified_hooks.to_json)
      end

      save_settings(JSON.parse(settings_hash.to_json))
      true
    rescue ex
      STDERR.puts "Error uninstalling hooks: #{ex.message}"
      false
    end

    # Check which hooks are installed
    def self.status : HookStatus
      settings = load_settings
      hooks = settings["hooks"]?.try(&.as_h?) || {} of String => JSON::Any

      installed_events = [] of String

      LEDGER_HOOKS.keys.each do |event_name|
        event_hooks = hooks[event_name]?.try(&.as_a?) || [] of JSON::Any
        if event_hooks.any? { |hook| is_ledger_hook?(hook) }
          installed_events << event_name
        end
      end

      HookStatus.new(
        installed: installed_events.size == LEDGER_HOOKS.keys.size,
        hook_events: installed_events,
        settings_path: SETTINGS_FILE
      )
    end

    # An event's groups with its ledger hooks swapped for `own_groups`, each where
    # its old one stood and the rest at the end. Another tool's hook always stays.
    private def self.replace_ledger_hooks(existing : Array(JSON::Any), own_groups : Array(JSON::Any)) : Array(JSON::Any)
      unplaced = own_groups.to_h do |group|
        {ledger_subcommand(group["hooks"][0]).to_s, group}
      end
      groups = [] of JSON::Any

      existing.each do |group|
        hooks = group["hooks"]?.try(&.as_a?) || [] of JSON::Any
        subcommands = hooks.compact_map { |hook| ledger_subcommand(hook) }

        if subcommands.empty?
          groups << group
          next
        end

        others = hooks.reject { |hook| ledger_subcommand(hook) }
        unless others.empty?
          shared = group.as_h.dup
          shared["hooks"] = JSON::Any.new(others)
          groups << JSON::Any.new(shared)
        end

        # A duplicate or a retired subcommand finds nothing here, and so goes.
        subcommands.each do |subcommand|
          unplaced.delete(subcommand).try { |own| groups << own }
        end
      end

      groups.concat(unplaced.values)
    end

    # Check if a hook is a ledger hook (by checking command path)
    private def self.is_ledger_hook?(hook : JSON::Any) : Bool
      hooks_array = hook["hooks"]?.try(&.as_a?)
      return false unless hooks_array

      hooks_array.any? { |h| ledger_subcommand(h) }
    end

    # Dash is there for the `~`: a full path breaks settings shared with a machine
    # whose user has another name. `exec`, because the ledger finds its session by
    # its parent process, which has to be Claude Code.
    private def self.started_by_dash(hook : JSON::Any)
      entry = hook.as_h
      rest = entry.reject("type", "command")
      args = [*NICE_ARGS, "exec #{entry["command"]}"].map { |arg| JSON::Any.new(arg) }

      rest.each_key { |key| entry.delete(key) }
      entry["command"] = JSON::Any.new(NICE)
      entry["args"] = JSON::Any.new(args)
      entry.merge!(rest)
    end

    # The subcommand a single hook runs the ledger with; nil for another tool's.
    private def self.ledger_subcommand(hook : JSON::Any) : String?
      command = hook["command"]?.try(&.as_s?)
      return dash_subcommand(hook) if command == NICE
      return unless command && command.includes?(LEDGER_MARKER)

      command[/#{LEDGER_MARKER}\S*\s+([\w-]+)/, 1]? || ""
    end

    # Only for exactly what an install writes: anyone's hook can start `nice`, and
    # one that names the ledger further on is still theirs.
    private def self.dash_subcommand(hook : JSON::Any) : String?
      args = hook["args"]?.try(&.as_a?)
      return unless args && args.size == NICE_ARGS.size + 1 && args[...-1] == NICE_ARGS

      args.last.as_s?.try(&.[/\Aexec ~\/\.claude\/galaxy\/bin\/galaxy-ledger (on-[\w-]+)\z/, 1]?)
    end

    private def self.load_settings : JSON::Any
      if File.exists?(SETTINGS_FILE)
        JSON.parse(File.read(SETTINGS_FILE))
      else
        JSON.parse("{}")
      end
    end

    private def self.save_settings(settings : JSON::Any)
      # Ensure parent directory exists
      Dir.mkdir_p(SETTINGS_FILE.parent)

      # Write with pretty formatting
      File.write(SETTINGS_FILE, settings.to_pretty_json + "\n")
    end
  end
end
