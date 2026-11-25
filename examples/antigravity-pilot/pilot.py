"""Disposable Antigravity CLI observer. No connection to the Pulse runtime."""
import argparse
import json
import shlex
from contextlib import closing
import sqlite3
import sys
import tempfile
import time
import uuid
from pathlib import Path

EVENTS = ("SessionStart", "PreInvocation", "Stop")
MAX_INPUT = 256 * 1024
FRESH_SECONDS = 30  # Pilot observation window, not a measured heartbeat.


def prepare():
    root = Path(tempfile.mkdtemp(prefix="pulse-agy-")).resolve()
    workspace = root / "workspace"
    config = workspace / ".agents"
    config.mkdir(parents=True)
    with closing(sqlite3.connect(root / "events.sqlite")) as db, db:
        db.execute("CREATE TABLE events (chat TEXT, kind TEXT, observed REAL, idle INTEGER)")
    command = [sys.executable, str(Path(__file__).resolve()), "record", str(root)]
    hooks = {kind: [{"type": "command", "command": shlex.join(command + [kind])}]
             for kind in EVENTS}
    (config / "hooks.json").write_text(json.dumps({"pulse-pilot": hooks}, indent=2))
    return root


def unique_fields(pairs):
    fields = {}
    for key, value in pairs:
        if key in fields:
            raise ValueError("ambiguous hook payload")
        fields[key] = value
    return fields


def record(root, kind, raw):
    if len(raw) > MAX_INPUT or kind not in EVENTS:
        return
    payload = json.loads(raw, object_pairs_hook=unique_fields)
    if not isinstance(payload, dict):
        return
    chat = payload.get("conversationId")
    if not isinstance(chat, str) or str(uuid.UUID(chat)) != chat:
        return
    if payload.get("workspacePaths") != [str(root / "workspace")]:
        return
    idle = payload.get("fullyIdle") if kind == "Stop" else None
    if type(idle) is not bool:
        idle = None
    with closing(sqlite3.connect(root / "events.sqlite", timeout=1)) as db, db:
        db.execute("INSERT INTO events VALUES (?, ?, ?, ?)", (chat, kind, time.time(), idle))


def state(kind, idle, age):
    if not 0 <= age < FRESH_SECONDS:
        return "unknown"
    if kind == "Stop":
        return "idle observed" if idle == 1 else "loop stop observed"
    return {"SessionStart": "session observed", "PreInvocation": "invocation observed"}[kind]


def report(root):
    with closing(sqlite3.connect((root / "events.sqlite").as_uri() + "?mode=ro", uri=True)) as db, db:
        for chat, kind, observed, idle in db.execute(
            "SELECT chat, kind, observed, idle FROM events ORDER BY rowid"
        ):
            print(chat, f"{observed:.3f}", kind, state(kind, idle, time.time() - observed))


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    commands = parser.add_subparsers(dest="action", required=True)
    commands.add_parser("prepare")
    observe = commands.add_parser("record")
    observe.add_argument("root", type=Path)
    observe.add_argument("kind", choices=EVENTS)
    commands.add_parser("report").add_argument("root", type=Path)
    args = parser.parse_args()
    if args.action == "prepare":
        print(prepare())
    elif args.action == "report":
        report(args.root)
    else:
        try:
            record(args.root, args.kind, sys.stdin.buffer.read(MAX_INPUT + 1))
        except (ValueError, RecursionError, OSError, sqlite3.Error):
            pass  # Never echo a payload or interfere with the agent.
        print("{}")
