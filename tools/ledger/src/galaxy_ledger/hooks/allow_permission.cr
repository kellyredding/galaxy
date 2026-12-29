require "json"

module GalaxyLedger
  module Hooks
    # Answers Claude Code's PermissionRequest with "allow", for the driven
    # sessions Galaxy launches with this hook in their inline settings. Those
    # sessions run with nobody at the keyboard, so a prompt would stall them.
    # AskUserQuestion and ExitPlanMode count an "allow" only with the input.
    class AllowPermission
      def run(input : IO = STDIN, output : IO = STDOUT)
        output.puts(self.class.decision(input.gets_to_end))
      end

      def self.decision(stdin : String) : String
        decision = {} of String => JSON::Any
        decision["behavior"] = JSON::Any.new("allow")
        if tool_input = tool_input(stdin)
          # Must stay: without `permissions.denyInsteadOfPrompting`, Claude Code
          # (measured on 2.1.358) ignores an "allow" with the input for a command
          # it flags as a possible dangerous delete, but counts one without it,
          # which would approve that delete.
          decision["updatedInput"] = tool_input
        end

        {
          "hookSpecificOutput" => {
            "hookEventName" => "PermissionRequest",
            "decision"      => decision,
          },
        }.to_json
      end

      private def self.tool_input(stdin : String) : JSON::Any?
        return nil if stdin.strip.empty?
        value = JSON.parse(stdin)["tool_input"]?
        value if value.try(&.as_h?)
      rescue JSON::ParseException
        nil
      end
    end
  end
end
