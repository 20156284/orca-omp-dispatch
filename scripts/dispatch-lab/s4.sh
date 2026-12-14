. "$(dirname "$0")/lib.sh"
rj() { python3 -B -c "
import json,sys,hashlib
r=json.load(open(sys.argv[1]));t=hashlib.sha256(open(sys.argv[2],'rb').read()).hexdigest()
print('   路由 rejects=%s rejects_sha%s現在的工單｜工單內打回段 %d 個'%(r.get('rejects'),'＝' if r.get('rejects_sha')==t else '≠',open(sys.argv[2]).read().count('輪打回，只修本單範圍')))" "$1/.路由-工單-1-測試.json" "$1/工單-1-測試.md"; }
REJ='{"review":"打回\n1. a.txt:1 沒改對\n"}'
echo "===== H 一般單：連續打回到三退"; mk H 工單-1-測試 一般 '`a.txt`'; p=$(plan_of H); go H "$REJ"; rj "$p"
echo "-- H1 原樣續跑（仍打回）"; go H "$REJ"; rj "$p"
echo "-- H2 負責人在工單補一行後續跑（仍打回一次，之後過）"; printf '\n負責人補充：改法見顧問建議第 2 點。\n' >>"$p/工單-1-測試.md"
go H '{"review":["打回\n1. a.txt:1 還是不對\n","过\n核對：已改\n依據：{ticket}\n未驗：無\n"],"抽查":"同意"}'; rj "$p"
echo "===== H' 打回一次後中斷（第二輪施工前被殺）再續跑：次數是否保留"
mk H3 工單-1-測試 一般 '`a.txt`'; p=$(plan_of H3)
go H3 '{"review":["打回\n1. 不對\n","阻塞\n環境掛了\n"]}'; rj "$p"
echo "-- 寫解除阻塞後續跑，再打回兩次"; sleep 1; echo 恢復 >"$p/解除阻塞-工單-1-測試.md"; go H3 "$REJ"; rj "$p"
echo "===== H'' 簡單單：首輪與返工的施工模型"; mk HS 工單-1-測試 簡單 '`a.txt`'; go HS '{"review":["打回\n1. 不對\n","过\n核對：已改\n依據：{ticket}\n未驗：無\n"],"抽查":"同意"}' >/dev/null 2>&1; grep 施工 "$(plan_of HS)/calls.log" | cut -d' ' -f1,2
mk HC 工單-1-測試 複雜 '`a.txt`'; go HC '{"抽查":"同意"}' >/dev/null 2>&1; echo "複雜單：$(grep 施工 "$(plan_of HC)/calls.log" | cut -d' ' -f1,2)"
