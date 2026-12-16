. "$(dirname "$0")/lib.sh"
# 帳本排隊秒數從本輪排隊行起算：續跑的暫停不算進去，並與 plan.run.log 對帳
PASS='{"複核":"同意"}'
PAUSE=${PAUSE:-12}
export CRASH_FLAG=$ROOT/var/crash
# rows <需求>：每筆帳本的排隊秒數，對照「本輪排隊行 → 該階段開工」從日誌量出的秒數
rows() { python3 -B - "$HOME/.omp/agent/dispatch-usage.jsonl" "$(plan_of "$1")" <<'PY'
import json,sys,time
ledger,plan=sys.argv[1:3]
rounds=[time.mktime(time.strptime(l[:19],'%Y-%m-%d %H:%M:%S')) for l in open(plan+'/plan.run.log') if '排隊：等同倉同檔的單做完' in l]
prev=0
for l in open(ledger):
    r=json.loads(l)
    if r['plan']!=plan:continue
    begin=r['at']-r['seconds']
    log=begin-max(prev,max(t for t in rounds if t<=begin+1))
    prev=r['at']
    print(f"  {r['stage']} 帳本排隊 {r['queued']} 秒｜日誌量出 {log:.1f} 秒｜差 {abs(r['queued']-log):.1f} 秒")
PY
}

echo "===== Q1 首次派工、沒有排隊：施工、驗收的排隊秒數都接近 0"
mk Q1 工單-1-測試 一般 '`a.txt`'; go Q1 "$PASS" >/dev/null; rows Q1

echo "===== Q2 施工中斷、暫停 ${PAUSE} 秒後續跑：續跑那筆不含暫停"
mk Q2 工單-1-測試 一般 '`a.txt`'; touch "$CRASH_FLAG"; go Q2 "$PASS" >/dev/null; sleep "$PAUSE"; go Q2 "$PASS" >/dev/null; rows Q2

echo "===== Q3 真排隊：P2 和 P1 同檔，P2 等 P1 的施工"
echo x >"$REPO/a.txt"; mk P1 工單-1-測試 一般 '`a.txt`'; mk P2 工單-1-測試 一般 '`a.txt`'
bg() { local p=$(plan_of $1); printf '{}' >"$p/ctl.json"; : >"$p/calls.log"
  echo "$p/工單-1-測試.md" | STUB_CTL=$p/ctl.json STUB_LOG=$p/calls.log STUB_BUILD_SLEEP=$2 python3 -B "$ROOT/scripts/plan-group.py" "$REPO" 1 "$p/" >/dev/null 2>&1 & }
bg P1 6; for i in $(seq 1 40); do grep -q '^施工' "$(plan_of P1)/calls.log" 2>/dev/null && break; sleep 0.5; done; bg P2 1; wait
echo "  P2："; rows P2

echo "===== Q4 開關 queue_from_round 關掉：續跑回到舊算法（含暫停）"
python3 -B - "$ROOT/scripts/routing.json" <<'PY'
import json,sys;p=sys.argv[1];d=json.load(open(p));d['queue_from_round']=False;json.dump(d,open(p,'w'),ensure_ascii=False,indent=2)
PY
mk Q4 工單-1-測試 一般 '`a.txt`'; touch "$CRASH_FLAG"; go Q4 "$PASS" >/dev/null; sleep "$PAUSE"; go Q4 "$PASS" >/dev/null; rows Q4
