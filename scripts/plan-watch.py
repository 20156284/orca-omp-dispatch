"""Orca-owned scheduled precheck, tied to the originating Bot chat."""
from pathlib import Path
import json,os,subprocess,sys,time,uuid,re
# 预检命令不带 -B，别在安装目录留 __pycache__
sys.dont_write_bytecode=True
import dispatch_usage
base=Path.home()/'.omp/run/plan-patrol'
cli=os.getenv('ORCA_CLI_COMMAND') or 'orca'
def call(*args):
    data=json.loads(subprocess.check_output([cli,*args,'--json'],timeout=25))
    if not data['ok']:
        raise RuntimeError(data['error']['code'])
    return data['result']

def save(file,state):
    tmp=file.with_suffix('.new')
    tmp.write_text(json.dumps(state,ensure_ascii=False))
    tmp.replace(file)

def stop(file,state):
    state['done']=True
    save(file,state)
    # 需求结束就删巡查，不留停用条目；在自己的 precheck 里删常逾时但其实已删，列表里没有就算删掉；真删不掉留着状态档下次再删
    try:
        call('automations','remove',state['id'])
    except (RuntimeError,OSError,subprocess.SubprocessError):
        try:
            if any(a['id']==state['id'] for a in call('automations','list')['automations']):
                return
        except (RuntimeError,OSError,subprocess.SubprocessError,KeyError):
            return
    file.unlink(missing_ok=True)

# 只认跨需求的等待，按日志消息开头比；同组等兄弟单施工完再验靠 100 分钟无日志兜底
WAITING=re.compile(r'排隊：等(?:檔案|同倉同檔)|施工讓路|施工等同倉驗收退場|等待檔案預約|有舊工單或範圍不明')
WAVE=re.compile(r' (/\S+) 第 \d+ 波 (.*)$')
STALL_HINT='狀態有 stall 時：派工程序還在跑但卡住了，stall 寫了卡多久和最後一行（「等檔案 X ← 需求」即在等誰）。查清那個需求在做什麼、預計何時輪到，立即在原對話向用戶報一次；不重派、不刪鎖、不停派工。'
ORPHAN_HINT='狀態有 orphan 時：需求已暫停、事項已關或沒有事項，需求目錄還留在 _tickets，沒有別的巡查會再提醒。讀匯總.md 三選一：已有結論就把需求目錄移進 _archive 並寫歸檔原因.md；還要做就改單續跑；等外部條件就重開事項寫明等誰。不刪本巡查，目錄歸檔或續跑後腳本自己刪。'

def stamp_of(line,now):
    """日志行的时间；只有时分秒的按当天，晚于现在就是昨天。"""
    found=re.match(r'(\d{4}-\d\d-\d\d )?(\d\d:\d\d:\d\d)',line)
    if not found:
        return None
    at=time.mktime(time.strptime((found[1] or time.strftime('%Y-%m-%d ',time.localtime(now)))+found[2],'%Y-%m-%d %H:%M:%S'))
    return at-86400 if at>now else at

def stalled(x,now):
    """进程活着却不前进：任一仓连续排队满 30 分钟，或 100 分钟（长过施工上限 90 分）没有新日志。回说明，没卡住回 None。"""
    log=Path(x['plan'])/'plan.run.log'
    try:
        lines=[l for l in log.read_text().splitlines() if WAVE.search(l)]
        quiet=now-log.stat().st_mtime
    except OSError:
        return None
    # 多仓需求按仓分开看；换版重启、巡查这类非波次行不打断，从第一次排队算起
    repos={}
    for line in lines:
        repos.setdefault(WAVE.search(line)[1],[]).append(line)
    for group in repos.values():
        # 这一轮派工没再动过的仓（上一轮留下的排队行）不算
        if (stamp_of(group[-1],now) or 0)<x.get('start',0)-60:
            continue
        since=now
        for line in reversed(group):
            at=stamp_of(line,now)
            if not WAITING.match(WAVE.search(line)[2]) or at is None:
                break
            since=at
        if now-since>=1800:
            return f'連續排隊 {int((now-since)//60)} 分，最後一行：{group[-1]}'
    if quiet>=6000:
        return f'{int(quiet//60)} 分鐘沒有新進度，最後一行：{lines[-1] if lines else ""}'
    return None

def mark(x,lead=None):
    """卡住时在事项标题前缀写 lead，不给就是恢复、换回日志最后一行的阶段；用派工那个对话的身份写，写不上不影响巡查。"""
    try:
        if not x.get('chat') or not dispatch_usage.leads(x['plan']):
            return
        if lead is None:
            lines=[l for l in (Path(x['plan'])/'plan.run.log').read_text().splitlines() if WAVE.search(l)]
            lead=dispatch_usage.lead_of(lines[-1] if lines else '') or ''
        os.environ['ORCA_AGENT_SESSION_ID']=x['chat']
        found=dispatch_usage.item_of(x['plan'])
        if found:
            dispatch_usage.retitle(found.split()[0],lead)
    except Exception:
        pass

def check(file):
    if not file.exists():
        return 1
    x=json.loads(file.read_text())
    if x.get('done'):
        stop(file,x)
        return 1
    if time.time()-x['start']<60 or time.time()<x.get('retryAfter',0):
        return 1
    if x.get('held'):
        # 暂停后事项开着归待验巡查管；事项关了而需求目录还在，每小时叫醒总监一次；目录归档就收掉
        if not Path(x['plan']).is_dir():
            stop(file,x)
            return 1
        os.environ['ORCA_AGENT_SESSION_ID']=x.get('chat','')
        if dispatch_usage.item_open(x['plan']) is not False:
            return 1
        x.update(orphan='需求暫停、事項已關或沒有事項，需求目錄還在',retryAfter=time.time()+3600)
        save(file,x)
        return 0
    proc=subprocess.run(['/bin/ps','-p',str(x['pid']),'-o','command='],capture_output=True,text=True)
    if proc.returncode==0 and '--run-locked' in proc.stdout and x['plan'] in proc.stdout:
        now=time.time()
        why=stalled(x,now)
        if not why and x.pop('stall',None):
            save(file,x)
            mark(x)
        if not why or now<x.get('stallAfter',0):
            return 1
        # 卡住就叫醒总监报给用户，半小时最多一次
        x.update(stall=why,stallAfter=now+1740)
        save(file,x)
        mark(x,'⚠卡住')
        return 0
    if not proc.returncode in (0,1):
        return 1
    x['alerted']=True
    x['retryAfter']=time.time()+1740
    save(file,x)
    return 0

KEEP=('HOME','PATH','USER','LOGNAME','SHELL','LANG','TERM')
def job_env(env,plan):
    # 只帶派工要用的變數；git 授權一律不帶過去；Orca 退出時按 ORCA_PROVIDER_TREE 掃殺孤兒進程，不帶
    # 临时文件固定落在需求所属工作区的 var/，不沿用调用方（可能是别的仓）的 TMPDIR
    tmp=plan.parent.parent/'var'
    tmp.mkdir(exist_ok=True)
    picked={k:v for k,v in env.items() if isinstance(v,str) and k!='ORCA_PROVIDER_TREE' and (k in KEEP or k.startswith(('LC_','ORCA_','OMP_')))}
    picked.update(WILL_GIT_GRANT='none',PYTHONDONTWRITEBYTECODE='1',TMPDIR=str(tmp))
    return picked

def submit(plan):
    env=os.environ.copy()
    state=None
    # 一個需求只留一個巡查：續跑前關掉上一輪的（終端續跑也收），免得它盯著舊程序或暫停狀態反覆喚醒總監
    for old in base.glob('*'):
        try:
            x=json.loads(old.read_text())
        except (OSError,ValueError):
            continue
        if x.get('plan')==str(plan):
            stop(old,x)
    if env.get('ORCA_AGENT_SESSION_ID'):
        chats=call('bot','chats')
        owner=next(c['id'] for c in chats['chats'] if c.get('self'))
        try:
            subprocess.run([sys.executable,'-B',str(Path.home()/'.omp/agent/scripts/item-watch.py'),
                            'ensure',owner,chats['bot']],timeout=20,check=True)
        except (OSError,subprocess.SubprocessError) as error:
            print('待驗巡查登記失敗',error,flush=True)
        base.mkdir(exist_ok=True,parents=True,mode=0o700)
        key=uuid.uuid4().hex
        file=base/key
        command='python3 "$HOME/.omp/agent/scripts/plan-watch.py" check '+key
        prompt=f'巡查異常 {key}。只讀 ~/.omp/run/plan-patrol/{key} 取得需求路徑與排程 id。檔案不存在或 done 時不動作。核對派工程序、鎖、回執、審查與歸檔，確認非使用者取消。若已完成，接續授權收尾；若有活躍工人不重派。僅在確認全組已退出且安全時續跑原批准需求，否則回報阻塞。不得繞過批准、刪除活躍鎖或重複發版。若狀態有 paused，唯讀查證環境及原事項，明確取消、等人、另有巡查或已完成則停本排程。仍阻塞保留排程。首次阻塞、原因變化、恢復、續跑及完成時，立即向用戶在原對話送可見進度。持續阻塞每小時合併一次，列出事項號、錯誤與時間、已驗、未驗、正在做什麼、下一次檢查。若在 Home 處理群組事項，先核對本人原群組 chat ID，按 orca-report.sh 的做法，用 orca automations create --once --by 指定一分鐘後 --runs-in chat:原群組席位ID，僅發一條合併回報。已在群內直接回答，禁止再次轉送。無法送達改在 Home 回覆。不得只寫事項或用 NO_REPLY 隱藏阻塞。已恢復按技能補解除阻塞證據，核對未驗項與一次性紀錄再只續驗。禁止重派有爭議、三退、需改工單或已有排程接手的項目。確認已接手才停本次巡查。'
        item=call('automations','create','--name','巡查 · '+plan.name[:55]+' · '+key[:6],
                  '--bot',chats['bot'],'--runs-in','chat:'+owner,'--trigger','*/10 * * * *',
                  '--precheck',command,'--prompt',prompt+STALL_HINT+ORPHAN_HINT)['automation']
        state=dict(id=item['id'],plan=str(plan),start=time.time(),pid=0,bot=chats['bot'],chat=env['ORCA_AGENT_SESSION_ID'])
        save(file,state)
        env['OMP_ORCA_PATROL']=key
    else:
        env.pop('OMP_ORCA_PATROL',None)
    try:
        with (plan/'plan.run.log').open('a') as out:
            print('Orca 巡查 '+state['id'] if state else '終端啟動，無 Orca 原對話巡查',file=out,flush=True)
            # 脱离对话的独立会话跑；不带 ORCA_PROVIDER_TREE，Orca 退出不会扫杀；真被杀由巡查续跑
            child=subprocess.Popen([sys.executable,'-B',Path(__file__).with_name('plan-dispatch.py'),'--run-locked',plan],
                  stdin=subprocess.DEVNULL,stdout=out,stderr=out,env=job_env(env,plan),cwd=plan,start_new_session=True)
            print('派工以背景程序啟動 '+str(child.pid),file=out,flush=True)
    except Exception:
        if state:stop(file,state)
        raise
    if state:print('Orca 巡查已綁定原對話 '+state['id'],flush=True)

def update(event):
    key=os.getenv('OMP_ORCA_PATROL')
    if not key:return
    file=base/key
    state=json.loads(file.read_text())
    if event=='start':
        state['pid']=os.getppid()
        save(file,state)
    elif event=='pause':
        state['held']=time.time()
        save(file,state)
    else:
        stop(file,state)

if __name__=='__main__':
    mode=sys.argv[1]
    if mode=='check':sys.exit(check(base/uuid.UUID(sys.argv[2]).hex))
    elif mode=='submit':submit(Path(sys.argv[2]).resolve())
    else:update(mode)
