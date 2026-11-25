import AppKit
import PulseCore

@MainActor
final class SessionNavigationController {
    typealias OpenHandler = @MainActor (CodexChatLink, @escaping @MainActor (String?) -> Void) -> Void
    typealias GeminiOpenHandler = @MainActor (URL, @escaping @MainActor (String?) -> Void) -> Void
    typealias ClaudeOpenHandler = @MainActor (URL, @escaping @MainActor (String?) -> Void) -> Void
    typealias LookupHandler = @MainActor (String) async throws -> String?
    private let lookup: LookupHandler
    private let opener: OpenHandler
    private let geminiLookup: (String) -> Session?
    private let geminiOpener: GeminiOpenHandler
    private let claudeLookup: (String) -> Session?
    private let claudeOpener: ClaudeOpenHandler
    private let clock: () -> MonitorTime
    private var opening = false

    init(lookup: @escaping LookupHandler = { try await CoordinatorFeed().chatThreadID(for: $0) },
         opener: @escaping OpenHandler = CodexChatOpener.open,
         geminiLookup: @escaping (String) -> Session? = { _ in nil },
         geminiOpener: @escaping GeminiOpenHandler = AntigravityChatOpener.open,
         claudeLookup: @escaping (String) -> Session? = { _ in nil },
         claudeOpener: @escaping ClaudeOpenHandler = ClaudeChatOpener.open,
         clock: @escaping () -> MonitorTime = { .now }) {
        self.lookup = lookup
        self.opener = opener
        self.geminiOpener = geminiOpener
        self.geminiLookup = geminiLookup
        self.claudeLookup = claudeLookup
        self.claudeOpener = claudeOpener
        self.clock = clock
    }

    func activate(_ session: Session, synthetic: Bool) {
        guard session.canOpen(at: clock(), synthetic: synthetic) else { return }
        if session.isClaude {
            _ = openClaude(session, synthetic: synthetic)
            return
        }
        if session.isGemini {
            _ = openGemini(session, synthetic: synthetic)
            return
        }
        Task { [weak self] in
            do { try await self?.openChat(for: session.id, synthetic: synthetic) }
            catch { self?.presentError(error is SessionLinkError ? error.localizedDescription : SessionLinkError.unavailable.localizedDescription) }
        }
    }

    @discardableResult
    func openClaude(_ session: Session, synthetic: Bool) -> Bool {
        guard !synthetic, !opening, let current = claudeLookup(session.id), current.id == session.id,
              let url = current.claudeURL(at: clock()) else { return false }
        opening = true
        claudeOpener(url) { [weak self] message in
            self?.opening = false
            if let message { self?.presentError(message, provider: "Claude") }
        }
        return true
    }

    @discardableResult
    func openGemini(_ session: Session, synthetic: Bool) -> Bool {
        guard !synthetic, !opening, let current = geminiLookup(session.id), current.id == session.id,
              let url = current.geminiURL(at: clock()) else { return false }
        opening = true
        geminiOpener(url) { [weak self] message in
            self?.opening = false
            if let message { self?.presentError(message, provider: "Antigravity") }
        }
        return true
    }

    @discardableResult
    func openChat(for sessionID: String, synthetic: Bool) async throws -> Bool {
        guard !synthetic, !opening else { return false }
        opening = true
        do {
            guard let threadID = try await lookup(sessionID) else { throw SessionLinkError.unavailable }
            try Task.checkCancellation()
            guard let link = CodexChatLink("codex://threads/" + threadID), link.sessionID == sessionID
            else { throw SessionLinkError.invalidTarget }
            opener(link) { [weak self] message in
                self?.opening = false
                if let message { self?.presentError(message) }
            }
            return true
        } catch {
            opening = false
            if case FeedError.unsupportedMethod = error { throw SessionLinkError.unsupported }
            throw error
        }
    }

    private func presentError(_ message: String, provider: String = "Codex") {
        NSApp.activate()
        let alert = NSAlert()
        alert.messageText = "Could not open " + provider + " conversation"
        alert.informativeText = message
        alert.addButton(withTitle: "OK")
        alert.runModal()
    }
}
