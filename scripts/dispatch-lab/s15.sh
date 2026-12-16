. "$(dirname "$0")/lib.sh"
# N1 事項標題前綴：替身 orca 把一張事項的標題、狀態、關聯存在 JSON 裡，逐步看腳本寫成什麼
mkdir -p "$ROOT/n1bin" && cat >"$ROOT/n1bin/orca" <<'PY'
#!/usr/bin/env python3
import json, os, sys
args = [a for a in sys.argv[1:] if a != '--json']
store = os.environ['N1_ITEM']
item = json.load(open(store))
if args[:3] == ['bot', 'item', 'set']:
    for flag, key in (('--title', 'title'), ('--status', 'status')):
        if flag in args:
            item[key] = args[args.index(flag) + 1].replace('-', '_') if key == 'status' else args[args.index(flag) + 1]
elif args[:3] == ['bot', 'item', 'link']:
    item['links'].append(args[4])
json.dump(item, open(store, 'w'), ensure_ascii=False)
print(json.dumps({'ok': True, 'result': {'item': item}}, ensure_ascii=False))
PY
chmod +x "$ROOT/n1bin/orca"
export PATH=$ROOT/n1bin:$PATH ORCA_AGENT_SESSION_ID=lab N1_ITEM=$ROOT/item.json
lead_on() { python3 -B - "$ROOT/scripts/routing.json" "$1" <<'PY'
import json,sys;p=sys.argv[1];d=json.load(open(p));d['item_lead']=json.loads(sys.argv[2]);json.dump(d,open(p,'w'),ensure_ascii=False,indent=2)
PY
}
# item <狀態> <.orca-事項 內容> <需求>：重置事項和需求目錄
item() { local plan=$(plan_of "$3"); mkdir -p "$plan"; printf '%s' "$2" >"$plan/.orca-事項"
  printf '{"number":7,"title":"杏探：封面角標對 Figma","status":"%s","links":[]}' "$1" >"$N1_ITEM"; }
show() { python3 -B -c "import json,sys;i=json.load(open(sys.argv[1]));print('  ',sys.argv[2],'→',i['title'],'｜',i['status'],'｜',i['links'])" "$N1_ITEM" "$1"; }
# say <需求> <python 表達式…>：逐句送進 note()，每句送完印事項
say() { local plan=$(plan_of "$1"); shift; (cd "$ROOT/scripts" && python3 -B - "$plan" "$N1_ITEM" "$@" <<'PY'
import json,sys,dispatch_usage as d
plan,store=sys.argv[1:3]
for step in sys.argv[3:]:
    kw=json.loads(step); text=kw.pop('text')
    d.note(plan,text,**kw).result()
    i=json.load(open(store)); print('  ',text.splitlines()[0][:22],'→',i['title'],'｜',i['status'])
PY
) }

echo "===== L1 Bot 的事項，工作區已開：施工、排隊、驗收逐步換前綴；暫停非外部 → 等Bot 仍進行中"
lead_on '["T"]'; item waiting 7 L1
say L1 '{"text":"開始派工：2 張工單，進度逐條寫在這裡","status":"in-progress","lead":"施工"}' '{"text":"repo 第 1 波：排隊：等檔案 a.dart ← 需求-X"}' \
  '{"text":"repo 第 1 波：開始驗收 工單-1.md"}' '{"text":"repo 第 1 波：通過並封存 工單-1.md"}' \
  '{"text":"暫停 · 第 1 波未通過\n工單-2 · 需改工單","status":"in-progress","lead":"等Bot"}'
echo "===== L2 Bot 的事項：沒過的全是外部阻塞 → 外部、等待中；全部通過 → 等Bot（不替它關）"
item in_progress 7 L2
say L2 '{"text":"暫停 · 第 1 波未通過\n工單-1 · 阻塞","status":"waiting","lead":"外部"}' '{"text":"全部工單通過","status":"done","lead":"等Bot"}'
echo "===== L3 Bot 的事項掛著問題（需要你）：前綴照寫，狀態不動"
item needs_you 7 L3
say L3 '{"text":"repo 第 1 波：施工 工單-1.md","status":"in-progress"}'
echo "===== L4 腳本自己開的事項：全部通過 → 去前綴、完成"
item in_progress '7 自動' L4
say L4 '{"text":"repo 第 1 波：開始驗收 工單-1.md"}' '{"text":"全部工單通過","status":"done","lead":""}'
echo "===== L4b Bot 已關掉的事項：續跑暫停不把它重新打開"
item done 7 L4b
say L4b '{"text":"暫停 · 第 1 波未通過\n工單-2 · 需改工單","status":"in-progress","lead":"等Bot"}'
echo "===== L4c 暫停後需求巡查留著：事項開著不叫，已關、沒有事項才叫醒，一小時內不重複，目錄歸檔就收掉"
mkdir -p "$HOME/.omp/run/plan-patrol"; pkey=00000000000000000000000000000002
printf '{"id":"auto-2","plan":"%s","start":0,"pid":0,"chat":"lab"}' "$(plan_of L4c)" >"$HOME/.omp/run/plan-patrol/$pkey"
(cd "$ROOT/scripts" && OMP_ORCA_PATROL=$pkey python3 -B plan-watch.py pause)
woke() { (cd "$ROOT/scripts"; python3 -B plan-watch.py check $pkey; echo "   $1 → precheck $? $(jq -c '{orphan,done}' "$HOME/.omp/run/plan-patrol/$pkey" 2>/dev/null || echo 狀態檔已刪)"); }
item waiting 7 L4c; woke 事項等待中
item done 7 L4c; woke 事項已關
woke 一小時內再查
again() { jq -c '.retryAfter=0|del(.orphan)' "$HOME/.omp/run/plan-patrol/$pkey" >"$ROOT/p.json" && mv "$ROOT/p.json" "$HOME/.omp/run/plan-patrol/$pkey"; }
again
rm "$(plan_of L4c)/.orca-事項"; woke 沒有事項
again
mv "$(plan_of L4c)" "$ROOT/archived-L4c"; woke 目錄已歸檔
echo "===== L5 工作區沒開：標題不動，Bot 的事項狀態不動（和現行一致）"
lead_on '["W"]'; item waiting 7 L5
say L5 '{"text":"repo 第 1 波：施工 工單-1.md","status":"in-progress"}'
echo "===== L6 掛需求巡查；卡住 → ⚠卡住，恢復 → 換回當下階段"
lead_on '["T"]'; item in_progress 7 L6; plan=$(plan_of L6)
mkdir -p "$HOME/.omp/run/plan-patrol" && key=00000000000000000000000000000001
printf '{"id":"auto-1","plan":"%s","start":0,"pid":0,"chat":"lab"}' "$plan" >"$HOME/.omp/run/plan-patrol/$key"
(cd "$ROOT/scripts" && OMP_ORCA_PATROL=$key python3 -B -c "import sys,dispatch_usage as d;d.link_patrol(sys.argv[1])" "$plan"); show 掛巡查
printf '%s /r/repo 第 1 波 排隊：等檔案 a.dart ← 需求-X\n' "$(date '+%F %T')" >"$plan/plan.run.log"
(cd "$ROOT/scripts" && python3 -B - "$HOME/.omp/run/plan-patrol/$key" <<'PY'
import importlib.util,json,sys
spec=importlib.util.spec_from_file_location('pw','plan-watch.py');pw=importlib.util.module_from_spec(spec);spec.loader.exec_module(pw)
x=json.load(open(sys.argv[1]))
pw.mark(x,'⚠卡住')
PY
); show 卡住
(cd "$ROOT/scripts" && python3 -B - "$HOME/.omp/run/plan-patrol/$key" <<'PY'
import importlib.util,json,sys
from pathlib import Path
spec=importlib.util.spec_from_file_location('pw','plan-watch.py');pw=importlib.util.module_from_spec(spec);spec.loader.exec_module(pw)
x=json.load(open(sys.argv[1]))
pw.mark(x)
PY
); show 恢復
