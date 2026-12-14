"""把正式環境已判「过」、當時通過檢核（首行沒有審查中斷）的審查複製出來，用現行格式閘再驗一次。只讀原件。"""
import shutil, subprocess, sys
from pathlib import Path

gate = Path(__file__).resolve().parent.parent / 'ticket-quality.py'
out = Path.home() / '.omp/run/dispatch-lab/replay'
shutil.rmtree(out, ignore_errors=True)
passed, blocked = [], []
for ws in (Path.home() / 'project').iterdir():
    for sub in ('_tickets', '_archive'):
        for plan in (ws / sub).glob('需求-*') if (ws / sub).is_dir() else ():
            for review in plan.glob('審查-工單-*.md'):
                lines = review.read_text(errors='replace').splitlines()
                while lines and lines[0].startswith('審查中斷'):
                    lines.pop(0)
                if not lines or lines[0].strip() not in ('过', '過'):
                    continue
                dest = out / ws.name / plan.name
                dest.mkdir(parents=True, exist_ok=True)
                for f in plan.glob('*.md'):
                    shutil.copy2(f, dest / f.name)
                if (plan / '證據').is_dir() and not (dest / '證據').exists():
                    (dest / '證據').symlink_to(plan / '證據')
                ticket = dest / review.name[len('審查-'):]
                if not ticket.is_file():
                    continue
                code = subprocess.run([sys.executable, '-B', gate, 'validate', ticket], cwd=dest, capture_output=True).returncode
                if code:
                    blocked.append(f'{ws.name} {plan.name} {review.name}：{(dest / review.name).read_text().splitlines()[0][:60]}')
                else:
                    passed.append(f'{ws.name} {plan.name} {review.name}')
print(f'「过」審查：新版通過 {len(passed)}、擋下 {len(blocked)}（多數是格式閘上線前的舊格式或證據已被清）')
print('通過：\n' + '\n'.join(passed))
print('擋下：\n' + '\n'.join(blocked))
