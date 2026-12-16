"""Local dispatch telemetry. Never persist prompts, identifiers of accounts or credentials."""
from concurrent.futures import ThreadPoolExecutor
import fcntl, json, os, re, subprocess, time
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


# 事项列表每行只露出标题前十几个字，球在谁手上只能写成很短的标题前缀
LEAD=re.compile(r'^〔[^〕]*〕')
STAGES=(('排隊',re.compile(r'排隊：|等同倉驗收退場')),('驗收',re.compile(r'開始驗收|驗收結論')),('施工',re.compile(r'施工 |打回 |編譯閘退回')))


def leads(plan):
    """routing.json 的 item_lead 列出开了标题前缀的工作区（需求目录上两层的目录名）。"""
    return Path(plan).parent.parent.name in json.loads(Path(__file__).with_name('routing.json').read_text()).get('item_lead',())


def lead_of(text):
    return next((name for name,pattern in STAGES if pattern.search(text)),None)


def retitle(number,lead):
    """把事项标题前缀换成 lead，空字串是去掉前缀；回事项现况，读不到回 None。"""
    item=(orca('bot','item','show',number) or {}).get('item')
    if not isinstance(item,dict) or not isinstance(item.get('title'),str):
        return None
    title=(f'〔{lead}〕' if lead else '')+LEAD.sub('',item['title'])
    if title!=item['title']:
        orca('bot','item','set',number,'--title',title)
    return item


def item_open(plan):
    """这个需求的事项还开着、暂停后有人接得住回 True；没有事项或已关回 False；问不到回 None。"""
    mark=Path(plan)/'.orca-事項'
    if not mark.is_file() or not mark.read_text().split():
        return False
    got=orca('bot','item','show',mark.read_text().split()[0])
    return None if got is None else (got.get('item') or {}).get('status') in ('planned','in_progress','waiting','needs_you')


def link_patrol(plan):
    """把本批需求巡查挂到事项上，Orca 才认这张事项有东西在跑；挂不上不挡派工。"""
    key=os.environ.get('OMP_ORCA_PATROL')
    found=key and leads(plan) and item_of(plan)
    if not found:
        return
    try:
        patrol=json.loads((Path.home()/'.omp/run/plan-patrol'/key).read_text())['id']
    except (OSError,ValueError,KeyError):
        return
    orca('bot','item','link',found.split()[0],'automation:'+patrol)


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


def note(plan,text,status=None,create=False,reason=None,lead=None):
    """把進度寫進這個需求的 Orca 事項，不喚醒 Bot；同一句不重複寫。交給背景線程送，不拖住派工和鎖。
    status 給 in-progress、waiting 或 done 時順帶改事項狀態。lead 是標題前綴，不給就從這句話判，空字串是去掉。"""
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
                return
            mark=(lead_of(text) if lead is None else lead) if leads(plan) else None
            item=None if mark is None else retitle(number,mark)
            # Bot 自己开的事项也跟着改状态，但不替它关、不重开它关掉的，也不动它挂着问题的「需要你」
            theirs=bool(item) and status in ('in-progress','waiting') and item.get('status') in ('planned','in_progress','waiting')
            if status and (owned or theirs):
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
