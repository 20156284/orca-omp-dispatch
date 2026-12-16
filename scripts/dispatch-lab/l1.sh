# 新線回歸：影子倉與槽位、同檔依序、編譯閘、獨立驗收、腳本提交與合併、原倉人工改動保護、中斷恢復、上機證據、Orca 回報與預檢、
# 高風險複核、沿用已通過的驗收點、依賴檔改動、入口導流與歸檔、接管舊需求。不連模型，只動隔離目錄。
LAB=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
S=$LAB/..
ROOT=${LAB_RUN:-$HOME/.omp/run/dispatch-lab}/line
guard=$HOME/.omp/agent/extensions/will-hooks/scripts/git-hooks/reference-transaction
rm -rf "$ROOT" && mkdir -p "$ROOT/home/.omp/agent/skill-sets/react/dummy" "$ROOT/home/.omp/agent/skill-sets/flutter/dummy" "$ROOT/var"
export HOME=$ROOT/home PATH=$LAB/lbin:$PATH PYTHONDONTWRITEBYTECODE=1 TMPDIR=$ROOT/var
unset ORCA_AGENT_SESSION_ID ORCA_CLI_COMMAND
# 这台机上有 AI 分支守卫就照正式环境装上：负责程序由 Bot 起，没有动分支的口令
if [ -x "$guard" ]; then
  printf '[hook "ai-branch-guard"]\n\tcommand = %s\n\tevent = reference-transaction\n' "$guard" >"$HOME/.gitconfig"; export WILL_GIT_GRANT=none
fi
STUB_LOG=$ROOT/calls.log ORCA_LOG=$ROOT/orca.log
REPO=$HOME/project/T/repo
FAIL=0

# 新的原倉：a.txt 五行，b、c、d 各一行，有一個自己的提交；fresh flutter 另加一個最小的 Flutter 骨架（c.dart 引用 b.dart）；
# fresh flutter device 再加包名和替身模擬器池，腳本才會替單領模擬器
fresh() { rm -rf "$HOME/project/T" && mkdir -p "$REPO" && printf 'a1\na2\na3\na4\na5\n' >"$REPO/a.txt"
  for f in b c d; do echo "${f}1" >"$REPO/$f.txt"; done
  if [ "${1-}" = flutter ]; then
    mkdir "$REPO/lib" && printf 'name: lab\n' >"$REPO/pubspec.yaml" && printf '.dart_tool/\npubspec.lock\n' >"$REPO/.gitignore"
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
    if [ $# = 0 ]; then printf -- '- 類型：驗證\n'; else printf -- '- 改的文件：\n'; for f in "$@"; do printf '  - `%s`\n' "$f"; done; fi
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
ev() { jq -r --arg t "工單-$2-測試" --arg e "$3" 'select(.ticket==$t and .e==$e) | .at' "$(plan_of "$1")/事件.jsonl" | head -1; }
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

echo "===== L3 人工和工單改到同一行：不覆蓋人工改動，記下擋住的檔；人工放棄那一行後自動寫回"
fresh; mk L3 1 1 a.txt
ctl L3 '{"工單-1-測試":{'"$one"',"sleep":2}}'
bg_go L3; seen "需求-L3/工單-1-測試 施工 start"
printf 'a1-人工\na2\na3\na4\na5\n' >"$REPO/a.txt"; wait $OWNER
ok "原倉仍是人工的版本" '[ "$(head -1 "$REPO/a.txt")" = a1-人工 ]'
ok "事件記了擋住的檔：$(jq -c 'select(.e=="held") | .files' "$(plan_of L3)/事件.jsonl")" '[ -n "$(ev L3 1 held)" ]'
printf 'a1\na2\na3\na4\na5\n' >"$REPO/a.txt"; settle
ok "人工放棄後，下次對齊寫回工單的改動" '[ "$(head -1 "$REPO/a.txt")" = a1-單1 ]'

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
ctl L24 '{"工單-1-測試":{"edits":[["lib/a.dart","","// ERR\n"]],"rework":[["lib/a.dart","// ERR\n","// 好了\n"]],"sleep":2}}'
bg_go L24; seen "需求-L24/工單-1-測試 施工 start"; echo '// 人工' >>"$REPO/lib/b.dart"; wait $OWNER; code=$?
ok "退出碼 0，各階段：$(jq -r 'select(.e=="stage") | .mode' "$(plan_of L24)/事件.jsonl" | tr '\n' ' ')" '[ $code = 0 ] && [ "$(jq -r "select(.e==\"stage\") | .mode" "$(plan_of L24)/事件.jsonl" | tr "\n" " ")" = "--build-only --build-only --single-review " ]'
ok "施工和修閘都拿到模擬器，提示詞用的是會查斷線的啟動命令" 'marked L24/1 施工 device && marked L24/1 修閘 device && marked L24/1 施工 apprun'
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
ok "verify 在槽位裡分析本單已提交的檔：$(cd "$SLOT" && python3 -B "$S/ticket-quality.py" verify "$(plan_of L26)/工單-1-測試.md" | head -1)" '(cd "$SLOT" && python3 -B "$S/ticket-quality.py" verify "$(plan_of L26)/工單-1-測試.md") | grep -q "分析的檔：lib/a.dart$"'
ok "施工和驗收的提示詞都帶了基準換算" 'marked L26/1 施工 slotrule && marked L26/1 驗收 slotrule'

echo "===== L27 Orca：進度寫進事項、停下通知原對話、負責程序死了由預檢直接拉起"
export ORCA_AGENT_SESSION_ID=sess_stub; W=$HOME/.omp/run/line-watch
tweak() { python3 -c 'import json,sys,time; p=sys.argv[1]; s=json.load(open(p)); s.update(since=time.time()-120, **json.loads(sys.argv[2])); json.dump(s, open(p,"w"))' "$W/$key" "$1"; }
fresh; mk L27 1 1 a.txt; mk L27 2 1 b.txt
ctl L27 '{"工單-1-測試":{'"$one"',"sleep":3},"工單-2-測試":{"edits":[["b.txt","","b2\n"]],"review":["阻塞"]}}'
said=$(python3 -B "$S/line.py" start "$(plan_of L27)"); key=$(ls "$W"); owner=$(echo "$said" | sed -E 's/[^0-9]*([0-9]+).*/\1/')
ok "start 在背景起負責程序並登記預檢：$(grep -c 'automations create' "$ORCA_LOG") 個" 'kill -0 $owner && grep -q "automations create .*--precheck python3 -B \".*line.py\" check $key" "$ORCA_LOG"'
seen "需求-L27/工單-1-測試 施工 start"; kill -9 $owner; gone $owner; tweak '{}'
python3 -B "$S/line.py" check "$key"; code=$?
ok "負責程序被強殺後，預檢回 $code（不叫醒 Bot）並直接拉起，重拉次數 $(jq .restarts "$W/$key")" '[ $code = 1 ] && [ "$(jq .restarts "$W/$key")" = 1 ]'
# 收尾的回报在写下 finished 之后才送
finished L27 暫停; said "agent send"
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
python3 -B "$S/line.py" start "$(plan_of L28)" >/dev/null; key=$(ls "$W"); finished L28 暫停; said "agent send"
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
kill -9 "$(owner_of L28)"; gone "$(owner_of L28)"; tweak '{"resumes":5}'; echo '補充：範圍已確認' >>"$(plan_of L28)/工單-2-測試.md"
python3 -B "$S/line.py" check "$key"; code=$?
ok "自動續跑到了上限：工單改了也不再自動恢復（預檢回 $code）" '[ $code = 1 ] && ! pgrep -f "line.py run $(plan_of L28)" >/dev/null'
tweak '{"resumes":1}'; python3 -B "$S/line.py" check "$key"; finished L28 全部完成; for _ in $(seq 1 100); do [ -e "$W/$key" ] || break; sleep 0.1; done
ok "次數內改了工單：續跑，單 2 重驗後合併，全部完成、預檢已刪" '[ -n "$(ev L28 2 merged)" ] && [ "$(calls L28/2 施工)$(calls L28/2 驗收)" = 12 ] && [ ! -e "$W/$key" ]'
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
"工單-3-測試":{"edits":[["lib/c.dart","","// 說明\n"]]},"工單-4-測試":{"edits":[["lib/d.dart","","int d() => 4;\n"]]}}'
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
ok "證據原件被改過：不沿用，整張重驗" '[ $code = 0 ] && [ -z "$(jq -c "select(.e==\"carried\")" "$(plan_of L35B)/事件.jsonl")" ] && ! marked L35B/1 驗收 carry'

echo "===== L36 主線併入依賴檔的改動：只動 dev_dependencies、原有套件版本沒變、驗收入口沒用到就不重驗；實際依賴變了或驗收入口用到才重驗"
# lock <http 的版本> [多一個 dev 套件]；yaml [多一個 dev 套件]
lock() { printf '# lock\npackages:\n  http:\n    dependency: "direct main"\n    source: hosted\n    version: "%s"\n' "$1"
  [ -z "${2-}" ] || printf '  %s:\n    dependency: "direct dev"\n    source: hosted\n    version: "1.0.0"\n' "$2"; printf 'sdks:\n  dart: ">=3.3.0 <4.0.0"\n'; }
yaml() { printf 'name: lab\ndependencies:\n  http: ^1.0.0\ndev_dependencies:\n  flutter_lints: ^3.0.0\n'; [ -z "${1-}" ] || printf '  %s: ^1.0.0\n' "$1"; }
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
WS=$HOME/project/W; rm -rf "$WS"; mkdir -p "$WS/repo" "$WS/_tickets/需求-L38"; echo w1 >"$WS/repo/w.txt"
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
touched() { printf '{"message":{"role":"assistant","content":[{"type":"toolCall","id":"m0","name":"safe_mobile","arguments":{"action":"screen","app":"%s"}},{"type":"toolCall","id":"m1","name":"safe_mobile","arguments":{"action":"tap","id":"e1"}}]}}\n' "$1" >"$HOME/.omp/agent/sessions/x/0_live-$1.jsonl"; }
touched Web; said=$(TICKET_SESSION=live-Web dartcheck "$WS/_tickets/需求-L40"); code=$?
ok "這一場只在瀏覽器裡驗網頁版（safe_mobile 只點名 Web）：「$said」，退出碼 $code，不要求" '[ "$said" = 過 ] && [ $code = 0 ]'
touched App; said=$(TICKET_SESSION=live-App dartcheck "$WS/_tickets/需求-L40"); code=$?
ok "這一場用 safe_mobile 操作過 App、沒用 Dart MCP：「$said」，退出碼 $code，擋下" '[ "$said" = 缺：讀執行期錯誤 ] && [ $code = 1 ]'
touched ONV; said=$(TICKET_SESSION=live-ONV dartcheck "$WS/_tickets/需求-L40"); code=$?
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

[ $FAIL = 0 ] && echo "全部通過" || echo "有失敗"
exit $FAIL
