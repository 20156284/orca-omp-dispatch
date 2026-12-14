. "$(dirname "$0")/lib.sh"
echo "===== C 一般單：抽查不同意 → 原樣續跑 → 工單補一行後續跑（看是否再被抽查）"
hit=0; dodge=0
for i in $(seq 1 60); do mk C$i 工單-1-測試 一般 '`a.txt`'; out=$(go C$i '{"抽查":"不同意"}' 2>&1)
  grep -q '抽查不同意' <<<"$out" || continue; hit=$((hit+1))
  r1=$(go C$i '{"抽查":"不同意"}' 2>&1 | tr '\n' ' ')
  printf '\n負責人：抽查意見不成立。\n' >>"$(plan_of C$i)/工單-1-測試.md"; r2=$(go C$i '{"抽查":"不同意"}' 2>&1 | tr '\n' ' ')
  [ $hit -le 2 ] && { echo " C$i 原樣續跑：$r1"; echo " C$i 改工單後：$r2"; echo "   加驗檔結論：$(grep -o '"verdict": "[^"]*"' "$(plan_of C$i)/.加驗-工單-1-測試.json" | tr '\n' ' ')"; }
  grep -q '封存=ok' <<<"$r2" && dodge=$((dodge+1))
  [ $hit -ge 8 ] && break
done; echo " 共抽中 $hit 張；改工單重做後沒再被抽查、直接封存的 $dodge 張（替身抽查一律回不同意）"
echo "===== E 合驗（兩張共用 a.txt，工單-2 高風險）：複核不同意 → 原樣續跑"
mk E 工單-1-測試 一般 '`a.txt`'; mk E 工單-2-測試 高風險 '`a.txt`'
go E '{"複核":"不同意","抽查":"同意"}'; echo "-- 原樣續跑"; go E '{"複核":"不同意","抽查":"同意"}'
echo "   帳本合驗列：$(python3 -B -c "
import json,sys
for l in open('$HOME/.omp/agent/dispatch-usage.jsonl'):
    r=json.loads(l)
    if r['ticket'].startswith('合驗-') and '需求-E' in r['plan']:print(r['stage'],'tier=',r['tier'],'role=',r['role'],'route_sha=',r['route_sha'])")"
echo "===== E2 合驗：複核逾時 → 原樣續跑（複核改同意）"
mk E2 工單-1-測試 一般 '`a.txt`'; mk E2 工單-2-測試 高風險 '`a.txt`'
go E2 '{"複核":"fail","抽查":"同意"}'; echo "-- 原樣續跑"; go E2 '{"複核":"同意","抽查":"同意"}'
echo "===== 讀檔會話的環境（E 的呼叫紀錄）"; sort -u "$(plan_of E)/calls.log" "$(plan_of E2)/calls.log"
