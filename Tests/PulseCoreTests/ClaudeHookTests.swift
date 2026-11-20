import Foundation
import Testing
@testable import PulseCore

struct ClaudeHookTests {
    let session = "00000000-0000-4000-8000-0000000000c1"

    func payload(_ event: String, _ extra: [String: Any] = [:], cwd: String = "/Users/test/Projects/Bamboo-Pulse",
                 session: String? = nil, name: String? = nil) throws -> Data {
        var raw: [String: Any] = ["hook_event_name": name ?? event, "session_id": session ?? self.session, "cwd": cwd,
            "transcript_path": "/Users/test/.claude/projects/x/private.jsonl", "permission_mode": "default"]
        raw.merge(extra) { $1 }
        return try JSONSerialization.data(withJSONObject: raw)
    }

    func hook(_ event: String, _ extra: [String: Any] = [:], at now: Double = 1000, cwd: String = "/Users/test/Projects/Bamboo-Pulse") throws -> HookEvent? {
        ClaudeHook.project(try payload(event, extra, cwd: cwd), event: event, now: now)
    }

    @Test func mapsEveryRegisteredEvent() throws {
        #expect(try hook("UserPromptSubmit", ["prompt": "private"])?.state == .working)
        #expect(try hook("PreToolUse", ["tool_name": "Bash", "tool_input": ["command": "private"]])?.state == .working)
        #expect(try hook("PreToolUse", ["tool_name": "AskUserQuestion"])?.state == .needsAttention)
        #expect(try hook("PreToolUse") == nil)
        #expect(try hook("PostToolUse", ["tool_name": "Bash", "tool_response": "private"])?.state == .working)
        #expect(try hook("Notification", ["notification_type": "permission_prompt", "message": "private"])?.state == .needsAttention)
        #expect(try hook("Notification", ["notification_type": "idle_prompt"])?.state == .turnEnded)
        #expect(try hook("Notification", ["notification_type": "auth_success"]) == nil)
        #expect(try hook("Stop", ["stop_hook_active": false])?.state == .turnEnded)
        #expect(try hook("SessionEnd", ["reason": "exit"])?.state == .unknown)
        #expect(try hook("SubagentStop") == nil)
        #expect(Set(ClaudeHook.events.map(\.event)) == ["UserPromptSubmit", "PreToolUse", "PostToolUse", "Notification", "Stop", "SessionEnd"])
    }

    @Test func rejectsMismatchedOrMalformedFrames() throws {
        #expect(ClaudeHook.project(try payload("Stop", name: "UserPromptSubmit"), event: "Stop", now: 1000) == nil)
        #expect(ClaudeHook.project(try payload("Stop", session: "not-a-uuid"), event: "Stop", now: 1000) == nil)
        #expect(try hook("Stop", cwd: "relative/path") == nil)
        #expect(ClaudeHook.project(Data("{".utf8), event: "Stop", now: 1000) == nil)
        #expect(ClaudeHook.project(Data(#"{"a":1,"a":2}"#.utf8), event: "Stop", now: 1000) == nil)
        #expect(try hook("Stop", at: .nan) == nil)
        var frame = try payload("PostToolUse", ["tool_name": "Read", "tool_response": String(repeating: "x", count: 300_000)])
        frame.append(Data(repeating: 0x20, count: ClaudeHook.frameLimit - frame.count))
        #expect(ClaudeHook.project(frame, event: "PostToolUse", now: 1000)?.state == .working)
        frame.append(0x20)
        #expect(ClaudeHook.project(frame, event: "PostToolUse", now: 1000) == nil)
    }

    @Test func sendsOnlyPseudonymStateTimeAndFolderName() throws {
        let event = try #require(try hook("UserPromptSubmit", ["prompt": "secret prompt"]))
        #expect(event.project == "Bamboo-Pulse")
        #expect(event.id.hasPrefix("claude-") && !event.id.contains(session))
        let encoded = try JSONEncoder().encode(event)
        let keys = Set((try JSONSerialization.jsonObject(with: encoded) as? [String: Any])!.keys)
        #expect(keys == ["id", "state", "observed", "project"])
        let text = String(decoding: encoded, as: UTF8.self)
        #expect(!text.contains("secret") && !text.contains("/Users") && !text.contains("transcript"))
        #expect(event.observed == 1000)
    }

    @Test func folderNamesAreSanitized() throws {
        #expect(try hook("Stop", cwd: "/")?.project == nil)
        #expect(try hook("Stop", cwd: "/a/b/../c")?.project == "c")
        #expect(try hook("Stop", cwd: "/a/" + String(repeating: "n", count: 81))?.project == nil)
        #expect(try hook("Stop", cwd: "/a/line\nbreak")?.project == nil)
        #expect(try hook("Stop", cwd: "/a/line\nbreak")?.state == .turnEnded)
        var forged = try #require(try hook("Stop"))
        forged.project = "a/b"
        #expect(!forged.valid)
        var gemini = HookEvent(id: String(repeating: "a", count: 32), state: .working, observed: 1)
        gemini.project = "x"
        #expect(!gemini.valid)
    }

    @Test func socketCarriesProjectAndRejectsUnknownKeys() throws {
        let directory = "/private/tmp/claude-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: directory) }
        let socket = try #require(HookSocket(directory: directory))
        let event = try #require(try hook("Stop"))
        HookSocket.send(event, directory: directory)
        #expect(socket.drain() == [event])
    }

    @MainActor @Test func needsYouHoldsUntilSupersededAndWorkingExpires() throws {
        let store = MonitorStore(geminiTitleDatabase: Fixtures.noTitles)
        func update(_ events: [HookEvent], _ ms: Double) -> [String] {
            store.updateHooks(events, at: MonitorTime(wallMS: ms, continuousMS: ms))
        }
        #expect(update([try #require(try hook("UserPromptSubmit"))], 1000).isEmpty)
        let row = try #require(store.sessions.first)
        #expect(row.provider == "Claude" && row.isClaude && row.isHookObserved)
        #expect(row.title == "Claude · Bamboo-Pulse" && row.state == .working)
        _ = update([], 31000)
        #expect(store.sessions.first?.state == .unknown)

        let ask = try #require(try hook("Notification", ["notification_type": "permission_prompt"], at: 40000))
        #expect(update([ask], 40000) == [row.id])
        _ = update([], 40000 + 300000)
        #expect(store.sessions.first?.state == .needsAttention)
        #expect(store.sessions.first?.observationContinuity != nil)
        #expect(update([try #require(try hook("PostToolUse", ["tool_name": "Bash"], at: 340001))], 340001).isEmpty)
        #expect(store.sessions.first?.state == .working)

        _ = update([try #require(try hook("Stop", at: 350000))], 350000)
        _ = update([], 350000 + 599000)
        #expect(store.sessions.first?.state == .turnEnded)
        _ = update([], 350000 + MonitorStore.claudeRetentionMS)
        #expect(store.sessions.isEmpty)
    }

    @MainActor @Test func sessionEndRemovesRowUntilNewerEvidence() throws {
        let store = MonitorStore(geminiTitleDatabase: Fixtures.noTitles)
        let time = { (ms: Double) in MonitorTime(wallMS: ms, continuousMS: ms) }
        store.updateHooks([try #require(try hook("Stop"))], at: time(1000))
        #expect(store.sessions.count == 1)
        store.updateHooks([try #require(try hook("SessionEnd", at: 2000))], at: time(2000))
        #expect(store.sessions.isEmpty && store.hookSessions.isEmpty)
        store.updateHooks([try #require(try hook("Stop", at: 1500))], at: time(2001))
        #expect(store.sessions.isEmpty)
        store.updateHooks([try #require(try hook("UserPromptSubmit", at: 3000))], at: time(3000))
        #expect(store.sessions.first?.state == .working)
    }

    @MainActor @Test func equalTimeConflictIsUnknownAndKeepsName() throws {
        let store = MonitorStore(geminiTitleDatabase: Fixtures.noTitles)
        let ask = try #require(try hook("PreToolUse", ["tool_name": "AskUserQuestion"]))
        let done = try #require(try hook("Stop"))
        #expect(store.updateHooks([ask, done], at: MonitorTime(wallMS: 1001, continuousMS: 1001)).isEmpty)
        #expect(store.sessions.first?.state == .unknown)
        #expect(store.sessions.first?.title == "Claude · Bamboo-Pulse")
    }

    // MARK: Settings

    private func syntheticHome() throws -> URL {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: home.appendingPathComponent(".claude"), withIntermediateDirectories: true)
        return home
    }

    @Test func settingsPreserveUserHooksAndRestoreExactBytes() throws {
        let home = try syntheticHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent(".claude/settings.json")
        let original = Data(#"{"theme":"dark","hooks":{"Stop":[{"hooks":[{"type":"command","command":"say done"}]}]},"permissions":{"allow":["Bash(ls)"]}}"#.utf8)
        try original.write(to: file)
        chmod(file.path, 0o644)
        let setup = ClaudeCodeHooks(home: home, executable: URL(fileURLWithPath: "/Applications/Bamboo Pulse.app/Contents/MacOS/Bamboo Pulse"), environment: [:])
        #expect(try !setup.isInstalled())
        try setup.setEnabled(true)
        #expect(try setup.isInstalled())
        let enabled = try Data(contentsOf: file)
        try setup.setEnabled(true)
        #expect(try Data(contentsOf: file) == enabled)
        let object = try JSONSerialization.jsonObject(with: enabled) as! [String: Any]
        let hooks = object["hooks"] as! [String: [[String: Any]]]
        #expect(Set(hooks.keys) == Set(ClaudeHook.events.map(\.event)))
        #expect(hooks["Stop"]?.count == 2)
        #expect((hooks["Notification"]?.first?["matcher"] as? String) == "permission_prompt|idle_prompt")
        let command = ((hooks["PreToolUse"]?.first?["hooks"] as? [[String: Any]])?.first?["command"] as? String)
        #expect(command == "'/Applications/Bamboo Pulse.app/Contents/MacOS/Bamboo Pulse' --claude-hook PreToolUse")
        try setup.setEnabled(false)
        #expect(try Data(contentsOf: file) == original)
        var info = stat()
        stat(file.path, &info)
        #expect(info.st_mode & 0o777 == 0o644)
    }

    @Test func movedExecutableIsReplacedAndHandEditedEntryIsAConflict() throws {
        let home = try syntheticHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent(".claude/settings.json")
        let old = ClaudeCodeHooks(home: home, executable: URL(fileURLWithPath: "/Old/It's Pulse"), environment: [:])
        let new = ClaudeCodeHooks(home: home, executable: URL(fileURLWithPath: "/New/Pulse"), environment: [:])
        try old.setEnabled(true)
        #expect(try !new.isInstalled())
        try new.setEnabled(false)
        #expect(!FileManager.default.fileExists(atPath: file.path))

        try old.setEnabled(true)
        var object = try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as! [String: Any]
        var hooks = object["hooks"] as! [String: Any]
        var stop = hooks["Stop"] as! [[String: Any]]
        stop[0]["timeout"] = 30
        hooks["Stop"] = stop
        object["hooks"] = hooks
        let edited = try JSONSerialization.data(withJSONObject: object)
        try edited.write(to: file)
        #expect(throws: Error.self) { try new.setEnabled(true) }
        #expect(try Data(contentsOf: file) == edited)
    }

    @Test func honorsClaudeConfigDirectory() throws {
        let home = try syntheticHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let custom = home.appendingPathComponent("custom-claude")
        try FileManager.default.createDirectory(at: custom, withIntermediateDirectories: false)
        let setup = ClaudeCodeHooks(home: home, executable: URL(fileURLWithPath: "/Apps/Pulse"),
                                    environment: ["CLAUDE_CONFIG_DIR": custom.path])
        #expect(setup.settings == custom.appendingPathComponent("settings.json"))
        try setup.setEnabled(true)
        #expect(FileManager.default.fileExists(atPath: setup.settings.path))
        #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent(".claude/settings.json").path))
        #expect(ClaudeCodeHooks(home: home, executable: URL(fileURLWithPath: "/Apps/Pulse"),
                                environment: ["CLAUDE_CONFIG_DIR": "relative"]).settings.path.hasSuffix("/.claude/settings.json"))
    }

    @Test func invalidSettingsAreNeverOverwritten() throws {
        let home = try syntheticHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let file = home.appendingPathComponent(".claude/settings.json")
        for bad in [#"{"hooks":[]}"#, #"{"hooks":{"Stop":{}}}"#, "not json", #"{"a":1,"a":2}"#] {
            try Data(bad.utf8).write(to: file)
            let setup = ClaudeCodeHooks(home: home, executable: URL(fileURLWithPath: "/Apps/Pulse"), environment: [:])
            #expect(throws: Error.self) { try setup.setEnabled(true) }
            #expect(try String(contentsOf: file, encoding: .utf8) == bad)
        }
    }
}
