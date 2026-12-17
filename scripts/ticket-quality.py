"""Deterministic checks for declared paths; no install, auto-fix, or repository writes."""
import json,os,subprocess,sys,shutil,re
from functools import lru_cache
from pathlib import Path
import ticket_seal
import ticket_spec
import project_checks
t=Path(sys.argv[2])
mode=sys.argv[1]
root=Path.cwd().resolve()
# 只截去腳本追加的退回紀錄。「第 1 輪審查後補充」等正文小節後面仍有驗收點。
FEEDBACK=re.compile(r'^## (?:第 \d+ 輪(?:打回|編譯閘退回)|合併衝突，只解決衝突)(?:[，,（]|$)',re.M)
body=FEEDBACK.split(t.read_text(),maxsplit=1)[0]
def normal():
    return ('- 驗收分工：一般介面' in body.splitlines() and '- 難度：一般' in body.splitlines()
        and not re.search('資金|资金|轉賬|转账|轉帳|支付|收款|金額|金额|錢包|钱包|紅包|红包|提款|銀行|银行|密碼|密码|權限|权限|授權|授权|登入|登录|登錄|驗證碼|验证码|安全|併發|并发|隱私|隐私|WebSocket|auth|token|payment|wallet|security|permissions?|concurrency|餘額|余额|代理|刪除帳號|跨端|協議|协议|交易|充值|回滾|回滚|輪打回',t.read_text(),re.I)
        and t.name.startswith('工單-'))
if mode=='split':
    sys.exit(0 if normal() else 1)
if mode=='verify':
    if os.getenv('TICKET_SLOT') and project_checks.stack(root)!='flutter':
        sys.exit('此工程不適用 Flutter 檔案檢查')
    from ticket_seal import slot_pub_flags
    # 槽位里代替工作区的 verify.mjs：分析这张单从主线分出来之后改过的 dart 文件（已提交、未提交、新文件都算）
    git=lambda *a:subprocess.run(['git',*a],capture_output=True,text=True,check=True).stdout.split('\n')[:-1]
    base=git('merge-base','main','HEAD')[0]
    names=sorted({n for n in git('diff','--name-only','--diff-filter=d',base,'--','*.dart')+git('ls-files','--others','--exclude-standard','--','*.dart')
                  if not re.search(r'\.(g|freezed|gr)\.dart$',n)})
    if not names:
        print('本單沒有改動 dart 檔')
        sys.exit(0)
    print(f'分析本單改動的 {len(names)} 個 dart 檔：'+'、'.join(names))
    sdk=root/'.fvm/flutter_sdk/bin/flutter'
    sys.exit(subprocess.run([str(sdk) if sdk.exists() else 'flutter','analyze',*slot_pub_flags(),*names],timeout=600).returncode)
PATH=re.compile(r'(?:~|/Users)/[^\s`\'"，。；、：（）「」《》\]]+|證據/[^\s`\'"，。；、：（）「」《》\]]+|[\w.-]+/\.tmp/[^\s`\'"，。；、：（）「」《》\]]+')
def evidence(lines):
    """这几行引用到、认得出落在哪的路径，逐个回（原文，路径）。"""
    repo=ticket_spec.repo_path(t.read_text())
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
    repo=ticket_spec.repo_path(t.read_text())
    return bool(repo) and any((repo/p).is_file() for p in re.findall(r'[\w.-]+(?:/[\w.-]+)*\.\w+',text))
# 逐驗收點結構檢核：只看結構；用詞只認 untested() 那幾種
# 標題「## 驗收…」，或整行只有「驗收點：」這類標籤；「- 驗收分工：…」這種表頭欄位不算；「## 驗收命令」列的是命令，不是驗收點
POINT_HEAD=re.compile(r'^(?:#{2,4}\s*(?:驗收|验收)(?!命令)[^\n]*|(?:[-*]\s*)?(?:驗收點|验收点|驗收標準|验收标准|驗收|验收)(?:[（(][^）)]*[）)])?)$')
# 靜態驗收（新線判定改動只有日誌、註釋，或工單標了不上機）時，要上機才能驗的驗收點可以判不適用
ON_DEVICE=re.compile('上機|上机|真機|真机|模擬器|模拟器|運行時|运行时|執行期|执行期|溢出|overflow',re.I)
POINT_ITEM=re.compile(r'^\s*(?:[-*•]|[Aa]?\d+[.、)])\s+\S')
# 判通过的依据里自己承认想验而没验成的说法（BEFORE 是讲修前症状的分句，不算）；只在新线算，旧线照旧
TRIED=re.compile('未能(?:[點点]|[驗验][證证]|核[實实]|[確确][認认]|[實实][測测]|[測测][試试]|[複复][測测]|上[機机]|截|操作|[觸触][發发]|[進进]入)|[沒没未]有?[單单][獨独]截'
                 '|[沒没未]有?(?:打[開开]|[讀读][圖图])|[無无]法(?:[讀读][圖图]|目[視视])')
UNSEEN=re.compile(r'(?:[沒没未]有?|[無无]法|不能|[還还]需|尚待|待|需)(?:能|曾|直接|自行|[總总][監监]|人工)?(?:目[視视]|看[圖图]|[讀读][圖图]|[開开][圖图])|[讀读看]不了[圖图]')
BEFORE=re.compile('[^，,。；;]*(?:修[復复]?前|原[本先]|[舊旧]版)[^，,。；;]*')
def untested(said):
    text=BEFORE.sub('',said)
    return bool(os.getenv('TICKET_SLOT') and (UNSEEN.search(text) or (not os.getenv('TICKET_STATIC') and TRIED.search(text))))
POINT_ROW=re.compile(r'^\s*(?:[-*]\s*)?(?:驗收點|验收点)\s*[Aa]?(\d+)\s*[｜|]\s*(通過|通过|未驗|未验|不適用|不适用)\s*(?:[｜|]\s*(.*))?$')
VERDICTS=('过','過','打回','阻塞','需改工单','需改工單')
def points(text):
    """按每節最外層條目編號，續行與巢狀要求一併參與驗收和沿用比對。"""
    sections=[]
    section=None
    for line in FEEDBACK.split(text,maxsplit=1)[0].splitlines():
        s=line.strip()
        if POINT_HEAD.match(s.rstrip('：:')):
            section=[]
            sections.append(section)
        elif s.startswith('#'):
            section=None
        elif section is not None and s:
            section.append((len(line)-len(line.lstrip()),bool(POINT_ITEM.match(line)),s))
    items=[]
    for section in sections:
        top=min((indent for indent,item,_ in section if item),default=None)
        current=None
        for indent,item,s in section:
            if item and indent==top:
                current=[]
                items.append(current)
            if current is not None:
                current.append(s)
    return [' '.join(item) for item in items]
# 只有明訂 verify 退出碼的點才查實際退出碼。不得把別的命令的條件套到 verify。
VERIFY_ZERO=re.compile(r'\bnode\s+(?:\./)?scripts/verify\.mjs(?:\s+[^\s`，,；;。]+)?`?\s*[,，]?\s*退出[碼码]\s*[=：:為为]?\s*0(?!\d)')
@lru_cache(None)
def flutter_slot():
    return bool(os.getenv('TICKET_SLOT') and project_checks.stack(root)=='flutter')


def strict_verify(items):
    if not flutter_slot():return []
    return [str(i) for i,s in enumerate(items,1) if os.getenv('TICKET_SLOT') and (
        VERIFY_ZERO.search(s) or any(ticket_seal.SLOT_VERIFY.fullmatch(cmd) for cmd in ticket_seal.exit_commands(s)))]
if mode=='needs-verify':
    sys.exit(0 if strict_verify(points(body)) else 1)
# 只對明列目視比對的驗收點要求兩圖。提到設計來源、像素數值、截圖留檔不等於目視。
VISUAL=re.compile(r'目[視视]|看[圖图]比[對对]|像素(?:[級级]|[對对]比|比[對对]|一致)|逐像素|pixel[- ]perfect'
                  r'|(?:Figma|[設设][計计]稿)\s*(?:的?(?:外[觀观]|[畫画]面|截[圖图]|UI|[視视][覺觉]))?\s*(?:一致|相符|[還还]原|[對对]比|比[對对]|比外[觀观]|[對对][齊齐])'
                  r'|(?:比[對对]|[對对]照|[對对]比|[還还]原)\s*(?:Figma|[設设][計计]稿)(?!\s*(?:色值|尺寸|[數数]值|[標标][註注]))',re.I)
SIGNOFF=re.compile(r'^\s*(?:[-*]\s*)?(?:(?:驗收點|验收点)\s*)?[Aa]?(\d+)\s*[｜|]\s*([^｜|]+)[｜|](.*)$')
# 路徑裡的「figma對齊」是目錄名。保留路徑外的驗收語句及以反引號強調的文字。
POINT_PATH=re.compile(r'`(?:[^\n`]*[/\\][^\n`]*|[^\n`]+\.[a-zA-Z0-9]{1,8})`'
                      r'|(?<![\w.])(?:[.~]?[/\\]|[\w.-]+[/\\])[^\s`，。；、（）()「」]+[/\\][^\s`，。；、（）()「」]+')
def visual(point):
    text=POINT_PATH.sub(' ',point).replace('`','')
    return bool(os.getenv('TICKET_SLOT') and VISUAL.search(re.sub(r'(?:不需要?|不必|[無无毋][須须需]|免)目[視视]','',text)))

@lru_cache(None)
def round_start(ticket, review=False):
    # 用最近一次產生成果的階段作基準。補驗或只補目視說明不會讓本輪圖失效。
    ledger=ticket.parent/'事件.jsonl'
    start,base=0,None
    if ledger.is_file():
        with ledger.open() as stream:
            for line in stream:
                row=json.loads(line)
                if row.get('ticket')!=ticket.stem:continue
                # 純驗證沒有施工階段，同一主線版本補驗時保留第一次開工時間。
                if row.get('e')=='started' and not row.get('resumed') and row.get('base')!=base:
                    start,base=row['at'],row['base']
                if row.get('e')=='stage' and row.get('mode') in ('--build-only','--write-only','--evidence-only'):
                    start=row['at']
                if review and row.get('e')=='stage' and row.get('mode')=='--single-review':
                    start=row['at']
    return start

def pictures(text):
    return [p for _,p in evidence([text]) if p.suffix.lower() in ('.png','.jpg','.jpeg','.webp')]

@lru_cache(None)
def review_result(ticket):
    """只採本次審查最後一場的實際工具結果。重驗、補驗不能拼接前後兩場讀圖。"""
    ledger=ticket.parent/'事件.jsonl'
    review_id=None
    if ledger.is_file():
        for line in ledger.read_text().splitlines():
            row=json.loads(line)
            if row.get('ticket')==ticket.stem and row.get('e')=='stage' and row.get('mode')=='--single-review':
                review_id=row.get('review_id')
    if not review_id or os.getenv('TICKET_REVIEW_ID') not in (None,'',review_id):
        return {}
    last={}
    for r in ticket_seal.rows():
        if (r.get('review_id')==review_id and r.get('stage')=='驗收'
                and r.get('ticket')==ticket.stem and r.get('plan')==str(ticket.parent.resolve())):
            last=r
    if (last.get('status')!=0 or not last.get('session') or last.get('ticket_sha')!=ticket_seal.digest(ticket)
            or last.get('review_sha')!=ticket_seal.review_digest(ticket)):
        return {}
    return last


def commands(point):
    return {cmd for cmd in ticket_seal.exit_commands(point)
            if os.getenv('TICKET_SLOT') and not (flutter_slot() and ticket_seal.SLOT_VERIFY.fullmatch(cmd))}


def missing_command(ticket, point):
    if mode=='lint' and os.getenv('TICKET_SESSION'):
        return False
    return any((review_result(ticket).get('command_exits') or {}).get(ticket_seal.command_key(cmd))!=0
               for cmd in commands(point))


def visual_proof(ticket,n,said):
    """驗收員直接比圖須有原件與成功讀圖紀錄。受限時由負責人逐點簽核。"""
    note=ticket.with_name('解除阻塞-'+ticket.name)
    direct=re.fullmatch(r'驗收員目視\s*[:：]\s*(.+)',said.strip())
    if note.is_symlink():
        raise ValueError('目視結論不得為連結')
    rows=[m for m in map(SIGNOFF.match,note.read_text().splitlines()) if m and int(m[1])==n] if note.is_file() else []
    if direct:
        if rows or os.getenv('SAFE_MOBILE_CONFIG') or re.search(r'(?m)^- 目視負責[:：]\s*負責人\s*$',ticket.read_text()):
            raise ValueError('須依負責人的逐點目視結論')
        quote=direct[1]
    else:
        if not note.is_file():
            raise ValueError('缺負責人逐點目視結論')
        if len(rows)!=1 or rows[0][2].strip() not in ('通過','通过'):
            raise ValueError('解除阻塞檔須有唯一的「A編號｜通過｜目視結論與兩圖」')
        quote=rows[0][3].strip()
        if not re.fullmatch(r'負責人目視\s*[:：]\s*'+re.escape(quote),said.strip()):
            raise ValueError('須引用「負責人目視」及該點通過原話')
    if (not PATH.sub('',quote).replace(chr(96),'').strip() or untested(quote)
            or re.search('未通[過过]|不通[過过]|待補|未[驗验]',quote)):
        raise ValueError('須引用有效的逐點目視結論')
    images=pictures(quote)
    folder=ticket.parent/'證據'/ticket.stem
    if len(images)<2 or len(images)%2 or images!=pictures(said):
        raise ValueError('須與結論逐一引用相同的參照圖和本輪實測圖')
    if folder.resolve()!=ticket.parent.resolve()/'證據'/ticket.stem:
        raise ValueError('須使用本單證據目錄')
    for i,path in enumerate(images):
        if folder.resolve() not in path.resolve().parents or not path.is_file() or path.is_symlink():
            raise ValueError('圖片須存在於本單證據目錄')
        with path.open('rb') as stream:
            head=stream.read(12)
        if not (head.startswith((b'\x89PNG\r\n\x1a\n',b'\xff\xd8\xff')) or head[:4]==b'RIFF' and head[8:]==b'WEBP'):
            raise ValueError('圖片格式無效')
        if not direct and path.stat().st_mtime_ns>note.stat().st_mtime_ns:
            raise ValueError('圖片已更新，須重新目視')
        if i%2 and (path.samefile(images[i-1]) or path.stat().st_mtime<round_start(ticket)):
            raise ValueError('須另附本輪實測圖')
    if direct:
        # 工人會話結束才記帳，會話內的 lint 僅供草稿檢查，正式 validate 與 rows 一律核帳。
        if mode!='lint' or not os.getenv('TICKET_SESSION'):
            read=review_result(ticket).get('visual_reads') or {}
            if any(not read.get(str(p)) or read[str(p)]!=ticket_seal.digest(p) for p in images):
                raise ValueError('缺本輪驗收員逐圖成功讀取紀錄或原圖已改變')
        return None
    return note

# 僅對工單明列 Flutter 執行日誌零異常的驗收點讀原件。只要求無溢出不擴大成零例外。
RUN_LOG=re.compile(r'flutter\s+run(?![a-z0-9_-])|(?<![\w.-])run\.log(?![a-z0-9_.-])',re.I)
ZERO_EXCEPTION=re.compile(r'(?:不得有|不得出現|不能有|不得出现)[異异]常|[異异]常\s*(?:次[數数])?\s*(?:必須|必须)?[=：:為为]?\s*(?:0(?!\d)|零)|(?:零|(?<!\d)0\s*次?)\s*[異异]常')
EXCEPTION=re.compile(r'EXCEPTION CAUGHT BY|Another exception was thrown:|Unhandled [Ee]xception:|A RenderFlex overflowed by',re.I)

def strict_log(point):
    return bool(os.getenv('TICKET_SLOT') and ('[run.log=clean]' in point or
                RUN_LOG.search(point) and ZERO_EXCEPTION.search(point)))

@lru_cache(None)
def log_problem(ticket):
    log=ticket.parent/'證據'/ticket.stem/'run.log'
    try:
        if log.resolve()!=ticket.parent.resolve()/'證據'/ticket.stem/'run.log' or not log.is_file():
            return '缺本單 run.log 原件'
        if log.stat().st_mtime<round_start(ticket,review=True):
            return 'run.log 早於本輪驗收'
        present=False
        with log.open(errors='replace') as stream:
            for n,line in enumerate(stream,1):
                if not line.strip():continue
                present=True
                match=EXCEPTION.search(line)
                if match:
                    reason=match[0]
                    if 'IMAGE RESOURCE SERVICE' in line or 'FLUTTER FRAMEWORK' in line:
                        context=''.join(next(stream,'') for _ in range(3))
                        if 'IMAGE RESOURCE SERVICE' in line:
                            reason='圖片載入例外（404）' if 'statusCode: 404' in context else '圖片載入例外'
                        else:
                            reason='Marionette 操作例外' if 'ext.flutter.marionette.' in context else 'Flutter 框架例外'
                    elif 'RenderFlex' in line:reason='版面溢出'
                    return f'run.log:{n} {reason}'
        if not present:return 'run.log 為空'
    except (OSError,RuntimeError,ValueError):
        return '無法核實本輪 run.log'

def structured(ticket,ticket_text,review_text):
    items=points(ticket_text)
    rows=[(int(m[1]),m[2],m[3] or '') for m in map(POINT_ROW.match,review_text.splitlines()) if m]
    numbers=[i for i,_,_ in rows]
    found=[]
    if not items and os.getenv('TICKET_SLOT'):found.append('未能讀取工單驗收點，請逐條編號後再驗')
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
                      and not (os.getenv('TICKET_STATIC') and ON_DEVICE.search(items[i-1]) and not visual(items[i-1]))})
        if loose:found.append(f'驗收點 {loose} 工單沒寫不適用條件，不能判不適用')
    blank=sorted({i for i,s,e in rows if s in ('不適用','不适用') and not e.strip()})
    if blank:found.append(f'驗收點 {blank} 判不適用但沒寫本次符合的條件')
    bad=sorted({i for i,s,_ in rows if s in ('未驗','未验')})
    if bad:found.append(f'驗收點 {bad} 未驗')
    weak=sorted({i for i,s,e in rows if s in ('通過','通过') and not cited([e])})
    if weak:found.append(f'驗收點 {weak} 判通過但沒引用證據')
    vague=sorted({i for i,s,e in rows if s in ('通過','通过') and untested(e)})
    if vague:found.append(f'驗收點 {vague} 判通過，但依據裡寫了沒實測到（未能點到、未能觸發、未能驗證、沒有打開圖之類）：實測過就改寫依據並補證據，沒實測到改判未驗')
    required=strict_verify(items)
    if required and os.getenv('TICKET_VERIFY_EXIT')!='0':
        code=os.getenv('TICKET_VERIFY_EXIT') or '未取得'
        found.append(f'驗收點 {"/".join(required)} 要求 verify 退出碼 0，本輪 verify 退出碼 {code}，不可用 0 error 代替')
    gone=missing_evidence([e for _,_,e in rows])
    if gone:found.append('引用的證據不存在：'+'、'.join(gone[:5]))
    for i,s,e in rows:
        if s not in ('通過','通过') or not 1<=i<=len(items):continue
        if missing_command(ticket,items[i-1]):
            found.append(f'驗收點 {i} 未取得本輪指定命令的成功退出碼，請核對執行結果')
        if strict_log(items[i-1]) and (reason:=log_problem(ticket)):
            found.append(f'驗收點 {i} 要求零異常，{reason}')
        if visual(items[i-1]):
            try:visual_proof(ticket,i,e)
            except (ValueError,OSError,RuntimeError) as error:found.append(f'驗收點 {i} 目視證據不足，{error}')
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
        found+=[prefix+p for p in structured(part,part.read_text() if part.is_file() else '',text)]
    return found
if mode=='points':
    print(len(points(body)))
    sys.exit(0)
if mode=='rows':
    # 给新线沿用已通过的验收点：工单各验收点的文字，和这份审查里判通过、结构检查认、证据原件都在的逐点行，连同原件的哈希。
    # 仓和它的工作树里的文件由提交版本管，只记路径不记哈希
    review=t.with_name('審查-'+t.name)
    repo=ticket_spec.repo_path(t.read_text())
    repo=repo.resolve() if repo else None
    proof_root=(t.parent/'證據'/t.stem).resolve()
    def versioned(path):
        if path.resolve().is_relative_to(proof_root):return False
        part=path.resolve().relative_to(repo.parent).parts[:1] if repo and repo.parent in path.resolve().parents else ()
        return bool(part) and (part[0]==repo.name or part[0].startswith('.wt-'+repo.name+'-'))
    items,passed=points(body),{}
    required=strict_verify(items)
    runtime=[str(i) for i,point in enumerate(items,1) if strict_log(point)]
    exits=[str(i) for i,point in enumerate(items,1) if commands(point)]
    visuals=[str(i) for i,point in enumerate(items,1) if visual(point)]
    for line in review.read_text().splitlines() if review.is_file() else []:
        m=POINT_ROW.match(line)
        if not m or m[2] not in ('通過','通过') or not 1<=int(m[1])<=len(items):continue
        if str(int(m[1])) in required:continue
        said,point=m[3] or '',items[int(m[1])-1]
        found=[path for _,path in evidence([said])]
        if missing_command(t,point):continue
        if strict_log(point):
            if log_problem(t):continue
            found.append(proof_root/'run.log')
        if str(int(m[1])) in visuals:
            try:
                signoff=visual_proof(t,int(m[1]),said)
                if signoff:found.append(signoff)
            except (ValueError,OSError,RuntimeError):continue
        if cited([said]) and not untested(said) and all(path.exists() for path in found):
            passed[str(int(m[1]))]=dict(line=line.strip(),point=point,
                files={str(path):None if versioned(path) and not visual(point) else ticket_seal.fingerprint(path,t) for path in set(found)})
    print(json.dumps(dict(points=items,passed=passed,verify_zero=required,runtime_zero=runtime,
                          command_zero=exits,visual=visuals),ensure_ascii=False))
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
        # 日誌不合格不是審查文字格式問題。保留證據，避免自動補驗覆蓋本輪 run.log。
        blocked=[reason for reason in found if '要求零異常，' in reason or '未取得本輪指定命令' in reason]
        if blocked:
            reason='；'.join(found)
            # 混合缺口或原審查另列接手角色時，不替負責人判定全部可由內部處理。
            target='- 接手：負責人｜' if len(blocked)==len(found) and '- 接手' not in result else ''
            review.write_text('阻塞\n'+target+reason+'。核實原因，修妥或解除環境問題後補驗。\n\n原審查（結論作廢）\n'+result)
            print(reason)
            sys.exit(3)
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
