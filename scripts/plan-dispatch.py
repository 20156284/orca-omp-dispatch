"""Preflight once, run each wave by checkout and report once to Orca."""
import argparse
from collections import Counter, defaultdict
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

import ticket_seal

scripts = Path(__file__).resolve().parent
# 歸檔會把需求目錄（含 .腳本 副本）搬走，收尾回報改用共用目錄
shared = Path.home() / '.omp/agent/scripts'
parser = argparse.ArgumentParser()
parser.add_argument('--check', action='store_true', help='只檢查工單、波次和衝突')
parser.add_argument('--run-locked', action='store_true', help=argparse.SUPPRESS)
parser.add_argument('--recover', action='store_true', help='確認沒有程序在跑後，清掉被中斷留下的鎖')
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
    state = ticket_seal.sealed(ticket)
    if state:
        return state == 'ok'
    return ticket_seal.legacy_passed(ticket)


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
        if not passed(ticket):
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
        state = '通過' if passed(t) else disputed(t) or first_line(review(t)) or '未完成'
        lines.append(f'- {t.name} · {state}')
    reports = sorted(plan.glob('診斷-*.md')) + sorted(plan.glob('顧問-*.md')) + sorted(plan.glob('複核-*.md')) + sorted(plan.glob('抽查-*.md'))
    if reports:
        lines.extend(['', '## 排查紀錄', ''])
        lines.extend(f'- {report.name}' for report in reports)
    usage = plan / '用量.md'
    if usage.exists():
        counts = Counter()
        totals = [0] * 4
        missing = 0
        stages = defaultdict(Counter)
        for line in usage.read_text().splitlines():
            model = re.search(r'實際 ([^，]+)', line)
            if model:
                counts[model[1]] += 1
            tokens = re.search(r'快取讀/輸出 (\d+)/(\d+)/(\d+)/(\d+)', line)
            part = re.search(r' (施工|取證|驗收|診斷|顧問|抽查|複核) 指定 @',line)
            if part:
                row=stages[part[1]]
                row['runs']+=1
                row['retry']+=int('，返工 1，' in line)
                if tokens:
                    row.update(dict(zip(('input','write','read','output'),map(int,tokens.groups()))))
                else:
                    row['missing']+=1
            if tokens:
                totals = [v + int(n) for v, n in zip(totals, tokens.groups())]
            elif line.strip():
                missing += 1
        lines.extend(['', '## 本需求累計用量（含續跑）', ''])
        lines.extend(f'- {model} × {number}' for model, number in counts.items())
        lines.append('- 已記錄輸入 / 快取寫 / 快取讀 / 輸出　' + ' / '.join(map(str, totals)))
        for phase,r in stages.items():
            lines.append(f"- {phase} {r['runs']} 次 · 已標記返工 {r['retry']} 次 · 輸入/快取寫/讀/輸出 {r['input']}/{r['write']}/{r['read']}/{r['output']} · 缺明細 {r['missing']}")
        if missing:
            lines.append(f'- 另有 {missing} 筆缺少 Token 明細')
    lines.extend(['', '逐輪狀態見 plan.run.log，模型及會話見用量.md。'])
    (plan / '匯總.md').write_text('\n'.join(lines) + '\n')


def swap_dirs(a,b):
    # Atomic directory exchange on this Mac. No missing live path if a process exits.
    import ctypes
    lib = ctypes.CDLL(None, use_errno=True)
    if sys.platform == 'darwin':
        code = lib.renamex_np(os.fsencode(a),os.fsencode(b),2)
    else:
        code = lib.renameat2(-100,os.fsencode(a),-100,os.fsencode(b),2)
    if code:
        err = ctypes.get_errno()
        raise OSError(err,os.strerror(err))


def reload_queue():
    # All group processes exited before admission. Keep owner, launchd environment and watcher.
    lock = plan / '.plan.lock'
    if not (lock/'reload').exists() or (lock/'started').exists() or json.loads((lock/'owner.json').read_text())['pid'] != os.getpid():
        raise RuntimeError('非純排隊，拒絕切換')
    old = snapshot_scripts()
    if old != scripts or any(plan.glob('工單-*.run.log')) or any(plan.glob('回執-*')) or any(plan.glob('審查-*')):
        raise RuntimeError('已有工單紀錄，不自動重派')
    attempts = int(os.getenv('OMP_QUEUE_RELOADS','0'))
    def stay(reason):
        print('換版未完成，沿用原驗證版本：',reason,flush=True)
        (lock/'started').touch()
        (lock/'reload').unlink()
        os.execv(sys.executable,[sys.executable,'-B',str(old/'plan-dispatch.py'),'--run-locked',str(plan)])
    if attempts >= 3:
        stay('共用版本持續變動')
    stage = plan / ('.queue-' + uuid.uuid4().hex)
    stage.mkdir(mode=0o700)
    saved = Path.home()/'.omp/backup/queue-updates'/uuid.uuid4().hex
    saved.mkdir(parents=True,mode=0o700)
    routes = list(plan.glob('.路由-工單-*.json'))
    manifest = plan/'腳本版本.json'
    try:
        for f in routes:
            state=json.loads(f.read_text())
            if state.get('rejects') or state.get('upgraded') or state.get('rejects_sha'):
                raise RuntimeError('已有返工或升級狀態，禁止重設')
        try:
            for n in SNAPSHOT:
                shutil.copy2(shared/n,stage/n)
            versions={n:hashlib.sha256((stage/n).read_bytes()).hexdigest() for n in SNAPSHOT}
            if any(hashlib.sha256((shared/n).read_bytes()).hexdigest()!=v for n,v in versions.items()):
                raise ValueError('版本複製期間改變')
            for n in SNAPSHOT:
                if n.endswith('.py'):
                    compile((stage/n).read_bytes(),n,'exec')
            subprocess.run(['/bin/bash','-n',stage/'ticket-run.sh'],check=True)
            json.loads((stage/'routing.json').read_text())
        except (SyntaxError,ValueError,OSError,subprocess.CalledProcessError) as error:
            shutil.rmtree(stage)
            stay(error)
        # 新版拒絕不合規工單時不繞過預檢。
        subprocess.run([sys.executable,'-B',stage/'plan-dispatch.py','--check',plan],check=True)
        shutil.copy2(manifest,saved/manifest.name)
        shutil.copytree(old,saved/old.name)
        for f in routes:
            shutil.copy2(f,saved/f.name)
        swap_dirs(old,stage)
        try:
            for f in routes:
                f.unlink()
            manifest.write_text(json.dumps(versions,indent=1))
            with versions_log.open('a') as out:
                print(json.dumps(dict(plan=str(plan),at=time.time(),versions=versions,queue_reload=True),ensure_ascii=False),file=out)
        except Exception:
            swap_dirs(old,stage)
            for f in [manifest,*routes]:
                shutil.copy2(saved/f.name,f)
            raise
        shutil.rmtree(stage)
        (lock/'reload').unlink()
        print('純排隊已換新版，重新派工，備份',saved,flush=True)
        os.environ['OMP_QUEUE_RELOADS']=str(attempts+1)
        os.execv(sys.executable,[sys.executable,'-B',str(old/'plan-dispatch.py'),'--run-locked',str(plan)])
    finally:
        if stage.exists():
            shutil.rmtree(stage)


def process(waves):
    start = time.time()
    destination = plan
    try:
        for wave in sorted(waves):
            groups = waves[wave]
            with ThreadPoolExecutor(max_workers=len(groups)) as pool:
                jobs = [pool.submit(group, wave, repo, batch, False) for repo, batch in groups.items()]
                results = [job.result() for job in jobs]
            if results and all(code == 75 for code in results):
                reload_queue()
            if any(results):
                raise RuntimeError(f'第 {wave} 波未通過，後續波次暫停')
        if set(plan.glob('工單-*.md')) != set(tickets):
            raise RuntimeError('工單有增減，請核對後續跑')
        stale = [t.name for t in tickets if not passed(t)]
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
    else:
        subprocess.run([sys.executable,shared/'plan-watch.py','paused' if outcome.startswith('暫停') else 'finish'])


def release_plan_lock(lock):
    for name in ('flow-v2', 'owner.json', 'started', 'reload', 'await-orca'):
        (lock / name).unlink(missing_ok=True)
    lock.rmdir()


def busy():
    """還在用這個需求目錄的程序（派工、工人、審查員）。"""
    listing = subprocess.run(['/bin/ps', '-axo', 'pid=,command='], capture_output=True, text=True).stdout
    return [line.strip()[:120] for line in listing.splitlines()
            if str(plan) in line and int(line.split()[0]) != os.getpid()]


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
    # 整批用同一版腳本：第一次派工時複製進需求目錄，續跑沿用，Bot 中途改共用腳本不會影響這一批
    copy = plan / '.腳本'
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
        raise ValueError(f'{copy} 與首次派工時的版本不符，不續跑；要換新版腳本就刪掉 .腳本/ 再跑')
    return copy


def await_orca():
    marker=plan/'.plan.lock/await-orca'
    if not marker.exists():
        return
    import fcntl
    print('等待 Orca 開啟，沿用原對話及既有證據',flush=True)
    waited=time.time()
    with (Path.home()/'.omp/run/plan-jobs/.orca-ready').open('a') as mutex:
        while marker.exists():
            # 等太久要留痕：每 30 分鐘記一行，巡查和人看日誌才知道還在等
            if time.time()-waited>1800:
                print(f'仍在等待 Orca 開啟（已 {int((time.time()-waited)//60)} 分鐘）',flush=True)
                waited=time.time()
            fcntl.flock(mutex,fcntl.LOCK_EX)
            try:
                if subprocess.run(['/usr/bin/pgrep','-ix','orca'],stdout=subprocess.DEVNULL).returncode == 0:
                    status=json.loads(subprocess.check_output([os.environ.get('ORCA_CLI_COMMAND','orca'),'status','--json'],timeout=8))['result']
                    if status['app']['running'] and status['runtime']['reachable']:
                        for path,expected in json.loads(marker.read_text()).items():
                            file=Path(path)
                            if (hashlib.sha256(file.read_bytes()).hexdigest() if file.is_file() else None)!=expected:
                                # 不能丟 ValueError：會被下面的 except 吞掉、永遠重試不前進
                                raise RuntimeError(f'恢復前版本變動，保留成果停止重派：{file}')
                        marker.unlink()
                        print('Orca 已連線，接續原派工',flush=True)
                        return
            except (OSError,KeyError,ValueError,subprocess.SubprocessError):
                pass
            finally:
                fcntl.flock(mutex,fcntl.LOCK_UN)
            time.sleep(6)
    raise RuntimeError('等待標記被移除，拒絕重複啟動')


def launch():
    if args.recover:
        recover()
        return
    if args.run_locked:
        subprocess.run([sys.executable,scripts/"plan-watch.py","start"],check=True)
        if not (plan / '.plan.lock').is_dir():
            raise ValueError('缺少需求鎖')
        (plan / '.plan.lock/owner.json').write_text(json.dumps(dict(pid=os.getpid(), started=time.time())))
        try:
            await_orca()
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
