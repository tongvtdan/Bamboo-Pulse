"""Run two synthetic chats and signal only the CLI children started here."""
import signal
from contextlib import closing
import sqlite3
import subprocess
import time

from pilot import FRESH_SECONDS, prepare, state

PROMPT = ("Without tools, write a numbered list of 200 different kinds of trees "
          "and describe each in a sentence.")


def events(root):
    with closing(sqlite3.connect(root / "events.sqlite")) as db, db:
        return db.execute("SELECT chat, kind, observed, idle FROM events ORDER BY rowid").fetchall()


def main():
    root = prepare()
    processes = []
    chat_ids = []
    try:
        for _ in range(2):
            processes.append(subprocess.Popen(
                ["agy", "--print-timeout", "90s", "-p", PROMPT],
                cwd=root / "workspace", stdin=subprocess.DEVNULL,
                stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL,
            ))
            deadline = time.monotonic() + 45
            while time.monotonic() < deadline:
                rows = events(root)
                if any(p.poll() is not None for p in processes) or any(
                    kind == "Stop" for _, kind, _, _ in rows
                ):
                    raise RuntimeError("A chat ended before both invocations were observed")
                new_ids = {chat for chat, kind, _, _ in rows
                           if kind == "PreInvocation" and chat not in chat_ids}
                if len(new_ids) == 1:
                    chat_ids.append(new_ids.pop())
                    break
                if new_ids:
                    raise RuntimeError("Ambiguous chat identity")
                time.sleep(0.05)
            else:
                raise RuntimeError("Timed out waiting for a distinct invocation")
        for proc, sig in zip(processes, (signal.SIGINT, signal.SIGKILL)):
            proc.send_signal(sig)
        for proc in processes:
            proc.wait(timeout=15)
        time.sleep(FRESH_SECONDS + 1)
        for label, chat_id, proc in zip(("SIGINT", "SIGKILL"), chat_ids, processes):
            rows = [row for row in events(root) if row[0] == chat_id]
            latest = rows[-1]
            print(label, "exit", proc.returncode, "trace",
                  [(kind, idle) for _, kind, _, idle in rows],
                  "latest", state(latest[1], latest[3], time.time() - latest[2]))
        print("Pilot metadata:", root)
    finally:
        for proc in processes:
            if proc.poll() is None:
                proc.kill()
            proc.wait()


if __name__ == "__main__":
    main()
