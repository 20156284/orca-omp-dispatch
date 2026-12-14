. "$(dirname "$0")/lib.sh"
echo x >"$REPO/a.txt"
echo "===== A 高風險：複核不同意"; mk A 工單-1-測試 高風險 '`a.txt`'; go A '{"複核":"不同意"}'
echo "-- A1 原樣續跑"; go A '{"複核":"同意"}'
p=$(plan_of A); echo "   加驗檔：$(tr -d '\n ' <"$p/.加驗-工單-1-測試.json" | cut -c1-200)"
echo "-- A2 回執尾巴加一個空格後續跑（替身複核改回同意）"; cp -p "$p/回執-工單-1-測試.md" "$p/回執.bak"; printf ' ' >>"$p/回執-工單-1-測試.md"; go A '{"複核":"同意"}'
echo "===== A' 高風險：複核不同意 → 刪掉加驗檔後續跑"; mk A2 工單-1-測試 高風險 '`a.txt`'; go A2 '{"複核":"不同意"}' >/dev/null 2>&1; rm "$(plan_of A2)/.加驗-工單-1-測試.json"; go A2 '{"複核":"同意"}'
echo "===== A'' 高風險：複核不同意 → 把加驗檔的不同意改成同意後續跑"; mk A3 工單-1-測試 高風險 '`a.txt`'; go A3 '{"複核":"不同意"}' >/dev/null 2>&1
python3 -B - "$(plan_of A3)/.加驗-工單-1-測試.json" <<'PY'
import sys,json;p=sys.argv[1];d=json.load(open(p));d['複核']['verdict']='同意';open(p,'w').write(json.dumps(d,ensure_ascii=False))
PY
go A3 '{"複核":"不同意"}'
echo "===== A4 高風險：複核不同意 → 工單補一行後續跑"; mk A4 工單-1-測試 高風險 '`a.txt`'; go A4 '{"複核":"不同意"}' >/dev/null 2>&1; printf '\n負責人：複核看錯，理由如下…\n' >>"$(plan_of A4)/工單-1-測試.md"; go A4 '{"複核":"同意"}'
echo "===== B 高風險：複核逾時（非零退出）"; mk B 工單-1-測試 高風險 '`a.txt`'; go B '{"複核":"fail"}'; echo "-- 原樣續跑（複核這次同意）"; go B '{"複核":"同意"}'
echo "-- B 封存後改加驗檔 → 封存狀態"; printf ' ' >>"$(plan_of B)/.加驗-工單-1-測試.json"; echo "   $(sealed "$(plan_of B)/工單-1-測試.md")"
echo "===== F 複核首行變體"; i=0; for v in '同意前須補證' '同意。' '**同意**' '結論：同意' '同意'; do i=$((i+1)); mk F$i 工單-1-測試 高風險 '`a.txt`'; printf '  [%s] ' "$v"; go F$i "{\"複核\":\"$v\",\"抽查\":\"同意\"}" 2>&1 | tr '\n' ' '; echo; done
echo "===== D 高風險：依據引用的證據不存在被格式閘擋 → 補檔後續跑"; mk D 工單-1-測試 高風險 '`a.txt`'
go D '{"review":"过\n核對：已改\n依據：{dir}/證據/工單-1-測試/上機.log\n未驗：無\n","複核":"同意","抽查":"同意"}'; echo ok >"$(plan_of D)/證據/工單-1-測試/上機.log"; echo "-- 補證後續跑"; go D '{"複核":"同意","抽查":"同意"}'
