"""Run one OMP stage with a fresh session and record observed usage."""
import json
from pathlib import Path
import re
import signal
import subprocess
import sys
import uuid
import time
import dispatch_usage as metrics
import ticket_seal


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
    command.extend(['--no-skills', *args])
    # 排隊秒數：距這張單（合驗取成員單）上一個時間點，首次派工、上一步結束都算
    previous = metrics.last_activity(str(ticket.parent.resolve()), {ticket.stem, *(m.stem for m in members)})
    queued = round(time.time() - previous) if previous else None
    start=time.monotonic()
    child = subprocess.Popen(command)
    # 被終止也要記帳：把信號轉給模型進程，等它退出後照常寫用量
    for sig in (signal.SIGTERM, signal.SIGHUP, signal.SIGINT):
        signal.signal(sig, lambda number, _: child.send_signal(number))
    status = child.wait()
    elapsed=round(time.monotonic()-start)
    root = Path.home() / '.omp/agent/sessions'
    record = next(root.glob('*/*_' + session + '.jsonl'), None)
    models, levels, skills, usage = set(), set(), set(), []
    mobile = 0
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
                if message.get('role') != 'assistant':
                    continue
                if message.get('model'):
                    models.add(message['model'])
                if message.get('usage'):
                    usage.append(message['usage'])
                for call in message.get('content') or []:
                    if not isinstance(call, dict) or call.get('type') != 'toolCall':
                        continue
                    mobile += call.get('name') == 'safe_mobile'
                    source = (call.get('arguments') or {}).get('path', '')
                    if isinstance(source, str) and source.startswith('skill://'):
                        skills.add(source.split('/')[2])
    observed = ','.join(sorted(models)) or '未取得'
    thinking = ','.join(sorted(levels)) or '?'
    counts = ['input','cacheWrite','cacheRead','output']
    totals = [sum(u.get(k, 0) for u in usage) for k in counts]
    initial = sum(usage[0].get(k, 0) for k in counts[:3]) if usage else '?'
    tokens = '/'.join(map(str, totals)) if usage else '未取得'
    try:
        metrics.record(dict(plan=str(ticket.parent.resolve()),repo=str(Path.cwd()),ticket=ticket.stem,
            stage=stage,role=role,retry=retry,model=observed,level=thinking,status=status,
            tokens=totals if usage else None,calls=len(usage),initial=initial,
            seconds=elapsed,queued=queued,session=session,skills=sorted(skills),mobile=mobile,
            tier=route and route['tier'],policy=route and route['policy'],arm=route and route['arm'],
            route_sha=ticket_seal.digest(route_path),
            **(dict(ticket_seal.snapshot(ticket),verdict=ticket_seal.verdict(ticket)) if stage == '驗收' else {})))
    except OSError:
        print('統計寫入失敗，請查用量.md',file=sys.stderr)
    line = (f'- {ticket.stem} {stage} 指定 @{role} {selected}，實際 {observed}:{thinking}，'
            f'首輪 {initial}，輸入/快取寫/快取讀/輸出 {tokens}，safe_mobile {mobile}，'
            f'技能 {",".join(sorted(skills)) or "—"}，執行 {elapsed} 秒，排隊 {"?" if queued is None else queued} 秒，'
            f'返工 {int(retry)}，退出 {status}，會話 {session}\n')
    with (ticket.parent / '用量.md').open('a') as output:
        output.write(line)
    return status


if __name__ == '__main__':
    sys.exit(run())
