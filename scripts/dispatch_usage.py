"""Local dispatch telemetry. Never persist prompts, identifiers of accounts or credentials."""
from concurrent.futures import ThreadPoolExecutor
import fcntl, json, os, subprocess, time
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


def orca(*args):
    """在發起派工的 Orca 對話身份下呼叫 orca；不在 Orca 對話或呼叫失敗回 None，不影響派工。"""
    if not os.environ.get('ORCA_AGENT_SESSION_ID'):
        return None
    try:
        done=subprocess.run([os.environ.get('ORCA_CLI_COMMAND') or 'orca',*args,'--json'],capture_output=True,text=True,timeout=15)
        data=json.loads(done.stdout)
        result=data['result'] if data.get('ok') else None
    except Exception:
        return None
    return result if isinstance(result,dict) else None


unmatched=set()
# 留言按節點先後逐條送；程序結束前會等它送完。orca 一次失敗就不再送，免得逐條逾時拖慢收尾
notes=ThreadPoolExecutor(max_workers=1)
muted=[]


def item_of(plan):
    """原對話裡提到這個需求目錄名的未結事項編號，記在需求目錄 .orca-事項；找不到回 None，本程序不再查。"""
    plan=Path(plan)
    mark=plan/'.orca-事項'
    if mark.is_file():
        return mark.read_text().strip() or None
    if plan in unmatched:
        return None
    listed=orca('bot','item','list','--here','--limit','100')
    if listed is None:
        muted.append(plan)
        return None
    rows=listed.get('items')
    found=next((str(i['number']) for i in rows if isinstance(i,dict) and isinstance(i.get('number'),int)
                and plan.name in json.dumps(i,ensure_ascii=False)),None) if isinstance(rows,list) else None
    if found:
        mark.write_text(found)
    else:
        unmatched.add(plan)
    return found


def note(plan,text):
    """把進度寫進原需求的 Orca 事項，不喚醒 Bot；交給背景線程送，不拖住派工和鎖；沒有對應事項就只留在 plan.run.log。"""
    if not os.environ.get('ORCA_AGENT_SESSION_ID'):
        return
    def send():
        try:
            number=None if muted else item_of(plan)
            if number and orca('bot','item','comment',number,'--text',text) is None:
                muted.append(plan)
        except Exception:
            muted.append(plan)
    notes.submit(send)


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
