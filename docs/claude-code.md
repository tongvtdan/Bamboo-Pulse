# Monitor Claude Code in Bamboo Pulse

Build the current live app and keep it running. In Settings → Monitoring, choose **Monitor Claude Code** and confirm. Pulse adds command hooks to `~/.claude/settings.json`, or to `$CLAUDE_CONFIG_DIR/settings.json` when Pulse was started with that variable. The hooks apply to every project and to Claude Code in the terminal, the VS Code extension and the desktop app. Start new Claude Code sessions afterwards, and review the hooks with `/hooks`. Keep Pulse at the same location, or enable monitoring again after moving it to update the executable path.

| Claude Code hook | Pulse state |
| --- | --- |
| UserPromptSubmit, PostToolUse, PreToolUse | Working |
| PreToolUse for AskUserQuestion, Notification `permission_prompt` | Needs you |
| Stop, Notification `idle_prompt` | Turn ended |
| SessionEnd | Row removed |

Working becomes Unknown after 30 seconds without a new event, because a long model turn can go quiet. Claude cannot leave Needs you or Turn ended without a new hook event, so those states hold until newer evidence arrives. A Claude row disappears 10 minutes after its last event. When notifications are enabled, Needs you delivers a generic banner. Answer in your Claude session. The banner is withdrawn when a newer event supersedes it. Claude rows do not open a conversation.

```mermaid
flowchart LR
    Claude[Claude Code session] --> Hook[User-settings hook]
    Hook --> Project[Hash session ID, keep state and folder name]
    Project --> Socket[Private local Pulse socket]
    Socket --> Row[Claude session row]
    Row -->|Needs you and notifications enabled| Banner[Generic banner]
```

The hook sends a hashed session ID, the time it ran, the state and the last component of the working directory. That folder name becomes the row name. Pulse keeps it in memory only. Prompts, tool input and output, notification messages and transcript paths are discarded, and no transcript is opened. Frames larger than 2 MiB are read to the end and dropped. The hook prints nothing and always exits successfully, so it never adds context or blocks a tool. Events while Pulse is closed are dropped.

Pulse keeps a private copy of the original settings file in `~/Library/Application Support/Bamboo Pulse/config-backups`. That copy can contain anything the settings file contains. To disconnect, choose **Monitor Claude Code** again and disable it. If the settings file is unchanged since Pulse wrote it, its original bytes and permissions are restored. Otherwise only the Pulse entries are removed. Pulse refuses to change a Pulse entry you edited by hand. Remove it yourself in that case.

See the [Claude Code hooks reference](https://docs.claude.com/en/docs/claude-code/hooks). The [maintainer review packet](claude-code-review.md) lists the checks that remain open.
