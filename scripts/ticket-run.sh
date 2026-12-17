#!/bin/bash
# 走工单：无头 Opus Medium 工人做一张工单，再由无头 Sonnet High 审查员核，结论用 orca-report.sh 送回派单的总监对话。
# 用法：ticket-run.sh [--sync] [--write-only|--review-only|--evidence-only] <工单.md 绝对路径>
#   --sync 前台跑完、不送汇报，打印审查结论第一行（plan-run.sh 用）；--write-only 只写代码不上机不审查；--review-only 不派工人只审查
#   --evidence-only 新线取证单只让取证员交成品，不审查
set -u
# Orca 退出时按 ORCA_PROVIDER_TREE 扫杀孤儿进程，清掉才能让后台工人活过 Orca 退出
[ -z "${ORCA_PROVIDER_TREE-}" ] || exec env -u ORCA_PROVIDER_TREE bash "$0" "$@"
sync= write_only= review_only= single_review= build_only= evidence_only=
stage="$(cd "$(dirname "$0")" && pwd)/omp-stage.py"
quality="$(dirname "$stage")/ticket-quality.py"
output_config="$(dirname "$stage")/ticket-output.yml"
while [ $# -gt 1 ]; do
  case $1 in
    --sync) sync=1 ;;
    --single-review) single_review=1 ;;
    --with-device) : ;;
    --write-only) write_only=1 ;;
    --build-only) build_only=1 ;;
    --evidence-only) evidence_only=1 ;;
    --review-only) review_only=1 ;;
    *) echo "不认识的参数：$1" >&2; exit 2 ;;
  esac
  shift
done
ticket=$1
[ -f "$ticket" ] || { echo "工单不存在：$ticket" >&2; exit 2; }
# 入口與工人使用同一份欄位規則。資料只經 read 拆欄，不交給 shell 執行。
policy=$(python3 -B "$(dirname "$stage")/ticket_spec.py" "$ticket") || exit 2
IFS=$'\t' read -r kind on_device onsite target stack mcp repo <<<"$policy"
dir=$(dirname "$ticket") base=$(basename "$ticket" .md)
receipt="$dir/回執-$base.md" review="$dir/審查-$base.md" log="$dir/$base.run.log" lock="$dir/.$base.lock"
mkdir "$lock" 2>/dev/null || { echo "这张工单已经有工人在做：$lock" >&2; exit 3; }
verify_only= proof=
if [ "$kind" != work ]; then
  if [ "$kind" = evidence ] && [ -n "${TICKET_SLOT-}" ]; then proof=1; else verify_only=1; fi
fi
# adb input 僅按工單逐張授權。
grep -qE '^- (上機放行|上机放行)：adb input' "$ticket" && export TICKET_ADB_INPUT=1
evidence_dir="$dir/證據/$base"
mkdir -p "$evidence_dir"
[ -n "$single_review" ] || : >"$log"

# 按技術棧掛載技能，必讀項目由 TICKET_SKILLS 傳給施工檢查。
sets=~/.omp/agent/skill-sets
skills=()
for s in "$sets/$stack"/*/; do [ -d "$s" ] && skills+=(--skill "$s"); done
ws=${repo#"$HOME"/project/}
case $stack in
  vue) must=vue-best-practices ;;
  react) must=vercel-react-best-practices ;;
  *) must= ;;
esac
# 私有覆寫：團隊技能。僅在適用的工作區追加 skills 與 must。
export TICKET_WORKER=1 TICKET_SKILLS=$must PYTHONDONTWRITEBYTECODE=1
# Flutter 仓：由脚本替工人领共用的安卓模拟器，App 和 H5 的界面操作都走 safe_mobile（脱敏照 safe-api 的设置，不关）
pool=$HOME/project/${ws%%/*}/scripts/emu-pool.mjs pkg=
aliases=$HOME/.config/safe-api/aliases/${ws%%/*}-$(basename "$repo").json
# 私有覆寫：裝置別名。必要時依工作區調整 aliases。
# 新线判定静态验收（改动只有日志、注释，或工单标了不上机）：不领模拟器、不起 App
static=${TICKET_STATIC-}
if [ "$onsite" = must ]; then static=; unset TICKET_STATIC; fi
if [ "$onsite" = never ]; then static='工單標了不上機'; export TICKET_STATIC="$static"; fi
if [ "$stack" = flutter ] && [ -f "$pool" ] && [ -z "$write_only$static" ]; then
  # 僅接受單一完整宣告。多種變體、拼接運算及變數都不能據以卸載。
  pkg=$(sed -nE 's/^[[:space:]]*applicationId[[:space:]]*=[[:space:]]*(.+)$/\1/p' "$repo/android/key.properties" 2>/dev/null)
  gradle_ids=$(grep -hsE '^[[:space:]]*applicationId(Suffix)?([[:space:]=]|$)' "$repo"/android/app/build.gradle{,.kts})
  if [[ "$gradle_ids" == *$'\n'* || "$gradle_ids" =~ ^[[:space:]]*applicationIdSuffix ]]; then
    pkg=
  elif [ -z "$pkg" ] && [ -n "$gradle_ids" ]; then
    literal="^[[:space:]]*applicationId([[:space:]]*=[[:space:]]*|[[:space:]]+)(\"[^\"]+\"|'[^']+')[[:space:]]*;?[[:space:]]*$"
    if [[ "$gradle_ids" =~ $literal ]]; then
      quoted=${BASH_REMATCH[2]}
      pkg=${quoted:1:${#quoted}-2}
    fi
  fi
  # 私有覆寫：動態包名。專案能確定完整包名時才設定 pkg，仍須通過下方檢查。
  [[ "$pkg" =~ ^[A-Za-z][A-Za-z0-9_]*([.][A-Za-z][A-Za-z0-9_]*)+$ ]] || pkg=
fi
# 工單指定 iPhone Safari 時只用 iPhone 模擬器，不領 Android 裝置。
safari=
[ "$target" = safari ] && safari=1 pkg=
udid=$(grep -m1 -oE '[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}' "$ticket")
title=$(grep -m1 '^# ' "$ticket" | sed 's/^# //')
rules="- 工具查詢先限文件、行數和欄位，大輸出存檔後只讀必要片段；同一證據只查一次，異常再展開。只用回執或審查檔交接，不另派代理或通知別的 bot。
- 不做任何 git 写操作；不改工单范围外的文件；共用的仓和装置只动自己的，停进程只按进程号或自己起的服务名。
- 禁止 \`pkill -f\`、\`killall\`：你自己的进程命令行里就有本提示的全文（含 flutter run、模拟器号），按名字匹配会把自己和别的 bot 一起杀掉。
- 模拟器照下面「装置」一节；Playwright 浏览器一张单最多一个，用完当场关掉。
- 证据（截图、日志摘录、量测、回包）一律存到 ${evidence_dir}/，不放仓内 .tmp（收尾清理会删），收尾不删证据；结论里引用证据写这个目录下的完整路径。
- 投票、签到、抽奖、发消息、评论、付款、上传等会留痕的操作须先确认授权及装置独占。先查 ${dir}/操作紀錄.md，同一验收点已做过、执行中或结果不明时只查结果，不重复操作。操作前追加「时间 · ${base} · 验收点 · 操作 · 执行中」，结束立即补记结果，不写敏感资料。
- 不问人，也没人会回答你。做不下去就把卡点写进结果文件后结束。"
if [ -n "${TICKET_CHECKED_BRANCH-}" ]; then
  rules="$rules
- 腳本已在原倉核對開工分支 ${TICKET_CHECKED_BRANCH}，見事件 branch_checked。槽位是分離 HEAD，不從槽位推定原倉分支，寫回前由腳本再核對。"
fi
# 新线：施工、验收都在脚本给这张单的工作树里做，提交和写回真仓由脚本做；工单里按真仓写的命令换成工作树里的基准。
# beyond 是例外：工作树里没有的东西（嵌在原仓目录里的别的仓、被忽略的既有证据）只能照原路径读
beyond=
[ -z "${TICKET_SLOT-}" ] || beyond="例外只有工作樹裡沒有的東西，寫絕對路徑唯讀、不要 cd 進真倉：嵌在 ${repo} 裡的別的倉（工作樹裡只是空目錄）、.tmp 這類被忽略目錄裡的既有證據、_tickets 和 _archive。"
[ -z "${TICKET_SLOT-}" ] || rules="$rules
- 工作目錄 ${TICKET_REVIEW_TREE} 是腳本給這張單的專用工作樹，改動由腳本提交；工單裡寫的真倉路徑 ${repo} 一律換成它，真倉不讀不寫。${beyond}
- 工單裡的命令換基準：真倉的提交版本在這裡叫 upstream，工單寫的 \`git diff\`、\`git diff HEAD\`、\`git show HEAD:檔\` 改成 \`git diff upstream -- 檔\`、\`git show upstream:檔\`；只看本單改了什麼用 \`git diff main...HEAD\`。git 只讀。"
if [ -n "${TICKET_SLOT-}" ] && [ "$stack" = flutter ]; then
  rules="$rules
- 工單寫的 \`node scripts/verify.mjs <倉>\` 改跑 \`python3 '$quality' verify '$ticket'\`，它在這棵工作樹裡分析本單改過的 dart 檔。"
fi

look="只在當前工作樹上驗，不准把倉複製出去或在副本裡改檔代驗，也不採用這樣得出的證據。"
test="只在當前工作樹上測，不准把倉複製出去或在副本裡改檔。"
if [ -n "${TICKET_REVIEW_TREE-}" ]; then
  look="只在腳本給的封版副本 ${TICKET_REVIEW_TREE} 上驗，不准自己複製倉、不准改副本裡的檔、不准去讀或跑真倉 ${repo}；這樣得出的證據不採用。工單、回執、取證紀錄、送驗.diff 裡寫的真倉路徑 ${repo} 一律換成副本 ${TICKET_REVIEW_TREE} 再讀。${beyond}"
  test="只在腳本給的封版副本 ${TICKET_REVIEW_TREE} 上測，不准自己複製倉、不准改副本裡的檔、不准去讀或跑真倉 ${repo}；這樣得出的證據不採用。回執、取證紀錄、送驗.diff 裡寫的真倉路徑 ${repo} 一律換成副本 ${TICKET_REVIEW_TREE} 再讀。${beyond}"
fi
check="- 工单明列上机必须或施工上机时，验收也必须实际操作，优先于颜色、图片、注释的简化规则。未指定上机且只改颜色、图片时才可只核代码。Flutter App 上机要启动、查执行期错误（含 overflowed），有界面要求另读 Widget 树。浏览器 H5 按指定浏览器实测。
  - 只验工单写明的验收点，不自己加反例、失败分支、全量回归或两端对比；一次跑通就下结论，不反复重跑。"
[ -n "$write_only" ] && check="- 本单只写代码、跑 analyze，不上机：同一个仓还有别的工人在同时改，写完由一个审查员合起来上机核。只改工单列出的文件。"
[ -n "$static" ] && check="- 本單靜態驗收（改動只有日誌、註釋，或工單標了不上機）：不起 App、不領模擬器、不上機。按 diff、代碼和分析結果逐點核；工單裡要上機才能驗的驗收點判「不適用」，理由寫「靜態驗收：」加上代碼層面的依據。"
# 上机的两条规矩：先定入口再动手；操作有预算，没进展就换办法
fv=$HOME/project/${ws%%/*}/scripts/fv.mjs jump='用项目自己的调试入口'
[ -f "$fv" ] && jump="在 $(dirname "$(dirname "$fv")") 下执行 \`node scripts/fv.mjs go <路由> --repo <工作目录的绝对路径> --vm <vm.uri 的内容>\`（或 eval 项目自己的跳转方法）"
entry_rule="上机前先定入口再动手：只读代码，从工单「真機路徑」、路由表和调用点确认目标页怎么进。界面上点得到就照路径点；入口要靠后端数据或开关才出现、界面上点不到，而验收目标只是这一页本身时，直接跳路由：${jump}。两种都走不通就停，判阻塞并写清入口在哪、缺什么，不在别的页面乱点找入口"
budget_rule="操作有预算：同一个目标最多三轮「读元素→点」；连续两次读到的元素没变、或点了没进到新页面，就换办法（别名、跳路由），不重复同一个动作。要看页面结构用 dart MCP 读一次 Widget 树，不反复读互动元素"
skill_rule="- 改代码前先读必读 skill：${must:-（这个仓没有）}。其余按挂上的 skill 说明用。"
[ "$stack" != flutter ] || skill_rule="$skill_rule 遇到溢出读 flutter-fix-layout-issues，运行时报错读 dart-fix-runtime-errors。"

worker_check="只做本单静态检查和必要的局部验证，回执列出未上机的验收点，交独立审查员上机。"
if [ -z "$write_only" ] && [ "$on_device" = 1 ]; then
  worker_check="施工上機是本輪交付條件，續做、補檔或返工也須實測本單改動。先核對現有修復，避開有副作用的操作，通常復現一次、修後確認一次。回執寫本次工具、操作和結果，舊證據或獨立驗收不能代替。工具不可用就寫「施工交付：阻塞」及解除條件。"
  if [ "$stack" = flutter ] && [ -n "${TICKET_SLOT-}" ]; then
    worker_check="$worker_check 本輪須直接調用工具實測，單用 fv.mjs 或截圖不計入。App 用 Dart MCP 讀目標頁執行期錯誤，互動依本輪裝置說明使用已掛載的工具，系統或 H5 用 safe_mobile。"
  fi
fi
if [ -n "${TICKET_SLOT-}" ] && [ -n "$write_only" ] && grep -q '^## 第 [0-9][0-9]* 輪打回' "$ticket"; then
  worker_check="$worker_check 先核對最近一次打回與其後的負責人指示。舊裁決若與新缺口衝突，或必須由施工重新上機而本輪未配裝置，寫「施工交付：阻塞」及所需修正，不以舊成果再次報完成。"
fi
prompt="你是施工工人，只做这一张工单：$ticket
- 同倉可能有其他工人。只改清單內的檔案，不還原他人改動，不做全倉格式化或生成。依最新工單裁決先查清單內能否完成，確實要改清單外的共用檔才列出依賴與缺口。
- 本單的改動不得讓清單外的檔編譯不過：刪檔、改名或改公共介面會弄壞清單外的檔時，這一步不做，在回執「依賴」列出交總監排單。
$skill_rule
$worker_check
- 交付前逐項核對共用元件、真實接口方向與字段、失敗及空值分支、最終 diff 和必要的編譯、靜態檢查。只使用現有本地依賴。必要時在倉內跑 python3 '$quality' check '$ticket'，自己修正本單引入的錯誤後再交。驗證單不更改業務代碼。
- 回執逐項寫檢查命令和結果、證據位置、未驗或環境阻塞。不可把未測寫成通過。
$rules
- 最后把回执写到 ${receipt}（简体中文）：改了哪些文件；每个验收点怎么验的、结果、证据路径；没做到的和原因。"
[ -z "${TICKET_SLOT-}" ] || prompt="$prompt
- 工單指定 .tmp/evidence/ 下的成果，存入 ${evidence_dir}/，保留原檔名和繁簡字，回執寫完整路徑。
- 缺必要素材、原始向量或權限時先完成能獨立完成的部分。若需負責 Bot 交付原件，回執首行「施工交付：阻塞」，次行「- 接手：負責人｜缺少的檔案、來源與交付位置」。需使用者決定或外部條件改用「使用者」或「外部」。不自行取得新權限，不用待補做反覆要求同一素材。
- 回執單列「施工交付：完成」「施工交付：待補做（具體缺口）」或「施工交付：阻塞（原因、解除條件）」。完成前核對最新工單、必交檔名和數量；缺項一次列全，先補齊再交。只留給獨立驗收的測試另列，不當成施工缺口。
- 清單裡的檔若有合併衝突標記（<<<<<<<、=======、>>>>>>>），兩邊的改動都保留原意、解決後不留標記。"
[ -n "$proof" ] && prompt="你是取证员，只做这一张取证工单：$ticket
- 本单不改代码、不改工单：照「验收点」逐项产出成品（截图、左右对比图、清单、总表），全部存到 ${evidence_dir}/；工单末尾有「第 N 轮打回」一节的照它补做，已经合格的成品沿用。
- 成品照工单写的规格做（左右顺序、尺寸、标注）；缺原料（例如没有设计稿原图）就如实写缺，不拿别的东西顶替。不下通过与否的结论，交给独立验收员核。
$rules
- 最后把回执写到 ${receipt}（简体中文）：每个验收点交了哪些文件、写完整路径，怎么做的；没做到的和原因。"

review_prompt="你是审查员，只核这一张工单：$ticket
先按原始需求与验收点独立检查，再核对回执：${receipt}。仅在证据不足时按需读日志：${log}"
# 驗證單沒有施工，審查員直接按原需求逐點核，不核施工回執
[ -n "$verify_only" ] && review_prompt="你是审查员，只核这一张工单：$ticket
这是只验不改的验证单，没有施工：直接按原始需求与验收点逐点核实际版本，不核施工回执。"
# 新线的验证单要的若是给人看的成品：不代做，交回改成取证单
[ -n "$verify_only" ] && [ -n "${TICKET_SLOT-}" ] && review_prompt="$review_prompt
- 验收点要的是给人看的成品（左右对比图、整页截图集、差异清单、页面总表这类），验证单不代做：第一行写「需改工单」，写明改标「- 類型：取證」由取证员产出。为下结论留的截图、日志不算成品，照常自己做。"
[ -n "$proof" ] && review_prompt="你是审查员，只核这一张取证工单：$ticket
取证员不改代码，照验收点交的成品在 ${evidence_dir}/，说明在回执 ${receipt}。你只核不代做：逐点核成品齐不齐、内容和实机或设计稿对不对得上，抽验最重要的 1–2 项；缺的、做错的判打回，逐条写缺哪项、怎么补，取证员会照着重做。"
[ -n "$review_only" ] && review_prompt="你是审查员，只核这一张合验单：$ticket
它列的几张工单改在同一个仓、已各自写完代码，回执路径写在单里；上机一次把几张单的验收点一起过，结论按张写。标了「類型：驗證」的单没有施工，不核它的回执。若打回，在第一行「打回」后，为每个失败工单单独写一行「返工：工單-序号-名称.md」，照抄文件名，不带路径，随后写这张的问题和它的「打回类型」。通过的单不列返工。"
[ -n "$verify_only$proof" ] || review_prompt="$review_prompt
- 核对回执里的证据和仓里的代码改动（git diff 只读）。"
review_prompt="$review_prompt
$check
- 要上机的你自己上机复核一遍，不拿工人的证据代替：工人可能漏看溢出。
- 溢出（overflowed）、运行时报错一律算不过；代码要合必读 skill：${must:-（这个仓没有）}。
- 打回只限：验收点没做到、溢出或运行时报错、编译不过。注释、文档、证据整理、命名这类不影响运行的写进结论「建议」一节，照样判「过」。
- 你只核不改：不改代码、不改工单。
$rules
- 最后把结论写到 ${review}（简体中文），第一行只写「过」「打回」「阻塞」或「需改工单」；打回逐条写要改什么（文件:行、依据、怎么验）；阻塞写清卡在什么外部条件、条件满足后怎么验；本单自己的改动需要改清单外的文件时写「需改工单」，列出要加的文件，不要写打回；整仓因其他原因编译不过写「阻塞」。"

# 验收会话没做完：首行记成审查中断。新线把已经写下的逐点行留在后面，line.py 核对后交给下一轮沿用
cut_short() {
  local written=
  [ -z "${TICKET_SLOT-}" ] || written=$(cat "$review" 2>/dev/null)
  { printf '審查中斷\n%s\n' "$1"; [ -z "$written" ] || printf '%s\n' "$written"; } >"$review"
}

work() {
  # 封版副本驗收：驗收、取證在副本樹裡跑，需求目錄、證據、別名庫、包名、必讀 skill 仍按真倉算
  cd "${TICKET_REVIEW_TREE:-$repo}" || exit 1
  rm -f "$review"
  if [ -n "$write_only" ] && [ -n "$verify_only" ]; then
    [ -s "$receipt" ] || printf '驗證單：不施工，由驗收員按原需求直接核。\n' >"$receipt"
    printf '写完\n' >"$review"
    rmdir "$lock"
    exit 0
  fi
  review_tools=(--only-mcp="$mcp")
  device="装置：脚本没有预备模拟器。要上机就用工作区的 emu-pool 领一台安卓（iPhone 用 xcrun simctl 建），一张单最多一台，用完当场关掉，自己建的删掉。"
  [ -z "$static" ] || device="装置：本单静态验收，不上机。"
  marionette_gap= app_target= app_rule='界面操作一律用 safe_mobile'
  plugin_dir="$HOME/.omp/agent/scripts/mobile-check"
  if [ "$stack" = flutter ] && [ -z "$write_only$safari$static" ] &&
      [ "$target" != web ] && [ "$onsite" != never ] &&
      [ -f tool/main_marionette.dart ]; then
    if ! grep -qE '^  marionette_flutter:' pubspec.yaml; then
      marionette_gap="pubspec.yaml 未宣告 marionette_flutter"
    elif [ ! -f "$plugin_dir/.mcp.json" ]; then
      marionette_gap="缺少 mobile-check 外掛設定"
    fi
    if [ -n "$marionette_gap" ]; then
      marionette_gap="Marionette 未掛載，${marionette_gap}。App 互動用 safe_mobile，Dart MCP 照常查錯及讀樹。若工單指定必用 Marionette，請報阻塞。"
      printf '%s\n' "$marionette_gap" >>"$log"
    else
      review_tools=(--plugin-dir "$plugin_dir" --only-mcp=dart,mobile-check:marionette)
      app_target=" -t tool/main_marionette.dart"
      sdk_version=$(jq -r '.flutter // empty' "$repo/.fvmrc" 2>/dev/null || :)
      if [[ "$sdk_version" =~ ^[0-9]+[.][0-9]+[.][0-9]+$ ]] && [ -x "$HOME/fvm/versions/$sdk_version/bin/flutter" ]; then
        export PATH="$HOME/fvm/versions/$sdk_version/bin:$PATH"
      fi
      app_rule='App 内用 mcp__mobile_check_marionette_connect(uri=本单 vm.uri) 连接同一个 Debug App，优先按 key、identifier 或文字 tap。必要时 get_interactive_elements 定位，按控件边界操作。Dart MCP 查目标 Widget 和运行错误。复用同次操作，不重复截图，不输出原始树、敏感文字或 URI。断线先重连，失败如实记录。仅系统弹窗和 H5 用 safe_mobile'
    fi
  fi
  if [ -n "$app_target" ] && [ -z "$pkg" ]; then
    device="装置：只用 node $pool claim --who \"$base\" 领取空闲 Android 模拟器，退出前卸载本单安装的 App 并用同一名字归还。用 python3 '$stage' app-run ${evidence_dir} -d <模拟器编号>$app_target 按仓内配置启动并等 VM 地址（它边等边看进程和断线，失败自己重来最多三次，再不行如实报阻塞，不要自己空等）。只连接本单 VM URI，Dart MCP 使用 vm_service、widget_inspector 和 get_runtime_errors。${app_rule}。${entry_rule}。${budget_rule}。缺少构建配置如实报阻塞，不猜包名，不碰真机。"
  fi
  if [ -n "$safari" ] && [ -z "$write_only" ] && [ -z "$udid" ]; then
    echo "阻塞" >"$review"; echo "工单写了 iPhone Safari，但没给模拟器 UDID" >>"$review"
    rmdir "$lock"; exit 1
  fi
  if [ -n "$safari" ] && [ -n "$udid" ] && [ -z "$write_only" ]; then
    # 同一台 iPhone 模拟器一次只给一张单；脚本开机的才在收尾关掉；safe_mobile 按 UDID 认这台 iPhone，app 只配 Safari
    simlock=$HOME/.omp/run/ios-sim/$udid.lock waited=0
    mkdir -p "$(dirname "$simlock")"
    until mkdir "$simlock" 2>/dev/null; do
      owner=$(cat "$simlock/pid" 2>/dev/null)
      if [ -n "$owner" ] && ! kill -0 "$owner" 2>/dev/null; then rm -rf "$simlock"; continue; fi
      waited=$((waited + 1))
      if [ "$waited" -ge 120 ]; then echo "裝置領取失敗：iPhone 模擬器 $udid 一直被別的單佔用" >"$review"; rmdir "$lock"; exit 1; fi
      sleep 15
    done
    /bin/sh -c 'echo $PPID' >"$simlock/pid"
    booted=1
    xcrun simctl boot "$udid" >/dev/null 2>&1 && booted=0
    export SAFE_MOBILE_CONFIG="$dir/.$base.mobile.json"
    trap 'rm -f "$SAFE_MOBILE_CONFIG"; [ "$booted" = 0 ] && xcrun simctl shutdown "$udid" >/dev/null 2>&1; rm -rf "$simlock"' EXIT
    if ! xcrun simctl bootstatus "$udid" >/dev/null 2>&1; then
      echo "裝置領取失敗：iPhone 模擬器 $udid 沒能開機" >"$review"
      rmdir "$lock"; exit 1
    fi
    (umask 077; jq -n --arg udid "$udid" '{devices: {ios: $udid}, apps: {Web: {device: "ios", id: "com.apple.mobilesafari"}, Home: {device: "ios", id: "com.apple.springboard"}}, aliases: {}}' >"$SAFE_MOBILE_CONFIG")
    define=
    [ -f "$repo/config.json" ] && define=" --dart-define-from-file=config.json"
    device="装置：本单只在 iPhone 模拟器 ${udid} 的 Safari 里验 H5 网页版，脚本已开好机、单做完由脚本关；项目没有 iPhone App，不要跑 iOS App，不领安卓模拟器，不用 Chrome、Playwright 或别的浏览器代替。
- 起网页：\`flutter run -d web-server${define} --web-port <空闲端口>\`，再 \`xcrun simctl openurl ${udid} http://127.0.0.1:<端口>/\` 用 Safari 打开。
- 界面操作一律用 safe_mobile，app 填 Web（Safari 刚打开时 screen 可能回 APP_NOT_FOREGROUND，过几秒再 screen）：screen 拿元素的角色、坐标和临时 id，tap 按 id 点，swipe 滑动；第一次 screen 只看到一个铺满网页区的按钮，tap 它打开 Flutter 无障碍树。不 OCR、不按坐标点。页面文字脱敏时只给字数，判断靠结构、回包和 flutter run 输出。
- 回桌面（例如加入主画面后从图标打开 PWA）用 safe_mobile launch Home，再 screen 找图标、tap 打开。
- 截图留证用 \`xcrun simctl io ${udid} screenshot 证据路径.png\`，存完不打开、不读图。
- 只用这台模拟器，不碰电脑上插着的 iPhone 真机；要连 Safari 调试时 ios_webkit_debug_proxy 必须带 \`-c null:9221,SIMULATOR:9222\`，只连模拟器。"
  fi
  # macOS 的 /bin/bash 是 3.2，没有 BASHPID；占用记在这个子 shell 的进程号上
  me=$(/bin/sh -c 'echo $PPID')
  if [ -n "$pkg" ]; then
    attempts=0
    while :; do
      serial=$(node "$pool" claim --who "$base" --pid "$me" 2>>"$log")
      pool_code=$?
      [ "$pool_code" = 0 ] && [ -n "$serial" ] && break
      attempts=$((attempts + 1))
      if [ "$pool_code" != 2 ] || [ "$attempts" -ge 120 ]; then
        echo "裝置領取失敗，請查 $log" >"$review"
        rmdir "$lock"
        [ -n "$sync" ] || ~/.omp/agent/scripts/orca-report.sh "裝置領取失敗：$ticket"
        exit 1
      fi
      sleep 15
    done
    export SAFE_MOBILE_CONFIG="$dir/.$base.mobile.json"
    # 收尾：本单新记的别名存回仓的别名库，卸 App、还模拟器
    trap 'jq -s ".[0] * .[1].aliases" <(cat "$aliases" 2>/dev/null || echo "{}") "$SAFE_MOBILE_CONFIG" >"$aliases.new" && mv "$aliases.new" "$aliases"; adb -s "$serial" uninstall "$pkg" >/dev/null 2>&1; node "$pool" release "$serial" --who "$base" >>"$log" 2>&1; rm -f "$SAFE_MOBILE_CONFIG"' EXIT
    # Chrome 跳过首次启动引导，H5 打开就是页面
    adb -s "$serial" shell 'echo "chrome --disable-fre --no-default-browser-check --no-first-run" > /data/local/tmp/chrome-command-line' && adb -s "$serial" shell am set-debug-app --persistent com.android.chrome >/dev/null
    # safe_mobile 按 AVD 名认装置：emulator-5710 是 pool_1，端口每台加 2；常用路径的别名按仓累积在 $aliases
    (umask 077; jq -n --arg avd "pool_$(( (${serial#emulator-} - 5710) / 2 + 1 ))" --arg pkg "$pkg" --slurpfile a <(cat "$aliases" 2>/dev/null || echo '{}') \
      '{devices: {android: $avd}, apps: {App: {device: "android", id: $pkg}, Web: {device: "android", id: "com.android.chrome"}, Home: {device: "android", id: "com.google.android.apps.nexuslauncher"}}, aliases: $a[0]}' >"$SAFE_MOBILE_CONFIG")
    define=
    [ -f "$repo/config.json" ] && define=" --dart-define-from-file=config.json"
    device="装置：脚本已替这张单领好共用的安卓模拟器 ${serial}，单做完由脚本卸 App、归还；不要自己领、关、删，也不要另建模拟器（工单里叫你领或建 iPhone、安卓模拟器的，一律改用这台）。
- App：用 \`python3 '$stage' app-run ${evidence_dir} -d ${serial}${define}${app_target}\` 起 debug 版并等 VM 地址：它在后台起 flutter run（日志 ${evidence_dir}/run.log，进程号 ${evidence_dir}/run.pid），等到地址就印出来（也写在 ${evidence_dir}/vm.uri，就是 appUri）。等的同时它看进程还在不在、日志有没有断线或启动失败，失败自动收掉重来，最多三次；三次都不行会回非零并印原因，这时把原因和日志路径如实写进结论，不要自己用 sleep 或 until 空等，也不要另起 flutter run。safe_mobile 的 app 填 App。
- ${entry_rule}。
- ${budget_rule}。
- dart MCP 必用：先调 \`mcp__dart_vm_service\`（command: connect，appUri）连上，再每打开一个相关页面调一次 \`mcp__dart_get_runtime_errors\`（appUri），溢出、报错都在这里看；看布局、读 safe_mobile 和 Marionette 都读不到的文字（toast、浮层）用 \`mcp__dart_widget_inspector\` 读 Widget 树，不用截图比对像素；要刷新页面用 \`mcp__dart_hot_reload\`，不重新 flutter run、不重新编译。结论里贴 get_runtime_errors 的返回，没贴等于没验。
- 連線和讀取分兩次送出，等連線成功後再讀取。優先直接調 MCP。若用 bash，每次只跑一條 MCP 命令，不能接管線或 2>&1，不用變數或串接命令。輸出太長可直接 > 檔案，再另讀該檔。
- dart MCP 连线的已知报错：参数名必须是 appUri（写成 uri、vmServiceUri 报 No URI provided）；报 Unsupported URL scheme 就把地址的 http 改成 ws、末尾加 ws；只连本单 vm.uri 里的 App，\`dtd\` 列出的别的仓的实例不连。只连上、只查说明、报错的调用不算数。
- H5：\`flutter run -d web-server${define} --web-hostname 0.0.0.0 --web-port <空闲端口>\`，再 \`adb -s ${serial} shell am start -a android.intent.action.VIEW -d http://10.0.2.2:<端口>/ com.android.chrome\`，safe_mobile 的 app 填 Web；第一次 screen 只看到一个铺满网页区的按钮，tap 它打开 Flutter 无障碍树，之后就能看到页面元素。
- 系统桌面和桌面弹出的对话框（例如 Chrome 加入主画面后的「新增」确认框）safe_mobile 的 app 填 Home：直接 screen、tap；回桌面用 launch Home（它会按 Home 键），再 screen 找图标、tap 打开。
- ${app_rule}：先 list 看有没有现成别名，有就用 alias 一步走到；没有就 screen 拿元素的角色、坐标和临时 id，tap 按 id 点，swipe 滑动。不靠截图认字、不 OCR、不用 adb 或 simctl 按坐标点。页面文字脱敏时只给字数，判断靠结构和 dart MCP，不要设法读原文。
- 走通一条新路径（例如冷启动关掉弹窗、进会员中心）后，把它记成别名加进 ${SAFE_MOBILE_CONFIG} 的 aliases（当场生效，单做完脚本存回这个仓的别名库，下一张单直接能用；已有的不删）。格式：键是别名，值是 {\"app\":\"App 或 Web\",\"description\":\"一句话\",\"steps\":[{\"launch\":true},{\"wait\":1500},{\"tap\":{\"text\":\"源码里的按钮文字\"}},{\"tap\":{\"identifier\":\"Semantics 标识\"}},{\"tap\":{\"role\":\"image\",\"index\":-1}},{\"tap\":{\"text\":\"知道了\"},\"optional\":true},{\"swipe\":\"up\"}]}；text 从源码取、不从屏幕读，匹配整段标签或其中一行；没有文字和标识的图标钮用 role＋index（screen 里这个角色的第几个，从 1 数；负数倒数，弹窗盖在页面上时关闭钮常是最后一个，用 -1，页面上的图片数会变，正数序号靠不住）；时有时无的弹窗加 optional，找不到就跳过，但 role＋index 在弹窗没出现时会点中页面上的元素，所以只用在必定出现的弹窗上。这个文件的其他部分不改。别名只记一次、试跑一次，跑不通就删掉这条、照常按 id 点，不反复调试别名（别名是给下一张单省时间的，不是这张单的活）。
- 同仓可能有另一位验收员同时在别的装置上机：只对 ${serial} 操作，不跑 flutter clean，不删 build/、.dart_tool/；Gradle 或 Flutter 报锁等待、\`Timeout waiting to lock\` 就等一两分钟重跑原命令。
- 工单要截图留证时，用 \`adb -s ${serial} exec-out screencap -p > 证据路径.png\` 存成文件，存完不打开、不读图（脱敏管不到图片）。
- 工單明訂 flutter run 日誌零異常時，須核對本輪 run.log 原件，圖片與工具例外也要記錄。環境問題未解除就判阻塞，不可忽略或重派施工。
- 其他情況只有 dart MCP 连不上（结论里贴报错原文）才退到 ${evidence_dir}/run.log 和 \`adb -s ${serial} logcat -s flutter\` 里搜 overflowed、EXCEPTION CAUGHT、RenderFlex、Unhandled Exception。"
  fi
  [ -z "$marionette_gap" ] || device="$device
- $marionette_gap"
  if [ -z "$review_only$single_review$verify_only" ]; then
    # 上次施工中斷：把中斷紀錄交給新工人，先核對倉內現有差異再續做，不從頭重來
    interrupted="$dir/中斷-$base.md"
    resume=""
    [ -s "$interrupted" ] && resume="
- 上次施工中断，先读 ${interrupted} 和需求目录的 操作纪录.md，核对仓里现有差异再续做；做过的一次性操作不再做。"
    rm -f "$receipt"
    worker_tools=(--only-mcp="$mcp") worker_stage=施工
    worker_device="本轮施工不上机，独立验收员负责上机。"
    if [ -z "$write_only" ] && [ "$on_device" = 1 ]; then worker_device=$device; worker_tools=("${review_tools[@]}"); fi
    if [ -n "$proof" ]; then worker_stage=取證 worker_device=$device; worker_tools=("${review_tools[@]}"); fi
    python3 "$stage" "$worker_stage" "$ticket" --config "$output_config" --auto-approve --max-time 90m "${worker_tools[@]}" ${skills[@]+"${skills[@]}"} "$prompt$resume
$worker_device" >>"$log" 2>&1
    code=$?
    if [ "$code" -ne 0 ] || [ ! -s "$receipt" ]; then
      # 連續中斷逐次追加；差異只列工單清單內的檔，髒倉不混進別人的改動
      scope_files=()
      while IFS= read -r f; do [ -n "$f" ] && scope_files+=("$f"); done < <(jq -r '.[]?' <<<"${TICKET_SCOPE:-[]}" 2>/dev/null)
      { printf '\n# 施工中斷 %s\n退出碼 %s，日誌 %s，會話見 用量.md 最後一列\n\n## 中斷時的回執\n' "$(date '+%F %T')" "$code" "$log"
        cat "$receipt" 2>/dev/null || echo '（沒有回執）'
        printf '\n## 清單內檔案的未提交差異\n'
        if [ ${#scope_files[@]} -gt 0 ]; then git -C "${TICKET_REVIEW_TREE:-$repo}" status --short -- "${scope_files[@]}" 2>&1; git -C "${TICKET_REVIEW_TREE:-$repo}" diff --stat -- "${scope_files[@]}" 2>&1
        else echo '（工單清單解析不了，下面是整倉狀態，可能混有別的改動）'; git -C "$repo" status --short 2>&1 | head -200; fi; } >>"$interrupted"
      printf '施工未完成，退出码 %s，检查日志 %s，中断纪录 %s\n' "$code" "$log" "$interrupted" >>"$receipt"
      echo '施工中斷' >"$review"
      rmdir "$lock"
      [ -n "$sync" ] || ~/.omp/agent/scripts/orca-report.sh "施工中斷：${ticket}，見 $log"
      exit 1
    fi
    rm -f "$interrupted"
  fi
  [ -n "$verify_only" ] && { [ -s "$receipt" ] || printf '驗證單：不施工，由驗收員按原需求直接核。\n' >"$receipt"; }
  if [ -z "$review_only$single_review$verify_only$proof" ]; then
    python3 "$quality" check "$ticket" >>"$log" 2>&1
    check_result=$?
    printf '\n本機自檢退出碼 %s，自檢明細 %s。非零需審查員核實歸因。\n' "$check_result" "$dir/自檢-$base.md" >>"$receipt"
  fi
  usage="$dir/用量.md"
  if [ -n "$write_only$build_only$evidence_only" ]; then
    printf '写完\n' >"$review"
  else
    unset TICKET_SCOPE TICKET_VERIFY_EXIT
    # 工單明訂退出碼時只執行一次。檢核器取本輪腳本的狀態，補驗不重跑，也不採信模型報的數字。
    if [ -n "${TICKET_SLOT-}" ] && grep -q 'scripts/verify[.]mjs' "$ticket" && python3 "$quality" needs-verify "$ticket"; then
      python3 "$quality" verify "$ticket" >>"$log" 2>&1
      TICKET_VERIFY_EXIT=$?
      export TICKET_VERIFY_EXIT
      printf 'verify 退出碼 %s\n' "$TICKET_VERIFY_EXIT" >>"$log"
    fi
    evidence="$dir/取證-$base.md"
    # 带着交代的验收（只重验受影响的点、沿用已通过的点）只验该验的，不另跑一场完整取证
    if [ -z "${TICKET_REVIEW_NOTE-}" ] && python3 "$quality" split "$ticket"; then
      : >"$evidence"
      python3 "$stage" 取證 "$ticket" --config "$output_config" --auto-approve --max-time 25m "${review_tools[@]}" ${skills[@]+"${skills[@]}"} "你是獨立介面測試員。只讀工單 $ticket 和回執 ${receipt}，不能改程式、工單或審查。${test}按原始驗收點實測，逐點把步驟、實際結果、可複核結構或證據路徑、錯誤及未測項寫入 ${evidence}。禁止假設通過，不代替最終審查。已確認失敗即保留證據。限一次完整測試。
$check
$rules
$device" >>"$log" 2>&1
      proof_code=$?
      export LINE_QUEUE_SECONDS=0
      if [ "$proof_code" -eq 0 ] && [ -s "$evidence" ]; then
        receipt_check="後核回執 $receipt 及"
        [ -n "$verify_only" ] && receipt_check="再核"
        review_prompt="你是最終獨立審查員。先核原始工單 ${ticket}、代碼 diff 和規範，${receipt_check}獨立測試員上機紀錄 ${evidence}。核查證據原件、版本和所有驗收條件，獨立抽驗最重要的 1–2 條路徑，覆蓋已證實的項目不整套重跑。若風險高、證據不足、存在矛盾或邊界不明，親自完整上機。只核不改。審查寫到 ${review}，首行只能是过、打回、阻塞或需改工单；打回寫出文件、原因和驗法；本單自己的改動需要改清單外的檔才寫需改工单並列出要加的檔，整倉因其他原因編譯不過寫阻塞。不採用在倉外副本或改過的副本上得出的證據。
$rules"
      fi
    fi
    if [ -n "${TICKET_VERIFY_EXIT-}" ]; then
      review_prompt="$review_prompt
- 腳本已在本輪槽位跑過 ticket-quality.py verify，退出碼 ${TICKET_VERIFY_EXIT}，詳見 ${log}。對應驗收點照錄，不重跑。原單明訂退出碼 0，非零不得判過，解除阻塞說明不能放寬原條件。"
    fi
    # 退出碼 3 表示已按原始執行日誌改判阻塞，直接交回負責人，不再補寫審查。
    validate_review() {
      python3 "$quality" validate "$ticket" >>"$log" 2>&1
      case $? in
        0) return 0 ;;
        3) [ "$(head -1 "$review")" = 阻塞 ] ;;
        *) return 1 ;;
      esac
    }
    # Flutter 上机验收：交卷前自查 Dart MCP 证据，缺哪一步趁 App 还开着补
    dart_self=
    [ "$stack" = flutter ] && [ -z "$static" ] && dart_self="
- 交卷前跑一次 python3 '$stage' dart-check '$ticket'。印「缺：…」就趁 App 還開著補做。請直接調用工具，讀執行期錯誤用 mcp__dart_get_runtime_errors，讀 Widget 樹用 mcp__dart_widget_inspector 的 get_widget_tree。只有本輪成功操作計數，複合 shell 指令不計。H5 用 safe_mobile 操作 Web。無法上機核對時判阻塞。"
    review_prompt="$review_prompt
- 若本單已有先前驗收證據，先盤點證據目錄、操作紀錄和當前版本。沿用同版本已核實結果，僅補未覆蓋項及必要獨立抽核；禁止重做有副作用的操作，狀態不明先查證。
- 引用完整實際路徑，不用省略號。逐張對照自檢明細、原始需求與可重現的實測證據。不得忽略有關錯誤或把缺失證據當作通過。編譯失敗或條件未覆蓋不可通過。禁止把明確外部阻塞當成代碼缺陷反覆重派，若確實無法核實首行寫阻塞，列出喚醒條件。
- 自檢非零不得直接通過。只有獨立對照基線證明與本單無關且全部條件另有實證，才可另列「自檢例外：工單檔名.md 基線命令、結果及替代驗證證據」。自檢例外只用於自檢，不用於驗收點。
- 驗收點寫明的命令結果（如「verify 0 error」）不符就不能寫通過，不論原因；僅寫「0 error」時才只看 error 行數。明列退出碼時按實際退出碼驗收。
- ${look}整倉編譯不過時：不是本單造成的就判「阻塞」並寫喚醒條件（例如「主工作樹 verify 0 error」）；本單自己的改動要動清單外的檔才判「需改工单」。
- 按工單「驗收點」的編號逐條各寫一行「- 驗收點 n｜通過／不適用／未驗｜證據或理由」，一條不漏、不重號。通過的寫證據檔完整路徑、倉內檔案路徑或反引號包住的命令，引用的檔必須存在；有任何一條未驗就不能判过；「不適用」只用在工單該點寫明「不適用條件」且條件成立時。合驗每張工單一節「## 工單檔名.md」，節內寫這張的逐點行。只對本批做結論。
- 打回時另起一行寫「打回類型：介面」或「打回類型：邏輯」（間距、顏色、文案、對齊算介面；判斷、狀態、資料錯算邏輯）。
- 交卷前跑一次 python3 '$quality' lint '$ticket'，它只查結構；有問題就改審查到通過再結束。$dart_self"
    # 新线：审查边核边写，会话中途断掉时已写下的通过行才留得下来
    [ -z "${TICKET_SLOT-}" ] || review_prompt="$review_prompt
- 需目視的點（含像素級還原、外觀與設計稿比對）逐點核對 ${evidence_dir}/ 內的參照圖和本輪實測圖。已有負責人結論時照錄「負責人目視：」及原話。若無指定負責人且允許讀圖，直接用 read 讀每張原件，逐點寫「- 驗收點 A1｜通過｜驗收員目視：比對結果 參照圖完整路徑 實測圖完整路徑」。不一致要打回，不能用舊圖、文字或 diff 代替。靜態驗收同樣適用。
- 受隱私保護、指定負責人或讀圖失敗時不繞過，不代寫結論。列出需比對的編號與圖對，交負責人在 ${dir}/解除阻塞-${base}.md 寫「- A1｜通過｜目視結論原話 參照圖完整路徑 實測圖完整路徑」。
- 驗收點以反引號列出命令並明訂退出碼 0（或 exit=0），須在本輪工作樹用 bash 工具單獨執行該命令，腳本核對工具結果。僅限已授權且無副作用的檢查，無法安全執行就報阻塞，腳本已跑的 verify 不重跑。
- 首行為「阻塞」時第二行只列一次「- 接手：負責人｜具體要補的證據或工單條件」。只有負責 Bot 已獲授權且能完成時才這樣寫。缺使用者決定或授權寫「- 接手：使用者｜所需決定」，等外部條件寫「- 接手：外部｜解除條件」。多種原因並存時優先保留外部與授權限制，未驗的點仍要逐項列出。
- 審查檔邊核邊寫，不要攢到最後一起寫：開工先在 ${review} 寫首行「未完成」；之後每核完一個驗收點，先把它那一行追加進去（例如 \`echo '- 驗收點 1｜通過｜證據完整路徑' >> '${review}'\`），再做下一點；全部核完才把首行改成結論、補上其餘說明。會話隨時可能中斷：已寫下的通過行由腳本核對後交給接手的人沿用，沒寫下的那幾點要整點重驗。"
    if [ -n "${TICKET_SLOT-}" ] && [ -n "${SAFE_MOBILE_CONFIG-}" ]; then
      review_prompt="$review_prompt
- 本場啟用了裝置隱私保護，不直接開圖，需目視的點走負責人簽核。只缺比圖時用「- 接手：負責人｜比對指定圖對」，保留其他點的驗收結果。"
    fi
    [ -z "${TICKET_REVIEW_NOTE-}" ] || review_prompt="$review_prompt
- ${TICKET_REVIEW_NOTE}"
    python3 "$stage" 驗收 "$ticket" --config "$output_config" --auto-approve --max-time 60m "${review_tools[@]}" ${skills[@]+"${skills[@]}"} "$review_prompt
$device" >>"$log" 2>&1
    if [ "$?" -ne 0 ] || [ ! -s "$review" ]; then
      cut_short "看日志 $log"
    else
      # 结构检查挡下，或判过但上机证据缺 Dart MCP 的那一步：同一轮自动补验一次，只补缺的；再不过就停，不算程序返工
      redo=
      if ! validate_review; then
        # 已知命令非零時，補寫審查文字無法補救，保留原判與檢核原因直接停下。
        if [ "${TICKET_VERIFY_EXIT:-0}" != 0 ]; then
          rmdir "$lock"
          exit 1
        fi
        problem=$(head -1 "$review")
        printf '結構檢查未過，自動補驗一次：%s\n' "$problem" >>"$log"
        redo="上一份審查被結構檢查擋下（${problem}）。已核實的結果沿用，只補缺的驗收點、改正格式"
      elif grep -Eq '^(过|過)[[:space:]]*$' <(head -1 "$review") && ! lack=$(TICKET_SESSION= python3 "$stage" dart-check "$ticket" 2>>"$log"); then
        printf '上機證據%s，自動補驗一次\n' "$lack" >>"$log"
        redo="上一份審查判過，但上機證據${lack}。重新起 App、連上後只補這一步並寫進對應驗收點的依據，其餘已核實的結果沿用"
      fi
      if [ -n "$redo" ]; then
        export LINE_QUEUE_SECONDS=0
        redo="${redo}。若有驗收員直接讀圖或指定命令退出碼，仍須在本次會話核對原圖及重新執行獲准且可安全重複的檢查。腳本已跑的 verify 不重跑，不可重做有副作用的操作。"
        python3 "$stage" 驗收 "$ticket" --config "$output_config" --auto-approve --max-time 30m "${review_tools[@]}" ${skills[@]+"${skills[@]}"} "$review_prompt
- 這是補驗：${redo}，不重做有副作用的操作；整份重寫到 ${review}。
$device" >>"$log" 2>&1
        if [ "$?" -ne 0 ] || [ ! -s "$review" ]; then
          cut_short "補驗沒有完成，看日志 $log"
          rmdir "$lock"
          exit 1
        fi
        if ! validate_review; then
          echo '補驗後仍未取得有效驗收結論' >>"$log"
          if grep -Eq '^(过|過)[[:space:]]*$' <(head -1 "$review"); then
            printf '審查中斷：證據檢核器異常，請核對日誌。\n' >"$review"
          fi
          rmdir "$lock"
          exit 1
        fi
        if grep -Eq '^(过|過)[[:space:]]*$' <(head -1 "$review") && ! lack=$(TICKET_SESSION= python3 "$stage" dart-check "$ticket" 2>>"$log"); then
          printf '補驗後上機證據仍不足：%s\n' "$lack" >>"$log"
          cut_short "補驗後上機證據仍不足：$lack"
          rmdir "$lock"
          exit 1
        fi
      fi
    fi
  fi
  rmdir "$lock"
  [ -n "$sync" ] || ~/.omp/agent/scripts/orca-report.sh "工单做完并已审查：$title
审查结论：$(head -1 "$review")
工人用量：$usage
工单：$ticket
回执：$receipt
审查：$review
日志：$log
按審查結論處理，續跑使用 plan-run.sh。" >>"$log" 2>&1
}

if [ -n "$sync" ]; then
  (work) </dev/null >/dev/null 2>&1 || exit 1
  head -1 "$review"
  exit
fi
(work) </dev/null >/dev/null 2>&1 &
disown
echo "已派工人：$title → 做完由无头审查员核，结论回到这个对话；日志 $log"
