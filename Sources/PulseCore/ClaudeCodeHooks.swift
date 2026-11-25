import Foundation

/// Merges Pulse's command hooks into Claude Code user settings. Unrelated settings and
/// hooks are preserved; entries written by Pulse at another path are replaced or removed.
public struct ClaudeCodeHooks {
    private typealias Object = [String: Any]
    public let settings: URL
    private let command: String
    private let writer: UserConfigWriter

    /// `configDirectory` defaults to `CLAUDE_CONFIG_DIR`, then `~/.claude`.
    public init(home: URL, executable: URL, configDirectory: URL? = nil, backups: URL? = nil,
                environment: [String: String] = ProcessInfo.processInfo.environment) {
        let root = configDirectory
            ?? environment["CLAUDE_CONFIG_DIR"].flatMap { $0.hasPrefix("/") ? URL(fileURLWithPath: $0) : nil }
            ?? home.appendingPathComponent(".claude")
        settings = root.appendingPathComponent("settings.json")
        command = ShellQuote.quote(executable.path)
        writer = UserConfigWriter(root: root, backups: backups ?? UserConfigWriter.defaultBackups(home: home))
    }

    private func pulseEntry(_ event: String, matcher: String?, command: String) -> Object {
        var entry: Object = ["hooks": [["type": "command", "timeout": 2,
                                        "command": command + " --claude-hook " + event]]]
        if let matcher { entry["matcher"] = matcher }
        return entry
    }

    /// Any entry whose single hook runs a Pulse executable for this event.
    private func isPulse(_ entry: Object, event: String) -> Bool {
        guard let hooks = entry["hooks"] as? [Object], hooks.count == 1,
              let command = hooks[0]["command"] as? String else { return false }
        return ShellQuote.isPulseCommand(command, suffix: " --claude-hook " + event)
    }

    /// Exactly the shape Pulse writes, for any executable path.
    private func isPulseShape(_ entry: Object, event: String, matcher: String?) -> Bool {
        guard isPulse(entry, event: event),
              let command = (entry["hooks"] as? [Object])?.first?["command"] as? String,
              let path = ShellQuote.splitQuotedPrefix(command)?.path else { return false }
        return (entry as NSDictionary).isEqual(to: pulseEntry(event, matcher: matcher, command: ShellQuote.quote(path)))
    }

    private func update(_ data: Data?, enabled: Bool) throws -> Data? {
        var obj = Object()
        if let data {
            guard let parsed = try StrictJSON.object(data, byteLimit: 1_048_576) as? Object
            else { throw writer.conflict(settings.path) }
            obj = parsed
        }
        let original = obj
        guard obj["hooks"] == nil || obj["hooks"] is Object else { throw writer.conflict(settings.path) }
        var hooks = obj["hooks"] as? Object ?? [:]
        for (event, matcher) in ClaudeHook.events {
            guard hooks[event] == nil || hooks[event] is [Object] else { throw writer.conflict(settings.path) }
            var entries = hooks[event] as? [Object] ?? []
            let owned = entries.indices.filter { isPulse(entries[$0], event: event) }
            // A hand-edited Pulse entry is the user's; never rewrite or delete it.
            guard owned.count <= 1, owned.allSatisfy({ isPulseShape(entries[$0], event: event, matcher: matcher) })
            else { throw writer.conflict(settings.path) }
            let current = pulseEntry(event, matcher: matcher, command: command)
            switch (enabled, owned.first) {
            case (true, let index?): entries[index] = current
            case (true, nil): entries.append(current)
            case (false, let index?): entries.remove(at: index)
            case (false, nil): break
            }
            if enabled || !owned.isEmpty { hooks[event] = entries.isEmpty ? nil : entries }
        }
        if !hooks.isEmpty || obj["hooks"] != nil { obj["hooks"] = hooks }
        if (obj as NSDictionary).isEqual(to: original) { return data }
        return try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }

    /// True only when every Pulse hook is present for the current executable.
    public func isInstalled() throws -> Bool {
        let before = try writer.read(settings)
        return try update(before, enabled: true) == before
    }

    public func setEnabled(_ enabled: Bool) throws {
        try writer.apply([(settings, { try update($0, enabled: enabled) })], restoring: !enabled)
    }
}
