. "$(dirname "$0")/lib.sh"
for f in a b c d; do echo x >"$REPO/$f.txt"; done
echo "===== N1 清單空著的非驗證單：續跑的舊單也拒派"
mk N1 工單-1-測試 一般; go N1 '{}' 2>&1 | grep -E '停止|退出碼' | sed 's#.*停止：#  停止：#'

echo "===== N2 一次拿齊、先到先得：P1 拿 a b 施工中；P2 要 b c 排隊；P3 只要 c，排在 P2 後；P4 只要 d，直接開工"
mk P1 工單-1-測試 一般 '`a.txt`' '`b.txt`'; mk P2 工單-1-測試 一般 '`b.txt`' '`c.txt`'
mk P3 工單-1-測試 一般 '`c.txt`'; mk P4 工單-1-測試 一般 '`d.txt`'
start() { local p=$(plan_of $1); printf '{}' >"$p/ctl.json"; : >"$p/calls.log"
  echo "$p/工單-1-測試.md" | STUB_CTL=$p/ctl.json STUB_LOG=$p/calls.log STUB_BUILD_SLEEP=$2 python3 -B "$ROOT/scripts/plan-group.py" "$REPO" 1 >/dev/null 2>&1 & }
start P1 8; sleep 1; start P2 2; sleep 1; start P3 2; sleep 1; start P4 2; wait
for n in P1 P2 P3 P4; do p=$(plan_of $n)
  echo "  $n 施工區間 $(awk '/^區間/{printf "%.0f-%.0f", $3, $4}' "$p/calls.log")｜封存=$(sealed "$p/工單-1-測試.md")｜等待：$(grep -o '排隊：等檔案 [^（]*' "$p/plan.run.log" | sed 's/排隊：等檔案 //' | sort -u | tr '\n' ' ')"
done

echo "===== N3 封存後別的派工改同檔並封存：前一張不算失效；派工外手改才失效"
mk S1 工單-1-測試 一般 '`a.txt`'; go S1 '{}' >/dev/null 2>&1; echo "  S1 封存後：$(sealed "$(plan_of S1)/工單-1-測試.md")"
mk S2 工單-1-測試 一般 '`a.txt`'; p=$(plan_of S2); printf '{}' >"$p/ctl.json"; : >"$p/calls.log"
echo "$p/工單-1-測試.md" | STUB_CTL=$p/ctl.json STUB_LOG=$p/calls.log STUB_BUILD_SLEEP=4 python3 -B "$ROOT/scripts/plan-group.py" "$REPO" 1 >/dev/null 2>&1 &
for i in $(seq 1 40); do grep -q '^施工' "$p/calls.log" 2>/dev/null && break; sleep 0.5; done; echo y >>"$REPO/a.txt"; wait
echo "  S2 改 a.txt 並封存後：S1=$(sealed "$(plan_of S1)/工單-1-測試.md") S2=$(sealed "$(plan_of S2)/工單-1-測試.md")"
echo z >>"$REPO/a.txt"; echo "  派工外手改 a.txt 後：S1=$(sealed "$(plan_of S1)/工單-1-測試.md") S2=$(sealed "$(plan_of S2)/工單-1-測試.md")"
mk S3 工單-1-測試 一般 '`a.txt`'; go S3 '{}' >/dev/null 2>&1
echo "  手改後再由 S3 通過：S2=$(sealed "$(plan_of S2)/工單-1-測試.md")（應 stale，手改不能被洗白）S3=$(sealed "$(plan_of S3)/工單-1-測試.md")"
echo w >>"$REPO/a.txt"; mkdir -p "$(plan_of Fake)"
python3 -B -c "
import json,hashlib,sys,glob;p=sys.argv[1];old=json.load(open(sys.argv[3]))['files'][p]
open(sys.argv[2],'w').write(json.dumps({'files':{p:hashlib.sha256(open(p,'rb').read()).hexdigest()},'before':{p:old}}))" \
  "$REPO/a.txt" "$(plan_of Fake)/.通過-假.json" "$(plan_of S3)/.通過-工單-1-測試.json"
echo "  手改後放一張開工前雜湊對得上的假封存檔：S3=$(sealed "$(plan_of S3)/工單-1-測試.md")（應 stale，假封存本身無效）"

# bg <需求> <施工秒數>：後台跑一組，命令列帶需求路徑（真派工由 plan-dispatch 帶，交接要靠它認出接手方）
bg() { local p=$(plan_of $1); printf '{}' >"$p/ctl.json"; : >"$p/calls.log"
  echo "$p/工單-1-測試.md" | STUB_CTL=$p/ctl.json STUB_LOG=$p/calls.log STUB_BUILD_SLEEP=$2 python3 -B "$ROOT/scripts/plan-group.py" "$REPO" 1 "$p/" >/dev/null 2>&1 & }
building() { for i in $(seq 1 60); do grep -q '^施工' "$(plan_of $1)/calls.log" 2>/dev/null && return; sleep 0.5; done; }
handing() { (cd $ROOT/scripts && python3 -B -c "import ticket_seal,sys;print([(p.rsplit('/',1)[-1],n) for p,n in ticket_seal.handing(sys.argv[1])])" "$1"); }
echo "===== N5 連續三手交接：A→B→C 各自封存，前兩手都不失效"
echo x >"$REPO/e.txt"; for n in C1 C2 C3; do mk $n 工單-1-測試 一般 '`e.txt`'; bg $n 3; building $n; echo $n >>"$REPO/e.txt"; wait; done
echo "  C1=$(sealed "$(plan_of C1)/工單-1-測試.md") C2=$(sealed "$(plan_of C2)/工單-1-測試.md") C3=$(sealed "$(plan_of C3)/工單-1-測試.md")"
echo "===== N6 收尾時檔案在別的派工手上：從本單封存內容開工才算交接"
echo x >"$REPO/f.txt"; mk H1 工單-1-測試 一般 '`f.txt`'; go H1 '{}' >/dev/null 2>&1
mk H2 工單-1-測試 一般 '`f.txt`'; bg H2 8; building H2; echo h2 >>"$REPO/f.txt"
echo "  H2 正在改（從 H1 內容開工）：H1 封存=$(sealed "$(plan_of H1)/工單-1-測試.md") 交接=$(handing "$(plan_of H1)/工單-1-測試.md")"; wait
mk H3 工單-1-測試 一般 '`f.txt`'; go H3 '{}' >/dev/null 2>&1; echo manual >>"$REPO/f.txt"
mk H4 工單-1-測試 一般 '`f.txt`'; bg H4 8; building H4
echo "  手改後 H4 拿到鎖（從手改內容開工）：H3 封存=$(sealed "$(plan_of H3)/工單-1-測試.md") 交接=$(handing "$(plan_of H3)/工單-1-測試.md")（應為空）"; wait
echo "===== N4 合驗段內沒寫打回類型：不借別張的"
(cd "$ROOT/scripts" && python3 -B - <<'PY'
import importlib.util,sys
src=open('plan-group.py').read()
start=src.index("REJECT_TYPE = ");end=src.index("def execute")
ns={'re':__import__('re')};exec(src[start:end],ns)
fb='打回\n返工：工單-1.md\n- 漏了按鈕\n返工：工單-2.md\n- 邏輯錯\n- 打回類型：邏輯\n'
print('  工單-1',ns['reject_type'](fb,'工單-1.md'),'工單-2',ns['reject_type'](fb,'工單-2.md'))
PY
)
