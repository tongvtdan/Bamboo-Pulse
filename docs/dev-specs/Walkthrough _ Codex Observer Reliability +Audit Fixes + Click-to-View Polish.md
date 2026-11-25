# Codex observer reliability, audit fixes and click-to-view

Reviewed on November 23, 2026, on Apple silicon running macOS 27.2.1, Xcode 27.0 and Swift 6.4. The checks used the working tree on `feature/claude-code-monitoring` at base commit `ea2d77f38e87`. The installed ChatGPT version was 26.1117.41037.

## Live results

**This Mac’s existing Codex feed remained unavailable.** The running Pulse copy was a Live build without an embedded runtime. It reads the external coordinator. Two rounds of three read-only requests through the native Pulse client reached that coordinator. All six responses reported unavailable and returned zero rows. The external observer had a conflict marker, an expired snapshot and a latched `TRANSPORT_EOF` diagnostic. That diagnostic records a closed stream. The original cause of the conflict is still unknown. Keep the observer evidence for the service owner’s reviewed recovery. A fresh available response followed by a real local session is the acceptance check. [Observer recovery](../observer-health.md)

**The updated standalone runtime passed its isolated live check.** Using the pinned interpreter and a disposable home, the packaged wrapper started ChatGPT’s real bundled Codex executable, completed a stdio `initialize` handshake, published an available observer and retired cleanly after SIGTERM. A nested launch forwarded the handshake and left the observer registry untouched. The test harness supplied the parent identity. A separate read-only process check confirmed that this ChatGPT build uses both a direct Codex child and an in-bundle helper. [Packaged tests](../../Runtime/pulse-runtime/tests/test_packaged_setup.py)

**The native client recovered from real socket and database failures in a fixture.** With the staged monitor running as a separate process, a missing observation produced **Connection unavailable**. A fresh empty observation produced **No sessions observed**. A fixture hook produced **Working**, a pending question produced **Needs you**, and clearing the question restored **Working**. An exclusive SQLite lock and a five-second observer lease expiry each hid the row and its chat link. Fresh evidence restored both.

**Keyboard navigation passed in a native popover.** The fixture contained a Codex row from the socket, a Claude hook row and a display-only Gemini CLI row. Before the fix, Return did nothing or Down followed by Return reopened the first row. With the fix, Return selected the exact Codex destination, Down selected Claude, and both arrows wrapped past the display-only row. The fixture captured the destination passed to the opener.

**Pointer navigation is still pending.** A scripted mouse event did not activate the fixture row. The native UI automation service then timed out before it could deliver an independent pointer click. Once the external feed recovers, click a fresh row and confirm the matching conversation opens exactly once.

## Observer changes

- Direct launches and helper launches check the recorded ChatGPT process ID and birth time. Eligible helper executables live in an application bundle under ChatGPT’s Frameworks directory. A stale birth, nested CLI or unrelated binary falls back to ordinary forwarding. [Desktop entry](../../Runtime/pulse-runtime/desktop_entry.py)
- The observer accepts stdio with trailing flags and allows a clean SIGTERM retirement only after the streams drain with no pending requests. It buffers up to 256 chunks and bounds the queue wait at two seconds. While a previously healthy stream assembles a partial frame, it can defer publication for one second. A partial frame never renews the previous healthy snapshot. Keys inside discarded JSON subtrees skip buffering while framing and selected metadata still undergo validation. [Observer](../../Runtime/status-service/desktop_native_v3.py) · [Stream parser](../../Runtime/status-service/desktop_json_stream.py)
- Archive rotation previously removed unrelated files matching the filename prefix. At 32 verified closed-generation archives, Pulse now keeps the newest 16 and archives the generation being retired. It verifies the private file, registry contents and matching generation ID before pruning. A dry run preserves the directory. [Cohort handling](../../Runtime/status-service/desktop_cohort.py) · [Regression fixtures](../../Runtime/pulse-runtime/unit_tests/test_monitor_health.py)
- Catalog reads allow 250 ms for SQLite contention. A failed read can retry immediately. Pulse preserves activity in memory and withholds rows and destinations until fresh observation and the catalog are available. [Session catalog](../../Runtime/status-service/session_catalog.py) · [Monitor](../../Runtime/pulse-runtime/monitor.py)
- For a stopped, configured standalone observer, **Settings → Manage monitoring…** offers **Restart monitoring** and keeps **Remove monitoring** accessible. An outdated setup offers **Review update…** before the existing consent step. A Live build without the bundled runtime now identifies its external monitoring source in Settings and directs recovery to that service. [App lifecycle](../../Sources/BambooPulse/App/PulseAppDelegate.swift) · [Monitoring status](../../Sources/BambooPulse/Models/MonitoringStatus.swift)

## Session titles and navigation

- With automatic Claude titles enabled, an append to the same transcript preserves the latest matching title across the bounded read windows. A user rename retains priority over an older generated title. A changed file of the same size, a shorter file, or a different file identity gets a fresh lookup. [Title lookup](../../Sources/PulseCore/ClaudeTitleLookup.swift) · [Title regressions](../../Tests/PulseCoreTests/ClaudeAutomaticTitleTests.swift)
- Later Claude hooks can omit an established title, transcript path or destination. The store retains this metadata for the same session, honors title opt-out and removes the row on session end. Conflicting equal-time states or destinations produce Unknown. [Session store](../../Sources/PulseCore/MonitorStore.swift) · [Hook regressions](../../Tests/PulseCoreTests/ClaudeHookTests.swift)
- Row actions, hints and keyboard selection use the same freshness check. The list keeps keyboard focus while rows update. An expired Codex row loses its open action. A fresh Codex activation requests and validates the exact thread destination. Pulse ignores repeat activations until macOS finishes the current open request. [Session row](../../Sources/BambooPulse/Views/SessionRow.swift) · [Popover](../../Sources/BambooPulse/Views/MonitorPopover.swift) · [Navigation](../../Sources/BambooPulse/App/SessionNavigationController.swift)

The native Preview render shows the 420-point popover at its normal width with sample data and default display preferences.

![Preview popover with the Demo badge and four visible sample rows](observer-review-preview.png)

## Reproducible checks

| Check | Result |
| --- | --- |
| `python3 -B -m unittest discover -s Runtime/pulse-runtime/unit_tests` | 14 passed |
| Stage the pinned interpreter and run `python3 -B -m unittest discover -s Runtime/pulse-runtime/tests` with `PULSE_TEST_PAYLOAD` set | 18 passed |
| `swift test` | 86 passed in 11 suites |
| `./script/build_and_run.sh --preview --test` | 121 Swift Testing cases and 1 XCTest passed |
| `./script/build_and_run.sh --live --test` | 121 Swift Testing cases and 1 XCTest passed |
| `./script/build_and_run.sh --release --build-only` | Built unsigned. `lipo -archs` confirmed arm64 and x86_64 for the native executable |
| `python3 scripts/validate_project.py` and `git diff --check` | Passed, including 31 Markdown files and 116 local links and anchors |

Both Xcode schemes run hostless tests. The separate live checks above exercised the socket and desktop executable. The staged Python runtime targets arm64. Native builds used `DEVELOPER_DIR=/Applications/Xcode.app/Contents/Developer` and a temporary Xcode build directory. Swift compilation needed access to the host compiler cache and macro service. [Build and staging commands](../../README.md#develop-and-test)

Maintainer review of observer admission, archive pruning and local title access is pending. Opening a genuine conversation from the updated app, exercising Settings against an installed candidate, and clean-Mac verification remain pending. [Release checks](../release-checks.md)
