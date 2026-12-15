. "$(dirname "$0")/lib.sh"
PASS='{"抽查":"同意","複核":"同意"}'
edit() { python3 -B - "$@" <<'PY'
import sys,json
p,expr=sys.argv[1],sys.argv[2];d=json.load(open(p));exec(expr);open(p,'w').write(json.dumps(d,ensure_ascii=False,indent=1)+'\n')
PY
}
one() { go "$1" "$PASS" 2>&1 | head -2 | tr '\n' ' ' | cut -c1-150; echo; }
echo "===== Z1 新單清單寫法：哪些被派前拒絕"
mkdir -p "$REPO/app/[id]" "$REPO/assets/img"; echo x >"$REPO/app/[id]/page.tsx"; echo x >"$REPO/lib/new.js"
printf ' a 逐檔反引號（基準）：';            mk Z1a 工單-1-測試 一般 '`a.txt`'; one Z1a
printf ' b 路徑含方括號 app/[id]/page.tsx：'; mk Z1b 工單-1-測試 一般 '`app/[id]/page.tsx`'; one Z1b
printf ' c 反引號後加註記 `lib/new.js`（新增）：'; mk Z1c 工單-1-測試 一般 '`lib/new.js`（新增）'; one Z1c
printf ' d 前綴「新增 」：';                  mk Z1d 工單-1-測試 一般 '新增 `lib/new.js`'; one Z1d
printf ' e 一個檔加一個目錄 `assets/img/`：';  mk Z1e 工單-1-測試 一般 '`a.txt`' '`assets/img/`'; one Z1e
printf ' f 沒有「改的文件」的排查單（非驗證）：'; mk Z1f 工單-1-測試 一般; python3 -B - "$(plan_of Z1f)/工單-1-測試.md" <<'PY'
import sys;p=sys.argv[1];t=open(p).read().replace('- 改的文件：\n','');open(p,'w').write(t)
PY
one Z1f
printf ' g 同上但標「- 類型：驗證」：'; mk Z1g 工單-1-測試 一般; python3 -B - "$(plan_of Z1g)/工單-1-測試.md" <<'PY'
import sys;p=sys.argv[1];t=open(p).read().replace('- 改的文件：\n','- 類型：驗證\n');open(p,'w').write(t)
PY
one Z1g
printf ' h 清單寫在同一行 `a.txt`、`lib/new.js`：'; mk Z1h 工單-1-測試 一般 '`a.txt`、`lib/new.js`'; one Z1h
printf ' i 全形冒號後直接列（- 改的文件：`a.txt`）：'; mk Z1i 工單-1-測試 一般; python3 -B - "$(plan_of Z1i)/工單-1-測試.md" <<'PY'
import sys;p=sys.argv[1];t=open(p).read().replace('- 改的文件：\n','- 改的文件：`a.txt`\n');open(p,'w').write(t)
PY
one Z1i
printf ' j 沒寫分級：'; mk Z1j 工單-1-測試 一般 '`a.txt`'; python3 -B - "$(plan_of Z1j)/工單-1-測試.md" <<'PY'
import sys;p=sys.argv[1];t=open(p).read().replace('- 分級：一般\n','');open(p,'w').write(t)
PY
one Z1j
printf ' k 舊需求（已有 plan.run.log）的單沒分級、清單也寫不清楚（應拒派）：'; mk Z1k 工單-1-測試 一般; python3 -B - "$(plan_of Z1k)/工單-1-測試.md" <<'PY'
import sys;p=sys.argv[1];t=open(p).read().replace('- 分級：一般\n','');open(p,'w').write(t)
PY
python3 -B -c "import json,sys,os;open(os.path.expanduser('~/.omp/agent/dispatch-usage.jsonl'),'a').write(json.dumps({'plan':os.path.realpath(sys.argv[1]),'ticket':'工單-1-測試','stage':'施工','session':'old','model':'m','level':'','tokens':None,'calls':0,'retry':False,'status':0})+'\n')" "$(plan_of Z1k)"; echo x >"$REPO/a.txt"; one Z1k
printf ' m 照抄四個選項「- 分級：簡單／一般／複雜／高風險」：'; mk Z1m 工單-1-測試 一般 '`a.txt`'; python3 -B - "$(plan_of Z1m)/工單-1-測試.md" <<'PY'
import sys;p=sys.argv[1];t=open(p).read().replace('- 分級：一般','- 分級：簡單／一般／複雜／高風險');open(p,'w').write(t)
PY
one Z1m
printf ' n 兩行分級：'; mk Z1n 工單-1-測試 一般 '`a.txt`'; python3 -B - "$(plan_of Z1n)/工單-1-測試.md" <<'PY'
import sys;p=sys.argv[1];t=open(p).read().replace('- 分級：一般','- 分級：簡單\n- 分級：複雜');open(p,'w').write(t)
PY
one Z1n
printf ' o 沒分級、只建空的 plan.run.log：'; mk Z1o 工單-1-測試 一般 '`a.txt`'; python3 -B - "$(plan_of Z1o)/工單-1-測試.md" <<'PY'
import sys;p=sys.argv[1];t=open(p).read().replace('- 分級：一般\n','');open(p,'w').write(t)
PY
: >"$(plan_of Z1o)/plan.run.log"; one Z1o
printf ' p 沒分級、手寫路由檔：'; mk Z1p 工單-1-測試 一般 '`a.txt`'; python3 -B - "$(plan_of Z1p)/工單-1-測試.md" <<'PY'
import sys;p=sys.argv[1];t=open(p).read().replace('- 分級：一般\n','');open(p,'w').write(t)
PY
echo '{"tier":"簡單","roles":{},"audit":0,"review2":false,"rejects":0,"upgraded":[],"arm":"control","policy":"v3"}' >"$(plan_of Z1p)/.路由-工單-1-測試.json"; one Z1p
printf ' q 單一值帶註記「- 分級：一般（只改文案）」：'; mk Z1q 工單-1-測試 一般 '`a.txt`'; python3 -B - "$(plan_of Z1q)/工單-1-測試.md" <<'PY'
import sys;p=sys.argv[1];t=open(p).read().replace('- 分級：一般','- 分級：一般（只改文案）');open(p,'w').write(t)
PY
one Z1q
printf ' l 分級寫簡體「- 分级：简单」：'; mk Z1l 工單-1-測試 一般 '`a.txt`'; python3 -B - "$(plan_of Z1l)/工單-1-測試.md" <<'PY'
import sys;p=sys.argv[1];t=open(p).read().replace('- 分級：一般','- 分级：简单');open(p,'w').write(t)
PY
one Z1l
rm -rf "$REPO/app" "$REPO/assets" "$REPO/lib/new.js"
echo "===== Z2 舊路由（沒有 rejects_sha）靠 mtime 判斷"
echo "-- a rejects=3、最後審查是打回、工單沒動 → 續跑"; mk Z2a 工單-1-測試 一般 '`a.txt`'; go Z2a '{"review":"打回\n1. 不對\n"}' >/dev/null 2>&1; p=$(plan_of Z2a)
edit "$p/.路由-工單-1-測試.json" "d['rejects']=3;d.pop('rejects_sha',None)"; touch -r "$p/審查-工單-1-測試.md" "$p/工單-1-測試.md"; go Z2a "$PASS"
echo "-- b 同一張，只 touch 工單（內容不變）→ 續跑"; sleep 1; touch "$p/工單-1-測試.md"; go Z2a '{"review":"打回\n1. 還是不對\n"}'
python3 -B -c "import json,sys;r=json.load(open(sys.argv[1]));print('   路由 rejects=',r['rejects'])" "$p/.路由-工單-1-測試.json"
echo "-- c 舊腳本第 1 次打回後中斷（腳本已把打回段追加進工單，工單比審查新）→ 新腳本續跑後的次數"
mk Z2c 工單-1-測試 一般 '`a.txt`'; go Z2c '{"review":["打回\n1. 不對\n","阻塞\n掛了\n"]}' >/dev/null 2>&1; p=$(plan_of Z2c); edit "$p/.路由-工單-1-測試.json" "d.pop('rejects_sha',None)"
sleep 1; echo 恢復 >"$p/解除阻塞-工單-1-測試.md"; go Z2c '{"review":"打回\n1. 不對\n"}' | tail -2
python3 -B -c "import json,sys;r=json.load(open(sys.argv[1]));print('   路由 rejects=',r['rejects'],'（實際已打回',open(sys.argv[2]).read().count('輪打回，只修本單範圍')+1,'次）')" "$p/.路由-工單-1-測試.json" "$p/工單-1-測試.md"
echo "===== Z4 帳本優先：複核不同意 → 只在 dispatch-extra.jsonl 尾巴追加一列「同意」（不刪任何東西）→ 續跑"
mk Z4 工單-1-測試 高風險 '`a.txt`'; go Z4 '{"複核":"不同意","抽查":"同意"}' | tail -2
python3 -B - "$HOME/.omp/agent/dispatch-extra.jsonl" <<'PY'
import sys,json
p=sys.argv[1];rows=[json.loads(l) for l in open(p)];r=[x for x in rows if x['plan']=='需求-Z4'][-1];r=dict(r,verdict='同意',at=r['at']+1)
open(p,'a').write(json.dumps(r,ensure_ascii=False)+'\n')
PY
go Z4 '{"複核":"不同意","抽查":"同意"}'
