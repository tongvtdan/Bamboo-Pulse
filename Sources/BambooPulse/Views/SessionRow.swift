import SwiftUI
import PulseCore

extension Session {
    func canOpen(at time: MonitorTime, synthetic: Bool) -> Bool {
        guard !synthetic else { return false }
        switch source {
        case .codex:
            guard state != .unknown, let timing = statusTiming else { return false }
            return time.continuousMS >= timing.startedContinuousMS && time.continuousMS < timing.validUntilContinuousMS
        case .gemini: return geminiURL(at: time) != nil
        case .claude: return claudeURL(at: time) != nil
        }
    }
}

struct SessionRow: View {
    let session: Session
    let showAlias: Bool
    let viewType: PopoverViewType
    let showStatus: Bool
    let isSynthetic: Bool
    var isFocused: Bool = false
    let activate: () -> Void
    @State private var isVisible = false

    var body: some View {
        TimelineView(.animation(minimumInterval: 1, paused: !isVisible || !showStatus || session.statusTiming == nil)) { _ in
            row(at: .now)
        }
        .background(BambooMotionVisibility { isVisible = $0 })
    }

    private func row(at time: MonitorTime) -> some View {
        Group {
            if session.canOpen(at: time, synthetic: isSynthetic) {
                Button {
                    if session.canOpen(at: .now, synthetic: isSynthetic) { activate() }
                } label: {
                    content(at: time)
                        .contentShape(Rectangle())
                        .background(isFocused ? Color.accentColor.opacity(0.12) : .clear, in: RoundedRectangle(cornerRadius: 6))
                        .overlay { RoundedRectangle(cornerRadius: 6).strokeBorder(isFocused ? Color.accentColor : .clear, lineWidth: 1.5) }
                }
                .buttonStyle(.plain)
                .focusable(false)
                .accessibilityAddTraits(isFocused ? .isSelected : [])
            } else {
                content(at: time).accessibilityElement(children: .combine)
            }
        }
        .help("\(session.title) · \(session.provider) · \(session.alias) · \(session.state.label). \(timingHint(at: time))\(actionHint(at: time))")
    }

    func actionHint(at time: MonitorTime) -> String {
        if isSynthetic { return "Sample session. Opening a real chat is unavailable." }
        let available = session.canOpen(at: time, synthetic: isSynthetic)
        switch session.source {
        case .claude: return available ? "Open this conversation in Claude." : "Continue in the originating Claude Code session."
        case .gemini: return available ? "Open this conversation in Antigravity IDE." : "Continue in the originating Gemini session."
        case .codex: return available ? "Open this chat in Codex" : "Waiting for a fresh Codex update."
        }
    }

    func subtitle(at time: MonitorTime) -> String {
        metadata + statusSuffix(at: time)
    }

    private var metadata: String {
        var parts = [session.provider]
        if showAlias { parts.append(session.alias) }
        return parts.joined(separator: " · ")
    }

    private func statusSuffix(at time: MonitorTime) -> String {
        guard showStatus else { return "" }
        var suffix = " · \(session.state.label)"
        if let duration = session.statusTiming?.label(at: time) {
            suffix += session.isHookObserved ? " · observed " + duration + " ago" : " · " + duration
        }
        return suffix
    }

    private func timingHint(at time: MonitorTime) -> String {
        guard showStatus, let timing = session.statusTiming, let duration = timing.label(at: time) else { return "" }
        if session.isHookObserved { return "Last observed " + duration + " ago. " }
        return "Continuously observed for \(duration). "
            + (timing.isLowerBound ? "The actual status may have started earlier. " : "Measured from the observed status change. ")
    }

    private func content(at time: MonitorTime) -> some View {
        HStack(spacing: 14) {
            if viewType == .normal {
                BambooStalk(state: session.state)
            } else {
                StatusBadge(state: session.state, size: 22, animates: true)
            }
            VStack(alignment: .leading, spacing: 4) {
                Text(String(session.title.prefix(80)))
                    .font(.system(size: viewType == .normal ? 16 : 14, weight: .semibold)).lineLimit(1)
                HStack(spacing: 0) {
                    Text(metadata).lineLimit(1).truncationMode(.tail)
                    Text(statusSuffix(at: time)).fixedSize(horizontal: true, vertical: false)
                }
                    .font(.system(size: viewType == .normal ? 14 : 12)).monospacedDigit()
                    .foregroundStyle(.secondary)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(height: viewType.rowHeight)
    }
}
