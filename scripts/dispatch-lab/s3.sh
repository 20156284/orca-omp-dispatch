. "$(dirname "$0")/lib.sh"
BLOCK='{"review":["阻塞\n開發服 404\n","过\n核對：已改\n依據：{ticket}\n未驗：無\n"],"抽查":"同意","複核":"同意"}'
PASS='{"抽查":"同意","複核":"同意"}'
echo "===== G 一般單（清單可解析）：阻塞"; mk G 工單-1-測試 一般 '`a.txt`'; go G "$BLOCK"; p=$(plan_of G)
echo "-- G1 原樣續跑"; go G "$PASS"
echo "-- G2 說明檔是空的"; : >"$p/解除阻塞-工單-1-測試.md"; go G "$PASS"
echo "-- G3 說明檔名少了「工單-1-」"; rm "$p/解除阻塞-工單-1-測試.md"; echo 開發服已恢復 >"$p/解除阻塞-測試.md"; go G "$PASS"; rm "$p/解除阻塞-測試.md"
echo "-- G4 說明檔比審查舊（mtime 往前調）"; echo 開發服已恢復 >"$p/解除阻塞-工單-1-測試.md"; touch -t 202612140101 "$p/解除阻塞-工單-1-測試.md"; go G "$PASS"
echo "-- G5 說明檔正確（非空、比審查新）但審查員再判阻塞"; sleep 1; echo 開發服已恢復 >"$p/解除阻塞-工單-1-測試.md"; go G '{"review":"阻塞\n還是 404\n"}'
echo "-- G6 不動說明檔再續跑"; go G "$PASS"
echo "-- G7 只 touch 說明檔再續跑"; sleep 1; touch "$p/解除阻塞-工單-1-測試.md"; go G "$PASS"
echo "===== G' 清單解析不了（第二行是自由文字，同正式環境某張工單）：阻塞 → 寫說明 → 續跑"
mk GX 工單-1-測試 一般 '`a.txt`' '三語文案檔（按倉內現有 `x.y` 所在的 locale 檔）'; go GX "$BLOCK"; sleep 1; echo 開發服已恢復 >"$(plan_of GX)/解除阻塞-工單-1-測試.md"; echo "-- 寫說明後續跑"; go GX "$PASS"
echo "===== G'' 施工上機單：阻塞 → 寫說明 → 續跑"
mk GD 工單-1-測試 一般 '`a.txt`'; python3 -B - "$(plan_of GD)/工單-1-測試.md" <<'PY'
import sys;p=sys.argv[1];t=open(p).read().replace('- 改的文件','- 施工上機：是\n- 改的文件');open(p,'w').write(t)
PY
go GD "$BLOCK"; sleep 1; echo 開發服已恢復 >"$(plan_of GD)/解除阻塞-工單-1-測試.md"; echo "-- 寫說明後續跑"; go GD "$PASS"
echo "===== N 需改工单"; mk N 工單-1-測試 一般 '`a.txt`'; go N '{"review":"需改工单\n要加 b.txt\n"}'; echo "-- 原樣續跑"; go N "$PASS"
echo "-- 清單補一個檔後續跑"; python3 -B - "$(plan_of N)/工單-1-測試.md" <<'PY'
import sys;p=sys.argv[1];t=open(p).read().replace('  - `a.txt`\n','  - `a.txt`\n  - `b.txt`\n');open(p,'w').write(t)
PY
echo y >"$REPO/b.txt"; go N "$PASS"
echo "===== N' 需改工單寫成「打回」後面才說要改清單（模型沒照新首行）"; mk N2 工單-1-測試 一般 '`a.txt`'; go N2 '{"review":"打回\n需改工单：要加 b.txt，工人被守衛擋下\n"}' 2>&1 | tail -3
