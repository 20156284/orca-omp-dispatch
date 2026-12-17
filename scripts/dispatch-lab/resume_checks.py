"""隔離測試交接與續跑。執行 python3 -B scripts/dispatch-lab/resume_checks.py。"""
import json
import os
import sys
import tempfile
import time
import unittest
import uuid
from contextlib import ExitStack
from pathlib import Path
from unittest.mock import Mock, patch

HERE = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(HERE))
import line


class ResumeChecks(unittest.TestCase):
    def setUp(self):
        stack = ExitStack()
        self.addCleanup(stack.close)
        tmp = HERE.parent / '.tmp/agentResume'
        tmp.mkdir(parents=True, exist_ok=True)
        root = Path(stack.enter_context(tempfile.TemporaryDirectory(dir=tmp)))
        self.plan = root / '需求-測試'
        self.plan.mkdir()
        self.a = self.ticket(1)
        self.watch = root / uuid.uuid4().hex
        line.keep(self.watch, dict(plan=str(self.plan), since=1, chat='stub', path=os.environ['PATH'],
                                   cli='', resumes=0, restarts=0))
        stack.enter_context(patch.dict(os.environ, ORCA_AGENT_SESSION_ID='stub', LINE_LINGER='10'))
        stack.enter_context(patch.object(line, 'WATCH', root))
        stack.enter_context(patch.object(line, 'watch_of', side_effect=lambda p: (self.watch, self.state())))
        stack.enter_context(patch.object(line.signal, 'signal'))
        stack.enter_context(patch.object(line.dispatch_usage, 'note', return_value=Mock()))
        stack.enter_context(patch.object(line.ticket_seal, 'sealed', return_value=None))
        stack.enter_context(patch.object(line.Owner, 'summary'))
        self.status = stack.enter_context(patch.object(line, 'item_status', return_value='in_progress'))
        self.send = stack.enter_context(patch.object(line.subprocess, 'run', return_value=Mock(returncode=0)))
        self.launch = stack.enter_context(patch.object(line, 'launch'))
        shadow = stack.enter_context(patch.object(line, 'Shadow')).return_value
        shadow.ensure.return_value = []
        shadow.ready.return_value = None

    def ticket(self, number):
        path = self.plan / f'工單-{number}-測試.md'
        path.write_text(f'- 倉：`{self.plan}`\n- 分級：一般\n- 類型：驗證\n- 前置工單：無\n## 驗收點\n1. 核對結果\n')
        return path.stem

    def state(self):
        return json.loads(self.watch.read_text())

    def block(self, *names):
        owner = line.Owner(self.plan)
        def handoff(ticket, *args):
            name = ticket.path.stem
            self.assertIn(name, names)
            owner.stops[name] = True
            owner.handoffs[name] = '補圖'
            owner.log('stopped', ticket, why='待核對', handoff='補圖')
            return 'stopped'
        owner.work = handoff
        owner.run()
        self.assertEqual(set(owner.stops), set(names))

    def test_mixed_external_and_bot_handoff(self):
        b = self.ticket(2)
        owner = line.Owner(self.plan)
        owner.stops = {self.a: True, b: True}
        owner.handoffs[self.a] = '補圖'
        owner.alert(line.parse(self.plan)[0], [])
        owner.report(0, 2)
        owner.notices.clear()
        owner.stops.pop(b)
        owner.report(1, 2)
        sent = [call for call in self.send.call_args_list if '請負責 Bot 接手' in call.args[0][1]]
        self.assertEqual(len(sent), 1)
        self.assertEqual(self.state()['notified'], [self.a])

    def test_failed_notice_retries_when_another_ticket_runs(self):
        self.send.return_value.returncode = 1
        self.block(self.a)
        self.send.return_value.returncode = 0
        self.assertEqual(self.send.call_count, 1)
        self.ticket(2)
        line.check(self.watch.name)
        owner = line.Owner(self.plan)
        owner.work = Mock(return_value='done')
        owner.run()
        self.assertEqual(self.send.call_count, 2)

    def test_legacy_state_ignores_known_skipped_but_picks_up_new(self):
        self.block(self.a)
        state = self.state()
        state['paused'].pop('known', None)
        line.keep(self.watch, state)
        b = self.ticket(2)
        ledger = self.plan / '事件.jsonl'
        rows = ledger.read_text().splitlines()
        rows.insert(-1, json.dumps(dict(e='skipped', ticket=b)))
        ledger.write_text('\n'.join(rows) + '\n')
        line.check(self.watch.name)
        self.launch.assert_not_called()
        self.ticket(3)
        line.check(self.watch.name)
        self.launch.assert_called_once()

    def test_new_ticket_with_unmet_dependencies_stays_parked(self):
        self.block(self.a)
        b = self.ticket(2)
        path = self.plan / (b + '.md')
        path.write_text(path.read_text().replace('前置工單：無', '前置工單：1'))
        line.check(self.watch.name)
        self.launch.assert_not_called()
        path.write_text(path.read_text().replace('前置工單：1', '前置工單：無'))
        line.check(self.watch.name)
        self.launch.assert_called_once()

    def test_new_ticket_after_owner_exit(self):
        self.block(self.a)
        self.ticket(2)
        line.check(self.watch.name)
        self.launch.assert_called_once()
        self.assertEqual(self.state()['keep'], {self.a: True})
        self.assertFalse(self.state()['resume_counts'])

    def test_new_ticket_while_lingering(self):
        owner = line.Owner(self.plan)
        def round_once(held):
            if owner.round.call_count == 2:
                self.assertEqual(held, {self.a: True})
                return 1, 1
            owner.stops = {self.a: True}
            owner.seen = line.marks(self.plan, owner.stops)
            owner.known = {self.a}
            return 0, 1
        owner.round = Mock(side_effect=round_once)
        def pause(seconds):
            if not (self.plan / '工單-2-測試.md').exists():
                self.ticket(2)
            clock.return_value += seconds
        with patch.object(time, 'time', return_value=100) as clock, patch.object(time, 'sleep', pause), patch.object(owner, 'log'):
            self.assertEqual(owner.run(stay=True), 0)
        self.assertFalse(owner.resume_counts)

    def test_partial_resume_does_not_notify_unchanged_ticket(self):
        b = self.ticket(2)
        self.block(self.a, b)
        initial = self.send.call_count
        (self.plan / f'解除阻塞-{b}.md').write_text('已補')
        line.check(self.watch.name)
        self.launch.assert_called_once()
        owner = line.Owner(self.plan)
        owner.work = Mock(return_value='done')
        owner.run()
        self.assertEqual([c.args[0].path.stem for c in owner.work.call_args_list], [b])
        self.assertGreater(initial, 0)
        self.assertEqual(self.send.call_count, initial)
        line.check(self.watch.name)
        self.launch.assert_called_once()

    def test_no_launch_on_closed_item(self):
        self.block(self.a)
        self.status.return_value = 'done'
        self.ticket(2)
        line.check(self.watch.name)
        self.launch.assert_not_called()


if __name__ == '__main__':
    unittest.main()
