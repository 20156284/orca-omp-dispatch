"""一条需求的负责程序（新线）：按清单排先后，每张单在自己的槽位里施工、过编译闸、独立验收（高风险再加验），脚本提交、合并、写回原仓。

施工和验收沿用 ticket-run.sh，换到槽位里跑。进度只记在需求目录的 事件.jsonl，重跑按它接着做。
start 在背景起负责程序并登记 Orca 预检，check 是预检本身：负责程序死了直接拉起，不叫醒 Bot。
有单停下时，工单被改过或写了解除阻塞就自动续跑：负责程序先守半小时，之后交给预检。"""
import fcntl
import hashlib
import json
import os
import re
import shlex
import shutil
import signal
import subprocess
import sys
import threading
import time
import uuid
from concurrent.futures import FIRST_COMPLETED, ThreadPoolExecutor, wait
from pathlib import Path

# 預檢可以直接啟動，不一定經過入口。讀取其餘模組之前先鎖住安裝版本。
# 撞上安裝時等安裝結束再從磁碟重新載入，避免新舊模組混用。
if (__name__ == '__main__' and sys.argv[1:2] in (['run'], ['check'], ['start'])
        and Path(__file__).resolve().parent == (Path.home()/'.omp/agent/scripts').resolve()):
    _version_lock = os.open(Path.home()/'.omp', os.O_RDONLY)
    try:
        fcntl.flock(_version_lock, fcntl.LOCK_SH | fcntl.LOCK_NB)
    except BlockingIOError:
        fcntl.flock(_version_lock, fcntl.LOCK_SH)
        os.execv(sys.executable, [sys.executable, '-B', *sys.argv])

import dispatch_usage
import project_checks
import ticket_seal
from ticket_spec import TIER, Ticket, TicketRevision, RevisionChanged, blocked_by, dependencies, parse, scope
from shadow import SETTINGS, Shadow, checkpoint, held

HERE = Path(__file__).parent
POLICY = json.loads((HERE / 'routing.json').read_text())
PASS = ('过', '過')
ERROR = re.compile(r'^\s*error • (.+?) • (\S+?):\d+:\d+ • (\S+)\s*$', re.M)
REJECT_TYPE = re.compile(r'(?m)^\s*(?:[-*]\s*)?(?:\*\*)?打回[類类]型(?:\*\*)?[：:]\s*(?:\*\*)?(介面|界面|邏輯|逻辑)')
# 注释、日志调用、日志工具的 import：改动只有这些行就不会改变行为
QUIET = re.compile(r'''(?i)^\s*(?:$|//|/\*|\*|#|import\s+['"][^'"]*log[^'"]*['"];\s*$'''
                   r'''|(?:await\s+)?(?:print|debugPrint|log|logger\.\w+|Log\w*\.\w+|console\.\w+)\s*\()''')
WATCH = Path.home() / '.omp/run/line-watch'
GONE = Path.home() / '.omp/run/line-watch-gone'
PATROL = Path.home() / '.omp/run/plan-patrol'
KEEP = ('HOME', 'PATH', 'USER', 'LOGNAME', 'SHELL', 'LANG', 'TERM')
ALERT = ('新線異常 {key}。只讀 ~/.omp/run/line-watch/{key} 取得需求目錄 plan 和異常說明 alert；檔案不存在就不動作。'
         '讀需求目錄 事件.jsonl 最後 20 行和 line.run.log 末尾，在原對話向用戶報告卡在哪張單、原因、需要誰做什麼。不改代碼、不改工單、不重跑。')
# 写进 Orca 事项的进度；字样对上 dispatch_usage.STAGES，事项标题前缀才会跟着换
SAY = {
    'waiting': lambda name, more: f'排隊：{name} 等 {more["on"]}',
    'stage': lambda name, more: {'--single-review': '開始驗收 ', '--evidence-only': '開始取證 ', '複核': '開始複核 ', '抽查': '開始抽查 '}.get(more['mode'], '施工 ') + name,
    'reviewed': lambda name, more: f'驗收結論「{more["verdict"]}」：{name}',
    'carried': lambda name, more: (f'{name} 上一輪已通過的驗收點：沿用 {"、".join(more["points"]) or "無"}，只驗其餘的'
                                   + ''.join(f'；{n} 要重驗（{why}）' for n, why in more.get('redo', {}).items())),
    'candidates': lambda name, more: f'{name} 合併後逐點核對影響，提供前次結果 ' + '、'.join(more["points"]),
    'reused': lambda name, more: f'{name} 沿用已同意的{more["stage"]}，本單差異與證據未變、併入無影響',
    'second': lambda name, more: f'{more["stage"]}結論「{more["verdict"]}」：{name}',
    'sealed': lambda name, more: f'沿用舊線的封存 {name}，不重做',
    'incomplete': lambda name, more: f'{name} 未送驗，施工缺口：{more["why"]}',
    'back': lambda name, more: {'reject': '打回 ', 'gate': '編譯閘退回 ', 'conflict': '合併衝突交回施工 '}[more['kind']] + name,
    'recheck': lambda name, more: f'合併後重驗 {name}：主線併入了 {"、".join(more["files"])}，只重驗受影響的驗收點',
    'static': lambda name, more: f'{name} 靜態驗收，不上機：{more["why"]}',
    'resumed': lambda name, more: ('手動續跑原需求，重新檢查停單' if more['by'] == ['手動 start']
                                    else f'自動續跑（第 {more["count"]} 次，需求累計）：{"、".join(more["by"])} 有人處理過'),
    'exhausted': lambda name, more: f'自動續跑已 {more["count"]} 次，不再自動恢復，之後要手動續跑',
    'merged': lambda name, more: f'合併並寫回 {name}',
    'verified': lambda name, more: f'驗證通過 {name}',
    'stopped': lambda name, more: f'停下 {name}：{more["why"]}',
    'skipped': lambda name, more: f'跳過 {name}：{more["why"]}',
}
# 汇总里每张单最后走到哪，按它最后一个这类事件写
RESUMABLE = {'暫停', '待負責 Bot 接手'}
FINAL = {'merged': lambda row: '通過，已合併', 'applied': lambda row: '通過，已合併並寫回原倉',
         'held': lambda row: '寫回阻塞，原倉人工改動已保留：' + '、'.join(row['files']),
         'verified': lambda row: '驗證通過', 'sealed': lambda row: '通過（舊線已封存）',
         'stopped': lambda row: ('待負責 Bot 接手：' + row['handoff']) if row.get('handoff') else '停下：' + row['why'], 'skipped': lambda row: '跳過：' + row['why']}
SECOND = ('只讀{stage}。工單 {ticket}；送驗 diff {folder}/送驗.diff；證據目錄 {folder}。不看別人的審查結論，按原需求逐條核對實作和證據。'
          '你在腳本給這張單的工作樹 {tree} 裡：工單、回執、證據、diff 裡出現的真倉路徑 {repo} 一律換成它再讀，真倉不讀。'
          '「不同意」只限：驗收點沒做到、功能錯誤、溢出或運行時報錯、安全問題；注釋、文檔、證據整理、命名這類不影響運行的寫在「建議」，首行仍寫「同意」。'
          '第一行只寫「同意」或「不同意」，之後列依據；不寫檔。')
CARRY = ('上一輪驗收已判通過、腳本核對過仍然有效的驗收點：{points}（受驗的代碼沒變、這幾點的工單文字沒變、引用的證據原件都在且沒被改過）。'
         '這幾點不重驗、不重新取證、不重做操作，把下面各行原樣抄進審查；只驗其餘的驗收點，結論按全部驗收點下。\n{rows}')
# 负责人看过图之后的交代：审查员读不了图，要目视的验收点照负责人写下的结论判
EYES = ('\n負責人寫了解除阻塞說明 {path}：先讀。裡面對要目視的驗收點寫了看圖結論的，那一點照它判，依據寫「負責人目視：」加原話；'
        '未批准的點不能判過。')
# 有工人在做或刚做完一步的进度：事项被人改成等待也改回进行中
BUSY = {'stage', 'resumed', 'reviewed', 'carried', 'second', 'back', 'recheck', 'merged', 'verified'}
# Bot 結束對話回合不等於整條需求暫停。直接寫在喚醒訊息中，避免依賴舊對話的 PID。
ACTIVE_ITEM = ('派工期間總事項由腳本同步，保持 in-progress。可結束本輪對話等通知，'
               '不要因等工人或部分停單改成 waiting，也不要沿用舊 PID。'
               '還有工單能推進時不開 ask 等答，避免堵住看圖和補件通知。待本人決定的事先記下，'
               '只暫停受影響的操作。用戶已要求延期時到約定時機再問，未授權不得執行。')
# 有单停下时告诉 Bot 怎么处理：当场通知和收尾回报用同一段
HOWTO = '阻塞的寫好 解除阻塞-<工單名>.md，其餘的改好工單（加驗不同意的把決定寫進工單）。不要另派一份。'


class Stop(RuntimeError):
    """这张单停下等人，原因就是这句话。"""


class Blocked(Stop):
    """可用解除說明續跑；只有明確交由負責 Bot 的單才算內部交接。"""
    def __init__(self, message, handoff=None):
        super().__init__(message)
        self.handoff = handoff


def stop_blocked(text, file, label, detail=''):
    # 只有明確、單一的內部交接才走自動通道。混合與不明原因仍保留阻塞。
    rows = text.splitlines()[1:]
    assignments = [s for s in rows if s.startswith('- 接手')]
    role = re.fullmatch(r'- 接手[：:][ \t]*(負責人|外部|使用者)[｜|](.+)', rows[0]) if rows else None
    if role and len(assignments) == 1 and role[2].strip():
        reason = role[2].strip()[:180]
        if role[1] == '負責人' and not re.search(r'(?:需要?|等待?|請)(?:使用者|用戶|用户|本人)(?:親自)?(?:授權|授权|確認|确认|決定|决定)', role[2]):
            raise Blocked(f'{label}，待負責 Bot 接手，{reason}', reason)
        raise Blocked(f'{label}，{role[1]}｜{reason}，見 {file.name}')
    raise Blocked(f'{label}，{detail or ("請核對 " + file.name)}')


def work_digest(ticket):
    """只忽略流程欄和獨立的確認行。追加工作、改清單、改驗收要求一律先施工。"""
    process = re.compile(r'(?:- (?:波次|前置工[單单])[:：].*|(?:補充|补充)[:：][ \t]*'
                         r'(?:(?:外部)?條件已(?:確認|滿足|恢復)|(?:負責人查過原因，)?(?:只改驗法|改了驗法|僅重驗))[。.]?[ \t]*)')
    text = '\n'.join(s for s in ticket.path.read_text().splitlines() if not process.fullmatch(s))
    return hashlib.sha256(text.strip().encode()).hexdigest()


def visual_addendum(ticket, review):
    """純目視結論也可能被補在正文。刪去該節必須逐位還原前次工單，另須有新解除檔。"""
    note = ticket.beside('解除阻塞-')
    if not note.is_file() or not note.stat().st_size or note.stat().st_mtime <= review['at']:
        return False
    body = ticket.path.read_text()
    for section in re.finditer(r'^## [^\n]*(?:看圖|目視)結論[^\n]*\n(.*?)(?=^## |\Z)', body, re.M | re.S):
        rows = [s for s in section[1].splitlines() if s.strip()]
        if not rows or not all(re.match(r'^[-*] (?:驗收點\s*)?A?\d+\b', row) and '通過' in row for row in rows):
            continue
        if re.search(r'不通過|未通過|待補|需補|仍需|請(?:改|補|修|重)|返工', section[1]):
            continue
        original = body[:section.start()] + body[section.end():]
        if hashlib.sha256(original.encode()).hexdigest() == review['sha']:
            return True
    return False


def unaffected(text):
    """僅認一份無影響裁決，可在同一行附括號理由。"""
    rows = re.findall(r'(?m)^[ \t]*併入影響[：:][ \t]*(.*)$', text)
    if len(rows) != 1:
        return False
    verdict = rows[0].strip()
    if verdict == '無':
        return True
    return bool(re.fullmatch(r'無[ \t]*(?:（判斷依據）[：:].+|（.+）[。.]?)', verdict)
                and not re.search(r'不確定|無法|未確認|待確認|有影響|受影響|需重驗', verdict))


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


def paused_marks(plan, stops, known):
    """守候程序和預檢都辨認新單。已通過或受前置牽制的單不能被當成新單。"""
    now = marks(plan, stops)
    added = {path.stem for path in plan.glob('工單-*.md')} - set(known) - stops.keys()
    if added:
        try:
            tickets = parse(plan)
        except (OSError, ValueError):
            return now  # 新單還在寫，留待下一次檢查
        dead = blocked_by(tickets, dependencies(tickets), {t.key for t in tickets if t.path.stem in stops})
        now.update({t.path.stem: [ticket_seal.digest(t.path), None]
                    for t in tickets if t.path.stem in added and t.key not in dead})
    return now


def flaws(plan, tickets):
    """开工前挑出写得不合规矩的工单，回问题清单。分级和验收点只查从没派过的需求（用量账本里没有它的行），旧需求照收。"""
    names = {t.path.stem for t in tickets}
    fresh = not any(row.get('plan') == str(plan) and row.get('ticket') in names for row in ticket_seal.rows())
    found = []
    for t in tickets:
        head = t.path.read_text().split('\n## 第 ', 1)[0]
        if not t.verify and not t.files:
            found.append(f'{t.path.name}：「改的文件」清單是空的或寫法不合規矩（只查不改請標「- 類型：驗證」，要交對比圖、清單這類成品的標「- 類型：取證」）')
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


def stop_stage(child):
    """階段外殼退出後，同一程序組仍可能有人寫槽位。確認整組退出才可接續。"""
    for sig in (signal.SIGTERM, signal.SIGKILL):
        deadline = time.monotonic() + 5
        try:
            os.killpg(child.pid, sig)
        except ProcessLookupError:
            child.wait()
            return
        try:
            child.communicate(timeout=5)
        except subprocess.TimeoutExpired:
            continue
        while True:
            try:
                os.killpg(child.pid, 0)
            except ProcessLookupError:
                return
            except PermissionError:
                # macOS 回收程序組時探測可能短暫回 EPERM。仍須等到查無程序。
                pass
            if time.monotonic() >= deadline:
                break
            time.sleep(0.1)
    raise Stop('舊會話未確認退出，不重派')


def wait_stage(child, revision, timeout=None):
    """只看本張工單的檔案資訊，變更時才讀內容。結束後再核對一次。"""
    started = time.monotonic()
    while True:
        try:
            result = child.communicate(timeout=1)
        except subprocess.TimeoutExpired:
            try:
                revision.check(polling=True)
                if timeout is not None and time.monotonic() - started >= timeout:
                    raise subprocess.TimeoutExpired(child.args, timeout)
            except (RevisionChanged, OSError, subprocess.TimeoutExpired):
                stop_stage(child)
                raise
        else:
            revision.check()
            return result


class Owner:
    def __init__(self, plan):
        self.plan = Path(plan).resolve()
        self.ledger = self.plan / '事件.jsonl'
        self.guard = threading.Lock()
        self.children = {}
        self.revisions = {}
        self.queued_at, self.waited = {}, {}
        self.shadows = {}
        self.said = []
        # 这一轮停下的单：单名对「是不是停在阻塞」
        self.stops = {}
        self.handoffs = {}
        self.notices = {}
        self.notified = set()
        self.resumes = 0
        self.resume_counts = {}

    def log(self, event, ticket=None, **more):
        row = dict(at=round(time.time(), 2), e=event, **({'ticket': ticket.path.stem} if ticket else {}), **more)
        with self.guard:
            with self.ledger.open('a') as out:
                out.write(json.dumps(row, ensure_ascii=False) + '\n')
            print(time.strftime('%F %T'), event, row.get('ticket', ''), json.dumps(more, ensure_ascii=False) if more else '', flush=True)
        # 槽位等待逐單記錄，Orca 同批同倉只送一條，避免把執行中的需求改標為排隊。
        if event in SAY and more.get('resource') != 'slot':
            text = SAY[event](row.get('ticket'), more)
            if event == 'stopped' and more.get('handoff'):
                text = f'待負責 Bot 接手 {row["ticket"]}：{more["handoff"]}'
            dispatch_usage.note(self.plan, text, status='in-progress' if event in BUSY else None)
            # 收尾回报带上要人处理的几种
            if event in ('stopped', 'skipped'):
                with self.guard:
                    self.said.append(text)

    def rows(self):
        return [json.loads(line) for line in self.ledger.read_text().splitlines()] if self.ledger.is_file() else []

    def past(self):
        """各单上次走到哪：done 是写回、验过或旧线封存过，last 是最后一个 built、passed、back，
        review 是最后一次验收结论，second 是最后一次加验结论，collected 是取证单最后一次交成品。"""
        seen = {}
        for row in self.rows():
            mine = seen.setdefault(row.get('ticket'), {})
            if row['e'] == 'stopped':
                mine['handoff'] = row.get('handoff')
            if row['e'] == 'stage':
                mine['had_stage'] = True
                mine.pop('prepare_failed', None)
            elif row['e'] == 'stopped' and row.get('why', '').startswith('槽位裝不了依賴') and not mine.get('had_stage'):
                mine['prepare_failed'] = True
            if row['e'] in ('applied', 'verified', 'sealed'):
                mine['done'] = True
            elif row['e'] in ('merged', 'held'):
                mine['done'] = False
                mine['pending_write'] = row
            elif row['e'] == 'recheck':
                if mine.get('approved') and row.get('source') == mine['last']['commit']:
                    mine['recheck'] = row
            elif row['e'] in ('built', 'passed', 'back'):
                mine.pop('recheck', None)
                mine['last'] = row
                # 舊帳本沒有 review_id，以同單事件先後及提交核對。無關主線併入
                # 只可延續上一個有效通過，不能把未過的審查變成通過。
                review = mine.get('review', {})
                mine['approved'] = (row['e'] == 'passed' and review.get('verdict') in PASS
                                    and row.get('review_id', review.get('review_id')) == review.get('review_id')
                                    and row.get('sha', review.get('sha')) == review.get('sha')
                                    and (mine.get('approved', False) if row.get('merged_main')
                                         else row['commit'] == review.get('commit')))
            elif row['e'] in ('reviewed', 'second', 'collected'):
                if row['e'] == 'reviewed':
                    # 保留已施工的提交，最新一輪驗收未過前不得沿用舊 passed。
                    mine['approved'] = False
                mine['review' if row['e'] == 'reviewed' else row['e']] = row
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

    def resume_hint(self, names, *, immediate=False):
        # 與 ready_to_resume 用同一個逐單上限。手動 start 會重新檢查整條需求的停單。
        if not names:
            return '修正問題後手動續跑原需求。'
        capped = [name for name in names if not can_resume(name, self.resume_counts)]
        hint = HOWTO
        if len(capped) < len(names):
            hint += f'未達上限的單在 {SETTINGS["resume_hours"]} 小時內補妥會自動續跑。'
        if capped:
            hint += (f'{"、".join(capped)} 自動續跑已達上限（每單 {SETTINGS["resumes"]} 次），返工次數另計。'
                     '手動續跑會重查所有停單。核對授權與最新進度後，把本輪補件合在原需求目錄續跑一次，'
                     '保留原進度。已接上就跳過，勿逐張重啟。')
            if immediate:
                hint += f'\n手動續跑指令：{self.manual_command()}'
        return hint

    def manual_command(self):
        return shlex.join([str(HERE / 'plan-run.sh'), str(self.plan)])

    def handoff_message(self, names):
        rows = [f'請負責 Bot 接手 · {name} · {self.handoffs[name]}' for name in names]
        rows.append(f'在原需求 {self.plan} 核對回執或審查檔，補齊後寫入對應解除阻塞檔或修訂原單。勿另派，勿代替使用者授權。')
        if any(not can_resume(name, self.resume_counts) for name in names):
            rows.append(self.resume_hint(names, immediate=True))
        return '\n'.join(rows)

    def notify_pending(self, names, *, send):
        """只記已成功送達的交接。別單補件觸發續跑時，不重複喚醒未變動的單。"""
        for name in names:
            if name in self.notices and self.notices[name].result().returncode == 0:
                self.notified.add(name)
        pending = [name for name in names if name not in self.notified]
        if send and pending and subprocess.run([HERE / 'orca-report.sh', self.handoff_message(pending)]).returncode == 0:
            self.notified.update(pending)
        file, state = watch_of(self.plan)
        if file and state.get('notified', []) != sorted(self.notified):
            keep(file, dict(state, notified=sorted(self.notified)))

    def handling(self, unread=''):
        return bool(self.stops) and not unread and self.stops.keys() <= self.handoffs.keys()

    def report(self, done, total, unread=''):
        """收尾：寫匯總，更新事項，結果送回原對話一次。"""
        # 部分續跑保留的舊單只寫「維持原結論」，要用停單原因判斷，不猜回報字眼。
        internal = [name for name in self.stops if name in self.handoffs]
        handing = self.handling(unread)
        blocked = bool(self.stops) and all(self.stops.values()) and not unread and not internal
        mark = self.plan / '.orca-事項'
        mine = len((mark.read_text() if mark.is_file() else '').split()) > 1
        outcome = '全部完成' if done == total else f'暫停：{total - done} 張沒做完'
        if handing:
            outcome = '負責 Bot 接手'
        text = '\n'.join([f'新線{outcome}（完成 {done}/{total}）', *self.said])
        if done != total and not handing:
            text += '\n' + self.resume_hint(self.stops)
        self.summary(f'新線{outcome}（完成 {done}/{total}）')
        # 只有停下的单全是外部阻塞才设等待；其余是 Bot 该动手，保持进行中
        sent = dispatch_usage.note(self.plan, text, status='done' if done == total else 'waiting' if blocked else 'in-progress',
                                   reason=text, final=True, lead='外部' if blocked else '' if done == total and mine else '等Bot')
        if sent:
            sent.result()
            if internal:
                self.notify_pending(internal, send=handing)
            if handing:
                return
            subprocess.run([HERE / 'orca-report.sh', f'{text}\n需求：{self.plan}\n匯總：{self.plan}/匯總.md\n逐步紀錄：{self.plan}/事件.jsonl\n'
                            + ('' if done == total else f'手動續跑指令：{self.manual_command()}')])

    def alert(self, ticket, behind):
        """有单停下而这一轮别的单还在做：当场送回原对话，不等整轮收尾。behind 是卡在它后面的单名。"""
        if not os.environ.get('ORCA_AGENT_SESSION_ID'):
            return
        name = ticket.path.stem
        if name in self.handoffs:
            self.notices[name] = dispatch_usage.notes.submit(subprocess.run,
                [HERE / 'orca-report.sh', self.handoff_message([name])])
            return
        why = next((text for text in reversed(self.said) if text.startswith(f'停下 {name}：')), f'停下 {name}')
        text = '\n'.join(['新線有單停下，其餘的單照跑', why, *([f'卡在它後面的單：{"、".join(behind)}'] if behind else []),
                          f'需求：{self.plan}', ACTIVE_ITEM, self.resume_hint([name], immediate=True)])
        # 和进度留言走同一条队，照先后送，不拖住排程
        dispatch_usage.notes.submit(subprocess.run, [HERE / 'orca-report.sh', text])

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
            state.pop('empty_rework', None)
            del state['rejects_sha']
        self.keep(ticket, state)
        return state

    def keep(self, ticket, state):
        ticket.beside('.路由-').with_suffix('.json').write_text(json.dumps(state, ensure_ascii=False, sort_keys=True, indent=1) + '\n')

    def spawn(self, ticket, slot, mode, command, env):
        """在槽位里跑一个阶段的子程序到结束，回（退出码，它印的内容）；负责程序收到停止信号时它一起停。"""
        began = time.time()
        # 每次入隊只計一次，到取得槽位為止。續派、重驗和補驗不帶上輪等待。
        env = dict(env, LINE_QUEUE_SECONDS=str(self.waited.pop(ticket.key, 0)))
        revision = self.revisions[ticket.key]
        revision.check()
        child = subprocess.Popen(command, env=env, cwd=slot.path, stdout=subprocess.PIPE, text=True, start_new_session=True)
        self.children[child.pid] = child
        slot.occupy(child.pid)
        self.log('stage', ticket, mode=mode, pid=child.pid, review_id=env.get('TICKET_REVIEW_ID'), sha=revision.sha)
        said = ''
        try:
            said = wait_stage(child, revision)[0].strip()
        except RevisionChanged:
            if mode not in ('--build-only', '--write-only') and slot.dirty():
                slot.restore()
            raise
        finally:
            del self.children[child.pid]
            slot.occupy()
            self.log('stage_done', ticket, code=child.returncode, head=said.split('\n', 1)[0], seconds=round(time.time() - began, 1))
        return child.returncode, said

    def stage(self, ticket, slot, mode, note='', static='', review_id=''):
        """在槽位里跑 ticket-run.sh 的一个阶段，回（退出码，它印的结论第一行）。note 是只给这次验收的交代，static 是静态验收的原因。"""
        # 上一个负责程序被杀时留下的工单锁；它的工人在领槽位时已经收掉
        shutil.rmtree(self.plan / f'.{ticket.path.stem}.lock', ignore_errors=True)
        # TICKET_REAL_GUARD、TICKET_LOOK_CAP 给 will-hooks 的 ticket-guard：拦往原仓写、拦没进展的反复读元素
        env = dict(os.environ, TICKET_SLOT='1', TICKET_REVIEW_TREE=str(slot.path), TICKET_REAL_REPO=str(ticket.repo),
                   TICKET_REAL_GUARD=str(ticket.repo), TICKET_LOOK_CAP=str(SETTINGS['look_cap']),
                   LINE_EVENTS=str(self.plan / '事件'), TICKET_REVIEW_NOTE=note, TICKET_STATIC='1' if static else '',
                   TICKET_REVIEW_ID=review_id, TICKET_CHECKED_BRANCH=ticket.expected_branch or '',
                   TICKET_SCOPE=json.dumps([str(slot.path / name) for name in ticket.files]))
        return self.spawn(ticket, slot, mode, [str(HERE / 'ticket-run.sh'), '--sync', mode, str(ticket.path)], env)

    def run_check(self, ticket, slot, command):
        revision = self.revisions[ticket.key]
        revision.check()
        child = subprocess.Popen(command, cwd=slot.path, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                                 text=True, start_new_session=True)
        self.children[child.pid] = child
        slot.occupy(child.pid)
        try:
            out, err = wait_stage(child, revision, timeout=600)
            return subprocess.CompletedProcess(command, child.returncode, out, err)
        finally:
            del self.children[child.pid]
            slot.occupy()

    def prepare(self, slot, ticket):
        """Flutter 仓的槽位先装好依赖，自检和编译闸才跑得起来。装不上隔一会儿再试一次，还不行把输出存进 事件/ 再停。"""
        config, lock = slot.path / '.dart_tool/package_config.json', slot.path / 'pubspec.lock'
        if project_checks.defer_dependencies(ticket) or project_checks.stack(slot.path) != 'flutter':
            return
        if config.is_file() and not (lock.is_file() and lock.stat().st_mtime > config.stat().st_mtime):
            return
        said = []
        for extra in (['--offline'], [], []):
            if len(said) == 2:
                deadline = time.monotonic() + float(os.environ.get('LINE_PUB_WAIT', SETTINGS['pub_retry_seconds']))
                while (left := deadline - time.monotonic()) > 0:
                    time.sleep(min(left, 1))
                    self.revisions[ticket.key].check(polling=True)
            original = project_checks.registrants(slot.path)
            try:
                done = self.run_check(ticket, slot, [project_checks.flutter(slot), 'pub', 'get', *extra])
            finally:
                for path, generated in project_checks.registrants(slot.path).items():
                    if path in original and generated != original[path]:
                        path.write_bytes(original[path])
            if done.returncode == 0:
                return
            said.append(f'$ flutter pub get {" ".join(extra)}\n{done.stdout}{done.stderr}')
        log = self.plan / '事件' / f'pub-get-槽位{slot.index}.log'
        log.parent.mkdir(exist_ok=True)
        log.write_text('\n'.join(said))
        last = [line.strip() for line in said[-1].splitlines()[1:] if line.strip()] or ['沒有輸出']
        raise Stop(f'槽位裝不了依賴，flutter pub get 重試後仍失敗：{last[-1][:160]}（全文 {log}）')

    def errors(self, ticket, slot, rev):
        """只在不適用或明確關閉時略過。分析器無法取得可判讀結果時停單，不作返工。"""
        if not POLICY.get('compile_gate', True) or project_checks.stack(slot.path) != 'flutter' or not (slot.path / 'lib').is_dir():
            return None
        cache = slot.shadow.home / 'gate' / ('v2-' + slot.git('rev-parse', rev + '^{tree}').stdout.strip() + '.json')
        if cache.is_file():
            return {tuple(found) for found in json.loads(cache.read_text())}
        elsewhere = slot.git('rev-parse', rev).stdout != slot.git('rev-parse', 'HEAD').stdout
        if elsewhere:
            slot.git('checkout', '-q', '--detach', rev)
        try:
            result = self.run_check(ticket, slot, [project_checks.flutter(slot), 'analyze', '--no-pub',
                                                  '--no-fatal-infos', '--no-fatal-warnings', 'lib'])
        except (OSError, subprocess.TimeoutExpired) as exc:
            raise Stop(f'編譯閘：{rev} 執行 flutter analyze 失敗（{exc}），未送驗') from exc
        finally:
            if elsewhere:
                slot.git('checkout', '-q', '-')
        # 有 issue 时总数印在 stderr
        output = result.stdout + '\n' + result.stderr
        found = sorted({(file, code, message) for message, file, code in ERROR.findall(output)})
        if (not re.search(r'(?m)^\s*(?:\d+ issues? found|No issues found)', output)
                or result.returncode not in (0, 1) or result.returncode and not found
                or any(not ERROR.fullmatch(s) for s in output.splitlines() if re.match(r'^\s*error\b', s, re.I))):
            detail = next((s for s in reversed(output.splitlines()) if s.strip()), '沒有輸出')
            raise Stop(f'編譯閘：{rev} flutter analyze 結果不完整（退出碼 {result.returncode}，{detail[:160]}），未送驗')
        cache.parent.mkdir(exist_ok=True)
        fresh = cache.with_suffix(f'.{threading.get_ident()}.new')
        fresh.write_text(json.dumps(found, ensure_ascii=False))
        fresh.replace(cache)
        return set(found)

    def back(self, ticket, state, kind, title, body):
        """把退回的原因追加成工单最后一节，交回施工；路由档记下工单的新哈希，续跑不会把次数归零。"""
        state['rejects_sha'] = self.revisions[ticket.key].feedback(title, body)
        self.keep(ticket, state)
        self.log('back', ticket, kind=kind)

    def gate(self, ticket, slot, state):
        """编译闸：和分出来的那个主线版本比新增的 error。清单内的退回施工、回 True；清单外的停下；没有新增回 False。"""
        if project_checks.defer_dependencies(ticket):
            if not project_checks.metadata_only(slot):
                raise Stop('略過依賴準備時只允許修改清單檔的 version 欄位，差異不符，未送驗')
            # 此處已證明 Dart、依賴及其餘檔案逐一未改，仍須獨立審查版本與工單要求。
            return False
        after = self.errors(ticket, slot, 'HEAD')
        if after is None:
            return False
        before = self.errors(ticket, slot, slot.git('merge-base', 'main', 'HEAD').stdout.strip())
        if before is None:
            raise Stop('編譯閘無法核對基準，未送驗')
        added = sorted(after - before)
        outside = sorted({file for file, _, _ in added} - set(ticket.files))
        if outside:
            raise Stop('編譯閘：新增 error 落在清單外：' + '、'.join(outside) + '，不開審查員')
        if not added:
            return False
        state['gate'] = state.get('gate', 0) + 1
        if state['gate'] >= 3:
            # 基准记成停下这一刻的工单：之前改过的不算处理过，续跑不归零
            state['rejects_sha'] = self.revisions[ticket.key].check()
            self.keep(ticket, state)
            raise Stop(f'編譯閘第 {state["gate"]} 次擋下（新增 {len(added)} 個 error），停下由負責人查因')
        self.back(ticket, state, 'gate', f'第 {state["gate"]} 輪編譯閘退回，只修本單範圍（不算打回）',
                  ''.join(f'- {file}：{message}（{code}）\n' for file, code, message in added))
        return True

    def touched(self, ticket, since):
        """since 之后这张单的会话碰原仓路径的工具调用次数（用量账本里记的）。"""
        return int(subprocess.run([sys.executable, '-B', HERE / 'omp-stage.py', 'real-touch', ticket.path, str(since)],
                                  capture_output=True, text=True).stdout.strip() or 0)

    def related(self, ticket, slot, old='HEAD^1'):
        return project_checks.incoming_changes(ticket.files, slot, old, SETTINGS['shared'])

    @staticmethod
    def names_proof(text, saved, folder):
        """只比對回執明列的本單路徑，或唯一宣告的證據目錄，不執行路徑表達式。"""
        dirs = (str(saved.parent.absolute()), folder.rstrip('/'))
        def mentions(path):
            return re.search(r'(?:^|[\s`「（(：:＝=｜|])' + re.escape(path) +
                             r'(?=$|[\s`」（），、,。；;：:｜|()])', text)
        if any(mentions(d + '/' + saved.name) for d in dirs):
            return True
        if f'`{saved.name}`' in text and any(mentions(d + '/') or f'`{d}/' in text for d in dirs):
            return True
        for alias in re.findall(r'`\$?([A-Za-z_]\w*|證據目錄|证据目录)/' + re.escape(saved.name) + r'`', text):
            if alias in ('證據目錄', '证据目录'):
                label = alias + r'(?:（下[稱称]「' + alias + r'」）)?[ \t]*[：:=]'
            else:
                label = r'(?:(?:證據目錄|证据目录)[ \t]+)?' + alias + r'[ \t]*='
            definitions = re.findall(r'(?m)^[ \t*-]*' + label + r'[ \t]*(.+)$', text)
            if len(definitions) != 1:
                continue
            value = re.sub(r'（下[稱称]' + alias + r'）$', '', definitions[0].strip()).strip()
            if value.strip('`').rstrip('/') in dirs:
                return True
        return False

    @staticmethod
    def nested_proof(text, root, requested):
        """可保留工單指定的子目錄。只核本單回執明列的路徑，不能遞迴猜同名檔。"""
        refs = set(re.findall(r'`([^`\n]+)`', text))
        folder = root
        for part in requested.relative_to('.tmp/evidence').parts[:-1]:
            folder /= part
            candidate = folder / requested.name
            if not refs.intersection((str(candidate.absolute()), str(candidate.relative_to(root.parent.parent)))):
                continue
            if candidate.resolve() == candidate.absolute() and candidate.is_file() and candidate.stat().st_size:
                return True
        return False

    @staticmethod
    def outstanding(ticket, slot):
        """只攔施工明確未交付的項目。留給獨立驗收的測項不算未施工。"""
        receipt = ticket.beside('回執-')
        text = receipt.read_text() if receipt.is_file() else ''
        gaps = [] if text.strip() else ['缺施工回執']
        for state in re.finditer(r'(?m)^[ \t*-]*施工交付[：:][ \t]*(.+)$', text.replace('**', '')):
            value = state[1].strip()
            if value.startswith('阻塞'):
                stop_blocked(text, receipt, '施工外部阻塞，未送驗', value[:200])
            if value.startswith(('待補','待补','未完')):
                gaps.append(value[:200])
        for line in text.splitlines():
            row = line.strip(' \t*-').replace('**', '')
            if re.match(r'^(?:驗收點|验收点)?\s*A?\d+[.、｜| ]', row) and re.search(
                    r'(?:^|[，。；：:｜| \t])(?:未做|沒做|没做|未完成|未達成|未达成|未交付|未產出|未产出)(?:$|[（(，。；、：:｜| \t])', row):
                gaps.append(row[:200])
        # 只檢查工單明列且可定位的必交檔，不猜測目錄、模板或圖像內容。
        spec = re.split(r'(?m)^## 第 \d+ 輪(?:打回|編譯閘退回)', ticket.path.read_text(), maxsplit=1)[0]
        for path in re.findall(r'(?m)^\s*(?:\d+[.、]|-)\s*`((?:\.tmp/|證據/)[^`\n<>*?]+)`\s*(?:必須存在|必须存在|存在)', spec):
            if '..' in Path(path).parts:
                continue
            target = (ticket.path.parent if path.startswith('證據/') else slot.path) / path
            # 指定的必交檔仍是上輪版本，回執明說尚未更新時，不能只看檔案存在。
            stale = (r'`(?:' + re.escape(path) + '|' + re.escape(str(target)) + r')`[ \t]*(?:已)?存在[，,][ \t]*'
                     r'(?:但)?尚未(?:按裁[決决][ \t\d、,，]+)?[ \t]*更新(?=[（(。；;\n]|$)')
            if re.search(stale, text):
                gaps.append('回執明列必交檔未更新 ' + path)
                continue
            if target.is_file() and target.stat().st_size:
                continue
            # 工單指定 .tmp/evidence，但工人按派工規則將證據交到本單的永久目錄。
            if path.startswith('.tmp/evidence/'):
                root = ticket.path.parent / '證據' / ticket.path.stem
                if Owner.nested_proof(text, root, Path(path)):
                    continue
                saved = root / Path(path).name
                folder = str(root.relative_to(ticket.path.parent)) + '/'
                if saved.is_file() and saved.stat().st_size and saved.resolve() == saved.absolute():
                    if Owner.names_proof(text, saved, folder):
                        continue
                    gaps.append('回執缺本單證據路徑 ' + folder + saved.name)
                    continue
            gaps.append('缺必交檔 ' + path)
        return '；'.join(dict.fromkeys(gaps))

    @staticmethod
    def rework_inputs(ticket, slot):
        return [slot.shadow.rev(ticket.branch()),
                ticket_seal.fingerprint(ticket.path.parent / '證據' / ticket.path.stem, ticket.path)]

    def build(self, ticket, slot, conflict, rejected=None):
        """施工并由脚本提交。施工上机的单带着模拟器做，其余只写代码；验收一律另外独立做。"""
        # 只核對打回後的純施工。上機單另核本輪工具活動，容許實測後還原暫改。
        before = self.rework_inputs(ticket, slot) if rejected is not None and not ticket.device else None
        began = time.time()
        missing = ''
        for _ in range(1 + SETTINGS['worker_retries']):
            attempt = time.time()
            code, _ = self.stage(ticket, slot, '--build-only' if ticket.device else '--write-only')
            touched = self.touched(ticket, began)
            if touched:
                raise Stop(f'施工會話碰了原倉 {touched} 次，改動可能直接落在原倉、沒有經過驗收，請核對 事件/{ticket.path.stem}.jsonl')
            if code:
                missing = ticket.path.stem + '.run.log'
                continue
            # 補件前就查本次上機，避免工人只收到第一個缺檔，補完才知道沒上機。
            gaps = self.outstanding(ticket, slot)
            device_gap = ''
            if ticket.device and (ticket.repo / 'pubspec.yaml').is_file() and not self.onsite(ticket, attempt):
                device_gap = ('施工缺本輪有效上機證據（直接工具操作 0 次）。單用 fv.mjs 或截圖不計入。'
                              '保留已有成果，以 Dart MCP、Marionette 或 safe_mobile 直接核對本單改動。'
                              '工具不可用時回報施工交付：阻塞及解除條件')
            missing = '；'.join(filter(None, (gaps, device_gap)))
            if not missing:
                break
            self.log('incomplete', ticket, why=missing)
            prior = ticket.beside('回執-')
            ticket.beside('中斷-').write_text(
                f'按最新工單一次補齊以下缺口，保留已完成的工作，不重做有副作用的操作。缺口：{missing}\n'
                + (prior.read_text() if prior.is_file() else ''))
            # 單獨缺上機時仍直接停下，不再原樣開一輪。
            if not gaps:
                raise Stop(f'{device_gap}，不送驗，見 {ticket.path.stem}.run.log')
        else:
            raise Stop(f'施工沒做完，未送驗：{missing}')
        left = slot.unresolved(conflict)
        if left:
            slot.git('merge', '--abort')
            raise Stop('合併衝突沒解決：' + '、'.join(left))
        self.revisions[ticket.key].check()
        slot.save(f'{ticket.path.stem} 施工')
        changed = slot.shadow.changed(ticket.branch())
        if not changed:
            raise Stop('工人沒有改動任何檔案')
        if changed - set(ticket.files):
            raise Stop('改了清單外的檔：' + '、'.join(sorted(changed - set(ticket.files))))
        if before:
            # 舊輪分支總差異仍非空。只在交付行明說兩項都未做時攔，不能誤擋純補說明。
            status = next((line for line in ticket.beside('回執-').read_text().replace('**', '').splitlines()
                           if re.match(r'^[ \t*-]*施工交付[：:]', line)), '')
            if (re.search(r'(?:不改|未改|沒改|没改)(?:動|动)?(?:代碼|代码|程式碼)', status)
                    and re.search(r'(?:不|未|沒|没)上[機机]', status)
                    and before == self.rework_inputs(ticket, slot) and not self.onsite(ticket, began)):
                rejected['empty_rework'] = before
                self.keep(ticket, rejected)
                raise Stop('返工未補新證據或修改，回執仍稱不改碼、不上機。請核對最後一次打回與舊裁決，'
                           '需施工補測時在表頭恢復「- 施工上機：是」，保留已交成果再續做')
        self.log('built', ticket, commit=slot.shadow.rev(ticket.branch()), sha=self.revisions[ticket.key].check(),
                 work=work_digest(ticket))
        checkpoint('built')

    def onsite(self, ticket, since):
        """本次成功施工会话在帐本里的上机操作数：safe_mobile、Marionette、Dart MCP 的有效呼叫。"""
        count, home = 0, str(ticket.path.parent.resolve())
        for line in dispatch_usage.ledger.read_text().splitlines() if dispatch_usage.ledger.is_file() else ():
            try:
                row = json.loads(line)
            except ValueError:
                continue
            if row.get('at', 0) < since or row.get('status') != 0:
                continue
            if (row.get('plan'), row.get('ticket'), row.get('stage')) == (home, ticket.path.stem, '施工'):
                count += (row.get('mobile_ok') or 0) + (row.get('marionette') or 0) + sum((row.get('dart') or {}).values())
        return count

    def asked(self, ticket, slot):
        """工单各验收点的文字（points），和现在这份审查里判通过的逐点行连同证据原件的哈希（passed）。"""
        # TICKET_SLOT：照新线的规矩挑，依据里自己写了没验成的通过行不收
        done = subprocess.run([sys.executable, '-B', HERE / 'ticket-quality.py', 'rows', ticket.path], cwd=slot.path, capture_output=True, text=True,
                              env=dict(os.environ, TICKET_SLOT='1'))
        return json.loads(done.stdout) if done.returncode == 0 else dict(points=[], passed={})

    def approved(self, ticket, slot, seen):
        # 通過後中斷時，重新核對執行結果、目視原圖與簽核，缺件不能直接交付。
        if not seen.get('approved'):
            return False
        current = self.asked(ticket, slot)
        if not {'runtime_zero', 'command_zero', 'visual'} <= current.keys():
            return False
        logged = seen['review'].get('points', {})
        return all(n in current['passed'] and current['passed'][n] == logged.get(n)
                   for n in current['runtime_zero'] + current['command_zero'] + current['visual'])

    def carried(self, ticket, slot, review, incoming=False):
        """上一次验收（含中途断掉的）判通过的验收点，回（还站得住的 {编号: 原行}，要重验的 {编号: 原因}）。站得住是：受验的代码没变
        （同一个提交，或之后并进来的改动和本单的文件无关）、这一点在工单里的文字没变、引用的证据原件都在而且没被改过。"""
        kept = (review or {}).get('points') or {}
        if kept and not incoming and review['commit'] != slot.git('rev-parse', 'HEAD').stdout.strip() and (
                not ticket.files or self.related(ticket, slot, review['commit'])):
            return {}, dict.fromkeys(kept, '受驗的代碼變了')
        current = self.asked(ticket, slot) if kept else {}
        now = current.get('points', [])
        keep, redo = {}, {}
        for n, row in kept.items():
            if now[int(n) - 1:int(n)] != [row['point']]:
                redo[n] = '工單裡這一點的文字改過'
            elif n in current.get('runtime_zero', ()):
                redo[n] = '本輪驗收須核對 Flutter 執行日誌'
            elif n in current.get('command_zero', ()):
                redo[n] = '本輪驗收須重新核對命令結果'
            elif n in current.get('verify_zero', ()):
                redo[n] = '本輪槽位須重新核對 verify 退出碼'
            elif n in current.get('visual', ()) and current['passed'].get(n) != row:
                redo[n] = '目視原圖或簽核已失效'
            elif n in current.get('visual', ()) and '驗收員目視' in row['line']:
                redo[n] = '本輪驗收員須重新讀圖'
            elif not all(ticket_seal.matches(path, sha, ticket.path) for path, sha in row['files'].items()):
                redo[n] = '證據原件不在或被改過'
            else:
                keep[n] = row['line']
        return keep, redo

    def judge(self, ticket, slot, note='', review=None):
        """独立验收，回（退出码，结论）。审查员改了槽位里的文件、写了原仓或拿原仓当依据，结论作废、重验一次。
        上次验收有效的通过项，补证时直接沿用，合并后由审查员对照差异再决定。"""
        folder = self.plan / '證據' / ticket.path.stem
        folder.mkdir(parents=True, exist_ok=True)
        diff = slot.shadow.git('diff', f'main...{ticket.branch()}').stdout
        (folder / '送驗.diff').write_text(diff)
        # 上不上机：工单头说了算；没写的，改动只有日志和注释就静态验收
        static = ('工單標了不上機' if ticket.onsite == 'never'
                  else '改動只有日誌、註釋' if not ticket.onsite and not ticket.verify and quiet(diff) else '')
        if static:
            self.log('static', ticket, why=static)
        # 併入的改動可能影響行為。只給審查員逐點核對，不自動沿用。
        keep, redo = self.carried(ticket, slot, review, incoming=bool(note))
        order = sorted(keep, key=int)
        if keep or redo:
            self.log('candidates' if note else 'carried', ticket, points=order, **({'redo': redo} if redo else {}))
        if keep:
            rows = '\n'.join(keep[n] for n in order)
            if note:
                note += '\n逐點判斷影響，以下是上輪可核對的證據，未受影響才沿用，缺證據或不確定必須重驗。\n' + rows
            else:
                note = CARRY.format(points='、'.join(order), rows=rows)
        freed = ticket.beside('解除阻塞-')
        if freed.is_file() and freed.stat().st_size:
            note += EYES.format(path=freed)
        for _ in range(2):
            began = time.time()
            review_id = uuid.uuid4().hex
            code, head = self.stage(ticket, slot, '--single-review', note, static, review_id)
            changed = sorted(slot.dirty())
            if changed:
                slot.restore()
            touched = self.touched(ticket, began)
            if not changed and not touched:
                return code, head, review_id
            self.log('void', ticket, changed=changed, touched=touched)
        raise Stop('驗收兩次都改了工作樹、寫了原倉或拿原倉當依據，結論作廢')

    def rule(self, ticket, slot, state, code, head, review_id=''):
        """按验收结论走：过回 False；打回把意见追加进工单、回 True 交回施工；其余停下。"""
        review = ticket.beside('審查-')
        # 通過也保留逐點證據，合併後重驗才有依據。
        kept = self.asked(ticket, slot)['passed']
        rescope = head == '打回' and review.is_file() and bool(re.search(r'(?m)^\s*需改工[單单]', review.read_text()))
        unchanged = head in PASS and review.is_file() and unaffected(review.read_text())
        self.log('reviewed', ticket, verdict=head, review_id=review_id, work=work_digest(ticket), unaffected=unchanged, commit=slot.shadow.rev(ticket.branch()), sha=self.revisions[ticket.key].check(),
                 **({'points': kept} if kept else {}), **({'rescope': True} if rescope else {}))
        if code:
            missing = next((s for s in review.read_text().splitlines()[:3] if s.startswith('補驗後上機證據仍不足')), '') if review.is_file() else ''
            raise Stop(f'{missing or "驗收沒有完成"}，見 {review.name}')
        if head in PASS:
            check = subprocess.run([sys.executable, '-B', HERE / 'omp-stage.py', 'dart-check', ticket.path], capture_output=True, text=True,
                                   env=dict(os.environ, TICKET_SESSION='', TICKET_REVIEW_ID=review_id))
            if check.returncode:
                raise Stop(f'判過但 Dart MCP 證據不夠（{check.stdout.strip()}），見 {review.name}')
            return False
        text = review.read_text()
        if head.startswith(('需改工單', '需改工单')) or rescope:
            raise Stop(f'要改工單，不自動返工，見 {review.name}')
        if head == '阻塞':
            stop_blocked(text, review, '驗收結論「阻塞」')
        if head != '打回':
            raise Stop(f'驗收結論「{head}」，請核對 {review.name}')
        if ticket.verify and not ticket.evidence:
            raise Stop(f'驗證單被打回，不自動重驗：功能有錯另開修復單；要交成品的改標「- 類型：取證」，驗法要改就改工單，改了會重驗。見 {review.name}')
        found = REJECT_TYPE.search(text)
        kind = '邏輯' if found and found[1] in ('邏輯', '逻辑') else '介面'
        state.update(rejects=state.get('rejects', 0) + 1, reject_types=state.get('reject_types', []) + [kind])
        dispatch_usage.event(ticket.path, '打回', type=kind, written=bool(found), rejects=state['rejects'], check=ticket.path.name)
        if state['rejects'] >= 3:
            # 基准记成停下这一刻的工单：之前补过的说明不算处理过，续跑不归零、不原样再验
            state['rejects_sha'] = self.revisions[ticket.key].check()
            self.keep(ticket, state)
            raise Stop(f'第三次打回，停下由負責人查因，見 {review.name}')
        self.back(ticket, state, 'reject', f'第 {state["rejects"]} 輪打回，' + ('照審查補做成品' if ticket.evidence else '只修本單範圍'), text)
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
        # 複核對應本單差異、工單及證據。只在獨立重驗確認無影響後沿用上次同意。
        points = review.get('points', {})
        proof = {n: point['files'] for n, point in points.items()}
        diff = ticket_seal.digest(folder / '送驗.diff')
        inputs = hashlib.sha256(json.dumps([review['sha'], diff, proof, ticket_seal.digest(ticket.beside('解除阻塞-'))],
                                           sort_keys=True).encode()).hexdigest() if points and diff else None
        for stage, wanted in (('複核', state.get('review2') or rule.get('review2')), ('抽查', sampled)):
            if not wanted or said.get(stage) == '同意':
                continue
            report = ticket.beside(stage + '-')
            if stage in said:
                raise Stop(f'{stage}不同意，等負責人決定，見 {report.name}')
            prior = next((row for row in reversed(mine) if row['e'] == 'second' and row['stage'] == stage), None)
            if (inputs and prior and prior.get('inputs') == inputs and prior['verdict'] == '同意'
                    and prior.get('report') == ticket_seal.digest(report) and review.get('unaffected')
                    and not ticket.verify and any(row['e'] == 'recheck' and prior['at'] < row['at'] < review['at'] for row in mine)
                    and not any(row['e'] in ('built', 'back') and row['at'] > prior['at'] for row in mine)):
                self.log('reused', ticket, stage=stage, review=review['at'], original=prior['review'])
                continue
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
            self.log('second', ticket, stage=stage, verdict=verdict, review=review['at'], sha=self.revisions[ticket.key].check(),
                     inputs=inputs, report=ticket_seal.digest(report))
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
        if review['verdict'].startswith('阻塞') and not freed:
            raise Blocked('上次結論「阻塞」，工單沒改，不原樣重派', seen.get('handoff'))
        if review['verdict'].startswith(('需改工單', '需改工单')) or review.get('rescope'):
            raise Stop(f'上次結論「{review["verdict"]}」，工單沒改，不原樣重派')
        if ticket.verify and not ticket.evidence and review['verdict'] == '打回':
            raise Stop('驗證單已被打回，工單沒改，不重驗：功能有錯另開修復單；要交成品的改標「- 類型：取證」，驗法要改就改工單')

    def deliver(self, ticket, slot, seen):
        shadow, branch = slot.shadow, ticket.branch()
        resumed, base = bool(shadow.rev(branch)), shadow.rev('main')
        leftover = slot.start(branch, None if resumed else base)
        # 依賴在工人進場前失敗，補件後只快進沒有獨有提交的分支。保留半成品及已施工的分支。
        if resumed and seen.get('prepare_failed') and not leftover:
            tip = shadow.rev(branch)
            if tip != base and not slot.git('merge-base', '--is-ancestor', tip, base, ok=(0, 1)).returncode:
                slot.git('checkout', '-q', '--detach', base)
                shadow.git('update-ref', f'refs/heads/{branch}', base, tip)
        self.log('started', ticket, slot=slot.index, base=base, resumed=resumed)
        state, last, tip = self.route(ticket), seen.get('last'), shadow.rev(branch)
        self.refuse(ticket, state, seen, tip)
        self.prepare(slot, ticket)
        current = bool(last) and last.get('commit') == tip
        # 加验不同意之后负责人改了工单（没改的 refuse 已经停下）：从施工重来
        argued = seen.get('second') or {}
        redo = argued.get('verdict') == '不同意' and (not last or argued['at'] > last['at'])
        review = seen.get('review') or {}
        sha = ticket_seal.digest(ticket.path)
        amended = bool(review) and review.get('sha') != sha
        # 以最近的施工或審查為準。普通三退、阻塞及驗前中斷後改單都可能增加施工。
        # 新成果已經產生就不受前次打回影響。只補條件或目視結論時仍可沿用。
        if current:
            anchor = last if last['e'] == 'built' and (not review or last['at'] > review['at']) else review
            if anchor.get('sha') and anchor['sha'] != sha:
                redo = (redo or anchor.get('verdict', '').startswith(('需改工單', '需改工单'))
                        or bool(anchor.get('rescope')) or (anchor.get('work') != work_digest(ticket)
                        and not visual_addendum(ticket, anchor)))
        build, check = not current or redo, bool(amended) or not (current and self.approved(ticket, slot, seen))
        # 併入後重驗阻塞時，last 仍是併入前的通過。refuse 已核對解除檔。
        # 分支仍在該次受審提交且工單未改，只省施工，照常過閘並獨立重驗。
        recheck = seen.get('recheck')
        if (recheck and not current and not leftover and not redo and review.get('verdict', '').startswith('阻塞')
                and review['at'] > recheck['at'] and review['commit'] == tip and last.get('sha') == review.get('sha') == sha):
            build, check = False, True
        rework = (last or {}).get('kind') == 'reject' and state.get('rejects_sha') == sha
        if rework and state.get('empty_rework'):
            if state['empty_rework'] == self.rework_inputs(ticket, slot):
                raise Stop('返工未補新成果，請先修正工單或補齊證據，不原樣重派')
            # 已在停單期間補件，不能再拿新證據當作打回時的基準。
            rework = False
            del state['empty_rework']
            self.keep(ticket, state)
        if leftover:
            with ticket.beside('中斷-').open('a') as note:
                note.write(f'\n# 負責程序中斷 {time.strftime("%F %T")}\n做到一半的改動已經在工作樹 {slot.path} 裡（git 歷史最後一個提交），先核對再接著做完。\n')
        # 上次停在等工人解冲突：把主线再并进来，冲突标记才会回到文件里
        conflict = slot.merge_main() if last and last['e'] == 'back' and last['kind'] == 'conflict' else []
        rounds, note, previous = 0, '', seen.get('review')
        while True:
            if build:
                self.build(ticket, slot, conflict, state if rework else None)
                rework = False
                previous, note = None, ''
                if conflict:
                    # 解完冲突主线带来的依赖档才定下来：槽位的依赖跟上，闸才是在现在的环境里跑
                    self.prepare(slot, ticket)
                conflict, check = [], True
            if check:
                if self.gate(ticket, slot, state):
                    build = True
                    continue
                result = self.judge(ticket, slot, note, previous)
                if self.rule(ticket, slot, state, *result):
                    build = rework = True
                    continue
                self.log('passed', ticket, commit=shadow.rev(branch), review_id=result[2], sha=self.revisions[ticket.key].check())
            build, check, note = False, False, ''
            self.second(ticket, slot, state)
            done = shadow.merge(branch, retry=bool(seen.get('pending_write')), expected=ticket.expected_branch,
                                check=self.revisions[ticket.key].check)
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
            self.prepare(slot, ticket)
            related = self.related(ticket, slot)
            if related:
                # 并进来的改动碰到本单的验收范围：过闸后只重验受影响的部分
                previous = self.past()[ticket.path.stem]['review']
                source = previous['commit']
                delta = slot.git('diff', '--no-ext-diff', '--no-color', source, 'HEAD', '--', *related).stdout
                path = self.plan / '證據' / ticket.path.stem / '主線併入.diff'
                path.write_text(delta)
                self.log('recheck', ticket, files=related, source=source, delta=ticket_seal.digest(path))
                check, note = True, ('本單驗過之後，主線併入了這些檔的改動：' + '、'.join(related)
                                     + f'。先讀 {path} 和送驗.diff，只重驗有影響或證據不全的點，列出判斷依據。'
                                     '只有確認全部驗收點和風險都未受影響，才另寫一行「併入影響：無」。')
                continue
            if self.gate(ticket, slot, state):
                build = True
                continue
            # 并进来的改动和本单无关、也没有新增 error：不重新验收，只把这个版本记成已过
            self.log('passed', ticket, commit=shadow.rev(branch), merged_main=True)
        if done[1]:
            self.log('held', ticket, commit=done[0], files=done[1])
            raise Blocked('寫回阻塞，已保留原倉人工改動：' + '、'.join(done[1]) + '。請核對並解除衝突後續跑，勿覆蓋人工改動')
        self.log('merged', ticket, commit=done[0])
        self.log('applied', ticket, commit=done[0])

    def collect(self, ticket, slot, main):
        """取证单：取证员照验收点产出成品、写回执，不改代码；改了仓里的档就还原并停下。"""
        began = time.time()
        if self.stage(ticket, slot, '--evidence-only', static='工單標了不上機' if ticket.onsite == 'never' else '')[0]:
            raise Stop(f'取證沒做完，見 {ticket.path.stem}.run.log')
        changed = sorted(slot.dirty())
        if changed:
            slot.restore()
            raise Stop('取證員改了倉裡的檔（已還原），取證不改代碼：' + '、'.join(changed))
        touched = self.touched(ticket, began)
        if touched:
            raise Stop(f'取證會話碰了原倉 {touched} 次，請核對 事件/{ticket.path.stem}.jsonl')
        self.log('collected', ticket, commit=main, sha=self.revisions[ticket.key].check())

    def verify(self, ticket, slot, seen):
        """验证单：不施工，在现在的主线上验一次。取证单先由取证员交成品再验，打回退回取证员照审查补做。"""
        main = slot.shadow.rev('main')
        slot.start(ticket.branch(), main)
        self.log('started', ticket, slot=slot.index, base=main, resumed=False)
        state = self.route(ticket)
        self.refuse(ticket, state, seen, None)
        self.prepare(slot, ticket)
        last, review, made = seen.get('last'), seen.get('review'), seen.get('collected')
        # 同一个主线版本、同一份工单上次已经判过（负责程序在加验前后被杀）：不重验，接着做加验
        if not (last and last['commit'] == main and self.approved(ticket, slot, seen) and review['sha'] == ticket_seal.digest(ticket.path)):
            # 同一个主线版本、同一份工单已经交过成品（例如阻塞后续跑）：沿用，不重做
            if ticket.evidence and not (made and made['commit'] == main and made['sha'] == ticket_seal.digest(ticket.path)):
                self.collect(ticket, slot, main)
            while self.rule(ticket, slot, state, *(result := self.judge(ticket, slot, review=review))):
                review = None
                self.collect(ticket, slot, main)
            self.log('passed', ticket, commit=main, review_id=result[2], sha=self.revisions[ticket.key].check())
            checkpoint('passed')
        self.second(ticket, slot, state)
        if ticket.expected_branch:
            slot.shadow.check_branch(ticket.expected_branch)
        self.log('verified', ticket, commit=main, sha=self.revisions[ticket.key].check())

    def work(self, ticket, seen, slot, expected):
        """領到槽位後再開工。開工前改單則退回排程，不沿用舊預約。"""
        shadow = slot.shadow
        try:
            now = time.monotonic()
            self.waited[ticket.key] = round(max(0, now - self.queued_at.pop(ticket.key, now)))
            try:
                # 入池時可能還沒取消，等到領到槽位才是實際開工的時刻。
                if item_status(self.plan) in CANCELED:
                    raise PlanCanceled
                try:
                    self.revisions[ticket.key] = TicketRevision(ticket.path, expected)
                    if ticket.expected_branch:
                        shadow.check_branch(ticket.expected_branch)
                        self.log('branch_checked', ticket, branch=ticket.expected_branch)
                    (self.verify if ticket.verify else self.deliver)(ticket, slot, seen)
                except RevisionChanged:
                    # 退回排程器重新解析依賴和檔案預約，任何舊結論都不能掛到新版本上。
                    self.log('superseded', ticket, sha=expected, why='工單已變更，舊階段作廢，按最新內容重排')
                    time.sleep(1)
                    if not ticket.path.is_file():
                        raise Stop('工單已移走，請核對工單目錄')
                    return 'pending'
            finally:
                self.revisions.pop(ticket.key, None)
                slot.release()
            return 'done'
        except PlanCanceled:
            raise
        except Exception as error:
            why = str(error) if isinstance(error, Stop) else f'{type(error).__name__}：{error}'
            self.stops[ticket.path.stem] = isinstance(error, Blocked)
            if isinstance(error, Blocked) and error.handoff:
                self.handoffs[ticket.path.stem] = error.handoff
            self.log('stopped', ticket, why=why, handoff=self.handoffs.get(ticket.path.stem))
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
            # resumes 僅供舊紀錄顯示。各單獨立計數，舊版沒記工單名的次數不攤給別單。
            self.resume_counts = watch.get('resume_counts', {})
            self.notified = set(watch.get('notified', ())) & untouched.keys()
            if item_status(self.plan) in CANCELED:
                return self.cancel()
            while True:
                self.nudged = False
                try:
                    done, total = self.round(untouched)
                except PlanCanceled:
                    # 同輪已送出的工作自然收尾後才記 finished，未派出的不再啟動。
                    return self.cancel()
                if done == total or not self.stops:
                    return int(done != total)
                seen = self.seen
                wait_until = time.time() + (float(os.environ.get('LINE_LINGER', SETTINGS['linger_seconds'])) if stay else 0)
                changed = []
                check_at = time.monotonic() + 60
                while not changed and not self.nudged and time.time() < wait_until:
                    time.sleep(3)
                    now = paused_marks(self.plan, self.stops, self.known)
                    time.sleep(2)
                    # 隔一拍内容不再变才算改完
                    if paused_marks(self.plan, self.stops, self.known) == now:
                        changed = ready_to_resume(seen, now, self.resume_counts)
                    # 檔案沒變時每分鐘最多查一次。改單或收到續跑訊號，派工前再核一次。
                    if not changed and not self.nudged and time.monotonic() >= check_at:
                        if item_status(self.plan) in CANCELED:
                            return self.cancel()
                        check_at = time.monotonic() + 60
                if changed or self.nudged:
                    status = item_status(self.plan)
                    if status in CANCELED:
                        return self.cancel()
                    if not self.nudged and (status == 'done' or not status and (self.plan / '.orca-事項').is_file()):
                        return 1  # 比照預檢，不讓新單自動重開已結或暫時查不到的事項
                untouched = {name: blocked for name, blocked in self.stops.items() if name not in changed}
                if self.nudged:
                    # 人下的命令：停下的单全部再试，不占自动续跑的次数；判过阻塞、要改工单的没改照样不重派
                    untouched = {}
                    self.log('resumed', by=['手動 start'], count=self.resumes)
                elif not changed:
                    return 1
                else:
                    self.resumes += 1
                    self.resume_counts = count_resumes(self.resume_counts, self.stops.keys() & changed)
                    self.log('resumed', by=changed, count=self.resumes)
                self.pause(None)

    def cancel(self):
        self.log('finished', outcome='事項已取消')
        file, state = watch_of(self.plan)
        if file:
            retire(file, state)
        return 1

    def pause(self, paused):
        """把停下的单的样子（续跑后是清掉）和续跑次数记进预检的状态档；没有登记预检就不记。"""
        file, state = watch_of(self.plan)
        if file:
            # closed 是事项被关时叫醒过 Bot 的记号：新的一轮跑过，再被关要能再叫
            for name in ('paused', 'keep', 'closed'):
                state.pop(name, None)
            keep(file, dict(state, resumes=self.resumes, resume_counts=self.resume_counts,
                            **({'paused': paused} if paused else {})))

    def round(self, held_back):
        """照现在的工单和进度跑一轮，回（完成几张，一共几张）。held_back 里的单上一轮停下后没人动过，这一轮不重派。"""
        self.said, self.stops = [], {}
        current = Round(self, held_back)
        while True:
            done, total = current.run()
            if done != total:
                break
            # 先等已排入的進度留言送完，它們仍會讀寫原目錄的 .orca-事項。
            if os.environ.get('ORCA_AGENT_SESSION_ID'):
                dispatch_usage.notes.submit(lambda: None).result()
            if current.late():
                continue
            # 以移走目錄作為收單截止點。跨過 rename 才看到的單回到同輪排，
            # 保留已完成的狀態，確認收齊後才發出唯一的 finished 和 done。
            original = self.plan
            folder = original.parent.parent / '_archive'
            folder.mkdir(exist_ok=True)
            dest = folder / original.name
            if dest.exists():
                dest = folder / f'{original.name}-{uuid.uuid4().hex[:10]}'
            watch, state = watch_of(original)
            self.plan = original.rename(dest)
            self.ledger = self.plan / '事件.jsonl'
            if current.late():
                if original.exists():
                    raise RuntimeError(f'歸檔時同名需求已另建，未覆蓋，請核對 {dest} 的追加工單')
                self.plan = dest.rename(original)
                self.ledger = self.plan / '事件.jsonl'
                continue
            if original in dispatch_usage.pending_bind:
                dispatch_usage.pending_bind[self.plan] = dispatch_usage.pending_bind.pop(original)
            if watch:
                drop(watch, state)
            break
        # 沿用每張單停下時的基準。最後一個工人收尾時才寫入的解除檔不能被吞掉。
        self.seen = current.base
        if self.stops:
            self.known = {t.path.stem for t in current.book.values()}
            self.pause(dict(stops=self.stops, seen=self.seen, known=sorted(self.known)))
        outcome = '全部完成' if done == total else '待負責 Bot 接手' if self.handling(current.unread) else '暫停'
        self.log('finished', outcome=outcome, done=done, total=total)
        self.report(done, total, current.unread)
        return done, total

    def status(self):
        last = {}
        for row in self.rows():
            if row.get('ticket'):
                last[row['ticket']] = row
        for name, row in last.items():
            print(f"{name}｜{row['e']}｜{row.get('why') or row.get('on') or row.get('verdict') or row.get('commit') or ''}")
        return 0


def can_resume(name, counts):
    return counts.get(name, 0) < SETTINGS['resumes']


def ready_to_resume(before, now, counts):
    return [name for name in now if name not in before or (now[name] != before[name] and can_resume(name, counts))]


def count_resumes(counts, names):
    return {**counts, **{name: counts.get(name, 0) + 1 for name in names}}


class Round:
    """一轮派工的排程：谁能开工、谁卡在谁后面。跑着的时候一直跟着需求目录：新加的工单排进来；
    停下的单有人处理过（改了工单、写了解除阻塞），或有人再下一次 start，就在这一轮接着做，不等别的单做完。"""

    def __init__(self, owner, held_back):
        self.owner, self.held_back, self.past = owner, held_back, owner.past()
        self.book, self.state, self.deps, self.after = {}, {}, {}, {}
        self.pending, self.running, self.told, self.intended, self.synced = [], {}, {}, set(), set()
        # snap 是最近一次读工单时各档的哈希，heads 是每张单排进来时的那一份
        self.snap, self.heads = {}, {}
        # base 是停下的单停下当时的样子，settling 是上一拍看到它被改成的样子
        self.base, self.settling = {}, {}
        self.unread = ''

    def late(self):
        """需求目录里还没排进这一轮的工单档名。"""
        return {path.name for path in self.owner.plan.glob('工單-*.md')} - {t.path.name for t in self.book.values()}

    def read(self):
        """读工单，先记下每个工单档这一刻的哈希：之后拿它认还没开工的单有没有被改过。"""
        self.snap = {path.name: ticket_seal.digest(path) for path in self.owner.plan.glob('工單-*.md')}
        return parse(self.owner.plan)

    def park(self, t, blocked):
        """这张单停下：记下它现在的样子，之后有人改了工单或写了解除阻塞才认得出来。"""
        name = t.path.stem
        self.state[t.key], self.owner.stops[name] = 'stopped', blocked
        self.base[name] = marks(self.owner.plan, {name: blocked})[name]

    def admit(self, found, again=(), edited=()):
        """把读出来的工单排进这一轮：没见过的照进度定状态；again 是停下后有人处理过的单名，edited 是还没开工就被改过的单，
        都换成现在的写法重新排队（波次、清单改了，先后跟着重算）。"""
        owner = self.owner
        for t in found:
            name, fresh = t.path.stem, t.key not in self.state
            if not (fresh or name in again or t.key in edited):
                continue
            # 新指定或更換分支時，即使目錄相同也要核對原倉內容，再建立驗收快照。
            if t.expected_branch and (fresh or self.book[t.key].expected_branch != t.expected_branch or name in again):
                self.synced.discard(t.repo)
            if t.key in edited:
                old = self.book[t.key]
                self.pending.remove(old)
                # 等待原因沒變時保留上次通知；清單沒變則連原本的預約一起保留。
                if t.key in self.intended and (old.repo, old.files, old.verify) != (t.repo, t.files, t.verify):
                    owner.shadows[old.repo].finish(t.key)
                    self.intended.discard(t.key)
            self.book[t.key], self.heads[t.key] = t, self.snap.get(t.path.name)
            owner.handoffs.pop(name, None)
            owner.notices.pop(name, None)
            if not fresh or name not in self.held_back:
                owner.notified.discard(name)
            if fresh and self.past.get(name, {}).get('done'):
                self.state[t.key] = 'done'
            elif fresh and ticket_seal.sealed(t.path) == 'ok':
                # 旧线验过并封存、之后没被动过的单：成果已经在原仓里，照算完成
                self.state[t.key] = 'done'
                owner.log('sealed', t)
            elif fresh and name in self.held_back:
                self.park(t, self.held_back[name])
                if reason := self.past.get(name, {}).get('handoff'):
                    owner.handoffs[name] = reason
                owner.said.append(f'停下 {name}：本輪未續跑，維持原結論')
            elif not t.verify and not t.files:
                self.park(t, False)
                owner.log('stopped', t, why='「改的文件」清單是空的或寫法不合規矩')
            else:
                self.state[t.key] = 'pending'
                self.pending.append(t)
                if name in again and self.past.get(name, {}).get('prepare_failed'):
                    self.synced.discard(t.repo)
                owner.queued_at.setdefault(t.key, time.monotonic())
        # 只对齐还有单要做的仓：单都做完、或旧线封存过的仓不碰
        for repo in sorted({t.repo for t in self.pending} - self.synced):
            owner.shadows.setdefault(repo, Shadow(repo))
            for t in list(self.pending):
                if t.repo == repo and t.expected_branch:
                    try:
                        owner.shadows[repo].check_branch(t.expected_branch)
                    except RuntimeError as error:
                        self.pending.remove(t)
                        self.park(t, False)
                        owner.log('stopped', t, why=str(error))
            local = [t for t in self.pending if t.repo == repo]
            if not local:
                continue
            blocked = owner.shadows[repo].ensure(next((t.expected_branch for t in local if t.expected_branch), None))
            owner.log('sync', repo=str(repo), **({'held': blocked} if blocked else {}))
            # 舊批次可能已合併卻未寫回，不能讓驗證單拿尚未交付的內容當原倉成果。
            if not blocked:
                self.synced.add(repo)
                continue
            for t in list(self.pending):
                if t.repo == repo and (not t.files or set(t.files).intersection(blocked)):
                    self.pending.remove(t)
                    self.park(t, True)
                    owner.log('stopped', t, why='寫回阻塞，原倉與影子倉尚未同步：' + '、'.join(blocked))
        order = sorted(self.book.values(), key=lambda t: (t.wave, t.path.name))
        self.deps = dependencies(order)
        # 補單或改波次後，舊預約可能反過來卡住新前置。同檔必須讓前置先重新排入。
        for t in self.pending:
            if t.key in self.intended and any(self.state[u.key] != 'done' for u in self.deps[t.key]):
                owner.shadows[t.repo].finish(t.key)
                self.intended.remove(t.key)
        # 验证单之间只排先后（共用设备时一次一张）：前面波次的验证单做完或停下，后面的才开始，前面停下不连累后面
        self.after = {t.key: [u for u in order if t.requires is None and t.verify and u.verify and t.repo == u.repo and u.wave < t.wave] for t in order}

    def follow(self):
        """需求目录有动静就重读工单：多了新工单、停下的单有人处理过、有人再下了一次 start（停下的全部再试）。"""
        owner = self.owner
        parked = {t.path.stem: t for t in self.book.values() if self.state[t.key] == 'stopped'}
        now = marks(owner.plan, {name: owner.stops[name] for name in parked})
        moved = {name: now[name] for name in ready_to_resume(self.base, now, owner.resume_counts)}
        # 隔一拍内容不再变才算改完
        again, self.settling = {name for name in moved if self.settling.get(name) == moved[name]}, moved
        manual = owner.nudged
        edited = {t.key for t in self.pending if t.path.is_file() and ticket_seal.digest(t.path) != self.heads[t.key]}
        if not (manual or again or edited or self.late()):
            return
        try:
            found = self.read()
        except ValueError as error:
            # 變更讀不進來就釋放舊清單的預約，避免拿著舊工單反覆搶槽。
            self.unread = str(error) if not edited or self.late() else ''
            for key in edited:
                t = self.book[key]
                self.pending.remove(t)
                if key in self.intended:
                    owner.shadows[t.repo].finish(key)
                    self.intended.remove(key)
                owner.queued_at.pop(key, None)
                self.park(t, False)
                owner.log('stopped', t, why=f'排隊時工單有改動，重新預檢未通過：{error}')
            return
        self.unread = ''
        # 只有確實要接新單、重排或續跑才查，避免在每秒一次的排程迴圈輪詢 Orca。
        if item_status(owner.plan) in CANCELED:
            raise PlanCanceled
        if manual:
            owner.nudged = False
        again = (set(parked) if manual else again) & {t.path.stem for t in found}
        if again and not manual:
            owner.resumes += 1
            owner.resume_counts = count_resumes(owner.resume_counts, again)
            owner.pause(None)
        if again:
            with owner.guard:
                owner.said[:] = [text for text in owner.said if not any(text.startswith((f'停下 {name}：', f'待負責 Bot 接手 {name}：')) for name in again)]
            for name in again:
                del owner.stops[name], self.base[name]
                self.intended.discard(parked[name].key)
                self.told.pop(parked[name].key, None)
            # 这一轮里它走到哪（验过哪几点、施工到哪个提交）要带着接下去
            self.past = owner.past()
            owner.log('resumed', by=['手動 start'] if manual else sorted(again), count=owner.resumes)
        edited = {t.key for t in found if t.key in edited and self.snap[t.path.name] != self.heads[t.key]}
        if edited:
            self.past = owner.past()
            owner.log('replanned', tickets=sorted(self.book[key].path.stem for key in edited))
        self.admit(found, again, edited)

    def stuck(self):
        """卡在停下的单后面、这一轮等不到的单，{单: 它等的那张}；前置的前置停下也算。"""
        return blocked_by(self.pending, self.deps, {k for k, state in self.state.items() if state == 'stopped'})

    def launch(self, pool, dead):
        """能开工的单交给工人；还得等的记下在等谁，卡在停下的单后面的也先等着。"""
        owner = self.owner
        checked = False
        waiting = {}
        for t in list(self.pending):
            if t.key in dead:
                blocker = f'{dead[t.key].path.stem}（已停下，處理後接著做）'
            else:
                blocker = (next((u.path.stem for u in self.deps[t.key] if self.state[u.key] != 'done'), None)
                           or next((u.path.stem for u in self.after[t.key] if self.state[u.key] == 'pending' and u.key not in dead), None))
            if not blocker:
                shadow = owner.shadows[t.repo]
                if t.key not in self.intended:
                    # 验证单在自己的槽位里对主线一个固定提交只读，不排文件的队
                    shadow.intend(t.key, f'{owner.plan.name}/{t.path.stem}', () if t.verify else t.files, owner.plan / '.line.lock')
                    self.intended.add(t.key)
                blocker = shadow.ready(t.key)
            if blocker:
                if self.told.get(t.key) != blocker:
                    self.told[t.key] = blocker
                    owner.log('waiting', t, on=blocker)
                continue
            slot = shadow.claim(t.branch())
            if slot is None:
                reason = f'{t.repo.name} 空閒槽位'
                if self.told.get(t.key) != reason:
                    self.told[t.key] = reason
                    owner.log('waiting', t, on=reason, resource='slot')
                    waiting.setdefault(t.repo, []).append(t.path.stem)
                continue
            try:
                if not checked:
                    if item_status(owner.plan) in CANCELED:
                        raise PlanCanceled
                    checked = True
                job = pool.submit(owner.work, t, self.past.get(t.path.stem, {}), slot, self.heads[t.key])
            except BaseException:
                slot.handle.close()
                raise
            self.pending.remove(t)
            self.running[job] = t
        for repo, names in waiting.items():
            dispatch_usage.note(owner.plan, f'{repo.name} 等待空閒槽位：' + '、'.join(names))

    def run(self):
        """跑到没有单能再往下做为止，回（完成几张，一共几张）。卡在停下的单后面的到这时才记成跳过。"""
        owner = self.owner
        self.admit(self.read())
        # 先等事项开好，后面的进度才有地方写
        opened = dispatch_usage.note(owner.plan, f'新線開始：{len(self.pending)} 張工單，進度逐條寫在這裡', status='in-progress',
                                     create=True, lead='施工')
        if opened:
            opened.result()
        checked = time.monotonic()
        with ThreadPoolExecutor(max_workers=64) as pool:
            while True:
                self.follow()
                dead = self.stuck()
                self.launch(pool, dead)
                # 等槽、準備工作樹或編譯時可能沒有模型子程序。只有仍可推進的需求才校正。
                if not self.running and len(dead) == len(self.pending):
                    if self.unread or not self.late():
                        break
                    time.sleep(1)
                    continue
                interval = 12 if owner.plan in dispatch_usage.pending_bind else 60
                if time.monotonic() - checked >= interval:
                    dispatch_usage.sync_busy(owner.plan)
                    checked = time.monotonic()
                if not self.running:
                    time.sleep(1)
                    continue
                halted = []
                for future in wait(self.running, timeout=1, return_when=FIRST_COMPLETED)[0]:
                    t = self.running.pop(future)
                    self.state[t.key] = future.result()
                    if self.state[t.key] == 'pending':
                        self.intended.discard(t.key)
                        self.pending.append(t)
                    elif self.state[t.key] == 'stopped':
                        self.park(t, owner.stops[t.path.stem])
                        halted.append(t)
                behind = self.stuck() if halted else {}
                if halted and (self.running or len(behind) < len(self.pending)):
                    for t in halted:
                        owner.alert(t, [self.book[key].path.stem for key, failed in behind.items() if failed.key == t.key])
        for t in self.pending:
            self.state[t.key] = 'skipped'
            owner.log('skipped', t, why=f'前置 {dead[t.key].path.stem} 沒有完成')
        if self.unread:
            owner.said.append(f'停下：{self.unread}')
        return sum(state == 'done' for state in self.state.values()), len(self.book) + bool(self.unread)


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


def retire(file, state):
    """预检删自己的排程：Orca 删的时候可能当场收掉这个预检，来不及删状态档。先挪进 GONE 再删排程，删掉了才清；
    没删成的下次预检接着删，排程已经不在的由 start 核对后清掉。"""
    GONE.mkdir(parents=True, exist_ok=True, mode=0o700)
    tomb = GONE / file.name
    try:
        file.replace(tomb)
    except FileNotFoundError:
        # 負責程序與預檢可能同時看見取消，只由先移走狀態檔的一方刪排程。
        return
    drop(tomb, state)


def sweep():
    """清掉 GONE 里排程已经不在 Orca 的状态档。"""
    tombs = [file for file in GONE.glob('*') if file.is_file()] if GONE.is_dir() else []
    listed = tombs and dispatch_usage.orca('automations', 'list')
    if not listed:
        return
    alive = {item['id'] for item in listed['automations']}
    for file in tombs:
        try:
            if json.loads(file.read_text())['id'] not in alive:
                file.unlink()
        except FileNotFoundError:
            pass


def watch_of(plan, folder=WATCH):
    """这条需求在 folder 里的状态档和内容（默认是新线的预检，PATROL 是旧线的需求巡查），没有回 (None, None)。"""
    for file in folder.glob('*') if folder.is_dir() else ():
        if not file.suffix and file.is_file():
            try:
                state = json.loads(file.read_text())
            except FileNotFoundError:
                continue
            if state.get('plan') == str(plan):
                return file, state
    return None, None


def unwatch(plan):
    file, state = watch_of(plan)
    if file:
        # 舊排程刪除逾時也只能重試清理，避免兩份巡查同時接手。
        retire(file, state)
    return state or {}


CANCELED = ('canceled', 'cancelled')


class PlanCanceled(Exception):
    """已確認整條需求被取消，停止派新工作。"""


def item_status(plan, state=None):
    """这条需求的 Orca 事项是不是已经被关掉；没有事项、问不到都不算。"""
    try:
        number = (plan / '.orca-事項').read_text().split()[0]
    except (OSError, IndexError):
        return None
    # 只有獨立預檢要還原派工身份，負責程序沿用自己的環境。
    if state is not None:
        os.environ.update(ORCA_AGENT_SESSION_ID=state['chat'], PATH=state['path'], **({'ORCA_CLI_COMMAND': state['cli']} if state['cli'] else {}))
    return ((dispatch_usage.orca('bot', 'item', 'show', number) or {}).get('item') or {}).get('status')


def preview(plan):
    """只检查工单和先后，不起模型：印每张单的波次和类型、同文件的先后，写得不合规矩的列出来。"""
    plan = Path(plan).resolve()
    tickets = parse(plan)
    deps = dependencies(tickets)
    for i, t in enumerate(tickets):
        print(f'第 {t.wave} 波 · {t.repo.name} · {t.path.name} · '
              + ('取證：交成品、不改代碼' if t.evidence else '只驗不施工' if t.verify else f'施工 {len(t.files)} 個檔'))
        for u in tickets[:i]:
            both = sorted(set(u.files) & set(t.files)) if u.repo == t.repo and not (u.verify or t.verify) else []
            if both:
                print(f'  依序施工 {u.path.name} → {t.path.name}，共用 ' + '、'.join(both))
        ahead = [u for u in tickets[:i] if not u.verify and u.repo == t.repo and u.wave < t.wave]
        if t.requires is not None or t.verify:
            print('  實際前置（含同檔）' + ('、'.join(u.path.stem for u in deps[t.key]) or '無'))
        elif ahead:
            print(f'  要等前面波次的 {len(ahead)} 張施工單全部合併才開工，其中一張停下它就跟著等；沒有先後依賴就放同一波，檔案和模擬器由腳本排')
    found = flaws(plan, tickets)
    print('\n'.join(['工單預檢未通過：', *found]) if found else '預檢完成，沒有啟動模型')
    return int(bool(found))


def start(plan):
    """在背景起负责程序。在 Orca 对话里另登记一个预检：负责程序死了由预检直接拉起，连死三次或太久没进度才叫醒 Bot。"""
    # 只认安装好的那份：从源码仓直接起的，安装器的版本和回退都管不到，改源码仓会直接改到在跑的单
    if HERE.resolve() != (Path.home() / '.omp/agent/scripts').resolve() and not os.environ.get('LINE_LAB'):
        print(f'這份 line.py 不是線上安裝的（{HERE}），沒有開跑：派工請用 ~/.omp/agent/scripts/plan-run.sh <需求目錄>')
        return 1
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
        try:
            os.kill(int(lock.read_text()), signal.SIGUSR1)
        except (FileNotFoundError, ProcessLookupError, ValueError):
            print('負責程序或需求目錄已切換，未送出續跑訊號，請先核對歸檔。')
            return 1
        print('這條需求的負責程序還在，已叫它再跑一輪：新加的工單會排進來，停下的單再試一次；工單沒改的單不會原樣重派。' + ACTIVE_ITEM)
        return 0
    if not plan.is_dir():
        print('原需求目錄已移走，沒有重複派工。')
        return 1
    # 手動續跑只重建巡查，不因守候程序已退出就重置自動續跑次數。
    previous = unwatch(plan)
    sweep()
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
        keep(WATCH / key, dict(id=made['automation']['id'], plan=str(plan), chat=chat, since=time.time(), restarts=0,
                               resumes=previous.get('resumes', 0), resume_counts=previous.get('resume_counts', {}),
                               path=os.environ['PATH'], cli=os.environ.get('ORCA_CLI_COMMAND', '')))
    print(f'新線負責程序已在背景啟動 {launch(plan, chat)}，日誌 {plan}/line.run.log；'
          + '只用 .orca-事項 綁定的事項，不另開。' + ACTIVE_ITEM
          + ('預檢已登記，程序死了會自動拉起' if made else '沒有登記 Orca 預檢（不在 Orca 對話裡或登記失敗），程序死了要手動重跑'))
    # 接管旧需求：旧线登记的需求巡查先记成 done 再删，免得它盯着已经不在的旧程序反复叫醒 Bot
    file, state = watch_of(plan, PATROL)
    if file:
        keep(file, dict(state, done=True))
        drop(file, state)
    return 0


def stalled(plan, rows, since, now):
    """只看本需求未結束階段的工具事件。單 A 在工作，不能掩蓋單 B 已卡住。"""
    limit = SETTINGS.get('idle_seconds', 1200)
    active = {}
    for row in rows:
        if row['at'] < since:
            continue
        name = row.get('ticket')
        if row['e'] == 'finished':
            active.clear()
        elif row['e'] == 'stage' and name:
            active[name] = row['at']
        elif row['e'] in ('stage_done', 'started', 'stopped', 'verified', 'merged'):
            active.pop(name, None)
    if not active:
        last = rows[-1] if rows else {}
        idle = now - max(since, last.get('at', 0))
        return {'負責程序': idle} if idle >= limit and last.get('e') != 'finished' else {}
    delays = {}
    for name, began in active.items():
        try:
            # omp-stage 只在實際消息及工具起止時寫入，不以程序還在當作進展。
            began = max(began, (plan / '事件' / (name + '.jsonl')).stat().st_mtime)
        except FileNotFoundError:
            pass
        if now - began >= limit:
            delays[name] = now - began
    return delays


def check(key):
    """Orca 预检，十分钟一次，回 0 才叫醒 Bot。负责程序死了而需求没收尾就直接拉起，最多三次；活着但太久没有进度也叫醒。
    有单停下、负责程序已经不在时：工单被改过或写了解除阻塞才续跑，没改不动；续跑有次数上限，停太久没人处理就收掉。"""
    file = WATCH / uuid.UUID(key).hex
    if not file.exists():
        tomb = GONE / file.name
        if tomb.is_file():
            # 上次删自己的排程没删成：接着删
            drop(tomb, json.loads(tomb.read_text()))
        return 1
    try:
        original = file.read_text()
        state = json.loads(original)
    except FileNotFoundError:
        return 1
    plan, now = Path(state['plan']), time.time()
    ledger = plan / '事件.jsonl'
    damaged = False
    try:
        stamp = ledger.stat().st_mtime_ns if ledger.is_file() else None
        rows = [json.loads(line) for line in ledger.read_text().splitlines() if line.strip()] if stamp is not None else []
    except FileNotFoundError:
        return 1
    except (json.JSONDecodeError, UnicodeDecodeError):
        rows, damaged = [], True
    last = rows[-1] if rows else {}
    alive = held(plan / '.line.lock')
    if not plan.is_dir():
        retire(file, state)
        return 1
    # 已取消的需求，即使負責程序意外退出、沒來得及寫 finished，也不能再拉起。
    # 正常工作中的不輪詢。守候時與預檢接手時都核對，done 仍走下方的一次通知。
    paused = state.get('paused')
    stale = stalled(plan, rows, state['since'], now) if alive and not paused else {}
    status = item_status(plan, state) if not alive or paused or stale else None
    # 查事項可能耗時。併發收尾、續跑或預檢已更新狀態時，不能用舊副本覆蓋。
    if not alive or paused or stale:
        try:
            if (file.read_text() != original or held(plan / '.line.lock') != alive
                    or (ledger.stat().st_mtime_ns if ledger.is_file() else None) != stamp):
                return 1
        except FileNotFoundError:
            return 1
        if stale:
            stale = stalled(plan, rows, state['since'], now)
    if status in CANCELED:
        retire(file, state)
        return 1
    if damaged:
        # 工人仍在寫入時不誤報。中斷留下不完整事件，不能猜測最後一步或重做。
        warning = '事件.jsonl 不完整，未自動重啟，請核對最後一筆事件'
        if alive or state.get('alert') == warning:
            return 1
        keep(file, dict(state, alert=warning))
        return 0
    # 已綁事項暫時讀不到時不能把未知狀態當作可重啟，下輪再核，不消耗恢復次數。
    finished = last.get('e') == 'finished' and last['at'] >= state['since']
    if (not alive and not status and (plan / '.orca-事項').is_file()
            and (not finished or (paused and last['outcome'] in RESUMABLE))):
        return 1
    revive = lambda: (os.environ.update(PATH=state['path'], **({'ORCA_CLI_COMMAND': state['cli']} if state['cli'] else {})),
                      launch(plan, state['chat']))
    if not alive and finished:
        # 全部完成、人叫停的，或停下太久没人处理：收掉预检
        if not paused or last['outcome'] not in RESUMABLE or now - last['at'] > SETTINGS['resume_hours'] * 3600:
            retire(file, state)
        elif status != 'done' and (changed := ready_to_resume(
                paused['seen'], paused_marks(plan, paused['stops'], paused.get('known') or {r.get('ticket') for r in rows}),
                state.get('resume_counts', {}))):
            state.pop('paused')
            # 没人动过的单交代给负责程序，这一轮不原样重派
            keep(file, dict(state, resumes=state['resumes'] + 1, since=now,
                            resume_counts=count_resumes(state.get('resume_counts', {}), paused['stops'].keys() & changed),
                            keep={name: blocked for name, blocked in paused['stops'].items() if name not in changed}))
            revive()
        elif not state.get('closed') and status == 'done':
            # 事项被关了而需求还有单停着：叫醒 Bot 一次，由它重开处理或把需求目录归档
            keep(file, dict(state, closed=True, alert=f'事項已關閉，但這條需求還有 {len(paused["stops"])} 張單停著沒做完（'
                            + '、'.join(paused['stops']) + '）。施工單的改動合併前只在工作樹裡、不在原倉。'
                            '要繼續就重開事項並處理停下的單；確定不做了就把需求目錄移到 _archive。'))
            return 0
        return 1
    if alive:
        # 僅通知卡住的單，不中斷、不重派。各單分開限頻。
        quiet = state.setdefault('quietTickets', {})
        alert = [f'{name} 已 {int(delay // 60)} 分鐘沒有新進度'
                 for name, delay in stale.items() if now >= quiet.get(name, 0)]
        if not alert:
            return 1
        quiet.update({name: now + 1740 for name in stale if now >= quiet.get(name, 0)})
        state.update(alert='負責程序還在跑，' + '、'.join(alert))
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
