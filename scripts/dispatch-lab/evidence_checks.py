"""只用臨時工單和實際驗收器，檢查續行要求與中斷後的目視證據。"""
import base64
import os
from pathlib import Path
import subprocess
import sys
import tempfile
from types import SimpleNamespace
import unittest
from unittest.mock import patch

SCRIPTS = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(SCRIPTS))
import line


class EvidenceChecks(unittest.TestCase):
    def setUp(self):
        lab = SCRIPTS.parent / '.tmp' / 'agentEvidence'
        lab.mkdir(parents=True, exist_ok=True)
        self.addCleanup(self.remove_empty, lab)
        tmp = tempfile.TemporaryDirectory(dir=lab)
        self.addCleanup(tmp.cleanup)
        self.home = Path(tmp.name)
        self.enterContext(patch.dict(os.environ, HOME=tmp.name, TICKET_SESSION='', TICKET_REVIEW_ID=''))
        self.ticket = SimpleNamespace(path=self.home / '工單-1-檢查.md')
        self.slot = SimpleNamespace(path=self.home)
        self.owner = object.__new__(line.Owner)
        self.review = self.home / ('審查-' + self.ticket.path.name)

    @staticmethod
    def remove_empty(lab):
        for folder in (lab, lab.parent):
            try:
                folder.rmdir()
            except OSError:
                break

    def test_continuations(self):
        self.review.write_text('過\n- 驗收點 1｜通過｜`echo OK`\n- 驗收點 2｜通過｜`git diff`\n')
        for extra, error in [('   `npm test` exit=0', '未取得本輪指定命令'),
                             ('   - 和設計稿對比，差距 2dp 以內', '目視證據不足'),
                             ('   1. run.log 異常 0 次', '要求零異常')]:
            with self.subTest(extra=extra):
                self.ticket.path.write_text('## 驗收點\n1. 核對結果\n' + extra +
                                            '\n2. 其他檢查\n## 驗收命令\n- 逐像素目視\n')
                checked = self.owner.asked(self.ticket, self.slot)
                self.assertEqual(len(checked['points']), 2)
                self.assertEqual(checked['points'][1], '2. 其他檢查')
                result = subprocess.run([sys.executable, '-B', SCRIPTS / 'ticket-quality.py',
                                         'lint', self.ticket.path], cwd=self.home, text=True,
                                        capture_output=True, env=dict(os.environ, TICKET_SLOT='1'))
                self.assertEqual(result.returncode, 1, result.stderr)
                self.assertIn(error, result.stdout)
                self.assertEqual(set(checked['passed']), {'2'})

    def test_resume_visual(self):
        self.ticket.path.write_text('## 驗收點\n1. 目視對比\n2. 其他檢查\n')
        folder = Path('證據') / self.ticket.path.stem
        (self.home / folder).mkdir(parents=True)
        image = base64.b64decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk'
                                 '+A8AAQUBAScY42YAAAAASUVORK5CYII=')
        screen = self.home / folder / 'screen.png'
        screen.write_bytes(image)
        (self.home / folder / 'ref.png').write_bytes(image)
        note = self.home / ('解除阻塞-' + self.ticket.path.name)
        quote = f'間距一致 `{folder}/ref.png` `{folder}/screen.png`'
        note.write_text('A1｜通過｜' + quote + '\n')
        self.review.write_text('過\n- 驗收點 1｜通過｜負責人目視：' + quote +
                               '\n- 驗收點 2｜通過｜`git diff`\n')
        logged = self.owner.asked(self.ticket, self.slot)['passed']
        self.assertEqual(set(logged), {'1', '2'})
        seen = dict(approved=True, review=dict(points=logged))
        self.assertTrue(self.owner.approved(self.ticket, self.slot, seen))
        for change in ('stale', 'replaced', 'removed'):
            with self.subTest(change=change):
                if change == 'stale':
                    os.utime(note, (1, 1))
                elif change == 'replaced':
                    screen.write_bytes(image + b'changed')
                    note.touch()
                else:
                    note.unlink()
                self.assertFalse(self.owner.approved(self.ticket, self.slot, seen))
                keep, redo = self.owner.carried(self.ticket, self.slot, seen['review'], incoming=True)
                self.assertEqual(set(keep), {'2'})
                self.assertEqual(set(redo), {'1'})


if __name__ == '__main__':
    unittest.main()
