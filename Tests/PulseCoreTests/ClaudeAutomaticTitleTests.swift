import Foundation
import Testing
@testable import PulseCore

struct ClaudeAutomaticTitleTests {
    private let first = UUID().uuidString.lowercased()
    private let second = UUID().uuidString.lowercased()

    private func record(_ fields: [String: Any]) throws -> Data {
        try JSONSerialization.data(withJSONObject: fields) + Data([10])
    }

    @MainActor @Test func twoSessionsInOneFolderPickUpLateTitlesAndOptOut() async throws {
        let config = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: config) }
        let projects = config.appendingPathComponent("projects")
        let folder = projects.appendingPathComponent("shared-project")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let store = MonitorStore(geminiTitleDatabase: Fixtures.noTitles, claudeProjects: projects)
        let now = MonitorTime(wallMS: 1001, continuousMS: 1001)
        let socketPath = "/private/tmp/title-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(atPath: socketPath) }
        let socket = try #require(HookSocket(directory: socketPath))
        func file(_ id: String) -> URL { folder.appendingPathComponent(id + ".jsonl") }
        func event(_ id: String, access: Bool) throws -> HookEvent {
            let frame = try record(["hook_event_name": "UserPromptSubmit", "session_id": id, "cwd": "/work/modules",
                                    "transcript_path": file(id).path, "prompt": "private prompt"])
            return try #require(ClaudeHook.project(frame, event: "UserPromptSubmit", now: 1000,
                                                   titleProjects: access ? projects : nil))
        }

        #expect(try event(first, access: false).claudeTranscriptPath == nil)
        store.setClaudeTitleAccess(true, at: now)
        let a = try event(first, access: true)
        let b = try event(second, access: true)
        for e in [a,b] { HookSocket.send(e, directory: socketPath) }
        store.updateHooks(socket.drain(), at: now)
        await store.refreshClaudeTitles(clock: { now })
        #expect(store.sessions.count == 2 && store.sessions.allSatisfy { $0.title == "Claude · modules" })

        let one = try record(["type": "ai-title", "sessionId": first, "aiTitle": "Review offline sync"])
        let two = try record(["type": "ai-title", "sessionId": second, "aiTitle": "Fix LED timing"])
        try one.write(to: file(first))
        try two.write(to: file(second))
        await store.refreshClaudeTitles(clock: { now })
        let expected = ["claude:" + a.id.dropFirst(7): "Review offline sync",
                        "claude:" + b.id.dropFirst(7): "Fix LED timing"]
        #expect(Dictionary(uniqueKeysWithValues: store.sessions.map { ($0.id, $0.title) }) == expected)
        #expect(store.workingCount == 2)

        let renamed = try record(["type": "custom-title", "customTitle": "My title", "sessionId": first])
        try (one + renamed).write(to: file(first))
        await store.refreshClaudeTitles(clock: { now })
        #expect(Set(store.sessions.map(\.title)) == ["My title", "Fix LED timing"])
        store.setClaudeTitleAccess(false, at: now)
        store.updateHooks([a,b], at: now)
        await store.refreshClaudeTitles(clock: { now })
        #expect(store.sessions.allSatisfy { $0.title == "Claude · modules" } && store.workingCount == 2)
    }

    @MainActor @Test func cachedTitleSurvivesMidTranscriptGrowthBeyond128KB() async throws {
        let config = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: config) }
        let projects = config.appendingPathComponent("projects")
        let folder = projects.appendingPathComponent("big-project")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let store = MonitorStore(geminiTitleDatabase: Fixtures.noTitles, claudeProjects: projects)
        let now = MonitorTime(wallMS: 1001, continuousMS: 1001)
        let file = folder.appendingPathComponent(first + ".jsonl")

        let padding = try record(["type": "user", "sessionId": first, "message": String(repeating: "x", count: 700)])
        var head = Data()
        for _ in 0..<100 { head.append(padding) } // > 70 KiB so ai-title sits past the first 64 KiB
        let titleRecord = try record(["type": "ai-title", "sessionId": first, "aiTitle": "Initial AI Title"])
        try (head + titleRecord).write(to: file)

        store.setClaudeTitleAccess(true, at: now)
        let frame = try record(["hook_event_name": "UserPromptSubmit", "session_id": first, "cwd": "/work/modules",
                                "transcript_path": file.path])
        let hook = try #require(ClaudeHook.project(frame, event: "UserPromptSubmit", now: 1000, titleProjects: projects))
        store.updateHooks([hook], at: now)
        await store.refreshClaudeTitles(clock: { now })
        #expect(store.sessions.first?.title == "Initial AI Title")

        var tail = Data()
        for _ in 0..<100 { tail.append(padding) } // > 70 KiB so ai-title falls out of the last 64 KiB too
        try (head + titleRecord + tail).write(to: file)
        await store.refreshClaudeTitles(clock: { now })
        #expect(store.sessions.first?.title == "Initial AI Title")

        let custom = try record(["type": "custom-title", "sessionId": first, "customTitle": "Renamed Title"])
        try (head + titleRecord + tail + custom).write(to: file)
        await store.refreshClaudeTitles(clock: { now })
        #expect(store.sessions.first?.title == "Renamed Title")
    }

    @Test func olderHeadTitleCannotReplaceACachedRenameAsTheFileGrows() throws {
        let config = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: config) }
        let projects = config.appendingPathComponent("projects")
        let folder = projects.appendingPathComponent("project")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(first + ".jsonl")
        let original = try record(["type": "ai-title", "sessionId": first, "aiTitle": "Original"])
        let rename = try record(["type": "custom-title", "sessionId": first, "customTitle": "My title"])
        let padding = Data(repeating: 10, count: 70_000)
        try (original + padding + rename).write(to: file)
        let cached = try #require(ClaudeTitleLookup.lookup(file.path, under: projects))
        #expect(cached.title == "My title")

        let handle = try FileHandle(forWritingTo: file)
        defer { try? handle.close() }
        try handle.seekToEnd()
        try handle.write(contentsOf: padding)
        let grown = try #require(ClaudeTitleLookup.lookup(file.path, under: projects, cached: cached))
        #expect(grown.title == "My title")
        try handle.seek(toOffset: 0)
        try handle.write(contentsOf: Data(repeating: 10, count: Int(grown.size)))
        #expect(ClaudeTitleLookup.lookup(file.path, under: projects, cached: grown)?.title == nil)
    }

    @Test func rejectsWrongSessionUnsafePathsAndMessageLookalikes() throws {
        let config = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: config) }
        let projects = config.appendingPathComponent("projects")
        let folder = projects.appendingPathComponent("same")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent(first + ".jsonl")
        let wrong = try record(["type": "ai-title", "aiTitle": "Foreign title", "sessionId": second])
        let message = try record(["type": "user", "aiTitle": "private", "sessionId": first])
        try (wrong + message).write(to: file)
        #expect(ClaudeTitleLookup.lookup(file.path, under: projects)?.title == nil)
        let target = folder.appendingPathComponent(second + ".jsonl")
        try FileManager.default.createSymbolicLink(at: target, withDestinationURL: file)
        #expect(ClaudeTitleLookup.lookup(target.path, under: projects) == nil)
        #expect(ClaudeTitleLookup.lookup(projects.path + "/../same/" + first + ".jsonl", under: projects) == nil)
        var event = HookEvent(id: ClaudeTitleLookup.hookID(try #require(UUID(uuidString: second))),
                              state: .working, observed: 1000)
        event.claudeTranscriptPath = file.path
        #expect(!event.valid)
    }
}
