"""One repository/wave. Take every declared path at once; release each ticket's paths once it is sealed."""
from concurrent.futures import FIRST_COMPLETED, ThreadPoolExecutor, wait
from contextlib import ExitStack, contextmanager
from pathlib import Path
import fcntl
import hashlib
import json
import os
import re
import subprocess
import sys
import threading
import time

import dispatch_usage
import ticket_seal

runner = Path(__file__).with_name('ticket-run.sh')
repo = Path(sys.argv[1]).resolve(strict=True)
wave = int(sys.argv[2])
tickets = [Path(line.rstrip('\n')) for line in sys.stdin if line.strip()]
plan = tickets[0].parent
locks = Path.home() / '.omp/run/ticket-coordination'
if '--check' not in sys.argv[3:]:
    locks.mkdir(mode=0o700, exist_ok=True, parents=True)


key = ticket_seal.path_key


identity = key(repo)[:20]


def log(message):
    with (plan / 'plan.run.log').open('a') as out:
        out.write(f'{time.strftime("%F %T")} {repo} 第 {wave} 波 {message}\n')


def progress(message):
    """節點進度：寫 plan.run.log，同時記進原需求的 Orca 事項。"""
    log(message)
    dispatch_usage.note(plan, f'{repo.name} 第 {wave} 波：{message}')


def scope(ticket):
    text = ticket.read_text().split('\n## 第 ', 1)[0]
    match = re.search(r'^- (?:改的文件|改的檔案)[:：][ \t]*(.*)$', text, re.M)
    if not match:
        return set()
    entries = [match[1]] if match[1] else []
    for line in text[match.end():].splitlines()[1:]:
        if not line.strip():
            continue
        if not line[0].isspace():
            if line.startswith(('- `', '* `')):
                return set()
            break
        if not re.match(r'^\s+[-*] ', line):
            return set()
        entries.append(line.strip()[2:].strip())
    paths = set()
    for entry in entries:
        item = re.fullmatch(r'(?:(?:新建|新增|修改|刪除|删除)\s*)?`([^`]+)`(?:\s*[（(][^）)]*[）)])?', entry)
        if not item or re.search(r'[*?{}\[\]]', item[1]):
            return set()
        path = (repo / item[1]).resolve()
        if repo not in path.parents or path.is_dir() or item[1].endswith('/'):
            return set()
        paths.add(str(path))
    return paths


def verification(ticket):
    return bool(re.search(r'(?m)^- (?:類型|类型)：(?:驗證|验证)', ticket.read_text().split('\n## 第 ', 1)[0]))


def ios_lane(tickets):
    # 只用 iOS 模擬器的驗證單走獨立驗收鎖，可和安卓驗收並行；回傳模擬器 UDID，不符則 None
    found = [re.search(r'(?m)^- (?:裝置|装置)：(.+)$', t.read_text().split('\n## 第 ', 1)[0]) for t in tickets]
    if not all(found) or not all(map(verification, tickets)):
        return None
    text = ' '.join(m[1] for m in found)
    if not re.search(r'iOS|iPhone|iPad', text, re.I) or re.search(r'Android|安卓|emulator|Pixel', text, re.I):
        return None
    return sorted({u.upper() for u in re.findall(r'[0-9A-F]{8}(?:-[0-9A-F]{4}){3}-[0-9A-F]{12}', text, re.I)})


offset, holder = ticket_seal.offset, ticket_seal.holder


def owner(pid):
    """持锁进程属于哪个需求。"""
    taker = ticket_seal.taker_plan(pid)
    return taker.name if taker else f'程序 {pid}'


def legacy_alive(mark):
    """旧版标记（整仓意向、17:06 版排队）的进程还在：旧版没有标记锁，只能按 pid 看。"""
    try:
        pid = int(mark.name.split('-')[1])
    except (ValueError, IndexError):
        return False
    return 'plan-group.py' in subprocess.run(['/bin/ps', '-p', str(pid), '-o', 'command='], capture_output=True, text=True).stdout


def queued(mark):
    """排队标记的主人还活着：主人排队期间一直 flock 着标记，别人拿得到锁就是死的。"""
    try:
        with mark.open('rb') as probe:
            fcntl.flock(probe, fcntl.LOCK_SH | fcntl.LOCK_NB)
    except BlockingIOError:
        return True
    except OSError:
        return False
    return False


def ahead(folder, mark, wanted, names):
    """比自己早排队、要的文件和自己相交的组：先到先得。回要写进日志的一句，没人挡回 None。"""
    # 换版过渡：旧版范围不明的组挂着整仓意向时排在最前，免得被轮询抢光
    legacy = locks / (identity + '.whole')
    for other in sorted(legacy.iterdir()) if legacy.is_dir() else ():
        if legacy_alive(other):
            return f'整倉 ← {Path(other.read_text() or other.name).name}（舊版整倉獨佔）'
    for other in sorted(folder.iterdir()):
        if other.name >= mark.name:
            break
        try:
            state = json.loads(other.read_text())
            shared = wanted.intersection(state['offsets'])
        except (OSError, ValueError, KeyError, TypeError):
            continue
        if not (queued(other) if state.get('v') else legacy_alive(other)):
            other.unlink(missing_ok=True)
            continue
        if shared:
            return f'{names[min(shared)]} ← {Path(state["plan"]).name}（排在前面）'
    return None


def grab(handle, wanted):
    """一次拿齐：任何一把拿不到就全放，不抱着部分锁等。回卡住的 (位移, 持有者 pid)，都拿到回 None。"""
    taken = []
    for at in sorted(wanted):
        try:
            fcntl.lockf(handle, fcntl.LOCK_EX | fcntl.LOCK_NB, 1, at)
        except OSError:
            for done in taken:
                fcntl.lockf(handle, fcntl.LOCK_UN, 1, done)
            return at, holder(handle, at)
        taken.append(at)
    return None


reserved = {}


@contextmanager
def reservation(scopes):
    # 每个文件一把字节锁；验证单不写文件，不占预约。先登记排队，前面没有相交的排队者、且全部拿得到才进
    scopes = {t: s for t, s in scopes.items() if not verification(t)}
    if not scopes:
        yield
        return
    wanted = {t: {offset(p) for p in paths} for t, paths in scopes.items()}
    names = {offset(p): Path(p).name for paths in scopes.values() for p in paths}
    mine = set().union(*wanted.values())
    folder = locks / (identity + '.queue')
    folder.mkdir(exist_ok=True)
    mark = folder / f'{time.time_ns()}-{os.getpid()}'
    draft = locks / f'.queue-{os.getpid()}-{mark.name}'
    with draft.open('w') as flag:
        # 先锁好、写好再改名进队列，别人看到标记时一定锁着
        fcntl.flock(flag, fcntl.LOCK_EX)
        flag.write(json.dumps(dict(v=2, plan=str(plan), offsets=sorted(mine))))
        flag.flush()
        draft.rename(mark)
        handle = (locks / (identity + '.paths')).open('a+b')
        try:
            last = None
            # 卡点变了才查持有者、写一行，不每 5 秒跑 ps、不刷事项
            while (blocker := ahead(folder, mark, mine, names) or grab(handle, mine)):
                if blocker != last:
                    last = blocker
                    if isinstance(blocker, str):
                        progress('排隊：等檔案 ' + blocker)
                    elif blocker[1]:
                        progress(f'排隊：等檔案 {names[blocker[0]]} ← {owner(blocker[1])}')
                time.sleep(5)
        except BaseException:
            handle.close()
            raise
        finally:
            mark.unlink(missing_ok=True)
    with handle:
        reserved.update(handle=handle, tickets=wanted)
        try:
            yield
        finally:
            reserved.clear()


def release(ticket):
    """封存后放掉只属于这张单的文件，同组其他单还要用的留着。"""
    if 'handle' not in reserved:
        return
    mine = reserved['tickets'].pop(ticket, set())
    keep = set().union(*reserved['tickets'].values())
    for at in mine - keep:
        fcntl.lockf(reserved['handle'], fcntl.LOCK_UN, 1, at)


def admit_queue():
    # 開工前核一次本批副本沒被改過；每批始終用送出時的副本，線上換版不影響排隊中的批次
    lock = plan / '.plan.lock'
    if runner.parent != plan / '.腳本' or not (lock / 'owner.json').exists():
        return
    with (lock / 'owner.json').open('r') as guard:
        fcntl.flock(guard, fcntl.LOCK_EX)
        if (lock / 'started').exists():
            return
        expected = json.loads((plan / '腳本版本.json').read_text())
        if not expected:
            raise RuntimeError('缺少派工版本')
        if any(hashlib.sha256((runner.parent / n).read_bytes()).hexdigest() != v for n,v in expected.items()):
            raise RuntimeError('排隊副本有異動，停止核對')
        (lock / 'started').touch()


@contextmanager
def phase(exclusive, lane='', parallel=False):
    # Independent plans can write together. Validation sees a stable checkout.
    # 施工拿共享，验收拿独占；parallel 时同仓验收共享 .phase.review、只和施工互斥
    # 进场都过 .phase.entry：在等施工退场的验收握着它，后到的施工进不来；施工在等验收时同理，不再另设让路
    with ExitStack() as files:
        handle, ios, review, entry = (files.enter_context((locks / (identity + name)).open('a+b'))
                                      for name in ('.phase', '.phase.ios', '.phase.review', '.phase.entry'))
        if not exclusive:
            # 闸口只被别的施工瞬间占用不记；等过 10 秒或卡在验收持有的锁上才记一行
            waited = False
            for _ in range(10):
                if free(entry):
                    break
                time.sleep(1)
            else:
                progress('施工等同倉驗收退場')
                waited = True
                fcntl.flock(entry, fcntl.LOCK_EX)
            for gate, mode in ((handle, fcntl.LOCK_SH), (ios, fcntl.LOCK_SH), (review, fcntl.LOCK_EX)):
                try:
                    fcntl.flock(gate, mode | fcntl.LOCK_NB)
                except BlockingIOError:
                    if not waited:
                        progress('施工等同倉驗收退場')
                        waited = True
                    fcntl.flock(gate, mode)
            fcntl.flock(review, fcntl.LOCK_UN)
            fcntl.flock(entry, fcntl.LOCK_UN)
            admit_queue()
            yield
            return
        if lane:
            fcntl.flock(ios, fcntl.LOCK_EX)
        else:
            fcntl.flock(entry, fcntl.LOCK_EX)
            fcntl.flock(review, fcntl.LOCK_SH if parallel else fcntl.LOCK_EX)
            fcntl.flock(handle, fcntl.LOCK_EX)
            if parallel:
                fcntl.flock(handle, fcntl.LOCK_UN)
            fcntl.flock(entry, fcntl.LOCK_UN)
        admit_queue()
        yield


@contextmanager
def review_slot(lane, count):
    # 同倉驗收道：一道時排隊等；多道時拿第一把空著的，每道各用一台裝置
    names = [identity + '.review' + lane] + [f'{identity}.review{lane}.{i}' for i in range(1, count)]
    with ExitStack() as files:
        gates = [files.enter_context((locks / name).open('a+b')) for name in names]
        if count == 1:
            fcntl.flock(gates[0], fcntl.LOCK_EX)
            yield
            return
        while not any(free(gate) for gate in gates):
            time.sleep(5)
        yield


def free(gate):
    try:
        fcntl.flock(gate, fcntl.LOCK_EX | fcntl.LOCK_NB)
        return True
    except BlockingIOError:
        return False


def reader_env():
    # 複核、抽查、診斷、顧問也是工單會話：同樣不讀圖
    return dict(os.environ, TICKET_WORKER='1', SAFE_MOBILE_CONFIG=os.devnull, PYTHONDONTWRITEBYTECODE='1')


def run(ticket, mode, paths=()):
    env = os.environ.copy()
    env['TICKET_SCOPE'] = json.dumps(sorted(paths), ensure_ascii=False)
    result = subprocess.run([runner, '--sync', mode, ticket], env=env,
                            stdout=subprocess.PIPE, text=True)
    if result.returncode:
        raise RuntimeError(f'{ticket.name} {mode} 中斷，退出碼 {result.returncode}')
    return result.stdout.strip()


def checkpoint(ticket):
    return plan / ('.' + ticket.stem + '.施工.json')


def fingerprint(ticket, paths):
    receipt = plan / ('回執-' + ticket.name)
    if not receipt.is_file() or not receipt.stat().st_size:
        return None
    state = {}
    for file in [ticket, receipt, *map(Path, sorted(paths))]:
        if file.is_file():
            digest = hashlib.sha256()
            with file.open('rb') as stream:
                for chunk in iter(lambda: stream.read(1024 * 1024), b''):
                    digest.update(chunk)
            state[str(file)] = digest.hexdigest()
        else:
            state[str(file)] = None
    return json.dumps(state, sort_keys=True)


def ticket_changed(ticket):
    """施工指紋記下的工單雜湊和現在不同：負責人改過工單。"""
    return json.loads(checkpoint(ticket).read_text()).get(str(ticket)) != ticket_seal.digest(ticket)


def reusable(ticket, paths):
    marker = checkpoint(ticket)
    if ticket_seal.sealed(ticket) == 'stale' and ticket_seal.construction_reusable(ticket):
        return True
    return marker.exists() and marker.read_text() == fingerprint(ticket, paths)


def write_one(ticket, paths):
    checkpoint(ticket).unlink(missing_ok=True)
    progress('施工 ' + ticket.name)
    if run(ticket, '--write-only', paths) != '写完':
        raise RuntimeError(f'{ticket.name} 施工未完成')
    state = fingerprint(ticket, paths)
    if state:
        checkpoint(ticket).write_text(state)
    progress('施工完成 ' + ticket.name)


def write_batch(pending, scopes):
    # 验证单不写仓，只补一份回执，不过施工闸
    for ticket in pending:
        if verification(ticket):
            write_one(ticket, scopes[ticket])
    pending = [t for t in pending if not verification(t)]
    if not pending:
        return
    # Give earlier conflicting tickets priority, leaving unrelated work runnable.
    with phase(False), ThreadPoolExecutor(max_workers=len(pending)) as pool:
        remaining = []
        for ticket in pending:
            if reusable(ticket, scopes[ticket]):
                log('沿用已完成施工，仍需驗收 ' + ticket.name)
            else:
                remaining.append(ticket)
        running = {}
        while remaining or running:
            busy = set().union(*running.values())
            for ticket in remaining.copy():
                paths = {key(p) for p in scopes[ticket]}
                if not busy.intersection(paths):
                    running[pool.submit(write_one, ticket, scopes[ticket])] = paths
                    remaining.remove(ticket)
                busy.update(paths)
            completed, _ = wait(running, return_when=FIRST_COMPLETED)
            for job in completed:
                del running[job]
                job.result()


def review_of(ticket):
    return plan / ('審查-' + ticket.name)


policy = json.loads(runner.with_name('routing.json').read_text())
workspace = repo.relative_to(Path.home() / 'project').parts[0] if Path.home() / 'project' in repo.parents else ''
lanes = max(1, int(policy.get('review_lanes', {}).get(workspace, 1)))


def route_file(ticket):
    return plan / ('.路由-' + ticket.stem + '.json')


def load_route(ticket):
    return json.loads(route_file(ticket).read_text())


def save_route(ticket, state):
    route_file(ticket).write_text(json.dumps(state, ensure_ascii=False, sort_keys=True, indent=1) + '\n')


def roles(tier, trial=False):
    rule = policy['tiers'][tier]
    picked = {'施工': rule['施工'], '驗收': rule['驗收'], '取證': 'task', '診斷': 'slow', '顧問': 'advisor',
              '抽查': 'slow', '複核': 'advisor'}
    if trial:
        picked['施工'] = policy['trial']['施工']
    return picked


TIERS = {'簡單': '簡單', '简单': '簡單', '一般': '一般', '複雜': '複雜', '复杂': '複雜', '高風險': '高風險', '高风险': '高風險'}


def declared_tier(ticket):
    """工單頭寫的分級，簡繁都認；沒寫回 None。"""
    lines = re.findall(r'(?m)^- 分[級级][：:](.*)$', ticket.read_text().split('\n## 第 ', 1)[0])
    if len(lines) != 1:
        return None
    # 整行只能是單一值，可帶括號註記；照抄四個選項或「簡單或一般」都不算
    found = re.fullmatch(r'\s*(' + '|'.join(TIERS) + r')\s*(?:[（(][^）)]*[）)])?\s*', lines[0])
    return TIERS[found[1]] if found else None


def ensure_route(ticket, paths):
    """每張單第一次派工時定下分級和各階段角色，之後續跑一律照這份，不隨共用設定變。"""
    if route_file(ticket).exists():
        return
    header = ticket.read_text().split('\n## 第 ', 1)[0]
    tier = declared_tier(ticket) or ('複雜' if re.search(r'(?m)^- (?:難度|难度)[：:]\s*(?:複雜|复杂)', header) else '一般')
    reason = re.search(r'(?m)^- 分級原因[：:]\s*(.+)$', header)
    trial = policy['trial']
    old = review_of(ticket).exists() or (plan / ('回執-' + ticket.name)).exists()
    arm = 'control'
    if (trial['enabled'] and tier == trial['tier'] and not old and 0 < len(paths) <= trial['max_files']
            and '- 施工上機：是' not in header.splitlines()):
        arm = 'trial' if int(key(str(ticket))[:8], 16) % 2 else 'control'
    rule = policy['tiers'][tier]
    save_route(ticket, dict(tier=tier, reason=reason[1] if reason else '未寫，按表頭預設', policy=policy['policy'],
                            arm=arm, roles=roles(tier, arm == 'trial'), audit=rule['audit'],
                            review2=bool(rule.get('review2')), upgraded=[], rejects=0, created=time.time()))
    dispatch_usage.event(ticket, '首次派工', tier=tier)


GENERATED = re.compile(r'(^|/)(l10n|i18n|generated|gen|locales?)/|\.(g|freezed|gr|config)\.dart$|(^|/)messages_[^/]*\.dart$|\.arb$|\.lock$')


def reassess(ticket, paths):
    """送驗前按實際 diff 重評分級，只升不降；diff 存進證據目錄。生成檔、多語檔不算。"""
    if not route_file(ticket).exists() or verification(ticket):
        return
    folder = plan / '證據' / ticket.stem
    folder.mkdir(parents=True, exist_ok=True)
    names = [str(Path(p).relative_to(repo)) for p in sorted(paths)]
    # 含已暫存與未追蹤的新檔；diff 失敗就當成大改動，不當安全
    git = ['git', '-C', str(repo)]
    text = dict(capture_output=True, text=True, errors='replace')
    base = subprocess.run(git + ['diff', 'HEAD', '--', *names], **text)
    if base.returncode:
        base = subprocess.run(git + ['diff', '--cached', '--', *names], **text)
    fresh = subprocess.run(git + ['ls-files', '--others', '--exclude-standard', '--', *names], **text)
    new = fresh.stdout.splitlines()
    diff = base.stdout + ''.join(subprocess.run(git + ['diff', '--no-index', '--', '/dev/null', f], **text).stdout
                                 for f in new[:200])
    (folder / '送驗.diff').write_text(diff)
    added, current = [], ''
    for line in diff.splitlines():
        if line.startswith('+++ '):
            current = line[6:] if line.startswith('+++ b/') else ''
        elif line.startswith('+') and not GENERATED.search(current):
            added.append(line[1:])
    # 超過 200 個的未追蹤檔不寫進 diff，但仍逐檔掃敏感詞（每檔前 1 MB）
    for f in new[200:]:
        if not GENERATED.search(f) and (repo / f).is_file():
            with (repo / f).open('rb') as stream:
                data = stream.read(1 << 20)
            if b'\0' not in data[:8192]:
                added.extend(data.decode(errors='replace').splitlines())
    # routing.json 關掉自動升級時只留送驗 diff 作證據
    if not policy.get('auto_upgrade', True):
        return
    names = [n for n in names if not GENERATED.search(n)]
    state = load_route(ticket)
    order = policy['order']
    found = state['tier']
    why = []
    if re.search(policy['sensitive'], '\n'.join(added + names), re.I):
        found, why = '高風險', ['改動含敏感詞']
    elif base.returncode or fresh.returncode:
        found, why = '複雜', ['git diff 失敗，看不到改動']
    elif len(new) > 200:
        found, why = '複雜', [f'未追蹤新檔 {len(new)} 個']
    elif (len(added) > policy['complex_lines'] or len(names) >= policy['complex_files']
          or re.search(policy['complex_paths'], '\n'.join(names))):
        found, why = '複雜', [f'改動 {len(added)} 行、{len(names)} 個檔或含共用目錄']
    if order.index(found) > order.index(state['tier']):
        state['upgraded'].append(dict(at=time.time(), to=found, why=why))
        rule = policy['tiers'][found]
        state.update(tier=found, audit=max(state['audit'], rule['audit']), review2=state['review2'] or bool(rule.get('review2')),
                     roles=roles(found))
        save_route(ticket, state)
        log(f'送驗前重評 {ticket.name}：升為{found}（{"、".join(why)}）')


def extra_file(ticket):
    return ticket_seal.extra_file(ticket)


def disputed(ticket):
    """加驗回過「不同意」，而且之後工單、回執都沒改：等負責人決定，不續跑。帳本也記一份，刪加驗檔躲不掉。"""
    return ticket_seal.open_dispute(ticket)


def second_look(ticket, check):
    """通過後：高風險必做 Fable 複核，其餘按比例 Opus High 抽查。看不到審查結論，回「不同意」就暫停待核。
    結論記在 .加驗-工單名.json 並綁進封存；同一次驗收已同意的不重跑，不同意的續跑也不會放行。"""
    if not route_file(ticket).exists():
        return
    state = load_route(ticket)
    # 路由檔在需求目錄裡可被手改：分級不低於工單頭寫的，抽查率和複核不低於 routing.json 該級設定
    order = policy['order']
    tier = max(state['tier'], declared_tier(ticket) or state['tier'], key=order.index)
    rule = policy['tiers'][tier]
    state['audit'] = max(state.get('audit', 0), rule['audit'])
    state['review2'] = bool(state.get('review2')) or bool(rule.get('review2'))
    row = ticket_seal.review_session(check) or {}
    session = row.get('session')
    done = json.loads(extra_file(ticket).read_text()) if extra_file(ticket).exists() else {}
    argued = ticket_seal.argued(ticket)
    # 抽查回過不同意（加驗檔或帳本），重做後一定再抽查，不能靠重抽躲掉
    sampled = (int(hashlib.sha256(str(session).encode()).hexdigest()[:8], 16) / 2 ** 32 < state['audit']
               or '抽查' in argued or done.get('抽查', {}).get('verdict') == '不同意')
    receipt = plan / ('回執-' + ticket.name)
    for stage, wanted in (('複核', state['review2']), ('抽查', sampled)):
        if not wanted:
            continue
        rec = ticket_seal.extra_record(ticket, stage, session)
        if rec:
            if rec['verdict'] == '同意':
                continue
            raise RuntimeError(f'{ticket.name} {stage}不同意，等負責人決定，見 {stage}-{ticket.name}')
        report = plan / f'{stage}-{ticket.name}'
        prompt = (f'只讀{stage}。工單 {ticket}；送驗 diff {plan / "證據" / ticket.stem / "送驗.diff"}；'
                  f'證據目錄 {plan / "證據" / ticket.stem}。不看別人的審查結論，按原需求逐條核對實作和證據。'
                  '第一行只寫「同意」或「不同意」，之後列依據；不寫檔。')
        log(f'通過後{stage} {ticket.name}')
        result = subprocess.run([sys.executable, '-B', runner.with_name('omp-stage.py'), stage, ticket,
                                 '--config', runner.with_name('ticket-output.yml'), '--max-time', '20m',
                                 '--tools', 'read,grep,glob', '--only-mcp=none', '--no-title', prompt],
                                cwd=repo, stdout=subprocess.PIPE, text=True, env=reader_env())
        text = result.stdout.strip()
        report.write_text(text + '\n')
        if result.returncode or not text:
            raise RuntimeError(f'{ticket.name} {stage}未完成，見 {report.name}')
        verdict = re.sub(r'[\s*#「」。.：:]', '', text.split('\n', 1)[0])
        if verdict not in ('同意', '不同意'):
            raise RuntimeError(f'{ticket.name} {stage}首行無法判定，未記結論，續跑會重跑，見 {report.name}')
        done[stage] = dict(verdict=verdict, review_session=session, at=time.time(),
                           ticket_sha=ticket_seal.digest(ticket), receipt_sha=ticket_seal.digest(receipt))
        extra_file(ticket).write_text(json.dumps(done, ensure_ascii=False, indent=1) + '\n')
        ticket_seal.record_extra(ticket, stage, done[stage])
        if verdict != '同意':
            raise RuntimeError(f'{ticket.name} {stage}不同意，等負責人決定，見 {report.name}')


def finish(ticket, check, paths):
    second_look(ticket, check)
    ticket_seal.seal(ticket, check, paths)
    checkpoint(ticket).unlink(missing_ok=True)
    release(ticket)
    progress('通過並封存 ' + ticket.name)


ERROR = re.compile(r'^\s*error • (.+?) • (\S+?):\d+:\d+ • (\S+)\s*$', re.M)
baseline = None


def analyze():
    """Flutter 仓 lib 的 error，记（文件、代码、消息）不看行号；不是 Flutter 仓或关掉时回 None，跑不起来记一行再回 None。"""
    if not policy.get('compile_gate', True) or not (repo / 'pubspec.yaml').is_file() or not (repo / 'lib').is_dir():
        return None
    sdk = repo / '.fvm/flutter_sdk/bin/flutter'
    try:
        result = subprocess.run([str(sdk) if sdk.exists() else 'flutter', 'analyze', '--no-pub', '--no-fatal-infos',
                                 '--no-fatal-warnings', 'lib'], cwd=repo, capture_output=True, text=True, timeout=600)
    except (OSError, subprocess.TimeoutExpired) as error:
        log(f'編譯閘：flutter analyze 沒跑成（{error}），本輪不比對')
        return None
    # 有 issue 时总数印在 stderr
    if not re.search(r'(?m)^\s*(?:\d+ issues? found|No issues found)', result.stdout + result.stderr):
        log('編譯閘：flutter analyze 沒跑成，本輪不比對')
        return None
    return {(str((repo / f).resolve()), code, msg) for msg, f, code in ERROR.findall(result.stdout)}


def compile_gate(tickets, scopes):
    """和本组施工前比的新增 error：落在本组清单内的按单分好退回施工；清单外又没有别的需求抱着的回文件名，停下。"""
    after = analyze() if baseline is not None else None
    if after is None:
        return {}, []
    added = after - baseline
    if not added:
        log('編譯閘：沒有新增 error')
        return {}, []
    own = {t: [e for e in added if e[0] in scopes[t]] for t in tickets}
    own = {t: errors for t, errors in own.items() if errors}
    # 同组别的单（F_GETLK 看不到本进程自己的锁）留到它自己送验时再闸；别的需求抱着的也不算
    siblings = set().union(*reserved['tickets'].values())
    loose = {e[0] for e in added if not any(e[0] in scopes[t] for t in tickets) and offset(e[0]) not in siblings}
    # 一定用预约那个 fd 查：另开再关同一个文件，本进程在它上面的所有 lockf 锁会一起放掉
    return own, sorted(f for f in loose if not holder(reserved['handle'], offset(f)))


def previous(ticket):
    """上次驗收之後工單、回執和審查都沒動：判「过」的只重跑本地檢核，其餘不原樣重派。"""
    review = review_of(ticket)
    # 封存過又失效，代表通過後檔案有變，必須重新驗收
    if ticket_seal.seal_file(ticket).exists() or not review.is_file() or not ticket_seal.unchanged_since_review(ticket):
        return None
    text = ticket_seal.original(review.read_text())
    head = text.split('\n', 1)[0].strip()
    if head in ('过', '過'):
        review.write_text(text)
        gate = subprocess.run([sys.executable, '-B', runner.with_name('ticket-quality.py'), 'validate', ticket])
        # 帳本列有排隊秒數的是新版審查員寫的：漏寫逐點行已補驗過一次，不再重驗
        if gate.returncode != 2 or 'queued' in (ticket_seal.review_session(ticket) or {}):
            return '过' if gate.returncode == 0 else '未過檢核'
        # 發布前的舊格式「过」沒有逐點行：沿用施工，只按新格式重驗
        log('舊格式審查沒有逐點結果，只重驗 ' + ticket.name)
        state = fingerprint(ticket, scope(ticket))
        if state and not checkpoint(ticket).exists():
            checkpoint(ticket).write_text(state)
        return None
    # 阻塞解除：負責人在需求目錄寫了「解除阻塞-工單名.md」（條件、依據），就只重驗這張
    note = plan / ('解除阻塞-' + ticket.name)
    if head.startswith('阻塞') and note.is_file() and note.stat().st_size and note.stat().st_mtime > review.stat().st_mtime:
        # 舊版腳本阻塞的單沒有施工指紋：用現有工單和回執補一份，免得重新施工
        state = fingerprint(ticket, scope(ticket))
        if state and not checkpoint(ticket).exists():
            checkpoint(ticket).write_text(state)
        return None
    if head == '打回' and re.search(r'(?m)^\s*(?:需改工單|需改工单)', text):
        return '需改工单'
    return head if head.startswith(('阻塞', '需改工單', '需改工单')) else None


def review_ticket(tickets):
    if len(tickets) == 1:
        return tickets[0]
    merged = plan / f'合驗-{repo.name}-{identity[:8]}-第{wave}波-{key(str(tickets))[:8]}.md'
    lines = [f'# 合驗：{repo.name} 第 {wave} 波', f'- 倉：`{repo}`']
    # 任一张单经 Will哥 批了 adb input，合验同一台模拟器也要放行
    if any(re.search(r'(?m)^- (上機放行|上机放行)：adb input', t.read_text()) for t in tickets):
        lines.append('- 上機放行：adb input')
    lines.append('逐張核對，合併上機一次。打回只列失敗工單。')
    for ticket in tickets:
        lines.extend([f'\n## {ticket.name}', f'- 工单：{ticket}',
                      f'- 回执：{plan / ("回執-" + ticket.name)}'])
    merged.write_text('\n'.join(lines) + '\n')
    return merged


REJECT_TYPE = re.compile(r'(?m)^\s*(?:[-*]\s*)?(?:\*\*)?打回[類类]型(?:\*\*)?[：:]\s*(?:\*\*)?(介面|界面|邏輯|逻辑)')


def reject_type(feedback, name=None):
    """审查员写的「打回類型：介面／邏輯」；合验只看这张「返工：」段落里的，段内没写当介面，不借别张的。"""
    if name:
        block = re.search(r'(?ms)^返工：' + re.escape(name) + r'[ \t]*$(.*?)(?=^返工：|\Z)', feedback)
        found = block and REJECT_TYPE.search(block[1])
    else:
        found = REJECT_TYPE.search(feedback)
    return ('邏輯' if found[1] in ('邏輯', '逻辑') else '介面', True) if found else ('介面', False)


def execute():
    global tickets
    scopes = {t: scope(t) for t in tickets}
    # 清单空着又不是验证单一律拒派，续跑的旧单也一样：范围不明只能独占整仓，会把同仓所有需求串成一条队
    vague = [t.name for t in tickets if not scopes[t] and not verification(t)]
    if vague:
        raise ValueError('「改的文件」解析不了，逐檔列清楚再派（每行一個反引號包住的倉內檔名；'
                         '新增檔先定好檔名；只查不改請標「- 類型：驗證」）：' + '、'.join(vague))
    # 分级、验收点只查从没派过的需求。「派过」看需求目录外的用量账本有没有这个需求、这批工单名的行；目录里的日志、路由文件 Bot 随手能建，不算
    here, names = str(plan.resolve()), {t.stem for t in plan.glob('工單-*.md')}
    fresh = not any(row.get('plan') == here and row.get('ticket') in names for row in ticket_seal.rows())
    # 不寫分級就全按一般，簡單級永遠用不到：新單一律先寫分級
    untiered = [t.name for t in tickets if fresh and not declared_tier(t)]
    if untiered:
        raise ValueError('工單頭要有剛好一行分級，只寫一般或高風險，例如「- 分級：一般」：' + '、'.join(untiered))
    pointless = [t.name for t in tickets if fresh and subprocess.run(
        [sys.executable, '-B', runner.with_name('ticket-quality.py'), 'points', t],
        capture_output=True, text=True).stdout.strip() in ('', '0')]
    if pointless:
        raise ValueError('工單要有「## 驗收點」並逐條編號列出，每條寫清預期結果：' + '、'.join(pointless))
    stuck = []
    if '--check' not in sys.argv[3:]:
        if (plan / '.plan.lock/flow-v2').is_file():
            for ticket in tickets:
                ensure_route(ticket, scopes[ticket])
        remaining = []
        for ticket in tickets:
            argued = disputed(ticket)
            if argued:
                stuck.append(f'{ticket.name} {argued}不同意，工單和回執都沒改，等負責人決定')
                continue
            prior = previous(ticket)
            if prior == '过':
                log('沿用上次驗收結論，本地檢核通過 ' + ticket.name)
                try:
                    finish(ticket, ticket, scopes[ticket])
                except RuntimeError as error:
                    stuck.append(str(error))
            elif prior:
                stuck.append(f'{ticket.name} 上次結論「{prior}」，工單和回執都沒改，不原樣重派')
            else:
                remaining.append(ticket)
        tickets = remaining
        if not tickets:
            if stuck:
                raise RuntimeError('；'.join(stuck))
            return
    device = [t for t in tickets if '- 施工上機：是' in t.read_text().splitlines()]
    if device and len(tickets) > 1:
        raise ValueError('施工上機的工單需單獨排波：' + device[0].name)
    if '--check' in sys.argv[3:]:
        owners = {}
        for ticket, paths in scopes.items():
            if verification(ticket):
                print(f'  {ticket.name} 只驗不施工')
            for path in sorted(paths):
                if key(path) in owners:
                    print(f'  依序施工 {owners[key(path)]} → {ticket.name} 共用 {path}')
                owners[key(path)] = ticket.name
        paths_file = locks / (identity + '.paths')
        if paths_file.exists():
            with paths_file.open('rb') as handle:
                for path in sorted({p for group in scopes.values() for p in group}):
                    pid = holder(handle, offset(path))
                    if pid:
                        print(f'  {Path(path).name} 現在被 {owner(pid)} 抱著，會排在它後面')
        return
    progress("排隊：等同倉同檔的單做完，工單 " + "、".join(t.name for t in tickets))
    global baseline
    # 只预约这轮真要跑的单；停在需改工单、阻塞、不同意的单不占文件
    scopes = {t: scopes[t] for t in tickets}
    with reservation(scopes):
        # 每轮开工前的文件哈希记进账本，封存时带上，供核对是从哪个版本接手的（施工上机单也记）
        for ticket in tickets:
            if not verification(ticket):
                ticket_seal.started(ticket, scopes[ticket])
        # 施工前的 error 当基准；本组清单内的文件一律不进基准，交出去时这些文件必须没有 error
        if not device and any(not verification(t) for t in tickets):
            baseline = analyze()
            if baseline is not None:
                ours = {p for paths in scopes.values() for p in paths}
                baseline = {e for e in baseline if e[0] not in ours}
        paths = [key(path) for group in scopes.values() for path in group]
        if len(tickets)>1 and all(scopes.values()) and len(paths)==len(set(paths)):
            rolling(scopes)
        else:
            verify(tickets,scopes,device)
    if stuck:
        raise RuntimeError('；'.join(stuck))


def rolling(scopes):
    immediate = (plan / '.plan.lock/flow-v2').is_file()
    ready = []
    errors = []
    deadline = time.monotonic()+900
    guard = threading.Lock()
    draining = [False]

    def drain():
        # 輪到驗收時，把排隊期間已完工的單合成一批
        with guard:
            batch = sorted(ready)
            ready.clear()
            draining[0] = False
        if batch:
            log('即時排入驗收 ' + '、'.join(t.name for t in batch))
            verify(batch, scopes, [], True, False)
    with ThreadPoolExecutor(max_workers=len(tickets)) as pool:
        def produce(t):
            with phase(False):
                if not reusable(t,scopes[t]):
                    write_one(t,scopes[t])
                log('待驗收 '+t.name)
        jobs = {pool.submit(produce,t):t for t in tickets}
        reviews = []
        with ThreadPoolExecutor(max_workers=1) as queue:
            while jobs:
                done,_ = wait(jobs, timeout=None if immediate else max(0,deadline-time.monotonic()),return_when=FIRST_COMPLETED)
                for job in done:
                    t=jobs.pop(job)
                    try:
                        job.result()
                        with guard:
                            ready.append(t)
                    except Exception as exc:
                        errors.append(exc)
                if immediate:
                    with guard:
                        submit = bool(ready) and not draining[0]
                        draining[0] = draining[0] or submit
                    if submit:
                        reviews.append(queue.submit(drain))
                    continue
                if time.monotonic()>=deadline or not jobs:
                    if ready:
                        batch=sorted(ready)
                        log(('即時排入驗收 ' if immediate else '巡查送驗 ')+ '、'.join(t.name for t in batch))
                        reviews.append(queue.submit(verify,batch,scopes,[],True,bool(jobs) and not immediate))
                        ready.clear()
                    deadline=time.monotonic()+900
            for job in reviews:
                try:
                    job.result()
                except Exception as exc:
                    errors.append(exc)
    if errors:
        raise RuntimeError('；'.join(map(str,errors)))


def verify(tickets,scopes,device,written=False,early=False):
    pending = tickets
    # 打回次數存在路由檔，續跑接著算；負責人改過工單（不是腳本自己追加的打回段）就歸零
    failures, gated = {}, {}
    for t in tickets:
        state = load_route(t) if route_file(t).exists() else {}
        if 'rejects_sha' in state:
            same = state['rejects_sha'] == ticket_seal.digest(t)
        else:
            # 舊版路由檔沒記雜湊：工單比最後一次審查新，才算負責人改過
            review = review_of(t)
            same = not review.is_file() or t.stat().st_mtime <= review.stat().st_mtime
        failures[t] = state.get('rejects', 0) if same else 0
        gated[t] = state.get('gate', 0) if same else 0
    # 只擋「上次是第三次打回、工單沒改」的原樣續跑；阻塞解除後的重驗不受影響
    spent = [t.name for t in tickets if failures[t] >= 3 and review_of(t).is_file()
             and ticket_seal.original(review_of(t).read_text()).startswith('打回')]
    if spent:
        raise RuntimeError('、'.join(spent) + ' 已三退，工單沒改，不原樣重派')
    # 编译闸退回也跨续跑累计，满三次且工单没改就不再派
    walled = [t.name for t in tickets if gated[t] >= 3]
    if walled:
        raise RuntimeError('、'.join(walled) + ' 已三次被編譯閘退回，工單沒改，不原樣重派')
    # 驗證單被打回過、工單沒改：這張停下不重驗，交負責人另開修復單；同組其他單照常
    halted = [f'{t.name} 驗證單已被打回，工單沒改，不重驗；請另開修復單' for t in tickets if verification(t) and failures[t]]
    tickets = pending = [t for t in tickets if not (verification(t) and failures[t])]

    def stop(message=None):
        raise RuntimeError('；'.join(([message] if message else []) + halted))
    if not tickets:
        stop()
    check = review_ticket(tickets)
    for attempt in range(1, 4):
        if not device and (not written or attempt>1) and pending:
            write_batch(pending, scopes)
        for ticket in tickets:
            reassess(ticket, scopes[ticket])
        progress("排隊：等前一批驗收" if early else "排隊：等模擬器或獨佔驗收")
        simulators = ios_lane(tickets)
        lane = '' if simulators is None else '.ios'
        # 施工上機會寫檔，仍獨佔；其餘安卓驗收按 routing.json 的 review_lanes 同倉並行
        parallel = not lane and not device and lanes > 1
        with phase(not early, lane, parallel), review_slot(lane, lanes if parallel else 1), ExitStack() as held:
            # 同一台 iOS 模擬器跨倉也一次只給一張單
            for udid in simulators or ():
                fcntl.flock(held.enter_context((locks / f'sim-{udid}.device').open('a+b')), fcntl.LOCK_EX)
            if written and not all(reusable(t,scopes[t]) for t in tickets):
                raise RuntimeError('送驗前檔案或回執已變，暫停核對')
            # 编译闸：iOS 道外别人可能正在施工，iOS 道、上机施工、early 都不跑
            own, foreign = compile_gate(tickets, scopes) if not (early or lane or device) else ({}, [])
            if foreign:
                stop('編譯閘：施工後新增 error 落在清單外、也沒有別的需求在改：'
                     + '、'.join(str(Path(f).relative_to(repo)) for f in foreign) + '，不開審查員')
            if own:
                found = '；'.join(f'{t.name} 新增 {len(errors)} 個 error' for t, errors in own.items())
                for ticket in own:
                    gated[ticket] += 1
                    if route_file(ticket).exists():
                        state = load_route(ticket)
                        state['gate'] = gated[ticket]
                        save_route(ticket, state)
                if attempt == 3 or any(gated[t] >= 3 for t in own):
                    stop(f'編譯閘第 {max(gated[t] for t in own)} 次擋下（{found}），停下由負責人查因')
                # 退回施工不算打回；追记后同步路由文件的工单哈希，续跑不会把计数归零
                for ticket, errors in own.items():
                    with ticket.open('a') as dest:
                        dest.write(f'\n## 第 {attempt} 輪編譯閘退回，只修本單範圍（不算打回）\n'
                                   + ''.join(f'- {Path(f).name}：{msg}（{code}）\n' for f, code, msg in sorted(errors)))
                    checkpoint(ticket).unlink(missing_ok=True)
                    if route_file(ticket).exists():
                        state = load_route(ticket)
                        state['rejects_sha'] = ticket_seal.digest(ticket)
                        save_route(ticket, state)
                progress('編譯閘退回施工：' + found)
                pending = list(own)
                continue
            progress('開始驗收 ' + '、'.join(t.name for t in tickets))
            if device:
                # Keep the exclusive device phase, but reuse completed work on a verified resume.
                if reusable(check, scopes[check]):
                    log('上機施工已完成，沿用回執只重驗 ' + check.name)
                    verdict = run(check, '--single-review')
                elif checkpoint(check).exists() and not ticket_changed(check):
                    # 工單沒改、只是清單內檔案或回執有變：不重複上機施工，交驗收員核對
                    log('上機施工後清單內檔案有變，工單沒改，只重驗 ' + check.name)
                    verdict = run(check, '--single-review')
                else:
                    checkpoint(check).unlink(missing_ok=True)
                    verdict = run(check, '--with-device', scopes[check])
                if verdict.startswith('阻塞') and ticket_seal.unchanged_since_review(check):
                    state = fingerprint(check, scopes[check])
                    if state:
                        checkpoint(check).write_text(state)
            else:
                verdict = run(check, '--review-only' if len(tickets) > 1 else '--single-review')
        progress(f'第 {attempt} 輪驗收結論「{verdict}」：' + '、'.join(t.name for t in tickets))
        if written and not all(reusable(t,scopes[t]) for t in tickets):
            for t in tickets:
                review_of(t).write_text('核對中：驗收期間檔案或回執已變，請重新核對。')
            raise RuntimeError('驗收期間檔案或回執已變')
        if verdict in ('过', '過'):
            if len(tickets) > 1:
                for ticket in tickets:
                    review_of(ticket).write_text(f'过\n合驗通過，見 {review_of(check).name}\n')
            argued = []
            for ticket in tickets:
                try:
                    finish(ticket, check, scopes[ticket])
                except RuntimeError as error:
                    argued.append(str(error))
            if argued or halted:
                stop('；'.join(argued))
            return
        if verdict.startswith(('需改工單', '需改工单')):
            stop(f'要改工單清單，不自動返工，見 {review_of(check).name}')
        if verdict != '打回':
            stop(f'請核對 {review_of(check).name}')
        feedback = review_of(check).read_text()
        if len(tickets) > 1:
            names = set(re.findall(r'^返工：(.+)$', feedback, re.M))
            pending = [t for t in tickets if t.name in names]
            if not pending or len(pending) != len(names):
                raise ValueError('合驗返工清單缺失或無效')
        if re.search(r'(?m)^\s*(?:需改工單|需改工单)', feedback):
            stop('審查要求調整工單，暫停核對，不自動返工')
        for ticket in pending:
            kind, written_type = reject_type(feedback, ticket.name if len(tickets) > 1 else None)
            checkpoint(ticket).unlink(missing_ok=True)
            failures[ticket] += 1
            dispatch_usage.event(ticket, '打回', type=kind, written=written_type, rejects=failures[ticket],
                                 check=check.name)
            if route_file(ticket).exists():
                state = load_route(ticket)
                state['rejects'] = failures[ticket]
                state['reject_types'] = state.get('reject_types', []) + [kind]
                if verification(ticket):
                    state['rejects_sha'] = ticket_seal.digest(ticket)
                save_route(ticket, state)
            progress(f'打回 {ticket.name}，類型：{kind}{"" if written_type else "（審查沒寫，當介面）"}')
        refused = [t for t in pending if verification(t)]
        halted += [f'{t.name} 驗證單被打回，不自動重驗；請另開修復單，見 {review_of(check).name}' for t in refused]
        tickets = [t for t in tickets if t not in refused]
        pending = [t for t in pending if t not in refused]
        if not tickets:
            stop()
        stuck = [t.name for t in pending if failures[t] >= 3]
        if stuck:
            stop('、'.join(stuck) + f' 第三次打回，停下由負責人查因，見 {review_of(check).name}')
        if attempt == 3:
            stop(f'已達返工上限，請核對 {review_of(check).name}')
        if refused:
            check = review_ticket(tickets)
        for ticket in pending:
            with ticket.open('a') as dest:
                dest.write(f'\n## 第 {attempt} 輪打回，只修本單範圍\n{feedback}\n')
            if route_file(ticket).exists():
                state = load_route(ticket)
                state['rejects_sha'] = ticket_seal.digest(ticket)
                save_route(ticket, state)


try:
    execute()
except Exception as error:
    print(f'停止：{error}', file=sys.stderr)
    if '--check' not in sys.argv[3:]:
        dispatch_usage.note(plan, f'{repo.name} 第 {wave} 波停止：{error}')
    sys.exit(1)
