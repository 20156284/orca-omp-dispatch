. "$(dirname "$0")/lib.sh"
export CRASH_FLAG=$ROOT/var/crash
PASS='{"抽查":"同意","複核":"同意"}'
edit() { python3 -B - "$@" <<'PY'
import sys,json
p,expr=sys.argv[1],sys.argv[2];d=json.load(open(p));exec(expr);open(p,'w').write(json.dumps(d,ensure_ascii=False,indent=1)+'\n')
PY
}
show() { python3 -B -c "
import json,sys,os
r=json.load(open(sys.argv[1]));d=sys.argv[2]
print('   分級 %s｜升級 %s｜送驗.diff %s 位元組'%(r['tier'],[(u['to'],u['why'][0]) for u in r['upgraded']] or '無',os.path.getsize(d) if os.path.exists(d) else '無檔'))" "$1/.路由-工單-1-測試.json" "$1/證據/工單-1-測試/送驗.diff"; }
echo "===== Z5 舊單（已有路由、清單不清楚→整倉比對）：250 個未追蹤文字檔，另有一張 3 MB 隨機位元組的圖檔排在第 200 個之後"
echo x >"$REPO/a.txt"; mk Z5 工單-1-測試 一般 '`a.txt`'; go Z5 '{"review":"阻塞\n環境\n"}' >/dev/null 2>&1; p=$(plan_of Z5)
python3 -B - "$p/工單-1-測試.md" <<'PY'
import sys;p=sys.argv[1];t=open(p).read().replace('  - `a.txt`\n','  - `a.txt`\n  - 其餘照現有檔\n');open(p,'w').write(t)
PY
mkdir -p "$REPO/bulk"; for i in $(seq 100 349); do echo "line $i" >"$REPO/bulk/f$i.txt"; done
python3 -B -c "
import random;random.seed(7);open('$REPO/bulk/z_shot.png','wb').write(b'\x89PNG\r\n\x1a\n'+bytes(random.getrandbits(8) for _ in range(3<<20)))"
s=$(date +%s); go Z5 "$PASS" 2>&1 | head -3 | cut -c1-160; show "$p"; echo "   耗時 $(( $(date +%s)-s )) 秒"
python3 -B - "$REPO/bulk/z_shot.png" "$ROOT/scripts/routing.json" <<'PY'
import sys,re,json
t=open(sys.argv[1],errors='replace').read(1<<20);pat=json.load(open(sys.argv[2]))['sensitive']
print('   圖檔前 1 MB 被當文字掃，命中：',sorted({m.group(0).lower() for m in re.finditer(pat,t,re.I)}))
PY
rm -rf "$REPO/bulk"
echo "===== Z8 施工寫了一半程式就退出（沒有回執）→ 續跑"
echo x >"$REPO/a.txt"; mk Z8 工單-1-測試 一般 '`a.txt`'; p=$(plan_of Z8); touch "$CRASH_FLAG"; echo "一次性操作 · 已投票" >"$p/操作紀錄.md"
go Z8 "$PASS"; echo "   中斷後：回執=「$(head -1 "$p/回執-工單-1-測試.md" 2>/dev/null)」 審查=「$(head -1 "$p/審查-工單-1-測試.md" 2>/dev/null)」 a.txt 行數 $(wc -l <"$REPO/a.txt" | tr -d ' ') 用量列 $(grep -c 施工 "$p/用量.md" 2>/dev/null) 檢查點 $(ls "$p"/.工單-1-測試.施工.json 2>/dev/null | wc -l | tr -d ' ')"
echo "-- 續跑"; go Z8 "$PASS"; echo "   續跑後：回執=「$(head -1 "$p/回執-工單-1-測試.md")」 a.txt 行數 $(wc -l <"$REPO/a.txt" | tr -d ' ') 操作紀錄仍在 $(ls "$p/操作紀錄.md" | wc -l | tr -d ' ')"; echo "   施工提示詞有沒有帶上次中斷的說明：$(grep -c '中斷\|中断' <<<"$(python3 -B -c "
import json,glob,os
fs=sorted(glob.glob(os.environ['HOME']+'/.omp/agent/sessions/x/*.jsonl'),key=os.path.getmtime)
for f in fs[::-1]:
    t=json.loads(open(f).readline())['message']['content']
    if t.startswith('你是施工工人') and '需求-Z8' in t:print(t);break")") 處"
echo x >"$REPO/a.txt"
