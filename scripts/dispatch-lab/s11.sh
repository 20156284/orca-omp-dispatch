. "$(dirname "$0")/lib.sh"
# 排隊中的批次始終用送出時的 .腳本 副本：線上換版不影響它；副本被改才擋
queued() { local plan=$(plan_of "$1"); mk "$1" 工單-1-測試 一般 '`a.txt`'
  mkdir -p "$plan/.腳本" "$HOME/.omp/agent/scripts"; cp -p "$ROOT"/scripts/* "$plan/.腳本/"; cp -p "$ROOT"/scripts/* "$HOME/.omp/agent/scripts/"
  (cd "$plan/.腳本" && python3 -B -c "import hashlib,json,os;print(json.dumps({n:hashlib.sha256(open(n,'rb').read()).hexdigest() for n in sorted(os.listdir('.'))}))") >"$plan/腳本版本.json"
  echo '{"pid": 1}' >"$plan/.plan.lock/owner.json"; }
run_copy() { local plan=$(plan_of "$1"); export STUB_CTL=$plan/ctl.json STUB_LOG=$plan/calls.log; printf '{}' >"$STUB_CTL"; : >"$STUB_LOG"
  printf '%s\n' "$plan/工單-1-測試.md" | python3 -B "$plan/.腳本/plan-group.py" "$REPO" 1
  echo "  退出碼 $?｜模型呼叫：$(cut -d' ' -f1 "$STUB_LOG" | tr '\n' ' ')｜開工標記 $([ -e "$plan/.plan.lock/started" ] && echo 有 || echo 無)｜reload 標記 $([ -e "$plan/.plan.lock/reload" ] && echo 有 || echo 無)"; }
echo "===== Q1 排隊中，線上腳本換了新版 → 照用自己的副本開工，不重載"
queued Q1; echo '{"policy":"換過"}' >"$HOME/.omp/agent/scripts/routing.json"; run_copy Q1
echo "===== Q2 排隊中，自己的副本被改 → 擋下"
queued Q2; echo '# 改' >>"$(plan_of Q2)/.腳本/ticket-run.sh"; run_copy Q2
