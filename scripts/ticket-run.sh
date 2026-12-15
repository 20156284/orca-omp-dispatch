#!/bin/bash
# 走工单：无头 Opus Medium 工人做一张工单，再由无头 Sonnet High 审查员核，结论用 orca-report.sh 送回派单的总监对话。
# 用法：ticket-run.sh [--sync] [--write-only|--review-only] <工单.md 绝对路径>
#   --sync 前台跑完、不送汇报，打印审查结论第一行（plan-run.sh 用）；--write-only 只写代码不上机不审查；--review-only 不派工人只审查
set -u
# Orca 退出时按 ORCA_PROVIDER_TREE 扫杀孤儿进程，清掉才能让后台工人活过 Orca 退出
[ -z "${ORCA_PROVIDER_TREE-}" ] || exec env -u ORCA_PROVIDER_TREE bash "$0" "$@"
sync= write_only= review_only= single_review=
stage="$(cd "$(dirname "$0")" && pwd)/omp-stage.py"
quality="$(dirname "$stage")/ticket-quality.py"
output_config="$(dirname "$stage")/ticket-output.yml"
while [ $# -gt 1 ]; do
  case $1 in
    --sync) sync=1 ;;
    --single-review) single_review=1 ;;
    --with-device) : ;;
    --write-only) write_only=1 ;;
    --review-only) review_only=1 ;;
    *) echo "不认识的参数：$1" >&2; exit 2 ;;
  esac
  shift
done
ticket=$1
[ -f "$ticket" ] || { echo "工单不存在：$ticket" >&2; exit 2; }
repo=$(grep -m1 -oE '倉：`/[^`]+`' "$ticket" | sed -E 's/^倉：`(.*)`$/\1/')
[ -d "$repo" ] || { echo "工单里没有「倉：\`绝对路径\`」，或目录不存在：$repo" >&2; exit 2; }

dir=$(dirname "$ticket") base=$(basename "$ticket" .md)
receipt="$dir/回執-$base.md" review="$dir/審查-$base.md" log="$dir/$base.run.log" lock="$dir/.$base.lock"
mkdir "$lock" 2>/dev/null || { echo "这张工单已经有工人在做：$lock" >&2; exit 3; }
# 「- 類型：驗證」只驗不改，不派施工工人
verify_only=
grep -qE '^- (類型|类型)：(驗證|验证)' "$ticket" && verify_only=1
# 「- 上機放行：adb input」是 Will哥 逐单批准的，只给这张单放行 adb input
grep -qE '^- (上機放行|上机放行)：adb input' "$ticket" && export TICKET_ADB_INPUT=1
evidence_dir="$dir/證據/$base"
mkdir -p "$evidence_dir"
[ -n "$single_review" ] || : >"$log"

# 按仓的技术栈挂官方 skill；F、W 的 Flutter 仓再挂工作区的团队风格 skill
sets=~/.omp/agent/skill-sets
if [ -f "$repo/pubspec.yaml" ]; then
  mcp=dart stack=flutter
elif grep -q '"vue"' "$repo/package.json" 2>/dev/null; then
  mcp=chrome-devtools stack=vue
else
  mcp=chrome-devtools stack=react
fi
skills=()
for s in "$sets/$stack"/*/; do skills+=(--skill "$s"); done
ws=${repo#"$HOME"/project/}
style=$HOME/project/${ws%%/*}/swift-app-skills
# 改代码前必读的 skill，will-hooks 的 ticket-guard 按 TICKET_SKILLS 拦
case $stack in
  vue) must=vue-best-practices ;;
  react) must=vercel-react-best-practices ;;
  *) must= ;;
esac
if [ "$stack" = flutter ] && [ -d "$style" ]; then
  for s in swift-app-style swift-app-team-style-jqy; do skills+=(--skill "$style/$s"); done
  must=swift-app-style,swift-app-team-style-jqy
fi
export TICKET_WORKER=1 TICKET_SKILLS=$must PYTHONDONTWRITEBYTECODE=1
# Flutter 仓：由脚本替工人领共用的安卓模拟器，App 和 H5 的界面操作都走 safe_mobile（脱敏照 safe-api 的设置，不关）
pool=$HOME/project/${ws%%/*}/scripts/emu-pool.mjs pkg=
aliases=$HOME/.config/safe-api/aliases/${ws%%/*}-$(basename "$repo").json
if [ "$stack" = flutter ] && [ -f "$pool" ] && [ -z "$write_only" ]; then
  pkg=$(sed -nE 's/^applicationId=(.+)$/\1/p' "$repo/android/key.properties" 2>/dev/null | head -1)
  [ -n "$pkg" ] || pkg=$(grep -hsE '^[[:space:]]*applicationId[[:space:]=]+"' "$repo"/android/app/build.gradle* | head -1 | sed -E 's/.*"([^"]+)".*/\1/')
fi
# 工单写「- 装置：iPhone Safari」：H5 只在 iPhone 模拟器的 Safari 验（Will哥 定），不领安卓
safari=
grep -qE '^- (裝置|装置)：iPhone Safari' "$ticket" && safari=1 pkg=
udid=$(grep -m1 -oE '[0-9A-F]{8}(-[0-9A-F]{4}){3}-[0-9A-F]{12}' "$ticket")
title=$(grep -m1 '^# ' "$ticket" | sed 's/^# //')
rules="- 工具查詢先限文件、行數和欄位，大輸出存檔後只讀必要片段；同一證據只查一次，異常再展開。只用回執或審查檔交接，不另派代理或通知別的 bot。
- 不做任何 git 写操作；不改工单范围外的文件；共用的仓和装置只动自己的，停进程只按进程号或自己起的服务名。
- 禁止 \`pkill -f\`、\`killall\`：你自己的进程命令行里就有本提示的全文（含 flutter run、模拟器号），按名字匹配会把自己和别的 bot 一起杀掉。
- 模拟器照下面「装置」一节；Playwright 浏览器一张单最多一个，用完当场关掉。
- 证据（截图、日志摘录、量测、回包）一律存到 ${evidence_dir}/，不放仓内 .tmp（收尾清理会删），收尾不删证据；结论里引用证据写这个目录下的完整路径。
- 投票、签到、抽奖、发消息、评论、付款、上传这类做一次就留痕的操作：做之前先读 ${dir}/操作紀錄.md，同一验收点已记录做过的不再做，只唯读核对远端结果；做了立刻追加一行「时间 · ${base} · 验收点 · 操作 · 结果或回包摘要」。
- 不问人，也没人会回答你。做不下去就把卡点写进结果文件后结束。"

check="- 上不上机（Will哥 定）：只改颜色、图片的，代码里的值对得上就算过，不上机；其余一律上机（改了宽高、间距、字号、文案都可能溢出），跑起来、打开相关页面，用 dart MCP 查运行时错误和溢出（overflowed）。
  - 按原需求逐點覆蓋，含必要反例、失敗分支和兩端差異。只做有依據的重試，不擅自省略驗收點。"
[ -n "$write_only" ] && check="- 本单只写代码、跑 analyze，不上机：同一个仓还有别的工人在同时改，写完由一个审查员合起来上机核。只改工单列出的文件。"
skill_rule="- 改代码前先读必读 skill：${must:-（这个仓没有）}；遇到溢出读 flutter-fix-layout-issues，运行时报错读 dart-fix-runtime-errors，其余按挂上的 skill 说明用。"

worker_check="只做本单静态检查和必要的局部验证，回执列出未上机的验收点，交独立审查员上机。"
if [ -z "$write_only" ] && grep -qxF -- '- 施工上機：是' "$ticket"; then
  worker_check="施工上機只做必要定位。先核對已做操作、現有修復和版本；通常復現一次、修後確認一次，驗收員的完整測試矩陣不交施工重跑。只在工單明確列出偶發原因及停止條件時按要求加跑。遇到工具阻塞如實交回。"
fi
prompt="你是施工工人，只做这一张工单：$ticket
- 同倉可能有其他工人。只改清單內的檔案，不還原他人改動，不做全倉格式化或生成。缺共用檔案時在回執列出依賴交總監排下一波。
- 本單的改動不得讓清單外的檔編譯不過：刪檔、改名或改公共介面會弄壞清單外的檔時，這一步不做，在回執「依賴」列出交總監排單。
$skill_rule
$worker_check
- 交付前逐項核對共用元件、真實接口方向與字段、失敗及空值分支、最終 diff 和必要的編譯、靜態檢查。只使用現有本地依賴。必要時在倉內跑 python3 '$quality' check '$ticket'，自己修正本單引入的錯誤後再交。驗證單不更改業務代碼。
- 回執逐項寫檢查命令和結果、證據位置、未驗或環境阻塞。不可把未測寫成通過。
$rules
- 最后把回执写到 ${receipt}（简体中文）：改了哪些文件；每个验收点怎么验的、结果、证据路径；没做到的和原因。"

review_prompt="你是审查员，只核这一张工单：$ticket
先按原始需求与验收点独立检查，再核对回执：${receipt}。仅在证据不足时按需读日志：${log}"
# 驗證單沒有施工，審查員直接按原需求逐點核，不核施工回執
[ -n "$verify_only" ] && review_prompt="你是审查员，只核这一张工单：$ticket
这是只验不改的验证单，没有施工：直接按原始需求与验收点逐点核实际版本，不核施工回执。"
[ -n "$review_only" ] && review_prompt="你是审查员，只核这一张合验单：$ticket
它列的几张工单改在同一个仓、已各自写完代码，回执路径写在单里；上机一次把几张单的验收点一起过，结论按张写。标了「類型：驗證」的单没有施工，不核它的回执。若打回，在第一行「打回」后，为每个失败工单单独写一行「返工：工單-序号-名称.md」，照抄文件名，不带路径，随后写这张的问题和它的「打回类型」。通过的单不列返工。"
[ -n "$verify_only" ] || review_prompt="$review_prompt
- 核对回执里的证据和仓里的代码改动（git diff 只读）。"
review_prompt="$review_prompt
$check
- 要上机的你自己上机复核一遍，不拿工人的证据代替：工人可能漏看溢出。
- 溢出（overflowed）、运行时报错一律算不过；代码要合必读 skill：${must:-（这个仓没有）}。
- 你只核不改：不改代码、不改工单。
$rules
- 最后把结论写到 ${review}（简体中文），第一行只写「过」「打回」「阻塞」或「需改工单」；打回逐条写要改什么（文件:行、依据、怎么验）；阻塞写清卡在什么外部条件、条件满足后怎么验；本单自己的改动需要改清单外的文件时写「需改工单」，列出要加的文件，不要写打回；整仓因其他原因编译不过写「阻塞」。"

work() {
  cd "$repo" || exit 1
  rm -f "$review"
  if [ -n "$write_only" ] && [ -n "$verify_only" ]; then
    [ -s "$receipt" ] || printf '驗證單：不施工，由驗收員按原需求直接核。\n' >"$receipt"
    printf '写完\n' >"$review"
    rmdir "$lock"
    exit 0
  fi
  device="装置：脚本没有预备模拟器。要上机就用工作区的 emu-pool 领一台安卓（iPhone 用 xcrun simctl 建），一张单最多一台，用完当场关掉，自己建的删掉。"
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
- App：\`flutter run -d ${serial}${define}\` 起 debug 版，safe_mobile 的 app 填 App。
- H5：\`flutter run -d web-server${define} --web-hostname 0.0.0.0 --web-port <空闲端口>\`，再 \`adb -s ${serial} shell am start -a android.intent.action.VIEW -d http://10.0.2.2:<端口>/ com.android.chrome\`，safe_mobile 的 app 填 Web；第一次 screen 只看到一个铺满网页区的按钮，tap 它打开 Flutter 无障碍树，之后就能看到页面元素。
- 系统桌面和桌面弹出的对话框（例如 Chrome 加入主画面后的「新增」确认框）safe_mobile 的 app 填 Home：直接 screen、tap；回桌面用 launch Home（它会按 Home 键），再 screen 找图标、tap 打开。
- 界面操作一律用 safe_mobile：先 list 看有没有现成别名，有就用 alias 一步走到；没有就 screen 拿元素的角色、坐标和临时 id，tap 按 id 点，swipe 滑动。不靠截图认字、不 OCR、不用 adb 或 simctl 按坐标点。页面文字脱敏时只给字数，判断靠结构和 dart MCP，不要设法读原文。
- 走通一条新路径（例如冷启动关掉弹窗、进会员中心）后，把它记成别名加进 ${SAFE_MOBILE_CONFIG} 的 aliases（当场生效，单做完脚本存回这个仓的别名库，下一张单直接能用；已有的不删）。格式：键是别名，值是 {\"app\":\"App 或 Web\",\"description\":\"一句话\",\"steps\":[{\"launch\":true},{\"wait\":1500},{\"tap\":{\"text\":\"源码里的按钮文字\"}},{\"tap\":{\"identifier\":\"Semantics 标识\"}},{\"tap\":{\"role\":\"image\",\"index\":-1}},{\"tap\":{\"text\":\"知道了\"},\"optional\":true},{\"swipe\":\"up\"}]}；text 从源码取、不从屏幕读，匹配整段标签或其中一行；没有文字和标识的图标钮用 role＋index（screen 里这个角色的第几个，从 1 数；负数倒数，弹窗盖在页面上时关闭钮常是最后一个，用 -1，页面上的图片数会变，正数序号靠不住）；时有时无的弹窗加 optional，找不到就跳过，但 role＋index 在弹窗没出现时会点中页面上的元素，所以只用在必定出现的弹窗上。这个文件的其他部分不改。别名只记一次、试跑一次，跑不通就删掉这条、照常按 id 点，不反复调试别名（别名是给下一张单省时间的，不是这张单的活）。
- 同仓可能有另一位验收员同时在别的装置上机：只对 ${serial} 操作，不跑 flutter clean，不删 build/、.dart_tool/；Gradle 或 Flutter 报锁等待、\`Timeout waiting to lock\` 就等一两分钟重跑原命令。
- 工单要截图留证时，用 \`adb -s ${serial} exec-out screencap -p > 证据路径.png\` 存成文件，存完不打开、不读图（脱敏管不到图片）。
- 报错、闪退用 dart MCP 连上这个 App 查运行时错误，再看 flutter run 的输出；dart MCP 用不了（例如报 Dart SDK 版本太低）就不再折腾它，改在 flutter run 输出和 \`adb -s ${serial} logcat -s flutter\` 里搜 overflowed、EXCEPTION CAUGHT、RenderFlex、Unhandled Exception。"
  fi
  if [ -z "$review_only$single_review$verify_only" ]; then
    # 上次施工中斷：把中斷紀錄交給新工人，先核對倉內現有差異再續做，不從頭重來
    interrupted="$dir/中斷-$base.md"
    resume=""
    [ -s "$interrupted" ] && resume="
- 上次施工中断，先读 ${interrupted} 和需求目录的 操作纪录.md，核对仓里现有差异再续做；做过的一次性操作不再做。"
    rm -f "$receipt"
    worker_device="本轮施工不上机，独立验收员负责上机。"
    if [ -z "$write_only" ] && grep -qxF -- '- 施工上機：是' "$ticket"; then worker_device=$device; fi
    python3 "$stage" 施工 "$ticket" --config "$output_config" --auto-approve --max-time 90m --only-mcp="$mcp" "${skills[@]}" "$prompt$resume
$worker_device" >>"$log" 2>&1
    code=$?
    if [ "$code" -ne 0 ] || [ ! -s "$receipt" ]; then
      # 連續中斷逐次追加；差異只列工單清單內的檔，髒倉不混進別人的改動
      scope_files=()
      while IFS= read -r f; do [ -n "$f" ] && scope_files+=("$f"); done < <(jq -r '.[]?' <<<"${TICKET_SCOPE:-[]}" 2>/dev/null)
      { printf '\n# 施工中斷 %s\n退出碼 %s，日誌 %s，會話見 用量.md 最後一列\n\n## 中斷時的回執\n' "$(date '+%F %T')" "$code" "$log"
        cat "$receipt" 2>/dev/null || echo '（沒有回執）'
        printf '\n## 清單內檔案的未提交差異\n'
        if [ ${#scope_files[@]} -gt 0 ]; then git -C "$repo" status --short -- "${scope_files[@]}" 2>&1; git -C "$repo" diff --stat -- "${scope_files[@]}" 2>&1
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
  if [ -z "$review_only$single_review$verify_only" ]; then
    python3 "$quality" check "$ticket" >>"$log" 2>&1
    check_result=$?
    printf '\n本機自檢退出碼 %s，自檢明細 %s。非零需審查員核實歸因。\n' "$check_result" "$dir/自檢-$base.md" >>"$receipt"
  fi
  usage="$dir/用量.md"
  if [ -n "$write_only" ]; then
    printf '写完\n' >"$review"
  else
    unset TICKET_SCOPE
    evidence="$dir/取證-$base.md"
    if python3 "$quality" split "$ticket"; then
      : >"$evidence"
      python3 "$stage" 取證 "$ticket" --config "$output_config" --auto-approve --max-time 25m --only-mcp="$mcp" "${skills[@]}" "你是獨立介面測試員。只讀工單 $ticket 和回執 ${receipt}，不能改程式、工單或審查。只在當前工作樹上測，不准把倉複製出去或在副本裡改檔。按原始驗收點實測，逐點把步驟、實際結果、可複核結構或證據路徑、錯誤及未測項寫入 ${evidence}。禁止假設通過，不代替最終審查。已確認失敗即保留證據。限一次完整測試。
$check
$rules
$device" >>"$log" 2>&1
      if [ "$?" -eq 0 ] && [ -s "$evidence" ]; then
        receipt_check="後核回執 $receipt 及"
        [ -n "$verify_only" ] && receipt_check="再核"
        review_prompt="你是最終獨立審查員。先核原始工單 ${ticket}、代碼 diff 和規範，${receipt_check}獨立測試員上機紀錄 ${evidence}。核查證據原件、版本和所有驗收條件，獨立抽驗最重要的 1–2 條路徑，覆蓋已證實的項目不整套重跑。若風險高、證據不足、存在矛盾或邊界不明，親自完整上機。只核不改。審查寫到 ${review}，首行只能是过、打回、阻塞或需改工单；打回寫出文件、原因和驗法；本單自己的改動需要改清單外的檔才寫需改工单並列出要加的檔，整倉因其他原因編譯不過寫阻塞。不採用在倉外副本或改過的副本上得出的證據。
$rules"
      fi
    fi
    review_prompt="$review_prompt
- 若本單已有先前驗收證據，先盤點證據目錄、操作紀錄和當前版本。沿用同版本已核實結果，僅補未覆蓋項及必要獨立抽核；禁止重做有副作用的操作，狀態不明先查證。
- 引用完整實際路徑，不用省略號。逐張對照自檢明細、原始需求與可重現的實測證據。不得忽略有關錯誤或把缺失證據當作通過。編譯失敗或條件未覆蓋不可通過。禁止把明確外部阻塞當成代碼缺陷反覆重派，若確實無法核實首行寫阻塞，列出喚醒條件。
- 自檢非零不得直接通過。只有獨立對照基線證明與本單無關且全部條件另有實證，才可另列「自檢例外：工單檔名.md 基線命令、結果及替代驗證證據」。自檢例外只用於自檢，不用於驗收點。
- 驗收點寫明的命令結果（如「verify 0 error」）不符就不能寫通過，不論原因；「0 error」以輸出裡的 error 行數為準，不看退出碼。
- 只在當前工作樹上驗，不准把倉複製出去或在副本裡改檔代驗，也不採用這樣得出的證據。整倉編譯不過時：不是本單造成的就判「阻塞」並寫喚醒條件（例如「主工作樹 verify 0 error」）；本單自己的改動要動清單外的檔才判「需改工单」。
- 按工單「驗收點」的編號逐條各寫一行「- 驗收點 n｜通過／不適用／未驗｜證據或理由」，一條不漏、不重號。通過的寫證據檔完整路徑、倉內檔案路徑或反引號包住的命令，引用的檔必須存在；有任何一條未驗就不能判过；「不適用」只用在工單該點寫明「不適用條件」且條件成立時。合驗每張工單一節「## 工單檔名.md」，節內寫這張的逐點行。只對本批做結論。
- 打回時另起一行寫「打回類型：介面」或「打回類型：邏輯」（間距、顏色、文案、對齊算介面；判斷、狀態、資料錯算邏輯）。
- 交卷前跑一次 python3 '$quality' lint '$ticket'，它只查結構；有問題就改審查到通過再結束。"
    python3 "$stage" 驗收 "$ticket" --config "$output_config" --auto-approve --max-time 60m --only-mcp="$mcp" "${skills[@]}" "$review_prompt
$device" >>"$log" 2>&1
    if [ "$?" -ne 0 ] || [ ! -s "$review" ]; then
      printf '審查中斷\n看日志 %s\n' "$log" >"$review"
    elif ! python3 "$quality" validate "$ticket" >>"$log" 2>&1; then
      # 結構檢查擋下：同一輪自動補驗一次，只補缺的點；再不過就停，不算程式返工
      problem=$(head -1 "$review")
      printf '結構檢查未過，自動補驗一次：%s\n' "$problem" >>"$log"
      python3 "$stage" 驗收 "$ticket" --config "$output_config" --auto-approve --max-time 30m --only-mcp="$mcp" "${skills[@]}" "$review_prompt
- 這是補驗：上一份審查被結構檢查擋下（${problem}）。已核實的結果沿用，只補缺的驗收點、改正格式，不重做有副作用的操作；整份重寫到 ${review}。
$device" >>"$log" 2>&1
      if [ "$?" -ne 0 ] || [ ! -s "$review" ]; then
        printf '審查中斷\n補驗沒有完成，看日志 %s\n' "$log" >"$review"
        rmdir "$lock"
        exit 1
      fi
      if ! python3 "$quality" validate "$ticket" >>"$log" 2>&1; then
        echo '補驗後仍未取得有效驗收結論' >>"$log"
        if grep -Eq '^(过|過)[[:space:]]*$' <(head -1 "$review"); then
          printf '審查中斷：證據檢核器異常，請核對日誌。\n' >"$review"
        fi
        rmdir "$lock"
        exit 1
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
