. "$(dirname "$0")/lib.sh"
# sealed_review 封版副本驗收：審查員讀腳本在整倉獨佔的幾秒裡複製出來的副本，施工只被擋封版那一刻
for f in x1 y1 x2 y2a y2b x3 x4 x5 y5 z5 x6 x7 y7 x8 x9 xa ya xb xc; do echo x >"$REPO/$f.txt"; done
mkdir -p "$ROOT/slow" "$ROOT/fake" "$ROOT/norsync" && cat >"$ROOT/slow/omp" <<'PY'
#!/usr/bin/env python3
import hashlib, json, os, re, subprocess, sys, time
a = sys.argv[1:]
real = os.environ['ROOT_BIN'] + '/omp'
prompt = a[-1] if a else ''
log, cwd = os.environ.get('STUB_LOG'), os.getcwd()
if prompt.startswith('只讀複核') and log:
    with open(log, 'a') as out:
        out.write(f'複核cwd {cwd}\n')
tricks = ('STUB_REVIEW_SLEEP', 'STUB_PROBE', 'STUB_TAMPER', 'STUB_REWRITE', 'STUB_TOUCH_REAL')
if not prompt.startswith(('你是审查员', '你是最終獨立審查員')) or not any(os.environ.get(k) for k in tricks):
    sys.exit(subprocess.call([real, *a]))
ticket_path = re.search(r'只核这一张(?:工单|合验单)：(\S+)', prompt)[1]
name = ticket_path.rsplit('/', 1)[-1]
def probe():
    names = [n for n in os.environ.get('STUB_PROBE', '').split(',') if n]
    return ' '.join(hashlib.sha1(open(os.path.join(cwd, n), 'rb').read()).hexdigest()[:6] for n in names)
begin, head = time.time(), probe()
time.sleep(float(os.environ.get('STUB_REVIEW_SLEEP') or 0))
code = subprocess.call([real, *a])
tail = probe()
once = os.environ['STUB_LOG'] + '.once'
if os.environ.get('STUB_TAMPER') and not os.path.exists(once + 't'):
    open(once + 't', 'w').close()
    with open(os.path.join(cwd, os.environ['STUB_TAMPER']), 'a') as out:
        out.write('審查員改了副本\n')
if os.environ.get('STUB_REWRITE'):
    rewritten = os.path.join(cwd, os.environ['STUB_REWRITE'])
    data = open(rewritten, 'rb').read()
    open(rewritten, 'wb').write(data)
if os.environ.get('STUB_TOUCH_REAL') and not os.path.exists(once + 'r'):
    open(once + 'r', 'w').close()
    sid = a[a.index('--session-id') + 1]
    session = os.path.expanduser(f'~/.omp/agent/sessions/x/0_{sid}.jsonl')
    command = os.environ['STUB_TOUCH_REAL']
    if command == 'TREE':
        command = 'cat ' + os.environ['TICKET_REVIEW_TREE'] + '/x.txt'
    call = dict(type='toolCall', name='bash', arguments=dict(command=command))
    if command == 'WRITE':
        # 審查員把回執裡的真倉路徑抄進自己寫的檔：write 只比 path，不算碰真倉
        real_repo = re.search(r'倉：`(/[^`]+)`', open(ticket_path).read())[1]
        call = dict(type='toolCall', name='write', arguments=dict(path=os.path.dirname(ticket_path) + '/抄錄.md',
                                                                  content=f'回執寫著 {real_repo}/x.txt'))
    with open(session, 'a') as out:
        out.write(json.dumps({'message': {'role': 'assistant', 'content': [call]}}, ensure_ascii=False) + '\n')
with open(log, 'a') as out:
    out.write(f'驗區間 {name} {begin:.2f} {time.time():.2f}\n')
    if os.environ.get('STUB_PROBE'):
        out.write(f'讀 cwd={cwd} 頭={head} 尾={tail}\n')
sys.exit(code)
PY
cat >"$ROOT/fake/flutter" <<'SH'
#!/bin/sh
# 替身 flutter analyze：lib 下任何檔含 HALF 就報一個 error
if grep -rq HALF lib 2>/dev/null; then echo "  error • half written • lib/y3.dart:1:1 • half"; echo "1 issue found."; else echo "No issues found!"; fi
SH
printf '#!/bin/sh\nexit 1\n' >"$ROOT/norsync/rsync"; chmod +x "$ROOT/slow/omp" "$ROOT/fake/flutter" "$ROOT/norsync/rsync"; export ROOT_BIN=$ROOT/bin
cat >"$ROOT/iv.py" <<'PY'
import re, sys, time
from pathlib import Path
home = Path(sys.argv[2]) / 'project/T/_tickets'
def spans(plan):
    rows = {'施工': [], '驗收': []}
    for l in (home / ('需求-' + plan) / 'calls.log').read_text().splitlines():
        m = re.match(r'(區間|驗區間) \S+ ([\d.]+) ([\d.]+)', l)
        if m: rows['施工' if m[1] == '區間' else '驗收'].append((float(m[2]), float(m[3])))
    return rows
def hull(plan, kind):
    v = spans(plan)[kind]
    return (min(b for b, _ in v), max(e for _, e in v)) if v else None
def at(l, t0): return time.mktime(time.strptime(l[:19], '%Y-%m-%d %H:%M:%S')) - t0
cmd = sys.argv[1]
if cmd == 'over':
    kind_a, a, kind_b, b = sys.argv[3:7]
    x, y = hull(a, kind_a), hull(b, kind_b)
    print(f'  {a}{kind_a} 與 {b}{kind_b}：' + ('重疊' if x[0] < y[1] - 0.2 and y[0] < x[1] - 0.2 else '不重疊'))
else:
    t0 = float(sys.argv[3])
    for p in sys.argv[4:]:
        print('  [' + p + ']')
        for l in (home / ('需求-' + p) / 'plan.run.log').read_text().splitlines():
            m = re.search(r'第 \d+ 波 (施工 \S+|施工完成 \S+|開始驗收.*|第 \d+ 輪驗收結論.*|施工等同倉驗收退場|打回 .*|通過並封存 \S+|排隊：等檔案 .*|封版副本.*|編譯閘.*)$', l)
            if m: print(f'    {at(l, t0):5.0f}s {m[1]}')
PY
iv() { python3 -B "$ROOT/iv.py" "$@"; }
patch() { python3 -B - "$ROOT/scripts/routing.json" "$@" <<'PY'
import json, sys
p = sys.argv[1]; r = json.load(open(p))
for kv in sys.argv[2:]:
    k, v = kv.split('=', 1); r[k] = json.loads(v)
json.dump(r, open(p, 'w'))
PY
}
PG=$ROOT/scripts/plan-group.py
# bg <需求> <施工秒> <驗收秒> [控制JSON]：該需求目錄下全部工單交給 plan-group（PG 可換成舊版）
bg() { local p=$(plan_of "$1") ctl=${4-}; [ -n "$ctl" ] || ctl='{}'; printf '%s' "$ctl" >"$p/ctl.json"; rm -f "$p"/ctl.json.*.n; : >"$p/calls.log"; rm -f "$p/calls.log.once"*
  printf '%s\n' "$p"/工單-*.md | STUB_CTL=$p/ctl.json STUB_LOG=$p/calls.log STUB_BUILD_SLEEP=$2 STUB_REVIEW_SLEEP=$3 PATH=$ROOT/slow:$PATH \
    python3 -B "$PG" "$REPO" 1 "$p/" >"$p/out.txt" 2>&1 & BGPID=$!; }
building() { for i in $(seq 1 120); do grep -q "${2:-施工 工單}" "$(plan_of $1)/plan.run.log" 2>/dev/null && return; sleep 0.5; done; }
lockfree() { for i in $(seq 1 120); do [ -d "$(plan_of $1)/.工單-${2:-1}-測試.lock" ] || return; sleep 0.5; done; }
seals() { for n in "$@"; do printf '%s 封存=%s ' "$n" "$(sealed "$(plan_of $n)/工單-1-測試.md")"; done; echo; }
reviews() { echo "  $1 驗收呼叫 $(grep -c '^驗收' "$(plan_of $1)/calls.log") 次｜重驗/沿用上次結論 $(grep -c '沿用上次驗收結論' "$(plan_of $1)/plan.run.log") 次"; }
probe() { python3 -B - "$(plan_of $1)/calls.log" <<'PY'
import re, sys
for l in open(sys.argv[1]):
    m = re.match(r'讀 cwd=(\S+) 頭=(.*) 尾=(.*)$', l.rstrip('\n'))
    if m:
        where = m[1].split('/project/T/')[-1]
        print(f'  驗收員讀 {where}｜頭 {m[2]}｜尾 {m[3]}｜頭尾{"一致" if m[2] == m[3] else "不一致"}')
PY
}
patch 'sealed_review=["T"]'
REJ='{"review":["打回\n1. 間距不對\n打回類型：介面\n","过\n- 驗收點 1｜通過｜{ticket}\n"]}'

echo "===== I1a 驗收員頭尾各讀一次清單外的檔：Y 在 X 驗收（8 秒）中改檔 → 兩次相同、X 只驗 1 次、時間重疊"
mk X1 工單-1-測試 一般 '`x1.txt`'; mk Y1 工單-1-測試 一般 '`y1.txt`'
T0=$(date +%s); STUB_PROBE=y1.txt bg X1 1 8; sleep 3; bg Y1 4 1; building Y1; sleep 1; echo y >>"$REPO/y1.txt"; wait
seals X1 Y1; reviews X1; probe X1; iv over "$HOME" 驗收 X1 施工 Y1; iv show "$HOME" $T0 X1 Y1

echo "===== I1b Y 的兩檔單寫一半時 X 送驗：封版等 Y 寫完，X 讀到的兩個檔都是寫完的"
mk Y2 工單-1-測試 一般 '`y2a.txt`' '`y2b.txt`'; mk X2 工單-1-測試 一般 '`x2.txt`'
T0=$(date +%s); bg Y2 6 1; building Y2; echo half >>"$REPO/y2a.txt"; sleep 1; STUB_PROBE=y2a.txt,y2b.txt bg X2 1 3; sleep 3; echo done >>"$REPO/y2b.txt"; wait
seals X2 Y2; probe X2; echo "  活倉兩檔終值：$(for f in y2a y2b; do shasum "$REPO/$f.txt" | cut -c1-6; done | tr '\n' ' ')"; iv show "$HOME" $T0 Y2 X2

echo "===== I2 編譯閘讀不到半成品：替身 analyze 見 HALF 報 error；Y 施工中途寫入 HALF 再改好，X 的閘計數 0"
mkdir -p "$REPO/lib"; echo x >"$REPO/pubspec.yaml"; echo 'void x3() {}' >"$REPO/lib/x3.dart"; echo 'void y3() {}' >"$REPO/lib/y3.dart"
mk X3 工單-1-測試 一般 '`lib/x3.dart`'; mk Y3 工單-1-測試 一般 '`lib/y3.dart`'
T0=$(date +%s); PATH=$ROOT/fake:$PATH bg X3 1 3; sleep 0.5; PATH=$ROOT/fake:$PATH bg Y3 6 1; building Y3; echo '// HALF' >>"$REPO/lib/y3.dart"; sleep 4; echo 'void y3() {}' >"$REPO/lib/y3.dart"; wait
seals X3 Y3; echo "  X3 編譯閘：$(grep -o '編譯閘：[^，]*' "$(plan_of X3)/plan.run.log" | sort -u | tr '\n' ' ')｜退回段 $(grep -c '編譯閘退回' "$(plan_of X3)/工單-1-測試.md") 個｜路由 gate=$(python3 -B -c "import json,sys;print(json.load(open(sys.argv[1])).get('gate',0))" "$(plan_of X3)/.路由-工單-1-測試.json")"
rm -rf "$REPO/lib" "$REPO/pubspec.yaml"

echo "===== I3 只殺 plan-group（不殺工人）：審查員照常寫完「过」，續跑要重驗、不沿用（開關開、關各一次）"
kill9() { local n=$1 sealedreview=$2
  patch "sealed_review=$sealedreview"; mk $n 工單-1-測試 一般 "\`$3.txt\`"
  bg $n 1 8; KP=$BGPID; sleep 4; /bin/kill -TERM $KP; wait $KP 2>/dev/null; lockfree $n
  echo "  [$n] 程序被殺、審查員寫完：審查首行 $(head -1 "$(plan_of $n)/審查-工單-1-測試.md")｜封存=$(sealed "$(plan_of $n)/工單-1-測試.md")｜標記 $(ls -a "$(plan_of $n)" | grep -c '驗收中') 個"
  bg $n "" ""; wait $BGPID; seals $n; reviews $n; }
kill9 K1on '["T"]' x4; kill9 K1off '[]' x5
patch 'sealed_review=["T"]'

echo "===== I3b 審查員改了副本 / 會話碰了真倉路徑：結論作廢，退回活倉重驗一次，不計返工"
mk TM 工單-1-測試 一般 '`x6.txt`'; STUB_TAMPER=x6.txt bg TM 1 1; wait
seals TM; reviews TM; echo "  打回計數 $(python3 -B -c "import json,sys;print(json.load(open(sys.argv[1])).get('rejects',0))" "$(plan_of TM)/.路由-工單-1-測試.json")｜$(grep -o '封版副本驗後核對不過[^，]*' "$(plan_of TM)/plan.run.log" | head -1)"
mk TR 工單-1-測試 一般 '`x7.txt`'; STUB_TOUCH_REAL="cat $REPO/x.txt" bg TR 1 1; wait
seals TR; reviews TR; echo "  $(grep -o '封版副本驗後核對不過[^，]*' "$(plan_of TR)/plan.run.log" | head -1)"

echo "===== I4 新舊並存：舊版腳本（HEAD 快照）review_lanes=2"
OLD=$ROOT/old; rm -rf "$OLD"; mkdir -p "$OLD" && git -C "$LAB/../.." archive HEAD scripts | tar -x -C "$OLD" && cp -p "$ROOT"/scripts/routing.json "$OLD/scripts/routing.json" && patch 'review_lanes={"T": 2}'
python3 -B - "$OLD/scripts/routing.json" <<'PY'
import json, sys
p = sys.argv[1]; r = json.load(open(p)); r['review_lanes'] = {'T': 2}; r.pop('sealed_review', None); json.dump(r, open(p, 'w'))
PY
mk O1 工單-1-測試 一般 '`x8.txt`'; mk N1 工單-1-測試 一般 '`y7.txt`'
echo "-- 舊版驗收（8 秒）× 新版施工：不重疊"
PG=$OLD/scripts/plan-group.py bg O1 1 8; sleep 3; bg N1 3 1; wait
seals O1 N1; iv over "$HOME" 驗收 O1 施工 N1
mk N2 工單-1-測試 一般 '`x9.txt`'; mk O2 工單-1-測試 一般 '`xa.txt`'
echo "-- 新版驗收（8 秒，封版副本）× 舊版施工：重疊，且驗收員讀到的是封版內容"
STUB_PROBE=ya.txt bg N2 1 8; sleep 3; PG=$OLD/scripts/plan-group.py bg O2 3 1; building O2; echo changed >>"$REPO/ya.txt"; wait
seals N2 O2; iv over "$HOME" 驗收 N2 施工 O2; probe N2
patch 'review_lanes={"W": 4}'

echo "===== I5 三個需求錯開送驗與施工（驗收道 1、樹池 2）：全封存、每張驗 1 次、沒有等放手"
for n in 1 2 3; do mk P$n 工單-1-測試 一般 "\`$(echo x5 y5 z5 | cut -d' ' -f$n).txt\`"; done
T0=$(date +%s); bg P1 1 6; sleep 2; bg P2 1 6; sleep 2; bg P3 1 6; wait
seals P1 P2 P3; for n in 1 2 3; do reviews P$n; done; echo "  等放手行：$(cat "$(plan_of P1)/plan.run.log" "$(plan_of P2)/plan.run.log" "$(plan_of P3)/plan.run.log" | grep -c '等放手')｜走活倉（沒用副本）的批：$(cat "$(plan_of P1)/plan.run.log" "$(plan_of P2)/plan.run.log" "$(plan_of P3)/plan.run.log" | grep -c '開始驗收 工單')"
iv show "$HOME" $T0 P1 P2 P3

echo "===== I6 退路：同步失敗、樹被佔滿，時間線等同現行（Y 的施工等驗收退場）"
patch 'sealed_review=["T"]'
mk F1 工單-1-測試 一般 '`xb.txt`'; mk F2 工單-1-測試 一般 '`xc.txt`'
echo "-- rsync 失敗"
T0=$(date +%s); PATH=$ROOT/norsync:$PATH bg F1 1 8; sleep 4; PATH=$ROOT/norsync:$PATH bg F2 3 1; wait
seals F1 F2; echo "  $(grep -o '封版副本同步失敗[^，]*' "$(plan_of F1)/plan.run.log" | head -1)｜F2 $(grep -c '施工等同倉驗收退場' "$(plan_of F2)/plan.run.log") 行「施工等同倉驗收退場」"; iv over "$HOME" 驗收 F1 施工 F2
echo "-- 樹被佔滿"
rm -rf "$HOME"/project/T/.review-*; mk F3 工單-1-測試 一般 '`xb.txt`'; mk F4 工單-1-測試 一般 '`xc.txt`'
python3 -B - "$HOME/.omp/run/ticket-coordination" <<'PY' &
import fcntl, glob, sys, time
held = [open(f, 'a+b') for f in glob.glob(sys.argv[1] + '/*.tree.*')] or []
for h in held: fcntl.flock(h, fcntl.LOCK_EX)
time.sleep(40)
PY
HOLD=$!; sleep 1
echo "  （佔住的樹鎖檔 $(ls "$HOME/.omp/run/ticket-coordination" | grep -c '\.tree\.') 個）"
T0=$(date +%s); bg F3 1 8; PF3=$BGPID; sleep 4; bg F4 3 1; wait $PF3 $BGPID; kill $HOLD 2>/dev/null
seals F3 F4; echo "  F3 用副本驗：$(grep -c '封版副本' "$(plan_of F3)/plan.run.log") 行｜F4 $(grep -c '施工等同倉驗收退場' "$(plan_of F4)/plan.run.log") 行「施工等同倉驗收退場」"

echo "===== I7 高風險單的複核也在副本樹裡跑"
mk HR 工單-1-測試 高風險 '`x7.txt`'; bg HR 1 0 '{"複核":"同意"}'; wait
seals HR; echo "  $(grep '^複核cwd' "$(plan_of HR)/calls.log" | sed -E 's#cwd /.*/(\.review-[^ /]+)#cwd \1#')"

echo "===== R1 孤兒審查員：plan-group 被殺、孤兒還抱著工單鎖 → 續跑 B 退出碼 3 且標記留著；孤兒寫完「过」後續跑 C 要重驗"
mk R1 工單-1-測試 一般 '`r1.txt`'; echo x >"$REPO/r1.txt"
bg R1 1 8; KP=$BGPID; sleep 4; /bin/kill -TERM $KP; wait $KP 2>/dev/null
bg R1 "" ""; wait $BGPID
echo "  續跑 B（孤兒還在）：$(grep -o '停止：.*' "$(plan_of R1)/out.txt" | cut -c1-60)｜標記 $(ls -a "$(plan_of R1)" | grep -c '驗收中') 個｜封存=$(sealed "$(plan_of R1)/工單-1-測試.md")"
lockfree R1; sleep 1
echo "  孤兒寫完：審查首行 $(head -1 "$(plan_of R1)/審查-工單-1-測試.md")｜封存=$(sealed "$(plan_of R1)/工單-1-測試.md")｜標記 $(ls -a "$(plan_of R1)" | grep -c '驗收中') 個"
bg R1 "" ""; wait $BGPID; seals R1; reviews R1

echo "===== R1b 退出碼 3 的競態：續跑 B 撞上孤兒（替身讓孤兒在退出碼 3 後立刻放掉工單鎖）→ 標記照樣留著"
python3 -B - "$ROOT/scripts/ticket-run.sh" <<'PY'
import sys
p = sys.argv[1]; t = open(p).read()
open(p, 'w').write(t.replace('>&2; exit 3; }', '>&2; rmdir "$lock" 2>/dev/null; exit 3; }'))
PY
mk R1b 工單-1-測試 一般 '`r1.txt`'
bg R1b 1 8; KP=$BGPID; sleep 4; /bin/kill -TERM $KP; wait $KP 2>/dev/null
bg R1b "" ""; wait $BGPID
echo "  續跑 B：$(grep -o '退出碼 [0-9]*' "$(plan_of R1b)/out.txt" | head -1)｜工單鎖目錄 $([ -d "$(plan_of R1b)/.工單-1-測試.lock" ] && echo 還在 || echo 已不在)｜標記 $(ls -a "$(plan_of R1b)" | grep -c '驗收中') 個"
for i in $(seq 1 60); do head -1 "$(plan_of R1b)/審查-工單-1-測試.md" 2>/dev/null | grep -q '^过' && break; sleep 0.5; done; sleep 1
bg R1b "" ""; wait $BGPID; seals R1b; reviews R1b

echo "===== R2 兄弟目錄的 path 依賴在副本裡讀得到（副本是真倉的兄弟目錄）"
mkdir -p "$HOME/project/T/dep_pkg"; echo dep >"$HOME/project/T/dep_pkg/dep.txt"; echo x >"$REPO/r2.txt"
mk R2 工單-1-測試 一般 '`r2.txt`'; STUB_PROBE=../dep_pkg/dep.txt bg R2 1 1; wait
seals R2; probe R2; echo "  副本目錄：$(ls -d "$HOME"/project/T/.review-* | grep -v '\.' | head -0)$(ls -d "$HOME"/project/T/.review-repo-* | grep -v 'ready\|owner' | xargs -n1 basename | tr '\n' ' ')"

echo "===== R3 副本裡改生成檔、被忽略的檔都抓得到；生成檔被重寫成同樣內容不算改"
mkdir -p "$REPO/lib"; echo gen >"$REPO/lib/x.g.dart"; echo gen >"$REPO/lib/y.g.dart"; echo sec >"$REPO/ign.env"; echo ign.env >>"$REPO/.git/info/exclude"
for f in r3a r3b r3c; do echo x >"$REPO/$f.txt"; mk R$f 工單-1-測試 一般 "\`$f.txt\`"; done
STUB_TAMPER=lib/x.g.dart bg Rr3a 1 1; wait; echo "  改 lib/x.g.dart："; seals Rr3a; reviews Rr3a
STUB_TAMPER=ign.env bg Rr3b 1 1; wait; echo "  改被忽略的 ign.env："; seals Rr3b; reviews Rr3b
STUB_REWRITE=lib/y.g.dart bg Rr3c 1 1; wait; echo "  lib/y.g.dart 原樣重寫："; seals Rr3c; reviews Rr3c

echo "===== R4 真倉路徑的寫法：~/、\$HOME 都數得到；寫副本自己的路徑不算"
for n in a b c; do echo x >"$REPO/r4$n.txt"; mk R4$n 工單-1-測試 一般 "\`r4$n.txt\`"; done
STUB_TOUCH_REAL='cat ~/project/T/repo/x.txt' bg R4a 1 1; wait; echo "  ~/ 寫法："; seals R4a; reviews R4a
STUB_TOUCH_REAL='cat $HOME/project/T/repo/x.txt' bg R4b 1 1; wait; echo "  \$HOME 寫法："; seals R4b; reviews R4b
STUB_TOUCH_REAL=TREE bg R4c 1 1; wait; echo "  只寫副本路徑："; seals R4c; reviews R4c
for n in d e f; do echo x >"$REPO/r4$n.txt"; mk R4$n 工單-1-測試 一般 "\`r4$n.txt\`"; done
STUB_TOUCH_REAL='cat ../repo/x.txt' bg R4d 1 1; wait; echo "  同級相對寫法 ../repo："; seals R4d; reviews R4d
STUB_TOUCH_REAL='cat T/repo/x.txt' bg R4e 1 1; wait; echo "  區/倉寫法 T/repo："; seals R4e; reviews R4e
STUB_TOUCH_REAL=WRITE bg R4f 1 1; wait; echo "  結論裡抄了真倉路徑（write 的內容）："; seals R4f; reviews R4f

echo "===== R5 同大小、同 mtime 的改動：rsync 會漏，封版時本批清單檔逐檔比內容，副本讀到新內容"
echo x >"$REPO/r5.txt"; mk RA 工單-1-測試 一般 '`r5.txt`'; bg RA 1 1; wait; seals RA
python3 -B -c "import os,sys;p=sys.argv[1];s=os.stat(p);d=open(p,'rb').read().replace(b'x',b'z');open(p,'wb').write(d);os.utime(p,ns=(s.st_atime_ns,s.st_mtime_ns))" "$REPO/r5.txt"
mk RB 工單-1-測試 一般 '`r5.txt`'; STUB_PROBE=r5.txt bg RB 1 1; wait
seals RB; probe RB; echo "  活倉 r5.txt：$(shasum "$REPO/r5.txt" | cut -c1-6)"
