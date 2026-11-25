# Claude Code maintainer review

20 November 2026. Prepared by the implementation agent. Pending human review: this change adds local observation, hooks in user-owned configuration and notifications.

## Outcome and source

Claude Code sessions appear as Working, Needs you or Turn ended rows, named after the project folder. Needs you can deliver a generic banner. The candidate is the commit adding Claude Code monitoring on branch `feature/claude-code-monitoring`, on top of the Gemini review fixes and the hook transport rename.

## Review surfaces

| Surface | Behavior to approve | Source |
| --- | --- | --- |
| Hook process | Reads the whole frame, keeps at most 2 MiB plus one byte, prints nothing and exits 0. | [App entry point](../Sources/BambooPulse/App/BambooPulseApp.swift) |
| Projection | Requires matching event name, UUID session and absolute working directory. Sends a hashed ID, state, hook time and a sanitized folder name. | [ClaudeHook](../Sources/PulseCore/ClaudeHook.swift), [HookEvent](../Sources/PulseCore/HookEvent.swift) |
| State and freshness | Working expires after 30 seconds. Needs you and Turn ended hold until superseded. Rows are retained for 10 minutes, and SessionEnd removes a row until newer evidence arrives. | [MonitorStore](../Sources/PulseCore/MonitorStore.swift) |
| Setup | Merges six entries into Claude user settings, recognizes Pulse entries from any executable path, refuses hand-edited ones, keeps permissions and restores exact original bytes. | [ClaudeCodeHooks](../Sources/PulseCore/ClaudeCodeHooks.swift), [UserConfigWriter](../Sources/PulseCore/UserConfigWriter.swift) |
| Notifications | Uses the existing preference and macOS permission, and is independent of Codex feed health. | [NeedsYouNotifications](../Sources/BambooPulse/App/NeedsYouNotifications.swift) |

## Verified evidence

- SwiftPM core tests passed, 78 tests. The Live and Preview schemes each passed 118 tests. The unsigned Release build passed.
- The Release hook binary printed nothing and exited 0 for valid, oversized and malformed input. The first launch took about 0.7 seconds and later launches about 26 ms.

## Not yet verified

- A real Claude Code session against a running live build, using a disposable `CLAUDE_CONFIG_DIR`, has not been run. It should cover prompt, permission prompt, approval, turn end, `/exit` and disabling.
- Whether `"async": true` hooks are supported for PreToolUse and PostToolUse was not checked. The hooks currently run synchronously on every tool call.
- The privacy change that sends the folder name needs maintainer approval.
