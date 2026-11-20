# Antigravity CLI hook pilot

This standalone experiment tests which local observations could support Pulse. The hook is opt-in through a newly created temporary workspace. The pilot stores a canonical chat UUID, hook name, local receipt time and the boolean idle flag from Stop. It accepts only the single expected workspace, bounds input to 256 KiB, and returns an empty JSON object. The observer never opens transcripts. Antigravity manages its own profile and conversation history separately.

```mermaid
flowchart LR
    CLI[CLI chat] --> Hook[Workspace hook]
    Hook --> Store[Private pilot database]
    Store --> Trace[Events grouped by chat ID]
    Trace --> Expiry[Unknown after 30 seconds of silence]
```

Run from the standalone Bamboo Pulse repository. Unit tests use synthetic payloads. The live pair uses the installed, authenticated CLI and sends two synthetic prompts. It starts one chat, observes its invocation, starts the second in the same workspace, checks that both processes overlap, then sends SIGINT to the first child and SIGKILL to the second. It waits through the observation window before reporting. Remove the printed temporary pilot directory when finished with the evidence.

```sh
python3 -B -m unittest discover -s examples/antigravity-pilot
python3 -B examples/antigravity-pilot/live_pair.py
```

For a normal control, run `python3 examples/antigravity-pilot/pilot.py prepare`, change into the printed directory's `workspace` subfolder, then run `agy --print-timeout 45s -p 'Reply only with OK. Use no tools.'`. From the repository, use `python3 examples/antigravity-pilot/pilot.py report <printed-directory>` to see the trace. Empty output means no accepted evidence. Each row describes an observation at the recorded time. For current freshness, use the latest row for each chat.

The 30-second window is a pilot choice. A quiet, healthy model call can also exceed that interval. Freshness alone cannot establish whether a process is running. The hook definition and payload fields follow [Google's Antigravity CLI hook reference](https://antigravity.google/docs/hooks?tab=cli).

## Live observations on 16 November 2026

Tested on arm64 macOS 27.2.1, standalone develop base `656120e`, CLI 1.5.9, local print mode. The executable reported 1.0.1 before its first online launch and 1.5.9 afterward. The initial control returned OK with zero accepted events. The repeated control on 1.5.9 returned OK and the collector saw SessionStart, PreInvocation and Stop with fullyIdle true. Compatibility with 1.0.1 is unknown.

| Scenario | Observed evidence | Candidate display |
| --- | --- | --- |
| Normal control | One conversation ID through all three hooks | Session seen, invocation seen, then idle observed |
| Two overlapping print sessions, same workspace | Two distinct conversation IDs reached PreInvocation before either process exited | Separate recent activity per conversation |
| First process interrupted with SIGINT | Exit 1, no Stop within the observation window | Unknown after expiry |
| Second process killed with SIGKILL | Exit by signal 9, no Stop within the observation window | Unknown after expiry |

An initial pair in separate workspaces produced the same interruption traces. The interactive cancellation attempt reached first-run setup before a turn began. Escape-to-cancel in a continuing chat, permission waits, idle with background work, and long silent turns remain unqualified. The process exit codes are test ground truth available to the runner only. The hook stream did not distinguish the two interruption causes. Keep the adapter pending until interactive cancellation and a long healthy turn have been observed.
