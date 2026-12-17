"""公開工單範例應能直接交給目前的預檢器、施工與驗收工具。"""
import hashlib
from pathlib import Path
import re
import sys
import tempfile
import unittest

HERE = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(HERE))
import ticket_spec as spec


class SpecChecks(unittest.TestCase):
    def setUp(self):
        tmp = HERE.parent / '.tmp'
        tmp.mkdir(exist_ok=True)
        folder = tempfile.TemporaryDirectory(dir=tmp, prefix='ticket-spec-')
        self.addCleanup(folder.cleanup)
        self.plan = Path(folder.name)
        self.repo = self.plan / 'sample project'
        self.repo.mkdir()
        self.path = self.plan / '工單-1-月份匯出.md'

    def test_published_templates(self):
        for file in ('README.md', 'docs/SKILL.md'):
            with self.subTest(file=file):
                doc = (HERE.parent / file).read_text()
                text = re.search(r'```markdown\n(.*?)\n```', doc, re.S)[1]
                self.path.write_text(text.replace('/絕對路徑/到/倉', str(self.repo)))
                ticket, = spec.parse(self.plan)
                self.assertEqual(ticket.repo, self.repo.resolve())
                self.assertEqual(ticket.files, ('src/export.js',))
                self.assertEqual(ticket.requires, ())
                self.assertEqual(ticket.tier, '一般')
                self.assertFalse(ticket.verify)
                self.assertEqual(spec.stage_policy(self.path)[4:6], ('generic', 'none'))

    def test_same_content_and_internal_feedback(self):
        original = b'work\n'
        self.path.write_bytes(original)
        revision = spec.TicketRevision(self.path, hashlib.sha256(original).hexdigest())
        other = self.plan / 'replacement'
        other.write_bytes(original)
        other.replace(self.path)
        revision.check(polling=True)
        once = revision.feedback('第 1 輪打回，只修本單範圍', '補證')
        self.assertEqual(once, revision.feedback('第 1 輪打回，只修本單範圍', '補證'))
        self.assertEqual(once, hashlib.sha256(self.path.read_bytes()).hexdigest())

    def test_external_edit_survives_feedback(self):
        self.path.write_bytes(b'old')
        revision = spec.TicketRevision(self.path, hashlib.sha256(b'old').hexdigest())
        self.path.write_bytes(b'new')
        with self.assertRaises(spec.RevisionChanged):
            revision.feedback('第 1 輪打回', '淘汰的舊要求')
        self.assertEqual(self.path.read_bytes(), b'new')
        self.path.unlink()
        with self.assertRaises(spec.RevisionChanged):
            revision.check()


if __name__ == '__main__':
    unittest.main()
