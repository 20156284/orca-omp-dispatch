. "$(dirname "$0")/lib.sh"
# 驗證單忽略「施工上機」：不整倉獨佔，進並行驗收道；真正的上機施工單照舊獨佔
echo x >"$REPO/a.txt"; echo x >"$REPO/b.txt"
# 殼：包住替身 omp，驗收階段睡 STUB_REVIEW_SLEEP 秒並記「驗區間」
mkdir -p "$ROOT/slow" && cat >"$ROOT/slow/omp" <<'PY'
#!/usr/bin/env python3
import os, re, subprocess, sys, time
a = sys.argv[1:]
real = os.environ['ROOT_BIN'] + '/omp'
if not os.environ.get('STUB_REVIEW_SLEEP') or not a or not a[-1].startswith(('你是审查员', '你是最終獨立審查員')):
    sys.exit(subprocess.call([real, *a]))
name = re.search(r'只核这一张(?:工单|合验单)：(\S+)', a[-1])[1].rsplit('/', 1)[-1]
begin = time.time(); time.sleep(float(os.environ['STUB_REVIEW_SLEEP']))
code = subprocess.call([real, *a])
with open(os.environ['STUB_LOG'], 'a') as out:
    out.write(f'驗區間 {name} {begin:.2f} {time.time():.2f}\n')
sys.exit(code)
PY
chmod +x "$ROOT/slow/omp"; export ROOT_BIN=$ROOT/bin
cat >"$ROOT/iv.py" <<'PY'
import re, sys
from pathlib import Path
home = Path(sys.argv[2]) / 'project/T/_tickets'
def spans(plan):
    rows = {'施工': [], '驗收': []}
    for l in (home / ('需求-' + plan) / 'calls.log').read_text().splitlines():
        m = re.match(r'(區間|驗區間) \S+ ([\d.]+) ([\d.]+)', l)
        if m: rows['施工' if m[1] == '區間' else '驗收'].append((float(m[2]), float(m[3])))
    return {k: (min(b for b, _ in v), max(e for _, e in v)) for k, v in rows.items() if v}
if sys.argv[1] == 'over':
    kind, a, b = sys.argv[3:6]
    x, y = (spans(p)[kind] for p in (a, b))
    print('重疊' if x[0] < y[1] - 0.2 and y[0] < x[1] - 0.2 else '不重疊')
else:
    allp = {p: spans(p) for p in sys.argv[3:]}
    t0 = min(b for s in allp.values() for b, _ in s.values())
    for p, s in allp.items():
        print('  ' + p, ' '.join(f'{k} {b - t0:.0f}-{e - t0:.0f}' for k, (b, e) in s.items()))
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
patch 'review_lanes={"T": 2}'
# vt <需求> <檔>：標了施工上機的驗證單
vt() { local plan=$(plan_of "$1"); mkdir -p "$plan/.plan.lock" && touch "$plan/.plan.lock/flow-v2"
  printf '# 驗證單\n- 倉：`%s`\n- 分級：一般\n- 類型：驗證\n- 施工上機：是\n- 改的文件：\n  - `%s`\n\n## 原始需求\n只驗不改\n\n## 驗收點\n1. 首頁正常\n' "$REPO" "$2" >"$plan/工單-1-測試.md"; }
# dev <需求> <檔>：真正的上機施工單
dev() { mk "$1" 工單-1-測試 一般 "\`$2\`"; python3 -B - "$(plan_of "$1")/工單-1-測試.md" <<'PY'
import sys; p = sys.argv[1]; t = open(p).read(); open(p, 'w').write(t.replace('- 分級：一般\n', '- 分級：一般\n- 施工上機：是\n'))
PY
}
# bg <需求> <施工秒> <驗收秒>
bg() { local p=$(plan_of "$1"); printf '{}' >"$p/ctl.json"; : >"$p/calls.log"
  printf '%s\n' "$p"/工單-*.md | STUB_CTL=$p/ctl.json STUB_LOG=$p/calls.log STUB_BUILD_SLEEP=$2 STUB_REVIEW_SLEEP=$3 PATH=$ROOT/slow:$PATH \
    python3 -B "$ROOT/scripts/plan-group.py" "$REPO" 1 "$p/" >"$p/out.txt" 2>&1 & }
seals() { for n in "$@"; do printf '%s 封存=%s ' "$n" "$(sealed "$(plan_of $n)/工單-1-測試.md")"; done; echo; }

echo "===== A1 預檢：驗證單的「施工上機：是」不生效，提示刪掉"
vt VC a.txt; printf '%s\n' "$(plan_of VC)/工單-1-測試.md" | python3 -B "$ROOT/scripts/plan-group.py" "$REPO" 1 --check 2>&1 | sed 's/^/  /'

run_pair() { vt $1 a.txt; vt $2 b.txt; bg $1 "" 6; sleep 1; bg $2 "" 6; wait
  seals $1 $2; iv show "$HOME" $1 $2; echo "  兩張驗證單的驗收：$(iv over "$HOME" 驗收 $1 $2)"; }
echo "===== A2 開關開（預設）：兩張都標施工上機的驗證單，驗收不互相獨佔（review_lanes=2）"
run_pair VA VB
echo "===== A3 開關關：回到現在的行為，兩張串行"
patch 'verify_ignores_device_build=false'
run_pair VC1 VC2
patch 'verify_ignores_device_build=true'

echo "===== B 真正的上機施工單（非驗證）照舊整倉獨佔：D1、D2 整段不重疊"
dev D1 a.txt; dev D2 b.txt; bg D1 3 4; sleep 1; bg D2 3 4; wait
seals D1 D2; iv show "$HOME" D1 D2
python3 -B - "$HOME" D1 D2 <<'PY'
import re, sys
from pathlib import Path
home = Path(sys.argv[1]) / 'project/T/_tickets'
def whole(plan):
    t = [float(x) for l in (home / ('需求-' + plan) / 'calls.log').read_text().splitlines() if re.match(r'(驗)?區間', l) for x in l.split()[2:4]]
    return min(t), max(t)
a, b = whole(sys.argv[2]), whole(sys.argv[3])
print('  整段（施工到驗收）', '不重疊' if a[1] <= b[0] + 0.2 or b[1] <= a[0] + 0.2 else '重疊')
PY
