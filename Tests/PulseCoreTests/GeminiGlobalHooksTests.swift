import Foundation
import Testing
@testable import PulseCore

struct GeminiGlobalHooksTests {
    @Test func globalSetupPreservesOtherHooksAndRejectsConflictsBeforeWriting() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = home.appendingPathComponent(".gemini")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: home) }
        let cli = root.appendingPathComponent("settings.json")
        let ide = root.appendingPathComponent("config/hooks.json")
        let unrelated = #"{"hooks":{"AfterAgent":[{"hooks":[{"name":"another","command":"true"}]}]},"theme":"dark"}"#
        let conflict = unrelated.replacingOccurrences(of: "another", with: "bamboo-pulse-turn")
        try Data(conflict.utf8).write(to: cli)
        let setup = GeminiGlobalHooks(home: home, executable: URL(fileURLWithPath: "/Apps/User's Pulse"))
        #expect(throws: Error.self) { try setup.setEnabled(true) }
        #expect(!FileManager.default.fileExists(atPath: ide.path))
        try Data(unrelated.utf8).write(to: cli)
        try setup.setEnabled(true)
        #expect(try setup.isInstalled())
        let enabled = try Data(contentsOf: cli)
        try setup.setEnabled(true)
        #expect(try Data(contentsOf: cli) == enabled)
        try setup.setEnabled(false)
        #expect(try !setup.isInstalled())
        let restored = try JSONSerialization.jsonObject(with: Data(contentsOf: cli)) as? NSDictionary
        #expect(restored == (try JSONSerialization.jsonObject(with: Data(unrelated.utf8)) as? NSDictionary))
    }

    @MainActor @Test func globalIDEEventsKeepTwoProjectsDistinct() throws {
        let store = MonitorStore(geminiTitleDatabase: Fixtures.noTitles)
        let now = MonitorTime.now
        for project in ["/private/tmp/alpha", "/tmp/beta"] {
            let id = UUID().uuidString.lowercased()
            var raw: [String: Any] = ["conversationId": id, "modelName": "gemini-3-pro",
                "workspacePaths": [project], "transcriptPath": "/private/tmp/test-home/.gemini/antigravity-ide/brain/" + id + "/.system_generated/logs/transcript.jsonl"]
            func event() throws -> GeminiHook? {
                GeminiHook.project(try JSONSerialization.data(withJSONObject: raw), event: "PreInvocation", home: "/tmp/test-home", now: now.wallMS)
            }
            let badHome = try JSONSerialization.data(withJSONObject: raw)
            #expect(GeminiHook.project(badHome, event: "PreInvocation", home: "/Users/other", now: now.wallMS) == nil)
            let working = try #require(try event())
            #expect(working.destination?.workspace == project)
            store.updateGemini([working], at: now)
            raw["workspacePaths"] = [project, "/beta"]
            // Global hooks choose the first root of a multi-root workspace.
            #expect(try event()?.destination?.workspace == project)
        }
        #expect(store.workingCount == 2)
    }

    private func syntheticHome() throws -> (home: URL, root: URL) {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = home.appendingPathComponent(".gemini")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return (home, root)
    }

    @Test func movedExecutableEntriesAreRecognizedReplacedAndRemovable() throws {
        let (home, root) = try syntheticHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let old = GeminiGlobalHooks(home: home, executable: URL(fileURLWithPath: "/DerivedData/Debug/Pulse"))
        let moved = GeminiGlobalHooks(home: home, executable: URL(fileURLWithPath: "/Applications/Bamboo Pulse.app/Contents/MacOS/Bamboo Pulse"))
        try old.setEnabled(true)
        #expect(try !moved.isInstalled())
        try moved.setEnabled(true)
        #expect(try moved.isInstalled())
        let cli = try String(contentsOf: root.appendingPathComponent("settings.json"), encoding: .utf8)
        #expect(!cli.contains("DerivedData") && cli.contains("/Applications/"))
        try old.setEnabled(true)
        try moved.setEnabled(false)
        #expect(try !old.isInstalled() && !moved.isInstalled())
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("settings.json").path))
    }

    @Test func disablingRestoresOriginalBytesAndPermissions() throws {
        let (home, root) = try syntheticHome()
        defer { try? FileManager.default.removeItem(at: home) }
        let cli = root.appendingPathComponent("settings.json")
        let original = Data("{\n  \"theme\" : \"dark\",\n    \"alpha\": 1\n}\n".utf8)
        try original.write(to: cli)
        chmod(cli.path, 0o644)
        let setup = GeminiGlobalHooks(home: home, executable: URL(fileURLWithPath: "/Apps/Pulse"))
        try setup.setEnabled(true)
        var info = stat()
        stat(cli.path, &info)
        #expect(info.st_mode & 0o777 == 0o644)
        try setup.setEnabled(false)
        #expect(try Data(contentsOf: cli) == original)
        stat(cli.path, &info)
        #expect(info.st_mode & 0o777 == 0o644)
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("config/hooks.json").path))

        // A user edit after enabling is kept; only Pulse entries are removed.
        try setup.setEnabled(true)
        var edited = try JSONSerialization.jsonObject(with: Data(contentsOf: cli)) as! [String: Any]
        edited["beta"] = 2
        try JSONSerialization.data(withJSONObject: edited).write(to: cli)
        try setup.setEnabled(false)
        let kept = try JSONSerialization.jsonObject(with: Data(contentsOf: cli)) as? [String: Any]
        #expect(kept?["beta"] as? Int == 2 && ((kept?["hooks"] as? [String: Any])?.isEmpty ?? true))
    }

    @Test func failedSecondFileRollsBackTheFirst() throws {
        let (home, root) = try syntheticHome()
        defer { chmod(root.path, 0o700); try? FileManager.default.removeItem(at: home) }
        try FileManager.default.createDirectory(at: root.appendingPathComponent("config"), withIntermediateDirectories: false)
        chmod(root.path, 0o500)
        let setup = GeminiGlobalHooks(home: home, executable: URL(fileURLWithPath: "/Apps/Pulse"))
        #expect(throws: Error.self) { try setup.setEnabled(true) }
        #expect(!FileManager.default.fileExists(atPath: root.appendingPathComponent("config/hooks.json").path))
    }

    @Test func movedWorkspaceHooksCanBeRemoved() throws {
        let workspace = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: workspace, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: workspace) }
        try GeminiWorkspaceHooks(workspace: workspace, executable: URL(fileURLWithPath: "/Old/Pulse")).install()
        let current = try GeminiWorkspaceHooks(workspace: workspace, executable: URL(fileURLWithPath: "/New/Pulse"))
        #expect(try current.status() == .installed)
        try current.remove()
        #expect(try current.status() == .available)
    }
}
