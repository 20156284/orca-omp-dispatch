. "$(dirname "$0")/lib.sh"
# v4 定版方案第六節必過反例，加上打回類型選模型、逐點結構與量測
PASS='{"複核":"同意"}'
calls() { echo "  模型呼叫：$(grep -v '^區間' "$(plan_of "$1")/calls.log" | cut -d' ' -f1,2 | tr '\n' ' ')"; }
verify_ticket() { local plan=$(plan_of "$1"); mkdir -p "$plan/.plan.lock" && touch "$plan/.plan.lock/flow-v2"
  printf '# 驗證單\n- 倉：`%s`\n- 分級：%s\n- 類型：驗證\n\n## 原始需求\n只驗不改\n\n## 驗收點\n1. 首頁正常\n2. 列表正常\n' "$REPO" "${2:-一般}" >"$plan/工單-1-測試.md"; }

echo "===== V0 新單沒有驗收點 → 預檢拒派"
mk V0 工單-1-測試 一般 '`a.txt`'; python3 -B - "$(plan_of V0)/工單-1-測試.md" <<'PY'
import sys;p=sys.argv[1];t=open(p).read();open(p,'w').write(t.split('\n## 驗收點')[0]+'\n')
PY
go V0 "$PASS"; calls V0

echo "===== V1 驗證單：沒有施工回執、驗收點 2 引用的證據不存在 → 不派施工、不能判過"
verify_ticket V1; go V1 '{"review":"过\n- 驗收點 1｜通過｜{ticket}\n- 驗收點 2｜通過｜{dir}/證據/不存在.log\n"}'; calls V1
echo "  審查首行：$(head -1 "$(plan_of V1)/審查-工單-1-測試.md" | cut -c1-80)"
echo "  驗收提示詞提到核對回執：$(grep -l '核对回执' "$HOME"/.omp/agent/sessions/x/*.jsonl 2>/dev/null | xargs grep -l '需求-V1' 2>/dev/null | wc -l | tr -d ' ') 份"

echo "===== V2 驗證單被打回 → 停，不自動重驗；原樣續跑仍停"
verify_ticket V2; go V2 '{"review":"打回\n1. 列表空白\n打回類型：邏輯\n"}'; calls V2
echo "-- 原樣續跑"; go V2 "$PASS"; calls V2

echo "===== P1 逐點行缺一條 → 自動補驗一次補齊 → 通過，施工只一次"
mk P1 工單-1-測試 一般 '`a.txt`'; printf '2. 第二點\n' >>"$(plan_of P1)/工單-1-測試.md"
go P1 '{"review":["过\n- 驗收點 1｜通過｜{ticket}\n","过\n- 驗收點 1｜通過｜{ticket}\n- 驗收點 2｜通過｜{ticket}\n"]}'; calls P1
echo "===== P2 重號 → 補驗仍重號 → 停；原樣續跑不重派"
mk P2 工單-1-測試 一般 '`a.txt`'; printf '2. 第二點\n' >>"$(plan_of P2)/工單-1-測試.md"
go P2 '{"review":"过\n- 驗收點 1｜通過｜{ticket}\n- 驗收點 1｜通過｜{ticket}\n- 驗收點 2｜通過｜{ticket}\n"}'; calls P2
echo "  審查首行：$(head -1 "$(plan_of P2)/審查-工單-1-測試.md")"
echo "-- 原樣續跑"; go P2 "$PASS"; calls P2
echo "===== P3 寫未驗 → 不能通過"
mk P3 工單-1-測試 一般 '`a.txt`'; go P3 '{"review":"过\n- 驗收點 1｜未驗｜裝置沒領到\n"}'; calls P3
echo "  審查首行：$(head -1 "$(plan_of P3)/審查-工單-1-測試.md")"
echo "===== P4 不適用：工單沒寫條件不能用；寫了條件可以"
mk P4 工單-1-測試 一般 '`a.txt`'; go P4 '{"review":"过\n- 驗收點 1｜不適用｜沒有這頁\n"}' | tail -1
mk P4b 工單-1-測試 一般 '`a.txt`'; python3 -B - "$(plan_of P4b)/工單-1-測試.md" <<'PY'
import sys;p=sys.argv[1];t=open(p).read();open(p,'w').write(t.replace('照需求改好','照需求改好（不適用條件：倉內沒有這頁）'))
PY
go P4b '{"review":"过\n- 驗收點 1｜不適用｜倉內沒有這頁，`ls lib`\n"}' | tail -1
echo "===== P6 新審查判过卻沒有逐點行 → 補驗仍沒有 → 停；原樣續跑不再重驗"
mk P6 工單-1-測試 一般 '`a.txt`'; go P6 '{"review":"过\n說明：都看過，沒問題\n"}' | tail -1; echo "-- 原樣續跑"; go P6 "$PASS" | tail -1
echo "===== P7 驗收點標題帶長註記也認得"
mk P7 工單-1-測試 一般 '`a.txt`'; python3 -B - "$(plan_of P7)/工單-1-測試.md" <<'PY'
import sys;p=sys.argv[1];t=open(p).read();open(p,'w').write(t.replace('## 驗收點\n','## 驗收點（審查員，上機，只測 375 寬）\n'))
PY
go P7 "$PASS" | tail -2
echo "===== P5 首行不在四選一 → 擋下"
mk P5 工單-1-測試 一般 '`a.txt`'; go P5 '{"review":"通過\n- 驗收點 1｜通過｜{ticket}\n"}' | tail -1

echo "===== R1 工單頭標高風險 → 通過後複核；不同意 → 不封存，原樣續跑仍停"
mk R1 工單-1-測試 高風險 '`a.txt`'; go R1 '{"複核":"不同意"}'; calls R1; echo "-- 原樣續跑"; go R1 '{"複核":"同意"}'; calls R1
echo "===== R2 一般單改 6 檔 300 行、含 password → 不升級、不複核、不抽查"
files=(); for i in 1 2 3 4 5 6; do f="lib/big$i.dart"; mkdir -p "$REPO/lib"; for j in $(seq 1 50); do echo "final password$j = 'x';"; done >"$REPO/$f"; files+=("\`$f\`"); done
mk R2 工單-1-測試 一般 "${files[@]}"; go R2 "$PASS"; calls R2
python3 -B -c "import json,sys;r=json.load(open(sys.argv[1]));print('  分級',r['tier'],'升級',r['upgraded'] or '無','複核',r['review2'],'抽查率',r['audit'])" "$(plan_of R2)/.路由-工單-1-測試.json"
rm -f "$REPO"/lib/big*.dart

echo "===== C1 同倉四單，1、2 共寫 a.txt，3、4 各寫各的 → 衝突依序、獨立並行"
for n in 1 2; do mk C1 工單-$n-測試 一般 '`a.txt`'; done; mk C1 工單-3-測試 一般 '`b.txt`'; mk C1 工單-4-測試 一般 '`c.txt`'
STUB_BUILD_SLEEP=2 go C1 "$PASS"
python3 -B - "$(plan_of C1)/calls.log" <<'PY'
import sys
span={l.split()[1][:-3]:(float(l.split()[2]),float(l.split()[3])) for l in open(sys.argv[1]) if l.startswith('區間')}
over=lambda a,b:span[a][0]<span[b][1] and span[b][0]<span[a][1]
for a,b in (('工單-1-測試','工單-2-測試'),('工單-1-測試','工單-3-測試'),('工單-1-測試','工單-4-測試'),('工單-3-測試','工單-4-測試')):
    print(f'  {a[:4]} 與 {b[:4]} 施工{"重疊" if over(a,b) else "不重疊"}')
PY

echo "===== T1 打回類型：邏輯 → 返工升 plan；介面、沒寫 → 不升；高風險返工仍 slow"
OK='"过\n- 驗收點 1｜通過｜{ticket}\n"'
mk T1 工單-1-測試 一般 '`a.txt`'; go T1 "{\"review\":[\"打回\n1. 判斷錯\n打回類型：邏輯\n\",$OK]}" >/dev/null; echo "  邏輯：$(grep 施工 "$(plan_of T1)/calls.log" | cut -d' ' -f2 | tr '\n' ' ')"
mk T2 工單-1-測試 一般 '`a.txt`'; go T2 "{\"review\":[\"打回\n1. 間距\n打回類型：介面\n\",$OK]}" >/dev/null; echo "  介面：$(grep 施工 "$(plan_of T2)/calls.log" | cut -d' ' -f2 | tr '\n' ' ')"
mk T3 工單-1-測試 一般 '`a.txt`'; go T3 "{\"review\":[\"打回\n1. 不對\n\",$OK]}" >/dev/null; echo "  沒寫：$(grep 施工 "$(plan_of T3)/calls.log" | cut -d' ' -f2 | tr '\n' ' ')｜$(grep -o '類型：.*' "$(plan_of T3)/plan.run.log")"
mk T4 工單-1-測試 高風險 '`a.txt`'; go T4 "{\"review\":[\"打回\n1. 不對\n打回類型：邏輯\n\",$OK],\"複核\":\"同意\"}" >/dev/null; echo "  高風險邏輯：$(grep 施工 "$(plan_of T4)/calls.log" | cut -d' ' -f2 | tr '\n' ' ')"
echo "===== T5 連續打回 → 第三次停下，不請診斷、顧問"
mk T5 工單-1-測試 一般 '`a.txt`'; go T5 '{"review":"打回\n1. 不對\n打回類型：介面\n"}'; calls T5

echo "===== M1 合驗（兩張共寫 a.txt）：缺一張的分節 → 補驗補齊 → 通過"
mk M1 工單-1-測試 一般 '`a.txt`'; mk M1 工單-2-測試 一般 '`a.txt`'
go M1 '{"review":["过\n## 工單-1-測試.md\n- 驗收點 1｜通過｜{dir}/工單-1-測試.md\n","过\n## 工單-1-測試.md\n- 驗收點 1｜通過｜{dir}/工單-1-測試.md\n## 工單-2-測試.md\n- 驗收點 1｜通過｜{dir}/工單-2-測試.md\n"]}'; calls M1

echo "===== M2 合驗兩張各自打回：工單-1 介面、工單-2 邏輯 → 各用各的返工模型"
mk M2 工單-1-測試 一般 '`a.txt`'; mk M2 工單-2-測試 一般 '`a.txt`'
go M2 '{"review":["打回\n返工：工單-1-測試.md\n間距不對\n打回類型：介面\n返工：工單-2-測試.md\n判斷錯\n打回類型：邏輯\n"]}' >/dev/null
for n in 1 2; do python3 -B -c "import json,sys;print('  工單-$n 打回類型',json.load(open(sys.argv[1]))['reject_types'])" "$(plan_of M2)/.路由-工單-$n-測試.json"; done
echo "  施工模型：$(grep 施工 "$(plan_of M2)/calls.log" | cut -d' ' -f2 | tr '\n' ' ')"
echo "===== M3 合驗（一般單＋驗證單同寫 a.txt）只打回驗證單 → 驗證單停，一般單續驗封存；原樣續跑驗證單仍停"
mk M3 工單-1-測試 一般 '`a.txt`'; mk M3 工單-2-測試 一般 '`a.txt`'
python3 -B - "$(plan_of M3)/工單-2-測試.md" <<'PY'
import sys;p=sys.argv[1];t=open(p).read();open(p,'w').write(t.replace('- 分級：一般\n','- 分級：一般\n- 類型：驗證\n'))
PY
go M3 '{"review":["打回\n返工：工單-2-測試.md\n列表空白\n打回類型：邏輯\n","过\n- 驗收點 1｜通過｜{ticket}\n"]}'; calls M3
echo "-- 原樣續跑"; go M3 "$PASS"; calls M3
echo "===== N1 舊表頭「- 驗收分工：一般介面」與巢狀子項不算驗收點"
mk N1 工單-1-測試 一般 '`a.txt`'; python3 -B - "$(plan_of N1)/工單-1-測試.md" <<'PY'
import sys;p=sys.argv[1];t=open(p).read()
t=t.replace('- 分級：一般\n','- 分級：一般\n- 驗收分工：一般介面\n').replace('1. 清單內檔案照需求改好\n','1. 清單內檔案照需求改好\n   - 子項 a\n   - 子項 b\n2. 第二點\n')
open(p,'w').write(t)
PY
echo "  驗收點數：$(cd "$ROOT/scripts" && python3 -B ticket-quality.py points "$(plan_of N1)/工單-1-測試.md")"

echo "===== Q 量測：時間線與排隊秒數（T1）"
python3 -B - "$HOME/.omp/agent" "$(plan_of T1)" <<'PY'
import json,sys
from pathlib import Path
base,plan=Path(sys.argv[1]),str(Path(sys.argv[2]).resolve())
for l in open(base/'dispatch-timeline.jsonl'):
    r=json.loads(l)
    if r['plan']==plan:print('  時間線',r['event'],{k:r[k] for k in ('type','written','rejects','tier') if k in r})
for l in open(base/'dispatch-usage.jsonl'):
    r=json.loads(l)
    if r['plan']==plan:print('  帳本',r['stage'],'排隊秒數',r.get('queued'))
PY
echo "  plan.run.log 首行：$(head -1 "$(plan_of T1)/plan.run.log" | cut -c1-40)"
