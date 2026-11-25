import AppKit
import PulseCore
import UserNotifications

@MainActor
final class PulseAppDelegate: NSObject, NSApplicationDelegate {
    let store = MonitorStore(synthetic: ProcessInfo.processInfo.arguments.contains("--preview"))
    private let preferences = DisplayPreferences()
    private var settings: SettingsWindowController?
    private var navigation: SessionNavigationController?
    private var applicationMenu: PulseApplicationMenu?
    private var driver: MonitorDriver?
    private var menuBar: MenuBarController?
    private var attention: NeedsYouNotifications?
    private var claudeTitleTask: Task<Void, Never>?
    private var configuring = false
    private var geminiSocket: HookSocket?
    private var observerProcess: Process?
    private let runtime = Bundle.main.url(forResource: "PulseRuntime", withExtension: nil)
    private let source = MonitoringSource.selected()
    private let admission: AppAdmission

    init(admission: AppAdmission = AppAdmission()) {
        self.admission = admission
        super.init()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        admission.start { startMonitoring() }
    }

    private func startMonitoring() {
        // Deliberately menu-bar-only; the app does not need a Dock icon or open window.
        NSApp.setActivationPolicy(.accessory)
        let attention = NeedsYouNotifications(store: store) { [weak self] in self?.menuBar?.presentFromNotification() }
        self.attention = attention
        if !store.isSynthetic { UNUserNotificationCenter.current().delegate = attention }
        let packaged = runtime != nil && !store.isSynthetic && source == .standalone
        let feed = packaged ? CoordinatorFeed(path: "/tmp/bamboo-pulse-\(getuid())/feed.sock") : CoordinatorFeed()
        if !store.isSynthetic {
            geminiSocket = HookSocket()
            store.setClaudeTitleAccess(UserDefaults.standard.bool(forKey: ClaudeTitleLookup.preferenceKey))
            claudeTitleTask = Task { [store] in
                while !Task.isCancelled {
                    await store.refreshClaudeTitles()
                    do { try await Task.sleep(for: .seconds(3)) } catch { return }
                }
            }
        }
        driver = MonitorDriver(store: store, feed: feed, onUpdate: { [weak self, weak attention] in
            var requests: [String] = []
            if let self, let socket = self.geminiSocket {
                requests = self.store.updateHooks(socket.drain(), at: .now)
            }
            attention?.update(hookRequests: requests)
        })
        let hookLookup: @MainActor (String) -> Session? = { [store] id in
            store.updateHooks([], at: .now)
            return store.sessions.first { $0.id == id }
        }
        let navigation = SessionNavigationController(lookup: { try await feed.chatThreadID(for: $0) },
            geminiLookup: hookLookup, claudeLookup: hookLookup)
        self.navigation = navigation
        settings = SettingsWindowController(store: store, preferences: preferences, attention: attention,
            manageSetup: runtime != nil && !store.isSynthetic ? { [weak self] in
                guard let self else { return }
                if self.source == .existing { self.manageExistingMonitoring() }
                else { Task { await self.configureMonitoring(manage: true) } }
            } : nil,
            usesExistingMonitoring: !store.isSynthetic && !packaged,
            manageGlobalGemini: store.isSynthetic ? nil : { [weak self] in self?.manageGlobalGemini() },
            manageGemini: store.isSynthetic ? nil : { [weak self] in self?.manageGemini() },
            manageClaude: store.isSynthetic ? nil : { [weak self] in self?.manageClaude() })
        menuBar = MenuBarController(store: store, preferences: preferences, navigation: navigation, attention: attention) { [weak self] in
            self?.settings?.present()
        }
        applicationMenu = PulseApplicationMenu { [weak self] in self?.settings?.present() }
        NSApp.mainMenu = applicationMenu?.menu
        driver?.start()
        if packaged { Task { await configureMonitoring() } }
        Task { @MainActor [weak attention] in await attention?.start() }
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(willSleep), name: NSWorkspace.willSleepNotification, object: nil)
        NSWorkspace.shared.notificationCenter.addObserver(self, selector: #selector(didWake), name: NSWorkspace.didWakeNotification, object: nil)
    }

    private func manageExistingMonitoring() {
        let alert = NSAlert()
        alert.messageText = "Using existing local monitoring"
        alert.informativeText = "Pulse reads the existing service. The service keeps its current configuration. You can choose Pulse setup for the next launch."
        alert.addButton(withTitle: "Done")
        alert.addButton(withTitle: "Use Pulse setup after restart")
        if alert.runModal() == .alertSecondButtonReturn {
            MonitoringSource.standalone.save()
        }
    }

    private func offerExistingMonitoring() async throws {
        let feed = CoordinatorFeed()
        let packet = try NowPacket.parse(await feed.read())
        let age = Date().timeIntervalSince1970 * 1000 - packet.timestampMS
        guard packet.monitoringAvailable, age >= 0, age < packet.validForMS else {
            throw FeedError.unavailable
        }
        let alert = NSAlert()
        alert.messageText = "Use existing local monitoring?"
        alert.informativeText = "A compatible local monitoring service is available. Pulse can read its session status and chat links. Its configuration stays under your control."
        alert.addButton(withTitle: "Use existing monitoring")
        alert.addButton(withTitle: "Cancel")
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        MonitoringSource.existing.save()
        let saved = NSAlert()
        saved.messageText = "Monitoring source saved"
        saved.informativeText = "Quit and reopen Bamboo Pulse to connect to existing monitoring."
        saved.addButton(withTitle: "OK")
        saved.runModal()
    }

    private func helper(_ operation: String, runtime: URL) -> Process {
        let process = Process()
        process.executableURL = runtime.appendingPathComponent("python/bin/python3")
        process.arguments = ["-I", "-S", "-B", "-c",
            "import os,runpy,sys; p=sys.argv[1]; sys.argv=sys.argv[1:]; sys.path.append(os.path.dirname(p)); runpy.run_path(p,run_name='__main__')",
            runtime.appendingPathComponent("status-service/setup.py").path, operation]
        process.environment = ["PATH": "/usr/bin:/bin", "HOME": NSHomeDirectory()]
        process.standardError = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice
        return process
    }

    private func result(_ operation: String, runtime: URL) async throws -> String {
        let process = helper(operation, runtime: runtime)
        return try await Task.detached {
            let output = Pipe()
            process.standardOutput = output
            try process.run()
            DispatchQueue.global().asyncAfter(deadline: .now() + 30) {
                if process.isRunning { process.terminate() }
            }
            let data = output.fileHandleForReading.readData(ofLength: 4096)
            process.waitUntilExit()
            guard process.terminationStatus == 0 else { return "SETUP_BLOCKED" }
            return (try JSONSerialization.jsonObject(with: data) as? [String: String])?["state"] ?? "SETUP_BLOCKED"
        }.value
    }

    private func configureMonitoring(manage: Bool = false) async {
        guard let runtime, !configuring else { return }
        configuring = true
        defer { configuring = false }
        do {
            var state = try await result("status", runtime: runtime)
            if manage && (state == "CONFIGURED" || state == "UPDATE_REQUIRED") {
                let running = observerProcess?.isRunning == true
                let alert = NSAlert()
                alert.messageText = running ? "Remove Codex monitoring?" : "Codex monitoring is stopped"
                let removal = "Removing monitoring deletes Pulse’s Codex hooks and shell startup block. Reopen Codex to finish disconnecting."
                alert.informativeText = running ? removal : "You can retry from here. " + removal
                let retry = state == "UPDATE_REQUIRED" ? "Review update…" : "Restart monitoring"
                alert.addButton(withTitle: running ? "Cancel" : retry)
                alert.addButton(withTitle: "Remove monitoring")
                if !running { alert.addButton(withTitle: "Cancel") }
                switch alert.runModal() {
                case .alertSecondButtonReturn:
                    guard try await result("remove", runtime: runtime) == "NOT_CONFIGURED" else {
                        throw NSError(domain: "PulseSetup", code: 3, userInfo: [NSLocalizedDescriptionKey: "Removal stopped. The monitoring configuration could not be verified."])
                    }
                    if let process = observerProcess {
                        process.terminationHandler = nil
                        if process.isRunning { process.terminate() }
                    }
                    observerProcess = nil
                    return
                case .alertFirstButtonReturn where !running: break
                default: return
                }
            }
            if state == "NOT_CONFIGURED" || state == "RECOVERY_REQUIRED" || state == "UPDATE_REQUIRED" {
                let alert = NSAlert()
                alert.messageText = state == "UPDATE_REQUIRED" ? "Update Codex monitoring" : "Set up Codex monitoring"
                alert.informativeText = "Pulse adds local activity hooks to Codex and a startup block to your shell profile. It reads chat titles and status on this Mac. Quit and reopen ChatGPT. In a local Codex chat, click the Hooks icon beside the message box and review the seven Bamboo Pulse commands. If you have a local project open, Settings → Hooks also lists them."
                alert.addButton(withTitle: "Enable monitoring")
                alert.addButton(withTitle: "Set up later")
                NSApp.activate()
                guard alert.runModal() == .alertFirstButtonReturn else { return }
                guard Bundle.main.bundleURL.standardizedFileURL.path == "/Applications/Bamboo Pulse.app" else {
                    throw NSError(domain: "PulseSetup", code: 1, userInfo: [NSLocalizedDescriptionKey: "Drag Bamboo Pulse to Applications, then reopen it to enable monitoring."])
                }
                state = try await result("install", runtime: runtime)
            }
            if state == "EXISTING_OBSERVER" {
                do {
                    try await offerExistingMonitoring()
                    return
                } catch {}
                throw NSError(domain: "PulseSetup", code: 4, userInfo: [NSLocalizedDescriptionKey: "Pulse found an existing observer or a folder from an earlier setup. Quit ChatGPT and Pulse, then try again. If this repeats, keep the existing files and contact support."])
            }
            guard state == "CONFIGURED" else {
                throw NSError(domain: "PulseSetup", code: 2, userInfo: [NSLocalizedDescriptionKey: "Setup could not verify the monitoring files. Check the installed app and existing Codex configuration before trying again."])
            }
            let process = helper("monitor", runtime: runtime)
            process.terminationHandler = { [weak self] child in
                Task { @MainActor in
                    guard self?.observerProcess === child else { return }
                    self?.observerProcess = nil
                    let alert = NSAlert()
                    alert.messageText = "Codex monitoring stopped"
                    alert.informativeText = "Open Pulse Settings and choose Manage monitoring to retry. If another observer is running, close it first."
                    alert.runModal()
                }
            }
            try process.run()
            observerProcess = process
        } catch {
            let alert = NSAlert(error: error)
            alert.runModal()
        }
    }

    private func manageGlobalGemini() {
        do {
            guard geminiSocket != nil, let binary = Bundle.main.executableURL else {
                throw NSError(domain: "Gemini", code: 1, userInfo: [NSLocalizedDescriptionKey: "Close other live copies of Pulse and reopen this one."])
            }
            let config = GeminiGlobalHooks(home: FileManager.default.homeDirectoryForCurrentUser, executable: binary)
            let installed = try config.isInstalled()
            let alert = NSAlert()
            alert.messageText = installed ? "Disable Gemini monitoring across projects?" : "Monitor Gemini across projects?"
            alert.informativeText = installed
                ? "Remove the global Pulse hooks for Antigravity IDE and Gemini CLI."
                : "Add hooks to your Antigravity and Gemini CLI user settings. Pulse receives local session activity and an IDE navigation target. Prompts and replies are discarded."
            alert.addButton(withTitle: installed ? "Disable" : "Enable")
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() == .alertFirstButtonReturn { try config.setEnabled(!installed) }
        } catch { NSAlert(error: error).runModal() }
    }

    private func manageClaude() {
        do {
            guard geminiSocket != nil, let binary = Bundle.main.executableURL else {
                throw NSError(domain: "Claude", code: 1, userInfo: [NSLocalizedDescriptionKey: "Close other live copies of Pulse and reopen this one."])
            }
            let config = ClaudeCodeHooks(home: FileManager.default.homeDirectoryForCurrentUser, executable: binary)
            let installed = try config.isInstalled()
            let alert = NSAlert()
            alert.messageText = installed ? "Disable Claude Code monitoring?" : "Monitor Claude Code?"
            alert.informativeText = installed
                ? "Remove the Pulse hooks from " + config.settings.path + ". Sessions already running keep them until restarted."
                : "Pulse adds hooks to " + config.settings.path + " for every project. Each hook sends Pulse a hashed session ID, a local Claude navigation target, the session state, the project folder name and the session title when available. Automatic title lookup has a separate opt-in in Settings. Start new Claude Code sessions, then review the hooks with /hooks. Keep Pulse at its current location."
            alert.addButton(withTitle: installed ? "Disable" : "Enable")
            alert.addButton(withTitle: "Cancel")
            if alert.runModal() == .alertFirstButtonReturn { try config.setEnabled(!installed) }
        } catch { NSAlert(error: error).runModal() }
    }

    private func manageGemini() {
        guard geminiSocket != nil, let binary = Bundle.main.executableURL else {
            let alert = NSAlert()
            alert.messageText = "Gemini observer unavailable"
            alert.informativeText = "Close any other live copy of Pulse and reopen this one."
            alert.runModal()
            return
        }
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Select workspace"
        panel.message = "Choose the Antigravity IDE workspace whose Gemini turns you want to monitor."
        guard panel.runModal() == .OK, let workspace = panel.url else { return }
        do {
            let config = try GeminiWorkspaceHooks(workspace: workspace, executable: binary)
            let action = NSAlert()
            switch try config.status() {
            case .available:
                action.messageText = "Enable Gemini monitoring for " + workspace.lastPathComponent + "?"
                action.informativeText = "Pulse will create .agents/hooks.json here. Hooks send a local chat identifier and activity state to Pulse. Prompts and replies are discarded. Keep Pulse at its current location."
                action.addButton(withTitle: "Enable")
                action.addButton(withTitle: "Cancel")
                if action.runModal() == .alertFirstButtonReturn { try config.install() }
            case .installed:
                action.messageText = "Remove this workspace’s Pulse hooks?"
                action.informativeText = "Pulse created this hooks file and verified its contents."
                action.addButton(withTitle: "Cancel")
                action.addButton(withTitle: "Remove")
                if action.runModal() == .alertSecondButtonReturn { try config.remove() }
            case .occupied:
                action.messageText = "This workspace has an existing hooks file"
                action.informativeText = "You can copy the Pulse hook group and merge it into .agents/hooks.json yourself. Remove just that group to disconnect."
                action.addButton(withTitle: "Done")
                action.addButton(withTitle: "Copy hook JSON")
                if action.runModal() == .alertSecondButtonReturn {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(String(decoding: config.contents, as: UTF8.self), forType: .string)
                }
            }
        } catch { NSAlert(error: error).runModal() }
    }

    @objc private func willSleep() {
        driver?.stop()
        geminiSocket = nil
        store.resetHooks()
    }
    @objc private func didWake() {
        if !store.isSynthetic { geminiSocket = HookSocket() }
        driver?.start()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        Task { @MainActor [weak attention] in await attention?.refreshAuthorization() }
    }

    func applicationWillTerminate(_ notification: Notification) {
        claudeTitleTask?.cancel()
        driver?.stop()
        observerProcess?.terminationHandler = nil
        if observerProcess?.isRunning == true { observerProcess?.terminate() }
        attention?.stop()
        menuBar?.stop()
        NSWorkspace.shared.notificationCenter.removeObserver(self)
    }
}
