import PulseCore

struct MenuBarSummary: Equatable {
    let groups: [MenuBarStatusCount]
    let health: FeedHealth
    let isSynthetic: Bool
    let hasHookRows: Bool

    /// Codex feed health is reported even while hook-observed rows are counted.
    var codexUnavailable: Bool { !isSynthetic && health != .monitoring }
    var isUnavailable: Bool { codexUnavailable && !hasHookRows }

    /// `hookStates` are rows observed independently of the Codex feed.
    init(states: [SessionState], health: FeedHealth, isSynthetic: Bool, hookStates: [SessionState] = []) {
        self.health = health
        self.isSynthetic = isSynthetic
        hasHookRows = !isSynthetic && !hookStates.isEmpty
        let counted = !isSynthetic && health != .monitoring ? hookStates : states
        if !isSynthetic && health != .monitoring && hookStates.isEmpty {
            groups = []
        } else {
            let states = counted
            let order: [SessionState] = [.needsAttention, .turnEnded, .working, .unknown]
            groups = order.compactMap { state in
                let count = states.filter { $0 == state }.count
                return count > 0 ? MenuBarStatusCount(state: state, count: count) : nil
            }
        }
    }

    var toolTip: String {
        let context = isSynthetic
            ? "Bamboo Pulse demo. Sample sessions; no live activity."
            : "Bamboo Pulse."
        if isUnavailable { return "\(context) Status unknown." }
        if groups.isEmpty { return "\(context) No sessions observed." }
        let counts = context + " " + groups.map { "\($0.state.label): \($0.count)" }.joined(separator: ". ") + "."
        return codexUnavailable ? counts + " Codex status unknown." : counts
    }
}
