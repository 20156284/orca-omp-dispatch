"""Local dispatch telemetry. Never persist prompts, identifiers of accounts or credentials."""
import fcntl, json, os, time
from pathlib import Path


ledger = Path.home()/'.omp/agent/dispatch-usage.jsonl'
# 每張單的時間點：首次派工、打回（含類型）、封存
timeline = ledger.with_name('dispatch-timeline.jsonl')

def record(row,path=None):
    with os.fdopen(os.open(path or ledger,os.O_APPEND|os.O_WRONLY|os.O_CREAT,0o600),'a') as stream:
        fcntl.flock(stream,fcntl.LOCK_EX)
        stream.write(json.dumps(dict(row,at=time.time()),ensure_ascii=False)+'\n')
        stream.flush()


def event(ticket,kind,**extra):
    ticket=Path(ticket)
    record(dict(extra,plan=str(ticket.parent.resolve()),ticket=ticket.stem,event=kind),timeline)


def last_activity(plan,names):
    """這些單在帳本和時間線裡最後一個時間點；沒有回 None。"""
    found=None
    for path in (ledger,timeline):
        if not path.is_file():
            continue
        with path.open() as stream:
            for line in stream:
                try:
                    row=json.loads(line)
                except ValueError:
                    continue
                if row.get('plan')==plan and row.get('ticket') in names and row.get('event')!='封存':
                    found=max(found or 0,row.get('at',0))
    return found
