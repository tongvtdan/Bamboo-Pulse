# Question observation and empty sessions

Working activity and pending questions use separate observation paths. Activity hooks expire after two minutes. A question needs a fresh, complete observer snapshot for its entire pending lifetime. New activity alone cannot prove that questions are clear.

```mermaid
flowchart TD
    Source[Selected monitoring source] --> Standalone[Pulse standalone runtime]
    Source --> Existing[Existing external service]
    Standalone --> Lease{Question observer lease current?}
    Lease -->|No| Unavailable[Connection unavailable]
    Lease -->|Yes| Rows[Report current sessions or a healthy empty list]
    Existing --> Contract[Pulse displays the external service health flag]
```

The standalone runtime checks the question observer before sending its final response. Missing, expired, malformed, conflicting or explicitly unavailable evidence makes observation unavailable, clears the session list and disables chat destinations. A fresh observer snapshot with no requests and no fresh activity is a healthy empty feed.

## When a chat is waiting but Pulse shows no sessions

Check whether Settings says **Using existing local monitoring**. This mode reads the external service's version 1 feed. That feed has one availability flag and no separate question-observer health field. If the service reports an empty list as healthy while its observer has failed, Pulse cannot distinguish that response from a genuinely empty feed. The service owner must correct its health reporting; switching sources or deleting shared files is not a substitute for reviewed recovery.

Keep the observer snapshot, launch metadata, diagnostics and conflict marker. A conflict marker is a failure latch and does not by itself prove that two observers were running. Incomplete capture must stay unknown. Follow the owning service's explicit recovery procedure, including handling prior cards and verifying old transports have stopped. Restarts alone may leave a latched failure unresolved. Never manually remove a conflict marker to force a healthy state.

## Regression checks and limits

Run `python3 -B -m unittest discover -s Runtime/pulse-runtime/unit_tests`. These tests use a synthetic catalog, observer files and controlled clocks, and call the final `getActivityNow` and chat-link responses. They cover healthy emptiness, fresh activity without observation, observer failure, exact lease expiry, a pending question beyond the activity timeout, a fresh clear snapshot and recovery. Source tests run separately from staged-payload tests so imported modules cannot substitute for packaged code during distribution checks.

The tests establish the standalone feed's behavior. They do not validate an external coordinator, native question-card capture, the installed artifact or clean-Mac recovery. Complete the [release checks](release-checks.md) and maintainer review before publishing an update.
