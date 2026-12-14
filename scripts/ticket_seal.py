"""Pass seals: a pass counts only while ticket, receipt, declared files and the model's review still match."""
import hashlib
import json
import re
from pathlib import Path

import dispatch_usage

# 封存上線前就判「过」、核實沒被手改過的審查，按「需求目錄名/工單名 → 審查雜湊」列在這裡；其餘一律要封存。
LEGACY = {}


def legacy_passed(ticket):
    ticket = Path(ticket)
    expected = LEGACY.get(f'{ticket.parent.name}/{ticket.stem}')
    return expected is not None and expected == digest(review_file(ticket))


def digest(path):
    path = Path(path)
    if not path.is_file():
        return None
    value = hashlib.sha256()
    with path.open('rb') as stream:
        for chunk in iter(lambda: stream.read(1 << 20), b''):
            value.update(chunk)
    return value.hexdigest()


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
                 files={p: digest(p) for p in sorted(paths)})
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
    ticket = Path(ticket)
    # 只存檔名：需求歸檔搬目錄後仍能核對；會話編號唯一，按它找帳本
    check = ticket.with_name(Path(state['check']).name)
    row = session_row(state['session'], check)
    newer = review_session(check)
    text = original(review_file(check).read_text()) if review_file(check).is_file() else ''
    ok = (row is not None and row.get('status') == 0 and (newer is None or newer['session'] == state['session'])
          and review_digest(check) == state['review_sha'] == row.get('review_sha')
          and text.split('\n', 1)[0].strip() in ('过', '過')
          and digest(ticket) == state['ticket_sha']
          and digest(ticket.with_name('回執-' + ticket.name)) == state['receipt_sha']
          and digest(route_file(ticket)) == state.get('route_sha')
          and digest(extra_file(ticket)) == state.get('extra_sha')
          and all(digest(p) == h for p, h in state['files'].items()))
    return 'ok' if ok else 'stale'


def construction_reusable(ticket):
    """A stale seal whose ticket and receipt are intact only needs re-review, not rebuilding."""
    state = load(ticket)
    ticket = Path(ticket)
    return bool(state and digest(ticket) == state['ticket_sha']
                and digest(ticket.with_name('回執-' + ticket.name)) == state['receipt_sha'])
