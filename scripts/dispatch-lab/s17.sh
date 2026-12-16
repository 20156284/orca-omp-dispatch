. "$(dirname "$0")/lib.sh"
# 檔案預約按單張：同波四張單、其中 b.txt 被另一個需求抱著
for f in a b c d e; do echo x >"$REPO/$f.txt"; done
patch() { python3 -B - "$ROOT/scripts/routing.json" "$@" <<'PY'
import json, sys
p = sys.argv[1]; r = json.load(open(p))
for kv in sys.argv[2:]:
    k, v = kv.split('=', 1); r[k] = json.loads(v)
json.dump(r, open(p, 'w'))
PY
}
# bg <需求> <施工秒>：該需求目錄下的全部工單一起交給 plan-group
bg() { local p=$(plan_of "$1") ctl=${3-}; [ -n "$ctl" ] || ctl='{}'; printf '%s' "$ctl" >"$p/ctl.json"; rm -f "$p"/ctl.json.*.n; : >"$p/calls.log"
  printf '%s\n' "$p"/工單-*.md | STUB_CTL=$p/ctl.json STUB_LOG=$p/calls.log STUB_BUILD_SLEEP=$2 \
    python3 -B "$ROOT/scripts/plan-group.py" "$REPO" 1 "$p/" >"$p/out.txt" 2>&1 & BGPID=$!; }
# 時間線：施工起訖、封存、排隊，相對第一個需求開跑的秒數
show() { python3 -B - "$HOME/project/T/_tickets" "$T0" "$@" <<'PY'
import re, sys, time
from pathlib import Path
home, t0 = Path(sys.argv[1]), float(sys.argv[2])
def at(l): return time.mktime(time.strptime(l[:19], '%Y-%m-%d %H:%M:%S')) - t0
for plan in sys.argv[3:]:
    print('  [' + plan + ']')
    for l in (home / ('需求-' + plan) / 'plan.run.log').read_text().splitlines():
        m = re.search(r'第 \d+ 波 (施工 \S+|即時排入驗收 \S+|開始驗收 \S+|通過並封存 \S+|排隊：等檔案 .*)$', l)
        if m and not m[1].startswith('排隊：等同倉'): print(f'    {at(l):5.0f}s {m[1]}')
PY
}
# 同檔並寫檢查：列出同一個檔的施工區間是否有重疊
overlap() { python3 -B - "$HOME/project/T/_tickets" "$@" <<'PY'
import re, sys
from pathlib import Path
home = Path(sys.argv[1])
spans = []
for spec in sys.argv[2:]:
    plan, name = spec.split(':')
    for l in (home / ('需求-' + plan) / 'calls.log').read_text().splitlines():
        m = re.match(r'區間 (\S+) ([\d.]+) ([\d.]+)', l)
        if m and m[1].startswith(name): spans.append((spec, float(m[2]), float(m[3])))
bad = [(a[0], b[0]) for i, a in enumerate(spans) for b in spans[i + 1:] if a[1] < b[2] and b[1] < a[2]]
print('  同檔並寫：' + str(len(bad)) + ' 次' + (' ' + str(bad) if bad else ''), '｜施工順序', ' → '.join(s[0] for s in sorted(spans, key=lambda s: s[1])))
PY
}
seals() { for n in "$@"; do for t in "$(plan_of $n)"/工單-*.md; do printf '%s/%s=%s ' "$n" "$(basename "$t" .md | sed 's/-測試//')" "$(sealed "$t")"; done; done; echo; }

scenario() { local tag=$1
  mk Q$tag 工單-1-測試 一般 '`b.txt`'
  for n in 1 2 3 4; do mk M$tag 工單-$n-測試 一般 "\`$(echo a b c d | cut -d' ' -f$n).txt\`"; done
  mk R$tag 工單-1-測試 一般 '`e.txt`'; mk Z$tag 工單-1-測試 一般 '`b.txt`'
  T0=$(date +%s); bg Q$tag 12; sleep 1; bg M$tag 3; sleep 3; bg R$tag 2; sleep 1; bg Z$tag 2; wait
  seals Q$tag M$tag R$tag Z$tag
  show Q$tag M$tag R$tag Z$tag
  overlap Q$tag:工單-1 M$tag:工單-2 Z$tag:工單-1
  echo "  M 組 b.txt 以外三張開工：$(grep -c '^區間' "$(plan_of M$tag)/calls.log") 筆施工區間"
}
echo "===== W1 reserve_per_ticket 開（預設）：Q 抱著 b.txt 12 秒；M 組四張同波（a b c d），後到的 R（e）、再後到的 Z（b）"
scenario on
echo "===== W2 reserve_per_ticket 關：整組一次拿齊，M 的四張全等 Q"
patch 'reserve_per_ticket=false'
scenario off
echo "===== W3 交叉要檔不死鎖：A 組（t1 要 a b、t2 要 c）、B 組（u1 要 b c、u2 要 a）幾乎同時開跑"
patch 'reserve_per_ticket=true'
mk W3a 工單-1-測試 一般 '`a.txt`' '`b.txt`'; mk W3a 工單-2-測試 一般 '`c.txt`'
mk W3b 工單-1-測試 一般 '`b.txt`' '`c.txt`'; mk W3b 工單-2-測試 一般 '`a.txt`'
T0=$(date +%s); bg W3a 3; sleep 0.5; bg W3b 3; wait
seals W3a W3b; show W3a W3b
overlap W3a:工單-1 W3b:工單-2; overlap W3a:工單-1 W3b:工單-1; overlap W3a:工單-2 W3b:工單-1
echo "===== W4 停下的單立刻放檔：兩個需求交叉要檔（A：工單-1 要 a、工單-2 要 b；B：工單-1 要 b、工單-2 要 a），兩邊的工單-1 都被判阻塞"
BLOCK='{"review":["阻塞\n外部條件不足\n","过\n- 驗收點 1｜通過｜{ticket}\n"]}'
for f in a4 b4; do echo x >"$REPO/$f.txt"; done
for i in 1 2 3 4; do
  A=W4a$i; B=W4b$i
  mk $A 工單-1-測試 一般 '`a4.txt`'; mk $A 工單-2-測試 一般 '`b4.txt`'
  mk $B 工單-1-測試 一般 '`b4.txt`'; mk $B 工單-2-測試 一般 '`a4.txt`'
  T0=$(date +%s); bg $A 2 "$BLOCK"; PA=$BGPID; bg $B 2 "$BLOCK"; PB=$BGPID
  for s in $(seq 1 90); do kill -0 $PA 2>/dev/null || kill -0 $PB 2>/dev/null || break; sleep 1; done
  if kill -0 $PA 2>/dev/null || kill -0 $PB 2>/dev/null; then echo "  逾時仍未結束（互等）"; kill $PA $PB; fi
  wait
  # 兩邊都有單在排隊，才算交叉要檔成形；沒成形就換一組再試
  [ "$(grep -c '排隊：等檔案' "$(plan_of $A)/plan.run.log")" -gt 0 ] && [ "$(grep -c '排隊：等檔案' "$(plan_of $B)/plan.run.log")" -gt 0 ] && break
done
echo "  第 $i 次嘗試，耗時 $(( $(date +%s) - T0 )) 秒（兩邊都結束）"
seals $A $B; show $A $B
overlap $A:工單-1 $B:工單-2; overlap $A:工單-2 $B:工單-1
