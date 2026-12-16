"""Deterministic checks for declared paths; no install, auto-fix, or repository writes."""
import json,os,subprocess,sys,shutil,re
from pathlib import Path
t=Path(sys.argv[2])
mode=sys.argv[1]
root=Path.cwd().resolve()
body=t.read_text().split('\n## 第 ',1)[0]
def normal():
    return ('- 驗收分工：一般介面' in body.splitlines() and '- 難度：一般' in body.splitlines()
        and not re.search('資金|资金|轉賬|转账|轉帳|支付|收款|金額|金额|錢包|钱包|紅包|红包|提款|銀行|银行|密碼|密码|權限|权限|授權|授权|登入|登录|登錄|驗證碼|验证码|安全|併發|并发|隱私|隐私|WebSocket|auth|token|payment|wallet|security|permissions?|concurrency|餘額|余额|代理|刪除帳號|跨端|協議|协议|交易|充值|回滾|回滚|輪打回',t.read_text(),re.I)
        and t.name.startswith('工單-'))
if mode=='split':
    sys.exit(0 if normal() else 1)
if mode=='verify':
    # 槽位里代替工作区的 verify.mjs：分析这张单从主线分出来之后改过的 dart 文件（已提交、未提交、新文件都算）
    git=lambda *a:subprocess.run(['git',*a],capture_output=True,text=True).stdout.split('\n')[:-1]
    base=git('merge-base','main','HEAD')[0]
    names=sorted({n for n in git('diff','--name-only','--diff-filter=d',base,'--','*.dart')+git('ls-files','--others','--exclude-standard','--','*.dart')
                  if not re.search(r'\.(g|freezed|gr)\.dart$',n)})
    if not names:
        print('本單沒有改動 dart 檔')
        sys.exit(0)
    print(f'分析本單改動的 {len(names)} 個 dart 檔：'+'、'.join(names))
    sdk=root/'.fvm/flutter_sdk/bin/flutter'
    sys.exit(subprocess.run([str(sdk) if sdk.exists() else 'flutter','analyze',*names]).returncode)
PATH=re.compile(r'(?:~|/Users)/[^\s`\'"，。；、：（）「」《》\]]+|證據/[^\s`\'"，。；、：（）「」《》\]]+|[\w.-]+/\.tmp/[^\s`\'"，。；、：（）「」《》\]]+')
def evidence(lines):
    """这几行引用到、认得出落在哪的路径，逐个回（原文，路径）。"""
    repo=re.search(r'(?m)^- 倉：`(/[^`]+)`',t.read_text())
    repo=Path(repo[1]) if repo else None
    for raw in PATH.findall('\n'.join(lines)):
        p=re.sub(r'(:\d+(-\d+)?)+$','',raw.rstrip('.,:;'))
        # 半形括號可能是檔名一部分，也可能是路徑後的註記：多出的右括號先去掉，對不上再去掉括號註記
        while p.count(')')>p.count('('):p=p[:p.rindex(')')]
        if '(' in p and not Path(p).expanduser().exists() and not (t.parent/p).exists():p=p[:p.rindex('(')]
        if p.startswith('證據/'):path=t.parent/p
        elif p.startswith(('~','/')):path=Path(p).expanduser()
        elif repo and p.startswith(repo.name+'/'):path=repo.parent/p
        else:continue
        yield raw,path
def missing_evidence(lines):
    return [raw for raw,path in evidence(lines) if not path.exists()]
def cited(lines):
    """依據要可複核：證據路徑、倉內存在的檔案，或反引號裡的命令（首個詞是程式名，如 `flutter analyze lib`）。"""
    text='\n'.join(lines)
    if PATH.search(text) or re.search(r'`[A-Za-z0-9_./~-]+\s[^`\n]*`',text):return True
    repo=re.search(r'(?m)^- 倉：`(/[^`]+)`',t.read_text())
    return bool(repo) and any((Path(repo[1])/p).is_file() for p in re.findall(r'[\w.-]+(?:/[\w.-]+)*\.\w+',text))
# 逐驗收點結構檢核：只看結構；用詞只認 untested() 那幾種
# 標題「## 驗收…」，或整行只有「驗收點：」這類標籤；「- 驗收分工：…」這種表頭欄位不算；「## 驗收命令」列的是命令，不是驗收點
POINT_HEAD=re.compile(r'^(?:#{2,4}\s*(?:驗收|验收)(?!命令)[^\n]*|(?:[-*]\s*)?(?:驗收點|验收点|驗收標準|验收标准|驗收|验收)(?:[（(][^）)]*[）)])?)$')
# 靜態驗收（新線判定改動只有日誌、註釋，或工單標了不上機）時，要上機才能驗的驗收點可以判不適用
ON_DEVICE=re.compile('上機|上机|真機|真机|模擬器|模拟器|運行時|运行时|執行期|执行期|溢出|overflow',re.I)
POINT_ITEM=re.compile(r'^\s*(?:[-*•]|\d+[.、)])\s+\S')
# 判通过的依据里自己承认想验而没验成的说法（BEFORE 是讲修前症状的分句，不算）；只在新线算，旧线照旧
TRIED=re.compile('未能(?:[點点]|[驗验][證证]|核[實实]|[確确][認认]|[實实][測测]|[測测][試试]|[複复][測测]|上[機机]|截|操作|[觸触][發发]|[進进]入)|[沒没未]有?[單单][獨独]截')
BEFORE=re.compile('[^，,。；;]*(?:修[復复]?前|原[本先]|[舊旧]版)[^，,。；;]*')
def untested(said):
    return bool(os.getenv('TICKET_SLOT') and TRIED.search(BEFORE.sub('',said)))
POINT_ROW=re.compile(r'^\s*(?:[-*]\s*)?(?:驗收點|验收点)\s*(\d+)\s*[｜|]\s*(通過|通过|未驗|未验|不適用|不适用)\s*(?:[｜|]\s*(.*))?$')
VERDICTS=('过','過','打回','阻塞','需改工单','需改工單')
def points(text):
    """工單驗收點逐條的文字；只數最外層條目，巢狀子項不算。「不適用條件」寫在條目裡才允許判不適用。"""
    items=[];on=False
    for line in text.split('\n## 第 ',1)[0].splitlines():
        s=line.strip()
        if POINT_HEAD.match(s.rstrip('：:')):on=True;continue
        if on and s.startswith('#'):on=False;continue
        if on and POINT_ITEM.match(line):items.append((len(line)-len(line.lstrip()),s))
    top=min((i for i,_ in items),default=0)
    return [s for i,s in items if i==top]
def structured(ticket_text,review_text):
    items=points(ticket_text)
    rows=[(int(m[1]),m[2],m[3] or '') for m in map(POINT_ROW.match,review_text.splitlines()) if m]
    numbers=[i for i,_,_ in rows]
    found=[]
    if not rows:found.append('沒有「驗收點 n｜結果｜證據」逐點行')
    twice=sorted({i for i in numbers if numbers.count(i)>1})
    if twice:found.append(f'驗收點 {twice} 重複')
    if items:
        missing=[i for i in range(1,len(items)+1) if i not in numbers]
        if missing:found.append(f'缺驗收點 {missing} 的結果行')
        extra=sorted({i for i in numbers if not 1<=i<=len(items)})
        if extra:found.append(f'工單沒有驗收點 {extra}')
        loose=sorted({i for i,s,_ in rows if s in ('不適用','不适用') and 1<=i<=len(items)
                      and not re.search('不適用條件|不适用条件',items[i-1])
                      and not (os.getenv('TICKET_STATIC') and ON_DEVICE.search(items[i-1]))})
        if loose:found.append(f'驗收點 {loose} 工單沒寫不適用條件，不能判不適用')
    blank=sorted({i for i,s,e in rows if s in ('不適用','不适用') and not e.strip()})
    if blank:found.append(f'驗收點 {blank} 判不適用但沒寫本次符合的條件')
    bad=sorted({i for i,s,_ in rows if s in ('未驗','未验')})
    if bad:found.append(f'驗收點 {bad} 未驗')
    weak=sorted({i for i,s,e in rows if s in ('通過','通过') and not cited([e])})
    if weak:found.append(f'驗收點 {weak} 判通過但沒引用證據')
    vague=[] if os.getenv('TICKET_STATIC') else sorted({i for i,s,e in rows if s in ('通過','通过') and untested(e)})
    if vague:found.append(f'驗收點 {vague} 判通過，但依據裡寫了沒實測到（未能點到、未能觸發、未能驗證之類）：實測過就改寫依據並補證據，沒實測到改判未驗')
    gone=missing_evidence([e for _,_,e in rows])
    if gone:found.append('引用的證據不存在：'+'、'.join(gone[:5]))
    return found
def problems(result):
    head=result.split('\n',1)[0].strip()
    if head not in VERDICTS:return ['首行只能是过、打回、阻塞、需改工单其中一個']
    if head not in ('过','過'):return []
    if not t.name.startswith('合驗-'):
        parts=[(t,result)]
    else:
        names=re.findall(r'(?m)^## (工單-[^/\n]+\.md)$',body)
        if not names:return ['合驗單缺個別工單']
        # 合驗按工單分節：「## 工單檔名」到下一張工單的標題為止，節內可再有小標題
        heads=[(m.start(),n) for m in re.finditer(r'(?m)^#{1,4}\s.*$',result) for n in names if n in m[0]]
        parts=[]
        for name in names:
            mine=[i for i,(_,n) in enumerate(heads) if n==name]
            if len(mine)!=1:return [f'合驗審查要有剛好一節「## {name}」']
            start=heads[mine[0]][0]
            end=min((p for p,_ in heads if p>start),default=len(result))
            parts.append((t.parent/name,result[start:end]))
    found=[]
    for part,text in parts:
        receipt=part.with_name('回執-'+part.name)
        code=re.findall(r'本機自檢退出碼 (\d+)',receipt.read_text() if receipt.is_file() else '')
        if code and code[-1]!='0' and not re.search(r'(?m)^自檢例外[：:]'+re.escape(part.name)+r'[ \t]+[^\s].{12,}',result):
            found.append(f'{part.name} 自檢失敗，須先修正或寫「自檢例外」')
        prefix='' if part==t else part.name+'：'
        found+=[prefix+p for p in structured(part.read_text() if part.is_file() else '',text)]
    return found
if mode=='points':
    print(len(points(body)))
    sys.exit(0)
if mode=='rows':
    # 给新线沿用已通过的验收点：工单各验收点的文字，和这份审查里判通过、结构检查认、证据原件都在的逐点行，连同原件的哈希。
    # 仓和它的工作树里的文件由提交版本管，只记路径不记哈希
    import ticket_seal
    review=t.with_name('審查-'+t.name)
    repo=re.search(r'(?m)^- 倉：`(/[^`]+)`',t.read_text())
    repo=Path(repo[1]).resolve() if repo else None
    def versioned(path):
        part=path.resolve().relative_to(repo.parent).parts[:1] if repo and repo.parent in path.resolve().parents else ()
        return bool(part) and (part[0]==repo.name or part[0].startswith('.wt-'+repo.name+'-'))
    items,passed=points(body),{}
    for line in review.read_text().splitlines() if review.is_file() else []:
        m=POINT_ROW.match(line)
        if not m or m[2] not in ('通過','通过') or not 1<=int(m[1])<=len(items):continue
        said,point=m[3] or '',items[int(m[1])-1]
        found=[path for _,path in evidence([said])]
        if cited([said]) and not untested(said) and all(path.exists() for path in found):
            passed[str(int(m[1]))]=dict(line=line.strip(),point=point,
                files={str(path):None if versioned(path) else ticket_seal.fingerprint(path) for path in found})
    print(json.dumps(dict(points=items,passed=passed),ensure_ascii=False))
    sys.exit(0)
if mode in ('validate','lint'):
    review=t.with_name('審查-'+t.name)
    if not review.is_file():
        print('沒有審查檔')
        sys.exit(1)
    lines=review.read_text().splitlines(keepends=True)
    while lines and lines[0].startswith('審查中斷'):lines.pop(0)
    result=''.join(lines)
    found=problems(result)
    if mode=='lint':
        print('\n'.join(found) or '結構檢查通過')
        sys.exit(int(bool(found)))
    if found:
        review.write_text('審查中斷：'+'；'.join(found)+'\n'+result)
        # 判过卻一行逐點結果都沒有：舊格式審查，續跑可只重驗
        sys.exit(2 if result.split('\n',1)[0].strip() in ('过','過') and not any(map(POINT_ROW.match,result.splitlines())) else 1)
    if result!=review.read_text():review.write_text(result)
    sys.exit(0)
paths=[Path(x).resolve() for x in json.loads(os.getenv('TICKET_SCOPE') or '[]')]
report=t.with_name('自檢-'+t.name)
lines=[];bad=False
def run(argv):
    global bad
    try:
        r=subprocess.run(argv,stdout=subprocess.PIPE,stderr=subprocess.STDOUT,text=True,errors='replace',timeout=150)
        lines.append(f'{Path(argv[0]).name} {argv[1]} · exit {r.returncode}')
        if r.returncode:
            lines.append(r.stdout[:1600]);bad=True
    except (OSError,subprocess.TimeoutExpired) as e:
        lines.append('檢查未完成 '+type(e).__name__);bad=True
if not paths:lines.append('無結構化清單，必須由審查員逐檔核對，不可視為靜態通過。')
if any(root not in x.parents for x in paths):
    lines.append('檔案越界');bad=True
elif paths:
    names=[str(x.relative_to(root)) for x in paths]
    if (root/'.git').exists():run(['git','diff','--check','--',*names])
    for x in paths:
        if not x.is_file():lines.append('缺檔或已刪除，須核對意圖 '+x.name);continue
        if x.suffix in ('.json','.arb') and not x.name.startswith('tsconfig'):
            try:json.loads(x.read_text());lines.append('JSON OK '+x.name)
            except ValueError:lines.append('JSON 格式錯誤 '+x.name);bad=True
    dart=[x for x in paths if x.is_file() and x.suffix=='.dart']
    if dart:
        sdk=root/'.fvm/flutter_sdk/bin/dart'
        for x in dart:run([str(sdk) if sdk.exists() else 'dart','analyze','--no-fatal-warnings',str(x)])
    if any(x.suffix in ('.tsx','.ts','.vue') for x in paths):
        tool=root/'node_modules/.bin'/('vue-tsc' if any(x.suffix=='.vue' for x in paths) else 'tsc')
        cfg=next((root/n for n in ('tsconfig.app.json','tsconfig.json') if (root/n).exists()),None)
        if cfg and tool.exists():
            run([str(tool),'--noEmit','--incremental','--tsBuildInfoFile',os.devnull,'--pretty','false','-p',str(cfg)])
        else:lines.append('缺少本倉型別檢查環境，需獨立核對。')
lines.insert(0,'自檢有異常，核實歸因後才可通過' if bad else '自檢執行完畢，僅列已做項目，不能取代編譯與上機')
report.write_text('\n'.join(lines)+'\n')
sys.exit(int(bad))
