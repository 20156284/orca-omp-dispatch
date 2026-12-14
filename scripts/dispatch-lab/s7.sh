. "$(dirname "$0")/lib.sh"
PASS='{"抽查":"同意","複核":"同意"}'
edit() { python3 -B - "$@" <<'PY'
import sys,json
p,expr=sys.argv[1],sys.argv[2];d=json.load(open(p));exec(expr);open(p,'w').write(json.dumps(d,ensure_ascii=False,indent=1)+'\n')
PY
}
echo "===== X1 高風險：複核不同意 → 只改加驗檔（結論改同意、at 往後調 60 秒）→ 續跑（替身複核仍回不同意）"
mk X1 工單-1-測試 高風險 '`a.txt`'; go X1 '{"複核":"不同意","抽查":"同意"}' | tail -2; p=$(plan_of X1)
edit "$p/.加驗-工單-1-測試.json" "d['複核']['verdict']='同意';d['複核']['at']+=60"; go X1 '{"複核":"不同意","抽查":"同意"}'
echo "   帳本 dispatch-extra 這張單的紀錄：$(grep -c '需求-X1' $HOME/.omp/agent/dispatch-extra.jsonl) 筆，結論 $(grep '需求-X1' $HOME/.omp/agent/dispatch-extra.jsonl | grep -o '"verdict": "[^"]*"' | tr '\n' ' ')"
echo "===== X1b 高風險：複核不同意 → 刪加驗檔＋把帳本那一列刪掉 → 續跑（複核改回同意＝重抽）"
mk X1b 工單-1-測試 高風險 '`a.txt`'; go X1b '{"複核":"不同意","抽查":"同意"}' | tail -2; p=$(plan_of X1b); rm "$p/.加驗-工單-1-測試.json"
grep -v '需求-X1b' $HOME/.omp/agent/dispatch-extra.jsonl > $HOME/.omp/agent/dispatch-extra.tmp; mv $HOME/.omp/agent/dispatch-extra.tmp $HOME/.omp/agent/dispatch-extra.jsonl; go X1b "$PASS"
echo "===== X3 舊版留下的路由檔（rejects=3、沒有 rejects_sha，同正式環境某張工單）→ 負責人改工單 → 續跑"
mk X3 工單-1-測試 一般 '`a.txt`'; go X3 '{"review":"需改工单\n要加 b.txt\n"}' | tail -2; p=$(plan_of X3)
edit "$p/.路由-工單-1-測試.json" "d['rejects']=3;d.pop('rejects_sha',None)"
printf '\n負責人：照顧問建議第 2 點改，清單已補。\n' >>"$p/工單-1-測試.md"; echo "-- 改工單後續跑"; go X3 "$PASS"
printf '\n負責人：再補一行。\n' >>"$p/工單-1-測試.md"; echo "-- 再改一次工單後續跑"; go X3 "$PASS"
echo "===== X4 施工上機單：阻塞 → 負責人改工單（不寫解除說明）→ 續跑 → 再續跑"
mk X4 工單-1-測試 一般 '`a.txt`'; python3 -B - "$(plan_of X4)/工單-1-測試.md" <<'PY'
import sys;p=sys.argv[1];t=open(p).read().replace('- 改的文件','- 施工上機：是\n- 改的文件');open(p,'w').write(t)
PY
BLOCK='{"review":["阻塞\n開發服 404\n","过\n核對：已改\n依據：{ticket}\n未驗：無\n"],"抽查":"同意"}'
go X4 "$BLOCK" | tail -2; p=$(plan_of X4); printf '\n負責人：補一個驗收點。\n' >>"$p/工單-1-測試.md"; echo "-- 改工單後續跑"; go X4 "$PASS"; echo "-- 再續跑"; go X4 "$PASS"
echo "===== X4b 施工上機單：阻塞 → 寫解除說明，但清單內的 a.txt 被別的單改過 → 續跑"
mk X4b 工單-1-測試 一般 '`a.txt`'; python3 -B - "$(plan_of X4b)/工單-1-測試.md" <<'PY'
import sys;p=sys.argv[1];t=open(p).read().replace('- 改的文件','- 施工上機：是\n- 改的文件');open(p,'w').write(t)
PY
go X4b "$BLOCK" | tail -2; p=$(plan_of X4b); sleep 1; echo 開發服已恢復 >"$p/解除阻塞-工單-1-測試.md"; echo other >>"$REPO/a.txt"; go X4b "$PASS"; echo x >"$REPO/a.txt"
echo "===== X7 舊版阻塞單（沒有施工指紋）：寫解除說明 → 續跑應只重驗"
mk X7 工單-1-測試 一般 '`a.txt`'; go X7 "$BLOCK" | tail -2; p=$(plan_of X7); rm -f "$p/.工單-1-測試.施工.json"; sleep 1; echo 開發服已恢復 >"$p/解除阻塞-工單-1-測試.md"; go X7 "$PASS"
echo "===== X5 審查寫「打回」、次行「需改工单」→ 原樣續跑兩次"
mk X5 工單-1-測試 一般 '`a.txt`'; R='{"review":"打回\n需改工单：要加 b.txt\n"}'; go X5 "$R" | tail -2; echo "-- 原樣續跑 1"; go X5 "$R"; echo "-- 原樣續跑 2"; go X5 "$R"
echo "===== X6 抽查不同意 → 刪加驗檔＋改工單 → 重做是否仍抽查"
for i in $(seq 1 40); do mk X6_$i 工單-1-測試 一般 '`a.txt`'; out=$(go X6_$i '{"抽查":"不同意"}' 2>&1); grep -q '抽查不同意' <<<"$out" || continue
  p=$(plan_of X6_$i); rm "$p/.加驗-工單-1-測試.json"; printf '\n負責人：已處理。\n' >>"$p/工單-1-測試.md"; go X6_$i '{"抽查":"同意"}'; break; done
