. "$(dirname "$0")/lib.sh"
echo x >"$REPO/a.txt"
echo "===== K 高風險：複核進行中被 SIGKILL，再續跑"
mk K 工單-1-測試 高風險 '`a.txt`'; p=$(plan_of K); export STUB_CTL=$p/ctl.json STUB_LOG=$p/calls.log
printf '{"複核":"hang"}' >"$STUB_CTL"; : >"$STUB_LOG"
echo "$p/工單-1-測試.md" | python3 -B "$ROOT/scripts/plan-group.py" "$REPO" 1 & pg=$!
for i in $(seq 1 40); do grep -q '^複核' "$STUB_LOG" && break; sleep 0.5; done
kill -9 $pg; for c in $(pgrep -f "$ROOT/bin/omp"; pgrep -f "$ROOT/scripts/omp-stage.py"); do kill -9 $c 2>/dev/null; done; wait 2>/dev/null
echo "  被殺時：加驗檔 $(ls "$p"/.加驗-* 2>/dev/null | wc -l | tr -d ' ') 個；複核報告 $(ls "$p"/複核-* 2>/dev/null | wc -l | tr -d ' ') 個；封存=$(sealed "$p/工單-1-測試.md")；帳本複核列 $(grep -c '"stage": "複核"' $HOME/.omp/agent/dispatch-usage.jsonl | tr -d ' ')（含其他場景）"
echo "-- 續跑（複核不同意）"; go K '{"複核":"不同意"}'; echo "-- 再續跑"; go K '{"複核":"同意"}'
echo "===== M 匯總顯示：複核不同意 → 改工單重做 → 這次主驗打回"
mk M 工單-1-測試 高風險 '`a.txt`'; go M '{"複核":"不同意"}' >/dev/null 2>&1; printf '\n負責人：照複核意見修。\n' >>"$(plan_of M)/工單-1-測試.md"
go M '{"review":"需改工单\n要加 b.txt\n"}' 2>&1 | head -2
cd "$ROOT/scripts" && python3 -B - "$(plan_of M)" <<'PY'
import sys,importlib.util,time
plan=sys.argv[1];sys.argv=['plan-dispatch.py',plan]
spec=importlib.util.spec_from_file_location('pd','plan-dispatch.py');m=importlib.util.module_from_spec(spec);spec.loader.exec_module(m)
m.summary(time.time(),'暫停 · 第 1 波未通過，後續波次暫停')
print(open(plan+'/匯總.md').read().split('## 本需求')[0])
PY
