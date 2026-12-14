# 隔離環境共用：假 HOME 只在腳本內生效；每次跑都複製一份現行正式腳本
LAB=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=${LAB_RUN:-$HOME/.omp/run/dispatch-lab}
mkdir -p "$ROOT/scripts" "$ROOT/var" && cp -p "$LAB"/../*.py "$LAB"/../*.sh "$LAB"/../*.json "$LAB"/../*.yml "$ROOT/scripts/" && rm -rf "$ROOT/bin" && cp -Rp "$LAB/bin" "$ROOT/bin"
[ -n "$LAB_KEEP" ] || rm -rf "$ROOT/home"
export HOME=$ROOT/home PATH=$ROOT/bin:$PATH PYTHONDONTWRITEBYTECODE=1 TMPDIR=$ROOT/var
REPO=$HOME/project/T/repo
# 測試倉：本機 clone 一個乾淨的小倉當基準（有 HEAD，重評走 git diff HEAD 主路徑），只動副本，不提交
if [ ! -d "$REPO/.git" ]; then
  mkdir -p "$HOME/.omp/agent/skill-sets/react/dummy" "$(dirname "$REPO")" \
    && git clone -q --no-hardlinks "${LAB_SRC:?請設 LAB_SRC 指向一個本機小型 git 倉}" "$REPO" \
    && echo x >"$REPO/a.txt" && git -C "$REPO" add a.txt
fi
plan_of() { echo "$HOME/project/T/_tickets/需求-$1"; }
# mk <需求> <單名> <分級> <清單行…>（清單行原樣寫入，預設一行 `a.txt`）
mk() { local plan=$(plan_of "$1") name=$2 tier=$3; shift 3
  mkdir -p "$plan/.plan.lock" && touch "$plan/.plan.lock/flow-v2"
  { printf '# 測試單\n- 倉：`%s`\n- 分級：%s\n- 改的文件：\n' "$REPO" "$tier"; for l in "$@"; do printf '  - %s\n' "$l"; done; printf '\n## 原始需求\n照清單修改\n\n## 驗收點\n1. 清單內檔案照需求改好\n'; } >"$plan/$name.md"; }
sealed() { (cd $ROOT/scripts && python3 -B -c "import ticket_seal,sys;print(ticket_seal.sealed(sys.argv[1]))" "$1"); }
# go <需求> <控制JSON>：把未封存的單交給 plan-group
go() { local plan=$(plan_of "$1"); export STUB_CTL=$plan/ctl.json STUB_LOG=$plan/calls.log
  printf '%s' "$2" >"$STUB_CTL"; rm -f "$STUB_CTL".*.n; : >"$STUB_LOG"
  local remaining=()
  for t in "$plan"/工單-*.md; do [ "$(sealed "$t")" = ok ] || remaining+=("$t"); done
  if [ "${#remaining[@]}" -eq 0 ]; then echo "已封存，無須再派"; return 0; fi
  printf '%s\n' "${remaining[@]}" | python3 -B "$ROOT/scripts/plan-group.py" "$REPO" 1
  echo "  退出碼 $?｜$(for t in "$plan"/工單-*.md; do printf '%s 封存=%s ' "$(basename "$t" .md)" "$(sealed "$t")"; done)"
  echo "  模型呼叫：$(cut -d' ' -f1 "$STUB_LOG" | tr '\n' ' ')"; }
