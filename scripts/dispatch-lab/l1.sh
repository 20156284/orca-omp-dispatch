# 新線回歸：影子倉與槽位、同檔依序、編譯閘、獨立驗收、腳本提交與合併、原倉人工改動保護、中斷恢復、上機證據、Orca 回報與預檢、
# 高風險複核、沿用已通過的驗收點、依賴檔改動、入口導流與歸檔、接管舊需求。不連模型，只動隔離目錄。
LAB=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
S=$LAB/..
ROOT=${LAB_RUN:-$HOME/.omp/run/dispatch-lab}/line
guard=$HOME/.omp/agent/extensions/will-hooks/scripts/git-hooks/reference-transaction
rm -rf "$ROOT" && mkdir -p "$ROOT/home/.omp/agent/skill-sets/react/dummy" "$ROOT/home/.omp/agent/skill-sets/flutter/dummy" "$ROOT/var"
export HOME=$ROOT/home PATH=$LAB/lbin:$PATH PYTHONDONTWRITEBYTECODE=1 TMPDIR=$ROOT/var LINE_LAB=1
unset ORCA_AGENT_SESSION_ID ORCA_CLI_COMMAND
# 这台机上有 AI 分支守卫就照正式环境装上：负责程序由 Bot 起，没有动分支的口令
if [ -x "$guard" ]; then
  printf '[hook "ai-branch-guard"]\n\tcommand = %s\n\tevent = reference-transaction\n' "$guard" >"$HOME/.gitconfig"; export WILL_GIT_GRANT=none
fi
# 測試用一份固定的工作區名單，不依賴執行者自己的設定或產品預設。
mkdir -p "$ROOT/scripts" || exit 2
cp -p "$S"/*.py "$S"/*.sh "$S"/*.json "$S"/*.yml "$ROOT/scripts/" || exit 2
cp -R "$S/mobile-check" "$ROOT/scripts/" || exit 2
S=$ROOT/scripts
jq '.line=["sample"] | .dart_mcp_required=["sample"]' "$S/routing.json" >"$S/fixture.json" && mv "$S/fixture.json" "$S/routing.json" || exit 2
STUB_LOG=$ROOT/calls.log ORCA_LOG=$ROOT/orca.log
REPO=$HOME/project/T/repo
FAIL=0

# 新的原倉：a.txt 五行，b、c、d 各一行，有一個自己的提交；fresh flutter 另加一個最小的 Flutter 骨架（c.dart 引用 b.dart）；
# fresh flutter device 再加包名和替身模擬器池，腳本才會替單領模擬器
fresh() { rm -rf "$HOME/project/T" && mkdir -p "$REPO" && printf 'a1\na2\na3\na4\na5\n' >"$REPO/a.txt"
  for f in b c d; do echo "${f}1" >"$REPO/$f.txt"; done
  if [ "${1-}" = flutter ]; then
    mkdir "$REPO/lib" && printf 'name: lab\nflutter: {}\n' >"$REPO/pubspec.yaml" && printf '.dart_tool/\npubspec.lock\n' >"$REPO/.gitignore"
    printf 'int a() => 1;\n' >"$REPO/lib/a.dart"; printf 'int b() => 1;\n' >"$REPO/lib/b.dart"; echo '# lock' >"$REPO/pubspec.lock"
    printf "import 'package:lab/b.dart';\nint c() => b();\n" >"$REPO/lib/c.dart"
  fi
  if [ "${2-}" = device ]; then
    mkdir -p "$REPO/android" "$HOME/project/T/scripts" "$HOME/.config/safe-api/aliases" && echo applicationId=lab.app >"$REPO/android/key.properties"
    echo 'console.log(process.argv[2] === "claim" ? "emulator-5710" : "")' >"$HOME/project/T/scripts/emu-pool.mjs"
  fi
  (cd "$REPO" && git init -q && git add -A && git -c user.name=lab -c user.email=lab@x commit -qm init)
  : >"$STUB_LOG"; : >"$ORCA_LOG"; HEAD0=$(git -C "$REPO" rev-parse HEAD); }
# 全部做完的需求會被移到 _archive：在那邊就回那邊的路徑
plan_of() { local p=$HOME/project/T/_tickets/需求-$1; [ -d "$p" ] || [ ! -d "$HOME/project/T/_archive/需求-$1" ] || p=$HOME/project/T/_archive/需求-$1; echo "$p"; }
# mk <需求> <單號> <波次> <檔…>；不給檔就是驗證單；EXTRA 是多加的表頭，POINT 是多加的第二條驗收點，TIER 是分級（不給是一般）
mk() { local plan=$(plan_of "$1") n=$2 wave=$3; shift 3; mkdir -p "$plan"
  { printf '# 測試單\n- 倉：`%s`\n- 分級：%s\n- 波次：%s\n' "$REPO" "${TIER:-一般}" "$wave"; [ -z "${EXTRA-}" ] || printf '%s\n' "$EXTRA"
    if [ $# = 0 ]; then printf -- '- 類型：%s\n' "${KIND:-驗證}"; else printf -- '- 改的文件：\n'; for f in "$@"; do printf '  - `%s`\n' "$f"; done; fi
    printf '\n## 原始需求\n照清單修改\n\n## 驗收點\n1. 清單內的檔案已照需求修改\n'; [ -z "${POINT-}" ] || printf '2. %s\n' "$POINT"; } >"$plan/工單-$n-測試.md"; }
ctl() { local plan=$(plan_of "$1"); rm -f "$plan"/ctl.json.*.n; printf '%s' "$2" >"$plan/ctl.json"; }
go() { local plan=$(plan_of "$1"); python3 -B "$S/line.py" run "$plan" >>"$plan/out.txt" 2>&1; }
# bg_go <需求>：背景跑，程序號記在 OWNER
bg_go() { local plan=$(plan_of "$1"); python3 -B "$S/line.py" run "$plan" >>"$plan/out.txt" 2>&1 & OWNER=$!; }
settle() { python3 -B -c "import sys; sys.path.insert(0, sys.argv[1]); from shadow import Shadow; print('  對齊，擋住：', Shadow(sys.argv[2]).ensure())" "$S" "$REPO"; }
# seen <字樣>：等替身日誌出現這段字，最多 20 秒
seen() { for _ in $(seq 1 200); do grep -q -- "$1" "$STUB_LOG" && return 0; sleep 0.1; done; return 1; }
gone() { for _ in $(seq 1 100); do kill -0 "$1" 2>/dev/null || return 0; sleep 0.1; done; return 1; }
# at <需求/單> <種類> <start|end>：替身第一次這個動作的時間
at() { awk -v k="需求-$1" -v s="$2" -v w="$3" '$2==k && $3==s && $4==w {print $1; exit}' "$STUB_LOG"; }
pid_of() { awk -v k="需求-$1" -v w="$2" '$2==k && $4==w {sub("pid=","",$NF); print $NF; exit}' "$STUB_LOG"; }
# calls <需求/單號> <種類>：替身被叫了幾次
calls() { awk -v k="需求-${1%/*}/工單-${1#*/}-測試" -v s="$2" '$2==k && $3==s && $4=="start"' "$STUB_LOG" | wc -l | tr -d ' '; }
# ev <需求> <單號> <事件>：這張單這個事件的時間，沒有就空
ev() { [ -s "$(plan_of "$1")/事件.jsonl" ] || return 0; jq -r --arg t "工單-$2-測試" --arg e "$3" 'select(.ticket==$t and .e==$e) | .at' "$(plan_of "$1")/事件.jsonl" | head -1; }
# marked <需求/單號> <種類> <記號>：這次呼叫的提示詞裡帶了那段話
marked() { awk -v k="需求-${1%/*}/工單-${1#*/}-測試" -v s="$2" -v w="$3" '$2==k && $3==s && $4==w {f=1} END{exit !f}' "$STUB_LOG"; }
# finished <需求> [結果]：等這條需求寫下收尾（可指定「全部完成」或「暫停」），最多 30 秒；全部完成的等到歸檔做完
finished() { for _ in $(seq 1 300); do tail -1 "$(plan_of "$1")/事件.jsonl" 2>/dev/null | grep -q "\"e\": \"finished\", \"outcome\": \"${2-}" \
  && { [ "${2-}" != 全部完成 ] || [ -d "$HOME/project/T/_archive/需求-$1" ]; } && return 0; sleep 0.1; done; return 1; }
# said <字樣>：等替身 orca 的紀錄出現這段字，最多 15 秒
said() { for _ in $(seq 1 150); do grep -q -- "$1" "$ORCA_LOG" && return 0; sleep 0.1; done; return 1; }
owner_of() { cat "$(plan_of "$1")/.line.lock"; }
events() { jq -r --arg t "工單-$2-測試" 'select(.ticket==$t) | .e' "$(plan_of "$1")/事件.jsonl" | grep -v '^stage' | tr '\n' ' '; }
modes() { jq -r 'select(.e=="stage") | .mode' "$(plan_of "$1")/事件.jsonl" | tr '\n' ' '; }
why() { jq -r 'select(.e=="stopped") | .why' "$(plan_of "$1")/事件.jsonl" | tail -1; }
before() { python3 -c 'import sys; sys.exit(not float(sys.argv[1]) < float(sys.argv[2]))' "$1" "$2" 2>/dev/null; }
ok() { if eval "$2"; then echo "  ✓ $1"; else echo "  ✗ $1"; FAIL=1; fi; }
untouched() { [ "$(git -C "$REPO" rev-parse HEAD)" = "$HEAD0" ] && [ "$(git -C "$REPO" rev-list --count HEAD)" = 1 ]; }
one='"edits":[["a.txt","a1","a1-單1"]]'

echo "===== L1 不同檔並行、同檔依序；每張單過獨立驗收才合併；原倉只多未提交的改動"
fresh; mk L1 1 1 a.txt; mk L1 2 1 b.txt; mk L1 3 1 a.txt
ctl L1 '{"工單-1-測試":{'"$one"',"sleep":2},"工單-2-測試":{"edits":[["b.txt","","b2\n"]],"sleep":2},"工單-3-測試":{"edits":[["a.txt","a5","a5-單3"]],"sleep":1}}'
began=$(date +%s); go L1; code=$?
ok "退出碼 0，用時 $(($(date +%s) - began)) 秒" '[ $code = 0 ]'
ok "單 1、單 2 同時在做" 'before "$(at L1/工單-2-測試 施工 start)" "$(at L1/工單-1-測試 施工 end)" && before "$(at L1/工單-1-測試 施工 start)" "$(at L1/工單-2-測試 施工 end)"'
ok "單 3 等單 1 合併後才開工" 'before "$(ev L1 1 merged)" "$(at L1/工單-3-測試 施工 start)"'
ok "每張單驗收一次，合併在驗收之後" '[ "$(calls L1/1 驗收)$(calls L1/2 驗收)$(calls L1/3 驗收)" = 111 ] && before "$(at L1/工單-1-測試 驗收 end)" "$(ev L1 1 merged)"'
ok "原倉拿到三張單的改動" '[ "$(cat "$REPO/a.txt")" = "$(printf "a1-單1\na2\na3\na4\na5-單3")" ] && [ "$(cat "$REPO/b.txt")" = "$(printf "b1\nb2")" ]'
ok "原倉沒有新提交，改動留在工作樹：$(git -C "$REPO" status --short | tr '\n' ' ')" 'untouched && [ "$(git -C "$REPO" status --short | wc -l | tr -d " ")" = 2 ]'
ok "OMP 事件有存且標了階段，逐字增量和整段重複的沒存" 'grep -q "tool_execution_end.*\"stage\": \"施工\"" "$(plan_of L1)/事件/工單-1-測試.jsonl" && grep -q "\"stage\": \"驗收\"" "$(plan_of L1)/事件/工單-1-測試.jsonl" && ! grep -q "message_update\|不該被存下來" "$(plan_of L1)/事件/工單-1-測試.jsonl"'
ok "回執、審查、送驗 diff、用量、路由檔都在" '[ "$(ls "$(plan_of L1)"/回執-*.md "$(plan_of L1)"/審查-*.md "$(plan_of L1)"/證據/*/送驗.diff "$(plan_of L1)"/.路由-*.json | wc -l | tr -d " ")" = 12 ] && [ "$(grep -c "施工\|驗收" "$(plan_of L1)/用量.md")" = 6 ]'
echo "  單 1 事件：$(events L1 1)"

echo "===== L2 施工期間人工改別的檔、改同一個檔的別處：都保留"
fresh; mk L2 1 1 a.txt; echo c-人工 >>"$REPO/c.txt"
ctl L2 '{"工單-1-測試":{'"$one"',"sleep":2}}'
bg_go L2; seen "需求-L2/工單-1-測試 施工 start"
printf 'a1\na2\na3\na4\na5-人工\n' >"$REPO/a.txt"; echo d-人工 >>"$REPO/d.txt"; wait $OWNER
ok "同一個檔兩邊的改動都在" '[ "$(cat "$REPO/a.txt")" = "$(printf "a1-單1\na2\na3\na4\na5-人工")" ]'
ok "開工前、施工中改的別的檔都在" 'grep -q c-人工 "$REPO/c.txt" && grep -q d-人工 "$REPO/d.txt"'
ok "事件記了寫回" '[ -n "$(ev L2 1 applied)" ] && untouched'
applied=$(jq -r 'select(.e=="applied") | .commit' "$(plan_of L2)/事件.jsonl")
ok "人工改同檔別處：合併後重驗，實際寫回版本等於最後通過版本" '[ "$(calls L2/1 重驗)" = 1 ] && [ "$applied" = "$(jq -r "select(.e==\"passed\") | .commit" "$(plan_of L2)/事件.jsonl" | tail -1)" ] && [ "$applied" = "$(git --git-dir "$HOME/project/T/.shadow/repo.git" rev-parse real)" ]'

echo "===== L3 人工和工單改到同一行：不覆蓋人工改動，記下擋住的檔；人工放棄那一行後自動寫回"
fresh; mk L3 1 1 a.txt
ctl L3 '{"工單-1-測試":{'"$one"',"sleep":2}}'
bg_go L3; seen "需求-L3/工單-1-測試 施工 start"
printf 'a1-人工\na2\na3\na4\na5\n' >"$REPO/a.txt"; wait $OWNER; code=$?
ok "原倉仍是人工的版本" '[ "$(head -1 "$REPO/a.txt")" = a1-人工 ]'
ok "事件記了擋住的檔：$(jq -c 'select(.e=="held") | .files' "$(plan_of L3)/事件.jsonl")" '[ -n "$(ev L3 1 held)" ]'
ok "寫回阻塞不算完成、不撤單歸檔" '[ "$code" = 1 ] && [ -d "$HOME/project/T/_tickets/需求-L3" ] && [ -z "$(ev L3 1 applied)" ] && grep -q "寫回阻塞" "$(plan_of L3)/匯總.md"'
go L3; code=$?
ok "衝突仍在，續跑不交給工人覆蓋人工改動" '[ "$code" = 1 ] && [ "$(head -1 "$REPO/a.txt")" = a1-人工 ] && [ "$(calls L3/1 解衝突)" = 0 ]'
printf 'a1\na2\na3\na4\na5\n' >"$REPO/a.txt"; go L3; code=$?
ok "人工放棄後，續跑只寫回工單的改動" '[ "$code" = 0 ] && [ "$(head -1 "$REPO/a.txt")" = a1-單1 ] && [ -n "$(ev L3 1 applied)" ] && [ "$(calls L3/1 施工)$(calls L3/1 驗收)$(calls L3/1 重驗)" = 110 ] && [ -d "$HOME/project/T/_archive/需求-L3" ]'

echo "===== L4 合併衝突：交回工人解決，兩邊都保留，解完重新驗收"
fresh; mk L4 1 1 a.txt
ctl L4 '{"工單-1-測試":{'"$one"',"sleep":2}}'
bg_go L4; seen "需求-L4/工單-1-測試 施工 start"
printf 'a1-人工\na2\na3\na4\na5\n' >"$REPO/a.txt"; settle; wait $OWNER
ok "派了一次解衝突，驗收兩次" '[ "$(calls L4/1 解衝突)$(calls L4/1 驗收)" = 12 ]'
ok "原倉兩行都在、沒有衝突標記：$(head -2 "$REPO/a.txt" | tr '\n' ' ')" 'grep -q a1-單1 "$REPO/a.txt" && grep -q a1-人工 "$REPO/a.txt" && ! grep -q "^<<<<<<<\|^=======\|^>>>>>>>" "$REPO/a.txt"'

echo "===== L5 衝突沒解決：停下，主線和原倉不動；重跑不重新施工，只解衝突"
fresh; mk L5 1 1 a.txt
ctl L5 '{"工單-1-測試":{'"$one"',"sleep":2,"resolve":false}}'
bg_go L5; seen "需求-L5/工單-1-測試 施工 start"
printf 'a1-人工\na2\na3\na4\na5\n' >"$REPO/a.txt"; settle; wait $OWNER; code=$?
ok "退出碼 1，停下原因：$(why L5)" '[ $code = 1 ] && [ -n "$(ev L5 1 stopped)" ]'
ok "原倉只有人工的版本" '[ "$(cat "$REPO/a.txt")" = "$(printf "a1-人工\na2\na3\na4\na5")" ]'
ok "槽位沒有停在合併到一半" '! ls "$HOME"/project/T/.shadow/repo.git/worktrees/*/MERGE_HEAD >/dev/null 2>&1'
ctl L5 '{"工單-1-測試":{'"$one"'}}'; go L5
ok "重跑合併成功，施工只做過一次" '[ "$(calls L5/1 施工)" = 1 ] && [ -n "$(ev L5 1 merged)" ] && grep -q a1-單1 "$REPO/a.txt" && grep -q a1-人工 "$REPO/a.txt"'

echo "===== L6 施工完、驗收前被殺：重跑不再施工，直接驗收"
fresh; mk L6 1 1 a.txt; ctl L6 '{"工單-1-測試":{'"$one"'}}'
LINE_DIE_AT=built go L6; code=$?
ok "第一次退出碼 137，原倉還沒變" '[ $code = 137 ] && [ "$(head -1 "$REPO/a.txt")" = a1 ]'
go L6
ok "重跑驗收、合併並寫回，施工只做過一次" '[ "$(calls L6/1 施工)$(calls L6/1 續做)$(calls L6/1 驗收)" = 101 ] && [ "$(head -1 "$REPO/a.txt")" = a1-單1 ]'

echo "===== L7 合併完、寫回原倉前被殺：重跑補寫回"
fresh; mk L7 1 1 a.txt; ctl L7 '{"工單-1-測試":{'"$one"'}}'
LINE_DIE_AT=merged go L7; code=$?
ok "第一次退出碼 137，原倉還沒變" '[ $code = 137 ] && [ "$(head -1 "$REPO/a.txt")" = a1 ]'
go L7
ok "重跑補寫回，沒有再施工、再驗收" '[ "$(calls L7/1 施工)$(calls L7/1 驗收)" = 11 ] && [ "$(head -1 "$REPO/a.txt")" = a1-單1 ] && [ -n "$(ev L7 1 merged)" ]'

echo "===== L8 施工做到一半負責程序被強殺：重跑先收掉還活著的舊工人，半成品接著做"
fresh; mk L8 1 1 a.txt b.txt
ctl L8 '{"工單-1-測試":{"edits":[["a.txt","a1","a1-單1"],["b.txt","","b2\n"]],"half":true}}'
bg_go L8; seen "需求-L8/工單-1-測試 施工 half"; old=$(pid_of L8/工單-1-測試 half); kill -9 $OWNER; wait $OWNER 2>/dev/null
ok "負責程序死後舊工人還活著（pid $old）" 'kill -0 $old'
go L8; code=$?
ok "重跑後舊工人已收掉" '! kill -0 $old 2>/dev/null'
ok "退出碼 0，派的是續做" '[ $code = 0 ] && [ "$(calls L8/1 續做)" = 1 ]'
ok "兩個檔都寫回原倉，a.txt 沒有被改兩次" '[ "$(head -1 "$REPO/a.txt")" = a1-單1 ] && grep -q b2 "$REPO/b.txt"'
ok "半成品有記在這張單的分支上" 'git --git-dir "$HOME/project/T/.shadow/repo.git" log --format=%s main | grep -q 中断时的半成品'

echo "===== L9 負責程序收到停止信號：工人一起停"
fresh; mk L9 1 1 a.txt; ctl L9 '{"工單-1-測試":{'"$one"',"sleep":60}}'
bg_go L9; seen "需求-L9/工單-1-測試 施工 start"; old=$(pid_of L9/工單-1-測試 start); kill -TERM $OWNER; wait $OWNER; code=$?
ok "退出碼 143，工人已停" '[ $code = 143 ] && gone $old'

echo "===== L10 兩條需求同倉：改同一個檔的先登記先做，不同檔的照樣並行"
fresh; mk L10A 1 1 a.txt; mk L10B 1 1 a.txt; mk L10B 2 1 d.txt
ctl L10A '{"工單-1-測試":{"edits":[["a.txt","a1","a1-甲"]],"sleep":3}}'
ctl L10B '{"工單-1-測試":{"edits":[["a.txt","a5","a5-乙"]],"sleep":1},"工單-2-測試":{"edits":[["d.txt","","d-乙\n"]],"sleep":1}}'
bg_go L10A; first=$OWNER; seen "需求-L10A/工單-1-測試 施工 start"; bg_go L10B; wait $first $OWNER
ok "乙的同檔單等甲：$(jq -r 'select(.e=="waiting") | .on' "$(plan_of L10B)/事件.jsonl" | head -1)" 'before "$(ev L10A 1 merged)" "$(at L10B/工單-1-測試 施工 start)"'
ok "乙的不同檔單沒有等" 'before "$(at L10B/工單-2-測試 施工 start)" "$(at L10A/工單-1-測試 施工 end)"'
ok "原倉拿到兩條需求的改動" '[ "$(cat "$REPO/a.txt")" = "$(printf "a1-甲\na2\na3\na4\na5-乙")" ] && grep -q d-乙 "$REPO/d.txt" && untouched'

echo "===== L11 槽位固定三個：四張不同檔的單最多三張同時在槽位裡"
fresh; for n in 1 2 3 4; do f=$(echo a b c d | cut -d' ' -f$n); mk L11 $n 1 $f.txt; done
ctl L11 '{"工單-1-測試":{"edits":[["a.txt","","x\n"]],"sleep":2},"工單-2-測試":{"edits":[["b.txt","","x\n"]],"sleep":2},"工單-3-測試":{"edits":[["c.txt","","x\n"]],"sleep":2},"工單-4-測試":{"edits":[["d.txt","","x\n"]],"sleep":2}}'
go L11
peak=$(awk '$4=="start"{n++; if(n>m)m=n} $4=="end"{n--} END{print m}' "$STUB_LOG")
ok "同時最多 $peak 張，槽位 $(ls -d "$HOME"/project/T/.wt-repo-* | wc -l | tr -d ' ') 個" '[ "$peak" = 3 ] && [ "$(ls -d "$HOME"/project/T/.wt-repo-* | wc -l | tr -d " ")" = 3 ]'
ok "四張都寫回" '[ "$(grep -l "^x$" "$REPO"/?.txt | wc -l | tr -d " ")" = 4 ]'

echo "===== L12 第一次沒做完自動續做一次；工人沒改檔就停；前置沒完成的單跳過"
fresh; mk L12 1 1 a.txt; mk L12 2 1 b.txt; mk L12 3 2 c.txt
ctl L12 '{"工單-1-測試":{'"$one"',"fail_first":true},"工單-2-測試":{}}'
go L12; code=$?
ok "單 1 續做後合併" '[ "$(calls L12/1 續做)" = 1 ] && [ -n "$(ev L12 1 merged)" ] && [ "$(head -1 "$REPO/a.txt")" = a1-單1 ]'
ok "單 2 停下：$(why L12)；單 3 跳過；退出碼 1" '[ -n "$(ev L12 2 stopped)" ] && [ -n "$(ev L12 3 skipped)" ] && [ $code = 1 ]'

echo "===== L13 工人改了清單外的檔：不驗收、不合併，原倉不動"
fresh; mk L13 1 1 a.txt; ctl L13 '{"工單-1-測試":{"edits":[["a.txt","a1","a1-單1"],["b.txt","","b2\n"]]}}'
go L13; code=$?
ok "停下：$(why L13)" '[ $code = 1 ] && [ "$(calls L13/1 驗收)" = 0 ] && [ -z "$(git -C "$REPO" status --short)" ]'

echo "===== L14 驗收打回一次：意見追加進工單交回施工，改完再驗才合併"
fresh; mk L14 1 1 a.txt
ctl L14 '{"工單-1-測試":{'"$one"',"rework":[["a.txt","a1-單1","a1-單1-返工"]],"review":["打回","过"]}}'
go L14; code=$?
ok "退出碼 0，返工一次、驗收兩次" '[ $code = 0 ] && [ "$(calls L14/1 返工)$(calls L14/1 驗收)" = 12 ]'
ok "工單多了打回一節，路由檔記了次數和類型" 'grep -q "^## 第 1 輪打回，只修本單範圍" "$(plan_of L14)/工單-1-測試.md" && [ "$(jq -c "[.rejects, .reject_types]" "$(plan_of L14)/.路由-工單-1-測試.json")" = "[1,[\"邏輯\"]]" ]'
ok "寫回的是返工後的版本，第一版沒有進過原倉" '[ "$(head -1 "$REPO/a.txt")" = a1-單1-返工 ] && before "$(at L14/工單-1-測試 返工 end)" "$(ev L14 1 merged)"'

echo "===== L15 連續三次打回：停下，原倉不動；工單沒改重跑也不再派"
fresh; mk L15 1 1 a.txt
ctl L15 '{"工單-1-測試":{'"$one"',"rework":[["a.txt","","x\n"]],"review":["打回"]}}'
go L15; code=$?
ok "退出碼 1：$(why L15)" '[ $code = 1 ] && [ "$(calls L15/1 驗收)" = 3 ] && [ -z "$(git -C "$REPO" status --short)" ]'
go L15
ok "原樣重跑不再派：$(why L15)" '[ "$(calls L15/1 驗收)" = 3 ] && [ "$(calls L15/1 返工)" = 2 ]'

echo "===== L16 編譯閘：清單內新增 error 先退回施工、不開審查員；修好才驗收"
fresh flutter; mk L16 1 1 lib/a.dart
ctl L16 '{"工單-1-測試":{"edits":[["lib/a.dart","","// ERR\n"]],"rework":[["lib/a.dart","// ERR\n","// 好了\n"]]}}'
lock0=$(cat "$REPO/pubspec.lock"); go L16; code=$?
ok "退出碼 0，修閘一次，驗收只開一次且在修好之後" '[ $code = 0 ] && [ "$(calls L16/1 修閘)$(calls L16/1 驗收)" = 11 ] && before "$(at L16/工單-1-測試 修閘 end)" "$(at L16/工單-1-測試 驗收 start)"'
ok "工單多了編譯閘一節，不算打回" 'grep -q "^## 第 1 輪編譯閘退回" "$(plan_of L16)/工單-1-測試.md" && [ "$(jq -c "[.rejects, .gate]" "$(plan_of L16)/.路由-工單-1-測試.json")" = "[0,1]" ]'
ok "原倉拿到修好的版本；槽位裡被改的 pubspec.lock 沒有帶回來" 'grep -q 好了 "$REPO/lib/a.dart" && ! grep -q ERR "$REPO/lib/a.dart" && [ "$(cat "$REPO/pubspec.lock")" = "$lock0" ] && untouched'

echo "===== L17 編譯閘：新增 error 落在清單外：停下，不開審查員"
fresh flutter; mk L17 1 1 lib/a.dart
ctl L17 '{"工單-1-測試":{"edits":[["lib/a.dart","","// BREAKB\n"]]}}'
go L17; code=$?
ok "停下：$(why L17)" '[ $code = 1 ] && [ "$(calls L17/1 驗收)" = 0 ] && [ -z "$(git -C "$REPO" status --short)" ]'

echo "===== L18 兩張不同檔的單並行：後合併的先把主線並進來、再過一次閘才合併"
fresh flutter; mk L18 1 1 lib/a.dart; mk L18 2 1 lib/b.dart
ctl L18 '{"工單-1-測試":{"edits":[["lib/a.dart","","// 甲\n"]],"sleep":1},"工單-2-測試":{"edits":[["lib/b.dart","","// 乙\n"]],"sleep":3}}'
go L18; code=$?
ok "退出碼 0，兩張都寫回，各驗收一次" '[ $code = 0 ] && grep -q 甲 "$REPO/lib/a.dart" && grep -q 乙 "$REPO/lib/b.dart" && [ "$(calls L18/1 驗收)$(calls L18/2 驗收)" = 11 ]'
ok "單 2 並進主線後記了已過：$(jq -c 'select(.e=="passed" and .merged_main) | .ticket' "$(plan_of L18)/事件.jsonl")" '[ -n "$(jq -r "select(.e==\"passed\" and .merged_main) | .at" "$(plan_of L18)/事件.jsonl")" ]'
ok "主線沒有分叉以外的合併提交亂入：每一步都是某張單的分支頭" '[ "$(git --git-dir "$HOME/project/T/.shadow/repo.git" rev-parse main)" = "$(jq -r "select(.e==\"merged\") | .commit" "$(plan_of L18)/事件.jsonl" | tail -1)" ]'

echo "===== L19 驗證單：等本波施工單合併後在主線上驗；被打回就停，不自動重驗"
fresh; mk L19 1 1 a.txt; mk L19 2 1
ctl L19 '{"工單-1-測試":{'"$one"',"sleep":1}}'
go L19; code=$?
ok "退出碼 0，驗證單在單 1 合併後才驗、沒有施工" '[ $code = 0 ] && before "$(ev L19 1 merged)" "$(at L19/工單-2-測試 驗收 start)" && [ "$(calls L19/2 施工)" = 0 ] && [ -n "$(ev L19 2 verified)" ]'
fresh; mk L19B 1 1 a.txt; mk L19B 2 1
ctl L19B '{"工單-1-測試":{'"$one"'},"工單-2-測試":{"review":["打回"]}}'
go L19B; code=$?
ok "驗證單被打回：$(why L19B)" '[ $code = 1 ] && [ "$(calls L19B/2 驗收)" = 1 ]'
go L19B
ok "工單沒改重跑不重驗：$(why L19B)" '[ "$(calls L19B/2 驗收)" = 1 ]'

echo "===== L20 審查員改了工作樹、或去碰原倉：結論作廢，還原後重驗一次"
fresh; mk L20 1 1 a.txt; mk L20 2 1 b.txt
ctl L20 '{"工單-1-測試":{'"$one"',"tamper":true},"工單-2-測試":{"edits":[["b.txt","","b2\n"]],"touch_real":"驗收"}}'
go L20; code=$?
ok "退出碼 0，兩張各驗兩次，作廢紀錄 $(jq -c 'select(.e=="void") | [.changed, .touched]' "$(plan_of L20)/事件.jsonl" | tr '\n' ' ')" '[ $code = 0 ] && [ "$(calls L20/1 驗收)$(calls L20/2 驗收)" = 22 ]'
ok "驗收碰原倉的那張沒有被當成施工碰的" '[ -n "$(ev L20 2 merged)" ]'
ok "審查員亂改的內容沒有進原倉" '! grep -q 亂改 "$REPO/a.txt" && [ "$(head -1 "$REPO/a.txt")" = a1-單1 ]'

echo "===== L21 驗收判阻塞：停下；工單沒改重跑不再派；寫了解除阻塞才重驗"
fresh; mk L21 1 1 a.txt
ctl L21 '{"工單-1-測試":{'"$one"',"review":["阻塞"]}}'
go L21; code=$?
ok "停下：$(why L21)" '[ $code = 1 ] && [ -z "$(git -C "$REPO" status --short)" ]'
go L21
ok "原樣重跑不再派：$(why L21)" '[ "$(calls L21/1 驗收)" = 1 ] && [ "$(calls L21/1 施工)" = 1 ]'
echo 條件已滿足 >"$(plan_of L21)/解除阻塞-工單-1-測試.md"; ctl L21 '{"工單-1-測試":{'"$one"'}}'; go L21; code=$?
ok "解除阻塞後只重驗、不重新施工，合併寫回" '[ $code = 0 ] && [ "$(calls L21/1 驗收)$(calls L21/1 施工)" = 21 ] && [ "$(head -1 "$REPO/a.txt")" = a1-單1 ]'

echo "===== L22 等 App 起來：斷線、裝完才斷線、直接退出都當場發現，收掉重來，最多三次"
A=$ROOT/app; acts() { printf '%s\n' "$@" >"$ROOT/flutter.seq"; }
up() { rm -rf "$A"; began=$(date +%s); uri=$(python3 -B "$S/omp-stage.py" app-run "$A" -d emulator-5710 2>"$ROOT/app.err"); code=$?; took=$(($(date +%s) - began)); }
acts lost ok; up
ok "先斷線（程序還掛著）再成功：退出碼 0、拿到地址，用時 $took 秒" '[ $code = 0 ] && [ "$uri" = ws://127.0.0.1:1/x=/ws ] && [ $took -lt 25 ]'
ok "斷線那次的日誌留著，掛著的舊程序已收掉：$(head -1 "$ROOT/app.err")" 'grep -q "Lost connection" "$A/run-失敗1.log" && [ "$(pgrep -f "vmservice-out-file=$A/" | wc -l | tr -d " ")" = 1 ]'
kill "$(cat "$A/run.pid")"
acts late ok; up
ok "地址寫出後才斷線也抓到：重來一次後成功，用時 $took 秒" '[ $code = 0 ] && [ -f "$A/run-失敗1.log" ] && [ ! -f "$A/run-失敗2.log" ]'
kill "$(cat "$A/run.pid")"
acts die die die ok; up
ok "三次都起不來：退出碼 1、不再等，用時 $took 秒：$(tail -1 "$ROOT/app.err")" '[ $code = 1 ] && [ -z "$uri" ] && [ -f "$A/run-失敗3.log" ] && [ ! -f "$A/vm.uri" ] && [ $took -lt 25 ]'

echo "===== L23 上機證據：Marionette 的有效操作也算上過機；只連線、失敗的操作不算"
# 多留一張判阻塞的單 4：需求沒全做完就不歸檔，下面才能按需求目錄查帳本
fresh flutter; mk L23 1 1 lib/a.dart; mk L23 2 1 lib/b.dart; mk L23 3 1 a.txt; mk L23 4 1 b.txt
tap='["mcp__mobile_check_marionette_tap",{"text":"我的"},true]' link='["mcp__mobile_check_marionette_connect",{"uri":"ws://x"},true]'
ctl L23 '{"工單-1-測試":{"edits":[["lib/a.dart","","// 甲\n"]],"calls":['"$link,$tap"']},
"工單-2-測試":{"edits":[["lib/b.dart","","// 乙\n"]],"calls":['"$link,$tap"',["mcp__dart_get_runtime_errors",{"appUri":"ws://x"},true]]},
"工單-3-測試":{'"$one"',"calls":['"$link"',["mcp__mobile_check_marionette_tap",{"text":"我的"},false],["bash",{"command":"mcp__mobile_check_marionette_get_logs"},true]]},
"工單-4-測試":{"edits":[["b.txt","","b2\n"]],"review":["阻塞"]}}'
go L23
proof() { python3 -B "$S/omp-stage.py" dart-check "$(plan_of L23)/工單-$1-測試.md"; }
used() { grep "工單-$1-測試 驗收" "$(plan_of L23)/用量.md" | grep -o 'Marionette [0-9]*'; }
ok "只用 Marionette 點過、沒讀執行期錯誤：$(used 1)，判「$(proof 1)」" '[ "$(used 1)" = "Marionette 1" ] && [ "$(proof 1)" = 缺：讀執行期錯誤 ]'
ok "Marionette 點過、也讀了執行期錯誤：判「$(proof 2)」" '[ "$(used 2)" = "Marionette 1" ] && [ "$(proof 2)" = 過 ]'
ok "只連線、點擊失敗、查日誌：$(used 3)，不算上過機" '[ "$(used 3)" = "Marionette 0" ] && [ "$(proof 3)" = 過 ]'

echo "===== L24 施工上機的單：施工帶模擬器，照樣過編譯閘、另開獨立驗收、原倉人工改動不被蓋"
fresh flutter device; EXTRA='- 施工上機：是' mk L24 1 1 lib/a.dart
ctl L24 '{"工單-1-測試":{"calls":[["mcp__dart_get_runtime_errors",{},true],["mcp__dart_widget_inspector",{"command":"get_widget_tree"},true]],"edits":[["lib/a.dart","","// ERR\n"]],"rework":[["lib/a.dart","// ERR\n","// 好了\n"]],"sleep":2,"retry_calls":[["safe_mobile",{"action":"screen","app":"App"},true]],"build_calls":[["safe_mobile",{"action":"screen","app":"App"},true]]}}'
bg_go L24; seen "需求-L24/工單-1-測試 施工 start"; echo '// 人工' >>"$REPO/lib/b.dart"; wait $OWNER; code=$?
ok "退出碼 0，各階段：$(jq -r 'select(.e=="stage") | .mode' "$(plan_of L24)/事件.jsonl" | tr '\n' ' ')" '[ $code = 0 ] && [ "$(jq -r "select(.e==\"stage\") | .mode" "$(plan_of L24)/事件.jsonl" | tr "\n" " ")" = "--build-only --build-only --single-review " ]'
ok "施工和修閘都拿到模擬器，提示詞用的是會查斷線的啟動命令" 'marked L24/1 施工 device && marked L24/1 修閘 device && marked L24/1 施工 apprun'
ok '施工、修閘與驗收均明確要求等連線成功，單步呼叫不得經管線' '(for role in 施工 修閘 驗收; do marked L24/1 "$role" ordered && marked L24/1 "$role" singlecmd || exit 1; done)'
ok "編譯閘擋下一次、退回施工，修好後才開驗收" '[ "$(calls L24/1 修閘)$(calls L24/1 驗收)" = 11 ] && before "$(at L24/工單-1-測試 修閘 end)" "$(at L24/工單-1-測試 驗收 start)"'
ok "驗收是另一個會話、也拿到模擬器" 'marked L24/1 驗收 device && [ "$(grep -c "工單-1-測試 驗收" "$(plan_of L24)/用量.md")" = 1 ]'
ok "原倉：工單的改動寫回，施工期間人工改的檔還在，沒有新提交" 'grep -q 好了 "$REPO/lib/a.dart" && grep -q 人工 "$REPO/lib/b.dart" && untouched'
fresh flutter device; EXTRA='- 施工上機：是' mk L24B 1 1 lib/a.dart
ctl L24B '{"工單-1-測試":{"edits":[["lib/a.dart","","// 甲\n"]],"touch_real":"施工"}}'
go L24B; code=$?
ok "施工會話去碰原倉：$(why L24B)" '[ $code = 1 ] && [ "$(calls L24B/1 驗收)" = 0 ] && [ -z "$(git -C "$REPO" status --short)" ]'

echo "===== L25 並進主線的改動和本單有關（本單的檔引用了它）：過閘後重驗受影響的部分，無關的不重驗"
fresh flutter; mk L25 1 1 lib/b.dart; mk L25 2 1 lib/c.dart; mk L25 3 1 lib/a.dart
ctl L25 '{"工單-1-測試":{"edits":[["lib/b.dart","","// 乙\n"]],"sleep":1},"工單-2-測試":{"edits":[["lib/c.dart","","// 丙\n"]],"sleep":4},"工單-3-測試":{"edits":[["lib/a.dart","","// 甲\n"]],"sleep":4}}'
go L25; code=$?
ok "引用了 b.dart 的單 2 重驗一次：$(jq -c 'select(.e=="recheck") | [.ticket, .files]' "$(plan_of L25)/事件.jsonl")" '[ $code = 0 ] && [ "$(calls L25/2 驗收)$(calls L25/2 重驗)" = 11 ] && before "$(at L25/工單-2-測試 重驗 end)" "$(ev L25 2 merged)"'
ok "和 b.dart 無關的單 3 只過閘、不重驗" '[ "$(calls L25/3 驗收)$(calls L25/3 重驗)" = 10 ] && [ -n "$(ev L25 3 merged)" ]'
ok "三張都寫回" 'grep -q 乙 "$REPO/lib/b.dart" && grep -q 丙 "$REPO/lib/c.dart" && grep -q 甲 "$REPO/lib/a.dart"'

echo "===== L26 工單裡的 git diff、verify 在槽位裡的基準：upstream 是真倉的提交版本，verify 找得到本單已提交的改動"
fresh flutter; echo d-人工 >>"$REPO/d.txt"; mk L26 1 1 lib/a.dart
ctl L26 '{"工單-1-測試":{"edits":[["lib/a.dart","","// 甲\n"]],"review":["阻塞"]}}'
go L26; SLOT=$HOME/project/T/.wt-repo-1
ok "upstream 就是真倉的 HEAD" '[ "$(git -C "$SLOT" rev-parse upstream)" = "$HEAD0" ]'
ok "git diff upstream 看得到相對提交版本的全部差異（含人工沒提交的）：$(git -C "$SLOT" diff --name-only upstream -- '*.txt' '*.dart' | tr '\n' ' ')" '[ "$(git -C "$SLOT" diff --name-only upstream -- "*.txt" "*.dart" | tr "\n" " ")" = "d.txt lib/a.dart " ] && [ "$(git -C "$SLOT" show upstream:lib/a.dart)" = "int a() => 1;" ]'
ok "git diff main...HEAD 只有本單的改動" '[ "$(git -C "$SLOT" diff --name-only main...HEAD)" = lib/a.dart ]'
result26=$(cd "$SLOT" && python3 -B "$S/ticket-quality.py" verify "$(plan_of L26)/工單-1-測試.md"); code=$?
ok "verify 在槽位裡分析本單已提交的檔：$(echo "$result26" | grep 分析的檔)" '[ "$code" = 0 ] && echo "$result26" | grep -q "分析的檔：lib/a.dart$"'
ok "施工和驗收的提示詞都帶了基準換算" 'marked L26/1 施工 slotrule && marked L26/1 驗收 slotrule'

echo "===== L27 Orca：進度寫進事項、停下通知原對話、負責程序死了由預檢直接拉起"
export ORCA_AGENT_SESSION_ID=sess_stub; W=$HOME/.omp/run/line-watch
tweak() { python3 -c 'import json,sys,time; p=sys.argv[1]; s=json.load(open(p)); s.update(since=time.time()-120, **json.loads(sys.argv[2])); json.dump(s, open(p,"w"))' "$W/$key" "$1"; }
fresh; mk L27 1 1 a.txt; mk L27 2 1 b.txt
ctl L27 '{"工單-1-測試":{'"$one"',"sleep":3},"工單-2-測試":{"edits":[["b.txt","","b2\n"]],"review":["阻塞"]}}'
said=$(python3 -B "$S/line.py" start "$(plan_of L27)"); key=$(ls "$W"); owner=$(echo "$said" | sed -E 's/[^0-9]*([0-9]+).*/\1/')
ok "start 在背景起負責程序並登記預檢：$(grep -c 'automations create' "$ORCA_LOG") 個" 'kill -0 $owner && grep -q "automations create .*--precheck python3 -B \".*line.py\" check $key" "$ORCA_LOG"'
# 單 2 開始驗收才有施工提交。只等施工開始，可能尚未落檔就被中斷。此時再核自動續跑未重派施工。
seen "需求-L27/工單-1-測試 施工 start"; seen "需求-L27/工單-2-測試 驗收 start"; kill -9 $owner; gone $owner; tweak '{}'
python3 -B "$S/line.py" check "$key"; code=$?
ok "負責程序被強殺後，預檢回 $code（不叫醒 Bot）並直接拉起，重拉次數 $(jq .restarts "$W/$key")" '[ $code = 1 ] && [ "$(jq .restarts "$W/$key")" = 1 ]'
# 收尾的回报在写下 finished 之后才送
finished L27 暫停; said "agent send orca_session_id:sess_stub 新線暫停"
ok "拉起後接著做：單 1 合併寫回，單 2 停在阻塞" '[ -n "$(ev L27 1 merged)" ] && [ "$(head -1 "$REPO/a.txt")" = a1-單1 ] && [ -n "$(ev L27 2 stopped)" ]'
ok "進度逐條寫進事項" 'grep -q "bot item add .*派工進度" "$ORCA_LOG" && grep -q "bot item comment 7 --text 施工 工單-1-測試" "$ORCA_LOG" && grep -q "comment 7 --text 驗收結論「过」：工單-1-測試" "$ORCA_LOG" && grep -q "comment 7 --text 合併並寫回 工單-1-測試" "$ORCA_LOG"'
ok "停下通知送回原對話，寫明會自動續跑，事項改成等待：$(grep -o 'agent send [^⏎]*⏎[^⏎]*' "$ORCA_LOG" | tail -1)" 'grep -q "agent send orca_session_id:sess_stub 新線暫停：1 張沒做完.*停下 工單-2-測試：.*阻塞.*會自動續跑" "$ORCA_LOG" && grep -q "bot item set 7 --status waiting" "$ORCA_LOG"'
ok "有單停下時預檢留著，負責程序守著等人處理" '[ -e "$W/$key" ] && [ "$(jq -c .paused.stops "$W/$key")" = "{\"工單-2-測試\":true}" ] && kill -0 "$(owner_of L27)"'
echo 條件已滿足 >"$(plan_of L27)/解除阻塞-工單-2-測試.md"; ctl L27 '{"工單-2-測試":{"edits":[["b.txt","","b2\n"]]}}'
finished L27 全部完成; for _ in $(seq 1 100); do [ -e "$W/$key" ] || break; sleep 0.1; done
ok "寫了解除阻塞就自動續跑，沒有人下命令：$(grep -o '自動續跑（第[^⏎]*' "$ORCA_LOG" | tail -1)" '[ -n "$(ev L27 2 merged)" ] && grep -q b2 "$REPO/b.txt" && [ "$(calls L27/2 施工)" = 1 ]'
ok "全部完成後預檢已刪" 'grep -q "automations remove auto_stub" "$ORCA_LOG" && [ ! -e "$W/$key" ]'
fresh; mk L27B 1 1 a.txt b.txt; ctl L27B '{"工單-1-測試":{"edits":[["a.txt","a1","a1-單1"],["b.txt","","b2\n"]],"half":true}}'
said=$(python3 -B "$S/line.py" start "$(plan_of L27B)"); key=$(ls "$W"); owner=$(echo "$said" | sed -E 's/[^0-9]*([0-9]+).*/\1/')
python3 -B "$S/line.py" check "$key"; code=$?
ok "剛啟動、負責程序活著：預檢回 $code，不動作" '[ $code = 1 ] && [ "$(jq .restarts "$W/$key")" = 0 ]'
seen "需求-L27B/工單-1-測試 施工 half"; old=$(pid_of L27B/工單-1-測試 half); kill -9 $owner; gone $owner; tweak '{"restarts":3}'
python3 -B "$S/line.py" check "$key"; code=$?
ok "已經拉過三次還是死：預檢回 $code 叫醒 Bot，說明「$(jq -r .alert "$W/$key")」" '[ $code = 0 ] && ! pgrep -f "line.py run $(plan_of L27B)" >/dev/null'
python3 -B "$S/line.py" check "$key"; code=$?
ok "叫過一次就不再叫：預檢回 $code" '[ $code = 1 ]'
kill $old 2>/dev/null; kill -TERM -- -"$(jq .pid "$HOME/project/T/.shadow/repo.git/slot-1.json")" 2>/dev/null; rm -f "$W/$key"
fresh; mk L27C 1 1 a.txt; ctl L27C '{"工單-1-測試":{'"$one"',"sleep":30}}'
said=$(python3 -B "$S/line.py" start "$(plan_of L27C)"); key=$(ls "$W"); owner=$(echo "$said" | sed -E 's/[^0-9]*([0-9]+).*/\1/')
seen "需求-L27C/工單-1-測試 施工 start"; kill -TERM $owner; gone $owner; tweak '{}'
python3 -B "$S/line.py" check "$key"; code=$?
ok "人叫停的不會被預檢拉起來：預檢回 $code，預檢已刪" '[ $code = 1 ] && [ ! -e "$W/$key" ] && ! pgrep -f "line.py run $(plan_of L27C)" >/dev/null'

echo "===== L28 負責程序不在時由預檢續跑：沒人處理不重跑；只重派有人處理過的單；有次數上限"
fresh; mk L28 1 1 a.txt; mk L28 2 1 b.txt
ctl L28 '{"工單-1-測試":{'"$one"',"review":["阻塞"]},"工單-2-測試":{"edits":[["b.txt","","b2\n"]],"review":["需改工单"]}}'
python3 -B "$S/line.py" start "$(plan_of L28)" >/dev/null; key=$(ls "$W"); finished L28 暫停; said "agent send orca_session_id:sess_stub 新線暫停"
# 守着的负责程序收掉，当成守候期已过
kill -9 "$(owner_of L28)"; gone "$(owner_of L28)"; tweak '{}'
python3 -B "$S/line.py" check "$key"; code=$?
ok "兩張都停下、沒有人處理：預檢回 $code，不重跑" '[ $code = 1 ] && [ -e "$W/$key" ] && ! pgrep -f "line.py run $(plan_of L28)" >/dev/null && [ "$(calls L28/1 驗收)$(calls L28/2 驗收)" = 11 ]'
echo 條件已滿足 >"$(plan_of L28)/解除阻塞-工單-2-測試.md"; python3 -B "$S/line.py" check "$key"
ok "給「需改工單」的單寫解除阻塞不算數：不重跑" '! pgrep -f "line.py run $(plan_of L28)" >/dev/null && [ "$(jq .resumes "$W/$key")" = 0 ]'
echo 條件已滿足 >"$(plan_of L28)/解除阻塞-工單-1-測試.md"; ctl L28 '{"工單-1-測試":{'"$one"'},"工單-2-測試":{"edits":[["b.txt","","b2\n"]]}}'
python3 -B "$S/line.py" check "$key"; code=$?; for _ in $(seq 1 100); do [ -n "$(ev L28 1 merged)" ] && break; sleep 0.1; done
ok "單 1 寫了解除阻塞：預檢回 $code 並拉起續跑，單 1 重驗後合併，沒有重新施工" '[ $code = 1 ] && [ -n "$(ev L28 1 merged)" ] && [ "$(calls L28/1 施工)$(calls L28/1 驗收)" = 12 ]'
finished L28 暫停
ok "沒人動過的單 2 沒有被重派" '[ "$(calls L28/2 施工)$(calls L28/2 驗收)" = 11 ] && [ "$(jq .resumes "$W/$key")" = 1 ]'
kill -9 "$(owner_of L28)"; gone "$(owner_of L28)"; tweak '{"resumes":5,"resume_counts":{"工單-2-測試":5}}'; echo '補充：範圍已確認' >>"$(plan_of L28)/工單-2-測試.md"
python3 -B "$S/line.py" check "$key"; code=$?
ok "自動續跑到了上限：工單改了也不再自動恢復（預檢回 $code）" '[ $code = 1 ] && ! pgrep -f "line.py run $(plan_of L28)" >/dev/null'
tweak '{"resumes":1,"resume_counts":{"工單-1-測試":1}}'; python3 -B "$S/line.py" check "$key"; finished L28 全部完成; for _ in $(seq 1 100); do [ -e "$W/$key" ] || break; sleep 0.1; done
ok "次數內改了工單：續跑，單 2 先補施工再驗後合併，全部完成、預檢已刪" '[ -n "$(ev L28 2 merged)" ] && [ "$(calls L28/2 施工)$(calls L28/2 驗收)" = 22 ] && [ ! -e "$W/$key" ]'
unset ORCA_AGENT_SESSION_ID

echo "===== L29 負責程序守著的時候：沒人處理到時退出；改了工單當場續跑；再下 start 只叫它再跑一輪"
fresh; mk L29 1 1 a.txt; ctl L29 '{"工單-1-測試":{'"$one"',"review":["阻塞"]}}'
began=$(date +%s); LINE_LINGER=6 python3 -B "$S/line.py" run "$(plan_of L29)" --stay >>"$(plan_of L29)/out.txt" 2>&1; code=$?
ok "守候期內沒人處理：$(($(date +%s) - began)) 秒後退出碼 $code，沒有重跑" '[ $code = 1 ] && [ "$(calls L29/1 驗收)" = 1 ]'
LINE_LINGER=120 python3 -B "$S/line.py" run "$(plan_of L29)" --stay >>"$(plan_of L29)/out.txt" 2>&1 & OWNER=$!
for _ in $(seq 1 100); do [ "$(grep -c '"e": "finished"' "$(plan_of L29)/事件.jsonl")" = 2 ] && break; sleep 0.1; done
second=$(python3 -B "$S/line.py" start "$(plan_of L29)"); sleep 7
ok "守著時再下 start：$second" 'echo "$second" | grep -q 已叫它再跑一輪 && [ "$(pgrep -f "line.py run $(plan_of L29)" | wc -l | tr -d " ")" = 1 ] && [ "$(calls L29/1 驗收)" = 1 ]'
echo '補充：條件已確認' >>"$(plan_of L29)/工單-1-測試.md"; ctl L29 '{"工單-1-測試":{'"$one"'}}'; began=$(date +%s); wait $OWNER; code=$?
ok "改了工單：$(($(date +%s) - began)) 秒內自動續跑並做完，退出碼 $code，只重驗不重新施工" '[ $code = 0 ] && [ "$(calls L29/1 施工)$(calls L29/1 驗收)" = 12 ] && [ "$(head -1 "$REPO/a.txt")" = a1-單1 ]'
echo "  事件：$(jq -r 'select(.e=="resumed") | .by[0]' "$(plan_of L29)/事件.jsonl" | tr '\n' ' ')"

echo "===== L30 上不上機：改動只有註釋、日誌，或工單標了不上機，就靜態驗收、不領模擬器；明說要上機的照上"
fresh flutter device; export POINT='上機打開頁面，沒有溢出和運行時報錯'
mk L30 1 1 lib/a.dart; mk L30 2 1 lib/b.dart; EXTRA='- 上機：必須' mk L30 3 1 lib/c.dart; EXTRA='- 裝置：不上機' mk L30 4 1 lib/d.dart; unset POINT
ctl L30 '{"工單-1-測試":{"edits":[["lib/a.dart","","// 說明\nprint(1);\n"]]},"工單-2-測試":{"edits":[["lib/b.dart","","int b2() => 2;\n"]]},
"工單-3-測試":{"calls":[["mcp__dart_get_runtime_errors",{},true],["mcp__dart_widget_inspector",{"command":"get_widget_tree"},true]],"edits":[["lib/c.dart","","// 說明\n"]]},"工單-4-測試":{"edits":[["lib/d.dart","","int d() => 4;\n"]]}}'
go L30; code=$?
ok "退出碼 0，判靜態的：$(jq -c 'select(.e=="static") | [.ticket, .why]' "$(plan_of L30)/事件.jsonl" | tr '\n' ' ')" '[ $code = 0 ] && [ "$(jq -r "select(.e==\"static\") | .ticket" "$(plan_of L30)/事件.jsonl" | sort | tr "\n" " ")" = "工單-1-測試 工單-4-測試 " ]'
ok "靜態的兩張沒有領模擬器，提示詞是靜態驗收" 'marked L30/1 驗收 static && marked L30/4 驗收 static && ! marked L30/1 驗收 device && ! marked L30/4 驗收 device'
ok "改了代碼的、明說要上機的照樣上機，提示詞帶了先定入口和操作預算" 'marked L30/2 驗收 device && marked L30/3 驗收 device && ! marked L30/3 驗收 static && marked L30/2 驗收 entry && marked L30/2 驗收 budget'
lint() { (cd "$HOME/project/T/.wt-repo-1" && env "$@" python3 -B "$S/ticket-quality.py" lint "$(plan_of L30)/工單-1-測試.md"); }
ok "上機類驗收點判不適用：靜態驗收時結構檢查放行（$(lint TICKET_STATIC=1)），平時不放行（$(lint TICKET_STATIC=)）" 'lint TICKET_STATIC=1 >/dev/null && ! lint TICKET_STATIC= >/dev/null'

echo "===== L31 審查員碰原倉：只讀設定檔不作廢；在原倉跑命令當依據照樣作廢"
fresh flutter; mk L31 1 1 lib/a.dart; mk L31 2 1 lib/b.dart
ctl L31 '{"工單-1-測試":{"edits":[["lib/a.dart","","int a2() => 2;\n"]],"calls":[["read",{"path":"'"$REPO"'/pubspec.yaml"},true],["bash",{"command":"grep -n name ../repo/pubspec.yaml 2>/dev/null | head -1"},true]]},
"工單-2-測試":{"edits":[["lib/b.dart","","int b2() => 2;\n"]],"calls":[["bash",{"command":"cd '"$REPO"' && flutter analyze lib"},true]]}}'
go L31
touch_of() { grep "需求-L31" "$HOME/.omp/agent/dispatch-usage.jsonl" | jq -c --arg t "工單-$1-測試" 'select(.ticket==$t and .stage=="驗收") | [.real, .real_config]' | tr '\n' ' '; }
ok "讀了兩次原倉的 pubspec.yaml：記下但不作廢 $(touch_of 1)，驗收一次就合併" '[ "$(touch_of 1)" = "[0,2] " ] && [ "$(calls L31/1 驗收)" = 1 ] && [ -n "$(ev L31 1 merged)" ]'
ok "在原倉跑 analyze 當依據 $(touch_of 2)：$(why L31)" '[ "$(calls L31/2 驗收)" = 2 ] && [ -n "$(ev L31 2 stopped)" ] && ! grep -q b2 "$REPO/lib/b.dart"'

echo "===== L32 工單的「驗收命令」不算驗收點"
T=$ROOT/points.md; printf '# 單\n- 倉：`%s`\n\n## 驗收命令\n- `node scripts/verify.mjs repo`\n\n## 驗收點\n1. 甲\n2. 乙\n' "$REPO" >"$T"
ok "兩條驗收點、一條驗收命令：數出 $(python3 -B "$S/ticket-quality.py" points "$T") 條" '[ "$(python3 -B "$S/ticket-quality.py" points "$T")" = 2 ]'

echo "===== L33 工人留下的 dart 程序（flutter run 死後剩下的 devtools）：每一步結束收掉它起的，歸還槽位時再收還在槽位裡的，別人的不動"
fresh; mk L33 1 1 a.txt; mk L33 2 1 b.txt
ctl L33 '{"工單-1-測試":{'"$one"',"leave":"stage"},"工單-2-測試":{"edits":[["b.txt","b1","b1-單2"]],"leave":"slot"}}'
# 系统自带的程序复制出来一跑就被系统杀掉，现编一个名叫 dart、只会睡的程序
printf '#include <unistd.h>\nint main(void) { return sleep(600); }\n' | cc -x c -o "$ROOT/dart" -
pushd "$ROOT" >/dev/null; "$ROOT/dart" & outside=$!; popd >/dev/null
go L33; code=$?; staged=$(cat "$ROOT/left-stage.pid"); slotted=$(cat "$ROOT/left-slot.pid")
ok "退出碼 0；帶著會話號、工作目錄在槽位外的（pid $staged）已收掉，只有每一步的收尾管得到它" '[ $code = 0 ] && gone $staged'
ok "不帶會話號、工作目錄在槽位裡的（pid $slotted）已收掉，只有歸還槽位管得到它" 'gone $slotted'
ok "兩樣都不沾的同名程序沒有被動" 'kill -0 $outside'
kill $outside; wait $outside 2>/dev/null

echo "===== L34 高風險單：驗收過了再複核，同意才合併；不同意停下，工單沒改不重派，改了工單從施工重來並重新複核"
fresh; TIER=高風險 mk L34 1 1 a.txt; ctl L34 '{"工單-1-測試":{'"$one"'}}'
go L34; code=$?
ok "退出碼 0，各階段：$(modes L34)" '[ $code = 0 ] && [ "$(modes L34)" = "--write-only --single-review 複核 " ]'
ok "複核報告首行「$(head -1 "$(plan_of L34)/複核-工單-1-測試.md")」，在驗收之後、合併之前，匯總列了報告" '[ "$(head -1 "$(plan_of L34)/複核-工單-1-測試.md")" = 同意 ] && before "$(at L34/工單-1-測試 驗收 end)" "$(at L34/工單-1-測試 複核 start)" && before "$(at L34/工單-1-測試 複核 end)" "$(ev L34 1 merged)" && grep -q "複核-工單-1-測試.md" "$(plan_of L34)/匯總.md"'
fresh; TIER=高風險 mk L34B 1 1 a.txt; ctl L34B '{"工單-1-測試":{'"$one"',"second":["不同意","同意"]}}'
go L34B; code=$?
ok "複核不同意：停下（$(why L34B)），原倉不動" '[ $code = 1 ] && [ "$(calls L34B/1 複核)" = 1 ] && [ -z "$(git -C "$REPO" status --short)" ]'
go L34B
ok "工單沒改重跑不再派：$(why L34B)" '[ "$(calls L34B/1 施工)$(calls L34B/1 驗收)$(calls L34B/1 複核)" = 111 ]'
echo '補充：照複核意見修' >>"$(plan_of L34B)/工單-1-測試.md"; go L34B; code=$?
ok "改了工單：從施工重來、重新驗收、重新複核，同意後合併寫回" '[ $code = 0 ] && [ "$(calls L34B/1 施工)$(calls L34B/1 驗收)$(calls L34B/1 複核)" = 222 ] && [ "$(head -1 "$REPO/a.txt")" = a1-單1 ]'

echo "===== L35 阻塞解除後重驗：上一輪已通過的驗收點，代碼、文字、證據原件都沒變就由腳本沿用，只驗其餘的，也不另跑取證；證據被改過的不沿用"
fresh; EXTRA=$'- 驗收分工：一般介面\n- 難度：一般' POINT='列表第二行照設計稿顯示' mk L35 1 1 a.txt
ctl L35 '{"工單-1-測試":{'"$one"',"review":["阻塞","过"],"pass_points":[1]}}'
go L35
ok "第一輪：取證一次、驗收判阻塞，記下已通過的驗收點 $(jq -c 'select(.e=="reviewed") | (.points // {} | keys)' "$(plan_of L35)/事件.jsonl")" '[ "$(calls L35/1 取證)$(calls L35/1 驗收)" = 11 ] && [ "$(jq -c "select(.e==\"reviewed\") | (.points | keys)" "$(plan_of L35)/事件.jsonl")" = "[\"1\"]" ]'
echo 條件已滿足 >"$(plan_of L35)/解除阻塞-工單-1-測試.md"; go L35; code=$?
ok "解除阻塞後：沿用驗收點 $(jq -c 'select(.e=="carried") | .points' "$(plan_of L35)/事件.jsonl")，提示詞帶了原行，沒有再跑取證、沒有重新施工" '[ $code = 0 ] && [ "$(jq -c "select(.e==\"carried\") | .points" "$(plan_of L35)/事件.jsonl")" = "[\"1\"]" ] && marked L35/1 驗收 carry && [ "$(calls L35/1 取證)$(calls L35/1 驗收)$(calls L35/1 施工)" = 121 ]'
fresh; POINT='列表第二行照設計稿顯示' mk L35B 1 1 a.txt
ctl L35B '{"工單-1-測試":{'"$one"',"review":["阻塞","过"],"pass_points":[1]}}'
go L35B; echo 被改過 >>"$(plan_of L35B)/證據/工單-1-測試/p1.txt"; echo 條件已滿足 >"$(plan_of L35B)/解除阻塞-工單-1-測試.md"; go L35B; code=$?
ok "證據原件被改過：不沿用，整張重驗，事件記下原因 $(jq -c 'select(.e=="carried") | .redo' "$(plan_of L35B)/事件.jsonl")" '[ $code = 0 ] && [ "$(jq -c "select(.e==\"carried\") | [.points, .redo]" "$(plan_of L35B)/事件.jsonl")" = "[[],{\"1\":\"證據原件不在或被改過\"}]" ] && ! marked L35B/1 驗收 carry'
fresh; POINT='列表第二行照設計稿顯示' mk L35C 1 1 a.txt
ctl L35C '{"工單-1-測試":{'"$one"',"review":["未完成","过"],"pass_points":[1]}}'
go L35C; code=$?; R35=$(plan_of L35C)/審查-工單-1-測試.md
ok "驗收寫到一半會話斷了：停下（$(why L35C | cut -c1-12)…），審查檔首行「$(head -1 "$R35")」、已寫下的通過行還在，事件記下驗收點 $(jq -c 'select(.e=="reviewed") | (.points // {} | keys)' "$(plan_of L35C)/事件.jsonl")" '[ $code = 1 ] && marked L35C/1 驗收 stepwise && [ "$(head -1 "$R35")" = 審查中斷 ] && grep -q "^- 驗收點 1｜通過｜" "$R35" && [ "$(jq -c "select(.e==\"reviewed\") | (.points | keys)" "$(plan_of L35C)/事件.jsonl")" = "[\"1\"]" ]'
go L35C; code=$?
ok "續跑：沿用驗收點 $(jq -c 'select(.e=="carried") | .points' "$(plan_of L35C)/事件.jsonl")，提示詞帶了原行，只驗其餘的，沒有重新施工，驗過合併" '[ $code = 0 ] && [ "$(jq -c "select(.e==\"carried\") | .points" "$(plan_of L35C)/事件.jsonl")" = "[\"1\"]" ] && marked L35C/1 驗收 carry && [ "$(calls L35C/1 施工)$(calls L35C/1 驗收)" = 12 ] && [ -n "$(ev L35C 1 merged)" ]'

echo "===== L36 主線併入依賴檔的改動：只動 dev_dependencies、原有套件版本沒變、驗收入口沒用到就不重驗；實際依賴變了或驗收入口用到才重驗"
# lock <http 的版本> [多一個 dev 套件]；yaml [多一個 dev 套件]
lock() { printf '# lock\npackages:\n  http:\n    dependency: "direct main"\n    source: hosted\n    version: "%s"\n' "$1"
  [ -z "${2-}" ] || printf '  %s:\n    dependency: "direct dev"\n    source: hosted\n    version: "1.0.0"\n' "$2"; printf 'sdks:\n  dart: ">=3.3.0 <4.0.0"\n'; }
yaml() { printf 'name: lab\nflutter: {}\ndependencies:\n  http: ^1.0.0\ndev_dependencies:\n  flutter_lints: ^3.0.0\n'; [ -z "${1-}" ] || printf '  %s: ^1.0.0\n' "$1"; }
# depcase <需求>：一張改 lib/a.dart 的單施工到一半時停在這裡，接著由情景改原倉的依賴檔
depcase() { fresh flutter; yaml >"$REPO/pubspec.yaml"; lock 1.0.0 >"$REPO/pubspec.lock"
  mkdir "$REPO/tool"; printf "import 'package:marionette_flutter/marionette_flutter.dart';\n" >"$REPO/tool/main_marionette.dart"
  mk "$1" 1 1 lib/a.dart; ctl "$1" '{"工單-1-測試":{"edits":[["lib/a.dart","","// 甲\n"]],"sleep":3}}'; bg_go "$1"; seen "需求-$1/工單-1-測試 施工 start"; }
depcase L36A; yaml mockito >"$REPO/pubspec.yaml"; lock 1.0.0 mockito >"$REPO/pubspec.lock"; settle; wait $OWNER; code=$?
ok "只加一個沒人引用的 dev 依賴：不重驗，併入後過閘就合併" '[ $code = 0 ] && [ "$(calls L36A/1 驗收)$(calls L36A/1 重驗)" = 10 ] && [ -n "$(jq -r "select(.e==\"passed\" and .merged_main) | .at" "$(plan_of L36A)/事件.jsonl")" ] && grep -q mockito "$REPO/pubspec.yaml"'
depcase L36B; lock 1.1.0 >"$REPO/pubspec.lock"; settle; wait $OWNER; code=$?
ok "原有套件 http 解析出的版本變了：重驗一次 $(jq -c 'select(.e=="recheck") | .files' "$(plan_of L36B)/事件.jsonl")" '[ $code = 0 ] && [ "$(calls L36B/1 驗收)$(calls L36B/1 重驗)" = 11 ]'
depcase L36C; yaml marionette_flutter >"$REPO/pubspec.yaml"; lock 1.0.0 marionette_flutter >"$REPO/pubspec.lock"; settle; wait $OWNER; code=$?
ok "加的 dev 依賴被驗收入口 tool/main_marionette.dart 引用：重驗一次 $(jq -c 'select(.e=="recheck") | .files' "$(plan_of L36C)/事件.jsonl")" '[ $code = 0 ] && [ "$(calls L36C/1 驗收)$(calls L36C/1 重驗)" = 11 ]'

echo "===== L37 驗證單不排檔案的隊：別的需求正在改同一個檔也不等；同一條需求裡後一波的驗證單等前一波的驗證單做完或停下，前面停下不連累後面"
fresh; mk L37A 1 1 a.txt; EXTRA=$'- 改的文件：\n  - `a.txt`' mk L37B 1 1
ctl L37A '{"工單-1-測試":{'"$one"',"sleep":4}}'; ctl L37B '{}'
bg_go L37A; first=$OWNER; seen "需求-L37A/工單-1-測試 施工 start"; go L37B; code=$?; wait $first
ok "列了 a.txt 的驗證單沒有等別的需求改 a.txt 的施工單" '[ $code = 0 ] && before "$(at L37B/工單-1-測試 驗收 end)" "$(ev L37A 1 merged)" && [ -z "$(jq -r "select(.e==\"waiting\") | .on" "$(plan_of L37B)/事件.jsonl")" ]'
fresh; mk L37C 1 1; mk L37C 2 2; ctl L37C '{"工單-1-測試":{"review_sleep":2}}'
go L37C; code=$?
ok "第 2 波的驗證單等第 1 波的驗證單驗完才開始" '[ $code = 0 ] && before "$(at L37C/工單-1-測試 驗收 end)" "$(at L37C/工單-2-測試 驗收 start)"'
fresh; mk L37D 1 1; mk L37D 2 2; ctl L37D '{"工單-1-測試":{"review":["阻塞"]}}'
go L37D; code=$?
ok "第 1 波的驗證單判阻塞停下，第 2 波的驗證單照樣驗完，沒有被跳過" '[ $code = 1 ] && [ -n "$(ev L37D 1 stopped)" ] && [ -n "$(ev L37D 2 verified)" ]'
fresh; TIER=高風險 mk L37E 1 1; ctl L37E '{}'
LINE_DIE_AT=passed go L37E; go L37E; code=$?
ok "驗證單判過後負責程序被殺：再跑不重驗，接著複核（驗收 $(calls L37E/1 驗收) 次、複核 $(calls L37E/1 複核) 次）" '[ $code = 0 ] && [ "$(calls L37E/1 驗收)$(calls L37E/1 複核)" = 11 ] && [ -n "$(ev L37E 1 verified)" ]'

echo "===== L38 入口：名單裡的倉由 plan-run.sh 的內層導到新線（--check 只預檢），名單外的照走舊線，跨新舊線的拒派；全部完成後寫匯總、需求目錄歸檔"
WS=$HOME/project/sample; rm -rf "$WS"; mkdir -p "$WS/repo" "$WS/_tickets/需求-L38"; echo w1 >"$WS/repo/w.txt"
(cd "$WS/repo" && git init -q && git add -A && git -c user.name=lab -c user.email=lab@x commit -qm init)
P=$WS/_tickets/需求-L38; fresh; mk L38T 1 1 a.txt; sed "s|$REPO|$WS/repo|; s|a.txt|w.txt|" "$(plan_of L38T)/工單-1-測試.md" >"$P/工單-1-測試.md"
printf '%s' '{"工單-1-測試":{"edits":[["w.txt","w1","w1-單1"]]}}' >"$P/ctl.json"
out=$(python3 -B "$S/plan-dispatch.py" --check "$P" 2>&1); code=$?
ok "--check 走新線的預檢，沒有啟動模型：$(echo "$out" | head -1)" '[ $code = 0 ] && echo "$out" | grep -q "第 1 波 · repo · 工單-1-測試.md · 施工 1 個檔" && echo "$out" | grep -q 預檢完成 && [ ! -e "$P/事件.jsonl" ]'
out=$(python3 -B "$S/plan-dispatch.py" --check "$(plan_of L38T)" 2>&1)
ok "名單外的工作區照走舊線的預檢：$(echo "$out" | head -1 | sed "s|$HOME||")" 'echo "$out" | grep -q "1 張工單" && ! echo "$out" | grep -q "施工 1 個檔"'
mkdir "$WS/_tickets/需求-L38X"; cp "$P/工單-1-測試.md" "$WS/_tickets/需求-L38X/"; cp "$(plan_of L38T)/工單-1-測試.md" "$WS/_tickets/需求-L38X/工單-2-測試.md"
out=$(python3 -B "$S/plan-dispatch.py" "$WS/_tickets/需求-L38X" 2>&1); code=$?
ok "一條需求的倉一個在名單裡、一個不在：拒派（$(echo "$out" | cut -c1-40)）" '[ $code = 1 ] && echo "$out" | grep -q 一部分走新線'
out=$(python3 -B "$S/plan-dispatch.py" "$P" 2>&1); code=$?; A=$WS/_archive/需求-L38
for _ in $(seq 1 300); do [ -f "$A/匯總.md" ] && break; sleep 0.1; done
ok "不帶旗標：新線在背景開跑，做完寫回原倉" '[ $code = 0 ] && echo "$out" | grep -q 新線負責程序已在背景啟動 && [ "$(cat "$WS/repo/w.txt")" = w1-單1 ]'
ok "全部完成後需求目錄移到 _archive，匯總寫了結果、每張單走到哪和用量" '[ ! -e "$P" ] && grep -q "新線全部完成（完成 1/1）" "$A/匯總.md" && grep -q "工單-1-測試.md · 通過，已合併並寫回原倉" "$A/匯總.md" && grep -q "本需求累計用量" "$A/匯總.md"'

echo "===== L39 接管舊需求：舊線封存過、之後沒被動過的單照算通過、不重做，原倉裡舊線的成果不被蓋掉；同倉還有舊線的派工在跑就拒派；舊線留下的需求鎖由新線清掉"
fresh; mk L39 1 1 a.txt; mk L39 2 1 b.txt; P=$(plan_of L39)
# 舊線做完單 1 的樣子：改動在原倉（沒提交），回執、審查、帳本的驗收列、會話檔、封存都在，需求鎖沒清
printf 'a1-舊線\na2\na3\na4\na5\n' >"$REPO/a.txt"; echo 回執 >"$P/回執-工單-1-測試.md"; printf '过\n- 驗收點 1｜通過｜`git diff`\n' >"$P/審查-工單-1-測試.md"; mkdir "$P/.plan.lock"
python3 -B - "$S" "$P/工單-1-測試.md" "$REPO/a.txt" <<'PY'
import sys
sys.path.insert(0, sys.argv[1])
from pathlib import Path
import dispatch_usage, ticket_seal
ticket = Path(sys.argv[2])
folder = Path.home() / '.omp/agent/sessions/x'
folder.mkdir(parents=True, exist_ok=True)
(folder / '0_old-session.jsonl').write_text('審查-工單-1-測試.md\n')
dispatch_usage.record(dict(plan=str(ticket.parent), ticket=ticket.stem, stage='驗收', status=0, session='old-session', **ticket_seal.snapshot(ticket)))
ticket_seal.seal(ticket, ticket, [sys.argv[3]])
PY
ctl L39 '{"工單-2-測試":{"edits":[["b.txt","","b2\n"]]}}'
python3 -c 'import time; time.sleep(60)' plan-group.py "$REPO" 1 & fake=$!; sleep 0.5
out=$(python3 -B "$S/line.py" start "$P"); code=$?; kill $fake; wait $fake 2>/dev/null
ok "同倉還有舊線的派工在跑：拒派（$(echo "$out" | head -1)），沒有起負責程序" '[ $code = 1 ] && echo "$out" | grep -q 新舊線不能同倉並跑 && [ ! -e "$P/事件.jsonl" ]'
python3 -c 'import time; time.sleep(60)' ticket-run.sh "$P/工單-2-測試.md" & fake=$!; sleep 0.5
out=$(python3 -B "$S/line.py" start "$P"); code=$?; kill $fake; wait $fake 2>/dev/null
ok "舊線派工被殺後留下的工人還帶著這條需求在跑：拒派並列出它的程序號，沒有起負責程序" '[ $code = 1 ] && echo "$out" | grep -q 新舊線不能同倉並跑 && echo "$out" | grep -q "^$fake " && [ ! -e "$P/事件.jsonl" ]'
# 舊線給這條需求登記過的巡查：接管後要收掉
mkdir -p "$HOME/.omp/run/plan-patrol"; printf '{"id":"auto_old","plan":"%s","chat":"sess_old","pid":0,"start":0}' "$P" >"$HOME/.omp/run/plan-patrol/0123456789abcdef0123456789abcdef"
python3 -B "$S/line.py" start "$P" >/dev/null; finished L39 全部完成
ok "舊線給這條需求登記的巡查已收掉" '[ ! -e "$HOME/.omp/run/plan-patrol/0123456789abcdef0123456789abcdef" ] && grep -q "automations remove auto_old" "$ORCA_LOG"'
ok "舊線封存過的單 1 照算通過、沒有重做（事件：$(events L39 1)），單 2 照常做完，舊線留下的需求鎖已清掉" '[ "$(calls L39/1 施工)$(calls L39/1 驗收)" = 00 ] && [ -n "$(ev L39 1 sealed)" ] && [ -n "$(ev L39 2 merged)" ] && [ ! -e "$(plan_of L39)/.plan.lock" ]'
ok "舊線留在原倉的成果還在，單 2 的改動寫回，原倉沒有新提交；匯總：$(grep 工單-1 "$(plan_of L39)/匯總.md")" '[ "$(head -1 "$REPO/a.txt")" = a1-舊線 ] && grep -q b2 "$REPO/b.txt" && untouched && grep -q "工單-1-測試.md · 通過（舊線已封存）" "$(plan_of L39)/匯總.md"'

echo "===== L40 Dart MCP 證據：名單裡的工作區（routing.json 的 dart_mcp_required）缺了就擋，名單外只提示；驗收員在會話裡自查時這一場的也算"
fresh flutter; mk L40 1 1 lib/a.dart; echo 'name: w' >"$WS/repo/pubspec.yaml"; mkdir -p "$WS/_tickets/需求-L40"
sed "s|$REPO|$WS/repo|" "$(plan_of L40)/工單-1-測試.md" >"$WS/_tickets/需求-L40/工單-1-測試.md"
# row <需求目錄> <dart 次數> [階段]：帳本補一列上過機的驗收（給「施工」是把這張單的計數歸零）
row() { python3 -B -c 'import sys, json; sys.path.insert(0, sys.argv[1]); import dispatch_usage
dispatch_usage.record(dict(plan=sys.argv[2], ticket="工單-1-測試", stage=sys.argv[4], status=0, mobile=3, marionette=0, dart=json.loads(sys.argv[3])))' "$S" "$1" "$2" "${3:-驗收}"; }
dartcheck() { python3 -B "$S/omp-stage.py" dart-check "$1/工單-1-測試.md"; }
row "$(plan_of L40)" '{"errors":0,"tree":0,"other":1}'; row "$WS/_tickets/需求-L40" '{"errors":0,"tree":0,"other":1}'
said=$(dartcheck "$(plan_of L40)"); code=$?
ok "名單外的工作區上過機沒讀執行期錯誤：只提示「$said」，退出碼 $code" '[ "$said" = 缺：讀執行期錯誤 ] && [ $code = 0 ]'
said=$(dartcheck "$WS/_tickets/需求-L40"); code=$?
ok "名單裡的工作區同樣情況：退出碼 $code，擋下" '[ "$said" = 缺：讀執行期錯誤 ] && [ $code = 1 ]'
mkdir -p "$HOME/.omp/agent/sessions/x"
printf '%s\n' '{"message":{"role":"assistant","content":[{"type":"toolCall","id":"c0","name":"mcp__dart_get_runtime_errors","arguments":{"appUri":"ws://x"}}]}}' \
  '{"message":{"role":"toolResult","toolCallId":"c0","content":[{"type":"text","text":"No runtime errors found."}]}}' >"$HOME/.omp/agent/sessions/x/0_live-1.jsonl"
said=$(TICKET_SESSION=live-1 dartcheck "$WS/_tickets/需求-L40"); code=$?
ok "驗收員在會話裡補讀一次執行期錯誤後自查：「$said」，退出碼 $code" '[ "$said" = 過 ] && [ $code = 0 ]'
# 帳本歸零後，只看這一場：safe_mobile 點名的只有 Web 就是在瀏覽器裡驗網頁版，點過 App 就算上過機
row "$WS/_tickets/需求-L40" '{}' 施工
touched() { printf '{"message":{"role":"assistant","content":[{"type":"toolCall","id":"m0","name":"safe_mobile","arguments":{"action":"screen","app":"%s"}},{"type":"toolCall","id":"m1","name":"safe_mobile","arguments":{"action":"tap","id":"e1"}}]}}\n{"message":{"role":"toolResult","toolCallId":"m0","content":[{"type":"text","text":"{}"}]}}\n' "$1" >"$HOME/.omp/agent/sessions/x/0_live-$1.jsonl"; }
touched Web; said=$(TICKET_SESSION=live-Web dartcheck "$WS/_tickets/需求-L40"); code=$?
ok "這一場只在瀏覽器裡驗網頁版（safe_mobile 只點名 Web）：「$said」，退出碼 $code，不要求" '[ "$said" = 過 ] && [ $code = 0 ]'
touched App; said=$(TICKET_SESSION=live-App dartcheck "$WS/_tickets/需求-L40"); code=$?
ok "這一場用 safe_mobile 操作過 App、沒用 Dart MCP：「$said」，退出碼 $code，擋下" '[ "$said" = 缺：讀執行期錯誤 ] && [ $code = 1 ]'
touched SampleApp; said=$(TICKET_SESSION=live-SampleApp dartcheck "$WS/_tickets/需求-L40"); code=$?
ok "safe_mobile 點名的是不認得的名字：當上過機，「$said」，退出碼 $code" '[ "$said" = 缺：讀執行期錯誤 ] && [ $code = 1 ]'

echo "===== L41 判通過但依據裡自己寫了想驗而沒驗成：新線擋下，舊線照舊、靜態驗收不擋；講沒出事、講修前症狀、沒上機只讀碼的放行"
T=$ROOT/untested.md; printf '# 單\n- 倉：`%s`\n\n## 驗收點\n1. 甲\n2. 乙\n3. 丙\n' "$REPO" >"$T"
a='設備不支援，未能點 LACP 查詢，代碼見 `flutter analyze lib`'
# rev <驗收點 2 的依據>：寫一份三點都判通過的審查，跑結構檢查；LINE=1 是新線，STATIC=1 是靜態驗收
rev() { printf '过\n- 驗收點 1｜通過｜`git diff main...HEAD`\n- 驗收點 2｜通過｜%s\n- 驗收點 3｜通過｜`git diff`\n' "$1" >"$ROOT/審查-untested.md"
  (cd "$ROOT" && env TICKET_SLOT="${LINE-}" TICKET_STATIC="${STATIC-}" python3 -B "$S/ticket-quality.py" lint "$T"); }
ok "依據寫「未能點…」：新線擋下（$(LINE=1 rev "$a" | cut -c1-22)…），舊線照舊放行，新線靜態驗收不擋" 'LINE=1 rev "$a" | grep -q "驗收點 \[2\] 判通過，但依據裡寫了沒實測到" && rev "$a" >/dev/null && LINE=1 STATIC=1 rev "$a" >/dev/null'
fine=0; for said in '修後未能復現 `flutter analyze lib`' 'get_runtime_errors 回空，未觸發 overflow `flutter analyze lib`' '滑到底沒有觸發溢出，也沒有觸發重複請求 `flutter analyze lib`' \
  '修前未能載入、點擊未能觸發跳轉，修後正常 `flutter analyze lib`' '顏色改動按規矩未上機，代碼值對得上 `grep -n Color lib/a.dart`' '四處只讀碼核對 `grep -n x lib/a.dart`'; do
  LINE=1 rev "$said" >/dev/null && fine=$((fine + 1)); done
ok "講沒出事、講修前症狀、沒上機只讀碼的寫法放行 $fine/6" '[ $fine = 6 ]'
# 沿用清單（rows）只收結構檢查認、證據原件在的通過行；目錄型證據記裡面內容的雜湊
mkdir -p "$ROOT/證據/untested"; echo 圖 >"$ROOT/證據/untested/s.txt"
printf '阻塞\n- 驗收點 1｜通過｜截圖在 證據/untested/\n- 驗收點 2｜通過｜%s\n- 驗收點 3｜通過｜看過了沒問題\n' "$a" >"$ROOT/審查-untested.md"
kept() { (cd "$ROOT" && TICKET_SLOT=1 python3 -B "$S/ticket-quality.py" rows "$T") | jq -rc "$1"; }
first=$(kept '.passed["1"].files[]')
ok "沿用清單只收驗收點 $(kept '.passed | keys')：自己寫了沒驗成的、沒引用證據的不收；目錄型證據記了雜湊" '[ "$(kept ".passed | keys")" = "[\"1\"]" ] && [ ${#first} = 64 ]'
echo 換過 >>"$ROOT/證據/untested/s.txt"
ok "目錄裡的檔被改過，雜湊跟著變" '[ "$(kept ".passed[\"1\"].files[]")" != "$first" ]'

echo "===== L42 事項被關而需求還有單停著：預檢叫醒 Bot 一次，之後不再叫"
export ORCA_AGENT_SESSION_ID=sess_stub
fresh; mk L42 1 1 a.txt; ctl L42 '{"工單-1-測試":{'"$one"',"review":["阻塞"]}}'
python3 -B "$S/line.py" start "$(plan_of L42)" >/dev/null; key=$(ls "$W"); finished L42 暫停; said "agent send"
kill -9 "$(owner_of L42)"; gone "$(owner_of L42)"; tweak '{}'
python3 -B "$S/line.py" check "$key"; code=$?
ok "事項還開著：預檢回 $code，不動作" '[ $code = 1 ]'
echo done >"$ROOT/item.status"; python3 -B "$S/line.py" check "$key"; code=$?
ok "事項被關了：預檢回 $code 叫醒 Bot，說明「$(jq -r .alert "$W/$key" | cut -c1-28)…」" '[ $code = 0 ] && jq -r .alert "$W/$key" | grep -q "事項已關閉，但這條需求還有 1 張單停著沒做完"'
python3 -B "$S/line.py" check "$key"; code=$?
ok "叫過一次就不再叫：預檢回 $code" '[ $code = 1 ]'
# 重開事項、改了工單：預檢續跑；又停下、事項再被關，要再叫一次
rm -f "$ROOT/item.status"; echo '補充：條件有了' >>"$(plan_of L42)/工單-1-測試.md"; python3 -B "$S/line.py" check "$key" >/dev/null
for _ in $(seq 1 300); do [ "$(grep -c '"e": "finished"' "$(plan_of L42)/事件.jsonl")" = 2 ] && break; sleep 0.1; done
kill -9 "$(owner_of L42)"; gone "$(owner_of L42)"; echo done >"$ROOT/item.status"; python3 -B "$S/line.py" check "$key"; code=$?
ok "續跑後又停下、事項再被關：預檢回 $code，再叫一次" '[ $code = 0 ]'
rm -f "$ROOT/item.status" "$W/$key"; unset ORCA_AGENT_SESSION_ID

echo "===== L43 取證單：取證員交成品、不改代碼，驗收員核；打回退回取證員照審查補做；阻塞後續跑沿用成品；取證員改了倉裡的檔就還原並停下；驗證單要成品的交回改工單"
fresh; KIND=取證 mk L43 1 1; ctl L43 '{"工單-1-測試":{"review":["打回","过"]}}'; go L43; code=$?
ok "退出碼 $code；事件：$(events L43 1)" '[ $code = 0 ] && [ "$(events L43 1)" = "started collected reviewed back collected reviewed passed verified " ]'
ok "取證員、驗收員各兩次；打回意見追加進工單交回取證員；成品和回執在，原倉沒動" '[ "$(calls L43/1 取證員)$(calls L43/1 驗收)" = 22 ] && grep -q "第 1 輪打回，照審查補做成品" "$(plan_of L43)/工單-1-測試.md" && grep -q "第 2 次交的成品" "$(plan_of L43)/證據/工單-1-測試/成品.txt" && [ -s "$(plan_of L43)/回執-工單-1-測試.md" ] && untouched && [ -z "$(git -C "$REPO" status --short)" ]'
out=$(python3 -B "$S/line.py" preview "$(plan_of L43)" 2>&1)
ok "預檢印出取證單：$(echo "$out" | head -1 | cut -c1-50)" 'echo "$out" | grep -q "取證：交成品、不改代碼"'
fresh; KIND=取證 mk L43B 1 1; ctl L43B '{"工單-1-測試":{"review":["阻塞","过"]}}'; go L43B
echo 條件有了 >"$(plan_of L43B)/解除阻塞-工單-1-測試.md"; go L43B; code=$?
ok "阻塞後寫了解除阻塞再跑：成品沿用不重交（取證員 $(calls L43B/1 取證員) 次、驗收員 $(calls L43B/1 驗收) 次），驗過" '[ $code = 0 ] && [ "$(calls L43B/1 取證員)$(calls L43B/1 驗收)" = 12 ] && [ -n "$(ev L43B 1 verified)" ]'
fresh; KIND=取證 mk L43C 1 1; ctl L43C '{"工單-1-測試":{"collect":[["a.txt","a1","a1-取證員亂改"]]}}'; go L43C; code=$?
slots=$(ls -d "$HOME"/project/T/.wt-repo-* | wc -l | tr -d ' ')
ok "取證員改了倉裡的檔：停下（$(why L43C | cut -c1-24)…），$slots 個槽位都已還原、沒有送驗，原倉沒動" '[ $code = 1 ] && why L43C | grep -q "取證員改了倉裡的檔（已還原）" && [ "$(calls L43C/1 驗收)" = 0 ] && [ $slots -gt 0 ] && [ -z "$(for d in "$HOME"/project/T/.wt-repo-*; do git -C "$d" status --short; done)" ] && untouched && [ -z "$(git -C "$REPO" status --short)" ]'
fresh; mk L43D 1 1; ctl L43D '{"工單-1-測試":{"review":["打回"]}}'; go L43D
ok "驗證單：驗收提示帶「要成品的不代做」，打回的停單說明指向改工單（$(why L43D | cut -c1-30)…）" 'marked L43D/1 驗收 craft && why L43D | grep -q "要交成品的改標「- 類型：取證」"'

echo "===== L44 入口：不是線上安裝的那份 line.py 不開跑，提示改用 plan-run.sh"
fresh; mk L44 1 1 a.txt
out=$(LINE_LAB= python3 -B "$S/line.py" start "$(plan_of L44)" 2>&1); code=$?
ok "從源碼倉直接 start：退出碼 $code，沒有起負責程序；提示「$(echo "$out" | cut -c1-30)…」" '[ $code = 1 ] && echo "$out" | grep -q "plan-run.sh" && [ ! -e "$(plan_of L44)/事件.jsonl" ]'

echo "===== L45 槽位裝依賴：失敗先重試一次；再失敗把輸出存進 事件/，停下的原因帶錯誤原文"
fresh flutter; mk L45 1 1 lib/a.dart; ctl L45 '{"工單-1-測試":{"edits":[["lib/a.dart","1","2"]]}}'
echo 2 >"$ROOT/pub.fail"; LINE_PUB_WAIT=0 go L45; code=$?
ok "前兩次 pub get 失敗、重試成功：退出碼 $code，照常合併" '[ $code = 0 ] && [ -n "$(ev L45 1 merged)" ]'
fresh flutter; mk L45B 1 1 lib/a.dart; ctl L45B '{"工單-1-測試":{"edits":[["lib/a.dart","1","2"]]}}'
echo 3 >"$ROOT/pub.fail"; LINE_PUB_WAIT=0 go L45B; code=$?; log=$(ls "$(plan_of L45B)"/事件/pub-get-*.log 2>/dev/null | head -1)
ok "三次都失敗：停下（$(why L45B | cut -c1-34)…），原因帶錯誤原文，三次的輸出都存在 事件/" '[ $code = 1 ] && why L45B | grep -q "version solving failed" && [ "$(grep -c "flutter pub get" "$log")" = 3 ]'
rm -f "$ROOT/pub.fail"

echo "===== L46 預檢收掉自己：狀態檔先挪走再刪排程，刪掉了就清；沒刪成的下次預檢接著刪；排程已經不在的由 start 清掉"
export ORCA_AGENT_SESSION_ID=sess_stub; G=$HOME/.omp/run/line-watch-gone
fresh; mk L46 1 1 a.txt; ctl L46 '{"工單-1-測試":{'"$one"',"review":["阻塞"]}}'
python3 -B "$S/line.py" start "$(plan_of L46)" >/dev/null; key=$(ls "$W"); finished L46 暫停; kill -9 "$(owner_of L46)"; gone "$(owner_of L46)"
# Bot 確定不做了，把停著的需求目錄移去歸檔
mkdir -p "$HOME/project/T/_archive"; mv "$(plan_of L46)" "$HOME/project/T/_archive/"
python3 -B "$S/line.py" check "$key"; code=$?
ok "需求目錄被移走：預檢收掉自己（回 $code），排程已刪，狀態檔不在原處、也沒留在 gone" '[ $code = 1 ] && grep -q "automations remove auto_stub" "$ORCA_LOG" && [ ! -e "$W/$key" ] && [ -d "$G" ] && [ -z "$(ls "$G")" ]'
left=0123456789abcdef0123456789abcd02; printf '{"id":"auto_left","plan":"/nowhere","chat":"sess_stub"}' >"$G/$left"
python3 -B "$S/line.py" check "$left"; code=$?
ok "上次沒刪成、排程還在跑的：這次預檢接著刪（回 $code），gone 裡的檔清掉" '[ $code = 1 ] && grep -q "automations remove auto_left" "$ORCA_LOG" && [ ! -e "$G/$left" ]'
printf '{"id":"auto_gone","plan":"/nowhere","chat":"sess_stub"}' >"$G/$left"
fresh; mk L46B 1 1 a.txt; ctl L46B "{\"工單-1-測試\":{$one}}"
python3 -B "$S/line.py" start "$(plan_of L46B)" >/dev/null; finished L46B 全部完成
ok "排程已經不在 Orca 的：下一次 start 清掉" '[ ! -e "$G/$left" ]'
rm -f "$W"/*; unset ORCA_AGENT_SESSION_ID

echo "===== L47 倉不是 git 倉（工作區根目錄）：影子倉不收 _tickets、_archive、.shadow、node_modules、.local-deps；讀工單、寫回執不算碰原倉，讀倉裡的檔照算"
N=$HOME/project/N; rm -rf "$N" "$HOME"/project/.wt-N-* "$HOME/project/.shadow/N.git"
mkdir -p "$N/reports" "$N/_archive/需求-舊" "$N/.shadow/x.git" "$N/node_modules/m" "$N/.local-deps/d" "$N/_tickets/需求-L47" "$N/_tickets/需求-L47B"
echo r1 >"$N/reports/r.md"; for f in _archive/需求-舊/a.md .shadow/x.git/HEAD node_modules/m/i.js .local-deps/d/p.txt; do echo x >"$N/$f"; done
# root <需求> <檔>：工作區根目錄當倉的工單
root() { printf '# 測試單\n- 倉：`%s`\n- 分級：一般\n- 波次：1\n- 改的文件：\n  - `%s`\n\n## 原始需求\n照清單修改\n\n## 驗收點\n1. 清單內的檔案已照需求修改\n' "$N" "$2" >"$N/_tickets/需求-$1/工單-1-測試.md"; }
P=$N/_tickets/需求-L47; root L47 reports/r.md
printf '%s' '{"工單-1-測試":{"edits":[["reports/r.md","r1","r1-單1"]],"build_calls":[["read",{"path":"'"$P"'/工單-1-測試.md"},true],["write",{"path":"'"$P"'/回執-工單-1-測試.md"},true],["read",{"path":"'"$N"'/_archive/需求-舊/a.md"},true]]}}' >"$P/ctl.json"
python3 -B "$S/line.py" run "$P" >/dev/null 2>&1; code=$?
ok "讀工單、寫回執、讀舊需求都不算碰原倉：退出碼 $code，寫回 $(cat "$N/reports/r.md")" '[ $code = 0 ] && [ "$(cat "$N/reports/r.md")" = r1-單1 ]'
ok "影子倉沒收 _tickets、_archive、.shadow、node_modules、.local-deps" '[ -n "$(git --git-dir "$HOME/project/.shadow/N.git" ls-tree -r --name-only main)" ] && [ -z "$(git --git-dir "$HOME/project/.shadow/N.git" ls-tree -r --name-only main | grep -E "^(_tickets|_archive|\.shadow|node_modules|\.local-deps)/")" ]'
P=$N/_tickets/需求-L47B; root L47B reports/s.md
printf '%s' '{"工單-1-測試":{"edits":[["reports/s.md","","s1\n"]],"touch_real":"施工"}}' >"$P/ctl.json"
python3 -B "$S/line.py" run "$P" >/dev/null 2>&1; code=$?
ok "讀倉裡的檔照算：停下（$(jq -r 'select(.e=="stopped") | .why' "$P/事件.jsonl" | cut -c1-20)…）" '[ $code = 1 ] && jq -r "select(.e==\"stopped\") | .why" "$P/事件.jsonl" | grep -q "施工會話碰了原倉 1 次"'
# 嵌在倉裡的另一個 git 倉、被忽略的既有證據：工作樹裡沒有，照原路徑讀不算碰原倉；路徑只出現在搜索式、替換式裡也不算
mkdir -p "$N/sub/lib" "$N/.tmp/evidence/zt" "$N/_tickets/需求-L47C" "$N/_tickets/需求-L47D"; echo 'int a() => 1;' >"$N/sub/lib/a.dart"; echo '{}' >"$N/.tmp/evidence/zt/frames1.jsonl"
(cd "$N/sub" && git init -q && git add -A && git -c user.name=lab -c user.email=lab@x commit -qm init)
P=$N/_tickets/需求-L47C; root L47C reports/t.md
jq -n --arg n "$N" '{"工單-1-測試": {edits: [["reports/t.md", "", "t1\n"]], build_calls: [
  ["bash", {command: "grep -c x \($n)/.tmp/evidence/zt/frames*.jsonl"}, true], ["read", {path: "\($n)/.tmp/evidence/zt/frames1.jsonl"}, true],
  ["bash", {command: "grep -rn foo sub/lib \($n)/sub/lib | cut -c1-200"}, true], ["read", {path: "\($n)/sub/lib/a.dart"}, true],
  ["bash", {command: "grep -n \"\($n)\\|ROOT\" reports/t.md"}, true],
  ["bash", {command: "S=$PWD/var/s; ln -s \($n)/sub $S/sub; grep -ln \"\($n)\" $S/x.py | xargs sed -i \"\" \"s#\($n)#$S#g\""}, true]]}}' >"$P/ctl.json"
python3 -B "$S/line.py" run "$P" >/dev/null 2>&1; code=$?
ok "讀嵌套的別的倉和被忽略的既有證據、路徑只在搜索式裡：都不算碰原倉，退出碼 $code，寫回 $(cat "$N/reports/t.md")；提示詞交代了這個例外" '[ $code = 0 ] && [ "$(cat "$N/reports/t.md")" = t1 ] && marked L47C/1 施工 beyond'
P=$N/_tickets/需求-L47D; root L47D reports/u.md
jq -n --arg n "$N" '{"工單-1-測試": {edits: [["reports/u.md", "", "u1\n"]], build_calls: [
  ["bash", {command: "cp reports/u.md \($n)/reports/u.md"}, true], ["bash", {command: "cp var/x \($n)/.tmp/evidence/zt/x"}, true],
  ["bash", {command: "cat \($n)/reports/r.md"}, true]]}}' >"$P/ctl.json"
python3 -B "$S/line.py" run "$P" >/dev/null 2>&1; code=$?
ok "把檔複製回原倉、往被忽略的目錄寫、讀工作樹也有的檔照算：停下（$(jq -r 'select(.e=="stopped") | .why' "$P/事件.jsonl" | cut -c1-20)…）" '[ $code = 1 ] && jq -r "select(.e==\"stopped\") | .why" "$P/事件.jsonl" | grep -q "施工會話碰了原倉 3 次"'
rm -rf "$N" "$HOME"/project/.wt-N-* "$HOME/project/.shadow/N.git" "$HOME/project/.shadow/N.lock"

echo "===== L48 派工中加單：負責程序當場排進來，不等這一輪別的單做完；做完的單不重派，全部做完才收尾"
fresh; mk L48 1 1 a.txt; ctl L48 '{"工單-1-測試":{'"$one"',"sleep":4},"工單-2-測試":{"edits":[["b.txt","b1","b1-單2"]]}}'
bg_go L48; seen "需求-L48/工單-1-測試 施工 start"; mk L48 2 1 b.txt; wait $OWNER; code=$?
ok "單 1 施工中加了單 2：退出碼 $code，單 2 在單 1 合併前就開工，收尾 $(grep -c '"e": "finished"' "$(plan_of L48)/事件.jsonl") 次、完成 $(jq -c 'select(.e=="finished") | [.done, .total]' "$(plan_of L48)/事件.jsonl")，兩張都寫回，單 1 沒有重派" '[ $code = 0 ] && before "$(ev L48 2 started)" "$(ev L48 1 merged)" && [ "$(jq -c "select(.e==\"finished\") | [.done, .total]" "$(plan_of L48)/事件.jsonl")" = "[2,2]" ] && [ "$(head -1 "$REPO/a.txt")" = a1-單1 ] && [ "$(cat "$REPO/b.txt")" = b1-單2 ] && [ "$(calls L48/1 施工)" = 1 ]'
fresh; mk L48B 1 1 a.txt; mk L48B 2 1 b.txt
ctl L48B '{"工單-1-測試":{'"$one"',"review":["阻塞"]},"工單-2-測試":{"edits":[["b.txt","b1","b1-單2"]],"sleep":6}}'
bg_go L48B; for _ in $(seq 1 200); do [ -n "$(ev L48B 1 stopped)" ] && break; sleep 0.1; done
second=$(python3 -B "$S/line.py" start "$(plan_of L48B)"); wait $OWNER; code=$?
ok "單 1 阻塞、單 2 還在做時再下 start：當場再試單 1，工單沒改不重驗（$(why L48B | cut -c1-22)…），退出碼 $code，單 2 照常合併" 'echo "$second" | grep -q 已叫它再跑一輪 && [ $code = 1 ] && [ "$(calls L48B/1 驗收)" = 1 ] && why L48B | grep -q "工單沒改，不原樣重派" && [ -n "$(ev L48B 2 merged)" ] && [ "$(grep -c "\"e\": \"finished\"" "$(plan_of L48B)/事件.jsonl")" = 1 ]'

echo "===== L49 有單停下而別的單還在跑：當場通知原對話；處理後不等別的單做完就接著做，卡在它後面的單跟著接上；事項保持進行中"
export ORCA_AGENT_SESSION_ID=sess_stub
fresh; mk L49 1 1 a.txt; mk L49 2 1 b.txt; mk L49 3 2 c.txt
ctl L49 '{"工單-1-測試":{'"$one"',"review":["阻塞","过"]},"工單-2-測試":{"edits":[["b.txt","b1","b1-單2"]],"sleep":10},"工單-3-測試":{"edits":[["c.txt","c1","c1-單3"]]}}'
ok "預檢寫明跨波的後果：$(python3 -B "$S/line.py" preview "$(plan_of L49)" | grep -c 要等前面波次) 處" 'python3 -B "$S/line.py" preview "$(plan_of L49)" | grep -q "要等前面波次的 2 張施工單全部合併才開工"'
# 事项是 Bot 自己开的（没有「自動」记号），而且被手动改成了等待
echo 7 >"$(plan_of L49)/.orca-事項"; echo waiting >"$ROOT/item.status"
bg_go L49; said "新線有單停下，其餘的單照跑"
ok "單 1 阻塞時單 2 還在施工：當場通知了原對話，寫明卡在它後面的是單 3，單 3 先等著沒有被跳過" '[ -z "$(ev L49 2 built)" ] && grep -q "agent send orca_session_id:sess_stub 新線有單停下，其餘的單照跑⏎停下 工單-1-測試：.*阻塞.*⏎卡在它後面的單：工單-3-測試⏎" "$ORCA_LOG" && [ -z "$(ev L49 3 skipped)" ]'
ok "有工人在做：Bot 手動改成等待的事項被改回進行中" 'grep -q "bot item set 7 --status in-progress" "$ORCA_LOG"'
echo 條件已滿足 >"$(plan_of L49)/解除阻塞-工單-1-測試.md"; wait $OWNER; code=$?; rm -f "$ROOT/item.status"
# 進度留言依序送出。下一張派工前的取消檢查可能穿插 show，核對到下一則留言為止。
corrected_after() {
  awk -v want="bot item comment 7 --text $1" '
    /^bot item comment 7 / { pending = ($0 == want) }
    pending && /^bot item set 7 / { if ($0 ~ /--status in-progress( |$)/) found=1; pending=0 }
    END { exit !found }
  ' "$ORCA_LOG"
}
ok "階段開始之後才被改成等待也會改回：驗收結論、合併這些進度之後都再校正一次" 'corrected_after "驗收結論「过」：工單-2-測試" && corrected_after "合併並寫回 工單-2-測試"'
ok "解除阻塞說明交給了審查員（要目視的驗收點照負責人的看圖結論判）" 'marked L49/1 驗收 eyes'
ok "寫了解除阻塞：退出碼 $code，單 1 在單 2 合併前就重驗（$(jq -c 'select(.e=="resumed") | .by' "$(plan_of L49)/事件.jsonl")），沒有重新施工；單 3 等兩張合併後接上，三張寫回，只收尾一次" '[ $code = 0 ] && before "$(jq -r "select(.e==\"resumed\") | .at" "$(plan_of L49)/事件.jsonl")" "$(ev L49 2 merged)" && [ "$(calls L49/1 施工)$(calls L49/1 驗收)" = 12 ] && before "$(ev L49 1 merged)" "$(ev L49 3 started)" && before "$(ev L49 2 merged)" "$(ev L49 3 started)" && [ "$(cat "$REPO/c.txt")" = c1-單3 ] && [ "$(jq -c "select(.e==\"finished\") | [.done, .total]" "$(plan_of L49)/事件.jsonl")" = "[3,3]" ]'
unset ORCA_AGENT_SESSION_ID

echo "===== L50 還沒開工的單被改了波次：負責程序照新的寫法重排，不用下命令；同檔的仍然排隊，開工的不重派"
fresh; mk L50 1 1 a.txt; mk L50 2 2 b.txt; mk L50 3 2 a.txt
ctl L50 '{"工單-1-測試":{'"$one"',"sleep":6},"工單-2-測試":{"edits":[["b.txt","b1","b1-單2"]]},"工單-3-測試":{"edits":[["a.txt","a3","a3-單3"]]}}'
bg_go L50; seen "需求-L50/工單-1-測試 施工 start"; mk L50 2 1 b.txt; mk L50 3 1 a.txt; wait $OWNER; code=$?
ok "單 2、3 從第 2 波改回第 1 波：退出碼 $code，重排 $(jq -c 'select(.e=="replanned") | .tickets' "$(plan_of L50)/事件.jsonl")，不同檔的單 2 在單 1 合併前開工，同檔的單 3 等單 1 合併，單 1 沒有重派" '[ $code = 0 ] && [ -n "$(jq -r "select(.e==\"replanned\") | .at" "$(plan_of L50)/事件.jsonl")" ] && before "$(ev L50 2 started)" "$(ev L50 1 merged)" && before "$(ev L50 1 merged)" "$(ev L50 3 started)" && [ "$(calls L50/1 施工)" = 1 ] && [ "$(jq -c "select(.e==\"finished\") | [.done, .total]" "$(plan_of L50)/事件.jsonl")" = "[3,3]" ] && [ "$(sed -n 3p "$REPO/a.txt")" = a3-單3 ]'

echo "===== L51 第三次打回前原樣重存：停下後工單沒再改，續跑不歸零、不原樣再驗；改了工單才重派"
fresh; mk L51 1 1 a.txt
ctl L51 '{"工單-1-測試":{'"$one"',"rework":[["a.txt","a2","a2-返工"]],"review":["打回","打回","打回","过"],"review_sleep":3}}'
bg_go L51; for _ in $(seq 1 600); do [ "$(calls L51/1 驗收)" = 3 ] && break; sleep 0.1; done
t="$(plan_of L51)/工單-1-測試.md"; cp "$t" "$t.new" && mv "$t.new" "$t"; wait $OWNER; code=$?
ok "第三次打回停下：退出碼 $code，$(why L51 | cut -c1-12)" '[ $code = 1 ] && why L51 | grep -q 第三次打回'
go L51; code=$?
ok "工單在停下後沒改就續跑：$(why L51)，沒有第四次驗收" '[ $code = 1 ] && why L51 | grep -q "已三退，工單沒改" && [ "$(calls L51/1 驗收)" = 3 ]'
echo '補充：負責人查過原因，改了驗法' >>"$(plan_of L51)/工單-1-測試.md"; go L51; code=$?
ok "停下後改了工單再續跑：退出碼 $code，次數歸零重驗一次後合併" '[ $code = 0 ] && [ "$(calls L51/1 驗收)" = 4 ] && [ -n "$(ev L51 1 merged)" ]'

echo "===== L52 標了施工上機、只有命令列紀錄：不送驗，直接停下指出缺項"
fresh flutter device; EXTRA='- 施工上機：是' mk L52 1 1 lib/a.dart
ctl L52 '{"工單-1-測試":{"build_calls":[["bash",{"command":"node scripts/fv.mjs go /demo"},true]],"edits":[["lib/a.dart","","// 甲\n"]]}}'
go L52; code=$?
ok "退出碼 $code：$(why L52 | cut -c1-34)…，沒有開審查員" '[ $code = 1 ] && marked L52/1 施工 directproof && why L52 | grep -q "缺本輪有效上機證據.*fv.mjs" && [ "$(calls L52/1 驗收)" = 0 ]'

echo "===== L53 改清單與阻塞後補施工，不能把舊成果再送一次"
for verdict in 需改工單 阻塞; do
  fresh; mk L53 1 1 a.txt
  ctl L53 '{"工單-1-測試":{'"$one"',"review":["'"$verdict"'"]}}'
  go L53
  mk L53 1 1 a.txt b.txt
  echo '補做 b.txt' >>"$(plan_of L53)/工單-1-測試.md"
  echo '目視後要補做，按新工單處理' >"$(plan_of L53)/解除阻塞-工單-1-測試.md"
  ctl L53 '{"工單-1-測試":{"edits":[["b.txt","b1","補做"]]}}'
  go L53; code=$?
  ok "$verdict 後先補施工，原倉收到追加的 b.txt" '[ "$code" = 0 ] && [ "$(modes L53)" = "--write-only --single-review --write-only --single-review " ] && grep -q 補做 "$REPO/b.txt"'
done

echo "===== L54 明列前置，只等指定單和同檔，拒絕循環和未知單號"
fresh; mk L54 1 1 a.txt; mk L54 2 1 b.txt
EXTRA='- 前置工單：1' mk L54 3 2 c.txt
EXTRA='- 前置工單：無' mk L54 4 2 b.txt
EXTRA='- 前置工單：1' mk L54 5 2
ctl L54 '{"工單-1-測試":{'"$one"'},"工單-2-測試":{"edits":[["b.txt","b1","二"]],"review":["阻塞"]},"工單-3-測試":{"edits":[["c.txt","c1","三"]]}}'
go L54; code=$?
ok "單 2 停下，依賴 1 的施工和驗證都完成；同檔的單 4 仍等" '[ $code = 1 ] && [ -n "$(ev L54 3 merged)" ] && [ -n "$(ev L54 5 verified)" ] && [ -n "$(ev L54 4 skipped)" ] && [ -z "$(ev L54 4 started)" ]'
EXTRA='- 前置工單：9' mk L54 5 2
ok '不存在的單號不開跑' 'python3 -B "$S/line.py" preview "$(plan_of L54)" 2>&1 | grep -q "前置工單 9"'
EXTRA='- 前置工單：3' mk L54 5 2; EXTRA='- 前置工單：5' mk L54 3 2 c.txt
ok '循環不開跑' 'python3 -B "$S/line.py" preview "$(plan_of L54)" 2>&1 | grep -q 循環'

echo "===== L55 施工返工要有本輪成功的上機操作，上一輪或報錯的不算"
fresh flutter device; EXTRA='- 施工上機：是' mk L55 1 1 lib/a.dart
ctl L55 '{"工單-1-測試":{"edits":[["lib/a.dart","","// ERR\n"]],"rework":[["lib/a.dart","// ERR\n","// 好了\n"]],"build_calls":[["safe_mobile",{"action":"screen","app":"App"},true]],"retry_calls":[["safe_mobile",{"action":"screen","app":"App"},false]]}}'
go L55; code=$?
ok "返工沒成功上機，不送驗" '[ $code = 1 ] && why L55 | grep -q 缺本輪有效上機證據 && [ "$(calls L55/1 驗收)" = 0 ] && [ "$(calls L55/1 修閘)" = 1 ]'

echo "===== L56 靜態驗收與 A 編號，目視缺證不能判過"
fresh; EXTRA='- 裝置：不上機' mk L56 1 1 a.txt
ctl L56 '{"工單-1-測試":{'"$one"'}}'; go L56
ok "不上機也有目視交接要求" 'marked L56/1 驗收 visual'
T="$(plan_of L56)/工單-1-測試.md"
printf '过\n- 驗收點 A1｜通過｜像素級外觀未目視 `git diff`\n' >"$(dirname "$T")/審查-工單-1-測試.md"
ok "未目視擋下" 'TICKET_SLOT=1 TICKET_STATIC=1 python3 -B "$S/ticket-quality.py" lint "$T" | grep -q 沒實測到'
printf '过\n- 驗收點 A1｜通過｜核對完成 `git diff`\n' >"$(dirname "$T")/審查-工單-1-測試.md"
ok "A1 有效依據可沿用" 'TICKET_SLOT=1 python3 -B "$S/ticket-quality.py" lint "$T" && TICKET_SLOT=1 python3 -B "$S/ticket-quality.py" rows "$T" | jq -e ".passed | length == 1"'

echo "===== L57 併入後有差異檔與候選證據，只有無影響才沿用同意"
for neutral in true false; do
  fresh flutter; mk L57 1 1 lib/b.dart; TIER=高風險 mk L57 2 1 lib/c.dart
  ctl L57 '{"工單-1-測試":{"edits":[["lib/b.dart","","// 上游\n"]]},"工單-2-測試":{"edits":[["lib/c.dart","","// 本單\n"]],"sleep":3,"neutral":'"$neutral"'}}'
  go L57; code=$?
  ok "合併後獨立審查拿到增量與前次依據" '[ "$code" = 0 ] && marked L57/2 重驗 incoming && marked L57/2 重驗 prior && grep -q 上游 "$(plan_of L57)/證據/工單-2-測試/主線併入.diff"'
  if [ "$neutral" = true ]; then
    ok "明確無影響，只複核一次" '[ "$(calls L57/2 複核)" = 1 ] && [ -n "$(ev L57 2 reused)" ]'
  else
    ok "未確認無影響，照常第二次複核" '[ "$(calls L57/2 複核)" = 2 ] && [ -z "$(ev L57 2 reused)" ]'
  fi
done

echo "===== L58 Bot 先開事項、稍後才留言；巡查不重複叫醒；已取消不再續跑"
fresh; mk L58 1 1 a.txt
python3 -B - "$S" "$(plan_of L58)" <<'PY'
import sys,os,time,fcntl,json,uuid,runpy
from pathlib import Path
sys.path.insert(0,sys.argv[1])
import dispatch_usage as usage, line
plan=Path(sys.argv[2])
os.environ['ORCA_AGENT_SESSION_ID']='sess_stub'
commands=[]
item=dict(number=71,createdAt=time.time()*1000,status='waiting',version=8)
events=[]
def orca(*args):
    commands.append(args)
    return dict(items=[item],item=item,events=events)
usage.orca=orca
assert not usage.item_of(plan,True)
events.append(dict(kind='commented',data=dict(text='已派 '+plan.name+'：補驗')))
assert usage.item_of(plan)=='71'
assert not any(x[:3]==('bot','item','add') for x in commands)
usage.sync_busy(plan).result()
assert commands[-1]==('bot','item','set','71','--expected-version','8','--status','in-progress')
item.update(question='請確認')
commands.clear()
usage.sync_busy(plan).result()
usage.note(plan,'處理中',status='in-progress').result()
assert not any('--status' in a for a in commands)
item.pop('question')
key=uuid.uuid4().hex
watch=line.WATCH/key
watch.parent.mkdir(parents=True,exist_ok=True)
state=dict(plan=str(plan),id='stub',chat='sess_stub',path=os.getenv('PATH'),cli='',since=0,resumes=0)
line.keep(watch,state)
patrol=runpy.run_path(str(Path(sys.argv[1])/'item-watch.py'))
with (plan/'.line.lock').open('w') as lock:
    fcntl.flock(lock,fcntl.LOCK_EX)
    assert '71' in patrol['live_items']()
    state['paused']=dict(stops={},seen={})
    line.keep(watch,state)
    assert '71' not in patrol['live_items']()
item.update(status='canceled')
(plan/'事件.jsonl').write_text(json.dumps(dict(e='finished',outcome='暫停',at=time.time())))
assert line.check(key)==1 and not watch.exists()
assert ('automations','remove','stub') in commands
PY
code=$?
ok '不重開、按版本校正等待、活躍免巡、暫停可巡、取消回收' '[ "$code" = 0 ]'

echo "===== L59 改單只追加已通過的目視結論，原文必須完全一致"
fresh; mk L59 1 1 a.txt
ctl L59 '{"工單-1-測試":{'"$one"',"review":["阻塞","过"]}}'
go L59
printf '## 目視結論\n- A1 兩張均通過\n' >>"$(plan_of L59)/工單-1-測試.md"
echo '核實本輪 A1 通過' >"$(plan_of L59)/解除阻塞-工單-1-測試.md"
go L59; code=$?
ok "只有目視補充，施工一次、審查兩次" '[ "$code" = 0 ] && [ "$(calls L59/1 施工)$(calls L59/1 驗收)" = 12 ]'

echo "===== L60 三次打回後新增工作，必須先改再驗"
fresh; mk L60 1 1 a.txt
ctl L60 '{"工單-1-測試":{'"$one"',"rework":[["a.txt","a2","a2-返工"]],"review":["打回","打回","打回"]}}'
go L60; code=$?
ok "三退後停止，追加前未寫回" '[ $code = 1 ] && why L60 | grep -q 第三次打回 && untouched'
T="$(plan_of L60)/工單-1-測試.md"
printf '新增施工要求：請修改 a.txt 第五行\n' >>"$T"
ctl L60 '{"工單-1-測試":{"rework":[["a.txt","a5","a5-補做"]],"edits":[["a.txt","a5","a5-補做"]]}}'
go L60; code=$?
ok "同檔新增要求先處理，再驗新成果" '[ $code = 0 ] && grep -q a5-補做 "$REPO/a.txt" && [ "$(calls L60/1 驗收)" = 4 ] && [ "$(modes L60 | cut -d " " -f 7,8)" = "--write-only --single-review" ]'

echo "===== L61 負責程序意外中斷時，已取消的事項不能自動重啟"
fresh; mk L61 1 1 a.txt
python3 -B - "$S" "$(plan_of L61)" <<'PY'
import sys,os,time,json,uuid
from pathlib import Path
sys.path.insert(0,sys.argv[1])
import dispatch_usage as usage, line
plan=Path(sys.argv[2])
(plan/'.orca-事項').write_text('71 自動')
(plan/'事件.jsonl').write_text(json.dumps(dict(e='stage',at=time.time()-120)))
restarts=[]
line.launch=lambda *a:restarts.append(a)
for status in (None,'canceled','in-progress'):
    usage.orca=lambda *a:dict(item=dict(number=71,status=status))
    key=uuid.uuid4().hex
    watch=line.WATCH/key
    watch.parent.mkdir(parents=True,exist_ok=True)
    line.keep(watch,dict(plan=str(plan),id='stub',chat='stub',path=os.getenv('PATH'),cli='',since=0,resumes=0,restarts=0))
    assert line.check(key)==1
    if status is None:
        assert not restarts and json.loads(watch.read_text())['restarts']==0
        watch.unlink()
    elif status=='canceled':
        assert not restarts and not watch.exists()
    else:
        assert len(restarts)==1 and json.loads(watch.read_text())['restarts']==1
        watch.unlink()
PY
code=$?
ok '無 finished 時取消也回收；正常中斷仍允許恢復' '[ "$code" = 0 ]'

echo "===== L62 目視驗收必須有本輪兩圖及對應目視結論"
fresh; mk L62 1 1 a.txt
python3 -B - "$S" "$(plan_of L62)/工單-1-測試.md" <<'PY'
import json,os,struct,subprocess,sys,time,zlib
from pathlib import Path
t=Path(sys.argv[2])
t.write_text(t.read_text().replace('清單內的檔案已照需求修改','與 Figma 設計稿比對像素級外觀'))
review=t.with_name('審查-'+t.name)
approval=t.with_name('解除阻塞-'+t.name)
folder=Path('證據')/t.stem
(t.parent/folder).mkdir(parents=True)
def image(name,c):
    def chunk(k,d):
        return struct.pack('>I',len(d))+k+d+struct.pack('>I',zlib.crc32(k+d))
    path=t.parent/folder/name
    path.write_bytes(b'\x89PNG\r\n\x1a\n'+chunk(b'IHDR',struct.pack('>2I5B',1,1,8,2,0,0,0))+
                     chunk(b'IDAT',zlib.compress(bytes([0,c,c,c])))+chunk(b'IEND',b''))
    return path
ref=image('ref.png',1)
screen=image('screen.png',2)
quote=f'間距一致 `{folder}/ref.png` `{folder}/screen.png`'
def check(yes):
    cmd=[sys.executable,'-B',str(Path(sys.argv[1])/'ticket-quality.py')]
    env=dict(os.environ,TICKET_SLOT='1',TICKET_STATIC='1')
    r=subprocess.run([*cmd,'lint',t],capture_output=True,text=True,env=env)
    assert r.returncode==(0 if yes else 1),(r.stdout,r.stderr)
    rows=json.loads(subprocess.check_output([*cmd,'rows',t],env=env))
    assert bool(rows['passed'])==yes,rows
    if yes:
        assert {str(p) for p in [approval,ref,screen]}<=set(rows['passed']['1']['files'])
review.write_text('过\n- 驗收點 1｜通過｜像素級外觀一致 `git diff`\n')
check(False)
t.write_text(t.read_text().replace('1. 與 Figma','A1. 與 Figma'))
review.write_text('过\n- 驗收點 A1｜通過｜像素級外觀一致 `git diff`\n')
check(False)
review.write_text('过\n- 驗收點 A1｜通過｜負責人目視：'+quote+'\n')
check(False)
approval.write_text('- A2｜通過｜'+quote+'\n')
check(False)
approval.write_text('- A1｜通過｜'+quote+'\n')
check(True)
os.utime(approval,(time.time()-10,)*2)
check(False)
approval.touch()
(t.parent/'事件.jsonl').write_text(json.dumps(dict(e='stage',mode='--write-only',ticket=t.stem,at=time.time()-5)))
os.utime(screen,(time.time()-20,)*2)
check(False)
# 可讀圖時只憑同一驗收會話的逐圖成功紀錄放行
import importlib.util
sys.path.insert(0,sys.argv[1])
import ticket_seal, dispatch_usage
spec=importlib.util.spec_from_file_location('stage',Path(sys.argv[1])/'omp-stage.py')
stage=importlib.util.module_from_spec(spec)
spec.loader.exec_module(stage)
approval.unlink()
os.utime(screen,(time.time()-1,)*2)
(t.parent/'事件.jsonl').write_text(json.dumps(dict(e='stage',mode='--single-review',ticket=t.stem,at=time.time()-2,review_id='visual')))
review.write_text('过\n- 驗收點 A1｜通過｜驗收員目視：'+quote+'\n')
row=dict(plan=str(t.parent.resolve()),ticket=t.stem,stage='驗收',status=0,session='test',review_id='visual',**ticket_seal.snapshot(t))
def direct(ok,**more):
    env=dict(os.environ,TICKET_SLOT='1',TICKET_REVIEW_ID='visual',SAFE_MOBILE_CONFIG='')
    env.update(more)
    cmd=[sys.executable,'-B',str(Path(sys.argv[1])/'ticket-quality.py')]
    assert bool(json.loads(subprocess.check_output([*cmd,'rows',t],env=env))['passed'])==ok
    orig=review.read_text()
    r=subprocess.run([*cmd,'validate',t],capture_output=True,text=True,env=env)
    review.write_text(orig)
    assert r.returncode==(0 if ok else 1),(r.stdout,r.stderr)
msg=dict(timestamp=time.time_ns()//1000000,toolName='read',isError=False,content=[dict(type='image',mimeType='image/png',data='blob:test')])
reads=dict(stage.visual_read(t,str(p),msg) for p in (ref,screen))
assert not stage.visual_read(t,str(ref),dict(msg,isError=True))
for p in (ref,screen):
    dispatch_usage.record(dict(row,session=p.name,visual_reads={str(p):reads[str(p)]}))
direct(False)
dispatch_usage.record(dict(row,visual_reads=reads))
direct(True)
direct(False,SAFE_MOBILE_CONFIG='restricted')
image('screen.png',3)
direct(False)

PY
code=$?
ok '拒絕純文字、缺結論、錯號、換圖、跨輪舊圖，通過時保存三份證據' '[ "$code" = 0 ]'

echo "===== L63 守候時被取消，解除檔不能讓舊工作復活"
fresh; mk L63 1 1 a.txt; ctl L63 '{"工單-1-測試":{'"$one"',"review":["阻塞","过"]}}'
export ORCA_AGENT_SESSION_ID=sess_stub
echo 7 >"$(plan_of L63)/.orca-事項"
LINE_LINGER=15 python3 -B "$S/line.py" run "$(plan_of L63)" --stay >>"$(plan_of L63)/out.txt" 2>&1 & OWNER=$!
finished L63 暫停
echo canceled >"$ROOT/item.status"
echo 條件已滿足 >"$(plan_of L63)/解除阻塞-工單-1-測試.md"
wait "$OWNER"; code=$?
rm -f "$ROOT/item.status"; unset ORCA_AGENT_SESSION_ID
ok "已取消，沒有續跑、重驗或寫回" '[ "$code" = 1 ] && tail -1 "$(plan_of L63)/事件.jsonl" | grep -q 事項已取消 && ! grep -q resumed.*by "$(plan_of L63)/事件.jsonl" && [ "$(calls L63/1 驗收)" = 1 ] && [ "$(head -1 "$REPO/a.txt")" = a1 ]'

echo "===== L64 補充說明後的驗收點不能遺失，打回附錄不列入驗收"
fresh; mk L64 1 1 a.txt
T="$(plan_of L64)/工單-1-測試.md"
python3 -B - "$T" <<'PY'
from pathlib import Path
import sys
t=Path(sys.argv[1])
t.write_text(t.read_text().replace('## 驗收點','## 第 1 輪審查後總監補\n已補清單\n\n## 驗收點')+
             '2. 補做的第二項\n\n## 第 1 輪打回，只修本單範圍\n## 驗收點\n1. 舊審查內容\n')
PY
printf '过\n- 驗收點 1｜通過｜`git diff`\n' >"$(dirname "$T")/審查-工單-1-測試.md"
ok '仍有兩個驗收點，缺第二點不得判過' '[ "$(python3 -B "$S/ticket-quality.py" points "$T")" = 2 ] && TICKET_SLOT=1 python3 -B "$S/ticket-quality.py" lint "$T" | grep -Fq "缺驗收點 [2]"'
printf '# 工單\n## 驗收點\n無編號\n' >"$T"
ok '驗收點解析為零時不按空清單通過' 'TICKET_SLOT=1 python3 -B "$S/ticket-quality.py" lint "$T" | grep -q 未能讀取工單驗收點'

echo "===== L65 對照表路徑含 figma對齊 不觸發目視，正文要求仍要兩圖"
fresh; mk L65 1 1 a.txt
T="$(plan_of L65)/工單-1-測試.md"
python3 -B - "$S" "$T" <<'PY'
from pathlib import Path
import sys,os,subprocess
t=Path(sys.argv[2])
head=t.read_text().split('## 驗收點')[0]+'## 驗收點\n1. '
review=t.with_name('審查-'+t.name)
review.write_text('过\n- 驗收點 1｜通過｜已核實 `git diff`\n')
for point,visual in [
    ('`.tmp/evidence/figma對齊/01/對照表.md` 存在，逐項列出尺寸差',False),
    ('8 幀每幀一張對比圖 `.tmp/evidence/figma對齊/07/對比-<設計稿檔名>`',False),
    ('核對 證據/figma對齊/圖.png 的檔名',False),
    ('和 Figma 對齊，附 `.tmp/evidence/figma對齊/01/圖.png`',True),
    ('請依 `Figma` 比對外觀，需目視',True),
    ('`像素級還原`，附 `圖.png`',True)]:
    t.write_text(head+point+'\n')
    run=subprocess.run([sys.executable,'-B',str(Path(sys.argv[1])/'ticket-quality.py'),'lint',t],
        env=dict(os.environ,TICKET_SLOT='1'),capture_output=True,text=True)
    assert run.returncode==(1 if visual else 0) and ('目視證據不足' in run.stdout)==visual,(point,run.stdout,run.stderr)
PY
ok_code=$?
ok '路徑不觸發，正文及反引號內明列目視仍必須核圖' '[ "$ok_code" = 0 ]'

echo "===== L66 施工回執明列缺口先補做，仍未達成或環境阻塞不上驗收"
unset ORCA_AGENT_SESSION_ID ORCA_CLI_COMMAND
fresh; mk L66 1 1 a.txt
ctl L66 '{"工單-1-測試":{'"$one"',"receipts":["6. 假數據：未做。","施工交付：完成"]}}'
go L66; code=$?
ok "補做一次後才驗收一次" '[ $code = 0 ] && [ "$(calls L66/1 施工)$(calls L66/1 續做)$(calls L66/1 驗收)" = 111 ] && [ -n "$(ev L66 1 applied)" ]'
fresh; mk L66B 1 1 a.txt
ctl L66B '{"工單-1-測試":{'"$one"',"receipts":["施工交付：待補做（缺對照表）"]}}'
go L66B; code=$?
ok "缺口仍在不送驗，不無限重試" '[ $code = 1 ] && [ "$(calls L66B/1 續做)$(calls L66B/1 驗收)" = 10 ] && [ -z "$(ev L66B 1 merged)" ]'
fresh; mk L66C 1 1 a.txt
ctl L66C '{"工單-1-測試":{'"$one"',"receipts":["施工交付：阻塞（等待環境）"]}}'
go L66C; code=$?
ok "外部阻塞不空轉" '[ $code = 1 ] && [ "$(calls L66C/1 續做)$(calls L66C/1 驗收)" = 00 ]'

python3 -B - "$S" "$(plan_of L66C)" <<'PY'
import sys
from pathlib import Path
from types import SimpleNamespace
sys.path.insert(0,sys.argv[1])
import line
plan=Path(sys.argv[2])
t=line.parse(plan)[0]
with t.path.open('a') as f:
    f.write("\n2. `.tmp/evidence/01/對照表.md` 存在\n")
slot=SimpleNamespace(path=plan)
r=t.beside('回執-')
saved=plan/'證據'/t.path.stem/'對照表.md'
saved.parent.mkdir(parents=True,exist_ok=True)
saved.write_text('有效檔案')
r.write_text('證據/其他工單/對照表.md')
assert line.Owner.outstanding(t,slot)
r.write_text(f'證據目錄 `{saved.parent}/` 內 `{saved.name}`')
assert not line.Owner.outstanding(t,slot)
r.write_text(str(saved.relative_to(plan)))
assert not line.Owner.outstanding(t,slot)
alias=f'證據目錄 E = {saved.parent}/\n1. 對照表：`E/{saved.name}`'
r.write_text(alias)
assert not line.Owner.outstanding(t,slot)
for wrong in (alias.replace('E/', 'X/'), alias.replace(t.path.stem,'其他工單'), alias+'\n證據目錄 E = 另一處'):
    r.write_text(wrong)
    assert '回執缺本單證據路徑' in line.Owner.outstanding(t,slot)
explicit=f'E={saved.parent}\n1. 對照表：`$E/{saved.name}`'
r.write_text(explicit)
assert not line.Owner.outstanding(t,slot)
for wrong in (explicit.replace('$E/', '$X/'), explicit.replace(t.path.stem, '其他工單'),
              explicit+'\n證據目錄 E = 別單', explicit.replace('$E/', '$E/../'),
              explicit.replace('.md`', '.md.bak`'), explicit.replace('E=', 'E=$(pwd)/')):
    r.write_text(wrong)
    assert '回執缺本單證據路徑' in line.Owner.outstanding(t,slot)
r.write_text(alias)
saved.write_text('')
assert line.Owner.outstanding(t,slot)
PY
rc=$?
ok '工單指定暫存取證路徑，只認回執列明的本單非空證據' '[ "$rc" = 0 ]'

echo "===== L67 跨倉不連坐、指定前置有效、回報失敗不能吞掉結案"
fresh; mk L67 1 1 a.txt; mk L67 2 2 b.txt; EXTRA='- 前置工單：1' mk L67 3 2 c.txt
python3 -B - "$S" "$(plan_of L67)" <<'PY'
import os,sys
from pathlib import Path
sys.path.insert(0,sys.argv[1])
import line,dispatch_usage as usage
plan=Path(sys.argv[2])
one=next(plan.glob('工單-1-*.md'))
a=line.parse(plan)[0]
repo=a.repo.with_name('other')
repo.mkdir()
one.write_text(one.read_text().replace(str(a.repo),str(repo)))
a,b,c=line.parse(plan)
deps=line.dependencies([a,b,c])
assert not deps[b.key] and deps[c.key]==[a]
os.environ['ORCA_AGENT_SESSION_ID']='stub'
(plan/'.orca-事項').write_text('17 自動')
events=[]
def mock(*args):
    events.append(args)
    if args[2]=='comment':
        return None
    if args[2]=='show':
        return dict(item=dict(number=17,version=2,status='in_progress'))
    if args[2]=='set':
        return None if sum(a[2]=='set' for a in events)==1 else {}
    raise AssertionError(args)
usage.orca=mock
usage.note(plan,'開工').result()
usage.note(plan,'完成',status='done',final=True).result()
assert len([a for a in events if 'done' in a])==2
PY
code=$?
ok "跨倉依賴與最終狀態獨立重試" '[ $code = 0 ]'

echo "===== L68 上機不接受舊驗收、寫報告和零操作"
fresh flutter device; EXTRA='- 上機：必須' mk L68 1 1 lib/a.dart
ctl L68 '{"工單-1-測試":{"edits":[["lib/a.dart","","// 說明\n"]],"calls":[["bash",{"command":"echo mcp__dart_get_runtime_errors"},true]]}}'
row "$(plan_of L68)" '{"errors":1,"tree":1,"other":0}'
go L68; code=$?
ok "舊驗收有操作，本輪只有報告文字，未寫回" '[ $code = 1 ] && [ -z "$(ev L68 1 applied)" ] && why L68 | grep -q 本輪有效上機操作'

echo "===== L69 等槽位仍屬未開工，保留等待原因並重新讀取變更"
unset ORCA_AGENT_SESSION_ID ORCA_CLI_COMMAND
fresh
for n in 1 2 3 4; do f=$(echo a b c d | cut -d' ' -f$n); mk L69 $n 1 "$f.txt"; done
ctl L69 '{"工單-1-測試":{"sleep":4,"edits":[["a.txt","","x\n"]]},"工單-2-測試":{"sleep":4,"edits":[["b.txt","","x\n"]]},"工單-3-測試":{"sleep":4,"edits":[["c.txt","","x\n"]]},"工單-4-測試":{"edits":[["e.txt","","edited\n"]]}}'
bg_go L69
for n in $(seq 1 50); do
  [ -n "$(ev L69 4 waiting)" ] && break
  sleep .05
done
mk L69 4 1 e.txt
wait "$OWNER"; code=$?
ok '槽位等待只記一次，能看到等待原因' '[ "$(jq -r "select(.ticket==\"工單-4-測試\" and .e==\"waiting\" and (.on|contains(\"槽位\"))) | .e" "$(plan_of L69)/事件.jsonl" | wc -l | tr -d " ")" = 1 ]'
ok '未佔槽前修改清單，只施工一次並寫回新檔' '[ "$code" = 0 ] && [ -n "$(jq -r "select(.e==\"replanned\")|.at" "$(plan_of L69)/事件.jsonl")" ] && [ "$(calls L69/4 施工)" = 1 ] && grep -q edited "$REPO/e.txt"'

echo "===== L70 助手自動加上的環境設定不影響 MCP 成功計數，失敗或複合命令仍不算"
python3 -B - "$S" <<'PY'
import io,json,runpy,sys
from types import SimpleNamespace
sys.path.insert(0,sys.argv[1])
count=runpy.run_path(sys.argv[1]+'/omp-stage.py')['dart_count']
prefix="export WILL_GIT_GRANT=none\nexport TMPDIR='/home/test/project/T/repo/var'; mkdir -p \"$TMPDIR\"\n\n"
errors="mcp__dart_get_runtime_errors"
tree="mcp__dart_widget_inspector get_widget_tree --summaryOnly true > widget-tree.json"
def read(cmd,output='No runtime errors found.',**extra):
    call=dict(id='a',type='toolCall',name='bash',arguments=dict(command=prefix+cmd))
    result=dict(role='toolResult',toolCallId='a',content=[dict(type='text',text=output)],**extra)
    text='\n'.join(json.dumps(dict(message=x)) for x in [dict(role='assistant',content=[call]),result])
    return count(SimpleNamespace(open=lambda:io.StringIO(text)))[0]
assert read(errors)['errors']==1 and read(tree,'(no output, exit code 0)')['tree']==1
tree_json="mcp__dart_widget_inspector -j '"+json.dumps(dict(command='get_widget_tree',summaryOnly=True))+"'"
assert read(tree_json,'{"root":"App"}')['tree']==1
assert read(tree_json+' > tree.json','(no output, exit code 0)')['tree']==1
assert read(tree_json.replace('"command"', '"description"'))['tree']==0
assert not any(read(tree_json, isError=True).values())
for cmd in (tree_json+' | head',tree_json+' --help',"mcp__dart_widget_inspector -j '{'","mcp__dart_widget_inspector -j '[]'",'echo '+errors,errors+'; true',tree+' | wc -c',errors+' 2>&1 | head -20','export X=y\n'+tree,errors+' --help'):
    assert not any(read(cmd).values())
for bad in (read(errors,'Not connected to the Dart Tooling Daemon (DTD)'),read(errors,'No URI provided'),read(tree,'(no output, exit code 1)'),read(errors,isError=True),read(errors,details={'exitCode':1})):
    assert not any(bad.values())
PY
code=$?
ok "只認單次成功讀錯、讀樹，排除偽輸出和失敗" '[ "$code" = 0 ]'

echo "===== L71 新驗收開始後，不能拿先前的通過配上較新的阻塞結論"
python3 -B - "$S" <<'PY'
import sys
sys.path.insert(0,sys.argv[1])
import line
owner=line.Owner.__new__(line.Owner)
old=[dict(e='reviewed',verdict='過',sha='a',commit='v1',review_id='one'),dict(e='passed',commit='v1')]
def approved(*extra):
    owner.rows=lambda:[dict(ticket='t',**r) for r in old+list(extra)]
    return owner.past()['t'].get('approved')
latest=dict(e='reviewed',verdict='阻塞',sha='b',commit='v1',review_id='two')
passed=dict(e='passed',commit='v1',review_id='two',sha='b')
assert approved() and not approved(latest) and not approved(latest,passed)
latest['verdict']='過'
assert not approved(latest) and approved(latest,passed)
assert not approved(latest,dict(passed,review_id='one')) and not approved(latest,dict(passed,sha='a'))
assert approved(latest,passed,dict(e='passed',commit='v2',merged_main=True))
PY
code=$?
ok "僅可沿用同一輪、同一工單版本的有效驗收" '[ "$code" = 0 ]'

echo "===== L72 收尾移目錄前的加單要接手，剩餘單仍外部阻塞時正確標示等待"
fresh; mk L72 1 1
python3 -B - "$S" "$(plan_of L72)" <<'PY'
import sys
from pathlib import Path
from unittest.mock import Mock,patch
sys.path.insert(0,sys.argv[1])
import line
p=Path(sys.argv[2])
first=next(p.glob('工單-1-*.md'))
o=line.Owner(p);o.nudged=False
o.work=Mock(return_value='done')
move=Path.rename
def add(src,dest):
    if src==p and o.work.call_count==1:
        (src/first.name.replace('-1-','-2-')).write_text(first.read_text())
        o.nudged=True
    return move(src,dest)
with patch.object(line,'Shadow') as s,patch.object(Path,'rename',add),patch.object(line.dispatch_usage,'note',return_value=None) as note:
    s.return_value.ensure.return_value=[]
    s.return_value.ready.return_value=None
    assert o.round({})==(2,2) and o.work.call_count==2
    assert sum(e['e']=='finished' for e in o.rows())==1
    assert [r.kwargs.get('status') for r in note.call_args_list].count('done')==1
    o.stops={'工單-2':True};o.said=['停下 工單-2：維持原結論']
    with patch.object(o,'summary'):
        o.report(1,2)
        assert note.call_args.kwargs['status']=='waiting'
        o.stops['工單-1']=False
        o.report(0,2)
        assert note.call_args.kwargs['status']=='in-progress'
PY
code=$?
ok '最後一張加單不漏接，只完成一次；等待原因不從文字猜' '[ "$code" = 0 ]'

echo "===== L73 排隊中改成無效前置，釋放預約，修正後只重排該單"
fresh; mk L73 1 1 a.txt; mk L73 2 1 b.txt
python3 -B - "$S" "$(plan_of L73)" <<'PY'
import sys
from pathlib import Path
from unittest.mock import Mock,patch
sys.path.insert(0,sys.argv[1])
import line
o=line.Owner(Path(sys.argv[2]));o.nudged=False
q=line.Round(o,{})
with patch.object(line,'Shadow') as s,patch.object(line,'item_status',return_value='in_progress'):
    sh=s.return_value
    sh.ensure.return_value=[]
    sh.ready.return_value=None
    sh.claim.return_value=None
    q.admit(q.read())
    pool=Mock()
    q.launch(pool,{})
    a,b=q.pending
    text=a.path.read_text()
    a.path.write_text('- 前置工單：9\n'+text)
    q.follow()
    assert q.pending==[b] and q.state[a.key]=='stopped' and not pool.submit.called
    sh.finish.assert_called_once_with(a.key)
    a.path.write_text(text)
    q.follow();q.follow()
    assert set(q.pending)=={a,b} and not o.stops and not q.unread
PY
code=$?
ok '不使用已作廢的清單，不讓無效工單持續搶槽' '[ "$code" = 0 ]'

echo "===== L74 目錄證據排除腳本產物，直接列出的檔案和實際交付仍須逐一吻合"
unset ORCA_AGENT_SESSION_ID ORCA_CLI_COMMAND
fresh; mk L74 1 1 a.txt
python3 -B - "$S" "$(plan_of L74)" <<'PY'
import sys
from pathlib import Path
from types import SimpleNamespace
sys.path.insert(0,sys.argv[1])
import line,ticket_seal
p=Path(sys.argv[2]); t=line.parse(p)[0]; o=line.Owner(p)
slot=SimpleNamespace(path=t.repo)
root=p/'證據'/t.path.stem
root.mkdir(parents=True)
image=root/'對比.png'; image.write_bytes(b'original')
log=root/'run.log'; log.write_text('started')
def review(path):
    t.beside('審查-').write_text(f'過\n- 驗收點 1｜通過｜證據在 {path.relative_to(p)}\n')
    rows=o.asked(t,slot)['passed']
    assert rows['1']['files'][str(path)]
    return dict(points=rows)
def valid(r):return '1' in o.carried(t,slot,r,incoming=True)[0]
folder,explicit=review(root),review(log)
assert valid(folder) and valid(explicit)
legacy=ticket_seal.fingerprint(root)
assert ticket_seal.matches(root,legacy,t.path)
for name in ('送驗.diff','主線併入.diff','run.pid','vm.uri','run.log','run-失敗1.log','run-失敗2.log','run-失敗3.log'):
    (root/name).write_text('changed')
assert valid(folder) and not valid(explicit)
assert not ticket_seal.matches(root,legacy,t.path)
nested=root/'附錄';nested.mkdir()
for f in (nested/'run.log',root/'驗證.log',root/'自訂.diff',root/'新圖.png'):
    f.write_text('evidence')
    assert not valid(folder)
    f.unlink()
assert valid(folder)
image.write_bytes(b'changed')
assert not valid(folder)
image.unlink()
assert not valid(folder)
PY
code=$?
ok '主線併入與執行紀錄不改變圖證；明列日誌、子目錄、自訂檔與圖片仍受保護' '[ "$code" = 0 ]'

echo "===== L75 補件時一次列明施工缺口、必交檔與本輪上機，補做只用原有額度"
fresh flutter device; EXTRA='- 施工上機：是' mk L75 1 1 lib/a.dart
printf '2. `.tmp/evidence/對照表.md` 存在\n3. `證據/補圖.png` 必須存在\n' >>"$(plan_of L75)/工單-1-測試.md"
ctl L75 '{"工單-1-測試":{"edits":[["lib/a.dart","","// 改動\n"]],"receipts":["**施工交付：待補做（量測）**\n2. 截圖未完成：未做。","施工交付：完成"]}}'
go L75; code=$?
gaps=$(jq -rs '[.[] | select(.e=="incomplete")][0].why' "$(plan_of L75)/事件.jsonl")
ok '第一輪同時指出回執、兩份必交檔和上機，不放行未補齊的施工' '[ "$code" = 1 ] && [[ "$gaps" == *量測* && "$gaps" == *截圖* && "$gaps" == *對照表.md* && "$gaps" == *補圖.png* && "$gaps" == *缺本輪有效上機證據* ]] && [ "$(calls L75/1 續做)$(calls L75/1 驗收)" = 10 ]'
fresh flutter device; EXTRA='- 施工上機：是' mk L75B 1 1 lib/a.dart
ctl L75B '{"工單-1-測試":{"edits":[["lib/a.dart","","// 改動\n"]],"receipts":["施工交付：待補做（量測）","施工交付：完成"],"retry_calls":[["safe_mobile",{"action":"screen","app":"App"},true]],"calls":[["mcp__dart_get_runtime_errors",{},true],["mcp__dart_widget_inspector",{"command":"get_widget_tree"},true]]}}'
go L75B; code=$?
ok '補做成功有本輪操作才送驗一次' '[ "$code" = 0 ] && [ "$(calls L75B/1 續做)$(calls L75B/1 驗收)" = 11 ] && grep -q "缺本輪有效上機證據" "$(plan_of L75B)/事件.jsonl"'

echo "===== L76 只有活躍或仍可排的工單才校正總事項，通知不讓 Bot 改等待"
fresh; mk L76 1 1 a.txt
python3 -B - "$S" "$(plan_of L76)" <<'PY'
import sys,os
from pathlib import Path
from unittest.mock import patch
sys.path.insert(0,sys.argv[1])
import line
p=Path(sys.argv[2]); t=line.parse(p)[0]; o=line.Owner(p);o.nudged=False
with patch.dict(os.environ,ORCA_AGENT_SESSION_ID='sess_stub'),patch.object(line.dispatch_usage.notes,'submit') as post:
    o.alert(t,[])
    text=post.call_args.args[1][-1]
    assert 'in-progress' in text and 'waiting' in text
    assert '不開 ask' in text and '延期' in text and '授權' in text
    name=t.path.stem
    o.resume_counts[name]=line.SETTINGS['resumes']
    o.alert(t,[])
    text=post.call_args.args[1][-1]
    assert '已達上限' in text and 'plan-run.sh' in text and '會自動續跑' not in text
    assert '返工次數另計' in text and '本輪補件' in text and '所有停單' in text and '原需求目錄' in text
    assert '手動續跑' in line.SAY['resumed'](None,dict(by=['手動 start'],count=38))
    assert '自動續跑' in line.SAY['resumed'](None,dict(by=[name],count=39))
with patch.object(o,'summary'),patch.object(line.dispatch_usage,'note'),patch.object(line.subprocess,'run') as send:
    o.stops={name:True}
    o.report(0,1)
    text=send.call_args.args[0][-1]
    assert '已達上限' in text and '會自動續跑' not in text and text.count('plan-run.sh')==1
    o.stops['工單-2']=True
    o.report(0,2)
    text=send.call_args.args[0][-1]
    assert name in text and '未達上限' in text and '會自動續跑' in text and text.count('plan-run.sh')==1
    assert '本輪補件' in text and '返工次數另計' in text
    o.stops.clear()
    o.report(0,1,'工單格式不正確')
    assert '會自動續跑' not in send.call_args.args[0][-1]
    o.report(1,1)
    assert 'plan-run.sh' not in send.call_args.args[0][-1]
o.resume_counts.clear()
with patch.object(line,'Shadow') as s,patch.object(line.dispatch_usage,'note',return_value=None) as note, \
     patch.object(line.dispatch_usage,'sync_busy') as sync,patch.object(line.time,'monotonic',side_effect=lambda:next(clock)), \
     patch.object(line.time,'sleep',side_effect=InterruptedError):
    clock=iter(range(0,10000,65))
    s.return_value.ensure.return_value=[]
    s.return_value.ready.return_value=None
    s.return_value.claim.return_value=None
    try:line.Round(o,{}).run()
    except InterruptedError:pass
    sync.assert_called_once_with(p)
    sync.reset_mock()
    assert line.Round(o,{t.path.stem:True}).run()==(0,1)
    sync.assert_not_called()
    o.log('resumed',by=[t.path.stem],count=1)
    assert note.call_args.kwargs['status']=='in-progress'
PY
code=$?
ok '局部與整輪停單按各單上限說明續跑方式，等槽保持進行，整輪阻塞不校正' '[ "$code" = 0 ]'

echo "===== L77 Flutter 真機路徑明列 Android 啟動，漏填表頭仍要核本輪上機"
fresh flutter; mk L77 1 1 lib/a.dart
python3 -B - "$S" "$(plan_of L77)" <<'PY'
import os, runpy, sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
import line, dispatch_usage
stage = runpy.run_path(sys.argv[1] + '/omp-stage.py')
p = Path(sys.argv[2])
t = next(p.glob('工單-*.md'))
base = t.read_text()
route = '\n## 真機路徑\n- Android：模擬器冷啟動，`flutter run -d <id>`，核對首頁介面\n'
os.environ.update(TICKET_REVIEW_ID='native', TICKET_SESSION='')
t.write_text(base + route)
ticket = line.parse(p)[0]
assert ticket.onsite == 'must' and not ticket.device
assert stage['dart_check'](t) == 1
row = dict(plan=str(p.resolve()), ticket=t.stem, stage='驗收', status=0)
dispatch_usage.record(dict(row, review_id='prior', dart={'errors': 1, 'tree': 1}))
dispatch_usage.record(dict(row, review_id='native', web_only=True, mobile_ok=1))
assert stage['dart_missing'](t) == ['本輪有效上機操作']
dispatch_usage.record(dict(row, review_id='native', mobile_ok=1))
assert stage['dart_missing'](t) == ['讀執行期錯誤', '讀 Widget 樹']
dispatch_usage.record(dict(row, review_id='native', dart={'errors': 1, 'tree': 1}))
assert stage['dart_check'](t) == 0
for extra in ('- 裝置：不上機\n' + route, '- 平台：H5\n' + route, '\n## 第 2 輪\n' + route,
              route.replace('真機路徑','參考'), route.replace('<id>','chrome'),
              route.replace('模擬器','可選，模擬器'), route.replace('模擬器','不用上機，模擬器')):
    t.write_text(base + extra)
    assert not stage['required_device'](t.read_text()), extra
    assert line.parse(p)[0].onsite != 'must', extra
(ticket.repo/'pubspec.yaml').unlink()
t.write_text(base + route)
assert not line.parse(p)[0].onsite and not stage['dart_missing'](t)
PY
code=$?
ok '明列 Android 啟動只要求驗收上機，舊輪、網頁或缺 Dart 證據不放行，排除靜態、參考與非 Flutter' '[ "$code" = 0 ]'

echo "===== L78 唯讀搜尋原倉忽略目錄，槽位沒有此目錄，省略尾斜線也應認得"
fresh; mkdir -p "$REPO/.tmp" "$ROOT/empty-slot"
git -C "$ROOT/empty-slot" init -q
printf '.tmp/\n' >> "$ROOT/empty-slot/.git/info/exclude"
python3 -B - "$S" "$REPO" "$ROOT/empty-slot" <<'PY'
import re, runpy, sys
from pathlib import Path
sys.path.insert(0, sys.argv[1])
stage = runpy.run_path(sys.argv[1] + '/omp-stage.py')
real, tree = map(Path, sys.argv[2:])
def touch(command):
    return stage['real_use'](dict(name='bash', arguments=dict(command=command)), re.escape(str(real)), real, tree)
assert touch(f'grep -rln "layers" {real}/.tmp 2>/dev/null | head') is None
assert touch(f'grep -rln "layers" {real}/.tmp/') is None
assert touch(f'cp a.txt {real}/.tmp') == 'real'
assert touch(f'cat {real}/a.txt') == 'real'
assert touch(f'grep x {real}/.tmp/../a.txt') == 'real'
assert touch(f'grep x {real}/.tmp; cp a.txt {real}/.tmp/b.txt') == 'real'
assert touch(f'grep x {real}/.tmp/unknown; cat {real}/a.txt') == 'real'
assert touch(f'grep x {real}/.tmp2') == 'real'
PY
code=$?
ok '不攔唯讀搜尋忽略目錄，原倉寫入、讀原始碼與返回上層仍要攔' '[ "$code" = 0 ]'

echo "===== L79 本單對照表保留指定子目錄，必須核對回執中的實際路徑"
fresh; mk L79 1 1 a.txt
python3 -B - "$S" "$(plan_of L79)" <<'PY'
import sys
from pathlib import Path
from types import SimpleNamespace
sys.path.insert(0, sys.argv[1])
import line
p = Path(sys.argv[2])
t = line.parse(p)[0]
with t.path.open('a') as f:
    f.write('\n2. `.tmp/evidence/layout/09/對照表.md` 存在\n')
slot = SimpleNamespace(path=p)
r = t.beside('回執-')
root = p/'證據'/t.path.stem
table = root/'layout'/'對照表.md'
table.parent.mkdir(parents=True, exist_ok=True)
table.write_text('證據')
def gaps(text):
    r.write_text(text)
    return line.Owner.outstanding(t, slot)
ref = f'`{table}`'
assert not gaps(ref)
assert not gaps(f'`{table.relative_to(p)}`')
assert '待補做' in gaps('施工交付：待補做（未核色）\n' + ref)
assert gaps(ref.replace(t.path.stem, '另一張單')) and gaps(ref.replace('.md', '.md.bak'))
assert gaps('只有同名檔 `對照表.md`')
table.write_text('')
assert gaps(ref)
table.unlink()
other = p/'別單.md'
other.write_text('其他證據')
table.symlink_to(other)
assert gaps(ref)
PY
code=$?
ok '接受本單回執精確引用的子路徑，仍攔缺項、別單、同名、空檔和外連' '[ "$code" = 0 ]'

echo "===== L80 安裝依賴重生 macOS 註冊檔，不把工具變動夾進施工，保留原本內容"
fresh flutter; mk L80 1 1 lib/a.dart
reg=macos/Flutter/GeneratedPluginRegistrant.swift
mkdir -p "$REPO/macos/Flutter"
printf '//\n//  Generated file. Do not edit.\n//\n// 既有內容\n' > "$REPO/$reg"
ctl L80 '{"工單-1-測試":{"edits":[["lib/a.dart","","// 甲\n"]]}}'
go L80; code=$?
SLOT="$HOME/project/T/.wt-repo-1"
ok 'pub get 的生成檔不混入本單，僅交付 a.dart' '[ "$code" = 0 ] && cmp "$REPO/$reg" "$SLOT/$reg" && grep -q 既有內容 "$REPO/$reg" && grep -q 甲 "$REPO/lib/a.dart"'
fresh flutter; mk L80B 1 1 lib/a.dart
mkdir -p "$REPO/macos/Flutter"
printf '//\n//  Generated file. Do not edit.\n//\n' > "$REPO/$reg"
ctl L80B '{"工單-1-測試":{"edits":[["lib/a.dart","","// 甲\n"],["macos/Flutter/GeneratedPluginRegistrant.swift","","// 工人改動\n"]]}}'
go L80B; code=$?
ok '工人另改同名註冊檔仍按清單外攔下' '[ "$code" = 1 ] && why L80B | grep -q "改了清單外的檔：macos/Flutter/GeneratedPluginRegistrant.swift" && ! grep -q 工人改動 "$REPO/$reg"'

python3 -B - "$S" "$HOME/project/T/.wt-repo-1" <<'PY'
import os, sys
from pathlib import Path
sys.path.insert(0,sys.argv[1])
from ticket_seal import slot_pub_flags
os.chdir(sys.argv[2])
config = Path('.dart_tool/package_config.json')
os.environ.update(TICKET_REVIEW_TREE=os.getcwd(), TICKET_SLOT='1')
os.utime(config, (2000000010,2000000010))
assert slot_pub_flags() == ['--no-pub']
os.environ['TICKET_SLOT'] = ''
assert not slot_pub_flags()
os.environ['TICKET_SLOT'] = '1'
os.utime('pubspec.yaml', (2000000020,2000000020))
assert not slot_pub_flags()
PY
code=$?
ok '已備妥依賴的槽位才免重裝，原倉和依賴有變時保留正常行為' '[ "$code" = 0 ]'

echo "===== L81 工單明列 verify 退出碼 0，以本輪槽位為準，不能拿零個 error 代替"
fresh flutter
POINT='`node scripts/verify.mjs repo` 退出碼 0；`git diff` 只含清單檔案' mk L81 1 1 lib/a.dart
ctl L81 '{"工單-1-測試":{"edits":[["lib/a.dart","","// INFO_ONLY\n"]]}}'
go L81; code=$?
ok '只有 info 但 verify 退出碼 1，審查員判過仍不寫回，不重派審查' '[ "$code" = 1 ] && ! grep -q INFO_ONLY "$REPO/lib/a.dart" && [ "$(calls L81/1 驗收)" = 1 ] && grep -q "verify 退出碼 1" "$(plan_of L81)/審查-工單-1-測試.md" && [ "$(grep -c "^分析本單改動" "$(plan_of L81)/工單-1-測試.run.log")" = 1 ]'
python3 -B - "$S" "$(plan_of L81)" <<'PY'
import sys
from pathlib import Path
from types import SimpleNamespace
sys.path.insert(0,sys.argv[1])
import line
plan=Path(sys.argv[2]); owner=line.Owner(plan); ticket=line.parse(plan)[0]
slot=SimpleNamespace(path=ticket.repo)
report=owner.asked(ticket,slot)
assert set(report['passed'])=={'1'},report
old={'points':{'2':dict(point=report['points'][1],line='驗收點 2｜通過｜`ticket-quality.py verify` 0 error',files={})}}
assert not owner.carried(ticket,slot,old,incoming=True)[0]
PY
code=$?
ok '排除嚴格退出碼舊結論，其餘有效行可沿用' '[ "$code" = 0 ]'
fresh flutter
POINT='`node scripts/verify.mjs repo`，退出码为 0' mk L81B 1 1 lib/a.dart
ctl L81B '{"工單-1-測試":{"edits":[["lib/a.dart","","// OK\n"]]}}'
go L81B; code=$?
ok '退出碼 0 正常放行，留本輪結果' '[ "$code" = 0 ] && grep -q "^verify 退出碼 0$" "$(plan_of L81B)/工單-1-測試.run.log" && grep -q OK "$REPO/lib/a.dart"'
fresh flutter
POINT='`node scripts/verify.mjs repo` 0 error；`git diff --check` 退出碼 0' mk L81C 1 1 lib/a.dart
ctl L81C '{"工單-1-測試":{"checks":[["git diff --check",0]],"edits":[["lib/a.dart","","// INFO_ONLY\n"]]}}'
go L81C; code=$?
ok '只要求 verify 零個 error 不加退出碼條件，其他命令不受影響' '[ "$code" = 0 ] && ! grep -q "^verify 退出碼 " "$(plan_of L81C)/工單-1-測試.run.log" && grep -q INFO_ONLY "$REPO/lib/a.dart"'

echo "===== L82 回執用證據目錄別名，只在唯一宣告本單目錄且明列檔案時採認"
fresh; mk L82 1 1 a.txt
python3 -B - "$S" "$(plan_of L82)" <<'PY'
import sys
from pathlib import Path
from types import SimpleNamespace
sys.path.insert(0,sys.argv[1])
import line
p=Path(sys.argv[2])
t=line.parse(p)[0]
with t.path.open('a') as f:
    f.write('\n2. `.tmp/evidence/design/12/對照表.md` 存在\n')
slot=SimpleNamespace(path=p)
r=t.beside('回執-')
table=p/'證據'/t.path.stem/'對照表.md'
table.parent.mkdir(parents=True)
table.write_text('本單量測')
def gaps(text):
    r.write_text('施工交付：完成\n'+text)
    return line.Owner.outstanding(t,slot)
alias=f'證據目錄（下稱「證據目錄」）：`{table.parent}/`\n1. 對照表：`證據目錄/對照表.md`'
assert not gaps(alias)
assert not gaps(alias.replace('（下稱「證據目錄」）','').replace('證據目錄','证据目录'))
assert not gaps(str(table)) and not gaps(str(table.relative_to(p)))
assert not gaps(f'驗收點 1：{table}（19 幀）')
assert not gaps(f'證據目錄：`{table.parent}/`（下稱證據目錄）\n1. `證據目錄/對照表.md`')
assert not gaps(f'`{table.parent}/量測.txt`、`對照表.md`（已補）')
for bad in (alias.splitlines()[1],alias.replace(t.path.stem,'別張單'),alias+'\n證據目錄：其他地方',
            alias.replace('目錄/','目錄/../'),alias.replace('目錄/','別的目錄/'),
            alias.replace('.md`','.md.bak`'),str(table)+'.bak',str(p/'其他'/'證據'/t.path.stem/table.name),
            f'證據目錄：{table.parent}/\n- 對照表.md 的第一至四節未重寫'):
    assert '回執缺本單證據路徑' in gaps(bad),bad
assert '待補做' in gaps(alias+'\n施工交付：待補做（缺本輪量測）')
relative=table.relative_to(p)
with t.path.open('a') as f:
    f.write(f'\n3. `{relative}` 存在\n')
claim=f'1. 驗收點 3：`{relative}` 已存在，但尚未按裁決 2、3 更新（待上機）'
assert '必交檔未更新' in gaps(claim)
assert '必交檔未更新' in gaps(f'`{table}` 已存在，但尚未更新')
assert not gaps(f'`{relative}` 已存在，已按裁決更新；獨立驗收另上機。')
assert not gaps(f'`{relative}` 已存在，但尚未上機，交獨立驗收。')
assert not gaps(f'`{relative}` 已存在。另有 `舊表.md` 已存在，但尚未更新。')
assert not gaps(f'`{relative}` 已存在，上一輪未更新，本輪已更新。')
table.write_text('')
assert gaps(alias)
table.unlink()
other=table.with_name('舊表.md')
other.write_text('其他版本')
table.symlink_to(other)
assert gaps(alias)
PY
code=$?
ok '只認本單明列的證據，拒絕未定義、混淆目錄、裸檔名、錯誤副檔名、空檔及連結' '[ "$code" = 0 ]'

echo "===== L83 打回後工人仍照舊裁決不改碼、不上機，不能拿前幾輪的差異原樣再驗"
stale='施工交付：完成（本輪依先前裁決不改代碼、不上機；上機量測為第 3 輪成果）'
fresh; mk L83 1 1 a.txt
ctl L83 '{"工單-1-測試":{'"$one"',"review":["打回","过"],"receipts":["施工交付：完成","'"$stale"'"]}}'
go L83; code=$?
ok '首次照常送驗，空返工保留原差異，不交給下一位審查員' '[ "$code" = 1 ] && why L83 | grep -q "返工未補" && [ "$(calls L83/1 返工)$(calls L83/1 驗收)" = 11 ] && [ -z "$(git -C "$REPO" status --short)" ]'
go L83; code=$?
ok '原單未改，重啟不再派同一次空返工' '[ "$code" = 1 ] && [ "$(calls L83/1 返工)$(calls L83/1 驗收)" = 11 ]'
printf '\n## 修正裁決\n補做退回項\n' >>"$(plan_of L83)/工單-1-測試.md"
ctl L83 '{"工單-1-測試":{"edits":[["a.txt","a2","a2-補做"]]}}'
go L83; code=$?
ok '改單後允許續做，保留前次成果並寫回新增修改' '[ "$code" = 0 ] && grep -q a1-單1 "$REPO/a.txt" && grep -q a2-補做 "$REPO/a.txt"'
fresh; mk L83B 1 1 a.txt
proof="$(plan_of L83B)/證據/工單-1-測試/補量測.md"
ctl L83B '{"工單-1-測試":{'"$one"',"review":["打回","过"],"rework":[["'"$proof"'","","補做結果"]],"receipts":["施工交付：完成","'"$stale"'"]}}'
go L83B; code=$?
ok '不改業務碼但補了新證據，仍可送驗' '[ "$code" = 0 ] && [ -s "$(plan_of L83B)/證據/工單-1-測試/補量測.md" ] && [ "$(calls L83B/1 驗收)" = 2 ]'
fresh; mk L83C 1 1 a.txt
ctl L83C '{"工單-1-測試":{'"$one"',"review":["打回","过"],"receipts":["施工交付：完成","施工交付：完成（本輪補回執所缺的命令輸出）"]}}'
go L83C; code=$?
ok '只需補充文字說明的正常返工不擋' '[ "$code" = 0 ] && [ "$(calls L83C/1 驗收)" = 2 ]'

fresh; mk L83D 1 1 a.txt
ctl L83D '{"工單-1-測試":{'"$one"',"review":["打回","过"],"receipts":["施工交付：完成","'"$stale"'"]}}'
go L83D; first=$?
printf '補件\n' >"$(plan_of L83D)/證據/工單-1-測試/補量測.md"
go L83D; code=$?
ok '停下後補交的證據也算新成果，續做時不拿新證據與自己比較' '[ "$first" = 1 ] && [ "$code" = 0 ] && [ "$(calls L83D/1 驗收)" = 2 ]'

echo "===== L84 主線併入後重驗被阻塞，原單補目視只續驗，追加工作仍施工"
for scenario in L84A L84B; do
  fresh flutter; mk "$scenario" 1 1 lib/b.dart; mk "$scenario" 2 1 lib/c.dart
  ctl "$scenario" '{"工單-1-測試":{"edits":[["lib/b.dart","","// 上游\n"]]},"工單-2-測試":{"edits":[["lib/c.dart","","// 本單\n"]],"sleep":3,"review":["过","阻塞","过"]}}'
  go "$scenario"; first=$?
  ok "併入上游後重驗被阻塞，不能拿舊通過寫回" '[ "$first" = 1 ] && [ "$(calls "$scenario/2" 重驗)" = 1 ] && [ -z "$(ev "$scenario" 2 merged)" ] && ! grep -q 本單 "$REPO/lib/c.dart"'
  plan=$(plan_of "$scenario")
  echo 負責人已目視 >"$plan/解除阻塞-工單-2-測試.md"
  if [ "$scenario" = L84A ]; then
    go "$scenario"; code=$?
    ok "只補目視，施工一次、獨立驗收再開一次，驗過才寫回" '[ "$code" = 0 ] && [ "$(calls L84A/2 施工)" = 1 ] && [ "$(calls L84A/2 驗收)" = 2 ] && marked L84A/2 驗收 eyes && grep -q 本單 "$REPO/lib/c.dart"'
  else
    echo '追加修改 c.dart' >>"$plan/工單-2-測試.md"
    ctl "$scenario" '{"工單-2-測試":{"edits":[["lib/c.dart","","// 追加\n"]]}}'
    go "$scenario"; code=$?
    ok "補目視又追加工作，重新施工再驗收" '[ "$code" = 0 ] && [ "$(calls L84B/2 施工)" = 2 ] && [ "$(calls L84B/2 驗收)" = 2 ] && grep -q 追加 "$REPO/lib/c.dart"'
  fi
done

echo "===== L85 守候結束後手動續跑同一需求，重建巡查保留逐單自動次數"
fresh; mk L85 1 1 a.txt; mk L85 2 1 b.txt
python3 -B - "$S" "$(plan_of L85)" <<'PY'
import os, sys
from pathlib import Path
from unittest.mock import patch
sys.path.insert(0, sys.argv[1])
import line
p = Path(sys.argv[2]).resolve()
a, b = [t.path.stem for t in line.parse(p)]
limit = line.SETTINGS['resumes']
line.WATCH.mkdir(parents=True, exist_ok=True)
old = line.WATCH / line.uuid.uuid4().hex
state = dict(id='previous', plan=str(p), chat='sess_stub', since=1, restarts=3, resumes=limit+2,
             resume_counts={a:limit, b:2}, keep={a:True}, paused={'stops':{a:True}}, closed=True)
def restart():
    with patch.dict(os.environ, ORCA_AGENT_SESSION_ID='sess_stub'), patch.object(line, 'launch', return_value=123) as launch:
        assert line.start(p) == 0
        launch.assert_called_once()
    file, current = line.watch_of(p)
    assert file != old and not old.exists() and current['restarts'] == 0
    assert not {'keep', 'paused', 'closed'} & current.keys()
    assert current['resumes'] == state['resumes']
    file.unlink()
    return current.get('resume_counts', {})
line.keep(old, state)
counts = restart()
assert counts == state['resume_counts']
assert line.ready_to_resume({a:'before', b:'before'}, {a:'after', b:'after'}, counts) == [b]
# 刪舊排程逾時且仍在清單，舊巡查只能重試清理，不能再接手同一需求
line.keep(old, state)
orca = line.dispatch_usage.orca
def timeout(*args):
    if args[:2] == ('automations', 'remove'):
        return None
    if args[:2] == ('automations', 'list'):
        return {'automations':[{'id':'previous'}]}
    return orca(*args)
with patch.object(line.dispatch_usage, 'orca', side_effect=timeout):
    assert restart() == counts
assert line.check(old.name) == 1 and not (line.GONE / old.name).exists()
# 只有總數的舊紀錄不能把其他單的額度扣光
state.pop('resume_counts')
line.keep(old, state)
assert restart() == {}
PY
code=$?
ok '手動重啟不重置已達限的單，未達限仍可接續，舊總數不攤給別單' '[ "$code" = 0 ]'

echo "===== L86 Flutter 日誌明訂零異常才擋，未達標不能補寫文字過關"
fresh flutter
POINT='深淺兩主題，`flutter run` 日誌裡 RenderFlex overflow 和異常 0 次。' mk L86 1 1 lib/a.dart
ctl L86 '{"工單-1-測試":{"edits":[["lib/a.dart","","int changed = 1;\n"]],"runtime":"══╡ EXCEPTION CAUGHT BY IMAGE RESOURCE SERVICE ╞══\nHTTP request failed, statusCode: 404\n"}}'
go L86; code=$?
ok "圖片 404 有例外記錄，僅驗一次，標明阻塞與行號，不改原倉" '[ "$code" = 1 ] && [ "$(calls L86/1 驗收)" = 1 ] && ! grep -q changed "$REPO/lib/a.dart" && grep -q "^阻塞" "$(plan_of L86)/審查-工單-1-測試.md" && why L86 | grep -q "run.log:1 圖片載入例外（404）"'
python3 -B - "$S" "$(plan_of L86)" <<'PY'
import json, os, sys, subprocess, time
from pathlib import Path
from types import SimpleNamespace
sys.path.insert(0,sys.argv[1])
import line
p=Path(sys.argv[2])
t=next(p.glob('工單-*.md'))
path=p/'證據'/t.stem/'run.log'
path.parent.mkdir(parents=True,exist_ok=True)
report=t.with_name('審查-'+t.name)
ticket=line.parse(p)[0]
owner=line.Owner(p)
slot=SimpleNamespace(path=ticket.repo)
origin=t.read_text()
def check(mode='lint',**env):
    return subprocess.run([sys.executable,'-B',sys.argv[1]+'/ticket-quality.py',mode,str(t)],
        env=dict(os.environ,TICKET_SLOT='1',**env),text=True,capture_output=True)
def blocked():
    result=check()
    assert result.returncode==1 and 'run.log' in result.stdout,result
    assert set(json.loads(check('rows').stdout)['passed'])=={'1'}
report.write_text(f'过\n- 驗收點 1｜通過｜`git diff main...HEAD`\n- 驗收點 2｜通過｜{path}\n')
for log in ['Another exception was thrown: HTTP request failed, statusCode: 404',
            'Unhandled Exception: problem','══╡ EXCEPTION CAUGHT BY FLUTTER FRAMEWORK ╞══\next.flutter.marionette.swipe',
            'A RenderFlex overflowed by 8.3 pixels on the right.', '', '  \n']:
    path.write_text(log)
    blocked()
    if 'ext.flutter.marionette.' in log:assert 'Marionette 操作例外' in check().stdout
    if 'RenderFlex' in log:assert '版面溢出' in check().stdout
path.unlink()
blocked()
other=path.parent/'run-失敗1.log'
other.write_text('Unhandled Exception: only a failed launch')
path.symlink_to(other)
blocked()
path.unlink()
path.write_text('Flutter ready\nNo runtime errors found.\n')
os.utime(path,(1,1))
blocked()
path.touch()
assert check().returncode==0
current=owner.asked(ticket,slot)
assert set(current['passed'])=={'1','2'}
earlier=dict(points=current['passed'])
path.write_text('EXCEPTION CAUGHT BY IMAGE RESOURCE SERVICE')
assert '2' not in owner.carried(ticket,slot,earlier,incoming=True)[0]
t.write_text(origin.replace('異常 0 次','异常为 0 次；另核細節'))
blocked()
t.write_text(origin.replace(' 和異常',''))
assert check().returncode==0
t.write_text(origin)
report.write_text('阻塞\n留給負責人處理\n')
assert check().returncode==0
PY
code=$?
ok "逐點檢查當輪原件，拒舊檔、空檔、連結和舊通過行，不誤擋僅驗溢出或已阻塞" '[ "$code" = 0 ]'

echo "===== L87 併入影響僅接受唯一、明確的無影響裁決"
python3 -B - "$S" <<'PY'
import sys
sys.path.insert(0,sys.argv[1])
import line
for text in ('併入影響：無','併入影響：無（判斷依據）：僅註解。','併入影響：無（只改未引用的檔案）。'):
    assert line.unaffected('過\n'+text+'\n- 驗收點 1｜通過｜資料'), text
for text in ('併入影響：無法判斷','併入影響：無，部分受影響','併入影響：無\n併入影響：有','併入影響：無（不確定）','併入影響：無（有影響）','未寫結論'):
    assert not line.unaffected(text), text
PY
code=$?
ok "理由同列不漏判，模糊或互斥結論不能省略複核" '[ "$code" = 0 ]'

echo "===== L88 有測試入口但缺 Marionette 依賴時明示原因，按實際配置派工具"
for setup in absent lockonly ready static; do
  fresh flutter
  mkdir -p "$HOME/.omp/agent/scripts/mobile-check"; echo '{}' >"$HOME/.omp/agent/scripts/mobile-check/.mcp.json"
  if [ "$setup" != absent ]; then
    mkdir -p "$REPO/tool"; echo '// entry' >"$REPO/tool/main_marionette.dart"
    echo '  marionette_flutter:' >>"$REPO/pubspec.lock"
    if [ "$setup" = ready ]; then printf 'dev_dependencies:\n  marionette_flutter: any\n' >>"$REPO/pubspec.yaml"; fi
  fi
  if [ "$setup" = static ]; then EXTRA='- 上機：否' mk L88 1 1 lib/a.dart; else mk L88 1 1 lib/a.dart; fi
  ctl L88 '{"工單-1-測試":{"edits":[["lib/a.dart","","int x = 1;\n"]]}}'
  go L88; code=$?
  if [ "$setup" = lockonly ]; then
    ok "只有鎖檔不掛載，審查提示與單據日誌均說明" '[ "$code" = 0 ] && marked L88/1 驗收 unavailable && ! marked L88/1 驗收 attached && grep -q "Marionette 未掛載.*pubspec.yaml" "$(plan_of L88)/工單-1-測試.run.log"'
  elif [ "$setup" = ready ]; then
    ok "完整配置才掛載兩個 MCP" '[ "$code" = 0 ] && marked L88/1 驗收 attached && ! marked L88/1 驗收 unavailable'
  else
    ok "無入口或不上機不誤報：$setup" '[ "$code" = 0 ] && ! marked L88/1 驗收 attached && ! marked L88/1 驗收 unavailable'
  fi
done
rm -f "$HOME/.omp/agent/scripts/mobile-check/.mcp.json"

echo "===== L89 Windows、Linux 插件註冊檔只保護派工準備時的生成改動"
desktop_plugins() {
  for platform in windows linux; do
    dir="$REPO/$platform/flutter"; mkdir -p "$dir"
    printf '//\n//  Generated file. Do not edit.\n//\n// existing\n' >"$dir/generated_plugin_registrant.cc"
    printf '#\n# Generated file, do not edit.\n#\n# existing\n' >"$dir/generated_plugins.cmake"
  done
}
fresh flutter; desktop_plugins; mk L89 1 1 lib/a.dart
ctl L89 '{"工單-1-測試":{"edits":[["lib/a.dart","","int ok = 1;\n"]]}}'
go L89; code=$?
ok "保留雙平台四檔現有內容，只交付指定程式碼" '[ "$code" = 0 ] && grep -q "int ok" "$REPO/lib/a.dart" && diff -r "$REPO/linux" "$HOME/project/T/.wt-repo-1/linux" && diff -r "$REPO/windows" "$HOME/project/T/.wt-repo-1/windows"'
fresh flutter; desktop_plugins; mk L89B 1 1 lib/a.dart
ctl L89B '{"工單-1-測試":{"edits":[["lib/a.dart","","int ok = 1;\n"],["windows/flutter/generated_plugins.cmake","","# manual\n"]]}}'
go L89B; code=$?
ok "施工時另改生成檔仍擋下" '[ "$code" = 1 ] && why L89B | grep -q "改了清單外的檔：windows/flutter/generated_plugins.cmake" && ! grep -q manual "$REPO/windows/flutter/generated_plugins.cmake"'

echo "===== L90 工單明訂不上機、只升版本且不得 pub get"
version_job() {
  fresh flutter
  echo 'version: 1.0.0+1' >>"$REPO/pubspec.yaml"
  EXTRA='- 裝置：不上機' POINT='只改 pubspec.yaml 的 version 行，不跑 `pub get`。' mk "$1" 1 1 pubspec.yaml
}
version_job L90
echo 3 >"$ROOT/pub.fail"
ctl L90 '{"工單-1-測試":{"edits":[["pubspec.yaml","version: 1.0.0+1","version: 1.1.0+1"]]}}'
LINE_PUB_WAIT=0 go L90; code=$?
ok "壞依賴不阻擋版本單，沒有 pub get，仍獨立驗收及寫回" '[ "$code" = 0 ] && [ "$(cat "$ROOT/pub.fail")" = 3 ] && [ "$(calls L90/1 驗收)" = 1 ] && grep -q "^version: 1.1.0+1" "$REPO/pubspec.yaml" && [ "$(cat "$REPO/pubspec.lock")" = "# lock" ]'
rm -f "$ROOT/pub.fail"
version_job L90B
ctl L90B '{"工單-1-測試":{"edits":[["pubspec.yaml","version: 1.0.0+1","version: 1.1.0+1\ndependencies:\n  bad: any"]]}}'
go L90B; code=$?
ok "夾帶依賴變化不能通過版本驗證" '[ "$code" = 1 ] && [ "$(calls L90B/1 驗收)" = 0 ] && ! grep -q dependencies "$REPO/pubspec.yaml" && why L90B | grep -q "version"'

echo "===== L91 開工前依賴失敗，原倉補件後續跑只快進尚未施工的分支"
fresh flutter; mk L91 1 1 lib/a.dart
ctl L91 '{"工單-1-測試":{"edits":[["lib/a.dart","1","2"]]}}'
echo 3 >"$ROOT/pub.fail"; LINE_PUB_WAIT=0 go L91
echo 'dependency_overrides: {}' >"$REPO/pubspec_overrides.yaml"
echo check >"$ROOT/pub.override"
LINE_PUB_WAIT=0 go L91; code=$?
rm -f "$ROOT/pub.fail" "$ROOT/pub.override"
ok "原倉補入 override，續跑用新基準，工人只啟動一次" '[ "$code" = 0 ] && [ "$(calls L91/1 施工)" = 1 ] && grep -q "dependency_overrides" "$REPO/pubspec_overrides.yaml" && grep -q "=> 2;" "$REPO/lib/a.dart"'

echo "===== L92 重新接手時不得拿有異常的舊日誌直接合併"
fresh flutter
POINT='`flutter run` 日誌異常 0 次' mk L92 1 1
ctl L92 '{"工單-1-測試":{"runtime":"Flutter ready\n"}}'
LINE_DIE_AT=passed go L92
echo 'Unhandled Exception: late' >>"$(plan_of L92)/證據/工單-1-測試/run.log"
ctl L92 '{"工單-1-測試":{"runtime":"Unhandled Exception: still broken\n"}}'
go L92; code=$?
ok "通過後日誌改變，重新驗收擋下異常，原通過不再有效" '[ "$code" = 1 ] && [ "$(calls L92/1 驗收)" = 2 ] && [ -z "$(ev L92 1 verified)" ] && grep -q "^阻塞" "$(plan_of L92)/審查-工單-1-測試.md"'

echo "===== L93 內部交接維持進行中，通知一次後原地接續"
fresh; mk L93 1 1 a.txt
ctl L93 '{"工單-1-測試":{'"$one"',"review":["阻塞","过"],"handoff":"負責人｜請看圖對並補結論"}}'
export ORCA_AGENT_SESSION_ID=sess_stub
LINE_LINGER=45 python3 -B "$S/line.py" run "$(plan_of L93)" --stay >>"$(plan_of L93)/out.txt" 2>&1 & OWNER=$!
finished L93 待負責
said "agent send orca_session_id:sess_stub 請負責 Bot 接手"
ok '保留負責人、交接動作和進度，不發手動指令、不標外部等待' 'grep -q "請看圖對並補結論" "$ORCA_LOG" && ! grep -qE "新線暫停|手動續跑指令|--status waiting" "$ORCA_LOG" && [ "$(grep -c "agent send .*請負責 Bot 接手" "$ORCA_LOG")" = 1 ]'
echo '負責人已核對' >"$(plan_of L93)/解除阻塞-工單-1-測試.md"
wait "$OWNER"; code=$?
ok '補證後自動接上，施工一次，通過後只寫回一次' '[ $code = 0 ] && [ "$(calls L93/1 施工)$(calls L93/1 驗收)" = 12 ] && [ "$(ev L93 1 applied | wc -l | tr -d " ")" = 1 ]'
fresh; mk L93B 1 1
ctl L93B '{"工單-1-測試":{"review":["阻塞"],"handoff":"使用者｜未授權"}}'
go L93B; code=$?
ok '使用者未授權仍保持等待，不代簽不自動通過' '[ $code = 1 ] && grep -q "新線暫停" "$ORCA_LOG" && grep -q "bot item set .*--status waiting" "$ORCA_LOG" && [ -z "$(ev L93B 1 verified)" ]'
fresh; mk L93C 1 1
ctl L93C '{"工單-1-測試":{"review":["阻塞"],"handoff":"負責人｜需使用者授權"}}'
go L93C; code=$?
ok '責任與授權矛盾時保留具體原因，仍等使用者授權' '[ $code = 1 ] && grep -q "需使用者授權" "$ORCA_LOG" && grep -q "bot item set .*--status waiting" "$ORCA_LOG" && ! grep -q "請負責 Bot 接手" "$ORCA_LOG"'
unset ORCA_AGENT_SESSION_ID

echo "===== L94 非 Flutter 命令須有本輪工具結果，工單內容不會自動執行"
for code in missing wrong failed zero; do
  fresh; POINT='`npm test` 的退出碼必須為 0' mk L94 1 1
  case "$code" in
    missing) checks='[]' ;;
    wrong) checks='[["npm run docs",0]]' ;;
    failed) checks='[["npm test",1]]' ;;
    zero) checks='[["npm test",0]]' ;;
  esac
  ctl L94 '{"工單-1-測試":{"checks":'"$checks"'}}'
  go L94; result=$?
  if [ "$code" = zero ]; then
    ok '成功執行才放行，純文字工程未掛前端 MCP' '[ $result = 0 ] && [ -n "$(ev L94 1 verified)" ] && marked L94/1 驗收 generic'
  else
    ok "無效命令證據 $code 保留原驗收，不原樣重派" '[ $result = 1 ] && [ -z "$(ev L94 1 verified)" ] && [ "$(calls L94/1 驗收)" = 1 ] && why L94 | grep -q 未取得本輪指定命令'
  fi
done
fresh; POINT='`npm test` 的退出碼必須為 0' mk L94M 1 1
T=$(plan_of L94M)/工單-1-測試.md
R=$(plan_of L94M)/審查-工單-1-測試.md
printf '过\n- 驗收點 1｜未驗｜等待授權\n- 驗收點 2｜通過｜`npm test`\n' >"$R"
TICKET_SLOT=1 python3 -B "$S/ticket-quality.py" validate "$T"; code=$?
ok '命令和其他缺口並存，保留全部原因，不擅自交給 Bot' '[ "$code" = 3 ] && grep -q "未取得本輪指定命令" "$R" && grep -q "驗收點 .* 未驗" "$R" && ! grep -q "接手：負責人" "$R"'

echo "===== L95 共用工單與直接依賴判斷"
fresh flutter; EXTRA='- 上機: 必須' mk L95 1 1 lib/a.dart
python3 -B - "$S" "$(plan_of L95)" <<'PY'
import json,sys,subprocess
from pathlib import Path
from types import SimpleNamespace as S
sys.path.insert(0,sys.argv[1])
import line,project_checks as checks,ticket_seal
plan=Path(sys.argv[2])
t=line.parse(plan)[0]; root=t.repo
assert t.onsite=='must' and checks.stack(root)=='flutter'
for text in ('- 上機: 必須','- 上機：必須','- 上机: 必须'):
    assert ticket_seal.device_policy(text,root)==(False,'must')
assert ticket_seal.device_policy('- 類型: 驗證\n- 施工上機：是',root)[0] is False
(root/'pubspec.yaml').unlink()
assert checks.stack(root)=='generic'
for name in ['vue','react']:
    (root/'package.json').write_text(json.dumps({'dependencies':{name:'1'}}))
    assert checks.stack(root)==name
(root/'view.tsx').write_text("import { label } from './labels'")
(root/'labels.ts').write_text('export const label=1')
(root/'other.ts').write_text('export const other=2')
slot=S(path=root,git=lambda *a:S(stdout='labels.ts\nother.ts\npackage.json\n'))
assert line.Owner.related(None,S(files=('view.tsx',)),slot)==['labels.ts','package.json']
assert checks.related_files(root,['labels.ts'],['view.tsx'])=={'view.tsx'}
PY
code=$?
ok '半形、全形、驗證單一致，未知棧不帶 React，TSX 只重驗直接關聯和設定' '[ $code = 0 ]'

echo "===== L96 版本單的限制也適用於非 Flutter 清單"
fresh
echo '{"name":"example","version":"1.0.0"}' >"$REPO/package.json"
EXTRA=$'- 依賴準備：禁止\n- 裝置：不上機' mk L96 1 1 package.json
ctl L96 '{"工單-1-測試":{"edits":[["package.json","1.0.0","1.2.0"]]}}'
go L96; code=$?
ok '非 Flutter 版本單照常驗收再寫回' '[ $code = 0 ] && grep -q 1.2.0 "$REPO/package.json" && [ "$(calls L96/1 驗收)" = 1 ]'
fresh
echo '{"name":"example","version":"1.0.0"}' >"$REPO/package.json"
EXTRA=$'- 依賴準備：禁止\n- 裝置：不上機' mk L96B 1 1 package.json
ctl L96B '{"工單-1-測試":{"edits":[["package.json","1.0.0","1.2.0"],["package.json","example","other"]]}}'
go L96B; code=$?
ok '夾帶欄位被擋下，未寫回原倉' '[ $code = 1 ] && ! grep -q other "$REPO/package.json" && why L96B | grep -q version'

echo "===== L97 原倉分支按工單核對，分離的槽位不能替代原倉"
fresh; EXTRA='- 分支：`dev/wrong`（開工前核對）' mk L97 1 1 a.txt
ctl L97 '{"工單-1-測試":{'"$one"'}}'
go L97; code=$?
ok '分支錯誤在施工前停止，不寫回' '[ "$code" = 1 ] && [ "$(calls L97/1 施工)" = 0 ] && why L97 | grep -q "dev/wrong" && ! grep -q 單1 "$REPO/a.txt"'
fresh; EXTRA='- 分支：當前 `dev/wrong`，不得切換' mk L97V 1 1
ctl L97V '{}'; go L97V; code=$?
ok '驗證單不在錯誤分支取證' '[ "$code" = 1 ] && [ "$(calls L97V/1 驗收)" = 0 ] && why L97V | grep -q "dev/wrong"'
fresh; real_branch=$(git -C "$REPO" branch --show-current)
EXTRA="- 分支：\`$real_branch\`" mk L97B 1 1 a.txt
ctl L97B '{"工單-1-測試":{'"$one"',"review_sleep":2}}'
bg_go L97B; seen '需求-L97B/工單-1-測試 驗收 start'
git -C "$REPO" switch -q --detach HEAD
wait "$OWNER"; code=$?
ok '驗收期間切到同提交分離 HEAD，保留槽位成果且擋住寫回' '[ "$code" = 1 ] && [ -n "$(ev L97B 1 built)" ] && [ -z "$(ev L97B 1 applied)" ] && why L97B | grep -q "分支" && ! grep -q 單1 "$REPO/a.txt"'
git -C "$REPO" switch -q "$real_branch"
go L97B; code=$?
ok '切回正確分支，續跑不再施工，寫回一次' '[ "$code" = 0 ] && [ "$(calls L97B/1 施工)" = 1 ] && [ -n "$(ev L97B 1 applied)" ] && grep -q 單1 "$REPO/a.txt"'
echo "===== L98 缺原始素材交給有權限的負責人，不重派相同施工"
fresh; mk L98 1 1 a.txt
ctl L98 '{"工單-1-測試":{"receipts":["施工交付：阻塞\n- 接手：負責人｜請匯出原始向量並附上來源"]}}'
export ORCA_AGENT_SESSION_ID=sess_stub
go L98; code=$?
ok '施工也支援明確交接，僅通知一次，保持進行中' '[ "$code" = 1 ] && [ "$(calls L98/1 施工)" = 1 ] && [ "$(grep -c "agent send .*請負責 Bot 接手.*原始向量" "$ORCA_LOG")" = 1 ] && ! grep -q -- "--status waiting" "$ORCA_LOG"'
unset ORCA_AGENT_SESSION_ID

echo "===== L99 施工中改單，中止舊會話，保留部分成果，其他單不重派"
fresh; mk L99 1 1 a.txt; mk L99 2 1 b.txt
ctl L99 '{"工單-1-測試":{"edits":[["a.txt","a1","保留"]],"sleep":8},"工單-2-測試":{"edits":[["b.txt","b1","獨立"]]}}'
bg_go L99; seen '需求-L99/工單-1-測試 施工 start'; sleep 0.3
ctl L99 '{"工單-1-測試":{"edits":[["a.txt","a2","新要求"]]},"工單-2-測試":{"edits":[["b.txt","b1","獨立"]]}}'
echo '補充：保留第一行，另改第二行' >>"$(plan_of L99)/工單-1-測試.md"
wait $OWNER; code=$?
ok '舊施工提前停止，只有新施工交卷' '[ "$(calls L99/1 施工)$(calls L99/1 續做)" = 11 ] && ! grep -q "需求-L99/工單-1-測試 施工 end" "$STUB_LOG" && grep -q "需求-L99/工單-1-測試 續做 end 0" "$STUB_LOG" && [ -n "$(ev L99 1 superseded)" ]'
ok '半成品與新改動都在，只有一次驗收與合併' '[ "$code" = 0 ] && grep -q 保留 "$REPO/a.txt" && grep -q 新要求 "$REPO/a.txt" && [ "$(calls L99/1 驗收)" = 1 ] && [ "$(events L99 1 | grep -ow merged | wc -l | tr -d " ")" = 1 ]'
ok '其他單照常完成，不重新施工' '[ "$(calls L99/2 施工)" = 1 ] && grep -q 獨立 "$REPO/b.txt" && [ -n "$(ev L99 2 merged)" ]'

echo "===== L100 驗收中改單，舊結論不能替新內容判過"
fresh; mk L100 1 1
ctl L100 '{"工單-1-測試":{"review_sleep":6}}'
bg_go L100; seen '需求-L100/工單-1-測試 驗收 start'
ctl L100 '{}'
echo '補充：只驗第二個入口' >>"$(plan_of L100)/工單-1-測試.md"
wait $OWNER; code=$?
ok '舊驗收作廢，按新單獨立驗一次' '[ "$code" = 0 ] && [ "$(calls L100/1 驗收)" = 2 ] && [ -n "$(ev L100 1 superseded)" ] && [ "$(events L100 1 | grep -ow reviewed | wc -l | tr -d " ")" = 1 ] && [ -n "$(ev L100 1 verified)" ]'

echo "===== L101 準備依賴期間改單，舊失敗不能停住新單"
fresh flutter; mk L101 1 1 a.txt; ctl L101 '{"工單-1-測試":{'"$one"'}}'
echo 3 >"$ROOT/pub.fail"; export LINE_PUB_WAIT=3
bg_go L101
for _ in $(seq 1 100); do [ "$(cat "$ROOT/pub.fail")" = 1 ] && break; sleep 0.1; done
echo '補充：更新本輪需求' >>"$(plan_of L101)/工單-1-測試.md"
wait $OWNER; code=$?; unset LINE_PUB_WAIT; rm -f "$ROOT/pub.fail"
ok '重排後完成，工人只接新單一次' '[ "$code" = 0 ] && [ -n "$(ev L101 1 superseded)" ] && [ "$(calls L101/1 施工)" = 1 ] && [ -n "$(ev L101 1 applied)" ]'

echo "===== L102 驗收中指定目標分支，重新同步原倉"
fresh; first=$(git -C "$REPO" branch --show-current)
mk L102 1 1
ctl L102 '{"工單-1-測試":{"review_sleep":8}}'
bg_go L102; seen '需求-L102/工單-1-測試 驗收 start'
echo 'new content' >"$REPO/b.txt"
ctl L102 '{}'; EXTRA="- 目標分支：\`$first\`" mk L102 1 1
wait $OWNER; code=$?
ok '明確指定分支後按原倉最新內容驗收' '[ "$code" = 0 ] && [ "$(calls L102/1 驗收)" = 2 ] && [ -n "$(ev L102 1 verified)" ] && [ "$(git --git-dir="$HOME/project/T/.shadow/repo.git" show main:b.txt)" = "new content" ]'

[ $FAIL = 0 ] && echo "全部通過" || echo "有失敗"
exit $FAIL
