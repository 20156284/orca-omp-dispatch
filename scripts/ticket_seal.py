"""Pass seals: a pass counts only while ticket, receipt, declared files and the model's review still match."""
import fcntl
import hashlib
import json
import os
import re
import struct
import subprocess
import unicodedata
from pathlib import Path

import dispatch_usage
from ticket_spec import android_run_required, device_policy, device_target, ticket_kind


def slot_pub_flags():
    """槽位已備妥依賴時，分析和啟動不重跑 pub get，以免再次改寫註冊檔。"""
    if os.getenv('TICKET_SLOT') != '1' or Path(os.getenv('TICKET_REVIEW_TREE') or '/').resolve() != Path.cwd():
        return []
    config = Path('.dart_tool/package_config.json')
    if not config.is_file() or not Path('pubspec.yaml').is_file():
        return []
    for name in ('pubspec.yaml', 'pubspec_overrides.yaml', 'pubspec.lock'):
        path = Path(name)
        if path.is_file() and path.stat().st_mtime_ns > config.stat().st_mtime_ns:
            return []
    return ['--no-pub']


# 顯式指定退出碼的命令只核對本輪工具結果，不把工單內容交給 shell 執行。
EXIT_ZERO = re.compile(r'`([^\n`]+)`[ \t]*[，,]?[ \t]*的?[ \t]*'
                       r'(?:退出[碼码]|exit(?:[ _-]?code)?)[ \t]*(?:必須|必须|應|应)?[ \t]*[=：:為为]?[ \t]*0(?!\d)', re.I)
SLOT_VERIFY = re.compile(r'node\s+(?:\./)?scripts/verify\.mjs(?:\s+\S+)?')


def exit_commands(text):
    return {m[1].strip() for m in EXIT_ZERO.finditer(text) if m[1].strip()}


def command_key(command):
    return hashlib.sha256(command.strip().encode()).hexdigest()


def digest(path):
    path = Path(path)
    if not path.is_file():
        return None
    value = hashlib.sha256()
    with path.open('rb') as stream:
        for chunk in iter(lambda: stream.read(1 << 20), b''):
            value.update(chunk)
    return value.hexdigest()


# 僅忽略本單證據根目錄下由 judge、deliver 和 app_run 自動更新的檔案。
# 逐點明列的單檔、子目錄與其他同名檔仍須核對內容。
RUNTIME_FILES = {'送驗.diff', '主線併入.diff', 'run.log', 'run.pid', 'vm.uri',
                 'run-失敗1.log', 'run-失敗2.log', 'run-失敗3.log'}


def fingerprint(path, ticket=None):
    """檔案核對內容；目錄核對相對路徑及內容，排除派工自身的運行紀錄。"""
    path = Path(path)
    if not path.is_dir():
        return digest(path)
    own = ticket is not None and path.absolute() == (ticket.parent / '證據' / ticket.stem).absolute()
    files = (f for f in sorted(path.rglob('*')) if f.is_file()
             and not (own and f.parent == path and f.name in RUNTIME_FILES))
    return hashlib.sha256('\n'.join(f'{f.relative_to(path)} {digest(f)}' for f in files).encode()).hexdigest()


def matches(path, sha, ticket):
    """舊紀錄含派工檔，只有整份舊指紋仍相符時才沿用。"""
    path = Path(path)
    if not path.exists():
        return False
    if sha is None or sha == fingerprint(path, ticket):
        return True
    return path == ticket.parent / '證據' / ticket.stem and path.is_dir() and sha == fingerprint(path)


def original(text):
    """Model output without the gate's 審查中斷 prefix lines."""
    lines = text.splitlines(keepends=True)
    while lines and lines[0].startswith('審查中斷'):
        lines.pop(0)
    return ''.join(lines)


def review_file(check):
    check = Path(check)
    return check.with_name('審查-' + check.name)


def verdict(check):
    review = review_file(check)
    return original(review.read_text()).split('\n', 1)[0].strip()[:20] if review.is_file() else None


def route_file(ticket):
    ticket = Path(ticket)
    return ticket.with_name('.路由-' + ticket.stem + '.json')


def extra_file(ticket):
    """通過後複核、抽查的結論。"""
    ticket = Path(ticket)
    return ticket.with_name('.加驗-' + ticket.stem + '.json')


# 加驗結論另記一份在需求目錄外：刪掉 .加驗 檔也躲不掉不同意
extra_ledger = dispatch_usage.ledger.with_name('dispatch-extra.jsonl')


def record_extra(ticket, stage, rec):
    ticket = Path(ticket)
    dispatch_usage.record(dict(rec, ws=str(ticket.parent.parent.parent), plan=ticket.parent.name, ticket=ticket.stem, stage=stage),
                          extra_ledger)


def extra_rows(ticket):
    ticket = Path(ticket)
    if not extra_ledger.is_file():
        return []
    rows = []
    for line in extra_ledger.read_text().splitlines():
        try:
            row = json.loads(line)
        except ValueError:
            continue
        # 需求歸檔會從 _tickets 搬到 _archive，所以按工作區＋需求名＋工單名認
        if (row.get('plan') == ticket.parent.name and row.get('ticket') == ticket.stem
                and row.get('ws', str(ticket.parent.parent.parent)) == str(ticket.parent.parent.parent)):
            rows.append(row)
    return rows


def extra_record(ticket, stage, session):
    """同一次驗收的加驗結論，帳本優先。"""
    rows = [row for row in extra_rows(ticket) if row['stage'] == stage and row.get('review_session') == session]
    if rows:
        return rows[-1]
    rec = json.loads(extra_file(ticket).read_text()).get(stage) if extra_file(ticket).is_file() else None
    return rec if rec and rec.get('review_session') == session else None


def argued(ticket):
    """這張單哪些加驗回過不同意（不論版本）。"""
    return {row['stage'] for row in extra_rows(ticket) if row.get('verdict') != '同意'}


def open_dispute(ticket):
    """最近一次加驗不同意，而且之後工單、回執都沒改：回傳階段名。"""
    ticket = Path(ticket)
    latest = {}
    for row in extra_rows(ticket):
        latest[row['stage']] = row
    # 帳本優先：需求目錄裡的加驗檔只補帳本沒有的階段
    if extra_file(ticket).is_file():
        for stage, rec in json.loads(extra_file(ticket).read_text()).items():
            latest.setdefault(stage, rec)
    receipt = ticket.with_name('回執-' + ticket.name)
    for stage, rec in latest.items():
        if (rec.get('verdict') != '同意' and rec.get('ticket_sha') == digest(ticket)
                and rec.get('receipt_sha') == digest(receipt)):
            return stage
    return None


def review_digest(check):
    review = review_file(check)
    if not review.is_file():
        return None
    return hashlib.sha256(original(review.read_text()).encode()).hexdigest()


def receipts(check):
    check = Path(check)
    if check.name.startswith('合驗-') and check.is_file():
        return [Path(p) for p in re.findall(r'(?m)^- 回执：(.+)$', check.read_text())]
    return [check.with_name('回執-' + check.name)]


def snapshot(check):
    """What the reviewer saw; stored in the ledger row of the 驗收 stage."""
    return dict(ticket_sha=digest(check), review_sha=review_digest(check),
                receipt_sha={str(r): digest(r) for r in receipts(check)})


def rows():
    if not dispatch_usage.ledger.is_file():
        return
    with dispatch_usage.ledger.open() as stream:
        for line in stream:
            try:
                yield json.loads(line)
            except ValueError:
                continue


def real_session(row, check):
    """帳本列要對得上一份真的會話檔，而且那次會話被要求寫的就是這張單的審查。"""
    record = next((Path.home() / '.omp/agent/sessions').glob('*/*_' + str(row.get('session')) + '.jsonl'), None)
    if record is None:
        return False
    with record.open() as stream:
        head = stream.read(1 << 20)
    return review_file(check).name in head


def review_session(check):
    """這張單最近一次驗收；沒有、沒正常結束或對不上會話檔就是 None。"""
    check = Path(check).resolve()
    found = None
    for row in rows():
        if row.get('stage') == '驗收' and row.get('plan') == str(check.parent) and row.get('ticket') == check.stem:
            found = row
    return found if found and found.get('status') == 0 and real_session(found, check) else None


def session_row(session, check):
    row = next((row for row in rows() if row.get('session') == session and row.get('stage') == '驗收'), None)
    return row if row and real_session(row, check) else None


def unchanged_since_review(check):
    """Ticket and receipts are what the last successful reviewer saw, and the review is its own text."""
    row = review_session(check)
    return bool(row and row.get('review_sha') and
                {k: row.get(k) for k in ('ticket_sha', 'review_sha', 'receipt_sha')} == snapshot(check))


def seal_file(ticket):
    ticket = Path(ticket)
    return ticket.with_name('.通過-' + ticket.stem + '.json')


def seal(ticket, check, paths):
    ticket = Path(ticket)
    row = review_session(check)
    if not row or row.get('review_sha') != review_digest(check):
        raise RuntimeError(f'{Path(check).name} 帳本沒有對應的驗收會話，不能封存')
    state = dict(check=str(check), session=row['session'], review_sha=row['review_sha'],
                 ticket_sha=digest(ticket), receipt_sha=digest(ticket.with_name('回執-' + ticket.name)),
                 route_sha=digest(route_file(ticket)), extra_sha=digest(extra_file(ticket)),
                 files={p: digest(p) for p in sorted(paths)}, before=starts(ticket.parent.resolve(), ticket.stem))
    seal_file(ticket).write_text(json.dumps(state, ensure_ascii=False, sort_keys=True))
    dispatch_usage.event(ticket, '封存', check=Path(check).name, session=row['session'])


def load(ticket):
    try:
        return json.loads(seal_file(ticket).read_text())
    except (OSError, ValueError):
        return None


def sealed(ticket):
    """'ok'、'stale'（封存後有東西變了）或 None（沒有封存）。"""
    if not seal_file(ticket).exists():
        return None
    state = load(ticket)
    if not state:
        return 'stale'
    since = seal_file(ticket).stat().st_mtime
    try:
        ok = intact(Path(ticket), state) and all(digest(p) == h or handed_on(p, h, since) for p, h in state['files'].items())
    except (KeyError, TypeError, AttributeError):
        return 'stale'
    return 'ok' if ok else 'stale'


def intact(ticket, state):
    """除清单内文件外，审查、账本会话、工单、回执、路由、加验都和封存时一致。"""
    # 只存檔名：需求歸檔搬目錄後仍能核對；會話編號唯一，按它找帳本
    check = ticket.with_name(Path(state['check']).name)
    row = session_row(state['session'], check)
    newer = review_session(check)
    text = original(review_file(check).read_text()) if review_file(check).is_file() else ''
    return (row is not None and row.get('status') == 0 and (newer is None or newer['session'] == state['session'])
            and review_digest(check) == state['review_sha'] == row.get('review_sha')
            and text.split('\n', 1)[0].strip() in ('过', '過')
            and digest(ticket) == state['ticket_sha']
            and digest(ticket.with_name('回執-' + ticket.name)) == state['receipt_sha']
            and digest(route_file(ticket)) == state.get('route_sha')
            and digest(extra_file(ticket)) == state.get('extra_sha'))


def path_key(value):
    return hashlib.sha256(unicodedata.normalize('NFC', str(value)).casefold().encode()).hexdigest()


def offset(path):
    """文件在同仓 .paths 锁表里的字节位置。"""
    return int(path_key(path)[:14], 16) + 1


def holder(handle, at):
    """这把字节锁此刻被哪个别的进程抱着，没人抱回 None；看不到本进程自己的锁。"""
    pid, kind = struct.unpack('qqihh', fcntl.fcntl(handle, fcntl.F_GETLK, struct.pack('qqihh', at, 1, 0, fcntl.F_WRLCK, 0)))[2:4]
    return None if kind == fcntl.F_UNLCK else pid


def started(ticket, paths):
    """每轮拿到预约时把清单内文件的哈希记进时间线账本（不在需求目录里，Bot 改不到）。"""
    dispatch_usage.event(ticket, '開工前', files={p: digest(p) for p in sorted(paths)})


def starts(plan, ticket=None):
    """时间线账本里这个需求（或其中一张单）每轮开工前的哈希，{文件: [哈希…]}。"""
    found = {}
    try:
        stream = dispatch_usage.timeline.open()
    except OSError:
        return found
    with stream:
        for line in stream:
            try:
                row = json.loads(line)
            except ValueError:
                continue
            if row.get('event') == '開工前' and row.get('plan') == str(plan) and ticket in (None, row.get('ticket')):
                for path, sha in row.get('files', {}).items():
                    found.setdefault(path, []).append(sha)
    return found


def handed_on(path, sealed_sha, since):
    """封存后文件被改过，但改它的是更晚另一张有效封存的单，而且那张单某一轮是从本单封存的内容开工的：算交接，可连续多手。
    手改、派工外改动、别的单改到一半都算失效；手改后再由别的单通过也洗不白（开工前哈希对不上）。"""
    path = Path(path)
    root = next((p for p in path.parents if (p / '_tickets').is_dir()), None)
    if not root:
        return False
    for other in (*root.glob('_tickets/*/.通過-*.json'), *root.glob('_archive/*/.通過-*.json')):
        try:
            if other.stat().st_mtime <= since:
                continue
            took = json.loads(other.read_text()).get('before', {}).get(str(path), [])
        except (OSError, ValueError, AttributeError):
            continue
        if sealed_sha in took and sealed(other.with_name(other.stem.removeprefix('.通過-') + '.md')) == 'ok':
            return True
    return False


def handing(ticket):
    """封存只因清单内文件变了才失效，而这些文件此刻都被别的派工抱着锁、且那个需求是从本单封存的内容开工的：交接中。
    回 [(文件, 接手需求名)]，否则回 []。只在不持文件锁的进程里调用：另开再关会放掉本进程的 lockf 锁。"""
    state = load(ticket)
    try:
        if not state or not intact(Path(ticket), state):
            return []
    except (KeyError, TypeError, AttributeError):
        return []
    since, locks, held, rounds = seal_file(ticket).stat().st_mtime, Path.home() / '.omp/run/ticket-coordination', [], {}
    for path, sha in state['files'].items():
        if digest(path) == sha or handed_on(path, sha, since):
            continue
        table = next((f for f in (locks / (path_key(p)[:20] + '.paths') for p in Path(path).parents) if f.exists()), None)
        if not table:
            return []
        with table.open('rb') as handle:
            pid = holder(handle, offset(path))
        taker = taker_plan(pid) if pid else None
        if taker and taker not in rounds:
            rounds[taker] = starts(taker)
        # 只认此刻持锁那一轮（最后一笔）是从本单封存的内容开工
        if not taker or rounds[taker].get(path, [None])[-1] != sha:
            return []
        held.append((path, taker.name))
    return held


def taker_plan(pid):
    """持锁进程所属的需求目录：看它和父进程的命令行。"""
    for _ in range(2):
        command = subprocess.run(['/bin/ps', '-ww', '-p', str(pid), '-o', 'ppid=,command='], capture_output=True, text=True,
                                 env=dict(os.environ, LC_ALL='en_US.UTF-8')).stdout.strip()
        found = re.search(r'(/\S+/_tickets/[^/\s]+)/', command + '/')
        if found:
            return Path(found[1]).resolve()
        pid = command.split(None, 1)[0] if command else 0
    return None


def construction_reusable(ticket):
    """A stale seal whose ticket and receipt are intact only needs re-review, not rebuilding."""
    state = load(ticket)
    ticket = Path(ticket)
    return bool(state and digest(ticket) == state['ticket_sha']
                and digest(ticket.with_name('回執-' + ticket.name)) == state['receipt_sha'])

if __name__ == '__main__':
    import sys
    if len(sys.argv) != 4 or sys.argv[1] != 'policy':
        sys.exit('usage: ticket_seal.py policy TICKET REPO')
    ticket = Path(sys.argv[2])
    try:
        text = ticket.read_text()
        device, onsite = device_policy(text, Path(sys.argv[3]))
    except (ValueError, OSError) as error:
        sys.exit(f'{ticket.name} {error}')
    print(ticket_kind(text), int(device), onsite or 'auto', device_target(text) or 'auto')
