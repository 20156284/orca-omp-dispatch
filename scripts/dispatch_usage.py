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
last={}
# 留言按節點先後逐條送；程序結束前會等它送完。orca 一次失敗就不再送，免得逐條逾時拖慢收尾
notes=ThreadPoolExecutor(max_workers=1)
muted=[]


def item_of(plan,create=False):
    """這個需求的 Orca 事項編號，記在需求目錄 .orca-事項；原對話沒有提到它的事項時，create 才新開一個「派工進度」事項。"""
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
    if not found and create:
        item=(orca('bot','item','add','--title','派工進度 · '+plan.name,'--status','in-progress',
                   '--description',f'需求目錄：{plan}\n派工腳本自動更新：每次狀態變化留一條，結束時改狀態。') or {}).get('item')
        # 「自動」標記腳本自己開的事項，只有這種才改狀態；沿用 Bot 的事項只留言
        found=f"{item['number']} 自動" if isinstance(item,dict) and isinstance(item.get('number'),int) else None
    if found:
        mark.write_text(found)
    else:
        unmatched.add(plan)
    return found


def note(plan,text,status=None,create=False,reason=None):
    """把進度寫進這個需求的 Orca 事項，不喚醒 Bot；同一句不重複寫。交給背景線程送，不拖住派工和鎖。
    status 給 in-progress、waiting 或 done 時順帶改事項狀態。"""
    if not os.environ.get('ORCA_AGENT_SESSION_ID') or (status is None and last.get(str(plan))==text):
        return None
    last[str(plan)]=text
    def send():
        try:
            found=None if muted else item_of(plan,create)
            if not found:
                return
            number,*owned=found.split()
            if orca('bot','item','comment',number,'--text',text) is None:
                muted.append(plan)
            elif status and owned:
                # Orca 的等待原因只收一行、200 字內；全文已在上面的留言裡
                orca('bot','item','set',number,'--status',status,*(('--note','；'.join((reason or text).splitlines())[:200]) if status=='waiting' else ()))
        except Exception:
            muted.append(plan)
    return notes.submit(send)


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
                # 封存、开工前不算一步工作结束，不能拿来切排队秒数
                if row.get('plan')==plan and row.get('ticket') in names and row.get('event') not in ('封存','開工前'):
                    found=max(found or 0,row.get('at',0))
    return found
