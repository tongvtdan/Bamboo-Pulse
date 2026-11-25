import Foundation
import PulseCore
import AppKit
import Testing
import SwiftUI
import XCTest

@Suite("Local display preferences") @MainActor
struct DisplayPreferencesTests {
    private func isolatedDefaults() -> (UserDefaults, String) {
        let suite = "BambooPulseTests.\(UUID().uuidString)"
        return (UserDefaults(suiteName: suite)!, suite)
    }

    @Test func firstLaunchUsesSystemAppearanceWithoutWritingDefaults() {
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = DisplayPreferences(defaults: defaults)
        #expect(preferences.appearance == .system)
        #expect(!preferences.showAliases)
        #expect(!preferences.showSessionStatus)
        #expect(preferences.viewType == .normal)
        #expect(defaults.persistentDomain(forName: suite)?.isEmpty != false)
    }

    @Test func selectionsSurviveAnotherPreferencesLifetime() {
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        let preferences = DisplayPreferences(defaults: defaults)
        preferences.appearance = .dark
        preferences.showAliases = true
        preferences.showSessionStatus = true
        preferences.viewType = .compact
        let restored = DisplayPreferences(defaults: defaults)
        #expect(restored.appearance == .dark)
        #expect(restored.showAliases)
        #expect(restored.showSessionStatus)
        #expect(restored.viewType == .compact)
        #expect(defaults.persistentDomain(forName: suite)?.count == 4)
        restored.showSessionStatus = false
        #expect(!DisplayPreferences(defaults: defaults).showSessionStatus)
        #expect(DisplayPreferences(defaults: defaults).showAliases)
        restored.viewType = .normal
        #expect(DisplayPreferences(defaults: defaults).viewType == .normal)
    }

    @Test func invalidStoredValuesFallBackWithoutOverwritingThem() {
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set("future-appearance", forKey: "display.appearance")
        defaults.set("invalid", forKey: "display.showAliases")
        defaults.set("invalid", forKey: "display.showSessionStatus")
        defaults.set("future-view", forKey: "display.viewType")
        let preferences = DisplayPreferences(defaults: defaults)
        #expect(preferences.appearance == .system)
        #expect(!preferences.showAliases)
        #expect(!preferences.showSessionStatus)
        #expect(preferences.viewType == .normal)
        #expect(defaults.string(forKey: "display.appearance") == "future-appearance")
        #expect(defaults.string(forKey: "display.viewType") == "future-view")
        #expect(defaults.string(forKey: "display.showSessionStatus") == "invalid")
    }

    @Test func retiredLegendPreferenceDoesNotSelectAViewOrGetDeleted() {
        let (defaults, suite) = isolatedDefaults()
        defer { defaults.removePersistentDomain(forName: suite) }
        defaults.set(false, forKey: "display.showLegend")
        let preferences = DisplayPreferences(defaults: defaults)
        #expect(preferences.viewType == .normal)
        preferences.viewType = .compact
        #expect(DisplayPreferences(defaults: defaults).viewType == .compact)
        #expect(defaults.object(forKey: "display.showLegend") as? Bool == false)
    }
}

@Suite("Status duration presentation") @MainActor
struct StatusDurationPresentationTests {
    @Test func statusAndDurationHaveRoomInBothLayouts() throws {
        let store = MonitorStore(geminiTitleDatabase: Fixtures.noTitles)
        store.receive(try data(packet(rows: [row("TURN_ENDED", alias: "CX9999", remaining: 120000)])), at: time(), epoch: 0)
        let session = try #require(store.sessions.first)
        for type in PopoverViewType.allCases {
            let view = SessionRow(session: session, showAlias: true, viewType: type, showStatus: true,
                                  isSynthetic: false, activate: {})
            #expect(view.subtitle(at: time(1000)) == "Codex · CX9999 · Turn ended · ≥1s")
            let font = NSFont.monospacedDigitSystemFont(ofSize: type == .normal ? 14 : 12, weight: .regular)
            let required = ("Codex · Turn ended · ≥100h00m" as NSString).size(withAttributes: [.font: font]).width
            let textBudget = type.popoverWidth - 44 - 14 - (type == .normal ? 96 : 22)
            #expect(required < textBudget)
        }
    }

    @Test func subtitleKeepsDurationAfterStatusAndRespectsDisplayChoices() throws {
        let store = MonitorStore(geminiTitleDatabase: Fixtures.noTitles)
        store.receive(try data(packet(rows: [row(remaining: 120000)])), at: time(), epoch: 0)
        let session = try #require(store.sessions.first)
        for viewType in PopoverViewType.allCases {
            func view(alias: Bool, status: Bool) -> SessionRow {
                SessionRow(session: session, showAlias: alias, viewType: viewType, showStatus: status,
                           isSynthetic: false, activate: {})
            }
            #expect(view(alias: false, status: true).subtitle(at: time(1000)) == "Codex · Working · ≥1s")
            #expect(view(alias: true, status: true).subtitle(at: time(1000)) == "Codex · CX1 · Working · ≥1s")
            #expect(view(alias: true, status: false).subtitle(at: time(1000)) == "Codex · CX1")
            #expect(view(alias: false, status: false).subtitle(at: time(1000)) == "Codex")
            #expect(view(alias: false, status: true).subtitle(at: time(2000)) == "Codex · Working")
        }
    }

    @Test func unknownAndSyntheticRowsDoNotShowLiveDurations() throws {
        let store = MonitorStore(geminiTitleDatabase: Fixtures.noTitles)
        store.receive(try data(packet(rows: [row("UNKNOWN")])), at: time(), epoch: 0)
        for session in store.sessions + MonitorStore(synthetic: true).sessions {
            let view = SessionRow(session: session, showAlias: false, viewType: .compact, showStatus: true,
                                  isSynthetic: session.id.contains("sample"), activate: {})
            #expect(view.subtitle(at: time()) == "\(session.provider) · \(session.state.label)")
        }
    }
}

@Suite("Monitoring source selection") @MainActor
struct MonitoringSourceSelectionTests {
    @Test func standaloneIsDefaultAndSelectionIsPerAccountPreference() {
        let name = "BambooPulseSourceTests.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        #expect(MonitoringSource.selected(defaults: defaults) == .standalone)
        MonitoringSource.existing.save(defaults: defaults)
        #expect(MonitoringSource.selected(defaults: defaults) == .existing)
        defaults.set("unknown", forKey: "monitoring.source")
        #expect(MonitoringSource.selected(defaults: defaults) == .standalone)
    }
}

final class WorkingRowContrastTests: XCTestCase {
    @MainActor func testClaudeAndCodexUseTheSameWorkingColorAndTitleContrast() throws {
        let store = MonitorStore(geminiTitleDatabase: Fixtures.noTitles)
        store.receive(try data(packet()), at: time(), epoch: 0)
        let frame = try data(["session_id": "00000000-0000-4000-8000-0000000000c1",
                              "cwd": "/sample/modules", "hook_event_name": "UserPromptSubmit",
                              "session_title": "Build"])
        let event = try XCTUnwrap(ClaudeHook.project(frame, event: "UserPromptSubmit", now: time().wallMS))
        store.updateHooks([event], at: time())
        XCTAssertEqual(store.sessions.map(\.provider), ["Codex", "Claude"])

        // The unhosted test bundle renders the same asset as the app built by this scheme.
        let appURL = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("Bamboo Pulse.app")
        let texture = try XCTUnwrap(Bundle(url: appURL)?.image(forResource: "BambooTexture"))
        texture.setName("BambooTexture")
        defer { texture.setName(nil) }

        for layout in PopoverViewType.allCases {
            let rows = VStack(spacing: 0) {
                ForEach(store.sessions) { session in
                    SessionRow(session: session, showAlias: false, viewType: layout, showStatus: true,
                               isSynthetic: false, activate: {})
                }
            }
            .frame(width: layout.popoverWidth, height: layout.rowHeight * 2)
            .background(Color.white)
            .preferredColorScheme(.light)
            let host = NSHostingView(rootView: rows)
            host.appearance = NSAppearance(named: .aqua)
            host.frame.size = CGSize(width: layout.popoverWidth, height: layout.rowHeight * 2)
            host.layoutSubtreeIfNeeded()
            let bitmap = try XCTUnwrap(host.bitmapImageRepForCachingDisplay(in: host.bounds))
            host.cacheDisplay(in: host.bounds, to: bitmap)
            let attachment = XCTAttachment(data: try XCTUnwrap(bitmap.representation(using: .png, properties: [:])),
                                          uniformTypeIdentifier: "public.png")
            attachment.name = "Working rows - " + layout.label
            attachment.lifetime = .keepAlways
            add(attachment)

            // Compare the Working artwork and title, excluding the provider-specific subtitle.
            let scale = CGFloat(bitmap.pixelsWide) / layout.popoverWidth
            let artWidth = layout == .normal ? 96 : 22
            var saturation = [CGFloat](repeating: 0, count: 2)
            var titleDarkness = [CGFloat](repeating: 0, count: 2)
            for y in 0..<bitmap.pixelsHigh {
                let row = y / (bitmap.pixelsHigh / 2)
                let localY = CGFloat(y % (bitmap.pixelsHigh / 2)) / scale
                for x in 0..<Int(CGFloat(artWidth + 80) * scale) {
                    guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { continue }
                    if CGFloat(x) / scale < CGFloat(artWidth) {
                        saturation[row] = max(saturation[row], color.greenComponent - color.redComponent)
                    } else if localY < layout.rowHeight / 2 {
                        titleDarkness[row] = max(titleDarkness[row], 1 - color.redComponent)
                    }
                }
            }
            XCTAssertGreaterThan(saturation[0], 0.2, layout.label)
            XCTAssertEqual(saturation[0], saturation[1], accuracy: 0.025, layout.label)
            XCTAssertGreaterThan(titleDarkness[0], 0.65, layout.label)
            XCTAssertEqual(titleDarkness[0], titleDarkness[1], accuracy: 0.025, layout.label)
        }
    }
}
