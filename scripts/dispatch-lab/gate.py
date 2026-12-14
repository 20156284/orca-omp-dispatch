"""結構檢查回歸：每個案例寫一份審查跑 validate。只看結構，不看用詞。"""
import subprocess, sys
from pathlib import Path

root = Path(__file__).resolve().parent
work = Path.home() / '.omp/run/dispatch-lab/gate'
repo = work / 'repo'
(repo / 'lib').mkdir(parents=True, exist_ok=True)
(repo / 'lib/a.dart').write_text('x\n')
ev = work / 'ev(1).png'
ev.write_text('x')
ticket = work / '工單-1-測.md'
ticket.write_text(f'# 測\n- 倉：`{repo}`\n- 改的文件：\n  - `lib/a.dart`\n\n## 驗收點\n1. 首頁正常\n'
                  '2. 深色模式正常（不適用條件：本單沒改主題）\n')
ok = f'- 驗收點 2｜不適用｜本單沒改主題\n'
cases = {
    '基準': f'过\n- 驗收點 1｜通過｜{ticket}\n{ok}',
    '用詞寫未測不再擋': f'过\n- 驗收點 1｜通過｜{ticket}\n{ok}說明：深色模式前輪未測，本輪已逐點補測\n',
    '證據檔名含半形括號': f'过\n- 驗收點 1｜通過｜{ev}\n{ok}',
    '路徑後接全形冒號': f'过\n- 驗收點 1｜通過｜{ticket}：已看\n{ok}',
    '路徑後接半形括號註記': f'过\n- 驗收點 1｜通過｜{ticket}(第 3 行)\n{ok}',
    '路徑用「」包住': f'过\n- 驗收點 1｜通過｜「{ticket}」\n{ok}',
    '倉內相對路徑:行號': f'过\n- 驗收點 1｜通過｜lib/a.dart:1 已改\n{ok}',
    '只寫命令': f'过\n- 驗收點 1｜通過｜`flutter analyze lib` 輸出 No issues\n{ok}',
    '不帶列表符號': f'过\n驗收點 1｜通過｜{ticket}\n驗收點 2｜不適用｜本單沒改主題\n',
    '首行寫過（繁體）': f'過\n- 驗收點 1｜通過｜{ticket}\n{ok}',
    '通過只寫結論（應擋）': f'过\n- 驗收點 1｜通過｜看過了沒問題\n{ok}',
    '反引號包住的不是命令（應擋）': f'过\n- 驗收點 1｜通過｜`沒有 證據`\n{ok}',
    '不適用沒寫理由（應擋）': f'过\n- 驗收點 1｜通過｜{ticket}\n- 驗收點 2｜不適用\n',
    '不適用只寫空白分隔（應擋）': f'过\n- 驗收點 1｜通過｜{ticket}\n- 驗收點 2｜不適用｜ \n',
    '證據不存在（應擋）': f'过\n- 驗收點 1｜通過｜{work}/證據/不存在.png\n{ok}',
    '缺一條（應擋）': f'过\n- 驗收點 1｜通過｜{ticket}\n',
    '重號（應擋）': f'过\n- 驗收點 1｜通過｜{ticket}\n- 驗收點 1｜通過｜{ticket}\n{ok}',
    '多出編號（應擋）': f'过\n- 驗收點 1｜通過｜{ticket}\n{ok}- 驗收點 3｜通過｜{ticket}\n',
    '寫未驗（應擋）': f'过\n- 驗收點 1｜未驗｜沒環境\n{ok}',
    '沒寫條件的點判不適用（應擋）': f'过\n- 驗收點 1｜不適用｜沒這頁\n{ok}',
    '沒有逐點行（應擋）': f'过\n核對：頁面\n依據：{ticket}\n未驗：無\n',
    '首行不在四選一（應擋）': f'通過\n- 驗收點 1｜通過｜{ticket}\n{ok}',
    '打回不查逐點': '打回\n1. 首頁按鈕錯位\n打回類型：介面\n',
    '阻塞不查逐點': '阻塞\n開發服 404\n',
}
review = ticket.with_name('審查-' + ticket.name)
for name, text in cases.items():
    review.write_text(text)
    code = subprocess.run([sys.executable, '-B', root.parent / 'ticket-quality.py', 'validate', ticket], cwd=work).returncode
    print(f'[{name}] 退出碼 {code} → {review.read_text().splitlines()[0][:60]}')
# 舊單沒有可數的驗收點：只查有逐點行、無未驗、證據存在
ticket.write_text(f'# 測\n- 倉：`{repo}`\n- 改的文件：\n  - `lib/a.dart`\n')
for name, text in {'舊單有逐點行': f'过\n- 驗收點 1｜通過｜{ticket}\n',
                   '舊單兩欄寫未驗（應擋）': f'过\n- 驗收點 1｜通過｜{ticket}\n- 驗收點 2｜未驗\n',
                   '舊單沒有逐點行（應擋）': f'过\n核對：頁面\n依據：{ticket}\n未驗：無\n'}.items():
    review.write_text(text)
    code = subprocess.run([sys.executable, '-B', root.parent / 'ticket-quality.py', 'validate', ticket], cwd=work).returncode
    print(f'[{name}] 退出碼 {code} → {review.read_text().splitlines()[0][:60]}')
# 合驗：按工單分節逐張核
member = work / '工單-2-測.md'
member.write_text(f'# 測二\n- 倉：`{repo}`\n\n## 驗收點\n1. 列表正常\n')
ticket.write_text(f'# 測\n- 倉：`{repo}`\n\n## 驗收點\n1. 首頁正常\n')
merged = work / '合驗-測.md'
merged.write_text(f'# 合驗\n- 倉：`{repo}`\n\n## {ticket.name}\n- 工单：{ticket}\n\n## {member.name}\n- 工单：{member}\n')
review = merged.with_name('審查-' + merged.name)
for name, text in {'合驗兩節齊全': f'过\n## {ticket.name}\n- 驗收點 1｜通過｜{ticket}\n## {member.name}\n- 驗收點 1｜通過｜{member}\n',
                   '合驗缺一節（應擋）': f'过\n## {ticket.name}\n- 驗收點 1｜通過｜{ticket}\n',
                   '合驗一節缺證（應擋）': f'过\n## {ticket.name}\n- 驗收點 1｜通過｜{ticket}\n## {member.name}\n- 驗收點 1｜通過｜沒問題\n'}.items():
    review.write_text(text)
    code = subprocess.run([sys.executable, '-B', root.parent / 'ticket-quality.py', 'validate', merged], cwd=work).returncode
    print(f'[{name}] 退出碼 {code} → {review.read_text().splitlines()[0][:60]}')
