# Monitor Claude Code in Bamboo Pulse

Build the current live app and keep it running. In Settings → Monitoring, choose **Monitor Claude Code** and confirm. Pulse adds command hooks to `~/.claude/settings.json`, or to `$CLAUDE_CONFIG_DIR/settings.json` when Pulse was started with that variable. The hooks apply to every project and to Claude Code in the terminal, the VS Code extension and the desktop app. Start new Claude Code sessions afterwards, and review the hooks with `/hooks`. Keep Pulse at the same location, or enable monitoring again after moving it to update the executable path.

| Claude Code hook | Pulse state |
| --- | --- |
| UserPromptSubmit, PostToolUse, PreToolUse | Working |
| PreToolUse for AskUserQuestion, Notification `permission_prompt` | Needs you |
| Stop, Notification `idle_prompt` | Turn ended |
| SessionEnd | Row removed |

Working becomes Unknown after 30 seconds without a new event, because a long model turn can go quiet. Claude cannot leave Needs you or Turn ended without a new hook event, so those states hold until newer evidence arrives. A Claude row disappears 10 minutes after its last event. When notifications are enabled, Needs you delivers a generic banner. Answer in your Claude session. The banner is withdrawn when a newer event supersedes it. Click a fresh Claude row to open its conversation in Claude Desktop (`claude://resume?session=<uuid>`); expired, Unknown, legacy, and Preview rows cannot open. Terminal CLI sessions opened this way are imported into Claude Desktop.

```mermaid
flowchart LR
    Claude[Claude Code session] --> Hook[User-settings hook]
    Hook --> Project[Hash session ID, keep state, folder name, navigation target and optional title]
    Project --> Socket[Private local Pulse socket]
    Socket --> Row[Claude session row]
    OptIn[Automatic titles enabled] --> Lookup[Read matching local title record]
    Lookup --> Row
    Row -->|Needs you and notifications enabled| Banner[Generic banner]
    Row -->|User clicks fresh row| Open[Open session in Claude Desktop]
```

The hook sends a hashed session ID, the time it ran, the state, the last component of the working directory, and the local session UUID in memory so clicking the row can open that conversation in Claude Desktop. The navigation target is discarded on `SessionEnd` or when the row expires or becomes Unknown. When Claude supplies a custom session title (for example, a name set with `--name` or `/rename`), Pulse displays it and remembers it in memory for that session across tool events. The folder name is the fallback.

To show Claude’s own generated titles, enable **Settings → Monitoring → Show Claude’s automatic chat titles**. This preference defaults to off. The next observed hook for each session can then include its transcript path. Pulse checks the session ID and reads bounded portions of that local file for Claude’s title records. It refreshes titles while the row is present, including titles generated after the initial hook. A title lookup never changes activity status. Turning the setting off clears transcript paths and lookup results from the monitor. Prompts, replies, and tool output are never used as display titles. Pulse stores the preference on disk and keeps the title metadata in memory.

Frames larger than 2 MiB are read to the end and dropped. The hook prints nothing and always exits successfully, so it never adds context or blocks a tool. Events while Pulse is closed are dropped.

Pulse keeps a private copy of the original settings file in `~/Library/Application Support/Bamboo Pulse/config-backups`. That copy can contain anything the settings file contains. To disconnect, choose **Monitor Claude Code** again and disable it. If the settings file is unchanged since Pulse wrote it, its original bytes and permissions are restored. Otherwise only the Pulse entries are removed. Pulse refuses to change a Pulse entry you edited by hand. Remove it yourself in that case.

See the [Claude Code hooks reference](https://docs.claude.com/en/docs/claude-code/hooks). The [maintainer review packet](claude-code-review.md) lists the checks that remain open.
