# PCIe Transaction Layer IP — 架構設計書 (Stage 1)

| 項目 | 內容 |
|---|---|
| 頂層模組 | `pcie_tl_top` (`rtl/pcie_tl_top.sv`) |
| 定位 | PCI Express Endpoint、單一 Function、僅 VC0、32-bit (每拍 1 DW) streaming datapath 的 Transaction Layer |
| 範圍 | 只有 Transaction Layer。PHY / Data Link Layer 不在本 IP 內，Link 側以 valid/ready TLP stream 加上 Flow Control credit 訊號取代 |
| 驗證 | UVM (`tb/uvm`)，目標模擬器 Synopsys VCS |
| 文件依據 | 本文件所有 port、暫存器、FSM 皆由 `rtl/*.sv` 原始碼逆向整理；規格面以 PCI Express Base Specification (Transaction Layer 章節) 為準 |

> 行號標示慣例：`檔名:行號`，皆為各檔案自身的行號。

---

## 1. 功能清單與非目標

### 1.1 已實作功能

| 類別 | 功能 | 實作位置 |
|---|---|---|
| Completer | 接收 MWr (3DW/4DW header) 寫入 BAR0 target port | `pcie_tl_rx.sv` |
| Completer | 接收 MRd，向 target port 讀資料並回 CplD，依 MPS 對齊邊界分割 | `pcie_tl_completer.sv` |
| Completer | CfgRd0 / CfgWr0 存取 Type 0 Configuration Space，回 CplD / Cpl | `pcie_tl_completer.sv`, `pcie_tl_cfg_space.sv` |
| Completer | 不支援的 Non-Posted (IO、MRdLk、Cfg Type 1、BAR miss 的 MRd、Function≠0 的 Cfg) 回 Cpl UR | `pcie_tl_rx.sv`, `pcie_tl_completer.sv` |
| Completer | Bus / Device Number 於每次成功的 CfgWr0 擷取，作為 Completer ID / Requester ID | `pcie_tl_cfg_space.sv:148-151` |
| Requester | 應用端發出 MWr / MRd (32/64-bit 位址，自動選 3DW/4DW header) | `pcie_tl_requester.sv`, `pcie_tl_tx.sv` |
| Requester | 5-bit Tag 配置 (32 筆 outstanding)，Completion 比對與 Tag 釋放 | `pcie_tl_requester.sv`, `pcie_tl_rx.sv` |
| Requester | Completion 緩衝預留 (因 Endpoint 宣告無限 Completion credit) | `pcie_tl_requester.sv:117-128` |
| Flow Control | RX 端宣告 P / NP credit (CREDITS_ALLOCATED 累加)，Completion credit 為無限 | `pcie_tl_rx.sv:684-715` |
| Flow Control | TX 端依對方 CREDIT_LIMIT 做 gating (規格的 modulo 公式) | `pcie_tl_pkg.sv:162-174`, `pcie_tl_tx.sv:122-126` |
| Ordering | TX 仲裁：NP 不越過任何待送的 Posted (Posted 被 credit 擋住時也一樣)；Cpl 只等比它早進佇列的 Posted (`cpl_p_ahead`)，可越過之後才進來的 Posted，避免持續的 MWr 讓 Completion 餓死；Cpl 優先於 NP；Cpl 被 credit 擋住時 Posted 可先送，沒有待送的 Posted 時 NP 也可先送 | `pcie_tl_tx.sv:142-155` |
| 錯誤處理 | Store-and-forward RX：整包收完並核對長度後才解析，Malformed TLP 不產生副作用 | `pcie_tl_rx.sv:109-153, 512` |
| 錯誤處理 | Malformed / UR / Unexpected Completion 事件脈衝；Device Status、Status 暫存器紀錄 | `pcie_tl_rx.sv:720-722`, `pcie_tl_cfg_space.sv:135-146` |
| Config | Type 0 header + PCI Express Capability (0x40)，BAR0 為 32-bit non-prefetchable memory | `pcie_tl_cfg_space.sv` |

### 1.2 明確的非目標 (Non-goals)

下表列出不在第一版範圍的 PCIe 功能，並標明目前 RTL 的實際狀態。「RTL 缺少」代表完全沒有對應邏輯。

| 功能 | 目前 RTL 狀態 | 備註 |
|---|---|---|
| PHY、Data Link Layer (LCRC、ACK/NAK、DLLP、LTSSM) | RTL 缺少 | 由 `link_up`、`rx_*` / `tx_*`、`fc_*` 介面抽象化 |
| ECRC 產生 | RTL 缺少，TX 的 TD 永遠為 0 | `pcie_tl_tx.sv:88, 106` |
| ECRC 檢查 | RTL 缺少，RX 只依 TD 多收 1 DW 後丟棄 | 有一個相關 bug，見 G-01 |
| VC1 以上、TC/VC mapping | RTL 缺少，TC 只被原樣複製到 Completion | |
| Extended Tag (8-bit)、Phantom Function、10-bit Tag | RTL 缺少，Tag 固定 5-bit | Device Control bit 8 為 RO 0 |
| MSI / MSI-X / INTx (含 Assert_INTx Message) | RTL 缺少，Interrupt Pin = 0 | |
| AER (Advanced Error Reporting) | RTL 缺少，Extended Config Space 全讀 0 | |
| ERR_COR / ERR_NONFATAL / ERR_FATAL Message 發送 | RTL 缺少，TX 沒有 Message 來源 | 見 G-05 |
| Completion Timeout | 已實作 | Range A (50 us - 10 ms) 加預設值，可關閉；見 9.5 |
| Poisoned TLP (EP bit) 處理與產生 | RTL 缺少，EP bit 未解碼 | 見 G-03 |
| Power Management Capability、PM Message、ASPM | RTL 缺少 | 見 G-12 |
| Message 接收處理 (Set_Slot_Power_Limit、Vendor Defined 等) | 一律靜默丟棄 | 見 G-11 |
| Locked Transaction、I/O Space、Expansion ROM、多個 BAR、64-bit BAR | RTL 缺少，收到一律 UR | |
| AtomicOp、DMWr、TLP Prefix | RTL 缺少，收到視為 Malformed | 見 G-16 |
| TPH、IDO | RTL 不使用。收到 TH = 1 或 Attr[2] (IDO) = 1 的 TLP 照一般 TLP 處理，不報錯；IDO 會複製到 Cpl | 見 5.2 |
| LTR、OBFF、ARI、SR-IOV | RTL 缺少。LTR / OBFF 的 Message 收到會被丟棄 | 見 G-11 |
| Completer Abort (CA) / CRS 回應 | RTL 缺少，target port 沒有錯誤輸入 | 見 G-22 |
| Max_Read_Request_Size 限制 | Device Control 欄位可讀寫，但沒有任何邏輯使用 | 見 G-06 |
| DL_Down 時重置 Configuration Space | RTL 缺少 | 見 G-04 |
| CDC | 不需要，全設計單一時脈 `clk` | |

---

## 2. 方塊圖

![pcie_tl_top 方塊圖](img/architecture_block.svg)

圖看不清楚的話，點圖片會在新分頁開原尺寸。它是 SVG 向量圖，用瀏覽器放大（Ctrl + 滾輪）也不會糊。

看圖的方式：黃色是 Link 側，灰色框裡是 `pcie_tl_top` 的 5 個子模組，綠色是使用這顆 IP 的應用端。實線箭頭是資料或請求，紫色虛線是 cfg_space 送出去的控制訊號，雙箭頭表示雙向（讀寫）。線交叉的地方，直線會斷開一小段，表示兩條線沒有相連。

<details>
<summary>原本的 Mermaid 原始碼（同樣的連線，給想自己改圖的人）</summary>

```mermaid
flowchart LR
  subgraph LINK["Link 側 (DLL 抽象)"]
    RXS["rx_* stream"]
    TXS["tx_* stream"]
    FCL["fc_*_limit / fc_inf"]
    FCA["fc_*_alloc"]
  end

  subgraph TOP["pcie_tl_top"]
    RX["pcie_tl_rx<br/>RX FIFO + 長度 FIFO<br/>parser / router<br/>credit 宣告"]
    CPLR["pcie_tl_completer<br/>Cfg / MRd 服務<br/>CplD 分割"]
    CFG["pcie_tl_cfg_space<br/>Type 0 + PCIe Cap"]
    REQ["pcie_tl_requester<br/>P / NP 佇列<br/>Tag 表、Cpl 預留"]
    TX["pcie_tl_tx<br/>仲裁、FC gating<br/>header 產生"]
  end

  subgraph APP["應用側"]
    TGTW["tgt_wr_* (BAR0 寫)"]
    TGTR["tgt_rd_* / tgt_rdata* (BAR0 讀)"]
    AREQ["req_* / wd_* (發出請求)"]
    ACPL["cpl_* (收 Completion)"]
  end

  RXS --> RX
  RX -->|MWr| TGTW
  RX -->|np_req| CPLR
  RX -->|Cpl / CplD| ACPL
  RX -->|tag_free| REQ
  REQ -->|tag_outstanding| RX
  CPLR <-->|cfg rd/wr| CFG
  CPLR <--> TGTR
  CPLR -->|cpl_desc + data| TX
  CPLR -->|np_rel 釋放 NP credit| RX
  AREQ --> REQ
  REQ -->|P: hdr + payload| TX
  REQ -->|NP: MRd| TX
  TX --> TXS
  FCL --> TX
  RX --> FCA
  CFG -->|mem_en, bar0, mps, completer_id| RX
  CFG -->|bus_master_en| REQ
  CFG -->|completer_id| TX
  RX -->|err_ur, err_malformed, UR/CA cpl 事件| CFG
```

</details>

子模組一覽：

| 模組 | 檔案 | 職責 |
|---|---|---|
| `pcie_tl_pkg` | `rtl/pcie_tl_pkg.sv` | Fmt/Type 編碼、內部 struct (`np_req_t`, `cpl_desc_t`, `mem_req_t`)、Byte Count / credit / MPS 輔助函式 |
| `pcie_tl_rx` | `rtl/pcie_tl_rx.sv` | RX 緩衝、解析、路由、錯誤偵測、credit 宣告 |
| `pcie_tl_completer` | `rtl/pcie_tl_completer.sv` | 處理 Non-Posted 請求並產生 Completion 描述 |
| `pcie_tl_cfg_space` | `rtl/pcie_tl_cfg_space.sv` | Configuration Space 暫存器 |
| `pcie_tl_requester` | `rtl/pcie_tl_requester.sv` | 應用端請求佇列、Tag 管理、Completion 緩衝預留 |
| `pcie_tl_tx` | `rtl/pcie_tl_tx.sv` | 仲裁、Flow Control gating、TLP 序列化 |
| `pcie_tl_fifo` | `rtl/pcie_tl_fifo.sv` | 同步 FIFO (first-word-fall-through，`clr` 同步清空) |

---

## 3. 各交易型別的資料流

### 3.1 Inbound MWr (RC 寫 BAR0)

1. `rx_*` 每拍寫入 RX FIFO (`{sop, eop, data}` 共 34 bit)，`eop` 時把實際 DW 數寫入長度 FIFO (`pcie_tl_rx.sv:129-153`)。
2. Parser 在 `S_IDLE` 等到長度 FIFO 非空才開始 (整包已到齊)，`S_HDR` 收齊 3 或 4 DW header。
3. `S_DECIDE` 檢查：實際長度 = header DW + Length + TD；Length ≤ MPS；BAR0 hit。
4. Hit 則進 `S_MWR`，每拍輸出 `tgt_wr_addr / data / be`，位址為 BAR 內 offset (已遮罩)，首拍用 First BE、末拍用 Last BE、中間 `4'hF`。Length = 1 時末拍也用 First BE。
5. 未 hit (含 MSE=0、64-bit 位址) 為 Posted UR：`err_ur` 脈衝、封包丟棄、不回 Completion。
6. 封包結束時 `fc_ph_alloc += 1`、`fc_pd_alloc += ceil(Length/4)`。

### 3.2 Inbound MRd (RC 讀 BAR0)

1. Parser 於 `S_DECIDE` 組出 `np_req_t`，經 `S_NP_PUSH` 交給 completer (`np_valid/np_ready`)。
2. Completer `C_IDLE` 收下後算出 Byte Count，`C_CHUNK` 決定本次 CplD 的 DW 數 = min(剩餘 DW, 到下一個 MPS 對齊邊界的 DW 數)。
3. `C_FETCH` 發出 `chunk` 次 `tgt_rd_valid`，並依序接收同樣數量的 `tgt_rdata_valid`，資料存入 completion buffer。
4. `C_SEND` 把 `cpl_desc_t` 交給 TX，TX 送出 CplD。未送完則回 `C_CHUNK`。
5. Byte Count：第一包為整個請求的總 byte 數 (4096 編碼為 0)，之後每包遞減；Lower Address：第一包為 `{addr[6:2], First BE 起始 offset}`，之後為 `{cur_addr[6:2], 2'b00}`。
6. NP credit (`fc_nph_alloc += 1`) 在 completer 取走請求的那一拍釋放。

### 3.3 Inbound CfgRd0

1. Parser 檢查 Length = 1、TC = 0 (否則 Malformed)，Function Number 必須等於 0 (否則 UR)。
2. Completer 取走請求的同一拍，以 `cfg_reg` (10-bit DW index) 組合讀出資料並寫入 completion buffer。
3. 回 CplD：Length = 1、Byte Count = 4、Lower Address = 0、Status = SC。

### 3.4 Inbound CfgWr0

1. Parser 於 `S_NP_DATA` 擷取 1 DW 資料 (`np_q.wdata`)。
2. Completer 取走請求的同一拍產生 `cfg_wr_en`，Byte Enable 來自 First BE，同時擷取 Bus / Device Number。
3. 回 Cpl (無資料)：Byte Count = 4、Status = SC。該 Completion 的 Completer ID 仍是擷取前的舊值 (見 G-21)。
4. NP credit：`fc_nph_alloc += 1`、`fc_npd_alloc += 1`。

### 3.5 Inbound 不支援或錯誤的 TLP

| 收到的 TLP | 判定 | 行為 |
|---|---|---|
| MRd 未命中 BAR0 / MSE=0 / 位址高 32 bit 非 0 | UR | Cpl UR (Byte Count、Lower Address 依請求計算)，`err_ur` |
| IORd / IOWr、MRdLk、CfgRd1 / CfgWr1 | UR | Cpl UR (Byte Count = 4)，`err_ur` |
| CfgRd0 / CfgWr0 且 Function ≠ 0 | UR | Cpl UR，不寫暫存器、不擷取 Bus/Dev |
| MWr 未命中 BAR0 | Posted UR | 丟棄，`err_ur`，無 Completion |
| Msg / MsgD (Type `10rrr`) | 丟棄 | 無任何事件，歸還 P credit |
| 保留的 Fmt/Type、Fmt[2]=1 (TLP Prefix)、4DW 的 Cfg/IO/Cpl | Malformed | 丟棄，`err_malformed` |
| 長度不符、MWr/CplD 超過 MPS、Cfg 的 Length≠1 或 TC≠0 | Malformed | 丟棄，`err_malformed` |
| 1-DW 封包、header 被截斷、第一拍沒有 SOP | Malformed | 丟棄，`err_malformed` |
| Cpl / CplD 找不到對應請求 | Unexpected Completion | 丟棄，`err_unexp_cpl` |
| EP=1 的 MWr (BAR0 命中) / CfgWr0 / CplD | Poisoned TLP Received | 見 9.4，`err_poisoned` |

### 3.6 Outbound MWr (應用端寫 Host)

1. `req_valid/req_ready` (`req_wr=1`) 把 header 推入 P header FIFO (深度 4)；`wd_*` 把 payload 推入 P data FIFO。
2. `wd_last` 讓 `p_pkt_cnt` 加 1，表示有一筆完整 payload，此時 `p_valid` 才成立。
3. Header 一進佇列 `p_pending` 即成立，TX 仲裁因此擋下所有 Cpl 與 NP。
4. TX 確認 PH / PD credit 足夠後送出，位址高 32 bit 非 0 時用 4DW header。
5. Requester ID = `{bus, dev, 3'b000}`，Tag = 0，TC / Attr / TD / EP 全為 0。

### 3.7 Outbound MRd (應用端讀 Host)

1. `req_valid/req_ready` (`req_wr=0`) 成立條件：NP FIFO 未滿、有空 Tag、Completion 預留額度足夠、`link_up`、Bus Master Enable = 1。
2. 握手當拍 `req_tag` 輸出配置的 Tag (最小的空 Tag)，Tag 表與預留量同時更新。
3. TX 檢查 NPH credit 後送出 MRd。
4. Host 回的 CplD 由 RX 比對 Requester ID、Tag[7:5] = 0、Tag 為 outstanding，通過後進 `S_CPL_DATA`，payload 逐拍送到 `cpl_*`。
5. 最後一包的判定：無資料的 Cpl、Status ≠ SC、或 `Byte Count + Lower Address[1:0] ≤ Length × 4`。最後一拍 `cpl_last = 1` 並釋放 Tag 與預留量。

### 3.8 Outbound Completion

由 completer 的 `cpl_desc_t` 驅動，一律 3DW header、BCM = 0，TC 與 Attr 從請求複製。佔用 CPLH / CPLD credit。

---

## 4. Port 清單 (`pcie_tl_top`)

所有訊號皆同步於 `clk` 上升緣，設計內沒有其他時脈域。`rst_n` 為非同步 active-low reset。

### 4.1 Parameter

| 名稱 | 型別 | 預設值 | 說明 |
|---|---|---|---|
| `VENDOR_ID` | `logic [15:0]` | `16'hFEED` | Vendor ID (範例值，不是 PCI-SIG 分配的 ID；實際產品要換成自己公司的 Vendor ID) |
| `DEVICE_ID` | `logic [15:0]` | `16'hC0DE` | Device ID |
| `REVISION_ID` | `logic [7:0]` | `8'h01` | Revision ID |
| `CLASS_CODE` | `logic [23:0]` | `24'h058000` | Class Code (Memory controller, other) |
| `BAR0_SIZE_LOG2` | `int` | `12` | BAR0 大小 = 2^N bytes，必須 ≥ 12，否則 `$fatal` |
| `MPS_SUPPORTED` | `logic [2:0]` | `3'd1` | Device Capabilities 的 Max_Payload_Size Supported (0:128B, 1:256B ...) |
| `RX_PH_CREDITS` | `int` | `8` | 宣告的 Posted Header credit 初值 |
| `RX_PD_CREDITS` | `int` | `64` | 宣告的 Posted Data credit 初值 (1 credit = 4 DW) |
| `RX_NPH_CREDITS` | `int` | `8` | 宣告的 Non-Posted Header credit 初值 |
| `RX_NPD_CREDITS` | `int` | `8` | 宣告的 Non-Posted Data credit 初值 |
| `RX_FIFO_DEPTH` | `int` | `2048` | RX 緩衝深度 (DW) |

衍生的 localparam (`pcie_tl_top.sv:124-128`)：

- `CPL_BUF_DEPTH = 32 << MPS_SUPPORTED`，預設 64 DW。
- `CPL_BUDGET = RX_FIFO_DEPTH - 4*(RX_PH_CREDITS + RX_NPH_CREDITS) - 4*(RX_PD_CREDITS + RX_NPD_CREDITS)`，預設 1696 DW；小於 1284 DW (= 1024 DW 讀取的最壞預留量) 時 `$fatal` (R-03 修正後)。

子模組內有未在頂層開放的參數：`pcie_tl_rx.RX_MAX_PKTS = 256`、`pcie_tl_requester.P_HDR_DEPTH = 4`、`NP_DEPTH = 4`、`pcie_tl_cfg_space.SUBSYS_VEN_ID = 16'hFEED`、`SUBSYS_ID = 16'h0001`、`FUNC_NUM = 3'd0`。

### 4.2 Port

| 名稱 | 方向 | 寬度 | 時脈域 | 說明 |
|---|---|---|---|---|
| `clk` | input | 1 | — | 系統時脈 |
| `rst_n` | input | 1 | async | 非同步 active-low reset |
| `link_up` | input | 1 | clk | DL_Up 且 FC 初始化完成。為 0 時清空所有 FIFO、FSM 回 idle、credit 計數器歸初值 |
| `tx_valid` | output | 1 | clk | TX stream valid，TLP 內不會出現 bubble |
| `tx_ready` | input | 1 | clk | TX stream ready |
| `tx_data` | output | 32 | clk | TX 資料，每拍 1 DW |
| `tx_sop` | output | 1 | clk | TLP 第一個 DW |
| `tx_eop` | output | 1 | clk | TLP 最後一個 DW |
| `rx_valid` | input | 1 | clk | RX stream valid |
| `rx_ready` | output | 1 | clk | RX stream ready = `link_up` 且 RX FIFO、長度 FIFO 皆未滿 |
| `rx_data` | input | 32 | clk | RX 資料，每拍 1 DW |
| `rx_sop` | input | 1 | clk | TLP 第一個 DW |
| `rx_eop` | input | 1 | clk | TLP 最後一個 DW |
| `fc_ph_limit` | input | 8 | clk | 對方的 Posted Header CREDIT_LIMIT |
| `fc_pd_limit` | input | 12 | clk | 對方的 Posted Data CREDIT_LIMIT |
| `fc_nph_limit` | input | 8 | clk | 對方的 Non-Posted Header CREDIT_LIMIT |
| `fc_npd_limit` | input | 12 | clk | 對方的 Non-Posted Data CREDIT_LIMIT |
| `fc_cplh_limit` | input | 8 | clk | 對方的 Completion Header CREDIT_LIMIT |
| `fc_cpld_limit` | input | 12 | clk | 對方的 Completion Data CREDIT_LIMIT |
| `fc_inf` | input | 6 | clk | 對方宣告無限 credit 的旗標 `{cpld, cplh, npd, nph, pd, ph}` |
| `fc_ph_cons` | output | 8 | clk | 本端 TX 的 Posted Header CREDITS_CONSUMED |
| `fc_pd_cons` | output | 12 | clk | 本端 TX 的 Posted Data CREDITS_CONSUMED |
| `fc_nph_cons` | output | 8 | clk | 本端 TX 的 Non-Posted Header CREDITS_CONSUMED |
| `fc_npd_cons` | output | 12 | clk | 本端 TX 的 Non-Posted Data CREDITS_CONSUMED (目前永遠為 0，因為只送 MRd) |
| `fc_cplh_cons` | output | 8 | clk | 本端 TX 的 Completion Header CREDITS_CONSUMED |
| `fc_cpld_cons` | output | 12 | clk | 本端 TX 的 Completion Data CREDITS_CONSUMED |
| `fc_ph_alloc` | output | 8 | clk | 本端 RX 宣告的 Posted Header CREDITS_ALLOCATED |
| `fc_pd_alloc` | output | 12 | clk | 本端 RX 宣告的 Posted Data CREDITS_ALLOCATED |
| `fc_nph_alloc` | output | 8 | clk | 本端 RX 宣告的 Non-Posted Header CREDITS_ALLOCATED |
| `fc_npd_alloc` | output | 12 | clk | 本端 RX 宣告的 Non-Posted Data CREDITS_ALLOCATED |
| `req_valid` | input | 1 | clk | 應用端請求 valid |
| `req_ready` | output | 1 | clk | 應用端請求 ready |
| `req_wr` | input | 1 | clk | 1: MWr，0: MRd |
| `req_addr` | input | 64 | clk | Byte 位址，bit[1:0] 被忽略 |
| `req_len` | input | 11 | clk | DW 數，合法範圍 1..1024 |
| `req_first_be` | input | 4 | clk | First DW BE |
| `req_last_be` | input | 4 | clk | Last DW BE，`req_len = 1` 時 RTL 強制送出 0 |
| `req_tag` | output | 5 | clk | MRd 配置到的 Tag，握手當拍有效 |
| `wd_valid` | input | 1 | clk | MWr payload valid |
| `wd_ready` | output | 1 | clk | MWr payload ready = (`link_up` 且 data FIFO 未滿) 或正在丟棄被 link down 清掉的 payload (見 9.3) |
| `wd_data` | input | 32 | clk | MWr payload，little-endian DW |
| `wd_last` | input | 1 | clk | 該筆 MWr 的最後一個 DW |
| `cpl_valid` | output | 1 | clk | 應用端 Completion stream valid |
| `cpl_ready` | input | 1 | clk | 應用端 Completion stream ready |
| `cpl_data` | output | 32 | clk | Completion payload；無資料的 Cpl 為 0 |
| `cpl_sop` | output | 1 | clk | 一個 Completion TLP 的第一拍 |
| `cpl_eop` | output | 1 | clk | 一個 Completion TLP 的最後一拍 |
| `cpl_last` | output | 1 | clk | 該請求的最後一個 Completion 的最後一拍，同時釋放 Tag |
| `cpl_tag` | output | 5 | clk | 對應的 Tag |
| `cpl_status` | output | 3 | clk | Completion Status |
| `cpl_byte_count` | output | 13 | clk | Byte Count (欄位 0 已解碼為 4096) |
| `cpl_lower_addr` | output | 7 | clk | Lower Address |
| `cpl_poisoned` | output | 1 | clk | 這筆 Completion 帶 EP=1：資料照送，但不可信任 (與 `cpl_*` 同拍有效) |
| `cto_valid` | output | 1 | clk | Completion Timeout：Tag 為 `cto_tag` 的讀取已中止，之前已送出的部分資料作廢 (單拍脈衝) |
| `cto_tag` | output | 5 | clk | 逾時讀取的 Tag，`cto_valid` 同拍有效 |
| `tgt_wr_valid` | output | 1 | clk | BAR0 寫入 valid |
| `tgt_wr_ready` | input | 1 | clk | BAR0 寫入 ready |
| `tgt_wr_addr` | output | 32 | clk | BAR0 內的 byte offset，DW 對齊 |
| `tgt_wr_data` | output | 32 | clk | 寫入資料 |
| `tgt_wr_be` | output | 4 | clk | Byte Enable，可能為 0 |
| `tgt_rd_valid` | output | 1 | clk | BAR0 讀取位址 valid |
| `tgt_rd_ready` | input | 1 | clk | BAR0 讀取位址 ready |
| `tgt_rd_addr` | output | 32 | clk | BAR0 內的 byte offset，DW 對齊 |
| `tgt_rdata_valid` | input | 1 | clk | 讀回資料 valid，無 back-pressure，必須依位址發出的順序回傳 |
| `tgt_rdata` | input | 32 | clk | 讀回資料 |
| `cfg_mem_en` | output | 1 | clk | Command.Memory Space Enable |
| `cfg_bus_master_en` | output | 1 | clk | Command.Bus Master Enable |
| `cfg_completer_id` | output | 16 | clk | `{Bus, Device, Function}` |
| `cfg_mps` | output | 3 | clk | 生效的 Max_Payload_Size 編碼 = min(Device Control, `MPS_SUPPORTED`) |
| `err_malformed` | output | 1 | clk | 收到 Malformed TLP，單拍脈衝 |
| `err_ur` | output | 1 | clk | 收到 Unsupported Request (P 或 NP)，單拍脈衝 |
| `err_unexp_cpl` | output | 1 | clk | 收到 Unexpected Completion，單拍脈衝 |
| `err_poisoned` | output | 1 | clk | 收到 Poisoned TLP (MWr / CfgWr0 / CplD)，單拍脈衝 |
| `err_cpl_timeout` | output | 1 | clk | Completion Timeout，與 `cto_valid` 相同的脈衝 |

### 4.3 介面時序約定

- 所有 valid/ready 介面皆為「valid 成立後資料保持穩定直到 ready」。
- `tx_*`：一個 TLP 從 SOP 到 EOP 之間 `tx_valid` 不會掉下來 (`pcie_tl_tx.sv:176`)。唯一例外是 `link_up` 掉下時 TX 立即回 idle，封包會被截斷。
- `rx_*`：只要對方遵守宣告的 credit，`rx_ready` 不會因緩衝不足而掉下。
- `wd_*` 與 `req_*` 互相獨立，payload 可以早於或晚於 header 送入，但順序必須與 MWr header 一致，且 DW 數必須等於 `req_len`。RTL 不檢查這一點。
- 應用端必須自行保證：MWr 的 `req_len` ≤ 生效的 MPS、請求不跨 4KB 邊界、`req_len` 在 1..1024 之間 (見 G-07、G-20)。

---

## 5. TLP 格式約定

### 5.1 Stream 上的 DW 順序

TLP 以 DW 為單位依序傳送：Header DW0 (帶 `sop`)、DW1、DW2、[DW3]、payload DW0 ... DWn-1、[ECRC digest] (帶 `eop`)。

### 5.2 Header DW 的 bit 排列

Header DW 依照規格圖示排列，`bit[31:24]` 為 Byte 0。

**DW0 (所有 TLP 共用)**

| Bit | 欄位 | RX 是否使用 | TX 產生值 |
|---|---|---|---|
| 31:29 | Fmt | 是 | 依型別 |
| 28:24 | Type | 是 | 依型別 |
| 23 | Reserved | 否 | 0 |
| 22:20 | TC | 是 (Cfg 檢查、複製到 Cpl) | 請求為 0；Cpl 複製請求 |
| 19 | Reserved | 否 | 0 |
| 18 | Attr[2] (IDO) | 只複製 | 請求為 0；Cpl 複製請求 |
| 17 | Reserved (LN) | 否 | 0 |
| 16 | TH | 否 | 0 |
| 15 | TD | 是 (多收 1 DW digest) | 0 |
| 14 | EP | 是 (只對帶 data 的 TLP；見 9.4) | 0 |
| 13:12 | Attr[1:0] | 只複製 | 請求為 0；Cpl 複製請求 |
| 11:10 | AT | 否 | 0 |
| 9:0 | Length | 是，0 代表 1024 DW | 依請求 |

Header 欄位是封包內容，不是暫存器，所以沒有 RW / RO 這類存取屬性。上表的「RX 是否使用」和「TX 產生值」就是 header 欄位對應的資訊：收到時看不看這個欄位，送出時填什麼值。

**DW0 欄位值的意思**

Fmt (`[31:29]`)：`Fmt[1]` = 1 表示帶 payload，`Fmt[0]` = 1 表示 4DW header。

| Fmt | 意思 | 本 IP |
|---|---|---|
| `000` | 3DW header，不帶資料 | 收、發 |
| `001` | 4DW header，不帶資料 | 收；發 MRd 時，位址 ≥ 4 GB (`addr[63:32]` ≠ 0) 才用 |
| `010` | 3DW header，帶資料 | 收、發 |
| `011` | 4DW header，帶資料 | 收；發 MWr 時，位址 ≥ 4 GB 才用 |
| `100` | TLP Prefix (接在 TLP 前面的額外 DW，不是 TLP 本體) | 收到判 Malformed |
| `101`～`111` | 保留 | 收到判 Malformed |

Type (`[28:24]`)：

| Type | 名稱 |
|---|---|
| `00000` | Memory Request (MRd / MWr) |
| `00001` | Memory Read Locked (MRdLk) |
| `00010` | IO Request (IORd / IOWr) |
| `00100` | Configuration Type 0 (CfgRd0 / CfgWr0) |
| `00101` | Configuration Type 1 (CfgRd1 / CfgWr1) |
| `01010` | Completion (Cpl / CplD) |
| `01011` | Completion Locked (CplLk / CplDLk) |
| `01100` / `01101` / `01110` | AtomicOp (FetchAdd / Swap / CAS)，本 IP 不支援 (G-16) |
| `10rrr` | Message (Msg / MsgD)，`rrr` 是 routing 方式 |

上表只列出和本 IP 有關的 Type，完整清單以 PCIe Base Spec 為準。

Fmt 和 Type 合起來才決定是哪一種 TLP。RX 的判斷在 `pcie_tl_rx.sv:289-304`，下表的 `[31:24]` 是 `sop` 那一拍 `rx_data` / `tx_data` 最高 byte 的值：

| `[31:24]` | Fmt | Type | TLP | 類別 | 本 IP 收到時 | 本 IP 會不會發 |
|---|---|---|---|---|---|---|
| `00` / `20` | `000` / `001` | `00000` | MRd (3DW / 4DW) | Non-Posted | 打中 BAR0：completer 回一個或多個 CplD (依 MPS 邊界切開)。沒打中 (含 Memory Space Enable = 0、位址 ≥ 4 GB)：回 UR 的 Cpl | 會 (應用端讀 Host) |
| `40` / `60` | `010` / `011` | `00000` | MWr (3DW / 4DW) | Posted | 打中 BAR0：轉給 `tgt_wr_*`。沒打中：丟棄並報 UR。EP = 1：丟棄並報 poisoned。Length > MPS：Malformed | 會 (應用端寫 Host)。規格上 MSI 也是用 MWr 送，但本 IP 沒有 MSI (見 1.2) |
| `01` / `21` | `000` / `001` | `00001` | MRdLk (3DW / 4DW) | Non-Posted | 回 UR (G-15) | 不會 |
| `02` | `000` | `00010` | IORd | Non-Posted | 回 UR | 不會 |
| `42` | `010` | `00010` | IOWr | Non-Posted | 回 UR | 不會 |
| `04` | `000` | `00100` | CfgRd0 | Non-Posted | Function 0：回 CplD (1 DW)。Function ≠ 0：回 UR 的 Cpl。Length ≠ 1 或 TC ≠ 0：Malformed，不回 | 不會 |
| `44` | `010` | `00100` | CfgWr0 | Non-Posted | Function 0 且 EP = 0：寫暫存器，回 Cpl。Function ≠ 0 或 EP = 1：不寫，回 UR 的 Cpl (見 3.5、9.4)。Length ≠ 1 或 TC ≠ 0：Malformed，不回 | 不會 |
| `05` / `45` | `000` / `010` | `00101` | CfgRd1 / CfgWr1 | Non-Posted | 回 UR | 不會 |
| `0A` | `000` | `01010` | Cpl (不帶資料) | Completion | 對得上 outstanding Tag：從 `cpl_*` 交給應用端，看 `cpl_status`。本 IP 只發 MRd，所以收到的 Cpl 都是 UR / CA 的回應。對不上：丟棄並報 Unexpected Completion | 會 (CfgWr0 的回應、所有 UR 回應) |
| `4A` | `010` | `01010` | CplD (帶資料) | Completion | 對得上 outstanding Tag：資料從 `cpl_*` 交給應用端，EP = 1 時 `cpl_poisoned` = 1。對不上：丟棄並報 Unexpected Completion。Length > MPS：Malformed | 會 (MRd、CfgRd0 的回應) |
| `30`～`37` / `70`～`77` | `001` / `011` | `10rrr` | Msg / MsgD | Posted | 丟棄，不報錯 (G-11)。Fmt 填成 3DW 的 `10`～`17` / `50`～`57` 也一樣丟棄，見下段 | 不會 (G-05) |
| 其他 | | | 保留或不支援的組合 | | Malformed | |

最後一列「其他」包括：4DW header 的 Cfg / IO / Cpl (`24`、`64`、`22`、`62`、`2A`、`6A` 等)、帶資料的 MRdLk (`41`、`61`)、AtomicOp (`4C`～`4E`、`6C`～`6E`，規格上應該回 UR，見 G-16)、CplLk / CplDLk (`0B`、`4B`；本 IP 不發 MRdLk，不該收到 locked Completion，見 G-15)，以及 Fmt 最高 bit 為 1 的值 (`80` 以上)。

Message 的 Fmt 在規格上一定是 4DW (`001` / `011`)。RTL 只要 Fmt[2] = 0、Type 是 `10rrr` 就當 Message 丟棄，不檢查 Fmt[0]。但封包實際長度仍要和 Fmt 推算的 header 長度一致，不一致就判 Malformed。

其他 DW0 欄位：

| 欄位 | 值 | 意思 |
|---|---|---|
| TC `[22:20]` | `000`～`111` | Traffic Class，流量的分類標籤。系統用 TC/VC mapping 決定它走哪個 Virtual Channel，優先順序由 VC 仲裁決定，不是 TC 數字越大越優先。一般裝置只用 TC0。本 IP：CfgRd0 / CfgWr0 的 TC 必須是 0，否則判 Malformed；其他請求的 TC 只複製到 Cpl |
| TH `[16]` | 0 / 1 | 1 = 帶 TLP Processing Hints。本 IP 不支援：送出固定 0；收到 TH = 1 不報錯，直接忽略 hint |
| TD `[15]` | 0 / 1 | 1 = TLP 最後多 1 DW 的 ECRC digest |
| EP `[14]` | 0 / 1 | 1 = Poisoned，資料是壞的，不要使用 (見 9.4) |
| Attr[2] `[18]` | 0 / 1 | IDO (ID-based Ordering)：1 = 不同 Requester ID 的 TLP 之間可以不照順序 |
| Attr[1] `[13]` | 0 / 1 | RO (Relaxed Ordering)：1 = 可以不照一般的 ordering 規則 |
| Attr[0] `[12]` | 0 / 1 | NS (No Snoop)：1 = Host 存取記憶體時不用檢查 CPU cache |
| AT `[11:10]` | `00` / `01` / `10` / `11` | Address Type：未轉換 / Translation Request / 已轉換 / 保留。用在 ATS，一般都是 `00` |
| Length `[9:0]` | 1～1023，0 | 帶資料的 TLP：payload 的 DW 數。讀請求 (MRd、CfgRd0)：要讀的 DW 數，封包本身不帶資料。不帶資料的 Cpl：填 0。0 代表 1024 DW (4 KB) |

**Memory / IO / Cfg Request**

| DW | Bit | 欄位 |
|---|---|---|
| DW1 | 31:16 | Requester ID |
| DW1 | 15:8 | Tag |
| DW1 | 7:4 | Last DW BE |
| DW1 | 3:0 | First DW BE |
| DW2 (3DW Mem) | 31:2 / 1:0 | Address[31:2] / Reserved |
| DW2, DW3 (4DW Mem) | — | Address[63:32]，Address[31:2] + Reserved |
| DW2 (Cfg) | 31:24 / 23:19 / 18:16 | Bus / Device / Function |
| DW2 (Cfg) | 11:8 / 7:2 | Ext Register Number / Register Number，RTL 合併為 10-bit `cfg_reg` |

**Completion**

| DW | Bit | 欄位 |
|---|---|---|
| DW1 | 31:16 | Completer ID |
| DW1 | 15:13 | Status (000 SC, 001 UR, 010 CRS, 100 CA) |
| DW1 | 12 | BCM (TX 固定 0，RX 忽略) |
| DW1 | 11:0 | Byte Count，0 代表 4096 |
| DW2 | 31:16 | Requester ID |
| DW2 | 15:8 | Tag |
| DW2 | 6:0 | Lower Address |

支援的 Fmt/Type 解碼見 `pcie_tl_rx.sv:289-304`。

### 5.3 Payload endianness

Payload DW 為 little-endian：位址 A+0 的 byte 放在 `bit[7:0]`，`BE[i]` 對應 `bit[8i+7:8i]`。這和 header 的排列方向不同，`tgt_*`、`wd_data`、`cpl_data`、Config 寫入資料都採用這個約定。

### 5.4 Byte Enable 規則 (實作面)

| 情況 | RTL 行為 |
|---|---|
| 接收 MWr，Length = 1 | 只用 First BE；Last BE 欄位被忽略 |
| 接收 MWr，Length ≥ 2 | 第一拍 First BE、最後一拍 Last BE、其餘 `4'hF` |
| 接收 MRd | 一律讀整個 DW，BE 只影響 Byte Count 與 Lower Address[1:0] |
| 接收 MRd，Length = 1 且 First BE = 0 (zero-length read) | Byte Count = 1、Lower Address[1:0] = 0，仍會對 target 發出一次讀取 |
| CfgWr0 | First BE 作為 byte 寫入遮罩，`4'h0` 時不改變任何暫存器但仍回 SC |
| 發送請求，`req_len = 1` | Last BE 強制為 0 |
| BE 合法性 (不連續、Length>1 時 BE=0 等) | **不檢查** |

Byte Count 計算 (`pcie_tl_pkg.sv:142-158`)：Length = 1 時依 First BE 的最高與最低有效 bit 位置查表 (不連續 BE 也正確)；Length > 1 時為 `Length×4 − First BE 前導 0 數 − Last BE 尾端 0 數`。

---

## 6. Flow Control

### 6.1 RX 端宣告的 credit

| 類別 | 初值 | 釋放時機 | 釋放量 |
|---|---|---|---|
| PH | `RX_PH_CREDITS` (8) | Posted TLP 最後一個 DW 被 parser 消耗之後一拍 | 1 |
| PD | `RX_PD_CREDITS` (64) | 同上 | `ceil(Length/4)` |
| NPH | `RX_NPH_CREDITS` (8) | completer 取走請求時；Malformed 的 NP 則在封包丟棄完成時 | 1 |
| NPD | `RX_NPD_CREDITS` (8) | 同上 | 有資料的 NP 為 `ceil(Length/4)`，MRd 為 0 |
| CPLH / CPLD | 無限 | — | 頂層沒有對應的 alloc port，DLL 必須在 InitFC 宣告 0 |

- `fc_*_alloc` 是累加的 CREDITS_ALLOCATED，header 類 8-bit、data 類 12-bit，自然溢位即為 modulo 運算。
- 同一拍內 Malformed NP 的釋放與 completer 的釋放可同時發生，兩者相加 (`pcie_tl_rx.sv:696-713`)。
- 被判定為保留 Fmt/Type 的 Malformed TLP 無法歸類，因此不歸還任何 credit。
- `link_up = 0` 時所有 alloc 計數器回到初值。

### 6.2 TX 端 credit gating

依規格的 gating 公式 (`pcie_tl_pkg.sv:162-174`)：

```
允許送出  ⇔  無限旗標成立  或  (CREDIT_LIMIT − (CREDITS_CONSUMED + 本包需求)) mod 2^N ≤ 2^(N−1)
            header 類 N = 8，data 類 N = 12
```

| TLP | Header 需求 | Data 需求 |
|---|---|---|
| MWr | PH 1 | PD `ceil(len/4)` |
| MRd | NPH 1 | 無 |
| Cpl / CplD | CPLH 1 | CPLD `ceil(len/4)`，Cpl 為 0 |

CREDITS_CONSUMED 在仲裁選中的那一拍累加 (`pcie_tl_tx.sv:224-241`)，`link_up = 0` 時清為 0。

### 6.3 Requester 的 Completion 緩衝預留

Endpoint 必須宣告無限 Completion credit，所以只有在 RX 緩衝確定裝得下所有 Completion 時才能送出 MRd。

- 每筆 MRd 預留 `len + 4 × (ceil(len/16) + 1)` DW (`pcie_tl_requester.sv:117-121`)，即 payload 加上每個 64-byte RCB 區塊一個 header (以 4 DW 計)，再多一個涵蓋非對齊起點。
- 接受條件：`rsv_total == 0` 或 `rsv_total + 本次預留 ≤ CPL_BUDGET`。
- 該請求最後一個 Completion 被應用端收走時歸還預留量。
- 當沒有任何 outstanding 讀取時，第一筆讀取不論大小都會被接受 (見 G-09)。

### 6.4 TX 仲裁的 ordering 規則

仲裁只在 `T_IDLE` 進行 (`pcie_tl_tx.sv:142-155`)：

| 優先序 | 條件 | 動作 |
|---|---|---|
| 1 | `cpl_valid`、Cpl credit 足夠，且沒有比它**早**排入的 P header (`cpl_p_ahead == 0`) | 送 Completion |
| 2 | `p_pending` (P header 佇列非空) | 只有在 payload 已完整且 P credit 足夠時送 MWr，否則 **什麼都不送** (NP 不越過 P) |
| 3 | `np_valid` 且 NPH credit 足夠 | 送 MRd |

`cpl_p_ahead`：Completion 第一次 valid 時記下當下 P header 佇列中的筆數，之後每送出一筆 P 減 1。Completion 只等比它早的 Posted，不會被之後持續進來的 MWr 餓死 (R-05 修正)。

對應到規格的 ordering 表：

- Completion 與 NP 都不會越過較早的 Posted (未使用 Relaxed Ordering)。
- Completion 被 credit 擋住時 NP 可以先走；NP 被擋住時 Completion 可以先走，符合避免死結的要求。
- 比規格嚴格的地方：較早的 Posted 只要 header 已排入，即使 payload 還沒到齊，也會擋住其後的 Completion 與所有 NP (見 G-08)。

---

## 7. Configuration Space 暫存器表

暫存器由 `rst_n` 重置，`link_up` 不會重置它們。未列出的 offset (含 0x100 以上的 Extended Config Space) 讀回 0、寫入無效並回 SC。

| Offset | DW idx | 暫存器 | Bit | 欄位 | 存取 | Reset 值 | 說明 |
|---|---|---|---|---|---|---|---|
| 0x00 | 0 | Device ID / Vendor ID | 31:16 / 15:0 | | RO | `DEVICE_ID` / `VENDOR_ID` | |
| 0x04 | 1 | Command | 1 | Memory Space Enable | RW | 0 | 控制 BAR0 解碼 |
| | | | 2 | Bus Master Enable | RW | 0 | 為 0 時 `req_ready` = 0 |
| | | | 6 | Parity Error Response | RW | 0 | 為 1 時收到 poisoned CplD 會設 Status.Master Data Parity Error |
| | | | 8 | SERR# Enable | RW | 0 | 無作用 |
| | | | 10 | Interrupt Disable | RW | 0 | 無作用 |
| | | | 其餘 | | RO | 0 | 寫入遮罩 `16'h0546` |
| 0x04 | 1 | Status | 20 (Status[4]) | Capabilities List | RO | 1 | |
| | | | 28 (Status[12]) | Received Target Abort | RW1C | 0 | 收到 CA Completion 時設 1 |
| | | | 29 (Status[13]) | Received Master Abort | RW1C | 0 | 收到 UR Completion 時設 1 |
| | | | 24 (Status[8]) | Master Data Parity Error | RW1C | 0 | 收到 poisoned CplD 且 Parity Error Response = 1 時設 1 |
| | | | 31 (Status[15]) | Detected Parity Error | RW1C | 0 | 收到任何 poisoned TLP (MWr / CfgWr0 / CplD) 時設 1 |
| 0x08 | 2 | Class Code / Revision ID | 31:8 / 7:0 | | RO | `CLASS_CODE` / `REVISION_ID` | |
| 0x0C | 3 | BIST / Header Type / Latency Timer / Cache Line Size | 31:0 | | RO | 0 | Header Type 0、單一 Function |
| 0x10 | 4 | BAR0 | 31:N | Base Address | RW | 0 | N = `BAR0_SIZE_LOG2` |
| | | | N-1:0 | | RO | 0 | 32-bit、non-prefetchable、memory |
| 0x2C | 11 | Subsystem ID / Subsystem Vendor ID | 31:16 / 15:0 | | RO | `16'h0001` / `16'hFEED` | |
| 0x34 | 13 | Capabilities Pointer | 7:0 | | RO | `8'h40` | |
| 0x3C | 15 | Interrupt Line | 7:0 | | RW | 0 | |
| | | Interrupt Pin | 15:8 | | RO | 0 | 不使用 INTx |
| 0x40 | 16 | PCIe Capability | 7:0 | Capability ID | RO | `8'h10` | |
| | | | 15:8 | Next Pointer | RO | 0 | 鏈結結束 |
| | | | 31:16 | PCIe Capabilities Register | RO | `16'h0002` | Version 2、Device Type = Endpoint |
| 0x44 | 17 | Device Capabilities | 2:0 | Max_Payload_Size Supported | RO | `MPS_SUPPORTED` | |
| | | | 15 | Role-Based Error Reporting | RO | 1 | |
| 0x48 | 18 | Device Control | 3:0 | Error Reporting Enable (Cor / NF / Fatal / UR) | RW | 0 | 無作用 |
| | | | 4 | Enable Relaxed Ordering | RW | 1 | 無作用 |
| | | | 7:5 | Max_Payload_Size | RW | 0 | 超過 `MPS_SUPPORTED` 時以 `MPS_SUPPORTED` 生效 |
| | | | 11 | Enable No Snoop | RW | 1 | 無作用 |
| | | | 14:12 | Max_Read_Request_Size | RW | `3'b010` (512B) | 無作用 |
| | | | 其餘 | | RO | 0 | 寫入遮罩 `16'h78FF`，reset 值 `16'h2810` |
| 0x48 | 18 | Device Status | 16 | Correctable Error Detected | RW1C | 0 | 沒有任何來源會設 1 |
| | | | 17 | Non-Fatal Error Detected | RW1C | 0 | 收到 poisoned TLP 或 Completion Timeout 時設 1 (沒有 AER，以 Non-Fatal 回報) |
| | | | 18 | Fatal Error Detected | RW1C | 0 | `err_malformed` 時設 1 |
| | | | 19 | Unsupported Request Detected | RW1C | 0 | `err_ur` 時設 1 |
| 0x4C | 19 | Link Capabilities | 3:0 / 9:4 | Max Link Speed / Max Link Width | RO | 1 / 1 | 2.5 GT/s、x1 |
| 0x50 | 20 | Link Control | 15:0 | | RO | 0 | |
| | | Link Status | 19:16 / 25:20 | Current Speed / Negotiated Width | RO | 1 / 1 | |
| 0x64 | 25 | Device Capabilities 2 | 3:0 | Completion Timeout Ranges Supported | RO | `4'b0001` | Range A (50 us - 10 ms) |
| | | | 4 | Completion Timeout Disable Supported | RO | 1 | |
| 0x68 | 26 | Device Control 2 | 3:0 | Completion Timeout Value | RW | 0 | 0000b: 16384 us；0001b: 64 us；0010b: 4096 us；其餘當成 0000b |
| | | | 4 | Completion Timeout Disable | RW | 0 | 1 = 不逾時 |
| | | Device Status 2 | 31:16 | | RO | 0 | |

存取細節：

- 寫入一律經 byte enable 遮罩；RW1C 位元只有在對應 byte 的 BE 為 1 且寫入 1 時清除。
- 錯誤事件的「設 1」與軟體的「寫 1 清除」同拍發生時，設 1 優先 (`pcie_tl_cfg_space.sv:134-146`)。
- Bus / Device Number 不是可見暫存器，於每次成功的 CfgWr0 擷取。

---

## 8. FSM 狀態圖

所有 FSM 在 `rst_n = 0` 或 `link_up = 0` 時回到 idle 狀態，以下圖中省略這條轉移。

### 8.1 RX parser (`pcie_tl_rx.sv:210-213, 453-673`)

```mermaid
stateDiagram-v2
  [*] --> S_IDLE
  S_IDLE --> S_HDR: 整包已緩衝 且 首字有SOP無EOP
  S_IDLE --> S_DROP: 首字無SOP且無EOP (malformed)
  S_IDLE --> S_IDLE: 首字無SOP但有EOP 或 SOP與EOP同拍 (malformed)
  S_HDR --> S_DECIDE: header 收齊 (3或4 DW)
  S_HDR --> S_IDLE: header 未收齊就遇到EOP (malformed)
  S_DECIDE --> S_IDLE: malformed 或 Msg 或 unexpected Cpl，且封包已結束
  S_DECIDE --> S_DROP: malformed 或 Msg 或 unexpected Cpl，封包未結束
  S_DECIDE --> S_MWR: MWr 且 BAR0 hit
  S_DECIDE --> S_DROP: MWr 且 BAR0 miss (posted UR)
  S_DECIDE --> S_NP_PUSH: NP 請求且封包已結束
  S_DECIDE --> S_NP_DATA: NP 請求且還有 payload 或 digest
  S_DECIDE --> S_CPL_DATA: 預期中的 CplD
  S_DECIDE --> S_CPL_NODATA: 預期中的 Cpl
  S_MWR --> S_IDLE: tgt_wr 握手且為EOP
  S_MWR --> S_DROP: 最後一個 payload DW 已寫出但未到EOP (digest)
  S_NP_DATA --> S_NP_PUSH: EOP 且 DW 數正確
  S_NP_DATA --> S_IDLE: EOP 但 DW 數不符 (malformed)
  S_NP_PUSH --> S_IDLE: np_ready
  S_CPL_DATA --> S_IDLE: cpl 握手且為EOP
  S_CPL_DATA --> S_DROP: 最後一個 payload DW 已送出但未到EOP (digest)
  S_CPL_NODATA --> S_IDLE: cpl_ready
  S_DROP --> S_IDLE: 讀到EOP
```

各狀態的輸出：

| 狀態 | FIFO pop 條件 | 輸出 |
|---|---|---|
| `S_IDLE` | RX FIFO 非空且長度 FIFO 非空 | 同時 pop 長度 FIFO |
| `S_HDR`、`S_NP_DATA`、`S_DROP` | RX FIFO 非空 | — |
| `S_MWR` | `tgt_wr_ready` | `tgt_wr_valid` |
| `S_NP_PUSH` | 不 pop | `np_valid` |
| `S_CPL_DATA` | `cpl_ready` | `cpl_valid` |
| `S_CPL_NODATA` | 不 pop | `cpl_valid`、`cpl_eop` |
| `S_DECIDE` | 不 pop | 鎖存解碼結果與待釋放的 credit |

`S_DECIDE` 的 Malformed 判定 (`pcie_tl_rx.sv:510-516`)：`K_BAD`、實際長度 ≠ header + payload + digest、MWr 或 CplD 的 Length > MPS、Cfg 的 Length ≠ 1 或 TC ≠ 0。

### 8.2 Completer (`pcie_tl_completer.sv:53, 167-258`)

```mermaid
stateDiagram-v2
  [*] --> C_IDLE
  C_IDLE --> C_SEND: np_valid 且 (ur 或 CfgRd0 或 CfgWr0)
  C_IDLE --> C_CHUNK: np_valid 且 MRd 命中 BAR0
  C_CHUNK --> C_FETCH: 計算 chunk = min(remain, 到MPS邊界)
  C_FETCH --> C_SEND: 已收到 chunk 個 tgt_rdata_valid
  C_SEND --> C_CHUNK: cpl_done 且 MRd 還有剩餘 DW
  C_SEND --> C_IDLE: cpl_done 且已全部送完
```

| 狀態 | 輸出 |
|---|---|
| `C_IDLE` | `np_ready = link_up`；握手當拍執行 Config 讀寫與 Bus/Dev 擷取，並釋放 NP credit |
| `C_CHUNK` | 清除 `issue_cnt`、`rcv_cnt` |
| `C_FETCH` | `tgt_rd_valid = (issue_cnt < chunk)`；`tgt_rdata_valid` 時寫入 completion buffer |
| `C_SEND` | `cpl_valid = 1`，`cpl_desc` 穩定直到 `cpl_done` |

### 8.3 TX serializer (`pcie_tl_tx.sv:68, 218-264`)

```mermaid
stateDiagram-v2
  [*] --> T_IDLE
  T_IDLE --> T_HDR: sel_p 或 sel_cpl 或 sel_np (同時累加 credit)
  T_HDR --> T_HDR: tx_ready 且 header 未送完
  T_HDR --> T_DATA: tx_ready 且 header 最後一個 DW 且有 payload
  T_HDR --> T_IDLE: tx_ready 且 header 最後一個 DW 且無 payload
  T_DATA --> T_DATA: tx_ready 且 payload 未送完
  T_DATA --> T_IDLE: tx_ready 且 payload 最後一個 DW
```

| 狀態 | 輸出 |
|---|---|
| `T_IDLE` | `tx_valid = 0`；仲裁並鎖存 header |
| `T_HDR` | `tx_valid = 1`，`tx_data = hdr_q[hdr_idx]`，`tx_sop` 於 `hdr_idx = 0` |
| `T_DATA` | `tx_valid = 1`，資料來自 P data FIFO 或 completion buffer，`tx_ready` 時 pop |

### 8.4 其他循序邏輯 (非 FSM)

| 邏輯 | 位置 | 說明 |
|---|---|---|
| Tag 表與預留量 | `pcie_tl_requester.sv:306-373` | 每個 Tag 的狀態 (`tstate`)、每個 Tag 的預留量、總預留量；`tag_outstanding` 由 `tstate` 組合產生 (`:250-255`) |
| P payload 完成計數 | `pcie_tl_requester.sv:203-209` | `p_pkt_cnt` |
| RX 入口 DW 計數 | `pcie_tl_rx.sv:115-121` | `in_cnt`，飽和於 `11'h7FF` |

---

## 9. 錯誤處理

### 9.1 Store-and-forward 長度檢查

- RX 入口計算每個 TLP 的實際 DW 數，`eop` 時寫入長度 FIFO。
- Parser 只有在長度 FIFO 非空時才開始處理一個封包，因此整包一定已在緩衝區內。
- `S_DECIDE` 比對 `實際 DW 數 == header DW 數 + (有資料 ? Length : 0) + TD`，不符即 Malformed，整包丟棄。
- 效果：payload 太長或太短的 MWr 不會有任何一個 DW 被寫入 target；長度錯誤的 CfgWr 不會改到暫存器。
- `S_MWR`、`S_NP_DATA`、`S_CPL_DATA` 內還有第二層長度檢查，屬於防禦性邏輯，正常情況下不會觸發。

### 9.2 錯誤分類與反應

| 錯誤 | 偵測條件 | 事件輸出 | 暫存器 | 對 Link 的反應 | credit |
|---|---|---|---|---|---|
| Malformed TLP | 見 3.5 節與 8.1 節 | `err_malformed` | Device Status.Fatal Error Detected | 丟棄，不回 Completion，不送 ERR_FATAL | 能歸類的 P / NP 會歸還，保留型別不歸還 |
| UR (Non-Posted) | BAR miss、不支援的型別、Function ≠ 0 | `err_ur` (交給 completer 時) | Device Status.UR Detected | Cpl UR | 正常歸還 |
| UR (Posted) | MWr BAR miss | `err_ur` | Device Status.UR Detected | 丟棄 | 正常歸還 |
| Unexpected Completion | Requester ID 不符、Tag[7:5] ≠ 0、Tag 非 outstanding | `err_unexp_cpl` | 無 | 丟棄 | 不適用 |
| 收到 UR Completion | Status = 001 | 無 | Status.Received Master Abort | 送給應用端並釋放 Tag | 不適用 |
| 收到 CA Completion | Status = 100 | 無 | Status.Received Target Abort | 送給應用端並釋放 Tag | 不適用 |
| Poisoned TLP Received | EP=1 的 MWr (BAR0 命中)、CfgWr0 (Function 0)、預期中的 CplD | `err_poisoned` | Status.Detected Parity Error、Device Status.Non-Fatal Error Detected；CplD 且 PER=1 時另設 Status.Master Data Parity Error | 見 9.4 | 正常歸還 |

### 9.3 Link down 行為

`link_up = 0` 時：所有 FIFO 清空、三個 FSM 回 idle、Tag 表與預留量清除、credit 計數器回初值、`rx_ready` 為 0。Configuration Space 保持不變。正在傳送的 TX TLP 與正在送給應用端的 Completion 會被截斷，沒有 EOP。

Review 後補上的 link down 處理 (Stage 3)：

- **MWr header / payload 對齊 (R-01)**：Requester 維護 `wr_bal` = 已接受的 MWr header 數 − 已接受的 `wd_last` 數，這個值不隨 link down 清除。Link 掉下時 FIFO 被清空，此刻的 `wr_bal` 就是應用端「還欠」的部分：`wr_bal > 0` 表示有 header 已被清掉、payload 還會送來，接下來就丟棄這麼多筆 payload；`wr_bal < 0` 則丟棄這麼多筆之後送來的 MWr header。丟棄期間 `wd_ready` (或 MWr 的 `req_ready`) 維持 1，link down 中也一樣，應用端不會卡住。
- **殘留的 target 讀回 (R-02 / G-14)**：Completer 以 `rd_out` 計算已發出但尚未回來的 `tgt_rd`，不隨 link down 清除；link 掉下時全部標為 stale (`rd_stale`)，之後回來的資料一律丟棄，不會混進新的 CplD。`tgt_rd_valid` 也以 `link_up` gate。
- **Outstanding 讀取 (R-04)**：Tag 表在 link down 時清除，**不會**再有 Completion。應用端必須自行觀察 `link_up` (它就是 IP 的輸入) 並把 link down 當成所有 outstanding 讀取中止；IP 不另外產生中止指示。


### 9.4 Poisoned TLP (EP=1) 處理 (G-03)

EP bit 只對帶 data 的 TLP 解碼 (`h_ep = hdr[0][14] && Fmt[1]`)。錯誤只回報優先序最高的一個：Malformed > UR / Unexpected Completion > Poisoned。

| TLP | 處理 | 回報 |
|---|---|---|
| MWr，BAR0 命中 | 整包丟棄，不寫 target | `err_poisoned` |
| MWr，BAR0 未命中 | 依 UR 處理 (UR 優先) | `err_ur` |
| CfgWr0，Function 0 | 不寫暫存器、不擷取 Bus/Device Number，回 Cpl UR | `err_poisoned` (不另報 UR) |
| CfgWr0，Function ≠ 0 | 依 UR 處理 | `err_ur` |
| CplD，對應 outstanding 讀取 | 資料照常送給應用端，`cpl_poisoned = 1`，Tag 照常釋放 | `err_poisoned`；PER=1 時設 Master Data Parity Error |
| CplD，unexpected | 丟棄 (Unexpected 優先) | `err_unexp_cpl` |
| MsgD | 與其他 Message 一樣丟棄 | 無 |

`err_poisoned` 時設 Status.Detected Parity Error 與 Device Status.Non-Fatal Error Detected。IP 沒有 AER，也不送 ERR_* Message (G-05)。IP 本身不會送出 EP=1 的 TLP (target 介面沒有錯誤回報)。

註：poisoned CfgWr0「回 UR Completion、以 Poisoned TLP Received 記錄」的作法，請對照所用的 Base Spec 版本確認 (不同版本對 Configuration Write 的 poisoned 處理描述略有不同)。


### 9.5 Completion Timeout (G-02)

設定：Device Control 2 [3:0] 選擇逾時上限 L，[4] 關閉逾時。L = 64 us (0001b)、4096 us (0010b)、16384 us (0000b 與其他值)。參數 `CTO_TICK_CYCLES` = 每 1 us 的 clock 數 (預設 250，即 250 MHz；TB 用 4 以縮短模擬)。

每個 Tag 的狀態 (`pcie_tl_requester.sv`)：

| 狀態 | 意義 | 離開條件 |
|---|---|---|
| FREE | 可配置 | 應用端 MRd 握手 → QUEUED |
| QUEUED | 已配 Tag，MRd 還在 NP 佇列 / TX | MRd 最後一個 DW 被 `tx_ready` 接受 (`np_sent`) → ACTIVE，計時開始 |
| ACTIVE | 等 Completion，計時中 | 最後一筆 Completion 進 RX buffer (ingress snoop) → ARRIVED；交付完成 → FREE；逾時 → QUAR |
| ARRIVED | 最後一筆 Completion 已進入 RX buffer，等 parser 交給應用端；age 照算但不會逾時 | 交付完成 → FREE；parser 已消化它卻沒有交付 (parser 消化的封包數超過進入時記下的快照：Malformed、缺 SOP 等 framing 錯誤、Requester ID 已改變而判成 Unexpected) → ACTIVE，age 保留。之後若又收到該 Tag 的最後一筆 Completion，快照改記新的那筆 |
| QUAR | 已逾時，隔離中 (Tag 不再被視為 outstanding) | 至少 L 之後 → DRAIN |
| DRAIN | 等 parser 消化完 QUAR 結束前已進入 RX buffer 的所有 TLP | 完成 → FREE，釋放預留量 |

- 計時：1 us tick → 每 E = L/4 一個 epoch，每個 Tag 一個 4-bit age。age ≥ 5 逾時，所以逾時發生在送出後 (L, 1.25L] (另加最多 32 cycle 的掃描延遲；每個 cycle 檢查一個 Tag)。
- 「收到」以進入 RX buffer 為準 (ingress snoop)，不是交給應用端的時間：應用端收得慢不會造成誤判。Snoop 與 parser 共用 `cpl_is_last()` (Byte Count 0 = 4096、Length 0 = 1024)。
- Parser 正在判斷或交付該 Tag 的 Completion 時不會逾時 (`cpl_hold`)，所以 `cto_valid` 之後不會再有該 Tag 的資料交給應用端。
- 逾時後到達的 Completion：Tag 已不是 outstanding，依 Unexpected Completion 丟棄 (`err_unexp_cpl`)。隔離期間 Tag 不會再配出，RX 預留量也不釋放，所以遲到的 Completion 不會配對到新請求，也不會讓 RX buffer 溢位。
- 逾時：`cto_valid` / `cto_tag`、`err_cpl_timeout`，Device Status.Non-Fatal Error Detected = 1。
- 關閉 (DevCtl2[4] = 1)：不逾時，age 照常累加；重新開啟時已超過 L 的請求會立即逾時。執行中改變 DevCtl2 的效果由實作決定 (規格允許)。
- Link down：所有 Tag 回 FREE。

- 封包計數器為 10 bit，以有號差值比較；RX buffer 內同時最多 RX_MAX_PKTS + 1 個 TLP，所以 RX_MAX_PKTS 必須 ≤ 510 (pcie_tl_rx 在 elaboration 時檢查)。

限制：
- 隔離期之後 (送出後約 2.25L 以上) 才到的 Completion 不受保護，可能配對到重新配出的 Tag。
- 隔離結束的那一拍，若遲到的 Completion 正好進入 RX buffer 一半，快照會把它算進去 (`ing_mid_pkt`)；這個情況測試平台無法穩定產生，只靠設計審查確認 (見 review.md 第 8 節 M15)。
- 中間某一筆 Completion 遺失但最後一筆有到時，計時依最後一筆停止，不會逾時 (屬於 G-10：沒有檢查每個 Tag 的剩餘 Byte Count)。

---

## 10. Spec gaps / 規格差異

嚴重度定義：

- **High**：會造成資料錯誤、封包流失去同步、或永久卡死，且合法的對方行為就能觸發。
- **Med**：規格的強制要求未實作，或在特定條件下會卡住，但需要較特殊的情境或屬於已知的範圍限制。
- **Low**：規格允許的可選檢查未做、相容性細節、或只有違規輸入才會觸發。

### 10.1 High

| ID | 差異 | 規格要求 | RTL 現況 | 位置 |
|---|---|---|---|---|
| G-01 | **[已修正]** 預期中的 Cpl (無資料) 帶 TD=1 時，digest DW 沒有被消耗 | 不支援 ECRC 檢查的接收端必須忽略 digest，TLP 仍須正常處理 | `S_DECIDE` 直接進 `S_CPL_NODATA`，該狀態不 pop FIFO。digest 殘留在 RX FIFO，下一個 TLP 到達時被當成「沒有 SOP 的資料」報 Malformed，並多 pop 一筆長度 FIFO，之後所有 TLP 的長度都對不上，RX 永久失去同步。只要 Host 對 UR / CA 的 Completion 加上 ECRC 就會觸發 | `rtl/pcie_tl_rx.sv:361`, `:597`, `:662-664` |
| G-02 | **[已修正]** 沒有 Completion Timeout | Requester 必須實作 Completion Timeout (除非經 Device Control 2 關閉) | Completion 遺失時 Tag 與預留量永遠不會釋放。累積後 `req_ready` 對讀取永久為 0，只有 `link_up` 掉下才能恢復 | `rtl/pcie_tl_requester.sv:306-373`, `rtl/pcie_tl_rx.sv:678` |
| G-03 | **[已修正]** 忽略 Poisoned TLP (EP=1) | 收到 poisoned MWr 不得用其資料改變控制狀態，且須記錄錯誤 (Status.Detected Parity Error 等)；poisoned CplD 須通知 requester | `hdr[0][14]` 完全沒有解碼。EP=1 的 MWr 照常寫入 target，EP=1 的 CplD 當成正常資料交給應用端，沒有任何指示訊號 | `rtl/pcie_tl_rx.sv:266-271`, `:544-560`, `:582-598` |

### 10.2 Med

| ID | 差異 | 規格要求 | RTL 現況 | 位置 |
|---|---|---|---|---|
| G-04 | DL_Down 不重置 Configuration Space | DL_Down 對下游元件等同 hot reset，非 sticky 暫存器須回預設值，Bus/Device Number 須清除 | `pcie_tl_cfg_space` 沒有 `link_up` 輸入，Command、BAR0、Device Control、Bus/Dev 都保留 | `rtl/pcie_tl_cfg_space.sv:105-116`, `rtl/pcie_tl_top.sv:190-225` |
| G-05 | 不送錯誤 Message，錯誤狀態位元不完整 | UR / Malformed 在致能時須送 ERR_NONFATAL / ERR_FATAL；UR 屬 Non-Fatal，須同時設 Non-Fatal Error Detected | TX 沒有 Message 路徑；Device Control 的 4 個 enable 與 Command.SERR# 沒有作用；UR 只設 bit 3，Device Status bit 0 永遠不會被設、bit 1 只有 poisoned TLP 與 Completion Timeout 會設；Unexpected Completion 沒有專門的狀態位元，只有 `err_unexp_cpl` 脈衝 | `rtl/pcie_tl_cfg_space.sv:135-146`, `rtl/pcie_tl_tx.sv:67` |
| G-06 | 未遵守 Max_Read_Request_Size | Requester 送出的 MRd 長度不得超過 MRRS | `mrrs` 從 cfg space 拉出後沒有接到任何模組，`req_len` 最大 1024 DW 都會送出 | `rtl/pcie_tl_top.sv:145`, `:221`; `rtl/pcie_tl_requester.sv:149-151` |
| G-07 | 應用端 MWr 超過緩衝時 TX 永久卡死 | 送出的 MWr 不得超過 MPS (屬發送端責任) | RTL 不檢查 `req_len` 與 MPS。若 `req_len` > `P_DATA_DEPTH` (預設 128 DW)，data FIFO 在 `wd_last` 到達前就滿了，`p_valid` 永遠不成立，而 `p_pending` 擋住所有 Completion 與 MRd。`wd_*` 的 DW 數與 `req_len` 不一致也不會被發現 | `rtl/pcie_tl_requester.sv:188-192`, `:200`, `:212`; `rtl/pcie_tl_tx.sv:149-150` |
| G-08 | RX 單一路徑的 head-of-line blocking | 規格要求 Posted 必須能越過被擋住的 Non-Posted，以避免死結 | Parser 一次只處理一個 TLP。`S_NP_PUSH` 等 completer、`S_MWR` 等 `tgt_wr_ready`、`S_CPL_DATA` 等 `cpl_ready`，任何一個卡住都會擋住後面所有型別。加上 TX 端 `p_pending` 的規則，若應用端在等待讀取資料才提供已排入 header 的 MWr payload，可形成 RX 與 TX 互等的死結 | `rtl/pcie_tl_rx.sv:340-364`, `:643-648`; `rtl/pcie_tl_completer.sv:94`; `rtl/pcie_tl_tx.sv:149-150` |
| G-09 | **[已修正，R-03]** 第一筆讀取不受 Completion 預留限制 | 宣告無限 Completion credit 的 Endpoint 必須保證能收下所有 Completion | `rsv_total == 0` 時任何長度都接受。1024 DW 的讀取需要 1284 DW，超過預設的 672 DW。應用端收得慢時 RX FIFO 會滿，`rx_ready` 掉下，違反無限 credit 的承諾 | `rtl/pcie_tl_requester.sv:126-128` |
| G-10 | Completion 內容檢查不足 | 保留的 Status 須視為 UR；對 Memory 請求回 CRS 屬違規；資料量超過請求應視為錯誤 | 只比對 Requester ID 與 Tag。不檢查 Status 合法性、Byte Count 與 Lower Address 的一致性、總資料量是否超過請求。帶資料但 Status ≠ SC 的 CplD 會當成資料送出 | `rtl/pcie_tl_rx.sv:325-329`, `:582-598` |
| G-11 | 所有 Message 一律靜默丟棄 | 不支援的 Message Code 屬 UR；Endpoint 須處理 Set_Slot_Power_Limit；只有 Vendor_Defined Type 1 與 Unlock 等可靜默丟棄 | `Type[4:3] = 10` 全部歸為 `K_MSG` 後丟棄，不區分 Message Code 與 routing，也不檢查是否為 4DW header | `rtl/pcie_tl_rx.sv:301`, `:601-608` |
| G-12 | 缺少規格要求的 Capability | PCIe Function 必須有 Power Management Capability；PCIe Capability Version 2 應有 Device Capabilities 2 / Control 2 等暫存器 | Capability 鏈只有 PCIe Capability (Next Pointer = 0)；0x64 的 Device Capabilities 2 與 0x68 的 Device Control 2 已實作 (供 Completion Timeout 使用，Device Status 2 讀 0)，其餘 Version 2 暫存器 (Link Capabilities 2 等) 讀 0；Link Control 為 RO | `rtl/pcie_tl_cfg_space.sv:159-176` |
| G-13 | 超長 TLP 使 RX 永久卡死 | 超過 MPS 的 TLP 為 Malformed，接收端須能回報並繼續 | Store-and-forward 需要整包進入 FIFO。一個 TLP 超過 `RX_FIFO_DEPTH` (預設 2048 DW) 而沒有 EOP 時，FIFO 滿、長度 FIFO 空，parser 永遠不會開始。遵守 credit 的對方不會觸發 (PD credit 只有 64)，但錯誤的對方可以 | `rtl/pcie_tl_rx.sv:114-115`, `:348-349` |
| G-14 | **[已修正，R-02]** Link down 後殘留的 target 讀回資料 | DL_Down 後所有進行中的交易須乾淨地終止 | Completer 在 `C_FETCH` 中遇到 `link_up` 掉下會回 `C_IDLE`，但已發出的 `tgt_rd` 仍會回 `tgt_rdata_valid`。若 link 很快恢復並開始新的 MRd，舊資料會被寫進新 Completion 的 buffer | `rtl/pcie_tl_completer.sv:141`, `:164-165` |

### 10.3 Low

| ID | 差異 | RTL 現況 | 位置 |
|---|---|---|---|
| G-15 | MRdLk 的 UR 回應型別 | 規格要求以 CplLk 回應，RTL 一律送 Cpl (Type `01010`)；收到 CplLk 則判為 Malformed 而非 Unexpected Completion | `rtl/pcie_tl_tx.sv:102-107`, `rtl/pcie_tl_rx.sv:296`, `:301` |
| G-16 | AtomicOp、DMWr、TLP Prefix 的處理 | 規格對不支援的 AtomicOp / DMWr 要求 UR，RTL 歸為 `K_BAD` 報 Malformed (Fatal) | `rtl/pcie_tl_rx.sv:291-293`, `:301` |
| G-17 | 可選的 Malformed 檢查未實作 | 不檢查：請求跨 4KB 邊界、BE 合法性 (Length>1 時 BE=0、Length=1 時 Last BE≠0、不連續 BE)、Cfg 的 Attr≠0、位址低於 4GB 卻用 4DW header | `rtl/pcie_tl_rx.sv:509-516` |
| G-18 | BAR hit 只看起始位址 | 起點在 BAR 內但超出 BAR 尾端的請求不會被拒絕，位址經遮罩後繞回 BAR 開頭 | `rtl/pcie_tl_rx.sv:317-318`, `:367`; `rtl/pcie_tl_completer.sv:132` |
| G-19 | Zero-length read 仍會讀 target | 規格允許回任意資料且不要求實際讀取，RTL 會對 target 發出一次讀取，遇到 read-to-clear 暫存器會有副作用 | `rtl/pcie_tl_completer.sv:116`, `:202-208` |
| G-20 | `req_len` 未防呆 | `req_len = 0` 會送出 Length 欄位為 0 (代表 1024 DW) 但沒有 payload 的 MWr；大於 1024 的值被截斷 | `rtl/pcie_tl_requester.sv:106-112`, `rtl/pcie_tl_pkg.sv:95-97` |
| G-21 | CfgWr0 的 Completion 使用舊的 Completer ID | Bus/Dev 的擷取與 `desc_q.cpl_id` 的鎖存在同一拍，第一次 CfgWr0 的 Completion 帶的是擷取前的值 (reset 後為 0)。規格對這一包的 ID 沒有明確規定，但多數實作使用新值 | `rtl/pcie_tl_completer.sv:100-106`, `:172` |
| G-22 | 沒有 Completer Abort / CRS 路徑 | Target port 沒有錯誤輸入，completer 永遠回 SC 或 UR | `rtl/pcie_tl_completer.sv:226-241` |
| G-23 | **[部分修正]** Status 暫存器的 RW1C 位元不完整 | 原本只實作 bit 13、12；G-03 修正後已加上 bit 15 (Detected Parity Error) 與 8 (Master Data Parity Error)。bit 14 (Signaled System Error)、11 (Signaled Target Abort) 仍不存在 | `rtl/pcie_tl_cfg_space.sv:73` |
| G-24 | Unexpected Completion 也會設 Received Master/Target Abort | `set_rcv_ur` / `set_rcv_ca` 在判斷是否為預期 Completion 之前就設定 | `rtl/pcie_tl_rx.sv:590-593` |
| G-25 | Data credit 截斷為 8 bit | `dcred = dcred9[7:0]`。Length 1021..1024 需要 256 credit，會被截成 0。預設 MPS 下這種 MWr 本來就是 Malformed，但把 `MPS_SUPPORTED` 設為 5 (4096B) 時會漏還 credit | `rtl/pcie_tl_rx.sv:496-497`, `rtl/pcie_tl_pkg.sv:64` |
| G-26 | Header credit 的緩衝估算沒有計入 digest | `CPL_BUDGET` 以每個 header 4 DW 計算，TD=1 時每個 TLP 實際多 1 DW | `rtl/pcie_tl_top.sv:126-128` |
| G-27 | Bus Number 改變後進行中的讀取會失敗 | Completion 比對使用目前的 `completer_id`。若 Host 在有 outstanding MRd 時改寫 Bus Number，原本的 Completion 會被判為 Unexpected | `rtl/pcie_tl_rx.sv:328` |
| G-28 | 收到保留型別的 Malformed TLP 不歸還 credit | 無法歸類所以不歸還。Malformed 是 Fatal 錯誤，實務上 Link 會被重置，影響有限 | `rtl/pcie_tl_rx.sv:500-507` |

### 10.4 驗證環境與規格的差異

以下不是 RTL 的問題，但會影響驗證結果的可信度，細節見 `docs/testplan.md`：

- `pcie_cfg_model` 的遮罩常數與 RTL 相同，屬於「照 RTL 寫的參考模型」，無法抓到 G-05、G-12、G-23 這類暫存器定義上的差異。
- Scoreboard 讀 Status 與 Device Status 時遮掉錯誤位元，RW1C 行為完全沒有被檢查。
- Scoreboard 把「Message 靜默丟棄」與「CfgWr0 的 Completion 用舊 Completer ID」當成預期行為。
- `pcie_rc_mem_rand_seq` 會對 Length > 2 的請求產生不連續的 BE，這在規格上是不合法的激勵。
