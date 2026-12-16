. "$(dirname "$0")/lib.sh"
# Dart MCP 有效呼叫計數與判過前檢查：替身 omp 按劇本留會話檔，直接跑 omp-stage.py 和 dart-check
PASS='{"複核":"同意"}'
mkdir -p "$ROOT/n20bin" && cat >"$ROOT/n20bin/omp" <<'PY'
#!/usr/bin/env python3
import json, os, sys
from pathlib import Path
a = sys.argv[1:]
if a[:2] == ['config', 'get']:
    print(json.dumps({'value': {'taskHigh': 'stub/sonnet:high', 'plan': 'stub/opus:medium', 'task': 'stub/sonnet:medium'}})); sys.exit(0)
sid = a[a.index('--session-id') + 1]
d = Path(os.environ['HOME']) / '.omp/agent/sessions/x'; d.mkdir(parents=True, exist_ok=True)
rows = [{'message': {'role': 'assistant', 'model': 'stub/sonnet', 'usage': {'input': 1, 'output': 1}, 'content': []}}]
for n, c in enumerate(json.load(open(os.environ['STUB20']))):
    call = {'type': 'toolCall', 'id': f'c{n}', 'name': c['name'], 'arguments': c.get('arguments', {})}
    rows.append({'message': {'role': 'assistant', 'content': [call]}})
    rows.append({'message': {'role': 'toolResult', 'toolCallId': f'c{n}', 'isError': c.get('isError', False),
                             'content': [{'type': 'text', 'text': c.get('result', '')}]}})
(d / f'0_{sid}.jsonl').write_text(''.join(json.dumps(r, ensure_ascii=False) + '\n' for r in rows))
PY
chmod +x "$ROOT/n20bin/omp"
# stage <需求> <階段> <劇本 JSON>：替身 omp 跑一個階段，印帳本的計數和 用量.md 那行
stage() { local plan=$(plan_of "$1"); printf '%s' "$3" >"$plan/script.json"
  (cd "$REPO" && PATH=$ROOT/n20bin:$PATH STUB20=$plan/script.json python3 -B "$ROOT/scripts/omp-stage.py" "$2" "$plan/工單-1-測試.md" >/dev/null 2>&1)
  echo "  帳本：$(python3 -B -c "import json,sys;r=[json.loads(l) for l in open(sys.argv[1]) if json.loads(l)['plan']==sys.argv[2]][-1];print(r['stage'],'mobile',r['mobile'],'dart',r['dart'])" "$HOME/.omp/agent/dispatch-usage.jsonl" "$plan")"
  echo "  用量.md：$(tail -1 "$plan/用量.md" | grep -o 'safe_mobile [0-9]*，dart MCP[^，]*')"; }
check() { local plan=$(plan_of "$1"); (cd "$ROOT/scripts" && python3 -B omp-stage.py dart-check "$plan/工單-1-測試.md"; echo "  退出碼 $?"); }
MOB='{"name":"safe_mobile","arguments":{"action":"screen"},"result":"{}"}'
HELP='{"name":"bash","arguments":{"command":"mcp__dart_dtd --help 2>&1 | head"},"result":"mcp__dart_dtd — Manage live app connections"}'
LIST='{"name":"mcp__dart_dtd","arguments":{"command":"listDtdUris"},"result":"Found 1 Dart Tooling Daemon instance(s)"}'
BADCONN='{"name":"mcp__dart_vm_service","arguments":{"command":"connect","uri":"ws://x"},"result":"Error: No URI provided for connect command.","isError":true}'
CONN='{"name":"bash","arguments":{"command":"mcp__dart_vm_service connect --appUri ws://127.0.0.1:1/t=/ws"},"result":"Successfully connected to ws://127.0.0.1:1/t=/ws."}'
ERRS='{"name":"mcp__dart_get_runtime_errors","arguments":{},"result":"No runtime errors found."}'
BADERRS='{"name":"mcp__dart_get_runtime_errors","arguments":{},"result":"Error: not connected","isError":true}'
TREE='{"name":"bash","arguments":{"command":"mcp__dart_widget_inspector get_widget_tree --summaryOnly --appUri ws://127.0.0.1:1/t=/ws > tree.json; wc -c tree.json"},"result":"Successfully connected to ws://127.0.0.1:1/t=/ws.\n559311 tree.json"}'
ANALYZE='{"name":"mcp__dart_analyze_files","arguments":{"roots":[]},"result":"No errors"}'

echo "===== D0 開關關著、派工照舊：標準替身跑一單封存，帳本多一欄 dart 計數，檢查不上機的單回「過」"
mk D0 工單-1-測試 一般 '`a.txt`'; go D0 "$PASS" | tail -1; python3 -B -c "import json,sys;print('  帳本 dart：',[json.loads(l)['dart'] for l in open(sys.argv[1]) if json.loads(l)['plan']==sys.argv[2]])" "$HOME/.omp/agent/dispatch-usage.jsonl" "$(plan_of D0)"
check D0

printf 'name: lab\n' >"$REPO/pubspec.yaml"
echo "===== D1 上機驗收但只查說明、只連線、連線報錯、靜態分析：有效呼叫 0 → 缺（讀錯、讀樹都缺）"
mk D1 工單-1-測試 一般 '`a.txt`'
printf '\n介面驗收點：頁面間距\n' >>"$(plan_of D1)/工單-1-測試.md"
stage D1 驗收 "[$MOB,$HELP,$LIST,$BADCONN,$ANALYZE]"; check D1
echo "===== D2 讀到執行期錯誤、也讀到 Widget 樹（直接呼叫和 bash 命令兩種寫法）→ 過"
mk D2 工單-1-測試 一般 '`a.txt`'; printf '\n介面驗收點：頁面間距\n' >>"$(plan_of D2)/工單-1-測試.md"
stage D2 驗收 "[$MOB,$CONN,$ERRS,$TREE]"; check D2
echo "===== D3 只讀了執行期錯誤，介面驗收點沒讀 Widget 樹 → 缺：讀 Widget 樹"
mk D3 工單-1-測試 一般 '`a.txt`'; printf '\n介面驗收點：頁面間距\n' >>"$(plan_of D3)/工單-1-測試.md"
stage D3 驗收 "[$MOB,$CONN,$ERRS]"; check D3
echo "===== D4 讀執行期錯誤失敗（isError）不計 → 缺：讀執行期錯誤"
mk D4 工單-1-測試 一般 '`a.txt`'; stage D4 取證 "[$MOB,$BADERRS]"; check D4
echo "===== D5 取證有有效呼叫、驗收補驗沒有：兩階段合計 → 過；施工重做後歸零 → 缺"
mk D5 工單-1-測試 一般 '`a.txt`'; stage D5 取證 "[$MOB,$CONN,$ERRS]"; stage D5 驗收 "[$MOB]"; check D5
stage D5 施工 "[]" >/dev/null; stage D5 驗收 "[$MOB]" >/dev/null; check D5
echo "===== D6 H5（iPhone Safari）單不要求"
mk D6 工單-1-測試 一般 '`a.txt`'; printf '\n- 裝置：iPhone Safari\n介面驗收點：頁面間距\n' >>"$(plan_of D6)/工單-1-測試.md"
stage D6 驗收 "[$MOB]" >/dev/null; check D6
echo "===== D7 開關 dart_mcp_required 打開：缺 → 退出碼 1，過仍是 0"
python3 -B - "$ROOT/scripts/routing.json" <<'PY'
import json,sys;p=sys.argv[1];d=json.load(open(p));d['dart_mcp_required']=True;json.dump(d,open(p,'w'),ensure_ascii=False,indent=2)
PY
check D1; check D2
