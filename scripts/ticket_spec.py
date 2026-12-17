"""工單欄位的共同定義。入口、派工、裝置及驗收都以原始工單為準。"""
import hashlib
import os
import re
import subprocess
import sys
from dataclasses import dataclass
from pathlib import Path

import project_checks


TIERS = {'簡單': '簡單', '简单': '簡單', '一般': '一般', '複雜': '複雜', '复杂': '複雜', '高風險': '高風險', '高风险': '高風險'}
TIER = re.compile(r'(?m)^- 分[級级][:：]\s*(' + '|'.join(TIERS) + r')\s*(?:[（(][^）)]*[）)])?\s*$')

REPOS = re.compile(r'(?m)^- 倉[：:][ \t]*`(/[^`\n]+)`[ \t]*$')
BRANCH = re.compile(r'(?m)^- (分支|目標分支|目标分支)[：:][ \t]*(.*)$')


def repos(text):
    return REPOS.findall(text.split('\n## 第 ', 1)[0])


def repo_path(text):
    paths = repos(text)
    return Path(paths[0]) if len(paths) == 1 else None


def repository(text):
    path = repo_path(text)
    if path is None or not path.is_dir():
        raise ValueError('缺少唯一有效的倉庫絕對路徑')
    return path.resolve()


def expected_branch(head):
    values = BRANCH.findall(head)
    if not values:
        return None
    if len(values) != 1:
        raise ValueError('分支只可指定一次')
    label, value = values[0]
    match = re.fullmatch(r'(?:(?:當前|当前)\s*)?`([^`\s]+)`(?:[（(，,。 ].*)?', value.strip())
    # 舊工單也用「分支」描述資料夾或 UI 分類。只有明確的名稱才約束 Git。
    if not match and label == '分支' and '`' not in value and re.search(r'[（(]', value):
        return None
    branch = match[1] if match else value.strip()
    if (not branch or branch.startswith('-') or any(ch.isspace() for ch in branch) or
            subprocess.run(['git', 'check-ref-format', 'refs/heads/' + branch], capture_output=True).returncode):
        raise ValueError('分支格式無效，請只指定一個本機分支名')
    return branch


def android_run_required(text):
    """缺上機欄時，只採用原工單「真機路徑」明列的 Android App 啟動步驟。"""
    head = text.split('\n## 第 ', 1)[0]
    if re.search(r'(?mi)^- (?:裝置|装置|平台|驗收端|验收端|上機|上机)[:：][ \t]*'
                 r'(?:否|無|无|不需要|不上機|不上机|iPhone Safari|H5|Web|Chrome)[ \t]*$', head):
        return False
    for section in re.findall(r'(?ms)^##[ \t]+真[機机]路[徑径][ \t]*\n(.*?)(?=^##[ \t]|\Z)', head):
        for step in re.findall(r'(?im)^-[ \t]+Android[ \t]*[:：]([^\n]+)', section):
            run = re.search(r'\bflutter[ \t]+run\b', step)
            if not run or re.search(r'(?i)\b(?:chrome|web-server|H5)\b|可[選选]|[僅仅]供[參参]考|[範范]例', step):
                continue
            if not re.search(r'不用|不要|不需|無需|无需|不上[機机]|禁止', step[:run.start()]):
                return True
    return False


def ticket_kind(text):
    """以原工單為準，退回紀錄中的範例不改變工單種類。"""
    head = text.split('\n## 第 ', 1)[0]
    if re.search(r'(?m)^- (?:類型|类型)[:：][ \t]*(?:取證|取证|補證|补证|接口取證|接口取证|專案對比|专案对比)', head):
        return 'evidence'
    if re.search(r'(?m)^- (?:類型|类型)[:：][ \t]*(?:驗證|验证)', head):
        return 'verify'
    return 'work'


def device_target(text):
    head = text.split('\n## 第 ', 1)[0]
    values = re.findall(r'(?m)^- (?:裝置|装置|平台|驗收端|验收端)[:：][ \t]*([^\n]+)', head)
    if any(re.match(r'iPhone Safari\b', v, re.I) for v in values):
        return 'safari'
    if any(re.search(r'\bapp\b|原生|客户端|客戶端', v, re.I) for v in values):
        return 'native'
    if any(re.fullmatch(r'H5|Web|Chrome', v.strip(), re.I) for v in values):
        return 'web'
    return ''


def device_policy(text, repo):
    """派工、工具分配、驗收共用。回傳施工是否上機和獨立驗收的上機要求。"""
    head = text.split('\n## 第 ', 1)[0]
    device = ticket_kind(head) == 'work' and bool(re.search(r'(?m)^- 施工上[機机][:：][ \t]*是[ \t]*$', head))
    never = re.search(r'(?m)^- (?:裝置|装置|平台|驗收端|验收端|上機|上机)[:：][ \t]*'
                      r'(?:否|無|无|不需要|不上機|不上机)[ \t]*$', head)
    must = (device or device_target(head) == 'safari'
            or re.search(r'(?m)^- 上[機机][:：][ \t]*(?:是|必須|必须|要)[ \t]*$', head)
            or (repo is not None and (Path(repo) / 'pubspec.yaml').is_file() and android_run_required(head)))
    if must and never:
        raise ValueError('同時要求上機和不上機，請確認單一驗收方式')
    return device, 'must' if must else 'never' if never else ''


class RevisionChanged(Exception):
    """本次派工所依據的工單已被替換。"""


class TicketRevision:
    """每次領單固定一版，只有本輪派工器自己追加的退回說明可以延續。"""

    def __init__(self, path, expected):
        self.path, self.sha = path, expected
        self.stamp = None
        self.check()

    def check(self, *, polling=False):
        try:
            info = self.path.stat()
            stamp = (info.st_ino, info.st_size, info.st_mtime_ns, info.st_ctime_ns)
            if not polling or self.stamp != stamp:
                if hashlib.sha256(self.path.read_bytes()).hexdigest() != self.sha:
                    raise RevisionChanged
                self.stamp = stamp
        except FileNotFoundError:
            raise RevisionChanged from None
        return self.sha

    def feedback(self, title, body):
        self.check()
        extra = f'\n## {title}\n{body.rstrip()}\n'.encode()
        # O_APPEND 避免讀取後有人補字時被這次回饋覆蓋，也不重建已移走的工單。
        with os.fdopen(os.open(self.path, os.O_RDWR | os.O_APPEND), 'r+b') as stream:
            original = stream.read()
            if hashlib.sha256(original).hexdigest() != self.sha:
                raise RevisionChanged
            if original.decode().rsplit('\n## ', 1)[-1].startswith(title + '\n'):
                return self.sha
            stream.write(extra)
        self.sha = hashlib.sha256(original + extra).hexdigest()
        return self.check()


@dataclass(frozen=True)
class Ticket:
    path: Path
    repo: Path
    wave: int
    tier: str
    verify: bool
    evidence: bool
    device: bool
    onsite: str
    files: tuple
    key: str
    requires: tuple | None = None
    expected_branch: str | None = None

    def branch(self):
        return 't/' + self.key

    def beside(self, prefix):
        return self.path.with_name(prefix + self.path.name)


def scope(head, repo):
    """工单「改的文件」清单里的路径（相对仓根）；有一条写得不合规矩就整份不算，回空。"""
    match = re.search(r'^- (?:改的文件|改的檔案)[:：][ \t]*(.*)$', head, re.M)
    if not match:
        return ()
    entries = [match[1]] if match[1] else []
    for line in head[match.end():].splitlines()[1:]:
        if not line.strip():
            continue
        if not line[0].isspace():
            if line.startswith(('- `', '* `')):
                return ()
            break
        if not re.match(r'^\s+[-*] ', line):
            return ()
        entries.append(line.strip()[2:].strip())
    paths = set()
    for entry in entries:
        item = re.fullmatch(r'(?:(?:新建|新增|修改|刪除|删除)\s*)?`([^`]+)`(?:\s*[（(][^）)]*[）)])?', entry)
        if not item or re.search(r'[*?{}\[\]]', item[1]):
            return ()
        path = (repo / item[1]).resolve()
        if repo not in path.parents or path.is_dir() or item[1].endswith('/'):
            return ()
        paths.add(str(path.relative_to(repo)))
    return tuple(sorted(paths))


def parse(plan):
    tickets = []
    for path in sorted(plan.glob('工單-*.md')):
        head = path.read_text().split('\n## 第 ', 1)[0]
        wave = re.search(r'(?m)^- 波次[:：][ \t]*([1-9][0-9]*)[ \t]*$', head)
        tier = TIER.search(head)
        kind = ticket_kind(head)
        evidence, verify = kind == 'evidence', kind != 'work'
        try:
            repo = repository(head)
            branch = expected_branch(head)
            device, onsite = device_policy(head, repo)
        except ValueError as error:
            raise ValueError(f'{path.name} {error}') from error
        needs = re.findall(r'(?m)^- 前置工[單单][:：][ \t]*(.*)$', head)
        if needs and (len(needs) != 1 or not re.fullmatch(r'(?:無|无|\d+(?:\s*[,，、]\s*\d+)*)', needs[0].strip())):
            raise ValueError(f'{path.name} 前置工單請列單號，如「- 前置工單：1、5」，獨立可寫「無」')
        requires = tuple(dict.fromkeys(re.findall(r'\d+', needs[0]))) if needs else None
        ticket = Ticket(path, repo, int(wave[1]) if wave else 1, TIERS[tier[1]] if tier else '一般', verify, evidence, device,
                              onsite, scope(head, repo),
                              hashlib.sha1(f'{plan.name}/{path.stem}'.encode()).hexdigest()[:12], requires, branch)
        if project_checks.PREPARATION.search(head) and not project_checks.defer_dependencies(ticket):
            raise ValueError(f'{path.name} 依賴準備只接受「禁止」，限靜態單且只修改一個版本清單檔')
        tickets.append(ticket)
    if not tickets:
        raise ValueError(f'沒有工單 {plan}')
    order = sorted(tickets, key=lambda t: (t.wave, t.path.name))
    dependencies(order)
    return order


def dependencies(order):
    """明列前置時只等指定工單和同檔寫入。未指定的只依本倉波次，跨倉依賴由工單明列。"""
    deps = {}
    for i, t in enumerate(order):
        before = order[:i]
        required = {u for u in before if not (t.verify or u.verify) and u.repo == t.repo and set(u.files) & set(t.files)}
        if t.requires is None:
            required.update(u for u in order if not u.verify and u.repo == t.repo and
                            (u.wave < t.wave or t.verify and u.wave == t.wave))
        for number in t.requires or ():
            matches = [u for u in order if u.path.stem.split('-')[1] == number]
            if len(matches) != 1 or matches[0] == t or matches[0].wave > t.wave:
                raise ValueError(f'{t.path.name} 前置工單 {number} 不存在、重號、指向自己或後一波')
            required.add(matches[0])
        deps[t.key] = [u for u in order if u in required]
    remaining = set(order)
    while remaining:
        ready = {t for t in remaining if not remaining.intersection(deps[t.key])}
        if not ready:
            raise ValueError('前置工單循環或與同檔順序衝突：' + '、'.join(sorted(t.path.name for t in remaining)))
        remaining -= ready
    return deps


def blocked_by(tickets, deps, stopped):
    """按實際前置關係向下傳播，回傳各工單被哪一張前置擋住。"""
    dead = {}
    while True:
        count = len(dead)
        for t in tickets:
            if t.key not in dead:
                failed = next((u for u in deps[t.key] if u.key in stopped or u.key in dead), None)
                if failed:
                    dead[t.key] = failed
        if len(dead) == count:
            return dead


def stage_policy(path, tree=None):
    """供 Bash 使用。所有欄位只當資料讀取，不作 shell 展開。"""
    text = path.read_text()
    repo = repository(text)
    if any(c in str(repo) for c in '\r\n\t'):
        raise ValueError('倉庫路徑含無效換行或分隔符')
    device, onsite = device_policy(text, repo)
    stack = project_checks.stack(tree or repo)
    target = device_target(text) or 'auto'
    # 只選技術棧共用的工具。上機工具由執行腳本按當輪角色追加。
    mcp = 'none'
    if stack == 'flutter':
        mcp = 'dart'
    elif stack in ('vue', 'react') and target != 'safari':
        mcp = 'chrome-devtools'
    return ticket_kind(text), str(int(device)), onsite or 'auto', target, stack, mcp, str(repo)


if __name__ == '__main__':
    try:
        print('\t'.join(stage_policy(Path(sys.argv[1]), os.getenv('TICKET_REVIEW_TREE'))))
    except (ValueError, OSError) as error:
        sys.exit(str(error))
