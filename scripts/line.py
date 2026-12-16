"""一条需求的负责程序（新线）：按清单排先后，每张单在自己的槽位里施工、过编译闸、独立验收（高风险再加验），脚本提交、合并、写回原仓。

施工和验收沿用 ticket-run.sh，换到槽位里跑。进度只记在需求目录的 事件.jsonl，重跑按它接着做。
start 在背景起负责程序并登记 Orca 预检，check 是预检本身：负责程序死了直接拉起，不叫醒 Bot。
有单停下时，工单被改过或写了解除阻塞就自动续跑：负责程序先守半小时，之后交给预检。"""
import fcntl
import hashlib
import json
import os
import re
import shutil
import signal
import subprocess
import sys
import threading
import time
import uuid
from concurrent.futures import FIRST_COMPLETED, ThreadPoolExecutor, wait
from dataclasses import dataclass
from fnmatch import fnmatch
from pathlib import Path

import dispatch_usage
import ticket_seal
from shadow import SETTINGS, Shadow, checkpoint, held

HERE = Path(__file__).parent
POLICY = json.loads((HERE / 'routing.json').read_text())
TIERS = {'簡單': '簡單', '简单': '簡單', '一般': '一般', '複雜': '複雜', '复杂': '複雜', '高風險': '高風險', '高风险': '高風險'}
TIER = re.compile(r'(?m)^- 分[級级][:：]\s*(' + '|'.join(TIERS) + r')\s*(?:[（(][^）)]*[）)])?\s*$')
PASS = ('过', '過')
ERROR = re.compile(r'^\s*error • (.+?) • (\S+?):\d+:\d+ • (\S+)\s*$', re.M)
REJECT_TYPE = re.compile(r'(?m)^\s*(?:[-*]\s*)?(?:\*\*)?打回[類类]型(?:\*\*)?[：:]\s*(?:\*\*)?(介面|界面|邏輯|逻辑)')
IMPORT = re.compile(r'''(?m)^\s*(?:import|export|part)\s+['"]([^'"]+)['"]''')
# 注释、日志调用、日志工具的 import：改动只有这些行就不会改变行为
QUIET = re.compile(r'''(?i)^\s*(?:$|//|/\*|\*|#|import\s+['"][^'"]*log[^'"]*['"];\s*$'''
                   r'''|(?:await\s+)?(?:print|debugPrint|log|logger\.\w+|Log\w*\.\w+|console\.\w+)\s*\()''')
WATCH = Path.home() / '.omp/run/line-watch'
PATROL = Path.home() / '.omp/run/plan-patrol'
KEEP = ('HOME', 'PATH', 'USER', 'LOGNAME', 'SHELL', 'LANG', 'TERM')
ALERT = ('新線異常 {key}。只讀 ~/.omp/run/line-watch/{key} 取得需求目錄 plan 和異常說明 alert；檔案不存在就不動作。'
         '讀需求目錄 事件.jsonl 最後 20 行和 line.run.log 末尾，在原對話向用戶報告卡在哪張單、原因、需要誰做什麼。不改代碼、不改工單、不重跑。')
# 写进 Orca 事项的进度；字样对上 dispatch_usage.STAGES，事项标题前缀才会跟着换
SAY = {
    'waiting': lambda name, more: f'排隊：{name} 等 {more["on"]}',
    'stage': lambda name, more: {'--single-review': '開始驗收 ', '複核': '開始複核 ', '抽查': '開始抽查 '}.get(more['mode'], '施工 ') + name,
    'reviewed': lambda name, more: f'驗收結論「{more["verdict"]}」：{name}',
    'carried': lambda name, more: f'{name} 沿用上一輪已通過的驗收點 {"、".join(more["points"])}，只驗其餘的',
    'second': lambda name, more: f'{more["stage"]}結論「{more["verdict"]}」：{name}',
    'sealed': lambda name, more: f'沿用舊線的封存 {name}，不重做',
    'back': lambda name, more: {'reject': '打回 ', 'gate': '編譯閘退回 ', 'conflict': '合併衝突交回施工 '}[more['kind']] + name,
    'recheck': lambda name, more: f'開始驗收 {name}：主線併入了相關改動，重驗受影響的部分',
    'static': lambda name, more: f'{name} 靜態驗收，不上機：{more["why"]}',
    'resumed': lambda name, more: f'自動續跑（第 {more["count"]} 次）：{"、".join(more["by"])} 有人處理過',
    'exhausted': lambda name, more: f'自動續跑已 {more["count"]} 次，不再自動恢復，之後要手動續跑',
    'merged': lambda name, more: f'合併並寫回 {name}',
    'verified': lambda name, more: f'驗證通過 {name}',
    'held': lambda name, more: f'{name} 已合併，原倉這些檔有人工改動、沒有覆蓋：' + '、'.join(more['files']),
    'stopped': lambda name, more: f'停下 {name}：{more["why"]}',
    'skipped': lambda name, more: f'跳過 {name}：{more["why"]}',
}
# 汇总里每张单最后走到哪，按它最后一个这类事件写
FINAL = {'merged': lambda row: '通過，已合併', 'applied': lambda row: '通過，已合併並寫回原倉',
         'held': lambda row: '通過，已合併；原倉這些檔有人工改動、沒有覆蓋：' + '、'.join(row['files']),
         'verified': lambda row: '驗證通過', 'sealed': lambda row: '通過（舊線已封存）',
         'stopped': lambda row: '停下：' + row['why'], 'skipped': lambda row: '跳過：' + row['why']}
SECOND = ('只讀{stage}。工單 {ticket}；送驗 diff {folder}/送驗.diff；證據目錄 {folder}。不看別人的審查結論，按原需求逐條核對實作和證據。'
          '你在腳本給這張單的工作樹 {tree} 裡：工單、回執、證據、diff 裡出現的真倉路徑 {repo} 一律換成它再讀，真倉不讀。'
          '「不同意」只限：驗收點沒做到、功能錯誤、溢出或運行時報錯、安全問題；注釋、文檔、證據整理、命名這類不影響運行的寫在「建議」，首行仍寫「同意」。'
          '第一行只寫「同意」或「不同意」，之後列依據；不寫檔。')
CARRY = ('上一輪驗收已判通過、腳本核對過仍然有效的驗收點：{points}（受驗的代碼沒變、這幾點的工單文字沒變、引用的證據原件都在且沒被改過）。'
         '這幾點不重驗、不重新取證、不重做操作，把下面各行原樣抄進審查；只驗其餘的驗收點，結論按全部驗收點下。\n{rows}')
# 依赖档：并进来的改动没动到实际依赖和验收入口就不算和在途的单有关
DEPS = {'pubspec.yaml', 'pubspec.lock'}


class Stop(RuntimeError):
    """这张单停下等人，原因就是这句话。"""


@dataclass(frozen=True)
class Ticket:
    path: Path
    repo: Path
    wave: int
    tier: str
    verify: bool
    device: bool
    onsite: str
    files: tuple
    key: str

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
        repos = re.findall(r'(?m)^- 倉：`(/[^`\n]+)`[ \t]*$', head)
        if len(repos) != 1 or not Path(repos[0]).is_dir():
            raise ValueError(f'{path.name} 缺少唯一有效的倉庫絕對路徑')
        repo = Path(repos[0]).resolve()
        wave = re.search(r'(?m)^- 波次[:：][ \t]*([1-9][0-9]*)[ \t]*$', head)
        tier = TIER.search(head)
        # 补证、接口取证、专案对比和验证一样只验不改
        verify = bool(re.search(r'(?m)^- (?:類型|类型)：(?:驗證|验证|補證|补证|接口取證|接口取证|專案對比|专案对比)', head))
        device = not verify and '- 施工上機：是' in head.splitlines()
        # 上不上机工单头说了算：never 是标了不上机，must 是明说要上机；都没写由改动内容定
        never = re.search(r'(?m)^- (?:裝置|装置|平台|驗收端|验收端|上機|上机)：\s*(?:否|無|无|不需要|不上機|不上机)\s*$', head)
        must = device or re.search(r'(?m)^- (?:上機|上机)：\s*(?:是|必須|必须|要)\s*$|^- (?:裝置|装置)：\s*iPhone Safari', head)
        tickets.append(Ticket(path, repo, int(wave[1]) if wave else 1, TIERS[tier[1]] if tier else '一般', verify, device,
                              'never' if never else 'must' if must else '', scope(head, repo),
                              hashlib.sha1(f'{plan.name}/{path.stem}'.encode()).hexdigest()[:12]))
    if not tickets:
        raise ValueError(f'沒有工單 {plan}')
    return sorted(tickets, key=lambda t: (t.wave, t.path.name))


def flutter(slot):
    sdk = slot.path / '.fvm/flutter_sdk/bin/flutter'
    return str(sdk) if sdk.exists() else 'flutter'


def quiet(diff):
    """改动的行是不是只有注释、日志调用和日志工具的 import。跨行的日志调用不认，照常上机。"""
    lines = [line[1:] for line in diff.splitlines() if line[:1] in ('+', '-') and not line.startswith(('+++', '---'))]
    return bool(lines) and all(QUIET.match(line) for line in lines)


def marks(plan, stops):
    """停下的单现在的样子，{单名: [工单哈希, 解除阻塞说明的哈希]}。只有停在阻塞的才看解除阻塞说明，空的说明不算。"""
    seen = {}
    for name, blocked in stops.items():
        note = plan / f'解除阻塞-{name}.md'
        seen[name] = [ticket_seal.digest(plan / f'{name}.md'),
                      ticket_seal.digest(note) if blocked and note.is_file() and note.stat().st_size else None]
    return seen


def imports(root, name, package):
    """这个 dart 文件直接引用的仓内文件（相对仓根）。"""
    path = root / name
    if path.suffix != '.dart' or not path.is_file():
        return set()
    found = set()
    for target in IMPORT.findall(path.read_text(errors='replace')):
        if package and target.startswith(f'package:{package}/'):
            found.add('lib/' + target.split('/', 1)[1])
        elif ':' not in target:
            found.add(os.path.normpath(Path(name).parent / target))
    return found


def resolved(lock):
    """pubspec.lock 里各套件解析出的版本和来源，{套件: 内容}；dependency 一行只说谁要它，不算。"""
    body = lock.split('\npackages:\n', 1)[-1].split('\nsdks:\n', 1)[0] + '\n'
    return {name: re.sub(r'(?m)^    dependency: .*\n', '', block) for name, block in re.findall(r'(?m)^  (\S+):\n((?:    .*\n)+)', body)}


def dev_only(old, new):
    """pubspec.yaml 两个版本除了 dev_dependencies 一段以外是不是一样。"""
    rest = lambda text: re.sub(r'(?m)^dev_dependencies:.*\n(?:(?:[ \t#].*)?\n)*', '', text + '\n')
    return rest(old) == rest(new)


def flaws(plan, tickets):
    """开工前挑出写得不合规矩的工单，回问题清单。分级和验收点只查从没派过的需求（用量账本里没有它的行），旧需求照收。"""
    names = {t.path.stem for t in tickets}
    fresh = not any(row.get('plan') == str(plan) and row.get('ticket') in names for row in ticket_seal.rows())
    found = []
    for t in tickets:
        head = t.path.read_text().split('\n## 第 ', 1)[0]
        if not t.verify and not t.files:
            found.append(f'{t.path.name}：「改的文件」清單是空的或寫法不合規矩（只查不改請標「- 類型：驗證」）')
        if fresh and (len(re.findall(r'(?m)^- 分[級级][:：]', head)) != 1 or not TIER.search(head)):
            found.append(f'{t.path.name}：表頭要有剛好一行分級，只寫一般或高風險，例如「- 分級：一般」')
        if fresh and subprocess.run([sys.executable, '-B', HERE / 'ticket-quality.py', 'points', t.path],
                                    capture_output=True, text=True).stdout.strip() in ('', '0'):
            found.append(f'{t.path.name}：要有「## 驗收點」並逐條編號列出，每條寫清預期結果')
    return found


def old_line(plan, repos):
    """不能和新线同仓并跑的程序（进程号和命令行开头）：还在这条需求或这些仓上跑的旧线派工；这条需求还没上过新线时，
    命令行带着它的别的程序也算（旧线派工被杀后留下的工人还在原仓里写）。自己和上层入口不算。"""
    rows = [row.split(None, 2) for row in subprocess.run(
        ['/bin/ps', '-axww', '-o', 'pid=,ppid=,command='], capture_output=True, text=True,
        env=dict(os.environ, LC_ALL='en_US.UTF-8')).stdout.splitlines()]
    parent = {int(row[0]): int(row[1]) for row in rows}
    mine, pid = set(), os.getpid()
    while pid > 1 and pid not in mine:
        mine.add(pid)
        pid = parent.get(pid, 0)
    here = lambda command: re.search(re.escape(str(plan)) + r'(?:[\s/]|$)', command, re.I)
    there = lambda command: any(re.search(re.escape(str(repo)) + r'/?(?:\s|$)', command, re.I) for repo in repos)
    fresh = not (plan / '事件.jsonl').exists()
    return [f'{row[0]} {row[2]}'[:150] for row in rows if len(row) == 3 and int(row[0]) not in mine and (
        here(row[2]) or there(row[2]) if re.search(r'plan-(?:dispatch|group)\.py ', row[2]) else fresh and here(row[2]))]


class Owner:
    def __init__(self, plan):
        self.plan = Path(plan).resolve()
        self.ledger = self.plan / '事件.jsonl'
        self.guard = threading.Lock()
        self.children = {}
        self.shadows = {}
        self.said = []
        # 这一轮停下的单：单名对「是不是停在阻塞」
        self.stops = {}
        self.resumes = 0

    def log(self, event, ticket=None, **more):
        row = dict(at=round(time.time(), 2), e=event, **({'ticket': ticket.path.stem} if ticket else {}), **more)
        with self.guard:
            with self.ledger.open('a') as out:
                out.write(json.dumps(row, ensure_ascii=False) + '\n')
            print(time.strftime('%F %T'), event, row.get('ticket', ''), json.dumps(more, ensure_ascii=False) if more else '', flush=True)
        if event in SAY:
            text = SAY[event](row.get('ticket'), more)
            dispatch_usage.note(self.plan, text)
            # 收尾回报带上要人处理的几种
            if event in ('stopped', 'skipped', 'held'):
                self.said.append(text)

    def rows(self):
        return [json.loads(line) for line in self.ledger.read_text().splitlines()] if self.ledger.is_file() else []

    def past(self):
        """各单上次走到哪：done 是合并、验过或旧线封存过，last 是最后一个 built、passed、back，
        review 是最后一次验收结论，second 是最后一次加验结论。"""
        seen = {}
        for row in self.rows():
            mine = seen.setdefault(row.get('ticket'), {})
            if row['e'] in ('merged', 'verified', 'sealed'):
                mine['done'] = True
            elif row['e'] in ('built', 'passed', 'back'):
                mine['last'] = row
            elif row['e'] in ('reviewed', 'second'):
                mine['review' if row['e'] == 'reviewed' else 'second'] = row
        return seen

    def halt(self, *_):
        for child in list(self.children.values()):
            try:
                os.killpg(child.pid, signal.SIGTERM)
            except ProcessLookupError:
                pass
        # 人叫停的记成收尾，预检不会再把它拉起来
        with self.ledger.open('a') as out:
            out.write(json.dumps(dict(at=round(time.time(), 2), e='finished', outcome='收到停止信號'), ensure_ascii=False) + '\n')
        os._exit(143)

    def summary(self, head):
        """需求目录的 匯總.md：结果、每张单最后走到哪、加验报告、累计用量。"""
        last = {}
        for row in self.rows():
            if row.get('ticket') and row['e'] in FINAL:
                last[row['ticket']] = row
        reports = sorted(self.plan.glob('複核-*.md')) + sorted(self.plan.glob('抽查-*.md'))
        (self.plan / '匯總.md').write_text('\n'.join([
            f'# {self.plan.name}', '', head, '',
            *(f'- {t.name} · ' + (FINAL[last[t.stem]['e']](last[t.stem]) if t.stem in last else '未完成')
              for t in sorted(self.plan.glob('工單-*.md'))),
            *(['', '## 排查紀錄', '', *(f'- {report.name}' for report in reports)] if reports else []),
            *dispatch_usage.usage_summary(self.plan), '', '逐步紀錄見 事件.jsonl，模型及會話見 用量.md。']) + '\n')

    def report(self, done, total):
        """收尾：写汇总，事项改状态，结果送回原对话一次（有单停下时这就是阻塞通知）；全部完成就收掉预检、需求目录归档。"""
        stopped = [text for text in self.said if text.startswith('停下')]
        blocked = bool(stopped) and all('阻塞' in text for text in stopped)
        mark = self.plan / '.orca-事項'
        mine = len((mark.read_text() if mark.is_file() else '').split()) > 1
        outcome = '全部完成' if done == total else f'暫停：{total - done} 張沒做完'
        text = '\n'.join([f'新線{outcome}（完成 {done}/{total}）', *self.said])
        self.summary(f'新線{outcome}（完成 {done}/{total}）')
        # 只有停下的单全是外部阻塞才设等待；其余是 Bot 该动手，保持进行中
        sent = dispatch_usage.note(self.plan, text, status='done' if done == total else 'waiting' if blocked else 'in-progress',
                                   reason=text, lead='外部' if blocked else '' if done == total and mine else '等Bot')
        if sent:
            sent.result()
        home = self.plan
        # 有单停下时预检留着，等人处理后自动续跑；全部完成就收掉预检，需求目录移到工作区的 _archive 留档
        if done == total:
            unwatch(self.plan)
            folder = self.plan.parent.parent / '_archive'
            folder.mkdir(exist_ok=True)
            home = self.plan.rename(folder / (self.plan.name + ('' if not (folder / self.plan.name).exists() else '-' + uuid.uuid4().hex[:10])))
        if sent:
            subprocess.run([HERE / 'orca-report.sh', f'{text}\n需求：{home}\n匯總：{home}/匯總.md\n逐步紀錄：{home}/事件.jsonl\n'
                            + ('' if done == total else
                               '停下的單：阻塞的寫好 解除阻塞-<工單名>.md，其餘的改好工單（加驗不同意的把決定寫進工單），之後會自動續跑，'
                               f'{SETTINGS["resume_hours"]} 小時內有效，不用另下命令，也不要另派一份。沒改就不會重跑。'
                               f'要立刻手動續跑：{HERE / "plan-run.sh"} {self.plan}')])

    def route(self, ticket):
        """这张单的分级、各阶段角色和打回次数，第一次派工时定下（omp-stage.py 按它选模型）。负责人改过工单，次数归零。"""
        path = ticket.beside('.路由-').with_suffix('.json')
        if not path.exists():
            rule = POLICY['tiers'][ticket.tier]
            state = dict(tier=ticket.tier, reason='新線按表頭', policy=POLICY['policy'], arm='control', audit=rule['audit'],
                         review2=bool(rule.get('review2')), upgraded=[], rejects=0, created=time.time(),
                         roles={'施工': rule['施工'], '驗收': rule['驗收'], '取證': 'task', '診斷': 'slow', '顧問': 'advisor',
                                '抽查': 'slow', '複核': 'advisor'})
            dispatch_usage.event(ticket.path, '首次派工', tier=ticket.tier)
        else:
            state = json.loads(path.read_text())
            if state.get('rejects_sha') in (None, ticket_seal.digest(ticket.path)):
                return state
            state.update(rejects=0, gate=0)
            del state['rejects_sha']
        self.keep(ticket, state)
        return state

    def keep(self, ticket, state):
        ticket.beside('.路由-').with_suffix('.json').write_text(json.dumps(state, ensure_ascii=False, sort_keys=True, indent=1) + '\n')

    def spawn(self, ticket, slot, mode, command, env):
        """在槽位里跑一个阶段的子程序到结束，回（退出码，它印的内容）；负责程序收到停止信号时它一起停。"""
        began = time.time()
        child = subprocess.Popen(command, env=env, cwd=slot.path, stdout=subprocess.PIPE, text=True, start_new_session=True)
        self.children[child.pid] = child
        slot.occupy(child.pid)
        self.log('stage', ticket, mode=mode, pid=child.pid)
        said = child.communicate()[0].strip()
        del self.children[child.pid]
        slot.occupy()
        self.log('stage_done', ticket, code=child.returncode, head=said.split('\n', 1)[0], seconds=round(time.time() - began, 1))
        return child.returncode, said

    def stage(self, ticket, slot, mode, note='', static=''):
        """在槽位里跑 ticket-run.sh 的一个阶段，回（退出码，它印的结论第一行）。note 是只给这次验收的交代，static 是静态验收的原因。"""
        # 上一个负责程序被杀时留下的工单锁；它的工人在领槽位时已经收掉
        shutil.rmtree(self.plan / f'.{ticket.path.stem}.lock', ignore_errors=True)
        # TICKET_REAL_GUARD、TICKET_LOOK_CAP 给 will-hooks 的 ticket-guard：拦往原仓写、拦没进展的反复读元素
        env = dict(os.environ, TICKET_SLOT='1', TICKET_REVIEW_TREE=str(slot.path), TICKET_REAL_REPO=str(ticket.repo),
                   TICKET_REAL_GUARD=str(ticket.repo), TICKET_LOOK_CAP=str(SETTINGS['look_cap']),
                   LINE_EVENTS=str(self.plan / '事件'), TICKET_REVIEW_NOTE=note, TICKET_STATIC='1' if static else '',
                   TICKET_SCOPE=json.dumps([str(slot.path / name) for name in ticket.files]))
        return self.spawn(ticket, slot, mode, [str(HERE / 'ticket-run.sh'), '--sync', mode, str(ticket.path)], env)

    def prepare(self, slot):
        """Flutter 仓的槽位先装好依赖，自检和编译闸才跑得起来。"""
        config, lock = slot.path / '.dart_tool/package_config.json', slot.path / 'pubspec.lock'
        if not (slot.path / 'pubspec.yaml').is_file():
            return
        if config.is_file() and not (lock.is_file() and lock.stat().st_mtime > config.stat().st_mtime):
            return
        for extra in (['--offline'], []):
            if subprocess.run([flutter(slot), 'pub', 'get', *extra], cwd=slot.path, capture_output=True, timeout=600).returncode == 0:
                return
        raise Stop('槽位裝不了依賴，flutter pub get 失敗')

    def errors(self, slot, rev):
        """这个版本 lib 下的 error，记（文件、代码、消息）不看行号，按内容存着不重算。不是 Flutter 仓、闸关着或跑不起来回 None。"""
        if not POLICY.get('compile_gate', True) or not (slot.path / 'pubspec.yaml').is_file() or not (slot.path / 'lib').is_dir():
            return None
        cache = slot.shadow.home / 'gate' / (slot.git('rev-parse', rev + '^{tree}').stdout.strip() + '.json')
        if cache.is_file():
            return {tuple(found) for found in json.loads(cache.read_text())}
        elsewhere = slot.git('rev-parse', rev).stdout != slot.git('rev-parse', 'HEAD').stdout
        if elsewhere:
            slot.git('checkout', '-q', '--detach', rev)
        try:
            result = subprocess.run([flutter(slot), 'analyze', '--no-pub', '--no-fatal-infos', '--no-fatal-warnings', 'lib'],
                                    cwd=slot.path, capture_output=True, text=True, timeout=600)
        except (OSError, subprocess.TimeoutExpired):
            return None
        finally:
            if elsewhere:
                slot.git('checkout', '-q', '-')
        # 有 issue 时总数印在 stderr
        if not re.search(r'(?m)^\s*(?:\d+ issues? found|No issues found)', result.stdout + result.stderr):
            return None
        found = sorted({(file, code, message) for message, file, code in ERROR.findall(result.stdout)})
        cache.parent.mkdir(exist_ok=True)
        fresh = cache.with_suffix(f'.{threading.get_ident()}.new')
        fresh.write_text(json.dumps(found, ensure_ascii=False))
        fresh.replace(cache)
        return set(found)

    def back(self, ticket, state, kind, title, body):
        """把退回的原因追加成工单最后一节，交回施工；路由档记下工单的新哈希，续跑不会把次数归零。"""
        if not ticket.path.read_text().rsplit('\n## ', 1)[-1].startswith(title + '\n'):
            with ticket.path.open('a') as out:
                out.write(f'\n## {title}\n{body.rstrip()}\n')
        state['rejects_sha'] = ticket_seal.digest(ticket.path)
        self.keep(ticket, state)
        self.log('back', ticket, kind=kind)

    def gate(self, ticket, slot, state):
        """编译闸：和分出来的那个主线版本比新增的 error。清单内的退回施工、回 True；清单外的停下；没有新增回 False。"""
        after = self.errors(slot, 'HEAD')
        before = after is not None and self.errors(slot, slot.git('merge-base', 'main', 'HEAD').stdout.strip())
        if after is None or before is None:
            return False
        added = sorted(after - before)
        outside = sorted({file for file, _, _ in added} - set(ticket.files))
        if outside:
            raise Stop('編譯閘：新增 error 落在清單外：' + '、'.join(outside) + '，不開審查員')
        if not added:
            return False
        state['gate'] = state.get('gate', 0) + 1
        if state['gate'] >= 3:
            self.keep(ticket, state)
            raise Stop(f'編譯閘第 {state["gate"]} 次擋下（新增 {len(added)} 個 error），停下由負責人查因')
        self.back(ticket, state, 'gate', f'第 {state["gate"]} 輪編譯閘退回，只修本單範圍（不算打回）',
                  ''.join(f'- {file}：{message}（{code}）\n' for file, code, message in added))
        return True

    def touched(self, ticket, since):
        """since 之后这张单的会话碰原仓路径的工具调用次数（用量账本里记的）。"""
        return int(subprocess.run([sys.executable, '-B', HERE / 'omp-stage.py', 'real-touch', ticket.path, str(since)],
                                  capture_output=True, text=True).stdout.strip() or 0)

    def depends(self, slot, old):
        """old 之后并进来的 pubspec 改动有没有动到实际依赖或验收入口。只改 dev_dependencies、原有套件解析出的版本都没变、
        增减的套件 lib/ 和 tool/（验收入口）都没引用，才算没动到；核不出来的一律当动到。"""
        show = lambda name: [slot.git('show', f'{rev}:{name}', ok=(0, 128)).stdout for rev in (old, 'HEAD')]
        before, after = map(resolved, show('pubspec.lock'))
        if (not before or not after or not dev_only(*show('pubspec.yaml'))
                or any(after.get(name, block) != block for name, block in before.items())):
            return True
        moved = sorted(set(before) ^ set(after))
        return bool(moved) and bool(slot.git('grep', '-lE', 'package:(' + '|'.join(map(re.escape, moved)) + ')/', 'HEAD', '--', 'lib', 'tool',
                                             ok=(0, 1)).stdout)

    def related(self, ticket, slot, old='HEAD^1'):
        """old 之后并进来的主线改动里和这张单有关的文件：同一个文件、和本单的 dart 文件互相直接引用的、全仓共用的设定。
        依赖档的改动没动到实际依赖和验收入口就不算共用设定有变。"""
        incoming = slot.git('diff', '--name-only', old, 'HEAD').stdout.split('\n')[:-1]
        pubspec = slot.path / 'pubspec.yaml'
        package = (re.search(r'(?m)^name:\s*(\S+)', pubspec.read_text()) or [None, None])[1] if pubspec.is_file() else None
        mine = set(ticket.files)
        used = set().union(*(imports(slot.path, name, package) for name in mine))
        calm = DEPS if DEPS & set(incoming) and not self.depends(slot, old) else set()
        return sorted(name for name in incoming if name in mine | used or imports(slot.path, name, package) & mine
                      or name not in calm and any(fnmatch(name, pattern) for pattern in SETTINGS['shared']))

    def build(self, ticket, slot, conflict):
        """施工并由脚本提交。施工上机的单带着模拟器做，其余只写代码；验收一律另外独立做。"""
        began = time.time()
        for _ in range(1 + SETTINGS['worker_retries']):
            if self.stage(ticket, slot, '--build-only' if ticket.device else '--write-only')[0] == 0:
                break
        else:
            raise Stop(f'施工沒做完，見 {ticket.path.stem}.run.log')
        touched = self.touched(ticket, began)
        if touched:
            raise Stop(f'施工會話碰了原倉 {touched} 次，改動可能直接落在原倉、沒有經過驗收，請核對 事件/{ticket.path.stem}.jsonl')
        left = slot.unresolved(conflict)
        if left:
            slot.git('merge', '--abort')
            raise Stop('合併衝突沒解決：' + '、'.join(left))
        slot.save(f'{ticket.path.stem} 施工')
        changed = slot.shadow.changed(ticket.branch())
        if not changed:
            raise Stop('工人沒有改動任何檔案')
        if changed - set(ticket.files):
            raise Stop('改了清單外的檔：' + '、'.join(sorted(changed - set(ticket.files))))
        self.log('built', ticket, commit=slot.shadow.rev(ticket.branch()))
        checkpoint('built')

    def asked(self, ticket, slot):
        """工单各验收点的文字（points），和现在这份审查里判通过的逐点行连同证据原件的哈希（passed）。"""
        # TICKET_SLOT：照新线的规矩挑，依据里自己写了没验成的通过行不收
        done = subprocess.run([sys.executable, '-B', HERE / 'ticket-quality.py', 'rows', ticket.path], cwd=slot.path, capture_output=True, text=True,
                              env=dict(os.environ, TICKET_SLOT='1'))
        return json.loads(done.stdout) if done.returncode == 0 else dict(points=[], passed={})

    def carried(self, ticket, slot, review):
        """上一次验收判通过、现在还站得住的验收点，{编号: 原行}：受验的代码没变（同一个提交，或之后并进来的改动和本单的文件无关）、
        这一点在工单里的文字没变、引用的证据原件都在而且没被改过。"""
        kept = (review or {}).get('points')
        if not kept or review['commit'] != slot.git('rev-parse', 'HEAD').stdout.strip() and (
                not ticket.files or self.related(ticket, slot, review['commit'])):
            return {}
        now = self.asked(ticket, slot)['points']
        return {n: row['line'] for n, row in kept.items() if now[int(n) - 1:int(n)] == [row['point']]
                and all(Path(path).exists() and sha in (None, ticket_seal.fingerprint(path)) for path, sha in row['files'].items())}

    def judge(self, ticket, slot, note='', review=None):
        """独立验收，回（退出码，结论）。审查员改了槽位里的文件、写了原仓或拿原仓当依据，结论作废、重验一次。
        review 是上一次验收的记录：没有别的交代时，里面还站得住的已通过验收点交给审查员沿用，只验其余的。"""
        folder = self.plan / '證據' / ticket.path.stem
        folder.mkdir(parents=True, exist_ok=True)
        diff = slot.shadow.git('diff', f'main...{ticket.branch()}').stdout
        (folder / '送驗.diff').write_text(diff)
        # 上不上机：工单头说了算；没写的，改动只有日志和注释就静态验收
        static = ('工單標了不上機' if ticket.onsite == 'never'
                  else '改動只有日誌、註釋' if not ticket.onsite and not ticket.verify and quiet(diff) else '')
        if static:
            self.log('static', ticket, why=static)
        keep = {} if note else self.carried(ticket, slot, review)
        if keep:
            order = sorted(keep, key=int)
            self.log('carried', ticket, points=order)
            note = CARRY.format(points='、'.join(order), rows='\n'.join(keep[n] for n in order))
        for _ in range(2):
            began = time.time()
            code, head = self.stage(ticket, slot, '--single-review', note, static)
            changed = sorted(slot.dirty())
            if changed:
                slot.restore()
            touched = self.touched(ticket, began)
            if not changed and not touched:
                return code, head
            self.log('void', ticket, changed=changed, touched=touched)
        raise Stop('驗收兩次都改了工作樹、寫了原倉或拿原倉當依據，結論作廢')

    def rule(self, ticket, slot, state, code, head):
        """按验收结论走：过回 False；打回把意见追加进工单、回 True 交回施工；其余停下。"""
        review = ticket.beside('審查-')
        # 没判过的把已通过的验收点连同证据原件的哈希记下，同一版本再验时核对后沿用
        kept = {} if head in PASS else self.asked(ticket, slot)['passed']
        self.log('reviewed', ticket, verdict=head, commit=slot.shadow.rev(ticket.branch()), sha=ticket_seal.digest(ticket.path),
                 **({'points': kept} if kept else {}))
        if code:
            raise Stop(f'驗收沒有完成，見 {review.name}')
        if head in PASS:
            check = subprocess.run([sys.executable, '-B', HERE / 'omp-stage.py', 'dart-check', ticket.path], capture_output=True, text=True)
            if check.returncode:
                raise Stop(f'判過但 Dart MCP 證據不夠（{check.stdout.strip()}），見 {review.name}')
            return False
        text = review.read_text()
        if head.startswith(('需改工單', '需改工单')) or head == '打回' and re.search(r'(?m)^\s*(?:需改工單|需改工单)', text):
            raise Stop(f'要改工單清單，不自動返工，見 {review.name}')
        if head != '打回':
            raise Stop(f'驗收結論「{head}」，請核對 {review.name}')
        if ticket.verify:
            raise Stop(f'驗證單被打回，不自動重驗；請另開修復單，見 {review.name}')
        found = REJECT_TYPE.search(text)
        kind = '邏輯' if found and found[1] in ('邏輯', '逻辑') else '介面'
        state.update(rejects=state.get('rejects', 0) + 1, reject_types=state.get('reject_types', []) + [kind])
        dispatch_usage.event(ticket.path, '打回', type=kind, written=bool(found), rejects=state['rejects'], check=ticket.path.name)
        if state['rejects'] >= 3:
            self.keep(ticket, state)
            raise Stop(f'第三次打回，停下由負責人查因，見 {review.name}')
        self.back(ticket, state, 'reject', f'第 {state["rejects"]} 輪打回，只修本單範圍', text)
        return True

    def second(self, ticket, slot, state):
        """通过后的加验，规矩照旧线：高风险必做复核，其余按 routing.json 的比例抽查，加验的人看不到审查结论。
        同一次验收已经同意的不重做；回「不同意」就停下，负责人把决定写进工单后从施工重来。"""
        mine = [row for row in self.rows() if row.get('ticket') == ticket.path.stem]
        review = next((row for row in reversed(mine) if row['e'] == 'reviewed' and row['verdict'] in PASS), None)
        if not review:
            return
        said = {row['stage']: row['verdict'] for row in mine if row['e'] == 'second' and row['review'] == review['at']}
        # 路由档在需求目录里可被手改：复核和抽查率不低于工单头的分级在 routing.json 的设定
        rule = POLICY['tiers'][max(state['tier'], ticket.tier, key=POLICY['order'].index)]
        # 抽查回过不同意的单，重做后一定再抽查，不能靠重抽躲掉
        sampled = (int(hashlib.sha256(str(review['at']).encode()).hexdigest()[:8], 16) / 2 ** 32 < max(state.get('audit', 0), rule['audit'])
                   or any(row['e'] == 'second' and row['stage'] == '抽查' and row['verdict'] != '同意' for row in mine))
        folder = self.plan / '證據' / ticket.path.stem
        env = dict(os.environ, TICKET_WORKER='1', SAFE_MOBILE_CONFIG=os.devnull, PYTHONDONTWRITEBYTECODE='1',
                   TICKET_REAL_REPO=str(ticket.repo), TICKET_REAL_GUARD=str(ticket.repo))
        for stage, wanted in (('複核', state.get('review2') or rule.get('review2')), ('抽查', sampled)):
            if not wanted or said.get(stage) == '同意':
                continue
            report = ticket.beside(stage + '-')
            if stage in said:
                raise Stop(f'{stage}不同意，等負責人決定，見 {report.name}')
            for _ in range(2):
                code, text = self.spawn(ticket, slot, stage, [
                    sys.executable, '-B', str(HERE / 'omp-stage.py'), stage, str(ticket.path), '--config', str(HERE / 'ticket-output.yml'),
                    '--max-time', '20m', '--tools', 'read,grep,glob', '--only-mcp=none', '--no-title',
                    SECOND.format(stage=stage, ticket=ticket.path, folder=folder, tree=slot.path, repo=ticket.repo)], env)
                verdict = re.sub(r'[\s*#「」。.：:]', '', text.split('\n', 1)[0])
                if not code and verdict in ('同意', '不同意'):
                    break
            else:
                report.write_text(text + '\n')
                raise Stop(f'{stage}沒有完成或首行無法判定，沒有記結論，見 {report.name}')
            report.write_text(text + '\n')
            self.log('second', ticket, stage=stage, verdict=verdict, review=review['at'], sha=ticket_seal.digest(ticket.path))
            if verdict != '同意':
                raise Stop(f'{stage}不同意，等負責人決定，見 {report.name}')

    def refuse(self, ticket, state, seen, tip):
        """工单没改就不原样重派的几种情况。"""
        review, argued = seen.get('review'), seen.get('second')
        if argued and argued['verdict'] != '同意' and argued['sha'] == ticket_seal.digest(ticket.path):
            raise Stop(f'{argued["stage"]}不同意，工單沒改，等負責人決定，見 {argued["stage"]}-{ticket.path.name}')
        if state.get('rejects', 0) >= 3:
            raise Stop('已三退，工單沒改，不原樣重派')
        if state.get('gate', 0) >= 3:
            raise Stop('已三次被編譯閘退回，工單沒改，不原樣重派')
        if not review or review['sha'] != ticket_seal.digest(ticket.path) or not (ticket.verify or review['commit'] == tip):
            return
        note = ticket.beside('解除阻塞-')
        freed = note.is_file() and note.stat().st_size and note.stat().st_mtime > review['at']
        # 解除阻塞只对阻塞有效；要改工单的只有改了工单才重派
        if review['verdict'].startswith('阻塞') and not freed or review['verdict'].startswith(('需改工單', '需改工单')):
            raise Stop(f'上次結論「{review["verdict"]}」，工單沒改，不原樣重派')
        if ticket.verify and review['verdict'] == '打回':
            raise Stop('驗證單已被打回，工單沒改，不重驗；請另開修復單')

    def deliver(self, ticket, slot, seen):
        shadow, branch = slot.shadow, ticket.branch()
        resumed, base = bool(shadow.rev(branch)), shadow.rev('main')
        leftover = slot.start(branch, None if resumed else base)
        self.log('started', ticket, slot=slot.index, base=base, resumed=resumed)
        state, last, tip = self.route(ticket), seen.get('last'), shadow.rev(branch)
        self.refuse(ticket, state, seen, tip)
        self.prepare(slot)
        current = bool(last) and last.get('commit') == tip
        # 加验不同意之后负责人改了工单（没改的 refuse 已经停下）：从施工重来
        argued = seen.get('second') or {}
        redo = argued.get('verdict') == '不同意' and (not last or argued['at'] > last['at'])
        build, check = not current or redo, not (current and last['e'] == 'passed')
        if leftover:
            with ticket.beside('中斷-').open('a') as note:
                note.write(f'\n# 負責程序中斷 {time.strftime("%F %T")}\n做到一半的改動已經在工作樹 {slot.path} 裡（git 歷史最後一個提交），先核對再接著做完。\n')
        # 上次停在等工人解冲突：把主线再并进来，冲突标记才会回到文件里
        conflict = slot.merge_main() if last and last['e'] == 'back' and last['kind'] == 'conflict' else []
        rounds, note = 0, ''
        while True:
            if build:
                self.build(ticket, slot, conflict)
                if conflict:
                    # 解完冲突主线带来的依赖档才定下来：槽位的依赖跟上，闸才是在现在的环境里跑
                    self.prepare(slot)
                conflict, check = [], True
            if check:
                if self.gate(ticket, slot, state):
                    build = True
                    continue
                if self.rule(ticket, slot, state, *self.judge(ticket, slot, note, seen.get('review'))):
                    build = True
                    continue
                self.log('passed', ticket, commit=shadow.rev(branch))
            build, check, note = False, False, ''
            self.second(ticket, slot, state)
            done = shadow.merge(branch)
            if done:
                break
            conflict = slot.merge_main()
            if conflict:
                rounds += 1
                if rounds > SETTINGS['conflict_retries']:
                    slot.git('merge', '--abort')
                    raise Stop('合併衝突沒解決：' + '、'.join(conflict))
                self.back(ticket, state, 'conflict', '合併衝突，只解決衝突（不算打回）',
                          '主線已經有別的改動，和本單改到同一段。下列檔案裡有衝突標記，兩邊的改動都保留原意，解決後不留標記：\n'
                          + ''.join(f'- `{name}`\n' for name in conflict))
                build = True
                continue
            slot.save('并入主线')
            # 主线可能带来新的依赖档：槽位的依赖跟上，闸和重验才是在现在的环境里跑
            self.prepare(slot)
            related = self.related(ticket, slot)
            if related:
                # 并进来的改动碰到本单的验收范围：过闸后只重验受影响的部分
                self.log('recheck', ticket, files=related)
                check, note = True, ('本單驗過之後，主線併入了這些檔的改動：' + '、'.join(related)
                                     + '。它們和本單的檔有關：只重驗受影響的驗收點，其餘沿用同版本已核實的結果。')
                continue
            if self.gate(ticket, slot, state):
                build = True
                continue
            # 并进来的改动和本单无关、也没有新增 error：不重新验收，只把这个版本记成已过
            self.log('passed', ticket, commit=shadow.rev(branch), merged_main=True)
        self.log('merged', ticket, commit=done[0])
        self.log('held' if done[1] else 'applied', ticket, **({'files': done[1]} if done[1] else {}))

    def verify(self, ticket, slot, seen):
        """验证单：不施工，在现在的主线上验一次。"""
        main = slot.shadow.rev('main')
        slot.start(ticket.branch(), main)
        self.log('started', ticket, slot=slot.index, base=main, resumed=False)
        state = self.route(ticket)
        self.refuse(ticket, state, seen, None)
        self.prepare(slot)
        last, review = seen.get('last'), seen.get('review')
        # 同一个主线版本、同一份工单上次已经判过（负责程序在加验前后被杀）：不重验，接着做加验
        if not (last and last['e'] == 'passed' and last['commit'] == main and review['sha'] == ticket_seal.digest(ticket.path)):
            self.rule(ticket, slot, state, *self.judge(ticket, slot, review=review))
            self.log('passed', ticket, commit=main)
            checkpoint('passed')
        self.second(ticket, slot, state)
        self.log('verified', ticket, commit=main)

    def work(self, ticket, seen):
        """一张单从领槽位走到合并（验证单是验过）；回 done 或 stopped。"""
        shadow = self.shadows[ticket.repo]
        try:
            slot = shadow.claim(ticket.branch() if shadow.rev(ticket.branch()) else None)
            try:
                (self.verify if ticket.verify else self.deliver)(ticket, slot, seen)
            finally:
                slot.release()
            return 'done'
        except Exception as error:
            why = str(error) if isinstance(error, Stop) else f'{type(error).__name__}：{error}'
            self.stops[ticket.path.stem] = why.startswith(('驗收結論「阻塞', '上次結論「阻塞'))
            self.log('stopped', ticket, why=why)
            return 'stopped'
        finally:
            shadow.finish(ticket.key)

    def run(self, stay=False):
        """跑到全部完成或有单停下。stay 是背景负责程序：有单停下就守着，工单被改过、写了解除阻塞或有人再下 start 就接着跑。"""
        with open(self.plan / '.line.lock', 'a+') as hold:
            # 别的负责程序探测这把锁时会短暂拿住它，所以多试几次
            for _ in range(20):
                try:
                    fcntl.flock(hold, fcntl.LOCK_EX | fcntl.LOCK_NB)
                    break
                except BlockingIOError:
                    time.sleep(0.1)
            else:
                sys.exit('這條需求已經有負責程序在跑')
            # 留下进程号，start 才能叫守着的负责程序再跑一轮
            hold.truncate(0)
            hold.write(str(os.getpid()))
            hold.flush()
            signal.signal(signal.SIGTERM, self.halt)
            signal.signal(signal.SIGINT, self.halt)
            signal.signal(signal.SIGUSR1, lambda *_: setattr(self, 'nudged', True))
            if POLICY.get('auto_upgrade', True):
                sys.exit('routing.json 開著送驗前自動升級，新線還沒接，先關掉或走舊線')
            watch = watch_of(self.plan)[1] or {}
            # untouched：上一轮停下、之后没人动过的单，这一轮不原样重派（预检续跑时由状态档的 keep 交代）
            self.resumes, untouched = watch.get('resumes', 0), watch.get('keep', {})
            while True:
                self.nudged = False
                done, total = self.round(untouched)
                if done == total or not self.stops:
                    return int(done != total)
                seen = self.seen
                wait_until = time.time() + (float(os.environ.get('LINE_LINGER', SETTINGS['linger_seconds'])) if stay else 0)
                changed = []
                while not changed and not self.nudged and time.time() < wait_until:
                    time.sleep(3)
                    now = marks(self.plan, self.stops)
                    time.sleep(2)
                    # 隔一拍内容不再变才算改完
                    changed = [name for name in now if now[name] != seen[name]] if marks(self.plan, self.stops) == now else []
                untouched = {name: blocked for name, blocked in self.stops.items() if name not in changed}
                if self.nudged:
                    # 人下的命令：停下的单全部再试，不占自动续跑的次数；判过阻塞、要改工单的没改照样不重派
                    untouched = {}
                    self.log('resumed', by=['手動 start'], count=self.resumes)
                elif not changed:
                    return 1
                elif self.resumes >= SETTINGS['resumes']:
                    self.log('exhausted', count=self.resumes)
                    self.pause(None)
                    return 1
                else:
                    self.resumes += 1
                    self.log('resumed', by=changed, count=self.resumes)
                self.pause(None)

    def pause(self, paused):
        """把停下的单的样子（续跑后是清掉）和续跑次数记进预检的状态档；没有登记预检就不记。"""
        file, state = watch_of(self.plan)
        if file:
            # closed 是事项被关时叫醒过 Bot 的记号：新的一轮跑过，再被关要能再叫
            for name in ('paused', 'keep', 'closed'):
                state.pop(name, None)
            keep(file, dict(state, resumes=self.resumes, **({'paused': paused} if paused else {})))

    def round(self, held_back):
        """照现在的工单和进度跑一轮，回（完成几张，一共几张）。held_back 里的单上一轮停下后没人动过，这一轮不重派。"""
        self.said, self.stops = [], {}
        tickets, past = parse(self.plan), self.past()
        state = {t.key: 'done' if past.get(t.path.stem, {}).get('done') else 'pending' for t in tickets}
        for t in tickets:
            if state[t.key] == 'pending' and ticket_seal.sealed(t.path) == 'ok':
                # 旧线验过并封存、之后没被动过的单：成果已经在原仓里，照算完成
                state[t.key] = 'done'
                self.log('sealed', t)
            elif state[t.key] == 'pending' and t.path.stem in held_back:
                state[t.key] = 'stopped'
                self.stops[t.path.stem] = held_back[t.path.stem]
                self.said.append(f'停下 {t.path.stem}：上次停下後沒有人處理，維持原結論')
            elif state[t.key] == 'pending' and not t.verify and not t.files:
                state[t.key] = 'stopped'
                self.stops[t.path.stem] = False
                self.log('stopped', t, why='「改的文件」清單是空的或寫法不合規矩')
        # 只对齐还有单要做的仓：单都做完、或旧线封存过的仓不碰
        for repo in sorted({t.repo for t in tickets if state[t.key] == 'pending'}):
            self.shadows[repo] = Shadow(repo)
            blocked = self.shadows[repo].ensure()
            self.log('sync', repo=str(repo), **({'held': blocked} if blocked else {}))
        # 前置：前面波次的单，同一波里排在前面、改同一个文件的单；验证单等到本波为止的施工单都合并
        deps = {t.key: [u for u in tickets[:i] if not u.verify and (u.wave < t.wave or u.repo == t.repo and set(u.files) & set(t.files))]
                if not t.verify else [u for u in tickets if not u.verify and u.wave <= t.wave]
                for i, t in enumerate(tickets)}
        # 验证单之间只排先后（共用设备时一次一张）：前面波次的验证单做完或停下，后面的才开始，前面停下不连累后面
        after = {t.key: [u for u in tickets if t.verify and u.verify and u.wave < t.wave] for t in tickets}
        pending = [t for t in tickets if state[t.key] == 'pending']
        running, told, intended = {}, {}, set()
        # 先等事项开好，后面的进度才有地方写
        opened = dispatch_usage.note(self.plan, f'新線開始：{len(pending)} 張工單，進度逐條寫在這裡', status='in-progress',
                                     create=True, lead='施工')
        if opened:
            opened.result()
        with ThreadPoolExecutor(max_workers=max(len(pending), 1)) as pool:
            while pending or running:
                for t in list(pending):
                    failed = next((u for u in deps[t.key] if state[u.key] in ('stopped', 'skipped')), None)
                    if failed:
                        state[t.key] = 'skipped'
                        pending.remove(t)
                        self.log('skipped', t, why=f'前置 {failed.path.stem} 沒有完成')
                        continue
                    blocker = (next((u.path.stem for u in deps[t.key] if state[u.key] != 'done'), None)
                               or next((u.path.stem for u in after[t.key] if state[u.key] == 'pending'), None))
                    if not blocker:
                        if t.key not in intended:
                            # 验证单在自己的槽位里对主线一个固定提交只读，不排文件的队
                            self.shadows[t.repo].intend(t.key, f'{self.plan.name}/{t.path.stem}', () if t.verify else t.files,
                                                        self.plan / '.line.lock')
                            intended.add(t.key)
                        blocker = self.shadows[t.repo].ready(t.key)
                    if blocker:
                        if told.get(t.key) != blocker:
                            told[t.key] = blocker
                            self.log('waiting', t, on=blocker)
                        continue
                    pending.remove(t)
                    running[pool.submit(self.work, t, past.get(t.path.stem, {}))] = t
                if not running:
                    time.sleep(1)
                    continue
                for future in wait(running, timeout=1, return_when=FIRST_COMPLETED)[0]:
                    state[running.pop(future).key] = future.result()
        done = sum(state[t.key] == 'done' for t in tickets)
        # 停下的单现在的样子先记下再写收尾：预检和守候都拿它比有没有人处理过，预检看到收尾时一定找得到
        self.seen = marks(self.plan, self.stops)
        if self.stops:
            self.pause(dict(stops=self.stops, seen=self.seen))
        self.log('finished', outcome='全部完成' if done == len(tickets) else '暫停', done=done, total=len(tickets))
        self.report(done, len(tickets))
        return done, len(tickets)

    def status(self):
        last = {}
        for row in self.rows():
            if row.get('ticket'):
                last[row['ticket']] = row
        for name, row in last.items():
            print(f"{name}｜{row['e']}｜{row.get('why') or row.get('on') or row.get('verdict') or row.get('commit') or ''}")
        return 0


def launch(plan, chat):
    """脱离对话在背景起负责程序：不带 ORCA_PROVIDER_TREE（Orca 退出不扫杀）和 git 授权，临时文件落在工作区的 var/。"""
    tmp = plan.parent.parent / 'var'
    tmp.mkdir(exist_ok=True)
    env = {k: v for k, v in os.environ.items() if k != 'ORCA_PROVIDER_TREE' and (k in KEEP or k.startswith(('LC_', 'ORCA_', 'OMP_')))}
    env.update(WILL_GIT_GRANT='none', PYTHONDONTWRITEBYTECODE='1', TMPDIR=str(tmp), **({'ORCA_AGENT_SESSION_ID': chat} if chat else {}))
    with (plan / 'line.run.log').open('a') as out:
        return subprocess.Popen([sys.executable, '-B', __file__, 'run', plan, '--stay'], stdin=subprocess.DEVNULL, stdout=out,
                                stderr=out, env=env, cwd=plan, start_new_session=True).pid


def keep(file, state):
    fresh = file.with_suffix('.new')
    fresh.write_text(json.dumps(state, ensure_ascii=False))
    fresh.replace(file)


def drop(file, state):
    """删掉预检的 Orca 排程和状态档。删的回应常逾时但其实已删：列表里没有就算删掉；真删不掉留着状态档下次再删。"""
    os.environ['ORCA_AGENT_SESSION_ID'] = state['chat']
    if dispatch_usage.orca('automations', 'remove', state['id']) is None:
        listed = dispatch_usage.orca('automations', 'list')
        if listed is None or any(item['id'] == state['id'] for item in listed['automations']):
            return
    file.unlink(missing_ok=True)


def watch_of(plan, folder=WATCH):
    """这条需求在 folder 里的状态档和内容（默认是新线的预检，PATROL 是旧线的需求巡查），没有回 (None, None)。"""
    for file in folder.glob('*') if folder.is_dir() else ():
        if not file.suffix and file.is_file():
            state = json.loads(file.read_text())
            if state.get('plan') == str(plan):
                return file, state
    return None, None


def unwatch(plan):
    file, state = watch_of(plan)
    if file:
        drop(file, state)


def closed(plan, state):
    """这条需求的 Orca 事项是不是已经被关掉；没有事项、问不到都不算。"""
    mark = plan / '.orca-事項'
    if not mark.is_file() or not mark.read_text().split():
        return False
    os.environ.update(ORCA_AGENT_SESSION_ID=state['chat'], PATH=state['path'], **({'ORCA_CLI_COMMAND': state['cli']} if state['cli'] else {}))
    return dispatch_usage.item_open(plan) is False


def preview(plan):
    """只检查工单和先后，不起模型：印每张单的波次和类型、同文件的先后，写得不合规矩的列出来。"""
    plan = Path(plan).resolve()
    tickets = parse(plan)
    for i, t in enumerate(tickets):
        print(f'第 {t.wave} 波 · {t.repo.name} · {t.path.name} · ' + ('只驗不施工' if t.verify else f'施工 {len(t.files)} 個檔'))
        for u in tickets[:i]:
            both = sorted(set(u.files) & set(t.files)) if u.repo == t.repo and not (u.verify or t.verify) else []
            if both:
                print(f'  依序施工 {u.path.name} → {t.path.name}，共用 ' + '、'.join(both))
    found = flaws(plan, tickets)
    print('\n'.join(['工單預檢未通過：', *found]) if found else '預檢完成，沒有啟動模型')
    return int(bool(found))


def start(plan):
    """在背景起负责程序。在 Orca 对话里另登记一个预检：负责程序死了由预检直接拉起，连死三次或太久没进度才叫醒 Bot。"""
    plan = Path(plan).resolve()
    tickets = parse(plan)
    found, busy = flaws(plan, tickets), old_line(plan, {t.repo for t in tickets})
    if found or busy:
        print('\n'.join(['工單預檢未通過，沒有開跑：', *found] if found else
                        ['這條需求或它的倉還有舊線的派工、或它留下的工人在跑，新舊線不能同倉並跑，等它結束再派：', *busy]))
        return 1
    # 旧线留下的需求锁：上面确认过没有旧线的程序在用，清掉
    shutil.rmtree(plan / '.plan.lock', ignore_errors=True)
    lock = plan / '.line.lock'
    if held(lock):
        # 负责程序还在（多半守着等人处理）：叫它再跑一轮，不另起一个
        os.kill(int(lock.read_text()), signal.SIGUSR1)
        print('這條需求的負責程序還在，已叫它再跑一輪；工單沒改的單不會原樣重派')
        return 0
    unwatch(plan)
    chat = os.environ.get('ORCA_AGENT_SESSION_ID')
    chats, made = chat and dispatch_usage.orca('bot', 'chats'), None
    if chats:
        key = uuid.uuid4().hex
        made = dispatch_usage.orca('automations', 'create', '--name', f'新線 · {plan.name[:55]} · {key[:6]}', '--bot', chats['bot'],
                                   '--runs-in', 'chat:' + next(c['id'] for c in chats['chats'] if c.get('self')),
                                   '--trigger', '*/10 * * * *', '--precheck', f'python3 -B "{__file__}" check {key}',
                                   '--prompt', ALERT.format(key=key))
    if made:
        WATCH.mkdir(parents=True, exist_ok=True, mode=0o700)
        # 预检的环境里没有对话身份，PATH 也可能不全：拉起时要用的先记下
        keep(WATCH / key, dict(id=made['automation']['id'], plan=str(plan), chat=chat, since=time.time(), restarts=0, resumes=0,
                               path=os.environ['PATH'], cli=os.environ.get('ORCA_CLI_COMMAND', '')))
    print(f'新線負責程序已在背景啟動 {launch(plan, chat)}，日誌 {plan}/line.run.log；'
          + ('預檢已登記，程序死了會自動拉起' if made else '沒有登記 Orca 預檢（不在 Orca 對話裡或登記失敗），程序死了要手動重跑'))
    # 接管旧需求：旧线登记的需求巡查先记成 done 再删，免得它盯着已经不在的旧程序反复叫醒 Bot
    file, state = watch_of(plan, PATROL)
    if file:
        keep(file, dict(state, done=True))
        drop(file, state)
    return 0


def check(key):
    """Orca 预检，十分钟一次，回 0 才叫醒 Bot。负责程序死了而需求没收尾就直接拉起，最多三次；活着但太久没有进度也叫醒。
    有单停下、负责程序已经不在时：工单被改过或写了解除阻塞才续跑，没改不动；续跑有次数上限，停太久没人处理就收掉。"""
    file = WATCH / uuid.UUID(key).hex
    if not file.exists():
        return 1
    state = json.loads(file.read_text())
    plan, now = Path(state['plan']), time.time()
    ledger = plan / '事件.jsonl'
    last = json.loads(ledger.read_text().splitlines()[-1]) if ledger.is_file() and ledger.stat().st_size else {}
    alive = held(plan / '.line.lock')
    if not plan.is_dir():
        drop(file, state)
        return 1
    revive = lambda: (os.environ.update(PATH=state['path'], **({'ORCA_CLI_COMMAND': state['cli']} if state['cli'] else {})),
                      launch(plan, state['chat']))
    if not alive and last.get('e') == 'finished' and last['at'] >= state['since']:
        paused = state.get('paused')
        # 全部完成、人叫停的，或停下太久没人处理：收掉预检
        if not paused or last['outcome'] != '暫停' or now - last['at'] > SETTINGS['resume_hours'] * 3600:
            drop(file, state)
        elif (seen := marks(plan, paused['stops'])) != paused['seen'] and state['resumes'] < SETTINGS['resumes']:
            state.pop('paused')
            # 没人动过的单交代给负责程序，这一轮不原样重派
            keep(file, dict(state, resumes=state['resumes'] + 1, since=now,
                            keep={name: blocked for name, blocked in paused['stops'].items() if seen[name] == paused['seen'][name]}))
            revive()
        elif not state.get('closed') and closed(plan, state):
            # 事项被关了而需求还有单停着：叫醒 Bot 一次，由它重开处理或把需求目录归档
            keep(file, dict(state, closed=True, alert=f'事項已關閉，但這條需求還有 {len(paused["stops"])} 張單停著沒做完（'
                            + '、'.join(paused['stops']) + '）。施工單的改動合併前只在工作樹裡、不在原倉。'
                            '要繼續就重開事項並處理停下的單；確定不做了就把需求目錄移到 _archive。'))
            return 0
        return 1
    if alive:
        idle = now - max(last.get('at', 0), state['since'])
        # 长过单一阶段的上限 90 分钟还没有新事件：活着但不前进，半小时最多叫一次
        if idle < 6000 or now < state.get('quietAfter', 0):
            return 1
        state.update(alert=f'負責程序還在跑，但 {int(idle // 60)} 分鐘沒有新進度', quietAfter=now + 1740)
    elif now - state['since'] < 60 or state.get('alerted'):
        return 1
    elif state['restarts'] < 3:
        state['restarts'] += 1
        keep(file, state)
        revive()
        return 1
    else:
        state.update(alert='負責程序連續死了三次，沒有再拉起', alerted=True)
    keep(file, state)
    return 0


if __name__ == '__main__':
    mode, target = sys.argv[1:3]
    if mode in ('start', 'preview'):
        try:
            sys.exit((start if mode == 'start' else preview)(target))
        except ValueError as error:
            # 工单写得不合规矩：只印原因
            sys.exit(str(error))
    sys.exit(check(target) if mode == 'check' else Owner(target).run('--stay' in sys.argv[3:]) if mode == 'run' else Owner(target).status())
