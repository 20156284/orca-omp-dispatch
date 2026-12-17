"""Run one OMP stage with a fresh session and record observed usage."""
import contextlib
import json
import os
from pathlib import Path
import re
import shlex
import signal
import subprocess
import sys
import uuid
import time
import dispatch_usage as metrics
import ticket_seal
import ticket_spec


def visual_read(ticket, source, message):
    """只認本單原圖與成功的 read 回傳。工具可能縮圖，留原件摘要而非回傳內容。"""
    when = message.get('timestamp')
    if (not isinstance(source, str) or message.get('toolName') != 'read' or message.get('isError') is not False
            or not isinstance(when, int) or not 0 < when <= time.time_ns() // 1000000
            or not any(isinstance(c, dict) and c.get('type') == 'image' and c.get('data')
                       and c.get('mimeType') in ('image/png', 'image/jpeg', 'image/webp')
                       for c in message.get('content') or [])):
        return None
    path = Path(os.path.abspath(source))
    folder = ticket.parent.resolve() / '證據' / ticket.stem
    if not path.is_relative_to(folder) or path.suffix.lower() not in ('.png', '.jpg', '.jpeg', '.webp'):
        return None
    try:
        details = message.get('details') or {}
        if not path.is_file() or path.resolve(strict=True) != path or Path(source).resolve(strict=True) != path:
            return None
        stat = path.stat()
        if (not stat.st_size or stat.st_mtime_ns > when * 1000000 or not isinstance(details, dict)
                or details.get('fileSize', stat.st_size) != stat.st_size
                or details.get('mediaPath', str(path)) != str(path)):
            return None
        digest = ticket_seal.digest(path)
        after = path.stat()
        if digest and os.path.samestat(stat, after) and after.st_ctime_ns == stat.st_ctime_ns:
            return str(path), digest
    except (OSError, ValueError, RuntimeError):
        return None


def run():
    stage, path, *args = sys.argv[1:]
    ticket = Path(path)
    roles = json.loads(subprocess.check_output(
        ['omp', 'config', 'get', 'modelRoles', '--json'], cwd=Path.home()
    ))['value']
    role = {'取證': 'task', '施工': 'plan', '驗收': 'taskHigh', '診斷': 'slow', '顧問': 'advisor',
            '抽查': 'slow', '複核': 'advisor'}[stage]
    body = ticket.read_text() if stage == '施工' else ''
    retry = stage == '施工' and '輪打回，只修本單範圍' in body
    # 派工時定下的路由檔優先；高風險以外的單，最近一次打回類型是邏輯才把返工升為 plan
    route_path = ticket.with_name('.路由-' + ticket.stem + '.json')
    route = json.loads(route_path.read_text()) if route_path.is_file() else None
    members = [Path(p) for p in re.findall(r'(?m)^- 工单：(.+)$', ticket.read_text())] if ticket.name.startswith('合驗-') else []
    if route is None and members:
        # 合驗沒有自己的路由檔：取成員單裡最高的分級
        order = ['簡單', '一般', '複雜', '高風險']
        found = [json.loads(f.read_text()) for m in members if (f := m.with_name('.路由-' + m.stem + '.json')).is_file()]
        if found:
            route = max(found, key=lambda r: order.index(r['tier']))
    if route:
        role = route['roles'].get(stage, role)
        if retry and route['tier'] != '高風險' and (route.get('reject_types') or [''])[-1] == '邏輯':
            role = 'plan'
    # Locked batches launched before this rollout keep their original model policy.
    lock = next((d / '.plan.lock' for d in ticket.absolute().parents if (d / '.plan.lock').is_dir()), None)
    if route is None and lock is not None and not (lock / 'flow-v2').is_file():
        if stage == '驗收':
            role = 'slow'
        elif stage == '施工':
            header = body.split('\n## 第 ', 1)[0].splitlines()
            hard = '- 難度：複雜' in header or '- 难度：复杂' in header
            role = 'taskHigh' if hard or retry else 'task'
    selected = roles[role]
    seen = {role}
    while selected.startswith('@'):
        alias = selected[1:]
        if alias in seen:
            raise ValueError(f"模型角色循環引用 {alias}")
        seen.add(alias)
        selected = roles[alias]
    model, separator, effort = selected.rpartition(':')
    if not separator or effort not in {'off', 'minimal', 'low', 'medium', 'high', 'xhigh', 'max', 'auto'}:
        model, effort = selected, ''
    session = str(uuid.uuid4())
    command = ['omp', '-p', '--session-id', session, '--model', model]
    if effort:
        command.extend(['--thinking', effort])
    # 新线：事件留档，见 keep_events
    events = os.environ.get('LINE_EVENTS')
    command.extend(['--no-skills', *(['--mode', 'json'] if events else []), *args])
    # 排隊秒數：距這張單（合驗取成員單）上一個時間點，首次派工、上一步結束都算；續跑的暫停不算，從本輪排隊行起算
    if 'LINE_QUEUE_SECONDS' in os.environ:
        queued = int(os.environ['LINE_QUEUE_SECONDS'])
    else:
        names = {ticket.name, *(m.name for m in members)}
        previous = metrics.last_activity(str(ticket.parent.resolve()), {ticket.stem, *(m.stem for m in members)})
        if previous and switch('queue_from_round', True):
            previous = max(previous, round_start(ticket.parent / 'plan.run.log', names))
        queued = round(time.time() - previous) if previous else None
    start=time.monotonic()
    # 工人拿不到真仓路径：验收员的环境里不留 TICKET_REAL_REPO；带上会话号，收尾时认得出它起的程序
    child = subprocess.Popen(command, env=dict({k: v for k, v in os.environ.items() if k != 'TICKET_REAL_REPO'}, TICKET_SESSION=session),
                             **(dict(stdout=subprocess.PIPE, text=True, errors='replace') if events else {}))
    viewer = open_viewer(f'{ticket.stem[:24]} {stage}', session, child.pid)
    # 被終止也要記帳：把信號轉給模型進程，等它退出後照常寫用量
    for sig in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
        signal.signal(sig, lambda number, _: child.send_signal(number))
    if events:
        keep_events(child.stdout, Path(events) / (ticket.stem + '.jsonl'), stage, session)
    status = child.wait()
    elapsed=round(time.monotonic()-start)
    reap(session)
    if viewer:
        metrics.orca('terminal', 'wait', '--terminal', viewer, '--for', 'exit', '--timeout-ms', '15000')
        metrics.orca('terminal', 'close', '--terminal', viewer, '--tab')
    root = Path.home() / '.omp/agent/sessions'
    record = next(root.glob('*/*_' + session + '.jsonl'), None)
    models, levels, skills, usage = set(), set(), set(), []
    # 封版副本、槽位：工具呼叫碰到真倉絕對路徑的次數（路徑後不能再接檔名字元，免得誤中同名前綴的倉）
    real = os.environ.get('TICKET_REAL_REPO')
    # 認「project/<區>/<倉>」這一段：~/、$HOME/、絕對路徑寫法都數得到；前面或後面接檔名字元的（副本目錄名）不算
    home = str(Path.home()) + '/'
    segment = real[len(home):] if real and real.startswith(home) else real
    # 絕對、~/、$HOME 寫法認「project/<區>/<倉>」；同級相對寫法認「../<倉>」和「<區>/<倉>」；副本目錄名 .review-<倉>-… 不中
    real_pattern = real and '|'.join(
        r'(?<![\w.-])' + form + r'(?![\w.-])'
        for form in (re.escape(segment), r'(?:\.\./)+' + re.escape(Path(real).name), re.escape('/'.join(Path(real).parts[-2:]))))
    touched = dict(real=0, config=0)
    dart, mobile, web_only = dart_count(record, safari=ticket_seal.device_target(ticket.read_text()) == 'safari')
    mobile_ok = dart.pop('mobile_ok')
    collect_reads = stage == '驗收' and os.getenv('TICKET_SLOT') and status == 0
    pending_reads, visual_reads = {}, {}
    expected = ticket_seal.exit_commands(ticket.read_text()) if collect_reads else set()
    pending_checks, command_exits = {}, {}
    if record:
        with record.open() as stream:
            for line in stream:
                try:
                    event = json.loads(line)
                except ValueError:
                    continue
                if event.get('type') == 'thinking_level_change':
                    levels.add(event.get('thinkingLevel') or '?')
                message = event.get('message') or {}
                if collect_reads and message.get('role') == 'toolResult':
                    tool_id = message.get('toolCallId')
                    key = pending_checks.pop(tool_id, None)
                    if key and message.get('toolName') == 'bash':
                        details = message.get('details') or {}
                        trace = details.get('trace') or {}
                        code = details.get('exitCode', trace.get('status') if isinstance(trace, dict) else None)
                        if (message.get('isError') is False and type(code) is int and not details.get('async')
                                and not (isinstance(trace, dict) and trace.get('status', code) != code)):
                            command_exits[key] = code
                    source = pending_reads.pop(tool_id, None)
                    if source and (pair := visual_read(ticket, source, message)):
                        visual_reads[pair[0]] = pair[1]
                if message.get('role') != 'assistant':
                    continue
                if message.get('model'):
                    models.add(message['model'])
                if message.get('usage'):
                    usage.append(message['usage'])
                for call in message.get('content') or []:
                    if not isinstance(call, dict) or call.get('type') != 'toolCall':
                        continue
                    if real and (use := real_use(call, real_pattern, Path(real), Path.cwd())):
                        touched[use] += 1
                    source = (call.get('arguments') or {}).get('path', '')
                    if expected and call.get('name') == 'bash' and call.get('id'):
                        check_args = call.get('arguments') or {}
                        cmd = check_args.get('command')
                        if isinstance(cmd, str) and cmd.strip() in expected and not check_args.get('cwd') and not check_args.get('async'):
                            key = ticket_seal.command_key(cmd)
                            pending_checks[call['id']] = key
                            command_exits.pop(key, None)
                    if collect_reads and not os.getenv('SAFE_MOBILE_CONFIG') and call.get('name') == 'read' and call.get('id'):
                        pending_reads[call['id']] = source
                    if isinstance(source, str) and source.startswith('skill://'):
                        skills.add(source.split('/')[2])
    marionette = dart.pop('marionette')
    observed = ','.join(sorted(models)) or '未取得'
    thinking = ','.join(sorted(levels)) or '?'
    counts = ['input','cacheWrite','cacheRead','output']
    totals = [sum(u.get(k, 0) for u in usage) for k in counts]
    initial = sum(usage[0].get(k, 0) for k in counts[:3]) if usage else '?'
    tokens = '/'.join(map(str, totals)) if usage else '未取得'
    try:
        metrics.record(dict(plan=str(ticket.parent.resolve()),repo=str(Path.cwd()),ticket=ticket.stem,
            stage=stage,role=role,retry=retry,model=observed,level=thinking,status=status,
            review_id=os.environ.get('TICKET_REVIEW_ID') or None,
            tokens=totals if usage else None,calls=len(usage),initial=initial,
            seconds=elapsed,queued=queued,session=session,skills=sorted(skills),mobile=mobile,mobile_ok=mobile_ok,marionette=marionette,dart=dart,
            **({'web_only': True} if web_only else {}),
            **({'visual_reads': visual_reads} if visual_reads else {}),
            **({'command_exits': command_exits} if command_exits else {}),
            real=touched['real'] if real else None,real_config=touched['config'] if real else None,
            tier=route and route['tier'],policy=route and route['policy'],arm=route and route['arm'],
            route_sha=ticket_seal.digest(route_path),
            **(dict(ticket_seal.snapshot(ticket),verdict=ticket_seal.verdict(ticket)) if stage == '驗收' else {})))
    except OSError:
        print('統計寫入失敗，請查用量.md',file=sys.stderr)
    line = (f'- {ticket.stem} {stage} 指定 @{role} {selected}，實際 {observed}:{thinking}，'
            f'首輪 {initial}，輸入/快取寫/快取讀/輸出 {tokens}，safe_mobile {mobile}，'
            f'dart MCP 讀錯 {dart["errors"]}/讀樹 {dart["tree"]}/其他 {dart["other"]}，Marionette {marionette}，'
            f'技能 {",".join(sorted(skills)) or "—"}，執行 {elapsed} 秒，排隊 {"?" if queued is None else queued} 秒，'
            f'返工 {int(retry)}，退出 {status}，會話 {session}\n')
    with (ticket.parent / '用量.md').open('a') as output:
        output.write(line)
    return status


def reap(session):
    """收掉这次工人留下的 dart 程序（flutter run 和它起的 devtools）：环境里带着这次会话号的才是它起的，别人的不碰。"""
    listed = subprocess.run(['/bin/ps', '-axEww', '-o', 'pid=,ucomm=,command='], capture_output=True, text=True, errors='replace').stdout
    for pid in re.findall(rf'(?m)^\s*(\d+)\s+dart\S*\s.*\sTICKET_SESSION={session}(?:\s|$)', listed):
        with contextlib.suppress(ProcessLookupError):
            os.kill(int(pid), signal.SIGTERM)


def keep_events(stream, path, stage, session):
    """--mode json 的事件只留工具起止和整段消息，追加到需求目录的事件档；最后一段回答照旧印到标准输出。"""
    path.parent.mkdir(exist_ok=True)
    said = ''
    with path.open('a', buffering=1) as kept:
        for line in stream:
            try:
                event = json.loads(line)
            except ValueError:
                continue
            kind = event.get('type')
            if kind not in ('agent_start', 'tool_execution_start', 'tool_execution_end', 'message_end', 'agent_end'):
                continue
            message = event.get('message') or {}
            if kind == 'message_end' and message.get('role') == 'assistant':
                said = ''.join(part.get('text', '') for part in message.get('content') or []
                               if isinstance(part, dict) and part.get('type') == 'text') or said
            # agent_end 把整段对话又带一遍，只留标记
            kept.write(json.dumps(dict({'type': kind} if kind == 'agent_end' else event, stage=stage, session=session),
                                  ensure_ascii=False) + '\n')
    print(said)


def switch(name, default):
    """routing.json 的開關；沒寫用 default。"""
    return json.loads(Path(__file__).with_name('routing.json').read_text()).get(name, default)


def round_start(log, names):
    """plan.run.log 裡最近一次含這些單的「排隊：等同倉同檔的單做完」行的時間，本輪派工從這裡起算；沒有回 0。"""
    found = 0
    if log.is_file():
        for line in log.read_text(errors='replace').splitlines():
            head, mark, tail = line.partition('排隊：等同倉同檔的單做完，工單 ')
            if mark and names & set(tail.split('、')):
                found = time.mktime(time.strptime(head[:19], '%Y-%m-%d %H:%M:%S'))
    return found


# 靜態分析、查文件、純連線不算有效；執行期錯誤、Widget 樹分開計，其餘對運行中 App 的呼叫歸其他
DART_OTHER = {'hot_reload', 'hot_restart', 'flutter_driver_command'}
DART_WORDS = re.compile(r'\b(?:listDtdUris|connect|listConnectedApps|disconnect|callMethod|listRegisteredServices|get_widget_tree)\b')


def dart_kind(tool, word):
    if tool == 'get_runtime_errors':
        return 'errors'
    if tool == 'widget_inspector':
        return 'tree' if word == 'get_widget_tree' else 'other'
    if tool == 'vm_service':
        return 'other' if word in ('callMethod', 'callServiceMethod', 'callServiceExtension', 'invoke') else None
    return 'other' if tool in DART_OTHER else None


# Marionette 對運行中 App 的操作才算上機；連線、查日誌、改設定不算
MARIONETTE = 'mcp__mobile_check_marionette_'
MARIONETTE_IDLE = {'connect', 'disconnect', 'native_connect', 'native_disconnect', 'list_custom_extensions', 'get_logs',
                   'set_device_config'}
# 只剝離 will-hooks 在命令最前面注入的固定行。其餘 export、管線、串接仍拒絕。
HOOK_PREFIX = re.compile(
    r"\Aexport WILL_GIT_GRANT=(?:none|[0-9a-f]{8}-(?:[0-9a-f]{4}-){3}[0-9a-f]{12})\n"
    r"""(?:export TMPDIR='/[^'\r\n]+/project/[^'\r\n]+/var'; mkdir -p "\$TMPDIR"\n)?""")


def dart_kinds(call):
    """只認工具事件或單一直接執行的指令，複合命令的成功不能證明各步成功。"""
    name, args = call.get('name', ''), call.get('arguments') or {}
    word = args.get('command')
    if name == 'bash' and isinstance(word, str):
        # 單純把樹輸出到檔案保留呼叫本身的退出碼。管線或後接 wc 則無法確認。
        command = HOOK_PREFIX.sub('', word, count=1).strip()
        command = re.sub(r'[ \t]+>[ \t]*[\w./-]+$', '', command)
        if not command.startswith('mcp__') or re.search(r'[\r\n;|&<>`$()]|(?:^|\s)(?:--help|-h)\b', command):
            return []
        try:
            name, *params = shlex.split(command, comments=True)
        except ValueError:
            return []
        if any(x in ('--help', '-h') for x in params):
            return []
        if name == 'mcp__dart_widget_inspector' and params[:1] == ['-j']:
            if len(params) != 2:
                return []
            try:
                payload = json.loads(params[1])
            except (ValueError, RecursionError):
                return []
            if not isinstance(payload, dict) or not isinstance(payload.get('command'), str):
                return []
            word = payload['command']
        else:
            word = next((x for x in params if DART_WORDS.fullmatch(x)), None)
    if name.startswith(MARIONETTE):
        return [] if name[len(MARIONETTE):] in MARIONETTE_IDLE else ['marionette']
    kind = dart_kind(name[10:], word) if name.startswith('mcp__dart_') else None
    return [kind] if kind else []


def dart_ok(result):
    """工具結果不是報錯：沒標 isError，也不是連不上、沒有連線之類的失敗字樣。"""
    details = result.get('details')
    if any(isinstance(item, dict) and item.get('exitCode') not in (None, 0, '0') for item in (result, details)):
        return False
    content = result.get('content')
    text = ''.join(part.get('text', '') for part in content if isinstance(part, dict)) if isinstance(content, list) else str(content or '')
    try:
        data = json.loads(text)
    except ValueError:
        data = None
    if isinstance(data, dict) and (data.get('ok') is False or data.get('success') is False or data.get('error') or data.get('isError')):
        return False
    return bool(content) and not result.get('isError') and not re.search(
        r'(?im)^[ \t]*(?:error\b|failed to\b|no (?:uri provided|connected|active|running|dtd)|'
        r'(?:\[exit code |\(no output, exit code )-?[1-9]\d*\b|.{0,120}(?:websocketexception|not connected|failed to connect))', text)


def dart_count(record, *, safari=False):
    """会话档里的上机操作数：成功的 Dart MCP、Marionette 有效呼叫按类别计，另回 safe_mobile 的呼叫数，
    和这一场是不是只在浏览器里验网页版（safe_mobile 点名的只有 ticket-run.sh 给浏览器、桌面起的 Web、Home：没有 VM 可连；
    别的名字都当上过机）。没有会话档全是 0。"""
    dart, waiting, mobile, named = dict(errors=0, tree=0, other=0, marionette=0, mobile_ok=0), {}, 0, set()
    apps = {}
    if record is None:
        return dart, mobile, False
    with record.open() as stream:
        for line in stream:
            try:
                message = json.loads(line).get('message') or {}
            except ValueError:
                continue
            if message.get('role') == 'toolResult':
                kinds = waiting.pop(message.get('toolCallId'), ())
                if kinds and dart_ok(message):
                    for kind in kinds:
                        dart[kind] += 1
                        if kind == 'mobile_ok':
                            named.add(apps.pop(message['toolCallId'], None))
            elif message.get('role') == 'assistant':
                for call in message.get('content') or []:
                    if isinstance(call, dict) and call.get('type') == 'toolCall':
                        if call.get('name') == 'safe_mobile':
                            mobile += 1
                            opts = call.get('arguments') or {}
                            if opts.get('action') not in (None, 'list', 'help', 'wait') and opts.get('app') != 'Home' and call.get('id'):
                                waiting[call['id']] = ('mobile_ok',)
                                apps[call['id']] = opts.get('app')
                        if call.get('id') and (kinds := dart_kinds(call)):
                            waiting[call.get('id')] = kinds
    # Safari 會話只配了 Web，未填 app 的成功操作也屬瀏覽器。明確點名其他 App 時不採認。
    return dart, mobile, (bool(named - {None}) or (safari and named == {None})) and named <= {'Web', 'Home', None}


def required_device(text):
    repo = ticket_spec.repo_path(text)
    return ticket_seal.device_policy(text, repo)[1] == 'must'


def dart_missing(ticket):
    """Flutter 倉上機驗收或取證缺哪些 Dart MCP 證據：要一次成功讀執行期錯誤；有介面驗收點另要一次成功讀 Widget 樹。
    只在浏览器里验网页版的那几场没有 VM 可连，不算上过机。"""
    ticket = Path(ticket).resolve()
    text = ticket.read_text()
    repo = ticket_spec.repo_path(text)
    if not repo or not (repo / 'pubspec.yaml').is_file():
        return []
    target = ticket_seal.device_target(text)
    safari = target == 'safari'
    must = ticket_seal.device_policy(text, repo)[1] == 'must'
    # 同一輪獨立取證與補驗可合計，另開的重驗或被判作廢的會話不能抵扣。
    current = os.getenv('TICKET_REVIEW_ID')
    total = dict(errors=0, tree=0, other=0, mobile=0, web=0)
    def add(dart, mobile, web_only, marionette):
        total['web' if web_only else 'mobile'] += mobile
        total['mobile'] += marionette
        for kind in ('errors', 'tree', 'other'):
            total[kind] += dart.get(kind, 0)
    previous = None
    if metrics.ledger.is_file():
        for line in metrics.ledger.read_text().splitlines():
            try:
                row = json.loads(line)
            except ValueError:
                continue
            if row.get('plan') != str(ticket.parent) or row.get('ticket') != ticket.stem:
                continue
            if current and row.get('review_id') != current:
                continue
            if row.get('stage') == '施工' or (row.get('stage') in ('取證', '驗收') and row.get('review_id') != previous):
                total = dict.fromkeys(total, 0)
                previous = row.get('review_id')
            if row.get('stage') in ('取證', '驗收') and row.get('status') == 0:
                mobile = row.get('mobile_ok') if must or 'mobile_ok' in row else row.get('mobile')
                add(row.get('dart') or {}, mobile or 0, row.get('web_only'), row.get('marionette') or 0)
    # 验收员交卷前在会话里自查时，这一场到现在为止的也算（账本要等会话结束才有它的一行）
    session = os.environ.get('TICKET_SESSION')
    live, _, web_only = dart_count(next((Path.home() / '.omp/agent/sessions').glob(f'*/*_{session}.jsonl'), None) if session else None, safari=safari)
    add(live, live['mobile_ok'], web_only, live['marionette'])
    app = total['mobile'] + total['errors'] + total['tree'] + total['other']
    if not app or safari:
        if must and (not total['web'] or not safari and (target == 'native' or ticket_seal.android_run_required(text))):
            return ['本輪有效上機操作']
        return []
    missing = ['讀執行期錯誤'] * (not total['errors'])
    if re.search(r'介面|界面|頁面|页面|間距|间距|佈局|布局|樣式|样式|溢出|overflow|Widget', text) and not total['tree']:
        missing.append('讀 Widget 樹')
    return missing


def call_targets(call):
    """判斷工具呼叫碰了哪裡只看該看的參數：write/edit 只看 path（寫入的內容不算），bash 只看 command，其餘看路徑類參數。"""
    args = call.get('arguments') or {}
    if call.get('name') in ('write', 'edit'):
        return args.get('path')
    if call.get('name') == 'bash':
        return args.get('command')
    return {k: v for k, v in args.items() if 'path' in k or k in ('file', 'files', 'cwd', 'dir', 'directory', 'command', 'cmd')}


# 原倉裡讀了也無妨的設定檔；只認用這幾種只讀命令讀
REAL_CONFIG = re.compile(r'/(?:pubspec(?:_overrides)?\.(?:yaml|lock)|\.fvmrc|config\.json|analysis_options\.yaml|l10n\.yaml'
                         r'|android/[\w./-]*\.(?:properties|gradle|kts|xml)|ios/[\w./-]*\.(?:plist|xcconfig))(?![\w.-])')
READERS = re.compile(r'^\s*(?:cat|head|tail|grep|rg|sed\s+-n|jq|wc|ls|stat|diff|cmp|awk|cut|file)\b')
# 只读不改的工具
LOOKERS = ('read', 'grep', 'glob')
# 倉是工作區根目錄時需求目錄在倉裡面：讀工單、寫回執和證據不算碰原倉
DISPATCH = ('/_tickets/', '/_archive/')
# 仓根之后接着的相对路径：到空白、引号、通配符、shell 符号为止
TAIL = re.compile(r'''(?:/[^\s"'`;|&<>()$*?\[\]{}\\,:#]*)*''')
# cat、tee 把 heredoc 正文写进文件或印出来（这一行没有再接管道）：正文是写入的内容，和 write 工具一样不看
WRITTEN = re.compile(r'''(?ms)^([^\n]*\b(?:cat|tee)\b[^\n|]*<<-?\s*["']?(\w+)["']?[^\n|]*)\n.*?^\2[ \t]*$''')
# 路径到这里只是搜索式或替换式里的字，不是在读写它：grep、rg 的第一个参数（rg --files 没有搜索式），或 s#…#…# 的写法
WORDING = re.compile(r'''^\s*(?:grep|rg)\b(?!.*\s--files\b)(?:\s+-\S+)*\s+(?:"[^"]*|'[^']*|[^\s"'-][^\s"']*)?$|(?:^|[\s"'])s[#,@!:~%+][^\s"']*$''')


def beneath(text, end):
    """仓根之后接着的相对路径，拆成一段一段；被通配符、变量截断的最后半段不算。"""
    tail = TAIL.match(text, end)
    parts = [part for part in tail[0].split('/') if part]
    cut = text[tail.end():tail.end() + 1] in ('*', '?', '[', '{', '$', '\\') and not tail[0].endswith('/')
    return parts[:-1] if cut else parts


def outside(real, tree, parts, reading):
    """原仓目录底下、却不归这棵工作树管的路径：嵌在里面的另一个 git 仓，怎么用都不算碰原仓；
    影子仓不收、工作树里没有的（被忽略的 .tmp 证据、编译产出），只有读才不算。"""
    if not parts or '..' in parts:
        return False
    if any((real.joinpath(*parts[:depth]) / '.git').exists() for depth in range(1, len(parts) + 1)):
        return True
    if not reading:
        return False
    path = '/'.join(parts)
    # 槽位沒有原倉的忽略目錄時，Git 無從判定它是目錄，需保留目錄語義才會命中 .tmp/ 等規則。
    source = real / path
    if not (tree / path).exists() and source.is_dir() and not source.is_symlink():
        path += '/'
    return subprocess.run(['git', 'check-ignore', '-q', '--', path], cwd=tree, capture_output=True).returncode == 0


def real_use(call, pattern, real, tree):
    """這次工具呼叫怎麼碰了原倉：沒碰回 None；只讀了設定檔回 'config'；寫了原倉、或讀原倉的代碼、在原倉跑命令（拿它當依據）回 'real'。
    工作树 tree 没带的东西（见 outside）和只出现在搜索式里的路径不算碰。"""
    found = call_targets(call)
    text = (found if isinstance(found, str) else json.dumps(found, ensure_ascii=False)) or ''
    bash, soft = call.get('name') == 'bash', False
    if bash:
        text = WRITTEN.sub(r'\1', text)
    for hit in re.finditer(pattern, text):
        if text.startswith(DISPATCH, hit.end()):
            continue
        # 这一段命令：前一个 ; | & 或换行到路径为止（\| 是搜索式里的「或」，不算分隔）
        segment = re.split(r'(?<!\\)[;|&\n]', text[:hit.start()])[-1] if bash else ''
        if bash and WORDING.search(segment):
            continue
        reading = bool(READERS.match(segment)) and '>' not in segment if bash else call.get('name') in LOOKERS
        if outside(real, tree, beneath(text, hit.end()), reading):
            continue
        if not (reading and REAL_CONFIG.match(text, hit.end())):
            return 'real'
        soft = True
    return 'config' if soft else None


def real_touch(ticket, since):
    """封版副本、槽位：since 之後這張單的施工、取證、驗收會話寫原倉或拿原倉當依據的工具呼叫總數（只讀設定檔不算）。"""
    ticket = Path(ticket).resolve()
    total = 0
    if metrics.ledger.is_file():
        for line in metrics.ledger.read_text().splitlines():
            try:
                row = json.loads(line)
            except ValueError:
                continue
            if (row.get('plan') == str(ticket.parent) and row.get('ticket') == ticket.stem
                    and row.get('stage') in ('施工', '取證', '驗收') and row.get('at', 0) >= float(since)):
                total += row.get('real') or 0
    print(total)


def dart_check(ticket):
    """工單明列上機時必查。其餘有上機的 Flutter 單依工作區開關決定是否攔截。"""
    missing = dart_missing(ticket)
    print('缺：' + '、'.join(missing) if missing else '過')
    required = switch('dart_mcp_required', False)
    return int(bool(missing) and (required_device(Path(ticket).read_text()) or required is True
                                 or Path(ticket).resolve().parent.parent.parent.name in (required or ())))


LOST = re.compile(r'Lost connection to device|DevFS\S*:? .*(?:[Ff]ail|[Ee]xception)|Failed to create DevFS'
                  r'|Error connecting to the service protocol|Error launching application|Failed to install|Gradle task \S+ failed')


def app_run(out, *args):
    """起 debug 版並等 VM 地址。等的同時看進程還在不在、日誌有沒有斷線或啟動失敗；失敗就收掉重來，最多三次。
    成功印 VM 地址（也在 vm.uri），flutter run 留在背景、進程號在 run.pid；三次都失敗印原因，回 1。"""
    out = Path(out)
    out.mkdir(parents=True, exist_ok=True)
    uri, log = out / 'vm.uri', out / 'run.log'
    if not {'--pub', '--no-pub'}.intersection(args):
        args = (*ticket_seal.slot_pub_flags(), *args)
    for attempt in (1, 2, 3):
        uri.unlink(missing_ok=True)
        with log.open('w') as sink:
            child = subprocess.Popen(['flutter', 'run', *args, f'--vmservice-out-file={uri}'], stdin=subprocess.DEVNULL,
                                     stdout=sink, stderr=sink, start_new_session=True)
        (out / 'run.pid').write_text(str(child.pid))
        deadline, steady, why = time.time() + 900, 0, None
        # 拿到地址後再連看三次：裝完才斷線的也要抓到
        while why is None and steady < 3:
            time.sleep(2)
            lost = LOST.search(log.read_text(errors='replace'))
            if lost:
                why = '日誌出現「' + lost[0] + '」'
            elif child.poll() is not None:
                why = f'flutter run 已退出，退出碼 {child.returncode}'
            elif time.time() > deadline:
                why = '15 分鐘沒等到 VM 地址'
            elif uri.is_file() and uri.stat().st_size:
                steady += 1
        if why is None:
            print(uri.read_text().strip())
            return 0
        try:
            os.killpg(child.pid, signal.SIGTERM)
        except ProcessLookupError:
            pass
        except PermissionError:
            # 某些執行環境不允許給整組發訊號，仍可直接回收自己啟動的子程序。
            if child.poll() is None:
                with contextlib.suppress(ProcessLookupError, PermissionError):
                    child.terminate()
        try:
            child.wait(timeout=3)
        except subprocess.TimeoutExpired:
            with contextlib.suppress(ProcessLookupError, PermissionError):
                child.kill()
            try:
                child.wait(timeout=3)
            except subprocess.TimeoutExpired:
                print(f'無法回收啟動失敗的 flutter run（pid {child.pid}），為避免重複啟動已停止', file=sys.stderr)
                return 1
        kept = out / f'run-失敗{attempt}.log'
        log.replace(kept)
        print(f'第 {attempt} 次啟動失敗：{why}，日誌 {kept}', file=sys.stderr)
    uri.unlink(missing_ok=True)
    print('三次都沒起來，不再等。把上面的原因和日誌路徑如實寫進結論。', file=sys.stderr)
    return 1


def open_viewer(title, session, pid):
    """在 Orca 對話派工時，給這個工人開一個終端分頁即時顯示進度，掛在倉或其所屬工作區（~/project/<工作區>）；開不了回 None。"""
    if not os.environ.get('ORCA_AGENT_SESSION_ID'):
        return None
    command = shlex.join([sys.executable, '-B', str(Path(__file__)), 'view', session, str(pid)]) + '; exit'
    here, projects = Path.cwd(), Path.home() / 'project'
    for folder in dict.fromkeys([here, *([projects / here.relative_to(projects).parts[0]] if projects in here.parents else [])]):
        made = metrics.orca('terminal', 'create', '--worktree', 'path:' + str(folder), '--title', title, '--command', command)
        handle = (made or {}).get('terminal', {}).get('handle') if isinstance((made or {}).get('terminal'), dict) else None
        if handle:
            return handle
    return None


def brief(call):
    args = call.get('arguments') or {}
    detail = next((args[k] for k in ('i', 'path', 'pattern', 'action', 'command') if isinstance(args.get(k), str)), '')
    # 命令前面由 hook 自動加的 export 行不顯示
    detail = ' '.join(line for line in detail.splitlines() if not line.startswith(('export ', 'mkdir -p "$TMPDIR"')))
    return f"{call.get('name')} {' '.join(detail.split())[:100]}"


def view(session, pid):
    """唯讀跟著工人的會話紀錄，逐行印出它讀了什麼、跑了什麼；工人結束就退出。"""
    root = Path.home() / '.omp/agent/sessions'
    record, offset, rest, calls = None, 0, b'', 0
    while True:
        try:
            os.kill(int(pid), 0)
            alive = True
        except OSError:
            alive = False
        record = record or next(root.glob('*/*_' + session + '.jsonl'), None)
        if record:
            with record.open('rb') as stream:
                stream.seek(offset)
                chunk = stream.read()
                offset = stream.tell()
            *lines, rest = (rest + chunk).split(b'\n')
            for line in lines:
                try:
                    message = json.loads(line).get('message') or {}
                except ValueError:
                    continue
                if message.get('role') != 'assistant':
                    continue
                for part in message.get('content') or []:
                    if isinstance(part, dict) and part.get('type') == 'toolCall':
                        calls += 1
                        print(f'{time.strftime("%H:%M:%S")} #{calls} {brief(part)}', flush=True)
                    elif isinstance(part, dict) and part.get('type') == 'text' and part.get('text', '').strip():
                        print(f'{time.strftime("%H:%M:%S")} 說：{" ".join(part["text"].split())[:160]}', flush=True)
        if not alive:
            break
        time.sleep(2)
    print(f'—— 本階段結束，共 {calls} 次工具呼叫 ——', flush=True)


if __name__ == '__main__':
    sys.exit(view(*sys.argv[2:4]) if sys.argv[1] == 'view' else dart_check(sys.argv[2]) if sys.argv[1] == 'dart-check'
             else real_touch(*sys.argv[2:4]) if sys.argv[1] == 'real-touch'
             else app_run(*sys.argv[2:]) if sys.argv[1] == 'app-run' else run())
