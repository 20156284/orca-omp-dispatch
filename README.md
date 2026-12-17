# Orca Dispatch

讓多位 [OMP](https://github.com/can1357/oh-my-pi) 代理並行處理多個專案。從 [Orca](https://github.com/stablyai/orca) 交辦需求，依工作範圍拆單，逐單驗收，再把進度、阻塞原因和結果帶回原對話。

[架構圖](#多專案並行架構) · [工單依賴](#哪些工作可以並行) · [進度排查](#如何判斷工單進度) · [安裝](#安裝與接入) · [工單範例](#使用) · [離線手冊](docs/operations.html)

## 多專案並行架構

[![Orca 分派工單，OMP 代理在各自的工作目錄執行並獨立驗收。每個影子倉把成果寫回對應原倉，進度回到原對話。](docs/architecture.svg)](docs/architecture.svg)

圖中的兩個專案遵循相同流程。每個原倉對應一個本機影子倉，工單各有獨立工作目錄。修改通過驗收後，先合併到影子倉，再寫回所屬原倉。圖中的代理數量僅供示意。

**查看大圖**　點上圖開啟[向量原圖](docs/architecture.svg)。如需放大、離線查閱或列印換機清單，從[操作手冊](docs/operations.html)的檔案頁下載原始檔，再用瀏覽器開啟。HTML 已內嵌架構圖，可單獨保存。

## 哪些工作可以並行

拆單前先核對目前的程式、最近的驗收證據和未結事項。舊清單只能提示要查哪裡，已驗證且仍有效的成果可以沿用。每張施工單交給一名施工員。要增加並行度，先找出可以獨立交付、獨立驗收的成果。一起才有意義的小改動保留在同一張單裡。

以「按月匯出報表」為例，約定欄位格式後，月份篩選和測試樣本可以同時準備。整合驗收需要兩者的結果。

```mermaid
flowchart LR
    S["確認欄位格式"] --> A["A · 實作月份篩選"]
    S --> B["B · 準備跨月與空月份樣本"]
    A --> C["C · 核對報表內容與檔名"]
    B --> C
```

- **獨立工單**　只要沒有寫入衝突或前置依賴，就能在資源允許時並行、各自送驗。
- **相依工單**　兩張單要修改同一檔案，或後一張需要前一張的輸出時，安排先後順序。其他工單可繼續執行。
- **只驗證的工單**　直接檢查既有成果，跳過實作與寫回。

在 A、B 填 `- 前置工單：無`，在 C 填 `- 前置工單：1、2`（假設 A、B 的單號為 1、2）。C 只等這兩項成果，其他較慢的工單不影響它。重疊寫入仍會依序執行。

## 如何判斷工單進度

使用影子倉派工時，在專案根目錄執行以下命令，可列出每張工單的最後一筆事件。需要追查等待時間或執行細節時，再看需求目錄中的 `事件.jsonl` 和 `line.run.log`。

```bash
python3 -B scripts/line.py status "/path/to/workspace/_tickets/需求-月份匯出"
```

| 看到的事件 | 代表什麼 | 下一步 |
|---|---|---|
| `waiting` | 工單在等前置成果、檔案或資源 | 查看等待對象。仍有工作可做時，整體事項維持進行中。 |
| `started`、`stage` | 工單已開始或進入執行階段 | 核對最近的輸出及執行程序。 |
| `superseded` | 工單在執行中被修改，本階段結論失效 | 查看重新排程後的 `stage` 與工單雜湊，確認新範圍已生效。 |
| `stopped` | 這張單本輪停止 | 核對原因和接手者。可獨立進行的工單繼續執行。 |
| `verified` | 只驗證的工單已通過 | 查看驗收證據，無須等待寫回。 |
| `passed`、`merged` | 修改已通過驗收或合併到影子主線 | 接著查寫回結果。 |
| `held` | 原倉有尚待處理的變更 | 先核對雙方差異，保留人工修改。 |
| `applied` | 已寫回原倉工作目錄 | 確認交付範圍。提交、推送及發布各依授權辦理。 |

## 專案接入

派工、進度回報和獨立審查可以跨專案使用。建置方式、工具及驗收命令依專案設定。

**工作區範圍**　首次安裝時，`scripts/routing.json` 的 `"line": ["."]` 涵蓋 `~/project/` 下的倉庫。更新保留本機既有的工作區設定。每條需求的倉庫要使用相同的派工流程。接入後先用一張測試單核對工作目錄、驗收結果和寫回位置。

**工具選擇**　腳本讀取專案的依賴宣告，按工單階段選用工具。例如 Flutter 可用 Dart MCP，Vue 或 React 可用瀏覽器工具。辨識不出技術棧時走通用流程，無須掛載前端工具。把專案實際需要的檢查列入驗收點，保留可核實的結果。

## 程式目錄

[代理操作規則](docs/SKILL.md) · [獨立架構圖頁面](docs/design.html)

| 路徑 | 內容 |
|---|---|
| `scripts/plan-run.sh` | `plan-run.sh [--check\|--recover] <需求目錄>` |
| `scripts/plan-dispatch.py` | 讀取工單、核對目標倉庫和派工範圍 |
| `scripts/ticket_spec.py` | 統一解析工單、目標分支、檔案範圍、前置關係與裝置要求，讓各階段依同一份條件執行 |
| `scripts/project_checks.py` | 辨識技術棧，核對版本欄位和直接依賴，判斷合併後需要重驗的範圍 |
| `scripts/ticket-run.sh` | 單張工單的施工／驗收提示詞與 `omp` 呼叫 |
| `scripts/ticket-quality.py` | 讀取含續行和子項的驗收點，核對明訂的命令結果、日誌和目視證據 |
| `scripts/ticket_seal.py` | 通過封存與版本核對 |
| `scripts/omp-stage.py`、`dispatch_usage.py` | 會話用量統計與帳本 |
| `scripts/plan-watch.py`、`item-watch.py`、`orca-report.sh` | Orca 巡查排程與回報原對話 |
| `scripts/routing.json` | 分級對應的施工、驗收模型與抽查設定 |
| `scripts/line.py`、`scripts/line.json` | 依賴、槽位上限、工單事件與續跑 |
| `scripts/shadow.py` | 影子倉、獨立工作樹、衝突保護及寫回 |
| `scripts/mobile-check/` | 選用的行動介面驗收整合，僅適用於有相應測試環境的工單 |
| `scripts/dispatch-lab/` | 隔離回歸、並行測試與預檢測試 |

## 安裝與接入

這是 Orca 生態的第三方派工框架。Orca 負責 Bot 和排程，OMP 跑模型，本專案負責派工、驗收與寫回。派工以脫離對話的背景程序執行。安裝器不下載模型、不安裝其他外掛、不會重設帳號。請使用一般使用者帳號，勿用 sudo。

先備妥 Python 3.10 以上、Git、Bash、jq、OMP 和 Orca CLI。用 `omp config get modelRoles --json` 核對已設定 task、taskHigh、plan、slow、advisor。依專案準備程式庫、所需技能、測試環境與模型權限。本專案不附私人 Bot、帳號或專案設定。

```bash
# 在已取得的專案根目錄執行
./dispatch install --dry-run
./dispatch install
./dispatch status
~/.omp/agent/scripts/plan-run.sh --version
```

接入現有 Bot 時，用 `ls ~/.orca/bots` 找到目錄名，執行 `./dispatch update --bot my-bot`。可重複給多個 `--bot`，首次安裝也可直接指定。只連結派工 Skill，不替你改寫 Bot 身份或記憶。請在 Bot 的工作規則中指定程式需求使用這個 Skill。已開啟的長對話可能保留歷史文字，實際安裝版本以入口輸出為準。

### 更新與修復

```bash
git pull --ff-only
./dispatch update --dry-run
./dispatch update
./dispatch status
```

- `./dispatch rollback` 還原前一次更新的受管程式和 Bot 連結，須保留上一份備份。`./dispatch reinstall` 依本機清單重裝同版，適用遺失檔案。遇到未登記的修改先停止，核對差異後再處理。
- `./dispatch status` 顯示安裝範圍與差異。核對任務進度時，按需求查 `事件.jsonl`、`line.run.log` 和實際工作樹。
- 私有修改和新版來源改到同一段時，`./dispatch update` 會停下並指出是哪個檔。確認那份私有修改不再需要後，用 `./dispatch update --drop-private scripts/<檔名>` 改採新版來源，其餘私有修改照常保留。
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

下列範例使用一個測試倉庫。將需求目錄與工單中的倉庫路徑換成實際位置，確認預檢結果後再派工。

```bash
plan="$HOME/project/example/_tickets/需求-月份匯出"
~/.omp/agent/scripts/plan-run.sh --check "$plan"
~/.omp/agent/scripts/plan-run.sh "$plan"
```

以下是 `工單-<n>-<名稱>.md` 的格式範例。

```markdown
# 報表按月匯出
- 倉：`/絕對路徑/到/倉`
- 分級：一般
- 前置工單：無
- 改的文件：
  - `src/export.js`

## 原始需求
支援按月匯出，保留既有檔名規則。

## 驗收點
1. 匯出跨月樣本時，結果只含選定月份的資料，檔名格式不變。
2. 選定月份沒有資料時，輸出保留欄名，沒有資料列。
```

只有指定分支的需求才加 `` - 目標分支：`feature/example` ``。腳本核對原倉的當前分支，遇到不符時保留成果並停下，不會自動切換分支。

分級只用「一般」或「高風險」（支付、權限、資料一致性，或會拿掉線上既有行為）。只驗不改的單加「- 類型：驗證」。新單須在 `## 驗收點` 下逐條編號。每點的續行和縮排子項歸入原編號。有條件的驗收點寫明「（不適用條件：…）」。

審查員逐點寫出實際結果並引用可核對的證據。以下路徑為示意。

```markdown
过
- 驗收點 1｜通過｜輸出只含選定月份且檔名符合原規則，見 證據/跨月測試.txt
- 驗收點 2｜通過｜空月份輸出只有欄名，見 證據/空月份.csv
```

審查首行使用「过」「打回」「阻塞」或「需改工单」。未通過時寫明原因及下一步。驗證單發現缺陷時記錄重現條件，另行安排修改。

### 缺件和續跑

外部工具或設計來源只有負責 Bot 能存取時，由已獲授權的 Bot 先準備原件，工單只列來源和交付位置。若施工時才發現缺件，工人在回執開頭寫明交接。

```text
施工交付：阻塞
- 接手：負責人｜缺少報表欄位原表，請將原件交到 證據/工單-1-月份匯出/欄位.csv
```

負責 Bot 依授權補齊資料，再在原需求接續。需要使用者決定或外部條件時，接手者改填「使用者」或「外部」。調整工作範圍時，一次同步重寫原單的檔案清單和驗收點，移除互斥要求。影子倉派工器偵測到工單內容改變時會停止該單舊會話，再按新內容排程。工單原有未交付的修改留在影子倉供核對。外部操作無法自動撤回，接續前先核實結果。即使所有工單已停下，仍可把同需求的新單放入原目錄。續跑會核對原成果和證據，只補缺口。

## 回歸測試

回歸測試使用替身 `omp`。`s*.sh` 透過 `lib.sh` 準備獨立的 HOME，執行 `gate.py` 時則需自行指定。

```bash
cd scripts
python3 -B -m py_compile *.py && bash -n ticket-run.sh plan-run.sh
LAB_SRC=/path/to/any/small/git/repo bash dispatch-lab/s1.sh
HOME=$(mktemp -d) python3 -B dispatch-lab/gate.py
```

`LAB_SRC` 指向任一本機小型 git 倉，回歸會 clone 一份當測試倉，只改副本。

## 維護文件

- 首頁文字、工單依賴圖和操作摘要在 `README.md` 更新。
- 架構圖以 `docs/architecture.svg` 為準，首頁與 `docs/design.html` 共用這個檔案。
- 更新架構圖時，同步替換 `docs/operations.html` 內標有 `class="dispatch-diagram"` 的整個 SVG 區塊，保留其他圖示。單獨開啟手冊，檢查放大、列印及清單功能。

## 授權

[Apache License 2.0](LICENSE)
