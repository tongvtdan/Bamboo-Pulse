import Foundation

/// Reduces a Claude Code command-hook payload to a pseudonymous session, an observed
/// state, a folder name and an optional session title. When title lookup is enabled,
/// the hook can also pass the path for this specific session. It never opens the file.
public enum ClaudeHook {
    /// UserPromptSubmit and PostToolUse frames can carry large prompts and tool output.
    public static let frameLimit = 2 * 1024 * 1024

    /// Events Pulse registers, with the matcher written to settings.json.
    public static let events: [(event: String, matcher: String?)] = [
        ("UserPromptSubmit", nil), ("PreToolUse", "*"), ("PostToolUse", "*"),
        ("Notification", "permission_prompt|idle_prompt"), ("Stop", nil), ("SessionEnd", nil),
    ]

    /// `now` is the hook process's clock; Claude Code payloads carry no timestamp.
    public static func project(_ data: Data, event: String, now: Double, titleProjects: URL? = nil) -> HookEvent? {
        guard now.isFinite, now > 0,
              let object = try? StrictJSON.object(data, byteLimit: frameLimit) as? [String: Any],
              object["hook_event_name"] as? String == event,
              let session = object["session_id"] as? String,
              let uuid = UUID(uuidString: session), uuid.uuidString.lowercased() == session.lowercased(),
              let cwd = object["cwd"] as? String, cwd.hasPrefix("/"), cwd.utf8.count <= 4096 else { return nil }
        let state: SessionState
        switch event {
        case "UserPromptSubmit", "PostToolUse": state = .working
        case "PreToolUse":
            guard let tool = object["tool_name"] as? String else { return nil }
            // Claude is asking the user a question and cannot continue without an answer.
            state = tool == "AskUserQuestion" ? .needsAttention : .working
        case "Notification":
            switch object["notification_type"] as? String {
            case "permission_prompt": state = .needsAttention
            case "idle_prompt": state = .turnEnded
            default: return nil
            }
        case "Stop": state = .turnEnded
        // The store removes a row whose latest Claude evidence is Unknown.
        case "SessionEnd": state = .unknown
        default: return nil
        }
        let name = URL(fileURLWithPath: cwd).standardizedFileURL.lastPathComponent
        var transcript: String?
        if state != .unknown, let titleProjects, let path = object["transcript_path"] as? String,
           ClaudeTitleLookup.session(in: path) == uuid,
           ClaudeTitleLookup.projectDirectory(for: path, under: titleProjects) != nil {
            transcript = path
        }
        let title = (object["session_title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let claudeDestination = state == .unknown ? nil : ClaudeDestination(sessionID: uuid.uuidString.lowercased())
        return HookEvent(id: ClaudeTitleLookup.hookID(uuid), state: state, observed: now,
                         project: HookEvent.displayableProject(name) ? name : nil,
                         title: title.flatMap { HookEvent.displayableTitle($0) ? $0 : nil },
                         claudeTranscriptPath: transcript, claudeDestination: claudeDestination)
    }
}
