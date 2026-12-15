#!/usr/bin/env python3
"""数用户在 Bot 对话里问「等谁、卡住没、有没有在跑」的次数。只读会话记录，不写任何东西。
用法：ask-count.py [YYYY-MM-DD]（本机时区的一天，缺省今天）"""
from datetime import datetime, timedelta
from pathlib import Path
import json, re, sys

SESSIONS = Path.home() / '.omp/agent/sessions'
# Orca 注入的方括号段落在用户原话前面，先剥掉再看
INJECTED = re.compile(r'\A\s*(?:\[(?:Orca|Your|Image|Since)[^\]]*\]|(?:Added|Removed):)(?:\s*<<<.*?>>>)?', re.S)
# 剥完仍以这些开头的是脚本、巡查、自动化或别的代理转发的，不是用户原话
MACHINE = re.compile(r'────|待驗巡查|巡查異常|暫停 · |全部工單通過|[讀读]取? ?~?/|只讀|You |你是|主代理|<|Run exactly|讀 adb'
                     r'|(?:請直接|只)?在本群|Will哥? ?(?:\d|定|授權|看不到|最新指示)|本輪|補[核送]|你的 #|請立即|群對話轉來|⚠️')
ASK = re.compile(r'等[誰谁我你]|[在又]等|等待|等死|卡[著着住死]|有在[跑做处處]|[沒没]在跑|有[沒没]有在做|[掛挂][了著着]|活[著着]|不[動动]呢|不出力')


def words(content):
    text = content if isinstance(content, str) else ''.join(part.get('text', '') for part in content if isinstance(part, dict))
    while found := INJECTED.match(text):
        text = text[found.end():]
    return text.strip()


def rows(day):
    start = datetime.strptime(day, '%Y-%m-%d').astimezone()
    for file in sorted(SESSIONS.glob('-.orca-bots-*/*.jsonl')):
        if file.stat().st_mtime < start.timestamp():
            continue
        with file.open(errors='ignore') as stream:
            for line in stream:
                if '"role":"user"' not in line:
                    continue
                try:
                    row = json.loads(line)
                    at = datetime.fromisoformat(row['timestamp'].replace('Z', '+00:00')).astimezone()
                    text = words(row['message']['content'])
                except (ValueError, KeyError, TypeError):
                    continue
                if start <= at < start + timedelta(days=1) and text and not MACHINE.match(text):
                    yield at, file.parent.name.removeprefix('-.orca-bots-'), ' '.join(text.split())


if __name__ == '__main__':
    day = sys.argv[1] if len(sys.argv) > 1 else datetime.now().strftime('%Y-%m-%d')
    said = sorted(rows(day))
    asked = [row for row in said if ASK.search(row[2])]
    print(f'{day} 用户原话 {len(said)} 条，问等谁／卡住／有没有在跑 {len(asked)} 条')
    for at, bot, text in asked:
        print(f'{at:%H:%M:%S}\t{bot}\t{text[:120]}')
