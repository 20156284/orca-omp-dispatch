"""Orca-owned scheduled precheck, tied to the originating Bot chat."""
from pathlib import Path
import json,os,plistlib,subprocess,sys,time,uuid,shlex
base=Path.home()/'.omp/run/plan-patrol'
jobs=Path.home()/'.omp/run/plan-jobs'
domain=f'gui/{os.getuid()}'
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
    # 需求結束就刪掉巡查；在自己的 precheck 裡刪不掉時退回停用
    for action in (('remove',state['id']),('edit',state['id'],'--disabled')):
        try:
            call('automations',*action)
            break
        except (RuntimeError,OSError,subprocess.SubprocessError):
            continue
    file.unlink(missing_ok=True)

def check(file):
    if not file.exists():
        return 1
    x=json.loads(file.read_text())
    if x.get('done'):
        stop(file,x)
        return 1
    if time.time()-x['start']<60 or time.time()<x.get('retryAfter',0):
        return 1
    if x.get('paused'):
        plan=Path(x['plan'])
        summary=plan/'匯總.md'
        if not plan.is_dir() or not summary.exists() or summary.stat().st_mtime_ns != x['paused']:
            stop(file,x)
            return 1
        if (plan/'.plan.lock').exists():
            return 1
        # The item patrol owns tracked work. Keep a fallback only for untracked blocks.
        if x.get('bot'):
            rows=call('bot','item','list','--bot',x['bot'],'--limit','100')['items']
            if any(plan.name in json.dumps(i,ensure_ascii=False) for i in rows):
                return 1
        if not any(r.read_text(errors='replace').lstrip().startswith('阻塞') for r in plan.glob('審查-*.md')):
            stop(file,x)
            return 1
    proc=subprocess.run(['/bin/ps','-p',str(x['pid']),'-o','command='],capture_output=True,text=True)
    if proc.returncode==0 and '--run-locked' in proc.stdout and x['plan'] in proc.stdout:
        return 1
    if not proc.returncode in (0,1):
        return 1
    x['alerted']=True
    x['retryAfter']=time.time()+1740
    save(file,x)
    return 0

KEEP=('HOME','PATH','USER','LOGNAME','SHELL','LANG','TMPDIR','TERM')
def job_env(env):
    # 只帶派工要用的變數；git 授權一律不帶過去；Orca 退出時按 ORCA_PROVIDER_TREE 掃殺孤兒進程，不帶
    picked={k:v for k,v in env.items() if isinstance(v,str) and k!='ORCA_PROVIDER_TREE' and (k in KEEP or k.startswith(('LC_','ORCA_','OMP_')))}
    picked.update(WILL_GIT_GRANT='none',PYTHONDONTWRITEBYTECODE='1')
    return picked

def purge():
    # 跑完的 launchd 任務留著沒用，下次派工順手清掉；10 分鐘內建的不碰，免得誤清別人剛啟動的
    for plist in jobs.glob('*.plist'):
        if time.time()-plist.stat().st_mtime<600:
            continue
        label=plist.stem
        state=subprocess.run(['launchctl','print',f'{domain}/{label}'],capture_output=True,text=True)
        if state.returncode or 'state = running' not in state.stdout:
            subprocess.run(['launchctl','bootout',f'{domain}/{label}'],capture_output=True)
            plist.unlink(missing_ok=True)

def start_detached(plan,env,log):
    """交給 launchd 跑，對話被回收殺不到；從 Orca 起的任務仍算在 Orca 名下，Orca 退出會被移除，由巡查續跑。"""
    jobs.mkdir(exist_ok=True,parents=True,mode=0o700)
    purge()
    label='omp.plan.'+uuid.uuid4().hex[:12]
    plist=jobs/(label+'.plist')
    with os.fdopen(os.open(plist,os.O_WRONLY|os.O_CREAT|os.O_TRUNC,0o600),'wb') as out:
        plistlib.dump(dict(Label=label,RunAtLoad=True,KeepAlive=False,AbandonProcessGroup=True,
            ProgramArguments=[sys.executable,'-B',str(Path(__file__).with_name('plan-dispatch.py')),'--run-locked',str(plan)],
            EnvironmentVariables=job_env(env),
            WorkingDirectory=str(plan),StandardOutPath=str(log),StandardErrorPath=str(log)),out)
    done=subprocess.run(['launchctl','bootstrap',domain,str(plist)],capture_output=True,text=True)
    if done.returncode:
        plist.unlink(missing_ok=True)
        return None
    return label

def submit(plan):
    env=os.environ.copy()
    state=None
    if env.get('ORCA_AGENT_SESSION_ID'):
        chats=call('bot','chats')
        owner=next(c['id'] for c in chats['chats'] if c.get('self'))
        # 一個需求只留一個巡查：續跑前關掉上一輪的，免得它盯著已退出的舊程序反覆喚醒總監
        for old in base.glob('*'):
            try:
                x=json.loads(old.read_text())
            except (OSError,ValueError):
                continue
            if x.get('plan')==str(plan) and not x.get('done'):
                stop(old,x)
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
                  '--precheck',command,'--prompt',prompt)['automation']
        state=dict(id=item['id'],plan=str(plan),start=time.time(),pid=0,bot=chats['bot'])
        save(file,state)
        env['OMP_ORCA_PATROL']=key
    else:
        env.pop('OMP_ORCA_PATROL',None)
    try:
        log=plan/'plan.run.log'
        with log.open('a') as out:
            print('Orca 巡查 '+state['id'] if state else '終端啟動，無 Orca 原對話巡查',file=out,flush=True)
            label=start_detached(plan,env,log)
            if label:
                print('派工由 launchd 啟動 '+label,file=out,flush=True)
            else:
                print('launchd 啟動失敗，改為一般背景程序',file=out,flush=True)
                subprocess.Popen([sys.executable,'-B',Path(__file__).with_name('plan-dispatch.py'),'--run-locked',plan],
                      stdin=subprocess.DEVNULL,stdout=out,stderr=out,env=job_env(env),start_new_session=True)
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
    elif event=='paused' and (Path(state['plan'])/'匯總.md').is_file():
        state.update(paused=(Path(state['plan'])/'匯總.md').stat().st_mtime_ns,retryAfter=time.time()+840)
        save(file,state)
    else:
        stop(file,state)

if __name__=='__main__':
    mode=sys.argv[1]
    if mode=='check':sys.exit(check(base/uuid.UUID(sys.argv[2]).hex))
    elif mode=='submit':submit(Path(sys.argv[2]).resolve())
    else:update(mode)
