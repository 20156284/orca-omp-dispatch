. "$(dirname "$0")/lib.sh"
SRC=$LAB_SRC
PASS='{"抽查":"同意","複核":"同意"}'
reset() { rm -rf "$REPO/lib/l10n" "$REPO/lib/login" "$REPO/other" "$REPO/bulk" "$REPO"/lib/*.js "$REPO"/*.txt; cp -p "$SRC/README.md" "$REPO/README.md"; }
show() { local p=$(plan_of "$1"); [ -f "$p/.路由-工單-1-測試.json" ] || { echo '   沒有路由檔（派工前被擋）'; return; }; python3 -B -c "
import json,sys,os
r=json.load(open(sys.argv[1]));d=sys.argv[2]
print('   分級 %s｜升級 %s｜送驗.diff %s 位元組｜複核 %s'%(r['tier'],[(u['to'],u['why'][0]) for u in r['upgraded']] or '無',os.path.getsize(d) if os.path.exists(d) else '無檔',r['review2']))" "$p/.路由-工單-1-測試.json" "$p/證據/工單-1-測試/送驗.diff"; }
run() { go "$1" "$PASS" 2>&1 | grep -v '^  模型' | cut -c1-200; show "$1"; }
echo "===== R1 一般：新增未追蹤多語檔（含 login、permission）＋改已追蹤 README（無敏感詞）"; reset; mkdir -p "$REPO/lib/l10n"; printf 'export default {login_tip:"login",permission_x:"權限"}\n' >"$REPO/lib/l10n/messages_en.js"; echo "plain line" >>"$REPO/README.md"
mk R1 工單-1-測試 一般 '`lib/l10n/messages_en.js`' '`README.md`'; run R1
echo "===== R2 一般：未追蹤新檔含 token"; reset; echo 'const token = readToken()' >"$REPO/lib/new_feature.js"; mk R2 工單-1-測試 一般 '`lib/new_feature.js`'; run R2
echo "===== R3a 一般：新檔只有 const payload = {a:1}"; reset; echo 'const payload = {a:1}' >"$REPO/lib/api.js"; mk R3a 工單-1-測試 一般 '`lib/api.js`'; run R3a
echo "===== R3b 一般：README 加一行 Thanks to the authors"; reset; echo "Thanks to the authors" >>"$REPO/README.md"; mk R3b 工單-1-測試 一般 '`README.md`'; run R3b
echo "===== R3c 一般：檔名在 lib/login/ 下，內容只改顏色"; reset; mkdir -p "$REPO/lib/login"; echo 'const color = "#fff"' >"$REPO/lib/login/button_style.js"; mk R3c 工單-1-測試 一般 '`lib/login/button_style.js`'; run R3c
echo "===== R4 一般、清單解析不了：本單只改 a.txt；倉內另有別人的未追蹤檔含 password"; reset; echo x >"$REPO/a.txt"; mkdir -p "$REPO/other"; echo 'const password = 1' >"$REPO/other/someone_else.js"
mk R4 工單-1-測試 一般 '`a.txt`' '其餘照現有 locale 檔'; run R4
echo "===== R5 一般：清單內未追蹤檔是 GBK 編碼"; reset; printf '\xb5\xc7\xc2\xbc\xb0\xb4\xc5\xa5\n' >"$REPO/lib/gbk.js"; mk R5 工單-1-測試 一般 '`lib/gbk.js`'; run R5; echo "-- 原樣續跑"; run R5
echo "===== R6 一般：倉不是 git 倉（GIT_CEILING_DIRECTORIES 模擬）"; reset; echo x >"$REPO/a.txt"; mk R6 工單-1-測試 一般 '`a.txt`'
( export GIT_CEILING_DIRECTORIES=$HOME/project/T; mv "$REPO/.git" "$REPO/.git.off"; run R6; mv "$REPO/.git.off" "$REPO/.git" )
echo "===== R7 一般、清單解析不了：倉內有 3000 個未追蹤小檔"; reset; echo x >"$REPO/a.txt"; mkdir -p "$REPO/bulk"; for i in $(seq 1 3000); do echo "line $i" >"$REPO/bulk/f$i.txt"; done
mk R7 工單-1-測試 一般 '`a.txt`' '其餘照現有檔'; s=$(date +%s); run R7; echo "   整輪耗時 $(( $(date +%s)-s )) 秒（同流程其他案例約 1 秒）"
echo "===== R8 一般：只刪掉含 permission 檢查的一行（已追蹤檔）"; reset
printf 'if (!hasPermission) return\n' >"$REPO/a.txt"
git -C "$REPO" add a.txt
: >"$REPO/a.txt"
mk R8 工單-1-測試 一般 '`a.txt`'
run R8
