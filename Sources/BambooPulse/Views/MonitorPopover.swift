import AppKit
import SwiftUI
import PulseCore

struct MonitorPopover: View {
    let store: MonitorStore
    let preferences: DisplayPreferences
    let openSession: (Session) -> Void
    let closePopover: () -> Void
    let openSettings: () -> Void
    var attention: NeedsYouNotifications? = nil
    @FocusState private var listHasFocus: Bool
    @State private var selectedSessionID: String?

    var body: some View {
        let status = MonitoringStatus(store: store)
        let now = MonitorTime.now
        let focusableIDs = store.sessions.filter { $0.canOpen(at: now, synthetic: store.isSynthetic) }.map(\.id)
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 3) {
                    Text("Bamboo Pulse").font(.system(size: 22, weight: .bold))
                    HStack(spacing: 8) {
                        Text(status.headline)
                            .font(.system(size: 14)).foregroundStyle(.secondary)
                        if store.isSynthetic {
                            Text("DEMO").font(.system(size: 9, weight: .bold))
                                .padding(.horizontal, 6).padding(.vertical, 3)
                                .background(.orange.opacity(0.15), in: Capsule())
                        }
                    }
                }
                Spacer(minLength: 12)
                Text(store.summary).font(.caption).foregroundStyle(.secondary).padding(.top, 8)
            }
            .padding(.bottom, 16)
            Divider()
            if let notice = attention?.navigationNotice {
                Text(notice).font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true).padding(.vertical, 12)
            }
            if status.showsPopoverGuidance {
                VStack(alignment: .leading, spacing: 8) {
                    Text(status.detail)
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 16)
            }
            if !store.sessions.isEmpty {
                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(spacing: 0) {
                            ForEach(store.sessions) { session in
                                SessionRow(session: session, showAlias: preferences.showAliases, viewType: preferences.viewType,
                                           showStatus: preferences.showSessionStatus, isSynthetic: store.isSynthetic,
                                           isFocused: listHasFocus && selectedSessionID == session.id,
                                           activate: { openSession(session) })
                                    .id(session.id)
                                if session.id != store.sessions.last?.id { Divider() }
                            }
                        }
                        .padding(.horizontal, 2)
                    }
                    .frame(height: sessionListHeight)
                    .focusable(!focusableIDs.isEmpty)
                    .focused($listHasFocus)
                    .focusEffectDisabled()
                    .onKeyPress(keys: [.upArrow, .downArrow, .return]) { key in
                        guard !focusableIDs.isEmpty else { return .ignored }
                        if key.key == .return {
                            guard let session = store.sessions.first(where: { $0.id == selectedSessionID }),
                                  session.canOpen(at: .now, synthetic: store.isSynthetic) else { return .ignored }
                            openSession(session)
                        } else {
                            moveFocus(by: key.key == .downArrow ? 1 : -1, in: focusableIDs)
                        }
                        return .handled
                    }
                    .onChange(of: selectedSessionID) { _, id in
                        if let id { proxy.scrollTo(id) }
                    }
                }
                .defaultFocus($listHasFocus, !focusableIDs.isEmpty)
            }
            Divider()
            VStack(alignment: .leading, spacing: 13) {
                HStack {
                    Button("Settings…", action: openSettings).keyboardShortcut(",").help("Display preferences and monitoring help.")
                    Spacer()
                    Button("Quit") { NSApp.terminate(nil) }.keyboardShortcut("q")
                }
                .controlSize(.regular)
                Text("Working is activity, not success.")
                    .font(.system(size: 10)).foregroundStyle(.secondary)
            }
            .padding(.top, 14)
        }
        .padding(22)
        .frame(width: preferences.viewType.popoverWidth)
        .onExitCommand(perform: closePopover)
        .onAppear {
            selectedSessionID = focusableIDs.first
            listHasFocus = !focusableIDs.isEmpty
        }
        .onChange(of: focusableIDs) { _, ids in
            if !ids.contains(where: { $0 == selectedSessionID }) { selectedSessionID = ids.first }
        }
    }

    private func moveFocus(by offset: Int, in ids: [String]) {
        guard !ids.isEmpty else { return }
        let index = selectedSessionID.flatMap { ids.firstIndex(of: $0) }
        selectedSessionID = ids[index.map { ($0 + offset + ids.count) % ids.count } ?? (offset > 0 ? 0 : ids.count - 1)]
    }

    private var sessionListHeight: CGFloat {
        let rowHeight = preferences.viewType.rowHeight
        return max(0, min(CGFloat(store.sessions.count) * (rowHeight + 1) - 1, rowHeight * 4 + 3))
    }
}

#Preview("Synthetic sessions") {
    MonitorPopover(store: MonitorStore(synthetic: true), preferences: DisplayPreferences(),
                   openSession: { _ in }, closePopover: {}, openSettings: {})
}
