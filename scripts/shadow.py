"""影子仓：业务仓旁边一个只在本机、没有远端的 git 仓，给派工用；原仓不提交。

分支 real 是原仓工作树的现况，main 是已合并工单的主线；影子仓自己的 index 对着原仓工作树。
槽位是影子仓的连结工作树，每个仓固定几个、轮流用，里面的编译产出留着。
槽位一律游离 HEAD：分支只在裸仓里用 update-ref 动，工作树里不建、不切分支（负责程序由 Bot 起，没有动分支的口令）。"""
import contextlib
import fcntl
import json
import os
import re
import signal
import subprocess
import time
from contextlib import contextmanager
from dataclasses import dataclass
from pathlib import Path

SETTINGS = json.loads(Path(__file__).with_name('line.json').read_text())


class GitError(RuntimeError):
    pass


class SyncConflict(RuntimeError):
    """人工改动和已合并的工单改到同一段。"""

    def __init__(self, files):
        super().__init__('、'.join(files))
        self.files = files


def checkpoint(name):
    # 只给中断恢复的测试用：走到指定位置就当场退出
    if os.environ.get('LINE_DIE_AT') == name:
        os._exit(137)


def held(lock):
    """这个锁文件有没有进程抱着（负责程序活着就一直抱着自己需求目录的锁）。"""
    try:
        handle = open(lock)
    except OSError:
        return False
    with handle:
        try:
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        except BlockingIOError:
            return True
        return False


def born(pid):
    """这个进程的启动时间，不在了回空。"""
    return subprocess.run(['/bin/ps', '-p', str(pid), '-o', 'lstart='], capture_output=True, text=True).stdout.strip()


def run(command, cwd, ok=(0,), stdin=None):
    done = subprocess.run(command, cwd=cwd, capture_output=True, text=True, input=stdin, errors='replace')
    if done.returncode not in ok:
        raise GitError(f"{' '.join(map(str, command[:6]))} 退出码 {done.returncode}：{done.stderr.strip()[-400:]}")
    return done


@dataclass
class Slot:
    shadow: 'Shadow'
    index: int
    path: Path
    handle: object
    branch: str = None

    def git(self, *args, ok=(0,)):
        return run(['git', '-C', str(self.path), *args], self.path, ok)

    def mark(self):
        """记着这个槽位现在做的是哪条分支。"""
        return self.shadow.home / f'slot-{self.index}.branch'

    def merging(self):
        return (Path(self.git('rev-parse', '--absolute-git-dir').stdout.strip()) / 'MERGE_HEAD').exists()

    def kept(self):
        """原仓忽略、只为编译带进来的文件（pubspec.lock 之类）：槽位里对它们的改动不算数。"""
        return self.git('ls-files', '-ci', '--exclude-standard', '-z').stdout.split('\0')[:-1]

    def dirty(self):
        """工作树里和最后一个提交不一样的文件，带进来的忽略文件不算。"""
        lines = self.git('status', '--porcelain', '-z', '--no-renames').stdout.split('\0')[:-1]
        return {line[3:] for line in lines} - set(self.kept())

    def restore(self):
        self.git('checkout', '-q', 'HEAD', '--', '.')
        self.git('clean', '-fdq')

    def unkeep(self):
        """带进来的忽略文件在槽位里的改动不算数，还原成提交里的版本。"""
        kept = self.kept()
        if kept:
            self.git('checkout', '-q', 'HEAD', '--', *kept)

    def save(self, message):
        """槽位里的改动由脚本提交到这张单的分支，没有改动回 None；合并进行中一定提交。"""
        merging = self.merging()
        # 合并进行中主线可能带来这些文件的新版本，不能还原
        if not merging:
            self.unkeep()
        self.git('add', '-A')
        if not merging and self.git('diff', '--cached', '--quiet', ok=(0, 1)).returncode == 0:
            return None
        self.git('commit', '-q', '-m', message)
        commit = self.git('rev-parse', 'HEAD').stdout.strip()
        self.shadow.git('update-ref', f'refs/heads/{self.branch}', commit)
        return commit

    def occupy(self, pid=None):
        """记下正在这个槽位里干活的程序（进程号加启动时间，免得认错重用的号）；不带参数是清掉。"""
        note = self.shadow.home / f'slot-{self.index}.json'
        if pid:
            note.write_text(json.dumps(dict(pid=pid, born=born(pid))))
        else:
            note.unlink(missing_ok=True)

    def evict(self):
        """上一个负责程序被杀后，它的工人可能还在这个槽位里写：先收掉。"""
        note = self.shadow.home / f'slot-{self.index}.json'
        if not note.is_file():
            return
        worker = json.loads(note.read_text())
        for sign in (signal.SIGTERM, signal.SIGKILL):
            if born(worker['pid']) != worker['born']:
                break
            with contextlib.suppress(ProcessLookupError):
                os.killpg(worker['pid'], sign)
            deadline = time.time() + 5
            while born(worker['pid']) == worker['born'] and time.time() < deadline:
                time.sleep(0.2)
        note.unlink(missing_ok=True)

    def start(self, branch, base):
        """切到这张单的分支；base 给 None 是接着已有的分支做。上一个占用者被杀时留下的半成品先记在它自己的分支上。
        回这张单自己有没有留下半成品。"""
        # 建工作樹留給工人執行，不讓排程器卡在某個倉的 Git 操作上。
        if not (self.path / '.git').exists():
            with self.shadow.queue():
                self.shadow.git('worktree', 'prune')
                self.shadow.git('worktree', 'add', '-q', '--detach', str(self.path), 'main')
        self.evict()
        if self.merging():
            self.git('merge', '--abort')
        self.branch = self.mark().read_text() if self.mark().is_file() else None
        left = self.save('中断时的半成品') if self.branch else self.restore()
        mine, self.branch = self.branch == branch, branch
        if base:
            self.shadow.git('update-ref', f'refs/heads/{branch}', base)
        self.mark().write_text(branch)
        self.git('checkout', '-q', '--detach', branch)
        self.git('clean', '-fdq')
        return bool(left) and mine and not base

    def merge_main(self):
        """把主线并进这张单的分支，冲突留在文件里等工人解决；回有冲突的文件。"""
        # 槽位里装依赖时改过的 pubspec.lock 之类先还原，免得挡住主线带来的新版本
        self.unkeep()
        self.git('merge', '--no-commit', '--no-ff', 'main', ok=(0, 1))
        return self.git('diff', '--name-only', '--diff-filter=U').stdout.split('\n')[:-1]

    def unresolved(self, files):
        return [f for f in files if (self.path / f).is_file()
                and re.search(r'(?m)^(<<<<<<<|>>>>>>>) ', (self.path / f).read_text(errors='replace'))]

    def sweep(self):
        """收掉工作目录还在这个槽位里的 dart 程序（flutter run 和它起的 devtools）：槽位这时只有自己在用，剩下的都是这张单留下的。"""
        listed = subprocess.run(['/usr/sbin/lsof', '-a', '-d', 'cwd', '-c', 'dart', '-Fpn'], capture_output=True, text=True).stdout
        pid = None
        for line in listed.splitlines():
            if line.startswith('p'):
                pid = int(line[1:])
            elif line.startswith('n') and self.path in (Path(line[1:]), *Path(line[1:]).parents):
                with contextlib.suppress(ProcessLookupError):
                    os.kill(pid, signal.SIGTERM)

    def release(self):
        self.sweep()
        self.handle.close()


class Shadow:
    def __init__(self, repo):
        self.repo = Path(repo).resolve()
        self.home = self.repo.parent / '.shadow' / (self.repo.name + '.git')

    def git(self, *args, tree=False, ok=(0,), stdin=None):
        command = ['git', '--git-dir', str(self.home)] + (['--work-tree', str(self.repo)] if tree else [])
        return run(command + list(args), self.repo if tree else self.home, ok, stdin)

    def changed(self, branch):
        """这条分支从主线分出来之后改了哪些文件。"""
        return set(self.git('diff', '--name-only', f'main...{branch}').stdout.split('\n')[:-1])

    def rev(self, name):
        return self.git('rev-parse', '-q', '--verify', name, ok=(0, 1)).stdout.strip() or None

    @contextmanager
    def queue(self):
        """每个仓一条队：动 main、real、原仓工作树和登记表的操作都在这把锁里。"""
        self.home.parent.mkdir(exist_ok=True)
        with open(self.home.parent / (self.repo.name + '.lock'), 'w') as handle:
            fcntl.flock(handle, fcntl.LOCK_EX)
            # 上一个持锁的进程被杀时可能留下 index.lock；现在只有自己在用这个 index
            (self.home / 'index.lock').unlink(missing_ok=True)
            yield

    def check_branch(self, expected):
        """只讀原倉的分支名。不同分支可以指向同一個提交，不能以提交號代替。"""
        if not expected:
            return
        actual = run(['git', 'symbolic-ref', '-q', 'HEAD'], self.repo, ok=(0, 1)).stdout.strip()
        if actual != 'refs/heads/' + expected:
            current = actual.removeprefix('refs/heads/') or 'detached HEAD'
            raise GitError(f'原倉分支要求 {expected}，目前 {current}。保留成果，未切換分支；請核對後續跑')

    def ensure(self, expected=None):
        """没有影子仓就建；再把原仓和主线对齐。回被人工改动挡住、没能写回原仓的文件。"""
        with self.queue():
            self.check_branch(expected)
            if not (self.home / 'HEAD').is_file():
                run(['git', 'init', '-q', '--bare', '-b', 'main', str(self.home)], self.home.parent)
                # 影子仓推不出去、只在本机，自己的 hook 和身份；全局忽略名单不套用，免得漏掉仓里的 test/
                for key, value in (('core.hooksPath', str(self.home / 'hooks')), ('core.excludesFile', os.devnull),
                                   ('user.name', 'shadow'), ('user.email', 'shadow@local')):
                    self.git('config', key, value)
                (self.home / 'info' / 'exclude').write_text('\n'.join(SETTINGS['exclude']) + '\n')
            return self._settle(expected)

    def _snapshot(self):
        """原仓工作树现况记成 real 上的一个提交；没变化不记。"""
        self.git('add', '-A', tree=True)
        keep = sorted({str(p.relative_to(self.repo)) for pattern in SETTINGS['keep'] for p in self.repo.glob(pattern)
                       if p.is_file() or p.is_symlink()})
        if keep:
            self.git('add', '-f', '--', *keep, tree=True)
        tree, real = self.git('write-tree').stdout.strip(), self.rev('real')
        if real and self.rev('real^{tree}') == tree:
            return real
        commit = self.git('commit-tree', tree, *(['-p', real] if real else []), '-m', '原仓改动' if real else '原仓现况').stdout.strip()
        self.git('update-ref', 'refs/heads/real', commit)
        return commit

    def _upstream(self):
        """原仓自己的提交版本记成 upstream（只取最新一个提交），工单里说的 HEAD 指它；原仓没有提交就用第一次记下的现况。"""
        head = (self.repo / '.git').exists() and run(['git', '-C', str(self.repo), 'rev-parse', '-q', '--verify', 'HEAD'],
                                                     self.repo, ok=(0, 1)).stdout.strip()
        if head and head != self.rev('upstream'):
            self.git('fetch', '-q', '--depth', '1', '--no-tags', self.repo.as_uri(), '+HEAD:refs/heads/upstream')
        elif not head and not self.rev('upstream'):
            self.git('update-ref', 'refs/heads/upstream', self.rev('real'))

    def _merge_tree(self, ours, theirs):
        done = self.git('merge-tree', '--write-tree', '--name-only', ours, theirs, ok=(0, 1))
        lines = done.stdout.split('\n')
        return lines[0], [] if done.returncode == 0 else lines[1:lines.index('', 1)]

    def _sync_in(self, real=None):
        real, main = real or self._snapshot(), self.rev('main')
        if main and real != main and self.rev('real^{tree}') == self.rev('main^{tree}'):
            # 人工撤回了冲突的编辑，内容与主线一致，不制造一次无效合并。
            self.git('update-ref', 'refs/heads/real', main)
            return
        base = self.git('merge-base', main, real).stdout.strip() if main else None
        if base == real:
            return
        if not main or base == main:
            self.git('update-ref', 'refs/heads/main', real)
            return
        tree, conflicts = self._merge_tree(main, real)
        if conflicts:
            raise SyncConflict(conflicts)
        commit = self.git('commit-tree', tree, '-p', main, '-p', real, '-m', '并入原仓的人工改动').stdout.strip()
        self.git('update-ref', 'refs/heads/main', commit)

    def _write_back(self, main=None, expected=None, check=None):
        """把原仓工作树从 real 带到指定提交。动到的文件被人工改过就一个都不写，回这些文件。"""
        self.check_branch(expected)
        real, main = self.rev('real'), main or self.rev('main')
        if self.rev('real^{tree}') != self.rev(main + '^{tree}'):
            self.git('update-index', '-q', '--refresh', tree=True, ok=(0, 1))
            if check:
                check()
            done = self.git('read-tree', '-m', '-u', real, main, tree=True, ok=(0, 1, 128))
            if done.returncode:
                blocked = re.findall(r"'(.+?)'", done.stderr)
                if not blocked:
                    raise GitError(done.stderr.strip()[-400:])
                return sorted(set(blocked))
        if real != main:
            self.git('update-ref', 'refs/heads/real', main)
        return []

    def _settle(self, expected=None):
        """原仓的人工改动收进主线，主线上已合并的改动写回原仓；回被挡住的文件，原仓里它们原样留着。"""
        try:
            self._sync_in()
        except SyncConflict as conflict:
            return conflict.files
        finally:
            self._upstream()
        return self._write_back(expected=expected)

    def merge(self, branch, retry=False, expected=None, check=None):
        """主线快进到这张单并写回原仓，回（提交，被人工改动挡住没写回的文件）。
        主线已经往前走了就不动、回 None：调用方先把主线并进分支、过了闸再来，主线上每一步都是验过的内容。"""
        with self.queue():
            self.check_branch(expected)
            main, tip = self.rev('main'), self.rev(branch)
            # 先看派工期间原仓的改动。不能自动合并的留在原仓，由人处理；
            # 能合并的也必须先进入主线，再由调用方对合并版本过闸、按需重验。
            real = self._snapshot()
            if real != main or retry:
                _, conflicts = self._merge_tree(tip, real)
                if conflicts:
                    return tip, conflicts
            try:
                self._sync_in(real)
            except SyncConflict as conflict:
                return tip, conflict.files
            self._upstream()
            main = self.rev('main')
            if self.git('merge-base', '--is-ancestor', tip, main, ok=(0, 1)).returncode:
                if self.git('merge-base', '--is-ancestor', main, tip, ok=(0, 1)).returncode:
                    return None
                target = tip
            else:
                target = main
            checkpoint('merged')
            # 写回被挡时不发布这张单，下次直接重试。写回后若中断，real 已指向
            # 受验提交，下次 ensure 会把 main 快进到它。
            if check:
                check()
            blocked = self._write_back(target, expected, check)
            if not blocked and target != main:
                self.git('update-ref', 'refs/heads/main', target)
            return target, blocked

    def claim(self, prefer=None):
        """只試領一次。續跑優先找回原槽位，未領到的工單留在排程器內。"""
        every = range(1, SETTINGS['slots'] + 1)
        wanted = [i for i in every if prefer and (mark := self.home / f'slot-{i}.branch').is_file() and mark.read_text() == prefer]
        for index in wanted or every:
            handle = open(self.home / f'slot-{index}.lock', 'a')
            try:
                fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
            except BlockingIOError:
                handle.close()
                continue
            return Slot(self, index, self.repo.parent / f'.wt-{self.repo.name}-{index}', handle)
        return None

    def _intents(self):
        path = self.home / 'intents.json'
        data = json.loads(path.read_text()) if path.is_file() else {'next': 1, 'items': []}
        # 负责程序已经不在的登记不算数，免得挡住别人；它重跑时会重新排队
        data['items'] = [item for item in data['items'] if held(item['owner'])]
        return path, data

    def _store(self, path, data):
        fresh = path.with_suffix('.new')
        fresh.write_text(json.dumps(data, ensure_ascii=False))
        fresh.replace(path)

    def intend(self, key, name, files, owner):
        """一张单可以开工时登记要改的文件，先登记的先做。"""
        with self.queue():
            path, data = self._intents()
            if not any(item['key'] == key for item in data['items']):
                data['items'].append(dict(key=key, name=name, files=sorted(files), owner=str(owner), order=data['next']))
                data['next'] += 1
            self._store(path, data)

    def ready(self, key):
        """比自己先登记、又改同一个文件的单都结束了才轮到；回挡着自己的那张单，没有回 None。"""
        with self.queue():
            _, data = self._intents()
            mine = next(item for item in data['items'] if item['key'] == key)
            return next((item['name'] for item in data['items']
                         if item['order'] < mine['order'] and set(item['files']) & set(mine['files'])), None)

    def finish(self, key):
        with self.queue():
            path, data = self._intents()
            data['items'] = [item for item in data['items'] if item['key'] != key]
            self._store(path, data)
