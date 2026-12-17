"""Inspect, enable or disable one original-chat reminder. Never dispatch work."""
import argparse
import json
import os
from pathlib import Path
import subprocess
import sys
import time


CRON = "*/5 * * * *"


def require(ok, reason):
    if not ok:
        raise ValueError(reason)


def orca(*args):
    cli = os.environ.get("ORCA_CLI_COMMAND")
    if not cli:
        cli = "orca-dev" if os.environ.get("ORCA_DEV_REPO_ROOT") else "orca"
        if cli == "orca" and sys.platform.startswith("linux") and not os.environ.get("ORCA_TERMINAL_HANDLE"):
            cli = "orca-ide"
    result = subprocess.run([cli, *args, "--json"], capture_output=True, text=True, timeout=12)
    data = json.loads(result.stdout)
    require(result.returncode == 0 and data.get("ok") is True, "Orca 未確認操作，先查原事項和排程")
    return data["result"]


def prompt(number):
    return (f"使用 orca-omp，只巡查原事項 #{number}。核對最新指令、修訂和在途證據。"
            "已結案、已取消、暫停或需使用者決定時只收尾專屬巡查，不重開。"
            "否則回報原事項，僅接續已授權的未完成或未驗項，勿重派在途工作。")


def snapshot(number):
    item = orca("bot", "item", "show", number)["item"]
    owner = item["assignee"]
    chat = item["chat"]["id"]
    require(str(item["number"]) == number and owner["botId"] and chat and item["uid"], "無法確認事項歸屬")
    name = f"orca-omp #{number} · {item['uid']}"
    schedules = orca("automations", "list")["automations"]
    matches = [a for a in schedules if a["name"] == name]
    require(len(matches) <= 1, "同一事項有多個同名排程，請核對")
    current = matches[0] if matches else {}
    if current:
        bot = current["bot"]
        require(bot["botId"] == owner["botId"] and bot["runsIn"] == "chat"
                and bot["chat"]["sessionId"] == chat and current["prompt"] == prompt(number)
                and current["rrule"] == CRON and not current.get("once") and not current.get("precheck"),
                "同名排程設定或對話不符，保留原狀")
    links = [x for x in item["links"] if x["kind"] == "automation"]
    state = dict(item=number, version=item["version"], status=item["status"],
                 id=current.get("id"), enabled=current.get("enabled"), nextRunAt=current.get("nextRunAt"),
                 linked=any(x["ref"] == current.get("id") for x in links),
                 other=[x["ref"] for x in links if x["ref"] != current.get("id") and x.get("active") is not False])
    return item, name, state


def watch(number, start=None, stop=None):
    item, name, state = snapshot(number)
    if start is None and stop is None:
        return state
    chats = orca("bot", "chats")
    chat = item["chat"]["id"]
    require(chats["bot"] == item["assignee"]["name"]
            and [c["id"] for c in chats["chats"] if c.get("self")] == [chat], "只能由原 Bot 在原對話操作")
    timer = state["id"]
    fresh = orca("bot", "item", "show", number)["item"]
    require(all(item[k] == fresh[k] for k in ("uid", "version", "status", "assignee", "chat", "links")),
            "事項在查詢期間變更，請重新核對")
    item = fresh
    if stop is not None:
        require(timer and stop == timer, "排程 ID 不符，未停用")
        if state["enabled"]:
            orca("automations", "edit", timer, "--disabled")
    else:
        require(start == state["version"] and state["status"] in ("in_progress", "in-progress")
                and not item.get("question") and not item.get("closedAt")
                and (item.get("snoozedUntil") or 0) <= time.time() * 1000, "事項已變更或目前不可啟用")
        require(not state["other"], "已有其他巡查，先核實負責程序")
        if timer:
            require(state["linked"], "已建排程但未綁定，核實後只補連結")
            if not state["enabled"]:
                orca("automations", "edit", timer, "--enabled")
        else:
            result = orca("automations", "create", "--name", name, "--bot", chats["bot"],
                          "--runs-in", "chat:" + chat, "--item", number, "--trigger", CRON,
                          "--prompt", prompt(number))
            timer = result["automation"]["id"]
    latest, _, after = snapshot(number)
    require(timer and after["id"] == timer and after["enabled"] is (stop is None)
            and latest["uid"] == item["uid"], "排程變更未核實，勿重建")
    if start is not None:
        require(after["linked"] and after["nextRunAt"] and not after["other"]
                and after["status"] in ("in_progress", "in-progress"), "未確認綁定或下次執行，先核對原排程")
    return after


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("item", type=int)
    options = parser.add_mutually_exclusive_group()
    options.add_argument("--start", type=int, metavar="ITEM_VERSION")
    options.add_argument("--stop", metavar="AUTOMATION_ID")
    args = parser.parse_args()
    require(args.item > 0, "無效事項編號")
    # Serialize competing calls from the same Skill installation without creating lock files.
    with Path(__file__).open("rb") as handle:
        if args.start is not None or args.stop is not None:
            import fcntl
            fcntl.flock(handle, fcntl.LOCK_EX | fcntl.LOCK_NB)
        print(json.dumps(watch(str(args.item), args.start, args.stop), ensure_ascii=False))


if __name__ == "__main__":
    try:
        main()
    except (ValueError, KeyError, TypeError, AttributeError, OSError, ImportError, subprocess.SubprocessError) as error:
        reason = str(error) if type(error) is ValueError else type(error).__name__
        sys.exit(f"{reason}。操作未核實，請先唯讀查詢，不要重複派工。")
