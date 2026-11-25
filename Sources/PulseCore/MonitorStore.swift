import Foundation
import Observation

@MainActor @Observable
public final class MonitorStore {
    private var codexSessions: [Session] = []
    private var geminiSessions: [Session] = []
    @ObservationIgnored private var geminiEvents: [String: HookEvent] = [:]
    @ObservationIgnored private var latestGeminiClock: MonitorTime?
    @ObservationIgnored private var nextGeminiChange = Double.infinity
    @ObservationIgnored private var endedClaude = Set<String>()
    private let geminiTitles: GeminiTitles
    @ObservationIgnored private let claudeReader: ClaudeTitleReader
    @ObservationIgnored private var automaticTitles = [String: ClaudeTitleLookup.Snapshot]()
    @ObservationIgnored private var titleRead: Task<[String: ClaudeTitleLookup.Snapshot], Never>?
    @ObservationIgnored private var titleEpoch: UInt64 = 0
    public private(set) var readsClaudeTitles = false

    public func setClaudeTitleAccess(_ enabled: Bool, at time: MonitorTime = .now) {
        guard !isSynthetic, readsClaudeTitles != enabled else { return }
        readsClaudeTitles = enabled
        titleEpoch += 1
        if !enabled {
            titleRead?.cancel()
            titleRead = nil
            for key in Array(geminiEvents.keys) { geminiEvents[key]?.claudeTranscriptPath = nil }
            automaticTitles.removeAll()
            nextGeminiChange = 0
            updateHooks([], at: time)
        }
    }

    public func refreshClaudeTitles(clock: () -> MonitorTime = { .now }) async {
        guard readsClaudeTitles, titleRead == nil else { return }
        let epoch = titleEpoch
        let paths = Set(geminiEvents.values.compactMap(\.claudeTranscriptPath))
        guard !paths.isEmpty else { return }
        let read = Task { [claudeReader, automaticTitles] in await claudeReader.read(paths, cached: automaticTitles) }
        titleRead = read
        let result = await read.value
        guard titleEpoch == epoch else { return }
        titleRead = nil
        guard !Task.isCancelled, readsClaudeTitles else { return }
        let active = Set(geminiEvents.values.compactMap(\.claudeTranscriptPath))
        let titles = result.filter { active.contains($0.key) }
        if titles != automaticTitles {
            automaticTitles = titles
            nextGeminiChange = 0
            updateHooks([], at: clock())
        }
    }
    public var sessions: [Session] { codexSessions + geminiSessions }
    /// Hook-observed rows (Gemini and Claude Code) are independent of the Codex feed's health.
    public var hookSessions: [Session] { geminiSessions }

    /// Hook rows stay listed this long after their last observation.
    public static let hookRetentionMS = 120000.0
    /// Claude rows are retained longer, so a held Needs you or Turn ended stays visible.
    public static let claudeRetentionMS = 600000.0
    /// Working (and every Gemini state) becomes Unknown after this long without evidence.
    public static let hookFreshMS = 30000.0

    private static func retention(_ event: HookEvent) -> Double {
        event.isClaude ? claudeRetentionMS : hookRetentionMS
    }

    /// Claude cannot leave Needs you or Turn ended without a new hook event, so those
    /// states hold until superseded (or retention ends). Working still expires.
    private static func freshWindow(_ event: HookEvent) -> Double {
        event.isClaude && [.needsAttention, .turnEnded].contains(event.state) ? claudeRetentionMS : hookFreshMS
    }

    @discardableResult public func updateHooks(_ incoming: [HookEvent], at time: MonitorTime) -> [String] {
        guard !isSynthetic else { return [] }
        if let previous = latestGeminiClock, time.wallMS < previous.wallMS ||
            abs((time.wallMS - previous.wallMS) - (time.continuousMS - previous.continuousMS)) > 2500 {
            resetHooks()
        }
        latestGeminiClock = time
        guard !incoming.isEmpty || time.wallMS >= nextGeminiChange else { return [] }
        var requests = Set<String>()
        geminiEvents = geminiEvents.filter { (0..<Self.retention($0.value)).contains(time.wallMS - $0.value.observed) }
        endedClaude.formIntersection(geminiEvents.keys)
        for var event in incoming {
            let age = time.wallMS - event.observed
            let previous = geminiEvents[event.id]
            guard event.valid, (0..<2500).contains(age),
                  event.observed > 0, event.observed >= (previous?.observed ?? 0),
                  previous != nil || geminiEvents.count < 128 else { continue }
            if !readsClaudeTitles { event.claudeTranscriptPath = nil }
            if let previous, event.observed == previous.observed {
                // Equal-time observations cannot resolve conflicting states or destinations.
                if event.state != previous.state || event.destination != previous.destination
                    || event.claudeDestination != previous.claudeDestination {
                    let sharedTranscript = event.claudeTranscriptPath == previous.claudeTranscriptPath
                        ? event.claudeTranscriptPath : nil
                    geminiEvents[event.id] = HookEvent(id: event.id, state: .unknown, observed: event.observed,
                                                       project: event.project ?? previous.project,
                                                       title: previous.title ?? event.title,
                                                       claudeTranscriptPath: sharedTranscript)
                    endedClaude.remove(event.id)
                } else if (previous.title == nil && event.title != nil)
                    || (previous.claudeTranscriptPath == nil && event.claudeTranscriptPath != nil)
                    || (previous.claudeDestination == nil && event.claudeDestination != nil) {
                    var merged = previous
                    merged.title = event.title ?? previous.title
                    merged.claudeTranscriptPath = readsClaudeTitles
                        ? (event.claudeTranscriptPath ?? previous.claudeTranscriptPath) : nil
                    merged.claudeDestination = event.claudeDestination ?? previous.claudeDestination
                    geminiEvents[event.id] = merged
                }
                continue
            }
            // Tool and status hooks can omit metadata carried by an earlier hook.
            if event.isClaude && event.state != .unknown {
                event.title = event.title ?? previous?.title
                if readsClaudeTitles {
                    event.claudeTranscriptPath = event.claudeTranscriptPath ?? previous?.claudeTranscriptPath
                }
                event.claudeDestination = event.claudeDestination ?? previous?.claudeDestination
            }
            if event.state != .unknown || previous != nil {
                if event.state == .needsAttention {
                    requests.insert(Self.rowID(event))
                }
                geminiEvents[event.id] = event
                // A Claude session end is a tombstone: the row disappears until newer evidence.
                if event.isClaude && event.state == .unknown { endedClaude.insert(event.id) }
                else { endedClaude.remove(event.id) }
            }
        }
        if !automaticTitles.isEmpty {
            let active = Set(geminiEvents.values.compactMap(\.claudeTranscriptPath))
            automaticTitles = automaticTitles.filter { active.contains($0.key) }
        }
        nextGeminiChange = .infinity
        let titles = geminiTitles.lookup(geminiEvents.values.compactMap(\.destination))
        let rows = geminiEvents.values.sorted { $0.id < $1.id }.compactMap { event -> Session? in
            let age = time.wallMS - event.observed
            nextGeminiChange = min(nextGeminiChange, event.observed + Self.retention(event))
            guard !endedClaude.contains(event.id) else { return nil }
            let cli = event.id.hasPrefix("cli-")
            let digest = cli ? event.id.dropFirst(4) : event.isClaude ? event.id.dropFirst(7) : event.id[...]
            let alias = String(digest.prefix(8))
            let window = Self.freshWindow(event)
            let fresh = age < window && event.state != .unknown
            if fresh { nextGeminiChange = min(nextGeminiChange, event.observed + window) }
            let timing = fresh ? StatusTiming(startedContinuousMS: time.continuousMS - age,
                                              validUntilContinuousMS: time.continuousMS - age + window,
                                              isLowerBound: false) : nil
            let name: String
            if event.isClaude {
                name = event.title ?? event.claudeTranscriptPath.flatMap { automaticTitles[$0]?.title }
                    ?? event.project.map { "Claude · " + $0 } ?? "Claude Code " + alias
            } else { name = event.destination.flatMap { titles[$0.conversationID] } ?? ((cli ? "Gemini CLI " : "Gemini chat ") + alias) }
            return Session(id: Self.rowID(event), alias: alias, name: name,
                           state: fresh ? event.state : .unknown, ageMS: age,
                           remainingMS: max(0, window - age), statusTiming: timing,
                           observationContinuity: (cli || event.isClaude) && fresh ? event.observed.bitPattern : nil,
                           geminiDestination: fresh ? event.destination : nil,
                           claudeDestination: fresh ? event.claudeDestination : nil)
        }
        if rows != geminiSessions { geminiSessions = rows }
        return rows.filter { requests.contains($0.id) && $0.state == .needsAttention }.map(\.id)
    }

    private static func rowID(_ event: HookEvent) -> String {
        event.isClaude ? "claude:" + event.id.dropFirst(7) : "gemini:" + event.id
    }

    public func resetHooks() {
        titleRead?.cancel()
        titleRead = nil
        titleEpoch += 1
        automaticTitles.removeAll()
        geminiEvents.removeAll()
        endedClaude.removeAll()
        geminiSessions = []
        latestGeminiClock = nil
        nextGeminiChange = .infinity
    }
    public private(set) var health: FeedHealth
    public let isSynthetic: Bool
    public private(set) var epoch: UInt64 = 0
    @ObservationIgnored private var packet: NowPacket?
    @ObservationIgnored private var generation: String?
    @ObservationIgnored private var sequence: Double = 0
    @ObservationIgnored private var timestampFloor: Double = 0
    @ObservationIgnored private var retired = Set<String>()
    @ObservationIgnored private var receipt: MonitorTime?
    @ObservationIgnored private var lastTime: MonitorTime?
    @ObservationIgnored private var ageFloor: Double = 0
    @ObservationIgnored private var continuitySequence: UInt64 = 0

    public init(synthetic: Bool = false, geminiTitleDatabase: URL? = nil,
                claudeProjects: URL = ClaudeTitleLookup.projects) {
        claudeReader = ClaudeTitleReader(projects: claudeProjects)
        geminiTitles = GeminiTitles(database: geminiTitleDatabase ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity/conversation_summaries.db"))
        isSynthetic = synthetic
        health = synthetic ? .synthetic : .connecting
        if synthetic {
            codexSessions = [
                Session(id: "sample-1", alias: "CX1", name: "Configuration", state: .needsAttention, ageMS: 0, remainingMS: 0),
                Session(id: "sample-2", alias: "CX2", name: "Build", state: .working, ageMS: 0, remainingMS: 0),
                Session(id: "sample-3", alias: "CX3", name: "Documentation", state: .turnEnded, ageMS: 0, remainingMS: 0),
                Session(id: "sample-4", alias: "CX4", name: "Review", state: .unknown, ageMS: 0, remainingMS: 0),
                Session(id: "claude:sample-5", alias: "CL1", name: "Review offline sync", state: .working, ageMS: 0, remainingMS: 0),
            ]
        }
    }

    public var attentionCount: Int { sessions.filter { $0.state == .needsAttention }.count }
    public var observationGeneration: String? { generation }
    public var workingCount: Int { sessions.filter { $0.state == .working }.count }
    public var summary: String {
        if health != .monitoring && health != .synthetic {
            // Keep the Codex outage visible next to independently observed hook rows.
            guard !hookSessions.isEmpty else { return "Status unknown" }
            let attention = hookSessions.filter { $0.state == .needsAttention }.count
            let working = hookSessions.filter { $0.state == .working }.count
            return "\(attention) needs you · \(working) working · Codex status unknown"
        }
        if sessions.isEmpty { return "No sessions observed" }
        return "\(attentionCount) needs you · \(workingCount) working"
    }

    /// A lifecycle boundary retires in-flight responses without resetting ordering floors.
    @discardableResult public func beginEpoch() -> UInt64 {
        precondition(epoch < .max, "Monitor lifecycle exhausted")
        epoch += 1
        if !isSynthetic { fail(.unavailable) }
        return epoch
    }

    public func receive(_ data: Data, at time: MonitorTime, epoch expected: UInt64) {
        guard !isSynthetic, epoch == expected else { return }
        do {
            let next = try NowPacket.parse(data)
            guard validClock(time), next.timestampMS <= time.wallMS,
                  time.wallMS - next.timestampMS < next.validForMS else { throw FeedError.stale }
            guard !retired.contains(next.generation), next.timestampMS >= timestampFloor,
                  next.generation != generation || next.sequence > sequence else { throw FeedError.outOfOrder }
            // Retire an expired prior lease even if its regular expiry tick was delayed.
            refresh(at: time)
            if let old = generation, old != next.generation {
                guard retired.count < 32 else { throw FeedError.outOfOrder }
                retired.insert(old)
                codexSessions = codexSessions.map { row in
                    var baseline = row
                    baseline.statusTiming = nil
                    baseline.observationContinuity = nil
                    return baseline
                }
            }
            generation = next.generation
            sequence = next.sequence
            timestampFloor = next.timestampMS
            packet = next
            receipt = time
            lastTime = time
            ageFloor = time.wallMS - next.timestampMS
            if next.monitoringAvailable {
                health = .monitoring
                refresh(at: time)
            } else {
                codexSessions = []
                fail(.unavailable)
            }
        } catch FeedError.stale { fail(.stale) }
        catch { fail(.invalid) }
    }

    public func fail(_ reason: FeedHealth, epoch expected: UInt64? = nil) {
        guard !isSynthetic, expected == nil || expected == epoch else { return }
        health = reason
        packet = nil
        receipt = nil
        codexSessions = codexSessions.map { $0.displaying(.unknown) }
    }

    public func refresh(at time: MonitorTime) {
        guard !isSynthetic, let source = packet, let receipt else { return }
        guard validClock(time) else { fail(.stale); return }
        lastTime = time
        ageFloor = max(ageFloor, time.wallMS - source.timestampMS,
                       time.continuousMS - receipt.continuousMS + receipt.wallMS - source.timestampMS)
        guard ageFloor < source.validForMS else { fail(.stale); return }
        let previous = Dictionary(uniqueKeysWithValues: codexSessions.map { ($0.id, $0) })
        codexSessions = source.sessions.map { row in
            var displayed = row.displaying(ageFloor < row.remainingMS ? row.state : .unknown)
            guard displayed.state != .unknown else { return displayed }
            let prior = previous[row.id]
            displayed.observationContinuity = prior?.observationContinuity ?? nextContinuity()
            let continuing = prior?.state == displayed.state ? prior?.statusTiming : nil
            displayed.statusTiming = StatusTiming(
                startedContinuousMS: continuing?.startedContinuousMS ?? time.continuousMS,
                validUntilContinuousMS: time.continuousMS + min(source.validForMS, row.remainingMS) - ageFloor,
                isLowerBound: continuing?.isLowerBound ?? (prior?.statusTiming == nil))
            return displayed
        }
    }

    private func nextContinuity() -> UInt64 {
        precondition(continuitySequence < .max, "Observation continuity exhausted")
        continuitySequence += 1
        return continuitySequence
    }

    private func validClock(_ time: MonitorTime) -> Bool {
        guard time.wallMS.isFinite, time.continuousMS.isFinite else { return false }
        guard let previous = lastTime else { return true }
        return time.wallMS >= previous.wallMS && time.continuousMS >= previous.continuousMS
    }
}
