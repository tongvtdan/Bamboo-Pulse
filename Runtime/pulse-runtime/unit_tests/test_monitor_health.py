"""Final feed health with synthetic metadata; no staged payload or live service."""
import json
import os
from contextlib import closing
from pathlib import Path
import sqlite3
import sys
import tempfile
import unittest
from unittest.mock import patch

RUNTIME = Path(__file__).resolve().parents[2]
sys.path.insert(0, str(RUNTIME / 'status-service'))
sys.path.insert(0, str(RUNTIME / 'pulse-runtime'))
from monitor import Monitor
from model import identifier, normalize


class MonitorHealthTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory()
        self.addCleanup(self.temporary.cleanup)
        self.home = Path(self.temporary.name)
        self.thread = '00000000-0000-4000-8000-000000000001'
        self.session = identifier(self.thread)
        codex = self.home / '.codex'
        codex.mkdir()
        with closing(sqlite3.connect(codex / 'state_5.sqlite')) as db:
            db.execute('create table threads(id,title,source,archived,agent_role,agent_path,thread_source)')
            db.execute("insert into threads values(?, 'Fixture', 'vscode', 0, null, null, 'user')",
                       (self.thread,))
            db.execute('create table thread_spawn_edges(parent_thread_id,child_thread_id)')
            db.commit()
        self.source = self.home / 'Library/Application Support/BambooPulse/Observer/desktop.json'
        self.source.parent.mkdir(parents=True, mode=0o700)
        self.now = 1000
        self.wall = 1_000_000
        self.sequence = 0
        self.monitor = Monitor(self.home)
        self.clock = patch.multiple('monitor.time', monotonic=lambda: self.now / 1000,
                                    time=lambda: self.wall / 1000)
        self.clock.start()
        self.addCleanup(self.clock.stop)

    def advance(self, milliseconds):
        self.now += milliseconds
        self.wall += milliseconds

    def observation(self, pending=False, available=True):
        self.sequence += 1
        rows = [dict(session_id=self.session, turn_id=identifier('turn'),
                     request_id=identifier('request'))] if pending else []
        value = dict(version=1, source_id='a' * 32, pid=os.getpid(), sequence=self.sequence,
                     timestamp_ms=self.wall, available=available, pending=rows)
        self.source.write_text(json.dumps(value))
        self.source.chmod(0o600)

    def activity(self):
        raw = normalize(dict(session_id=self.thread, turn_id='turn'),
                        'UserPromptSubmit', now=self.wall)
        self.monitor.event(json.dumps(raw).encode())
        self.assertEqual(self.monitor.reducer.count, 1)

    def query(self, method='getActivityNow', params=None):
        return json.loads(self.monitor.respond(dict(id='fixture', method=method,
                          params={} if params is None else params)))['result']

    def assert_unavailable(self):
        feed = self.query()
        self.assertIs(feed['monitoring_available'], False)
        self.assertEqual(feed['sessions'], [])
        self.assertIsNone(feed['bar'])
        link = self.query('getActivityChatLink', {'session_id': self.session})
        self.assertIsNone(link['thread_id'])

    def test_missing_observer_is_unavailable_despite_fresh_activity(self):
        self.activity()
        self.assert_unavailable()

    def test_healthy_empty_observer_is_available(self):
        self.observation()
        feed = self.query()
        self.assertIs(feed['monitoring_available'], True)
        self.assertEqual(feed['sessions'], [])

    def test_failed_observation_hides_activity_and_navigation(self):
        for failure in ('missing', 'malformed', 'unavailable', 'conflict'):
            with self.subTest(failure=failure):
                self.source.with_name('conflict.json').unlink(missing_ok=True)
                self.observation(pending=True)
                self.assertEqual(self.query()['sessions'][0]['state'], 'NEEDS_ATTENTION')
                self.activity()
                if failure == 'missing':
                    self.source.unlink()
                elif failure == 'malformed':
                    self.source.write_text('{')
                elif failure == 'unavailable':
                    self.observation(available=False)
                else:
                    self.source.with_name('conflict.json').write_text('{"conflict":true}')
                self.assert_unavailable()

    def test_cached_observation_cannot_renew_its_lease(self):
        self.observation(pending=True)
        self.assertTrue(self.query()['monitoring_available'])
        self.advance(4999)
        self.assertEqual(self.query()['sessions'][0]['state'], 'NEEDS_ATTENTION')
        self.advance(1)
        self.activity()
        self.assert_unavailable()

    def test_pending_question_outlives_activity_and_fresh_clear_snapshot_clears_it(self):
        self.activity()
        for _ in range(34):
            self.observation(pending=True)
            feed = self.query()
            self.assertTrue(feed['monitoring_available'])
            self.assertEqual(feed['sessions'][0]['state'], 'NEEDS_ATTENTION')
            self.advance(4000)
        self.assertGreater(self.now, 120_000)
        self.observation()
        feed = self.query()
        self.assertTrue(feed['monitoring_available'])
        self.assertEqual(feed['sessions'], [])

    def test_missing_source_recovers_only_after_fresh_observation(self):
        self.assert_unavailable()
        self.observation(pending=True)
        self.assertEqual(self.query()['sessions'][0]['state'], 'NEEDS_ATTENTION')
        self.source.unlink()
        self.assert_unavailable()
        self.observation()
        self.assertTrue(self.query()['monitoring_available'])

    def test_unavailable_catalog_rejects_even_fresh_observer(self):
        self.observation(pending=True)
        (self.home / '.codex/state_5.sqlite').unlink()
        self.assert_unavailable()


if __name__ == '__main__':
    unittest.main()
