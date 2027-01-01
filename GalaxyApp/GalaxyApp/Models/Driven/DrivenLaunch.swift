import Foundation

/// The launch arguments every driven session gets on top of its vibe flag, on
/// every launch — a resume does not inherit a process's flags, so these are
/// re-applied each time rather than set once.
///
/// Together they keep an unattended session from ever stopping for input: the
/// question and plan tools are removed outright, the hook answers permission
/// requests a mode change could produce, and Claude Code refuses a call that
/// would still wait on a prompt. They also mark the session as driven and hide
/// four Galaxy skills from it.
enum DrivenLaunch {
    static let disallowedTools = ["AskUserQuestion", "EnterPlanMode", "ExitPlanMode"]

    /// With `args`, Claude Code starts the program itself, so the path is whole:
    /// there is no shell to work out a `~`, or to split a home with a space in it.
    static func permissionHook(home: String = NSHomeDirectory()) -> [String: Any] {
        [
            "type": "command",
            "command": "\(home)/.claude/galaxy/bin/galaxy-ledger",
            "args": ["allow-permission"],
            "timeout": 5,
        ]
    }

    /// What every hook and tool of a driven session reads to know it is one.
    static let drivenEnvironment = ["GALAXY_DRIVEN": "1"]

    /// These skills are user-scope, so a per-session override is the only way
    /// to hide them without touching other sessions.
    static let hiddenSkills = [
        "galaxy:artifact", "galaxy:diff", "galaxy:files", "galaxy:timeline-marker",
    ]

    /// Galaxy's own settings with nothing from a caller.
    static var settingsJSON: String { mergedSettingsJSON(callerSettings: nil) }

    /// Inline, so the hook reaches only the session launched with it. The
    /// owner's settings, when given, are merged in so Claude Code gets one
    /// `--settings`; the merge keeps Galaxy's keys and joins lists.
    static func mergedSettingsJSON(callerSettings: String?) -> String {
        let merged = merge(caller: callerSettings.flatMap(parseObject), galaxy: galaxySettings)
        let data = try? JSONSerialization.data(
            withJSONObject: merged, options: [.sortedKeys, .withoutEscapingSlashes]
        )
        return data.flatMap { String(data: $0, encoding: .utf8) } ?? "{}"
    }

    /// The raw text of a `--settings` value, or why it is refused: it must
    /// parse as a JSON object, and is kept exactly as written.
    static func callerSettings(from raw: Any?) -> Result<String?, DrivenFailure> {
        guard let raw, !(raw is NSNull) else { return .success(nil) }
        guard let text = raw as? String, parseObject(text) != nil else {
            return .failure(.init(message: "settings must be a JSON object"))
        }
        return .success(text)
    }

    static func parseObject(_ text: String) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any]
    }

    /// Objects merge key by key and lists are joined, the caller's entries
    /// first; for anything else Galaxy's value stands, so a caller can add to
    /// a driven session's settings but never undo them.
    static func merge(caller: [String: Any]?, galaxy: [String: Any]) -> [String: Any] {
        guard let caller else { return galaxy }
        var result = caller
        for (key, value) in galaxy {
            result[key] = merged(caller[key], value)
        }
        return result
    }

    private static func merged(_ caller: Any?, _ galaxy: Any) -> Any {
        if let callerObject = caller as? [String: Any], let galaxyObject = galaxy as? [String: Any] {
            return merge(caller: callerObject, galaxy: galaxyObject)
        }
        if let callerList = caller as? [Any], let galaxyList = galaxy as? [Any] {
            let added = galaxyList.filter { entry in
                !callerList.contains { ($0 as AnyObject).isEqual(entry) }
            }
            return callerList + added
        }
        return galaxy
    }

    private static var galaxySettings: [String: Any] {
        [
            "env": drivenEnvironment,
            "permissions": ["denyInsteadOfPrompting": true],
            "skillOverrides": Dictionary(uniqueKeysWithValues: hiddenSkills.map { ($0, "off") }),
            "hooks": [
                "PermissionRequest": [
                    ["hooks": [permissionHook()]]
                ]
            ]
        ]
    }

    /// `claude` takes one `--disallowed-tools` followed by its values;
    /// claude-persona takes the flag once per value. `callerSettings` is the
    /// session owner's `--settings`, stored with the session.
    static func arguments(persona: Bool, callerSettings: String? = nil) -> [String] {
        let tools: [String] = persona
            ? disallowedTools.flatMap { ["--disallowed-tools", $0] }
            : ["--disallowed-tools"] + disallowedTools
        return tools + ["--settings", mergedSettingsJSON(callerSettings: callerSettings)]
    }
}
