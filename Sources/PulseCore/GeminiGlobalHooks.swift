import Foundation

/// Merge only Pulse entries. Preflight both clients before replacing either file.
/// Entries written by a Pulse executable at another path stay recognizable and are
/// replaced or removed, so moving the app never strands its hooks.
public struct GeminiGlobalHooks {
    private typealias Object = [String: Any]
    private let root: URL
    private let command: String
    private let writer: UserConfigWriter

    public init(home: URL, executable: URL, backups: URL? = nil) {
        root = home.appendingPathComponent(".gemini")
        command = ShellQuote.quote(executable.path)
        writer = UserConfigWriter(root: root, backups: backups ?? UserConfigWriter.defaultBackups(home: home))
    }

    private var files: [URL] {
        [root.appendingPathComponent("config/hooks.json"), root.appendingPathComponent("settings.json")]
    }

    private static let groupKey = "bamboo-pulse-gemini"
    private static let cliHooks = [("Notification", "bamboo-pulse-permission"), ("AfterAgent", "bamboo-pulse-turn")]

    private func ideGroup(_ command: String) -> Object {
        var group = Object()
        for event in ["PreInvocation", "Stop"] {
            group[event] = [["type": "command", "timeout": 2, "command": command + " --gemini-hook " + event]]
        }
        return group
    }

    /// A Pulse IDE group from any executable path.
    private func isPulseGroup(_ value: Any) -> Bool {
        guard let group = value as? Object, Set(group.keys) == ["PreInvocation", "Stop"] else { return false }
        return group.allSatisfy { event, entries in
            guard let entries = entries as? [Object], entries.count == 1, let entry = entries.first,
                  let command = entry["command"] as? String,
                  ShellQuote.isPulseCommand(command, suffix: " --gemini-hook " + event),
                  let path = ShellQuote.splitQuotedPrefix(command)?.path else { return false }
            return (group as NSDictionary).isEqual(to: ideGroup(ShellQuote.quote(path)))
        }
    }

    private func cliEntry(_ event: String, name: String, command: String) -> Object {
        var entry: Object = ["hooks": [["name": name, "type": "command", "timeout": 2000,
                                        "command": command + " --gemini-cli-hook " + event]]]
        if event == "Notification" { entry["matcher"] = "ToolPermission" }
        return entry
    }

    /// A Pulse CLI entry from any executable path.
    private func isPulseCLIEntry(_ entry: Object, event: String, name: String) -> Bool {
        guard let hooks = entry["hooks"] as? [Object], hooks.count == 1,
              let command = hooks[0]["command"] as? String,
              ShellQuote.isPulseCommand(command, suffix: " --gemini-cli-hook " + event),
              let path = ShellQuote.splitQuotedPrefix(command)?.path else { return false }
        return (entry as NSDictionary).isEqual(to: cliEntry(event, name: name, command: ShellQuote.quote(path)))
    }

    private func update(_ data: Data?, file: URL, enabled: Bool) throws -> Data? {
        var obj = Object()
        if let data {
            guard let parsed = try StrictJSON.object(data, byteLimit: 1_048_576) as? Object else { throw writer.conflict(file.path) }
            obj = parsed
        }
        let original = obj
        if file.lastPathComponent == "hooks.json" {
            if let existing = obj[Self.groupKey], !isPulseGroup(existing) { throw writer.conflict(file.path) }
            obj[Self.groupKey] = enabled ? ideGroup(command) : nil
        } else {
            var hooks = obj["hooks"] as? Object ?? [:]
            guard obj["hooks"] == nil || obj["hooks"] is Object else { throw writer.conflict(file.path) }
            for (event, name) in Self.cliHooks {
                var entries = hooks[event] as? [Object] ?? []
                guard hooks[event] == nil || hooks[event] is [Object] else { throw writer.conflict(file.path) }
                let named = entries.filter { (($0["hooks"] as? [Object]) ?? []).contains { $0["name"] as? String == name } }
                guard named.count <= 1, named.allSatisfy({ isPulseCLIEntry($0, event: event, name: name) })
                else { throw writer.conflict(file.path) }
                let current = cliEntry(event, name: name, command: command)
                let index = entries.firstIndex { isPulseCLIEntry($0, event: event, name: name) }
                switch (enabled, index) {
                case (true, let index?): entries[index] = current
                case (true, nil): entries.append(current)
                case (false, let index?): entries.remove(at: index)
                case (false, nil): break
                }
                if enabled || index != nil { hooks[event] = entries.isEmpty ? nil : entries }
            }
            if !hooks.isEmpty || obj["hooks"] != nil { obj["hooks"] = hooks }
        }
        if (obj as NSDictionary).isEqual(to: original) { return data }
        return try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
    }

    /// True only when both files hold the entries for the current executable.
    public func isInstalled() throws -> Bool {
        try files.allSatisfy { file in
            let before = try writer.read(file)
            return try update(before, file: file, enabled: true) == before
        }
    }

    public func setEnabled(_ enabled: Bool) throws {
        try writer.apply(files.map { file in (file, { try update($0, file: file, enabled: enabled) }) },
                         restoring: !enabled)
    }
}
