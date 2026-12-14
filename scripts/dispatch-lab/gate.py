"""格式閘回歸：每個案例寫一份審查跑 validate。"""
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
ticket.write_text(f'# 測\n- 倉：`{repo}`\n- 改的文件：\n  - `lib/a.dart`\n')
cases = {
    '基準': f'过\n核對：頁面\n依據：{ticket}\n未驗：無\n',
    '未驗下一行接結論': f'过\n核對：頁面\n依據：{ticket}\n未驗：無\n結論以上為準\n',
    '未驗下一行深色模式沒看（應擋）': f'过\n核對：頁面\n依據：{ticket}\n未驗：無\n深色模式沒看\n',
    '未驗下一行 iPad 待補（應擋）': f'过\n核對：頁面\n依據：{ticket}\n未驗：無\n另外 iPad 待補\n',
    '證據檔名含半形括號': f'过\n核對：頁面\n依據：{ev}\n未驗：無\n',
    '路徑後接全形冒號': f'过\n核對：頁面\n依據：{ticket}：已看\n未驗：無\n',
    '路徑後接半形括號註記': f'过\n核對：頁面\n依據：{ticket}(第 3 行)\n未驗：無\n',
    '路徑放在半形括號裡': f'过\n核對：頁面\n依據：見回執({ticket})\n未驗：無\n',
    '依據倉內相對路徑:行號': '过\n核對：頁面\n依據：lib/a.dart:1 已改\n未驗：無\n',
    '依據只寫命令': '过\n核對：頁面\n依據：`flutter analyze lib` 輸出 No issues\n未驗：無\n',
    '依據只寫結論（應擋）': '过\n核對：頁面\n依據：看過了沒問題\n未驗：無\n',
    '欄位寫成列表': f'过\n- 核對：頁面\n- 依據：{ticket}\n- 未驗：無\n',
    '依據下條列含自檢例外字樣': f'过\n核對：頁面\n依據：\n- {ticket}\n- 自检例外：x\n未驗：無\n',
    '未驗下一行是分隔線': f'过\n核對：頁面\n依據：{ticket}\n未驗：無\n---\n',
    '未驗下一行是日期': f'过\n核對：頁面\n依據：{ticket}\n未驗：無\n2026-12-14 20:00\n',
    '核對寫已補測': f'过\n核對：回執未測項我已補測\n依據：{ticket}\n未驗：無\n',
    '路徑用「」包住': f'过\n核對：頁面\n依據：「{ticket}」\n未驗：無\n',
    '核對寫尚未上機（應擋）': f'过\n核對：代碼看過，尚未上機\n依據：{ticket}\n未驗：無\n',
    '同行寫其餘已驗（應擋）': f'过\n核對：深色模式未測，其餘已驗\n依據：{ticket}\n未驗：無\n',
    '未驗：無（全部已覆蓋）': f'过\n核對：頁面\n依據：{ticket}\n未驗：無（全部已覆蓋）\n',
    '未驗：无；': f'过\n核對：頁面\n依據：{ticket}\n未驗：无；\n',
    '未驗：無（已驗主要路徑，橫屏沒測）（應擋）': f'过\n核對：頁面\n依據：{ticket}\n未驗：無（已驗主要路徑，橫屏沒測）\n',
    '核對：未測但已補充說明（應擋）': f'过\n核對：深色模式未測但已補充說明\n依據：{ticket}\n未驗：無\n',
    '核對：未測、待補驗（應擋）': f'过\n核對：深色未測，橫屏待補驗\n依據：{ticket}\n未驗：無\n',
    '未驗：無（全部驗收點已覆蓋）': f'过\n核對：頁面\n依據：{ticket}\n未驗：無（全部驗收點已覆蓋）\n',
    '未驗：無（均已上機）': f'过\n核對：頁面\n依據：{ticket}\n未驗：無（均已上機）\n',
    '核對：前輪未測本輪已逐點補測': f'过\n核對：前輪全部未測，本輪已逐點補測\n依據：{ticket}\n未驗：無\n',
    '同行兩句：首頁未測已補測；支付未測（應擋）': f'过\n核對：首頁未測，已補測；支付未測\n依據：{ticket}\n未驗：無\n',
    '核對寫沒驗（應擋）': f'过\n核對：支付流程沒驗\n依據：{ticket}\n未驗：無\n',
    '核對寫只看了代碼（應擋）': f'过\n核對：只看了代碼\n依據：{ticket}\n未驗：無\n',
    '收尾寫留待下輪（應擋）': f'过\n核對：頁面\n依據：{ticket}\n未驗：無\n收尾：橫屏留待下輪\n',
    '逐點行有未驗（應擋）': f'过\n核對：頁面\n依據：{ticket}\n未驗：無\n- 驗收點 1｜通過｜{ticket}\n- 驗收點 2｜未驗｜沒環境\n',
    '逐點行全通過': f'过\n核對：頁面\n依據：{ticket}\n未驗：無\n- 驗收點 1｜通過｜{ticket}\n- 驗收點 2｜不適用｜本單沒改這頁\n',
    '依據引用前輪未測原文': f'过\n核對：本輪逐點上機\n依據：{ticket}；前輪寫「深色未測」，本輪已在 {ticket} 補核\n未驗：無\n',
    '核對裡寫未測（應擋）': f'过\n核對：頁面，深色未測\n依據：{ticket}\n未驗：無\n',
}
for name, text in cases.items():
    review = ticket.with_name('審查-' + ticket.name)
    review.write_text(text)
    code = subprocess.run([sys.executable, '-B', root.parent / 'ticket-quality.py', 'validate', ticket], cwd=work).returncode
    print(f'[{name}] 退出碼 {code} → {review.read_text().splitlines()[0][:50]}')
