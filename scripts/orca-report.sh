#!/bin/bash
# 把一段话送回调用者所在的 Orca 对话：先 agent send；群里的对话不收（Orca 回绝），改用一次性定时器投进同一条对话。
# 用法：orca-report.sh <要送的话>
set -u
orca=${ORCA_CLI_COMMAND:-orca}
[ -n "${ORCA_AGENT_SESSION_ID:-}" ] || { echo "不在 Orca 对话里，没处送" >&2; exit 2; }
"$orca" agent send "orca_session_id:$ORCA_AGENT_SESSION_ID" "$1" && exit 0
chats=$("$orca" bot chats --json)
"$orca" automations create --bot "$(jq -r .result.bot <<<"$chats")" --name '送回工单或顾问结论' --once \
  --by "$(date -u -v+1M +%Y-%m-%dT%H:%M:%SZ)" --runs-in "chat:$(jq -r '.result.chats[] | select(.self) | .id' <<<"$chats")" --prompt "$1"
