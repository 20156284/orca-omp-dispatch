. "$(dirname "$0")/lib.sh"
# 在 Orca 對話派工時：節點進度寫進事項、每個工人開一個即時查看終端；orca 失敗不影響派工
chmod +x "$ROOT/bin/orca"
export ORCA_AGENT_SESSION_ID=stub-chat
echo "===== O1 一般單打回一次後通過：事項逐節點留言、每個階段開一個終端"
mk O1 工單-1-測試 一般 '`a.txt`'; export ORCA_LOG=$(plan_of O1)/orca.log STUB_ITEM_PLAN=需求-O1; : >"$ORCA_LOG"
go O1 '{"review":["打回\n1. 判斷錯\n打回類型：邏輯\n","过\n- 驗收點 1｜通過｜{ticket}\n"]}' | tail -1
echo "  事項編號檔：$(cat "$(plan_of O1)/.orca-事項")"
grep -E '^bot item (list|comment)' "$ORCA_LOG" | sed -E 's/^bot item comment 7 --text /  留言：/; s/^bot item list.*/  查事項/'
grep '^terminal create' "$ORCA_LOG" | sed -E 's/.*--title (.*) --command .*/  開終端：\1/'
echo "  關終端 $(grep -c '^terminal close --terminal term_stub --tab' "$ORCA_LOG") 次（等結束 $(grep -c '^terminal wait' "$ORCA_LOG") 次）"
echo "===== O2 原對話沒有對應事項 → 不留言、只查一次；終端照開"
mk O2 工單-1-測試 一般 '`a.txt`'; export ORCA_LOG=$(plan_of O2)/orca.log STUB_ITEM_PLAN=別的需求; : >"$ORCA_LOG"
go O2 '{}' | tail -1; echo "  查事項 $(grep -c '^bot item list' "$ORCA_LOG") 次｜留言 $(grep -c '^bot item comment' "$ORCA_LOG") 則｜開終端 $(grep -c '^terminal create' "$ORCA_LOG") 個"
echo "===== O3 orca 全部失敗 → 派工照常通過"
mk O3 工單-1-測試 一般 '`a.txt`'; export ORCA_LOG=$(plan_of O3)/orca.log ORCA_STUB_FAIL=1; : >"$ORCA_LOG"
go O3 '{}' | tail -2; unset ORCA_STUB_FAIL
for m in null itemsnone; do
  echo "===== O6-$m orca 回了合法 JSON 但結構不對（$m）→ 派工照常通過"
  mk O6$m 工單-1-測試 一般 '`a.txt`'; export ORCA_LOG=$(plan_of O6$m)/orca.log ORCA_STUB_MODE=$m; : >"$ORCA_LOG"
  go O6$m '{}' | tail -2; unset ORCA_STUB_MODE
done
echo "===== O4 不在 Orca 對話 → 不呼叫 orca"
unset ORCA_AGENT_SESSION_ID; mk O4 工單-1-測試 一般 '`a.txt`'; export ORCA_LOG=$(plan_of O4)/orca.log; : >"$ORCA_LOG"
go O4 '{}' | tail -1; echo "  orca 呼叫 $(wc -l <"$ORCA_LOG" | tr -d ' ') 次"
echo "===== O5 查看器：讀 O1 最後一個驗收會話，工人已結束 → 印出後自行退出"
sid=$(grep '驗收' "$(plan_of O1)/用量.md" | tail -1 | grep -o '會話 [0-9a-f-]*' | cut -d' ' -f2)
(cd "$ROOT/scripts" && timeout 30 python3 -B omp-stage.py view "$sid" 999999) | sed 's/^[0-9:]* /  /'
