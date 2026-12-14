# orca-omp-dispatch

Orca × OMP 多專案並行派工腳本：把一個改代碼的需求拆成工單，交給 [OMP](https://github.com/can1357/oh-my-pi) 代理並行施工，再由另開會話的審查員逐點驗收，通過即封存。

> **English summary** — Shell/Python scripts that turn a code-change request into tickets, dispatch them to OMP coding agents in parallel (conflicting files run in order, independent modules in parallel), have an independent reviewer session verify every numbered acceptance point with evidence, and seal each passing ticket to the exact version that was reviewed. Built for an [Orca](https://github.com/stablyai/orca)-managed multi-repo setup; tickets and prompts are in Chinese.

## 設計重點

- 準確優先：通過只認獨立驗收加可核對的證據，施工方說做完不算數。
- 逐點驗收：審查首行四選一（过、打回、阻塞、需改工单），每個驗收點一行「驗收點 n｜通過／不適用｜證據」，腳本只查結構、不猜用詞。
- 封存綁版本：工單、回執、改動檔、審查任一有變，封存失效、整張重驗。
- 同倉調度：同檔衝突的單依序寫，獨立的單並行；同倉每次只跑一批驗收。
- 可續跑：每批派工把腳本複製進需求目錄 `.腳本/`，中斷後用同一版續跑；`--recover` 只在確認沒有程序在跑時清鎖。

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

## 需求

- macOS 或 Linux，`bash`、`python3`、`git`、`jq`
- [OMP](https://github.com/can1357/oh-my-pi) 命令列，並在其設定裡定義 `routing.json` 用到的模型角色
- 用 Orca 巡查與回報時需要 [Orca](https://github.com/stablyai/orca) CLI；只在終端派工可不裝

腳本預設安裝在 `~/.omp/agent/scripts/`，工作區放在 `~/project/<工作區>/`，需求目錄在 `<工作區>/_tickets/需求-<名稱>/`。

## 使用

```bash
cp -R scripts/. ~/.omp/agent/scripts/
~/.omp/agent/scripts/plan-run.sh --check ~/project/<工作區>/_tickets/需求-<名稱>   # 只預檢
~/.omp/agent/scripts/plan-run.sh ~/project/<工作區>/_tickets/需求-<名稱>           # 派工或續跑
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
