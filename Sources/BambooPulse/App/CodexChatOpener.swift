import AppKit

@MainActor
enum CodexChatOpener {
    static func open(_ link: CodexChatLink, completion: @escaping @MainActor (String?) -> Void) {
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.openai.codex") else {
            completion("Codex is not installed or registered on this Mac. Open Codex once, then try again.")
            return
        }
        NSWorkspace.shared.open([link.url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            let message = error?.localizedDescription
            Task { @MainActor in completion(message) }
        }
    }
}

@MainActor
enum AntigravityChatOpener {
    static func open(_ url: URL, completion: @escaping @MainActor (String?) -> Void) {
        guard url.scheme == "antigravity-ide", url.host == "google.google-antigravity",
              url.path == "/open-conversation",
              let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.google.antigravity-ide") else {
            completion("Antigravity IDE is not installed or registered on this Mac. Open it once, then try again.")
            return
        }
        NSWorkspace.shared.open([url], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            let message = error?.localizedDescription
            Task { @MainActor in completion(message) }
        }
    }
}

@MainActor
enum ClaudeChatOpener {
    static func validatedURL(_ url: URL) -> URL? {
        guard url.scheme == "claude", url.host == "resume", url.path.isEmpty,
              url.user == nil, url.password == nil, url.port == nil, url.fragment == nil,
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let items = components.queryItems, items.count == 1,
              items[0].name == "session", let value = items[0].value,
              value.count == 36, let uuid = UUID(uuidString: value),
              uuid.uuidString.lowercased() == value,
              url.absoluteString == "claude://resume?session=" + value else { return nil }
        return url
    }

    static func open(_ url: URL, completion: @escaping @MainActor (String?) -> Void) {
        guard let valid = validatedURL(url) else {
            completion("Pulse couldn’t confirm which Claude conversation to open. Try again after the session updates.")
            return
        }
        guard let app = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.anthropic.claudefordesktop") else {
            completion("Claude is not installed or registered on this Mac. Open Claude once, then try again.")
            return
        }
        NSWorkspace.shared.open([valid], withApplicationAt: app, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            let message = error?.localizedDescription
            Task { @MainActor in completion(message) }
        }
    }
}
