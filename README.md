# Orca Dispatch

Orca × OMP 多專案並行派工腳本：把一個改代碼的需求拆成工單，交給 [OMP](https://github.com/can1357/oh-my-pi) 代理並行施工，再由另開會話的審查員逐點驗收，通過即封存。

> **English summary** — Shell/Python scripts that turn a code-change request into tickets, dispatch them to OMP coding agents in parallel (conflicting files run in order, independent modules in parallel), have an independent reviewer session verify every numbered acceptance point with evidence, and seal each passing ticket to the exact version that was reviewed. Built for an [Orca](https://github.com/stablyai/orca)-managed multi-repo setup; tickets and prompts are in Chinese.

[操作架構圖、MCP 分工與換機手冊](docs/operations.html)　含雙 MCP 驗收、套件路徑、更新回退及 APKSim 實驗記錄。

## 設計重點

- 準確優先：通過只認獨立驗收加可核對的證據，施工方說做完不算數。
- 逐點驗收：審查首行四選一（过、打回、阻塞、需改工单），每個驗收點一行「驗收點 n｜通過／不適用｜證據」，腳本只查結構、不猜用詞。
- 封存綁版本：工單、回執、改動檔、審查任一有變，封存失效、整張重驗。
- 同倉調度：同檔衝突的單依序寫，獨立的單並行；同倉每次只跑一批驗收。
- 可續跑：每批派工把腳本複製進需求目錄 `.腳本/`，停止後續跑先核對原副本再換版；`--recover` 只在確認沒有程序在跑時清鎖。

完整設計見 [`docs/design.html`](docs/design.html)，給代理的使用規則見 [`docs/SKILL.md`](docs/SKILL.md)。

## 目錄

| 路徑 | 內容 |
|---|---|
| `scripts/plan-run.sh` | 入口：`plan-run.sh [--check\|--recover] <需求目錄>` |
| `scripts/plan-dispatch.py` | 讀工單、分波次、建鎖、複製腳本副本、派給 `plan-group.py` |
| `scripts/plan-group.py` | 同倉一組工單的施工、送驗、返工與封存 |
| `scripts/ticket-run.sh` | 單張工單的施工／驗收提示詞與 `omp` 呼叫 |
| `scripts/ticket-quality.py` | 工單預檢與審查結構檢查 |
| `scripts/ticket_seal.py` | 通過封存與版本核對 |
| `scripts/omp-stage.py`、`dispatch_usage.py` | 會話用量統計與帳本 |
| `scripts/plan-watch.py`、`item-watch.py`、`orca-report.sh` | Orca 巡查排程與回報原對話 |
| `scripts/routing.json` | 分級對應的施工、驗收模型與抽查設定 |
| `scripts/dispatch-lab/` | 隔離回歸：假 HOME、替身 `omp`，場景 `s1.sh`–`s11.sh` 與 `gate.py` |

## 安裝與接入

這是 Orca 生態的第三方派工框架。Orca 負責 Bot 和排程，OMP 跑模型，本專案負責派工、驗收與封存。派工以脫離對話的背景程序執行。安裝器不下載模型、不安裝其他外掛、不會重設帳號。請使用一般使用者帳號，勿用 sudo。

先備妥 Python 3.10 以上、Git、Bash、jq、OMP 和 Orca CLI。用 `omp config get modelRoles --json` 核對已設定 task、taskHigh、plan、slow、advisor。不同機器需自行設定倉庫、技術棧 Skills、測試裝置及模型權限。本專案不附私人 Bot、帳號或專案設定。

```bash
git clone https://github.com/20156284/orca-omp-dispatch.git
cd orca-omp-dispatch
./dispatch install --dry-run
./dispatch install
./dispatch status
~/.omp/agent/scripts/plan-run.sh --version
```

接入現有 Bot 時，用 `ls ~/.orca/bots` 找到目錄名，執行 `./dispatch update --bot my-bot`。可重複給多個 `--bot`，首次安裝也可直接指定。只連結 yitiaolong Skill，不替你改寫 Bot 身份或記憶。請在 Bot 的工作規則中指定程式需求使用這個 Skill。已開啟的長對話可能保留歷史文字，實際安裝版本以入口輸出為準。

### 更新、換版與修復

```bash
git pull --ff-only
./dispatch update --dry-run
./dispatch update
./dispatch status
```

- 換成指定 Git 版本時，先在乾淨的倉庫執行 `git switch --detach <已檢查的提交或標籤>`，再執行該版的 `./dispatch update`。回主線用 `git switch main`。僅限含安裝器且相容的版本。
- `./dispatch rollback` 還原前一次更新的受管程式和 Bot 連結，須保留上一份備份。`./dispatch reinstall` 依本機清單重裝同版，適用遺失檔案。遇到未登記的修改先停止，核對差異後再處理。
- `status` 列出公開來源指紋、實際安裝指紋、Bot 數、背景程序及本機偏差。它不表示每張單都已交付。更新會鎖定新入口，已送出或排隊中的批次繼續用自己的副本。一般批次停止後，下次正式派工在持鎖且核對原副本後才換版。保留工單、封存、證據及該批原有的路由決定。預檢和查看版本不會換版。不要手動刪除副本或鎖。
- 從手動部署接管，先備份並核對現有檔案。相同來源可用 `./dispatch install --adopt --dry-run`。已有私有修改時加 `--baseline /path/to/trusted-old-checkout` 指向改動前的來源。確認後移除 `--dry-run`。安裝器做三方合併，有衝突就停止。只接管清單列出的腳本、Skill 及直接連到該 Skill 的 Bot，私有相依項需自行保存。

### 卸載與還原

```bash
./dispatch uninstall --dry-run
./dispatch uninstall
```

有活動派工或啟用中的相關巡查時會拒絕卸載。先等工作完成，在 Orca 核對並停用不再需要的相關排程。需要清掉停用的框架巡查時，將第二行換成 `./dispatch uninstall --remove-disabled`。這會逐條備份後刪除匹配的排程及其執行歷史。備份僅供查閱，無法把歷史寫回 Orca。可先加 `--dry-run` 查數量。

卸載只移除清單內檔案、受管連結和已退出的專屬 launchd 項目。手動加在 Bot 裡的指示、原始碼倉庫、工單、證據、用量帳本、訂閱、聊天和其他工具保留。若自行在 Bot 規則中指定了派工入口，永久移除時也請移除該指示。無須清空 Orca 或 OMP。

本機清單在 `~/.omp/orca-dispatch.json`，備份在 `~/.omp/backup/dispatch-*/`。這些可能含私人規則，勿上傳。卸載後可用 `./dispatch install --restore /完整路徑/previous.json` 在同一台機器還原受管程式和連結，只接受自己可信的備份。

## 使用

工作區預設在 `~/project/<工作區>/`。替換下方路徑後再執行。

```bash
plan="$HOME/project/工作區/_tickets/需求-名稱"
~/.omp/agent/scripts/plan-run.sh --check "$plan"
~/.omp/agent/scripts/plan-run.sh "$plan"
```

工單格式（`工單-<n>-<名稱>.md`）：

```markdown
# 首頁按鈕文案
- 倉：`/絕對路徑/到/倉`
- 分級：一般
- 改的文件：
  - `lib/home/home_page.dart`

## 原始需求
……

## 驗收點
1. ……
2. ……
```

分級只用「一般」或「高風險」（支付、權限、資料一致性，或會拿掉線上既有行為）；只驗不改的單加「- 類型：驗證」。新單數不出 `## 驗收點` 下的編號條目會被拒派；某點只在特定條件下才驗，就在該點寫「（不適用條件：…）」。

審查員的結論格式（腳本只查結構）：

```markdown
过
- 驗收點 1｜通過｜/完整路徑/證據/截圖.png
- 驗收點 2｜不適用｜工單寫明的條件不成立
```

首行四選一：过、打回、阻塞、需改工单。打回時另寫一行「打回類型：介面」或「打回類型：邏輯」，邏輯問題的返工才升級模型。結構不合時自動補驗一次，再不合就停下；驗證單被打回直接停，不自動重驗；第三次打回停下。

## 回歸測試

回歸用替身 `omp`，不呼叫真模型；`s*.sh` 經 `lib.sh` 自帶假 HOME，`gate.py` 要自己指定：

```bash
cd scripts
python3 -B -m py_compile *.py && bash -n ticket-run.sh plan-run.sh
LAB_SRC=/path/to/any/small/git/repo bash dispatch-lab/s1.sh
HOME=$(mktemp -d) python3 -B dispatch-lab/gate.py
```

`LAB_SRC` 指向任一本機小型 git 倉，回歸會 clone 一份當測試倉，只改副本。

## 授權

[Apache License 2.0](LICENSE)
