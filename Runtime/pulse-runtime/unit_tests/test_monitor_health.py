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
        feed = self.query()
        self.assertEqual(feed['sessions'][0]['state'], 'NEEDS_ATTENTION')
        self.assertEqual(feed['valid_for_ms'], 1)
        self.advance(1)
        self.activity()
        self.assert_unavailable()

    def test_observation_expires_during_catalog_lookup(self):
        for method in ('getActivityNow', 'getActivityChatLink'):
            with self.subTest(method=method):
                self.observation(pending=True)
                self.advance(4900)
                def slow_names(now, wanted):
                    self.advance(100)
                    return {}
                with patch.object(self.monitor.catalog, 'names', side_effect=slow_names):
                    if method == 'getActivityNow':
                        feed = self.query()
                        self.assertFalse(feed['monitoring_available'])
                        self.assertEqual(feed['sessions'], [])
                    else:
                        link = self.query(method, {'session_id': self.session})
                        self.assertIsNone(link['thread_id'])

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

    def test_transient_catalog_lock_preserves_sessions_and_recovers(self):
        self.activity()
        self.observation(pending=False)
        feed = self.query()
        self.assertTrue(feed['monitoring_available'])
        self.assertEqual(len(feed['sessions']), 1)

        self.advance(1000)
        with patch('session_catalog.sqlite3.connect', side_effect=sqlite3.OperationalError('database is locked')):
            self.assert_unavailable()

        self.observation(pending=False)
        recovered = self.query()
        self.assertTrue(recovered['monitoring_available'])
        self.assertEqual(len(recovered['sessions']), 1)


class ObserverReliabilityTests(unittest.TestCase):
    def test_sigterm_is_clean_only_when_zero_pending(self):
        import queue
        import select
        import signal
        import threading
        import types
        import desktop_native_v3 as v3

        def run_wait(status):
            fake_event = types.SimpleNamespace(
                ident=4242,
                filter=select.KQ_FILTER_PROC,
                flags=0,
                fflags=select.KQ_NOTE_EXIT | v3.NOTE_EXITSTATUS,
                data=status,
            )
            fake_kq = unittest.mock.MagicMock()
            fake_kq.control.side_effect = [None, [fake_event]]
            with patch('desktop_native_v3.select.kqueue', return_value=fake_kq):
                watch = v3.ExitWatch(4242)
                try:
                    return watch.wait(), watch.exited
                finally:
                    watch.close()

        for sigterm_status in (signal.SIGTERM, (128 + signal.SIGTERM) << 8, 0):
            clean, exited = run_wait(sigterm_status)
            self.assertTrue(exited)
            self.assertTrue(clean)
        for non_clean_status in (signal.SIGKILL, 1 << 8):
            clean, exited = run_wait(non_clean_status)
            self.assertTrue(exited)
            self.assertFalse(clean)

        class CohortStub:
            def __init__(self):
                self.source_id = 'b' * 32
                self.closed_calls = []

            def publish(self, available, pending, closed=False, required=False):
                if required:
                    self.closed_calls.append((available, pending, closed))
                return True

        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'desktop.json'
            for has_pending, expected_closed in ((False, True), (True, False)):
                inbox = queue.Queue()
                failed = v3.FailureSignal()
                stopped = threading.Event()
                clean_exit = threading.Event()
                clean_exit.set()
                cohort = CohortStub()
                if has_pending:
                    frame = json.dumps({
                        'id': 7,
                        'method': 'item/commandExecution/requestApproval',
                        'params': {'threadId': 't1', 'turnId': 'u1'},
                    }).encode() + b'\n'
                    inbox.put(('server', frame))
                stopped.set()
                v3.observe_stream(inbox, failed, stopped, path, 'a' * 32,
                                  cohort=cohort, clean_exit=clean_exit)
                self.assertEqual(cohort.closed_calls[-1][2], expected_closed)

    def test_json_frames_ignores_long_keys_in_discarded_subtrees(self):
        from desktop_json_stream import FrameError, JsonFrames

        frames = JsonFrames(metadata_limit=8192)
        long_key = 'k' * 2048
        ignored_line = json.dumps({
            'method': 'turn/completed',
            'params': {'threadId': 'thread-1', 'turn': {'id': 'turn-1', 'status': 'completed'}},
            'extra': {long_key: 'ignored'},
        }).encode() + b'\n'
        messages = list(frames.feed(ignored_line))
        self.assertEqual(len(messages), 1)
        self.assertEqual(messages[0]['method'], 'turn/completed')

        with self.assertRaises(FrameError):
            list(frames.feed(json.dumps({long_key: 1}).encode() + b'\n'))

    def test_partial_frame_grace_window_holds_availability_within_1s(self):
        import queue
        import threading
        import desktop_native_v3 as v3

        class RecordingCohort:
            def __init__(self):
                self.source_id = 'c' * 32
                self.states = []

            def publish(self, available, pending, closed=False, required=False):
                self.states.append((available, closed, required))
                return True

        now_value = [10.0]

        def fake_monotonic():
            return now_value[0]

        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp) / 'desktop.json'
            cohort = RecordingCohort()
            inbox = queue.Queue()
            failed = v3.FailureSignal()
            stopped = threading.Event()
            inbox.put(('server', b'{"method":"turn/started","params":{}}\n'))

            orig_get = inbox.get

            def scripted_get(block=True, timeout=.25):
                if not block:
                    return orig_get(block=False)
                try:
                    return orig_get(timeout=0)
                except queue.Empty:
                    step = len(cohort.states)
                    if step == 1 and now_value[0] == 10.0:
                        inbox.put(('server', b'{"method":"item/started"'))
                        now_value[0] = 10.2
                        return orig_get(timeout=0)
                    if step == 1 and now_value[0] == 10.2:
                        now_value[0] = 10.6
                        raise queue.Empty
                    if step == 1 and now_value[0] == 10.6:
                        now_value[0] = 11.3
                        raise queue.Empty
                    stopped.set()
                    raise queue.Empty

            inbox.get = scripted_get
            with patch('desktop_native_v3.time.monotonic', side_effect=fake_monotonic):
                v3.observe_stream(inbox, failed, stopped, path, 'a' * 32, cohort=cohort)
            non_required = [available for available, _closed, req in cohort.states if not req]
            self.assertEqual(non_required, [True, False])

    def test_prepare_launch_source_rotates_past_32_archives(self):
        from desktop_cohort import prepare_launch_source, private_write

        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            source = root / 'desktop.json'
            app_pid = os.getpid()
            app_birth = 'b' * 32
            closed = {
                'version': 3,
                'source_id': 'a' * 32,
                'app_pid': app_pid,
                'app_birth': app_birth,
                'sequence': 2,
                'timestamp_ms': 1000,
                'writers': [{
                    'source_id': 'e' * 32,
                    'pid': app_pid + 1,
                    'birth': 'c' * 32,
                    'child_pid': app_pid + 2,
                    'child_birth': 'd' * 32,
                    'sequence': 2,
                    'timestamp_ms': 1000,
                    'available': True,
                    'closed': True,
                    'pending': [],
                    'slot': 0,
                    'generation': 1,
                }],
                'retired': [0] * 32,
            }
            private_write(source, closed)
            for idx in range(32):
                generation = f'{idx:032x}'
                old = root / ('desktop.json.previous-' + generation)
                private_write(old, {**closed, 'source_id': generation})
                os.utime(old, (1000 + idx, 1000 + idx))
            note = root / 'desktop.json.previous-recovery-notes'
            note.write_text('keep')
            unrelated = root / ('desktop.json.previous-' + 'f' * 32)
            private_write(unrelated, {'note': 'keep'})
            for keep in (note, unrelated):
                os.utime(keep, (1, 1))
            with patch('desktop_cohort.births', return_value={}):
                before = set(root.iterdir())
                prepare_launch_source(source, dry_run=True)
                self.assertEqual(set(root.iterdir()), before)
                prepare_launch_source(source)
            self.assertEqual(note.read_text(), 'keep')
            self.assertEqual(json.loads(unrelated.read_text()), {'note': 'keep'})
            remaining = set(root.glob('desktop.json.previous-*')) - {note, unrelated}
            self.assertEqual(len(remaining), 17)
            self.assertTrue((root / ('desktop.json.previous-' + 'a' * 32)).exists())
            self.assertFalse((root / f'desktop.json.previous-{0:032x}').exists())
            self.assertTrue((root / f'desktop.json.previous-{31:032x}').exists())

    def test_valid_listen_args_accepts_trailing_flags_and_rejects_non_stdio(self):
        import desktop_native_v3 as v3

        self.assertTrue(v3.valid_listen_args([]))
        self.assertTrue(v3.valid_listen_args(['--listen', 'stdio://', '--analytics-default-enabled']))
        self.assertTrue(v3.valid_listen_args(['--listen=stdio://', '--analytics-default-enabled']))
        self.assertFalse(v3.valid_listen_args(['--listen']))
        self.assertFalse(v3.valid_listen_args(['--listen', 'ws://127.0.0.1:9000']))
        self.assertFalse(v3.valid_listen_args(['--listen=ws://127.0.0.1:9000']))
        self.assertFalse(v3.valid_listen_args(['--listen', 'stdio://', '--listen', 'tcp://127.0.0.1:9000']))

    def test_desktop_entry_admits_in_bundle_helper_and_rejects_nested_cli(self):
        import desktop_entry
        import subprocess as sp

        app_pid = 100
        ppid = os.getppid()
        with patch.object(desktop_entry.observer, 'birth', return_value='b' * 32):
            self.assertTrue(desktop_entry._owned_by_desktop(str(ppid), 'b' * 32))
            self.assertFalse(desktop_entry._owned_by_desktop(str(ppid), 'c' * 32))
            self.assertFalse(desktop_entry._owned_by_desktop(str(ppid), None))

            helper_out = f'{ppid} {app_pid} /Applications/ChatGPT.app/Contents/Frameworks/ChatGPT Helper.app/Contents/MacOS/ChatGPT Helper\n'
            with patch('desktop_entry.subprocess.run', return_value=sp.CompletedProcess([], 0, helper_out, '')):
                self.assertTrue(desktop_entry._owned_by_desktop(str(app_pid), 'b' * 32))
                self.assertFalse(desktop_entry._owned_by_desktop(str(app_pid), 'c' * 32))

            real_layout = ('/Applications/ChatGPT.app/Contents/Frameworks/Codex Framework.framework/'
                           'Versions/123/Helpers/Codex (Aperitif).app/Contents/MacOS/Codex (Aperitif)')
            for executable, expected in ((real_layout, True),
                                         ('/Applications/ChatGPT.app/Contents/Resources/diagnostic', False)):
                result = sp.CompletedProcess([], 0, f'{ppid} {app_pid} {executable}\n', '')
                with patch('desktop_entry.subprocess.run', return_value=result):
                    self.assertEqual(desktop_entry._owned_by_desktop(str(app_pid), 'b' * 32), expected)

            cli_out = f'{ppid} {app_pid} /Applications/ChatGPT.app/Contents/Resources/codex-cli/CodexCLI.app/Contents/MacOS/codex\n'
            with patch('desktop_entry.subprocess.run', return_value=sp.CompletedProcess([], 0, cli_out, '')):
                self.assertFalse(desktop_entry._owned_by_desktop(str(app_pid), 'b' * 32))

            shell_out = f'{ppid} {app_pid} /bin/zsh\n'
            with patch('desktop_entry.subprocess.run', return_value=sp.CompletedProcess([], 0, shell_out, '')):
                self.assertFalse(desktop_entry._owned_by_desktop(str(app_pid), 'b' * 32))


if __name__ == '__main__':
    unittest.main()
