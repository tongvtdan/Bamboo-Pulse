import Foundation

public struct Session: Identifiable, Sendable, Equatable {
    public let id: String
    public let alias: String
    public let name: String?
    public let state: SessionState
    public let ageMS: Double
    public let remainingMS: Double
    public internal(set) var statusTiming: StatusTiming? = nil
    /// App-local observation continuity; never a provider or authorization identity.
    public internal(set) var observationContinuity: UInt64? = nil

    public internal(set) var geminiDestination: GeminiDestination? = nil

    public internal(set) var claudeDestination: ClaudeDestination? = nil

    public func geminiURL(at time: MonitorTime) -> URL? {
        guard isGemini, [.working, .turnEnded].contains(state),
              let destination = geminiDestination, destination.sessionID == id,
              let timing = statusTiming, time.continuousMS.isFinite,
              time.continuousMS >= timing.startedContinuousMS,
              time.continuousMS < timing.validUntilContinuousMS else { return nil }
        return destination.url
    }

    public func claudeURL(at time: MonitorTime) -> URL? {
        guard isClaude, [.working, .needsAttention, .turnEnded].contains(state),
              let destination = claudeDestination, destination.rowID == id,
              let timing = statusTiming, time.continuousMS.isFinite,
              time.continuousMS >= timing.startedContinuousMS,
              time.continuousMS < timing.validUntilContinuousMS else { return nil }
        return destination.url
    }

    public var title: String { name ?? "Name unavailable" }
    public enum Provider: Sendable { case codex, gemini, claude }

    public var source: Provider {
        id.hasPrefix("gemini:") ? .gemini : id.hasPrefix("claude:") ? .claude : .codex
    }
    public var isGemini: Bool { source == .gemini }
    public var isClaude: Bool { source == .claude }
    /// Observed through local hooks rather than the Codex feed; independent of feed health.
    public var isHookObserved: Bool { source != .codex }
    public var provider: String {
        switch source {
        case .codex: "Codex"
        case .gemini: "Gemini"
        case .claude: "Claude"
        }
    }

    public func displaying(_ state: SessionState) -> Session {
        Session(id: id, alias: alias, name: name, state: state, ageMS: ageMS, remainingMS: remainingMS,
                statusTiming: state == self.state && state != .unknown ? statusTiming : nil,
                observationContinuity: state != .unknown ? observationContinuity : nil,
                geminiDestination: state != .unknown ? geminiDestination : nil,
                claudeDestination: state != .unknown ? claudeDestination : nil)
    }
}

/// App-observed continuity, separate from source event age and validity.
public struct StatusTiming: Sendable, Equatable {
    public let startedContinuousMS: Double
    public let validUntilContinuousMS: Double
    public let isLowerBound: Bool

    public func label(at time: MonitorTime) -> String? {
        guard time.continuousMS.isFinite, time.continuousMS >= startedContinuousMS,
              time.continuousMS < validUntilContinuousMS else { return nil }
        let seconds = Int(min((time.continuousMS - startedContinuousMS) / 1000, Double(Int.max / 1000)))
        let duration: String
        if seconds < 60 { duration = "\(seconds)s" }
        else if seconds < 3600 { duration = "\(seconds / 60)m\(String(format: "%02d", seconds % 60))s" }
        else { duration = "\(seconds / 3600)h\(String(format: "%02d", seconds / 60 % 60))m" }
        return (isLowerBound ? "≥" : "") + duration
    }
}
