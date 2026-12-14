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
KEY=re.compile(r'^(核對|核对|依據|依据|未驗|未验|自檢例外|自检例外|附註|附注|補充|补充|收尾|說明|说明)[：:][ \t]*(.*)$')
CANON={'核对':'核對','依据':'依據','未验':'未驗','自检例外':'自檢例外','附注':'附註','补充':'補充','说明':'說明'}
PATH=re.compile(r'(?:~|/Users)/[^\s`\'"，。；、：（）「」《》\]]+|證據/[^\s`\'"，。；、：（）「」《》\]]+|[\w.-]+/\.tmp/[^\s`\'"，。；、：（）「」《》\]]+')
UNTESTED=re.compile(r'未測|未测|未做|沒測|没测|沒做|没做|沒看|没看|沒試|没试|待補|待补|未驗證|未验证|未覆蓋|未覆盖|尚未(?:上機|上机|驗|验|測|测)'
                    r'|沒驗|没验|未上機|未上机|沒跑|没跑|未執行|未执行|無法驗證|无法验证|只看了?代[碼码]|僅靜態|仅静态|未復現|未复现'
                    r'|沒有實測|没有实测|留待(?:下輪|下轮|後續|后续)|not tested',re.I)
# 只有「未測項…已補測」這種說法才算補上；同一行另寫「其餘已驗」不算
DONE=re.compile(r'(?:未測|未测|沒測|没测|未驗證|未验证|未做|沒做|没做)[^。；;]*已[^。；;，,]{0,6}(?:補測|补测|補驗|补验)')
def fields(text):
    """鍵 → 內容行；內容可寫在冒號後，也可另起幾行，到下一個鍵、標題或空行為止。"""
    out={};count={};cur=None
    for line in text.splitlines():
        # 列表寫法「- 核對：」也認；其他鍵在別欄底下時當條列內容，免得「依據」被拆走
        m=KEY.match(line.strip())
        if not m:
            m=KEY.match(re.sub(r'^[-*]\s+','',line.strip()))
            if m and cur is not None and CANON.get(m[1],m[1]) not in ('核對','依據','未驗'):m=None
        if m:
            cur=CANON.get(m[1],m[1]);count[cur]=count.get(cur,0)+1
            out.setdefault(cur,[])
            if m[2].strip():out[cur].append(m[2].strip())
        elif line.startswith('#') or not line.strip():cur=None
        elif cur:out[cur].append(line.strip())
    return out,count
def missing_evidence(lines):
    repo=re.search(r'(?m)^- 倉：`(/[^`]+)`',t.read_text())
    repo=Path(repo[1]) if repo else None
    gone=[]
    for raw in PATH.findall('\n'.join(lines)):
        p=re.sub(r'(:\d+(-\d+)?)+$','',raw.rstrip('.,:;'))
        # 半形括號可能是檔名一部分，也可能是路徑後的註記：多出的右括號先去掉，對不上再去掉括號註記
        while p.count(')')>p.count('('):p=p[:p.rindex(')')]
        if '(' in p and not Path(p).expanduser().exists() and not (t.parent/p).exists():p=p[:p.rindex('(')]
        if p.startswith('證據/'):path=t.parent/p
        elif p.startswith(('~','/')):path=Path(p).expanduser()
        elif repo and p.startswith(repo.name+'/'):path=repo.parent/p
        else:continue
        if not path.exists():gone.append(raw)
    return gone
def cited(lines):
    """依據要可複核：證據路徑、倉內存在的檔案，或反引號裡的命令。"""
    text='\n'.join(lines)
    if PATH.search(text) or re.search(r'`[^`\n]*\s[^`\n]*`',text):return True
    repo=re.search(r'(?m)^- 倉：`(/[^`]+)`',t.read_text())
    return bool(repo) and any((Path(repo[1])/p).is_file() for p in re.findall(r'[\w.-]+(?:/[\w.-]+)*\.\w+',text))
# 逐驗收點結構化檢核（影子模式：只記錄不擋，累積樣本後再決定是否強制）
POINT_HEAD=re.compile(r'^(?:#{1,4}\s*|[-*]\s*)?(?:驗收點|验收点|驗收標準|验收标准|驗收|验收)[^\n]{0,12}$')
POINT_ITEM=re.compile(r'^\s*(?:[-*•]|\d+[.、)])\s+\S')
POINT_ROW=re.compile(r'^\s*[-*]\s*(?:驗收點|验收点)\s*(\d+)\s*[｜|]\s*(通過|通过|未驗|未验|不適用|不适用)\s*[｜|]\s*(.*)$')
def points(text):
    n=0;on=False
    for line in text.split('\n## 第 ',1)[0].splitlines():
        s=line.strip()
        if POINT_HEAD.match(s.rstrip('：:')):on=True;continue
        if on and s.startswith('#'):on=False;continue
        if on and POINT_ITEM.match(line) and not line.startswith(('    ','\t\t')):n+=1
    return n
def structured(ticket_text,review_text):
    n=points(ticket_text)
    if not n:return '工單沒有可數的驗收點清單'
    rows={int(m[1]):(m[2],m[3]) for m in map(POINT_ROW.match,review_text.splitlines()) if m}
    missing=[i for i in range(1,n+1) if i not in rows]
    if missing:return f'缺驗收點 {missing} 的結果行'
    bad=[i for i,(s,_) in rows.items() if s in ('未驗','未验')]
    if bad:return f'驗收點 {bad} 未驗'
    weak=[i for i,(s,e) in rows.items() if s in ('通過','通过') and not cited([e])]
    if weak:return f'驗收點 {weak} 判通過但沒引用證據'
    return ''
if mode=='validate':
    review=t.with_name('審查-'+t.name)
    if not review.is_file():sys.exit(1)
    lines=review.read_text().splitlines(keepends=True)
    while lines and lines[0].startswith('審查中斷'):lines.pop(0)
    result=''.join(lines)
    if result.splitlines() and result.splitlines()[0].strip() in ('过','過'):
        files=[t]
        if t.name.startswith('合驗-'):
            files=[t.parent/n for n in re.findall(r'(?m)^## (工單-[^/\n]+\.md)$',body)]
            if not files:
                review.write_text('審查中斷：合驗單缺個別工單。\n'+result)
                sys.exit(1)
        for part in files:
            receipt=part.with_name('回執-'+part.name)
            text=receipt.read_text() if receipt.is_file() else ''
            code=re.findall(r'本機自檢退出碼 (\d+)',text)
            if code and code[-1]!='0':
                if not re.search(r'(?m)^自檢例外[：:]'+re.escape(part.name)+r'[ \t]+[^\s].{12,}',result):
                    review.write_text('審查中斷：自檢失敗須先修正或逐單證明為既有問題。\n'+result)
                    sys.exit(1)
        got,count=fields(result)
        empty=('無','无','無。','无。')
        if any(not got.get(k) or all(v in empty for v in got[k]) for k in ('核對','依據')) or '未驗' not in got:
            review.write_text('審查中斷：缺核對、依據或未驗聲明，須補證。\n'+result)
            sys.exit(1)
        # 依據欄按提示詞會引用前輪未驗原文，所以不掃；逐點結果行另由結構化檢核處理
        notes='\n'.join(v for v in got.get('附註',[])+got.get('補充',[])+got.get('核對',[])+got.get('說明',[])+got.get('收尾',[])
                        if not POINT_ROW.match('- '+v.lstrip('-* ')))
        # 「未驗：無」之後若接的是條列或寫了未測，才算有未驗項；接普通說明不擋
        head,*rest=got['未驗'] or ['']
        # 條列才算未驗項：- 項、• 項、1. 項；分隔線、日期不算
        listed=[v for v in rest if not POINT_ROW.match('- '+v.lstrip('-* '))
                and ((re.match(r'(?:[-*·•]|\d+[.、)])\s*\S',v) and not re.fullmatch(r'[-*=_\s]+',v)) or UNTESTED.search(v))]
        # 先按句切開再判，免得「首頁未測，已補測；支付未測」靠前半句的補測說法整行放行
        untested=[v for line in notes.splitlines() for v in re.split(r'[；;。]',line) if UNTESTED.search(v) and not DONE.search(v)]
        # 逐點結果行寫了「未驗」，不論放在哪一欄都擋
        untested+=[m[0] for m in map(POINT_ROW.match,result.splitlines()) if m and m[2] in ('未驗','未验')]
        # 「未驗：無（全部已覆蓋）」「未驗：无；」這類收尾也算無
        # 括號裡只說「已覆蓋／已驗／已上機」才去掉；括號裡提到沒測、未涉及、除了、但，照擋
        note=re.search(r'[（(]([^）)]*)[）)]$',head.strip())
        if note and re.search(r'已(?:覆蓋|覆盖|驗|验|測|测|上機|上机)',note[1]) and not (UNTESTED.search(note[1]) or re.search(r'未涉及|除了|但',note[1])):
            head=head.strip()[:note.start()]
        head=re.sub(r'[；;。.]$','',head.strip())
        if count.get('未驗')!=1 or head not in empty or listed or untested:
            review.write_text('審查中斷：仍有未驗項，須核對。\n'+result)
            sys.exit(1)
        if not cited(got['依據']):
            review.write_text('審查中斷：依據沒有引用證據路徑、倉內檔案或命令，須補證。\n'+result)
            sys.exit(1)
        gone=missing_evidence(got['依據'])
        if gone:
            review.write_text('審查中斷：依據引用的證據不存在：'+'、'.join(gone[:5])+'\n'+result)
            sys.exit(1)
        if not t.name.startswith('合驗-'):
            problem=structured(body,result)
            with open(t.parent/'格式影子.log','a') as shadow:
                shadow.write(f'{t.name}\t{problem or "逐點齊全"}\n')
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
