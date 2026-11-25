import AppKit
import PulseCore

@main
struct BambooPulseApp {
    private static func hookInput(limit: Int = 131072) throws -> Data {
        var data = Data()
        while data.count <= limit,
              let part = try FileHandle.standardInput.read(upToCount: min(8192, limit + 1 - data.count)),
              !part.isEmpty { data.append(part) }
        return data
    }

    /// Reads the whole frame so Claude Code never sees a broken pipe; keeps at most `limit + 1` bytes.
    private static func drainedHookInput(limit: Int) -> Data? {
        var data = Data()
        while let part = try? FileHandle.standardInput.read(upToCount: 65536), !part.isEmpty {
            if data.count <= limit { data.append(part.prefix(limit + 1 - data.count)) }
        }
        return data.count <= limit ? data : nil
    }

    @MainActor static func main() {
        if CommandLine.arguments.dropFirst().first == "--claude-hook" {
            // Print nothing and always exit 0: UserPromptSubmit stdout becomes model
            // context, and some exit codes block tools or prompts.
            let args = CommandLine.arguments
            if args.count == 3, let data = drainedHookInput(limit: ClaudeHook.frameLimit),
               let event = ClaudeHook.project(data, event: args[2], now: Date().timeIntervalSince1970 * 1000,
                    titleProjects: UserDefaults.standard.bool(forKey: ClaudeTitleLookup.preferenceKey) ? ClaudeTitleLookup.projects : nil) {
                HookSocket.send(event)
            }
            return
        }
        if CommandLine.arguments.dropFirst().first == "--gemini-cli-hook" {
            let args = CommandLine.arguments
            if args.count == 3, let data = try? hookInput(limit: HookEvent.cliFrameLimit),
               let event = HookEvent.projectCLI(data, event: args[2],
                                                    now: Date().timeIntervalSince1970 * 1000) {
                HookSocket.send(event)
            }
            print("{}")
            return
        }
        if CommandLine.arguments.dropFirst().first == "--gemini-hook" {
            let args = CommandLine.arguments
            if args.count == 3 || args.count == 4,
               let data = try? hookInput(),
               let event = HookEvent.project(data, event: args[2], workspace: args.count == 4 ? args[3] : nil, home: NSHomeDirectory(),
                                              now: Date().timeIntervalSince1970 * 1000) {
                HookSocket.send(event)
            }
            print("{}")
            return
        }
        let application = NSApplication.shared
        let delegate = PulseAppDelegate()
        application.delegate = delegate
        withExtendedLifetime(delegate) { application.run() }
    }
}
