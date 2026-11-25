import json
import shutil
from contextlib import closing
import sqlite3
import unittest
import uuid

from pilot import FRESH_SECONDS, MAX_INPUT, prepare, record, state


class PilotTests(unittest.TestCase):
    def setUp(self):
        self.root = prepare()
        self.addCleanup(shutil.rmtree, self.root)
        self.payload = {"conversationId": str(uuid.uuid4()),
                        "workspacePaths": [str(self.root / "workspace")],
                        "lastUserInput": "secret marker"}

    def rows(self):
        with closing(sqlite3.connect(self.root / "events.sqlite")) as db, db:
            return db.execute("SELECT * FROM events").fetchall()

    def test_projection(self):
        record(self.root, "Stop", json.dumps(dict(self.payload, fullyIdle=True)).encode())
        chat, kind, _, idle = self.rows()[0]
        self.assertEqual((chat, kind, idle), (self.payload["conversationId"], "Stop", 1))
        self.assertNotIn(b"secret marker", (self.root / "events.sqlite").read_bytes())

    def test_reject_scope_and_size(self):
        record(self.root, "SessionStart", b"x" * (MAX_INPUT + 1))
        record(self.root, "SessionStart", json.dumps(dict(self.payload, workspacePaths=[])))
        record(self.root, "Unexpected", json.dumps(self.payload))
        self.assertEqual(self.rows(), [])

    def test_reject_ambiguous_record_at_hook_entry(self):
        import subprocess
        import sys
        from pathlib import Path
        command = [sys.executable, Path(__file__).with_name("pilot.py"), "record",
                   self.root, "SessionStart"]
        duplicate = json.dumps(self.payload).replace("{", '{"conversationId":"ignored",', 1)
        for raw in (duplicate, "bad JSON", json.dumps(dict(self.payload, conversationId="bad"))):
            result = subprocess.run(command, input=raw, capture_output=True, text=True, check=True)
            self.assertEqual(result.stdout.strip(), "{}")
            self.assertEqual(result.stderr, "")
        self.assertEqual(self.rows(), [])

    def test_states_and_expiry(self):
        self.assertEqual(state("Stop", None, 0), "loop stop observed")
        self.assertEqual(state("Stop", False, 0), "loop stop observed")
        self.assertEqual(state("Stop", True, 0), "idle observed")
        self.assertEqual(state("PreInvocation", None, 0), "invocation observed")
        for age in (-1, FRESH_SECONDS):
            self.assertEqual(state("PreInvocation", None, age), "unknown")
