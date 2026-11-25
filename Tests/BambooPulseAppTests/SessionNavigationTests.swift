import AppKit
import PulseCore
import SQLite3
import Testing

@Suite("Chat opening and keyboard commands") @MainActor
struct SessionNavigationTests {
    @Test func unsupportedSetupExplainsDirectOpeningWithoutFutileRetriesOrOpeningAnything() async throws {
        let id = "bd7662a5eeb41614e720d477abfcb227"
        let rejection = try JSONSerialization.data(withJSONObject: ["id": "req",
            "result": ["state": "REJECTED", "reason": "METHOD_NOT_ALLOWED"]]) + Data([10])
        var opens = 0
        let navigation = SessionNavigationController(lookup: { selected in
            _ = try CoordinatorFeed.decodeChatLinkResponse(rejection, identifier: "req", sessionID: selected)
            return nil
        }) { _, _ in opens += 1 }
        do {
            _ = try await navigation.openChat(for: id, synthetic: false)
            Issue.record("Unsupported setup unexpectedly opened a chat")
        } catch SessionLinkError.unsupported {
            let message = SessionLinkError.unsupported.localizedDescription
            #expect(message.contains("doesn’t support direct opening"))
            #expect(message.contains("Open the chat in Codex"))
            #expect(!message.contains("try again"))
        }
        #expect(opens == 0)
        #expect(!(try await navigation.openChat(for: id, synthetic: true)))
    }

    @Test func opensExactObservedTargetsWithoutSavedLinksAndNeverPreview() async throws {
        let first = CodexChatLink("codex://threads/11111111-1111-4111-8111-111111111111")!
        let second = CodexChatLink("codex://threads/22222222-2222-4222-8222-222222222222")!
        let targets = [first.sessionID: first.threadID, second.sessionID: second.threadID]
        var opened: [CodexChatLink] = [], lookedUp: [String] = []
        let navigation = SessionNavigationController(lookup: { id in
            lookedUp.append(id)
            return targets[id]
        }) { link, completion in opened.append(link); completion(nil) }
        #expect(try await navigation.openChat(for: second.sessionID, synthetic: false))
        #expect(try await navigation.openChat(for: first.sessionID, synthetic: false))
        #expect(opened == [second, first])
        #expect(!(try await navigation.openChat(for: first.sessionID, synthetic: true)))
        #expect(lookedUp == [second.sessionID, first.sessionID])
        await #expect(throws: SessionLinkError.self) { try await navigation.openChat(for: "missing", synthetic: false) }
        #expect(opened == [second, first])
    }

    @Test func mismatchedAndMalformedTargetsNeverOpen() async {
        for target in ["22222222-2222-4222-8222-222222222222", "11111111-1111-4111-8111-111111111111?prompt=run"] {
            var opens = 0
            let navigation = SessionNavigationController(lookup: { _ in target }) { _, _ in opens += 1 }
            await #expect(throws: SessionLinkError.self) {
                try await navigation.openChat(for: "bd7662a5eeb41614e720d477abfcb227", synthetic: false)
            }
            #expect(opens == 0)
        }
    }

    @Test func repeatedClicksDoNotQueueMoreLookupsOrOpens() async throws {
        let first = CodexChatLink("codex://threads/11111111-1111-4111-8111-111111111111")!
        var pending: CheckedContinuation<String?, Never>?
        var opens = 0
        var finishOpen: (@MainActor (String?) -> Void)?
        var lookups = 0
        let navigation = SessionNavigationController(lookup: { _ in
            lookups += 1
            if lookups == 1 { return await withCheckedContinuation { pending = $0 } }
            return first.threadID
        }) { _, completion in opens += 1; finishOpen = completion }
        let task = Task { try await navigation.openChat(for: first.sessionID, synthetic: false) }
        while pending == nil { await Task.yield() }
        #expect(!(try await navigation.openChat(for: first.sessionID, synthetic: false)))
        pending?.resume(returning: first.threadID)
        #expect(try await task.value)
        #expect(!(try await navigation.openChat(for: first.sessionID, synthetic: false)))
        #expect(opens == 1 && lookups == 1)
        finishOpen?(nil)
        #expect(try await navigation.openChat(for: first.sessionID, synthetic: false))
        #expect(opens == 2)
        finishOpen?(nil)
    }

    @Test func geminiTitlesAndFallbackOpenTheirOwnConversations() throws {
        let database = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: database) }
        var connection: OpaquePointer?
        try #require(sqlite3_open(database.path, &connection) == SQLITE_OK)
        defer { sqlite3_close(connection) }
        let first = "11111111-1111-4111-8111-111111111111"
        let second = "22222222-2222-4222-8222-222222222222"
        let sql = """
            CREATE TABLE conversation_summaries(conversation_id TEXT PRIMARY KEY, title TEXT);
            INSERT INTO conversation_summaries VALUES ('\(first)', 'Bar setup'), ('\(second)', 'Gate setup');
            """
        try #require(sqlite3_exec(connection, sql, nil, nil, nil) == SQLITE_OK)
        let store = MonitorStore(geminiTitleDatabase: database)
        let hooks = try [first, second].map { id in
            let data = try JSONSerialization.data(withJSONObject: ["conversationId": id, "modelName": "gemini-4-hydrogen-medium",
                "workspacePaths": ["/fixture"], "transcriptPath": "/Users/test/.gemini/antigravity-ide/brain/" + id + "/.system_generated/logs/transcript.jsonl"])
            return try #require(HookEvent.project(data, event: "PreInvocation", workspace: "/fixture", home: "/Users/test", now: 100000))
        }
        store.updateHooks(hooks, at: time())
        var opened: [URL] = []
        let navigation = SessionNavigationController(lookup: { _ in nil },
            geminiLookup: { id in store.sessions.first { $0.id == id } },
            geminiOpener: { url, done in opened.append(url); done(nil) }, clock: { time() })
        func check(_ row: Session, expected: String) throws {
            try #require(navigation.openGemini(row, synthetic: false))
            let url = try #require(opened.last)
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
            #expect(items?.first { $0.name == "cascadeId" }?.value == expected)
            #expect(items?.first { $0.name == "path" }?.value == "/fixture")
        }
        try check(#require(store.sessions.first { $0.title == "Gate setup" }), expected: second)
        try check(#require(store.sessions.first { $0.title == "Bar setup" }), expected: first)
        try #require(sqlite3_exec(connection, "UPDATE conversation_summaries SET title=' '", nil, nil, nil) == SQLITE_OK)
        store.updateHooks(hooks, at: time())
        for row in store.sessions {
            #expect(row.title == "Gemini chat " + row.alias)
            try check(row, expected: try #require(row.geminiDestination).conversationID)
        }
    }

    @Test func geminiClicksUseLatestBoundTargetAndRespectPreviewExpiryAndRepeatedClicks() throws {
        let store = MonitorStore(geminiTitleDatabase: Fixtures.noTitles)
        let chat = "11111111-1111-4111-8111-111111111111"
        func observe(model: String = "gemini-4-hydrogen-medium", at ms: Double = 100000) throws {
            let data = try JSONSerialization.data(withJSONObject: ["conversationId": chat, "modelName": model,
                "workspacePaths": ["/fixture"], "transcriptPath": "/Users/test/.gemini/antigravity-ide/brain/" + chat + "/.system_generated/logs/transcript.jsonl"])
            let hook = try #require(HookEvent.project(data, event: "PreInvocation", workspace: "/fixture", home: "/Users/test", now: ms))
            store.updateHooks([hook], at: time(ms - 100000))
        }
        try observe()
        let original = try #require(store.sessions.first)
        var opened: [URL] = []
        var pending: (@MainActor (String?) -> Void)?
        var now = time()
        var codexLookups = 0
        let navigation = SessionNavigationController(lookup: { _ in codexLookups += 1; return nil },
            geminiLookup: { id in store.sessions.first { $0.id == id } },
            geminiOpener: { url, completion in opened.append(url); pending = completion }, clock: { now })
        #expect(!navigation.openGemini(original, synthetic: true))
        navigation.activate(original, synthetic: false)
        #expect(opened.count == 1 && codexLookups == 0)
        #expect(URLComponents(url: opened[0], resolvingAgainstBaseURL: false)?.queryItems?.first?.value == chat)
        #expect(!navigation.openGemini(original, synthetic: false))
        pending?(nil)
        try observe(model: "claude", at: 100001)
        #expect(!navigation.openGemini(original, synthetic: false))
        try observe(at: 100002)
        now = time(30002)
        #expect(!navigation.openGemini(original, synthetic: false))
        #expect(opened.count == 1)
    }

    @Test func claudeClicksOpenBoundConversationAndRespectPreviewExpirySessionEndAndRepeatedClicks() throws {
        let store = MonitorStore(geminiTitleDatabase: Fixtures.noTitles)
        let chat = "11111111-1111-4111-8111-111111111111"
        func observe(_ event: String, extra: [String: Any] = [:], at ms: Double) throws {
            var payload: [String: Any] = ["hook_event_name": event, "session_id": chat, "cwd": "/fixture"]
            payload.merge(extra) { $1 }
            let data = try JSONSerialization.data(withJSONObject: payload)
            let hook = try #require(ClaudeHook.project(data, event: event, now: ms))
            store.updateHooks([hook], at: time(ms - 100000))
        }

        try observe("UserPromptSubmit", at: 100000)
        let original = try #require(store.sessions.first)
        var opened: [URL] = []
        var pending: (@MainActor (String?) -> Void)?
        var now = time()
        var codexLookups = 0
        var geminiOpens = 0
        let navigation = SessionNavigationController(
            lookup: { _ in codexLookups += 1; return nil },
            geminiLookup: { _ in nil },
            geminiOpener: { _, _ in geminiOpens += 1 },
            claudeLookup: { id in store.sessions.first { $0.id == id } },
            claudeOpener: { url, completion in opened.append(url); pending = completion },
            clock: { now })

        #expect(!navigation.openClaude(original, synthetic: true))
        navigation.activate(original, synthetic: false)
        #expect(opened.count == 1 && codexLookups == 0 && geminiOpens == 0)
        #expect(opened[0].absoluteString == "claude://resume?session=" + chat)
        #expect(!navigation.openClaude(original, synthetic: false))
        pending?(nil)

        try observe("Notification", extra: ["notification_type": "permission_prompt"], at: 100001)
        now = time(40001)
        #expect(navigation.openClaude(original, synthetic: false))
        pending?(nil)

        try observe("Stop", at: 140002)
        now = time(40002)
        #expect(navigation.openClaude(original, synthetic: false))
        pending?(nil)

        try observe("UserPromptSubmit", at: 140003)
        now = time(70003)
        #expect(!navigation.openClaude(original, synthetic: false))

        try observe("UserPromptSubmit", at: 170004)
        now = time(70004)
        try observe("SessionEnd", at: 170005)
        now = time(70005)
        #expect(!navigation.openClaude(original, synthetic: false))
        #expect(opened.count == 3)
    }

    @Test func claudeOpenerRejectsMalformedAndNonResumeURLs() {
        let chat = "aaaaaaaa-aaaa-4aaa-8aaa-aaaaaaaaaaaa"
        #expect(ClaudeChatOpener.validatedURL(URL(string: "claude://resume?session=" + chat)!)?.absoluteString == "claude://resume?session=" + chat)
        for bad in [
            "claude://new",
            "claude://resume",
            "claude://resume?session=" + chat.uppercased(),
            "claude://resume?session=" + chat + "&extra=1",
            "claude://resume/extra?session=" + chat,
            "claude://user@resume?session=" + chat,
            "claude://resume:80?session=" + chat,
            "claude://resume?session=" + chat + "#frag",
            "https://claude.ai/resume?session=" + chat,
            "claude://resume?session=not-a-uuid",
        ] {
            #expect(ClaudeChatOpener.validatedURL(URL(string: bad)!) == nil)
        }
    }

    @Test func sessionRowCanOpenAndHintsMatchProviderAndExpiry() throws {
        let store = MonitorStore(geminiTitleDatabase: Fixtures.noTitles)
        let now = time()
        store.receive(try data(packet()), at: now, epoch: 0)
        let codexRow = try #require(store.sessions.first { !$0.isHookObserved })
        let codexView = SessionRow(session: codexRow, showAlias: false, viewType: .normal, showStatus: false, isSynthetic: false, activate: {})
        #expect(codexRow.canOpen(at: now, synthetic: false))
        #expect(codexView.actionHint(at: now) == "Open this chat in Codex")
        #expect(!codexRow.canOpen(at: time(1000), synthetic: false))
        #expect(!codexView.actionHint(at: time(1000)).contains("Open this chat"))

        let previewView = SessionRow(session: codexRow, showAlias: false, viewType: .normal, showStatus: false, isSynthetic: true, activate: {})
        #expect(!codexRow.canOpen(at: now, synthetic: true))
        #expect(previewView.actionHint(at: now) == "Sample session. Opening a real chat is unavailable.")

        let chat = "11111111-1111-4111-8111-111111111111"
        let claudeData = try JSONSerialization.data(withJSONObject: ["hook_event_name": "UserPromptSubmit", "session_id": chat, "cwd": "/fixture"])
        let claudeHook = try #require(ClaudeHook.project(claudeData, event: "UserPromptSubmit", now: 100000))
        store.updateHooks([claudeHook], at: now)
        let claudeSession = try #require(store.sessions.first { $0.isClaude })
        let claudeView = SessionRow(session: claudeSession, showAlias: false, viewType: .normal, showStatus: false, isSynthetic: false, activate: {})
        #expect(claudeSession.canOpen(at: now, synthetic: false))
        #expect(claudeView.actionHint(at: now) == "Open this conversation in Claude.")
        #expect(!claudeSession.canOpen(at: time(30001), synthetic: false))
        #expect(claudeView.actionHint(at: time(30001)) == "Continue in the originating Claude Code session.")

        let geminiData = try JSONSerialization.data(withJSONObject: [
            "conversationId": chat, "modelName": "gemini-4-hydrogen-medium", "workspacePaths": ["/fixture"],
            "transcriptPath": "/Users/test/.gemini/antigravity-ide/brain/" + chat + "/.system_generated/logs/transcript.jsonl"
        ])
        let geminiHook = try #require(HookEvent.project(geminiData, event: "PreInvocation", workspace: "/fixture", home: "/Users/test", now: 100000))
        store.updateHooks([geminiHook], at: now)
        let geminiSession = try #require(store.sessions.first { $0.isGemini })
        let geminiView = SessionRow(session: geminiSession, showAlias: false, viewType: .normal, showStatus: false, isSynthetic: false, activate: {})
        #expect(geminiSession.canOpen(at: now, synthetic: false))
        #expect(geminiView.actionHint(at: now) == "Open this conversation in Antigravity IDE.")
        #expect(!geminiSession.canOpen(at: time(30001), synthetic: false))
        #expect(geminiView.actionHint(at: time(30001)) == "Continue in the originating Gemini session.")
    }

    @Test func appCommandsKeepSettingsAndQuitWithoutACloseShortcut() {
        var settingsOpened = 0
        let controller = PulseApplicationMenu { settingsOpened += 1 }
        let app = controller.menu.item(at: 0)!.submenu!
        let settings = app.item(at: 0)!, quit = app.items.last!
        #expect(settings.keyEquivalent == ",")
        #expect(settings.keyEquivalentModifierMask.contains(.command))
        app.performActionForItem(at: 0)
        #expect(settingsOpened == 1)
        #expect(quit.keyEquivalent == "q")
        #expect(quit.action == #selector(NSApplication.terminate(_:)))
        let close = controller.menu.item(at: 1)!.submenu!.item(at: 0)!
        #expect(close.keyEquivalent.isEmpty)
        #expect(close.action == #selector(NSWindow.performClose(_:)))
        let commandW = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: 0, windowNumber: 0, context: nil, characters: "w",
            charactersIgnoringModifiers: "w", isARepeat: false, keyCode: 13)!
        #expect(!controller.menu.performKeyEquivalent(with: commandW))
    }
}
