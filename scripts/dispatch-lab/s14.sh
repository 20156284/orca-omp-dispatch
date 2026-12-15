# 整倉編譯閘：用一個最小 Flutter 倉，施工期間由腳本改檔模擬工人
SRC=${LAB_RUN:-$HOME/.omp/run/dispatch-lab}/fsrc
if [ ! -d "$SRC/.git" ]; then
  mkdir -p "$SRC/lib" && printf 'name: gate_lab\nenvironment:\n  sdk: ">=3.0.0 <4.0.0"\n' >"$SRC/pubspec.yaml"
  printf "import 'b.dart';\nint a() => b();\n" >"$SRC/lib/a.dart"; printf 'int b() => 1;\n' >"$SRC/lib/b.dart"
  (cd "$SRC" && git init -q && git add -A && git -c user.name=lab -c user.email=lab@x commit -qm init)
fi
LAB_SRC=$SRC . "$(dirname "$0")/lib.sh"
(cd "$REPO" && git checkout -q -- . && flutter pub get --offline >/dev/null 2>&1)
run_bg() { local p=$(plan_of $1); printf '{}' >"$p/ctl.json"; : >"$p/calls.log"
  echo "$p/工單-1-測試.md" | STUB_CTL=$p/ctl.json STUB_LOG=$p/calls.log STUB_BUILD_SLEEP=$2 python3 -B "$ROOT/scripts/plan-group.py" "$REPO" 1 >"$p/out.txt" 2>&1 & }
building() { local p=$(plan_of $1); for i in $(seq 1 240); do grep -q '^施工' "$p/calls.log" 2>/dev/null && return; sleep 0.5; done; }
report() { local p=$(plan_of $1); echo "  模型呼叫：$(cut -d' ' -f1 "$p/calls.log" | grep -v 區間 | tr '\n' ' ')｜$(grep -h -o -E '編譯閘[^，]*|停止：.*' "$p/plan.run.log" "$p/out.txt" | sort -u | tr '\n' ' ')"; }

echo "===== G1 刪掉被清單外檔案 import 的檔：不開審查員，停下寫出清單外的檔"
mk G1 工單-1-測試 一般 '`lib/b.dart`'; run_bg G1 6; building G1; rm "$REPO/lib/b.dart"; wait; report G1
git -C "$REPO" checkout -q -- .

echo "===== G2 清單內新增 error：退回施工，不算打回，三輪都不過就停"
mk G2 工單-1-測試 一般 '`lib/a.dart`'; run_bg G2 6; building G2; printf 'int a() => ;\n' >"$REPO/lib/a.dart"; wait; report G2
echo "  路由檔打回數：$(python3 -B -c "import json,sys;d=json.load(open(sys.argv[1]));print(d.get('rejects'),'編譯閘次數',d.get('gate'))" "$(plan_of G2)/.路由-工單-1-測試.json")"
echo "-- G2 原樣續跑：不再派施工"; run_bg G2 1; wait; report G2
git -C "$REPO" checkout -q -- .

echo "===== G3 沒有新增 error：照常送驗"
mk G3 工單-1-測試 一般 '`lib/a.dart`'; run_bg G3 1; wait; report G3
