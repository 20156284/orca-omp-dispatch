"""Preflight once, run each wave by checkout and report once to Orca."""
import argparse
from collections import defaultdict
from concurrent.futures import ThreadPoolExecutor
from pathlib import Path
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import time
import uuid

import dispatch_usage
import ticket_seal

scripts = Path(__file__).resolve().parent
# 歸檔會把需求目錄（含 .腳本 副本）搬走，收尾回報改用共用目錄
shared = Path.home() / '.omp/agent/scripts'
parser = argparse.ArgumentParser()
parser.add_argument('--check', action='store_true', help='只檢查工單、波次和衝突')
parser.add_argument('--run-locked', action='store_true', help=argparse.SUPPRESS)
parser.add_argument('--recover', action='store_true', help='確認沒有程序在跑後，清掉被中斷留下的鎖')
parser.add_argument('--resume', action='store_true', help='續跑，和不帶旗標一樣')
parser.add_argument('directory', type=Path)
args = parser.parse_args()
plan = args.directory.resolve()
tickets = sorted(plan.glob('工單-*.md'))


def first_line(file):
    if not file.is_file():
        return ''
    with file.open() as stream:
        return stream.readline().strip()


def review(ticket):
    return ticket.with_name('審查-' + ticket.name)


def passed(ticket):
    return ticket_seal.sealed(ticket) == 'ok'


def disputed(ticket):
    stage = ticket_seal.open_dispute(ticket)
    return f'待你決定（{stage}不同意）' if stage else ''


def schedule():
    if not tickets:
        raise ValueError(f'沒有工單 {plan}')
    waves = defaultdict(lambda: defaultdict(list))
    for ticket in tickets:
        header = ticket.read_text().split('\n## 第 ', 1)[0]
        repos = re.findall(r'(?m)^- 倉：`(/[^`\n]+)`[ \t]*$', header)
        if len(repos) != 1 or not Path(repos[0]).is_dir():
            raise ValueError(f'{ticket.name} 缺少唯一有效的倉庫絕對路徑')
        labels = re.findall(r'(?m)^- 波次[:：](.*)$', header)
        if len(labels) > 1 or labels and not re.fullmatch(r'[1-9][0-9]*', labels[0].strip()):
            raise ValueError(f'{ticket.name} 波次必須是正整數')
        if not passed(ticket) and not ticket_seal.handing(ticket):
            wave = int(labels[0]) if labels else 1
            waves[wave][Path(repos[0]).resolve()].append(ticket)
    return waves


def group(wave, repo, batch, check):
    cmd = [sys.executable, '-B', scripts / 'plan-group.py', repo, str(wave)]
    if check:
        cmd.append('--check')
    return subprocess.run(cmd, input=''.join(f'{t}\n' for t in batch), text=True).returncode


def summary(start, outcome):
    lines = [f'# {plan.name}', '', outcome, f'耗時 {int(time.time()-start)} 秒', '']
    for t in tickets:
        done = passed(t)
        held = [] if done else ticket_seal.handing(t)
        if done or held:
            state = '通過' + (f'（{"、".join(Path(p).name for p, _ in held)} 已交接給 {held[0][1]}）' if held else '')
        else:
            state = disputed(t) or first_line(review(t)) or '未完成'
        lines.append(f'- {t.name} · {state}')
    reports = sorted(plan.glob('診斷-*.md')) + sorted(plan.glob('顧問-*.md')) + sorted(plan.glob('複核-*.md')) + sorted(plan.glob('抽查-*.md'))
    if reports:
        lines.extend(['', '## 排查紀錄', ''])
        lines.extend(f'- {report.name}' for report in reports)
    lines.extend(dispatch_usage.usage_summary(plan))
    lines.extend(['', '逐輪狀態見 plan.run.log，模型及會話見用量.md。'])
    (plan / '匯總.md').write_text('\n'.join(lines) + '\n')


def process(waves):
    start = time.time()
    destination = plan
    count = sum(len(batch) for groups in waves.values() for batch in groups.values())
    # 先等事項開好，各倉施工程序才找得到它
    if started := dispatch_usage.note(plan, f'開始派工：{count} 張工單，進度逐條寫在這裡', status='in-progress', create=True, lead='施工'):
        started.result()
        dispatch_usage.link_patrol(plan)
    try:
        for wave in sorted(waves):
            groups = waves[wave]
            with ThreadPoolExecutor(max_workers=len(groups)) as pool:
                jobs = [pool.submit(group, wave, repo, batch, False) for repo, batch in groups.items()]
                results = [job.result() for job in jobs]
            if any(results):
                raise RuntimeError(f'第 {wave} 波未通過，後續波次暫停')
        if set(plan.glob('工單-*.md')) != set(tickets):
            raise RuntimeError('工單有增減，請核對後續跑')
        # 早放锁后，排队的需求可能已接手改同一个文件、还没封存：算交接，不判失效
        stale = [t.name for t in tickets if not passed(t) and not ticket_seal.handing(t)]
        if stale:
            raise RuntimeError('通過後檔案、回執或審查有變，需重驗：' + '、'.join(stale))
        outcome = '全部工單通過'
        summary(start, outcome)
        archive = plan.parent.parent / '_archive'
        archive.mkdir(exist_ok=True)
        target = archive / plan.name
        if target.exists():
            target = archive / (plan.name + '-' + uuid.uuid4().hex[:10])
        destination = plan.rename(target)
    except Exception as error:
        outcome = f'暫停 · {error}'
        print(outcome, flush=True)
        summary(start, outcome)
    finally:
        release_plan_lock(destination / '.plan.lock')
    message = f'{outcome}\n需求：{destination}\n匯總：{destination}/匯總.md\n先逐項核對原需求、各端實測及原對話未結事項。本批通過不代表其餘已驗；有可做的已授權漏驗立即補單，查重後再派。真阻塞寫明條件與喚醒方式。不得因未驗而自行批准、提交或發版。首次阻塞、原因變化、恢復、續跑及完成時，立即向用戶在原對話送可見進度。持續阻塞每小時合併一次，列出事項號、錯誤與時間、已驗、未驗、正在做什麼、下一次檢查。若在 Home 處理群組事項，先核對本人原群組 chat ID，按 orca-report.sh 的做法，用 orca automations create --once --by 指定一分鐘後 --runs-in chat:原群組席位ID，僅發一條合併回報。已在群內直接回答，禁止再次轉送。無法送達改在 Home 回覆。不得只寫事項或用 NO_REPLY 隱藏阻塞。'
    result = subprocess.run([shared / 'orca-report.sh', message])
    if result.returncode:
        print('回報未送達，結果保留在匯總.md', flush=True)
    # 暫停時帶上各單結論（阻塞、需改工單…），Bot 看事項就知道卡在哪
    states = [] if outcome == '全部工單通過' else [line[2:] for line in (destination / '匯總.md').read_text().splitlines() if line.startswith('- 工單')]
    # 只有没过的单全是外部阻塞才设等待；要改工单、不同意、打回都是 Bot 该动手，保持进行中
    unpassed = [s for s in states if not s.rsplit(' · ', 1)[-1].startswith('通過')]
    blocked = bool(unpassed) and all('阻塞' in s.rsplit(' · ', 1)[-1] for s in unpassed)
    if outcome == '全部工單通過':
        status = 'done'
    else:
        status = 'waiting' if blocked else 'in-progress'
    # 脚本自己开的事项通过就关，前缀去掉；Bot 的需求事项通过后还要它核对收尾
    mine = len(((destination / '.orca-事項').read_text() if (destination / '.orca-事項').is_file() else '').split()) > 1
    lead = '外部' if blocked else '' if status == 'done' and mine else '等Bot'
    dispatch_usage.note(destination, '\n'.join([outcome, *states]), status=status, reason='\n'.join([*unpassed, outcome]), lead=lead)
    if not result.returncode:
        # 通过就删需求巡查；暂停的留着，事项被关而需求目录还在时由它叫醒总监
        subprocess.run([sys.executable,shared/'plan-watch.py','finish' if outcome == '全部工單通過' else 'pause'])


def release_plan_lock(lock):
    for name in ('flow-v2', 'owner.json', 'started', 'reload'):
        (lock / name).unlink(missing_ok=True)
    lock.rmdir()


def busy():
    """還在用這個需求目錄的程序（派工、工人、審查員）。"""
    rows = [line.split(None, 2) for line in subprocess.run(
        ['/bin/ps', '-axo', 'pid=,ppid=,command='], capture_output=True, text=True).stdout.splitlines()]
    parent = {int(r[0]): int(r[1]) for r in rows}
    # 自己和祖先（plan-run.sh 入口、dispatch-inner.sh）命令行也帶需求路徑，不算在用
    mine, pid = set(), os.getpid()
    while pid > 1 and pid not in mine:
        mine.add(pid)
        pid = parent.get(pid, 0)
    return [f'{r[0]} {r[2]}'[:120] for r in rows
            if len(r) == 3 and str(plan) in r[2] and int(r[0]) not in mine]


def recover():
    left = [p for p in plan.glob('.*.lock') if p.is_dir()]
    if not left:
        print('沒有殘留的鎖')
        return
    running = busy()
    if running:
        raise ValueError('還有程序在用這個需求，不能清鎖：\n' + '\n'.join(running))
    for path in left:
        shutil.rmtree(path)
        print('已清掉 ' + path.name)
    print('可以用 plan-run.sh 續跑；已通過的單會沿用，被中斷的單從中斷處重跑')


SNAPSHOT = ['plan-dispatch.py', 'plan-group.py', 'plan-watch.py', 'ticket-run.sh', 'ticket-quality.py',
            'ticket_seal.py', 'omp-stage.py', 'dispatch_usage.py', 'ticket-output.yml', 'routing.json']
# 副本雜湊另記在需求目錄外，續跑前核對；副本被改就不跑
versions_log = Path.home() / '.omp/agent/dispatch-scripts.jsonl'


def recorded_versions():
    found = None
    if versions_log.is_file():
        for line in versions_log.read_text().splitlines():
            try:
                row = json.loads(line)
            except ValueError:
                continue
            if row.get('plan') == str(plan):
                found = row['versions']
    return found


def snapshot_scripts():
    # 同一次派工固定副本。下次持鎖續跑先核對舊副本，再切換安裝版。
    copy = plan / '.腳本'
    if copy.is_symlink() or (plan / '腳本版本.json').is_symlink():
        raise ValueError('腳本目錄或版本檔為符號連結')
    if not copy.is_dir():
        copy.mkdir()
        for name in SNAPSHOT:
            if (scripts / name).exists():
                shutil.copy2(scripts / name, copy / name)
        versions = {n: hashlib.sha256((copy / n).read_bytes()).hexdigest() for n in SNAPSHOT if (copy / n).exists()}
        (plan / '腳本版本.json').write_text(json.dumps(versions, ensure_ascii=False, indent=1) + '\n')
        with versions_log.open('a') as out:
            out.write(json.dumps(dict(plan=str(plan), at=time.time(), versions=versions), ensure_ascii=False) + '\n')
    shutil.rmtree(copy / '__pycache__', ignore_errors=True)
    expected = recorded_versions()
    if expected is None and (plan / '腳本版本.json').is_file():
        # 版本登記上線前建的副本：照當時的版本檔補登一次
        expected = json.loads((plan / '腳本版本.json').read_text())
        with versions_log.open('a') as out:
            out.write(json.dumps(dict(plan=str(plan), at=time.time(), versions=expected, migrated=True),
                                 ensure_ascii=False) + '\n')
    actual = {n: hashlib.sha256(p.read_bytes()).hexdigest() for n in (expected or {}) if (p := copy / n).exists()}
    if not expected or actual != expected or sorted(p.name for p in copy.iterdir()) != sorted(expected):
        raise ValueError(f'{copy} 與首次派工時的版本不符，不續跑；請先核對副本與帳本，不要刪除副本')
    # The submitting process holds .plan.lock. Never replace a running batch.
    if copy.is_symlink() or any(p.is_symlink() for p in copy.iterdir()):
        raise ValueError('拒絕切換含符號連結的腳本副本')
    current = {n: hashlib.sha256((scripts / n).read_bytes()).hexdigest() for n in SNAPSHOT}
    if current != expected:
        import tempfile
        version = plan / '腳本版本.json'
        previous = version.read_bytes() if version.is_file() else None
        if previous is not None and json.loads(previous) != expected:
            raise ValueError('版本檔與派工帳本不一致，停止換版')
        # Keep the original directory until both metadata writes succeed.
        swap = Path(tempfile.mkdtemp(dir=plan, prefix='.dispatch-swap-'))
        new, old = swap / 'new', swap / 'old'
        try:
            new.mkdir()
            for name in SNAPSHOT:
                shutil.copy2(scripts / name, new / name)
                if hashlib.sha256((new / name).read_bytes()).hexdigest() != current[name]:
                    raise ValueError('安裝檔變動，稍後重試')
            copy.rename(old)
            try:
                new.rename(copy)
                version.write_text(json.dumps(current, ensure_ascii=False, indent=1) + '\n')
                with versions_log.open('a') as out:
                    out.write(json.dumps(dict(plan=str(plan), at=time.time(), versions=current,
                                              refreshed=True), ensure_ascii=False) + '\n')
            except BaseException:
                if copy.exists():
                    copy.rename(new)
                old.rename(copy)
                if previous is None:
                    version.unlink(missing_ok=True)
                else:
                    version.write_bytes(previous)
                raise
            shutil.rmtree(old)
        finally:
            if not old.exists():
                shutil.rmtree(swap, ignore_errors=True)
        print('已核對原副本，續跑使用目前安裝版；保留工單與驗收紀錄', flush=True)
    return copy


def lined():
    """这条需求走不走新线。routing.json 的 line 列工作区名或「工作区/仓」（相对 ~/project）：
    工单的仓全在名单里才走；只有一部分在就拒派，同一个仓不能新旧线混跑。"""
    listed = json.loads((scripts / 'routing.json').read_text()).get('line', ())
    repos = {Path(found).resolve() for ticket in tickets
             for found in re.findall(r'(?m)^- 倉：`(/[^`\n]+)`[ \t]*$', ticket.read_text().split('\n## 第 ', 1)[0])}
    roots = [Path.home() / 'project' / name for name in listed]
    # macOS 的 resolve() 保留呼叫者的大小寫。只認磁碟上確實相同的目錄。
    def included(repo):
        for root in roots:
            if root == repo or root in repo.parents:
                return True
            for parent in (repo, *repo.parents):
                if str(parent).casefold() == str(root).casefold() and parent.exists() and root.exists() and root.samefile(parent):
                    return True
        return False
    inside = {repo for repo in repos if included(repo)}
    if inside and inside != repos:
        raise ValueError('這條需求的倉一部分走新線、一部分走舊線，請按倉拆成兩條需求：' + '、'.join(sorted(repo.name for repo in repos - inside)))
    return bool(inside)


def launch():
    if not args.run_locked and lined():
        # 新线自己管续跑和清锁，--recover 当续跑
        os.execv(sys.executable, [sys.executable, '-B', str(scripts / 'line.py'), 'preview' if args.check else 'start', str(plan)])
    if args.recover:
        recover()
        return
    if args.run_locked:
        subprocess.run([sys.executable,scripts/"plan-watch.py","start"],check=True)
        if not (plan / '.plan.lock').is_dir():
            raise ValueError('缺少需求鎖')
        (plan / '.plan.lock/owner.json').write_text(json.dumps(dict(pid=os.getpid(), started=time.time())))
        try:
            waves = schedule()
        except Exception:
            release_plan_lock(plan / '.plan.lock')
            raise
        process(waves)
        return
    waves = schedule()
    for wave in sorted(waves):
        for repo, batch in waves[wave].items():
            print(f'第 {wave} 波 · {repo} · {len(batch)} 張工單', flush=True)
            if group(wave, repo, batch, True):
                raise ValueError('工單預檢未通過')
    if args.check:
        print('預檢完成，沒有啟動模型')
        return
    lock = plan / '.plan.lock'
    if lock.exists():
        raise ValueError(f'需求已鎖定 {lock}；派工被中斷時先跑 plan-run.sh --recover "{plan}"')
    lock.mkdir()
    try:
        (lock / 'flow-v2').touch(exist_ok=False)
        subprocess.run([sys.executable,snapshot_scripts()/'plan-watch.py','submit',plan],check=True)
    except Exception:
        release_plan_lock(lock)
        raise
    print(f'已開跑 {plan.name}，共 {len(tickets)} 張，日誌 {plan}/plan.run.log')


if __name__ == '__main__':
    try:
        launch()
    except (ValueError, OSError) as error:
        sys.exit(str(error))
