# PCIe Transaction Layer IP — UVM 驗證計畫 (Stage 1)

| 項目 | 內容 |
|---|---|
| DUT | `pcie_tl_top` (Endpoint、單一 Function、VC0、32-bit datapath) |
| 驗證環境 | `tb/tb_top.sv`、`tb/if/*.sv`、`tb/uvm/**` |
| 目標模擬器 | Synopsys VCS (UVM 1.2) |
| 撰寫角度 | 以 PCI Express Base Specification 的 Transaction Layer 要求為準，不是以現有測試為準 |
| 相關文件 | `docs/architecture.md` (架構、port、FSM、規格差異 G-xx) |

本計畫的「狀態」欄只反映靜態閱讀 `tb/uvm` 與 `rtl` 的結果。本階段沒有在 VCS 上執行任何模擬，覆蓋率數字需在 Stage 2 實測。

---

## 1. 驗證環境概觀

### 1.1 架構

```mermaid
flowchart LR
  subgraph ENV["pcie_tl_env"]
    VSEQR["pcie_tl_vseqr"]
    LA["pcie_link_agent<br/>(Root Complex + DLL 模型)"]
    RA["pcie_req_agent<br/>(應用端 requester)"]
    TA["pcie_tgt_agent<br/>(BAR0 記憶體 + 事件監看)"]
    SB["pcie_tl_scoreboard"]
    CM["pcie_cfg_model"]
    COV["pcie_tl_coverage"]
  end
  DUT["pcie_tl_top"]
  LA <-->|pcie_link_if| DUT
  RA <-->|pcie_req_if| DUT
  TA <-->|pcie_tgt_if| DUT
  LA -->|rx_ap / tx_ap| SB
  RA -->|req_ap / cpl_ap| SB
  TA -->|tgt_ap / evt_ap| SB
  SB --- CM
  LA --> COV
  RA --> COV
  VSEQR -.-> LA
  VSEQR -.-> RA
```

### 1.2 元件

| 元件 | 檔案 | 功能 |
|---|---|---|
| `pcie_link_agent` | `tb/uvm/link_agent/*` | 扮演 Root Complex 與 DLL。Driver 把 `pcie_tlp_item` 打包成 DW stream 送進 `rx_*`，預設遵守 DUT 宣告的 credit；提供 `fc_*_limit` 並在隨機延遲後歸還 credit (模擬 UpdateFC)；隨機化 `tx_ready`。Monitor 重組雙向 TLP，並用獨立的計數器檢查 DUT 的 TX 是否遵守 credit，以及 `rx_ready` 是否不當掉下 |
| `pcie_link_sequencer` | `tb/uvm/link_agent/pcie_link_sequencer.sv` | 配置 RC 端 Tag、把 DUT 送出的 Completion 依 Tag 分發 (`wait_cpl`)、把 DUT 送出的請求放進 `req_mbx` 給 responder |
| `pcie_req_agent` | `tb/uvm/req_agent/pcie_req_agent.sv` | 驅動 `req_*` / `wd_*`，隨機化 `cpl_ready`；Monitor 送出請求與 Completion item |
| `pcie_tgt_agent` | `tb/uvm/tgt_agent/pcie_tgt_agent.sv` | 反應式 BAR0 記憶體，隨機 ready 與讀取延遲；Monitor 送出 target 寫入與 `err_*` 事件 |
| `pcie_tl_scoreboard` | `tb/uvm/env/pcie_tl_scoreboard.sv` | 端到端預測與比對，見 1.3 |
| `pcie_cfg_model` | `tb/uvm/env/pcie_cfg_model.sv` | Configuration Space 參考模型 |
| `pcie_mem_model` | `tb/uvm/common/pcie_tl_cfg.sv` | 稀疏 DW 記憶體，用於 Host 記憶體、BAR0 記憶體、scoreboard 的 shadow |
| `pcie_tl_coverage` | `tb/uvm/env/pcie_tl_coverage.sv` | 4 個 covergroup，見第 5 節 |
| SVA | `tb/if/pcie_link_if.sv`, `pcie_req_if.sv`, `pcie_tgt_if.sv` | Stream 協定斷言：stall 時資料穩定、TX 無 bubble、SOP/EOP framing、無 X、`cpl_last` 只在 `cpl_eop` 出現、target 位址對齊 |

### 1.3 Scoreboard 的檢查內容

| 方向 | 檢查 |
|---|---|
| RC → DUT MWr | Target 寫入的位址、資料、BE、順序；BAR miss 計為 UR；超過 MPS 計為 Malformed |
| RC → DUT MRd | CplD 的 Requester ID、Completer ID、TC/Attr、BCM、Status、Length ≤ MPS、Byte Count 序列、Lower Address 序列、中間 Completion 結束在 64B 邊界、資料 (允許請求當下或目前的 shadow 值) |
| RC → DUT Cfg | CfgRd 的值 (經 mask)、CfgWr 回 Cpl SC、模型同步更新 |
| RC → DUT 其他 NP | 必須回 Cpl UR；MRd 的 UR 另檢查 Byte Count 與 Lower Address |
| App → DUT → RC | MWr / MRd 的 Requester ID、位址、Length、BE、3DW/4DW 選擇、TC/Attr/TD/EP = 0、payload；MRd 不得越過較早的 MWr |
| RC → DUT → App | Completion 的 Status、Byte Count、Lower Address、`last`、資料；讀取完成時總 DW 數 |
| 事件 | `err_malformed`、`err_ur`、`err_unexp_cpl` 的次數與預測相符 |
| 結束時 | 沒有未完成的預期項目 |

### 1.4 現有測試

| 測試 | Virtual sequence | 內容 |
|---|---|---|
| `pcie_tl_enum_test` | `pcie_enum_vseq` | 列舉、BAR sizing、設定 MPS、讀 DW 0..23、Interrupt Line 的 byte 寫入、寫 RO 暫存器 |
| `pcie_tl_rc_mem_test` | `pcie_rc_mem_vseq` | RC 對 BAR0 隨機 MWr / MRd |
| `pcie_tl_mps128_test` | `pcie_mixed_vseq` | MPS 設為 128B 的雙向混合流量 |
| `pcie_tl_app_dma_test` | `pcie_app_dma_vseq` | 應用端隨機 MWr / MRd，Host responder 在 RCB 分割並跨 Tag 交錯 |
| `pcie_tl_mixed_test` | `pcie_mixed_vseq` | 雙向同時 |
| `pcie_tl_fc_stress_test` | `pcie_mixed_vseq` | 極少的對方 credit、慢速歸還、各介面重度 back-pressure |
| `pcie_tl_ur_test` | `pcie_ur_vseq` | BAR miss、64-bit 位址、IO、Cfg1、MRdLk、Function 1、Message、MSE=0 |
| `pcie_tl_err_test` | `pcie_err_vseq` | 超過 MPS、payload 過短 / 過長、帶資料的 MRd、保留 Type、Unexpected Completion |
| `pcie_tl_app_ur_test` | `pcie_app_ur_vseq` | 應用端讀取被 Host 回 UR |

### 1.5 現有環境的限制

這些限制會讓某些規格違反無法被偵測，應在 Stage 2 修正：

| 編號 | 限制 | 影響 |
|---|---|---|
| E-1 | `pcie_cfg_model` 的寫入遮罩、reset 值與 RTL 的常數完全相同 | 暫存器定義若偏離規格，模型會跟著錯。需要一份依規格獨立撰寫的欄位屬性表 |
| E-2 | 讀 Status 與 Device Status 時錯誤位元被 mask 掉 | RW1C 與錯誤記錄完全沒有檢查 |
| E-3 | Scoreboard 把 Message 一律靜默丟棄視為正確 | 無法發現 G-11 |
| E-4 | Scoreboard 預期 CfgWr0 的 Completion 使用舊的 Completer ID | 把 RTL 的行為 (G-21) 寫進了參考模型 |
| E-5 | `pcie_rc_mem_rand_seq` 對 Length > 1 的請求隨機產生 BE，包含不連續的組合 | Length ≥ 3 (或 2 DW 非 QW 對齊) 的不連續 BE 在規格上不合法，屬於無效激勵 |
| E-6 | `pcie_tlp_item` 的 `td`、`ep`、`force_4dw`、`bcm` 欄位沒有任何 sequence 使用 | TD / EP / 4DW 的情境完全沒有被測到 |
| E-7 | Scoreboard 忽略 `ep`，也沒有 Completion Timeout 的模型 | 已補：G-03 (MWr 丟棄、CfgWr0 UR、CplD `poisoned`、`EV_POISONED`)；G-02 (`write_cto`：逾時時間窗、誤逾時、隔離期 Tag 重用、遲到 Completion 視為 Unexpected) |
| E-8 | 沒有任何 sequence 操作 `link_up` 或在流量中 reset | Link down 與 reset 行為未驗證 |
| E-9 | Ordering 只檢查「MRd 不越過較早的 MWr」 | Completion 與 Posted、Completion 與 NP 之間的規則沒有檢查 |
| E-10 | Host responder 不會產生 CA、CRS、保留 Status，也不會回資料量錯誤的 Completion | `cg_app_cpl` 的 `ca` bin 無法被打到 |
| E-11 | 所有 covergroup 都以 TLP 為單位取樣 | FSM 轉移、credit 計數器數值、FIFO 水位等內部狀態沒有覆蓋 |

---

## 2. 功能與測試對應表

欄位說明：

- **優先度**：P1 為首次 sign-off 必須，P2 為應該完成，P3 為有餘力再做。
- **檢查方式**：SB = scoreboard，SVA = 斷言，MON = link monitor 的 credit 檢查，SEQ = sequence 內自我檢查，DIR = 需新增 directed test。
- **狀態**：依現有測試判定。「部分」表示隨機流量有機會碰到但沒有保證，或只檢查了一部分。

### 2.1 Configuration Space (TL-CFG)

| ID | 功能 / 規格要求 | 優先度 | 檢查方式 | Coverage 項目 | 狀態 |
|---|---|---|---|---|---|
| TL-CFG-001 | CfgRd0 讀 Vendor / Device ID、Class Code、Header Type | P1 | SB + SEQ | `cg_rx.cp_cfgreg` | 已由 `pcie_tl_enum_test` 覆蓋 |
| TL-CFG-002 | BAR0 sizing：寫全 1 後讀回大小遮罩，低 4 bit 為型別 | P1 | SEQ | `cp_cfgreg.bar0` | 已由 `pcie_tl_enum_test` 覆蓋 |
| TL-CFG-003 | Command 的 MSE / BME 可讀寫，保留位元維持 0 | P1 | SB | `cg_cfg.x_reg_be` (新增) | 部分：只寫過 `0x6` 與 `0x4` |
| TL-CFG-004 | CfgWr0 的 byte enable：每個 byte 獨立、BE = 0 不改變任何值 | P1 | SB | `cg_cfg.x_reg_be` (新增) | 部分：`pcie_tl_enum_test` 只對 Interrupt Line 測了 2 種 BE |
| TL-CFG-005 | RO 暫存器寫入無效且回 SC | P2 | SB | `cg_cfg.cp_ro_write` (新增) | 部分：只測了 DW 0 |
| TL-CFG-006 | Capability 鏈：Status.Cap List = 1、Cap Pointer = 0x40、PCIe Cap ID = 0x10 | P1 | SB + SEQ | `cp_cfgreg.cap` | 已由 `pcie_tl_enum_test` 覆蓋 |
| TL-CFG-007 | Device Control 的 MPS 可設定，超過 Supported 時的行為 | P1 | SB | `cg_cfg.cp_mps_prog` (新增) | 部分：`pcie_tl_mps128_test` 測 128B，沒有測超過 Supported 的值 |
| TL-CFG-008 | Status 的 RW1C 位元 (Received Master / Target Abort) | P1 | DIR + SB | `cg_cfg.cp_rw1c` (新增) | 未覆蓋 (E-2) |
| TL-CFG-009 | Device Status 的 RW1C 位元 (Cor / NF / Fatal / UR Detected) | P1 | DIR + SB | `cg_cfg.cp_rw1c` (新增) | 未覆蓋 (E-2) |
| TL-CFG-010 | 錯誤設定與 RW1C 清除同拍發生時，設定優先 | P2 | DIR | `cg_cfg.cp_set_clr_race` (新增) | 未覆蓋 |
| TL-CFG-011 | 未實作的 offset 與 Extended Config Space (≥ 0x100) 讀 0 | P2 | SB | `cg_cfg.cp_reg_range` (新增) | 部分：只讀到 DW 23 |
| TL-CFG-012 | 每次 CfgWr0 擷取 Bus / Device Number，之後的 Completer ID、Requester ID 使用新值 | P1 | SB | `cg_cfg.cp_bus_change` (新增) | 部分：只擷取過一次固定值 |
| TL-CFG-013 | CfgRd0 / CfgWr0 對 Function ≠ 0 回 UR，且不產生副作用 | P1 | SB + SEQ | `cg_rx.x_cfg_func` (新增) | 部分：`pcie_tl_ur_test` 只測 CfgRd0 |
| TL-CFG-014 | Cfg 請求的 Length ≠ 1 或 TC ≠ 0 為 Malformed | P2 | SB | `cg_err.cp_malformed_kind` (新增) | 未覆蓋：scoreboard 有預測邏輯但沒有 sequence 產生 |
| TL-CFG-015 | Reset 後的預設值 (Device Control = 0x2810 等) | P1 | SB | — | 已由 `pcie_tl_enum_test` 覆蓋 |
| TL-CFG-016 | DL_Down 後 Configuration Space 回預設值 | P2 | DIR | `cg_link.cp_down_phase` (新增) | 未覆蓋；RTL 不支援 (G-04) |

### 2.2 Completer：Memory (TL-MEM)

| ID | 功能 / 規格要求 | 優先度 | 檢查方式 | Coverage 項目 | 狀態 |
|---|---|---|---|---|---|
| TL-MEM-001 | MWr 3DW header，Length 1..MPS，資料與 BE 正確寫入 | P1 | SB | `cg_rx.x_mem_len` | 已由 `pcie_tl_rc_mem_test` 覆蓋 |
| TL-MEM-002 | MWr First / Last BE 的所有合法組合 | P1 | SB | `cg_rx.x_mem_fbe`、`x_len_be_legal` (新增) | 部分：隨機，且混有不合法組合 (E-5) |
| TL-MEM-003 | MRd 回單一 CplD：Byte Count、Lower Address、資料 | P1 | SB | `cg_tx_cpl` | 已由 `pcie_tl_rc_mem_test` 覆蓋 |
| TL-MEM-004 | MRd 在 MPS 邊界分割，每包 ≤ MPS，中間包結束在 RCB 邊界 | P1 | SB | `cg_tx_cpl.cp_split`、`cp_len` | 已由 `pcie_tl_rc_mem_test`、`pcie_tl_mps128_test` 覆蓋 |
| TL-MEM-005 | 分割時 Byte Count 遞減、Lower Address 序列 | P1 | SB | `cg_tx_cpl.cp_la` | 已由 `pcie_tl_rc_mem_test` 覆蓋 |
| TL-MEM-006 | Length 欄位 0 (1024 DW) 的 MRd，Byte Count 4096 編碼為 0 | P1 | SB + DIR | `cg_rx.cp_len.max` (新增) | 未覆蓋：`max_rd_len` = 256 |
| TL-MEM-007 | Zero-length read (Length 1、First BE 0) | P1 | SB | `cg_rx.x_zero_len` (新增) | 部分：隨機 |
| TL-MEM-008 | Zero-length write | P2 | SB | `cg_rx.x_zero_len` (新增) | 部分：隨機 |
| TL-MEM-009 | Completion 複製 Requester ID、Tag、TC、Attr | P1 | SB | `cg_rx.cp_tc`、`cp_attr` (新增) | 部分：`mk()` 把 TC、Attr 固定為 0 |
| TL-MEM-010 | 4DW header 的 MWr / MRd | P2 | SB | `cg_rx.cp_addr64` | 部分：只有位址 ≥ 4GB 的 UR 情境 |
| TL-MEM-011 | BAR 邊界：第一個與最後一個 DW、剛好結束在 BAR 尾端 | P1 | SB | `cg_rx.cp_bar_pos` (新增) | 部分：隨機 |
| TL-MEM-012 | Target 介面 back-pressure 與讀取延遲 | P1 | SB + SVA | `cg_tgt.cp_lat` (新增) | 已由 `pcie_tl_fc_stress_test` 覆蓋 |
| TL-MEM-013 | 讀取期間同位址被寫入 (讀寫順序) | P2 | SB | — | 部分：scoreboard 接受新舊兩種值，檢查偏鬆 |
| TL-MEM-014 | Poisoned MWr (EP = 1) 不得寫入 | P1 | DIR + SB | `cg_rx.cp_ep` (新增) | 已覆蓋：`pcie_tl_poison_test` |
| TL-MEM-015 | 帶 TD = 1 的請求，digest 被忽略且功能正常 | P1 | DIR + SB | `cg_rx.x_kind_td` (新增) | 未覆蓋 (E-6) |

### 2.3 Requester 與收到的 Completion (TL-REQ、TL-CPL)

| ID | 功能 / 規格要求 | 優先度 | 檢查方式 | Coverage 項目 | 狀態 |
|---|---|---|---|---|---|
| TL-REQ-001 | 應用端 MWr：header 欄位、payload、3DW/4DW 選擇 | P1 | SB | `cg_app_req.x_wr_len`、`x_wr_a64` | 已由 `pcie_tl_app_dma_test` 覆蓋 |
| TL-REQ-002 | 應用端 MRd：header 欄位、Tag 配置 | P1 | SB | `cg_app_req` | 已由 `pcie_tl_app_dma_test` 覆蓋 |
| TL-REQ-003 | Tag 唯一性：outstanding 的 Tag 不得重複使用 | P1 | SB | `cg_req.cp_outstanding` (新增) | 部分：有檢查，但同時 outstanding 的數量很少 |
| TL-REQ-004 | Tag 用盡 (32 筆) 時阻擋 MRd，釋放後可重用 | P1 | DIR + SB | `cg_req.cp_outstanding.full` (新增) | 未覆蓋 |
| TL-REQ-005 | Completion 緩衝預留：額度不足時阻擋 MRd | P1 | DIR + MON | `cg_req.cp_rsv_block` (新增) | 未覆蓋 |
| TL-REQ-006 | Bus Master Enable = 0 時不得發出請求 | P1 | DIR | `cg_req.cp_bme` (新增) | 未覆蓋 |
| TL-REQ-007 | MRd 長度不超過 Max_Read_Request_Size | P2 | DIR | `cg_req.x_len_mrrs` (新增) | 未覆蓋；RTL 不支援 (G-06) |
| TL-REQ-008 | MWr payload 與 header 的相對時序 (payload 先到、後到、中間有間隔) | P2 | SB | `cg_req.cp_wd_phase` (新增) | 部分：有 `data_gaps`，沒有 payload 先到 |
| TL-REQ-009 | Requester ID 使用擷取到的 Bus / Device | P1 | SB | — | 已由 `pcie_tl_app_dma_test` 覆蓋 |
| TL-REQ-010 | Completion Timeout | P2 | DIR | `pcie_tl_scoreboard::cg_cto` / `cg_cto_after` | 已覆蓋：`pcie_tl_cpl_timeout_test`、`pcie_adv_cto_test` |
| TL-CPL-001 | 單一 CplD 完成一筆讀取，資料送達應用端並釋放 Tag | P1 | SB | `cg_app_cpl` | 已由 `pcie_tl_app_dma_test` 覆蓋 |
| TL-CPL-002 | 多個 CplD (在 RCB 分割)，`cpl_last` 只在最後一包 | P1 | SB + SVA | `cg_app_cpl.x_sts_last` | 已由 `pcie_tl_app_dma_test` 覆蓋 |
| TL-CPL-003 | 不同 Tag 的 Completion 交錯到達 | P1 | SB | `cg_cpl.cp_interleave` (新增) | 部分：responder 會交錯，但沒有覆蓋點 |
| TL-CPL-004 | UR Completion：送達應用端、釋放 Tag、設 Received Master Abort | P1 | SB | `cg_app_cpl.cp_status.ur` | 部分：`pcie_tl_app_ur_test` 沒有檢查 Status 暫存器 |
| TL-CPL-005 | CA Completion：設 Received Target Abort | P1 | DIR + SB | `cg_app_cpl.cp_status.ca` | 未覆蓋 (E-10) |
| TL-CPL-006 | CRS 或保留 Status 的 Completion | P2 | DIR | `cg_app_cpl.cp_status` (擴充) | 未覆蓋 |
| TL-CPL-007 | Unexpected Completion：Tag 非 outstanding | P1 | SB | `cg_err.cp_unexp_kind` (新增) | 已由 `pcie_tl_err_test` 覆蓋 |
| TL-CPL-008 | Unexpected Completion：Requester ID 不符、Tag[7:5] ≠ 0、Tag 釋放後的重複 Completion | P1 | DIR + SB | `cg_err.cp_unexp_kind` (新增) | 未覆蓋 |
| TL-CPL-009 | Byte Count 欄位 0 解碼為 4096 | P2 | DIR + SB | `cg_cpl.cp_bc` (新增) | 未覆蓋 |
| TL-CPL-010 | Poisoned CplD (EP = 1) | P1 | DIR | `cg_rx.cp_ep` (新增) | 已覆蓋：`pcie_tl_poison_test` |
| TL-CPL-011 | Completion 資料量與請求不符 | P2 | DIR | `cg_err.cp_cpl_len_err` (新增) | 未覆蓋；RTL 不檢查 (G-10) |
| TL-CPL-012 | 帶 TD = 1 的 Cpl 與 CplD | P1 | DIR + SB | `cg_rx.x_kind_td` (新增) | 未覆蓋；Cpl 的情況有 bug (G-01) |
| TL-CPL-013 | 應用端 `cpl_ready` back-pressure | P1 | SB + SVA | — | 已由 `pcie_tl_fc_stress_test` 覆蓋 |

### 2.4 Flow Control 與 Ordering (TL-FC、TL-ORD)

| ID | 功能 / 規格要求 | 優先度 | 檢查方式 | Coverage 項目 | 狀態 |
|---|---|---|---|---|---|
| TL-FC-001 | TX 在 credit 不足時不得送出 (P、NP、Cpl 各自獨立) | P1 | MON | `cg_fc.cp_block_type` (新增) | 已由 `pcie_tl_fc_stress_test` 覆蓋 |
| TL-FC-002 | CREDITS_CONSUMED 的計算：header 1、data `ceil(len/4)` | P1 | MON | `cg_fc.cp_data_cred` (新增) | 已由 `pcie_tl_fc_stress_test` 覆蓋 |
| TL-FC-003 | 無限 credit 旗標 (各類別、header 與 data 的各種組合) | P2 | MON | `cg_fc.cp_inf` (新增) | 部分：只用了 2 種組合 |
| TL-FC-004 | 8-bit / 12-bit 計數器 modulo 回繞後 gating 仍正確 | P1 | MON + DIR | `cg_fc.cp_wrap` (新增) | 未覆蓋：流量太短 |
| TL-FC-005 | RX 宣告的初始 credit 等於參數 | P1 | SEQ | — | 部分：driver 有使用，沒有明確檢查 |
| TL-FC-006 | RX credit 歸還：P 在消耗後、NP 在 completer 取走後，數量正確 | P1 | MON + 新增 checker | `cg_fc.cp_release` (新增) | 部分：只間接經由「RC 不會被卡住」驗證 |
| TL-FC-007 | 對方遵守 credit 時 `rx_ready` 不會掉下 | P1 | MON | — | 已由所有測試覆蓋 (`check_rx_no_stall`) |
| TL-FC-008 | 同一拍多個 credit 歸還事件 | P2 | 新增 checker | `cg_fc.cp_simul_release` (新增) | 未覆蓋 |
| TL-FC-009 | Completion credit 宣告為無限 | P1 | 審查 | — | 介面沒有對應訊號，需在整合文件註明 |
| TL-FC-010 | 對方違反 credit (Receiver Overflow) | P3 | DIR | `cg_fc.cp_overflow` (新增) | 未覆蓋 |
| TL-FC-011 | Malformed TLP 的 credit 處理 | P2 | MON | — | 部分：driver 以 RTL 的行為為準 |
| TL-ORD-001 | MRd 不得越過較早被接受的 MWr | P1 | SB | `cg_ord.cp_np_behind_p` (新增) | 已由 `pcie_tl_mixed_test` 覆蓋 |
| TL-ORD-002 | Completion 不得越過較早的 MWr | P1 | SB (需擴充) | `cg_ord.cp_cpl_behind_p` (新增) | 未覆蓋 (E-9) |
| TL-ORD-003 | NP 被 credit 擋住時 Completion 仍可送出 | P1 | DIR | `cg_ord.cp_cpl_pass_np` (新增) | 部分：`pcie_tl_fc_stress_test` 可能發生，沒有檢查 |
| TL-ORD-004 | Completion 被 credit 擋住時 NP 可送出 | P2 | DIR | `cg_ord.cp_np_pass_cpl` (新增) | 部分：同上 |
| TL-ORD-005 | 同一請求的多個 Completion 依位址遞增順序送出 | P1 | SB | — | 已由 `pcie_tl_rc_mem_test` 覆蓋 |
| TL-ORD-006 | Posted 被擋住時不造成死結 | P1 | DIR + 逾時 | `cg_ord.cp_p_blocked` (新增) | 未覆蓋 (G-08) |

### 2.5 錯誤處理、Link 與介面 (TL-ERR、TL-LNK、TL-IF)

| ID | 功能 / 規格要求 | 優先度 | 檢查方式 | Coverage 項目 | 狀態 |
|---|---|---|---|---|---|
| TL-ERR-001 | MRd BAR miss 回 Cpl UR，Byte Count 與 Lower Address 正確 | P1 | SB | `cg_tx_cpl.cp_status.ur` | 已由 `pcie_tl_ur_test` 覆蓋 |
| TL-ERR-002 | MWr BAR miss 丟棄並記錄 UR | P1 | SB | `cg_err.cp_ur_kind` (新增) | 已由 `pcie_tl_ur_test` 覆蓋 |
| TL-ERR-003 | IO、Cfg Type 1、MRdLk 回 UR | P1 | SB | `cg_err.cp_ur_kind` (新增) | 已由 `pcie_tl_ur_test` 覆蓋 |
| TL-ERR-004 | MRdLk 的 UR 以 CplLk 回應 | P3 | SB (需擴充) | — | 未覆蓋；RTL 不支援 (G-15) |
| TL-ERR-005 | MSE = 0 時 Memory 請求為 UR | P1 | SB + SEQ | `cg_err.cp_ur_kind` (新增) | 已由 `pcie_tl_ur_test` 覆蓋 |
| TL-ERR-006 | 位址高 32 bit 非 0 的請求對 32-bit BAR 為 UR | P1 | SB | `cg_rx.cp_addr64` | 已由 `pcie_tl_ur_test` 覆蓋 |
| TL-ERR-007 | UR 設定 Device Status 並在致能時送 ERR_NONFATAL | P2 | DIR | `cg_err.x_ur_enable` (新增) | 未覆蓋；Message 部分 RTL 不支援 (G-05) |
| TL-ERR-008 | Malformed：payload 長度與 Length 不符，且無副作用 | P1 | SB | `cg_rx.cp_err` | 已由 `pcie_tl_err_test` 覆蓋 |
| TL-ERR-009 | Malformed：MWr 超過 MPS | P1 | SB | `cg_err.cp_malformed_kind` (新增) | 已由 `pcie_tl_err_test` 覆蓋 |
| TL-ERR-010 | Malformed：CplD 超過 MPS | P2 | DIR + SB | `cg_err.cp_malformed_kind` (新增) | 未覆蓋 |
| TL-ERR-011 | Malformed：保留的 Fmt / Type | P1 | SB | `cg_rx.cp_err` | 已由 `pcie_tl_err_test` 覆蓋 |
| TL-ERR-012 | Malformed：截斷的 header、1-DW 封包、缺少 SOP | P2 | DIR | `cg_err.cp_malformed_kind` (新增) | 未覆蓋 |
| TL-ERR-013 | Malformed 之後 DUT 能繼續正常運作 | P1 | SB | — | 已由 `pcie_tl_err_test` 覆蓋 |
| TL-ERR-014 | Malformed 設定 Fatal Error Detected | P2 | DIR | `cg_cfg.cp_rw1c` (新增) | 未覆蓋 (E-2) |
| TL-ERR-015 | Message 的處理 (依 Message Code) | P2 | SB (需擴充) | `cg_rx.cp_msg_code` (新增) | 部分：只測 Vendor Defined 且預期靜默丟棄 (E-3) |
| TL-ERR-016 | 可選檢查：跨 4KB、不合法 BE、4DW 用於低位址 | P3 | DIR | `cg_err.cp_optional` (新增) | 未覆蓋 |
| TL-LNK-001 | Reset 後所有輸出為已知值，`link_up` 前不送 TLP | P1 | SVA | — | 部分：有無 X 的斷言 |
| TL-LNK-002 | `link_up` 於 idle 時掉下再恢復，功能正常 | P1 | DIR | `cg_link.cp_down_phase` (新增) | 未覆蓋 (E-8) |
| TL-LNK-003 | `link_up` 於 RX 封包中途掉下 | P1 | DIR | `cg_link.cp_down_phase` (新增) | 未覆蓋 |
| TL-LNK-004 | `link_up` 於 TX 封包中途掉下 | P1 | DIR | `cg_link.cp_down_phase` (新增) | 未覆蓋 |
| TL-LNK-005 | `link_up` 掉下時有 outstanding 讀取，恢復後 Tag 可重用 | P1 | DIR | `cg_link.x_down_outstanding` (新增) | 未覆蓋 |
| TL-LNK-006 | `link_up` 掉下後 credit 計數器回初值 | P1 | DIR + MON | — | 未覆蓋 |
| TL-LNK-007 | 流量進行中 `rst_n` 觸發 | P2 | DIR | — | 未覆蓋 |
| TL-IF-001 | TX stream：stall 時穩定、無 bubble、SOP/EOP framing | P1 | SVA | — | 已由所有測試覆蓋 |
| TL-IF-002 | RX stream：連續封包 (EOP 後緊接 SOP)、封包內有間隔 | P1 | SB | `cg_rx.cp_gap` (新增) | 部分：有激勵，沒有覆蓋點 |
| TL-IF-003 | 應用端 Completion stream：stall 時穩定、`cpl_last` 蘊含 `cpl_eop` | P1 | SVA | — | 已由所有測試覆蓋 |
| TL-IF-004 | Target 介面：stall 時穩定、位址對齊 | P1 | SVA | — | 已由所有測試覆蓋 |
| TL-IF-005 | 狀態輸出 `cfg_*` 與暫存器內容一致 | P2 | 新增 SVA / SB | — | 未覆蓋 |

### 2.6 統計

| 狀態 | 項數 |
|---|---|
| 已由現有測試覆蓋 | 33 |
| 部分覆蓋 | 27 |
| 未覆蓋 | 38 |
| 不適用 (TL-FC-009，介面上無對應訊號) | 1 |
| 合計 | 99 |

未覆蓋的 38 項中，有 9 項對應到 RTL 尚未支援或有 bug 的規格要求 (狀態欄已標示)。

---

## 3. Corner Cases

「RTL 判定」欄是閱讀程式碼後的判斷，尚未經模擬確認：

- **正確**：程式碼的行為符合規格。
- **有差異**：行為與規格不同，附 `architecture.md` 的差異編號。
- **有風險**：規格上屬違規輸入或未定義，但 RTL 的反應可能造成卡死或資料錯誤。

### 3.1 長度與編碼

| ID | 情境 | 規格預期 | RTL 判定 | 現有測試 |
|---|---|---|---|---|
| CC-01 | RC 發出 Length 欄位 = 0 的 MRd (1024 DW)，起點在 BAR offset 0 | 回傳共 4096 byte，第一個 CplD 的 Byte Count 欄位為 0 | 正確。`field_to_len` 把 0 轉成 1024，`bc_rem[11:0]` 自然得到 0 (`pcie_tl_completer.sv:235`) | 未覆蓋 |
| CC-02 | 應用端讀取的 Completion 帶 Byte Count 欄位 0 | 解讀為 4096 | 正確 (`pcie_tl_rx.sv:282`)。但能產生這種 Completion 的請求會遇到 CC-21 | 未覆蓋 |
| CC-03 | Zero-length read：Length 1、First BE 0000 | 回 1 DW 的 CplD，Byte Count 1，Lower Address[1:0] 0，資料內容不拘 | 有差異 (G-19)：欄位正確，但仍對 target 發出一次讀取 | 部分 (隨機) |
| CC-04 | Zero-length write：MWr Length 1、First BE 0000 | 不改變任何資料 | 正確：送出 `tgt_wr_be = 0` 的寫入，由 target 自行忽略 | 部分 (隨機) |
| CC-05 | 1-DW 請求的不連續 First BE (0101、1001、1010、1011、1101) | 合法。Byte Count 為最低到最高有效 byte 的跨度 | 正確 (`pcie_tl_pkg.sv:146-154` 的 `casez`) | 部分 (隨機) |
| CC-06 | Length ≥ 3 的請求帶不連續 BE，或 Length > 1 而 First BE = 0 | 不合法，接收端可選擇報 Malformed | 有差異 (G-17)：不檢查，照樣執行。MRd 的 Byte Count 只看前導與尾端的 0 | 現有隨機 sequence 會產生這類激勵並視為合法 (E-5) |
| CC-07 | Length 1 而 Last BE ≠ 0 | 不合法 | 有差異 (G-17)：Last BE 被忽略 | 未覆蓋 |
| CC-08 | MWr Length 剛好等於 MPS，以及 MPS + 1 | 前者正常，後者 Malformed 且不得寫入任何資料 | 正確 (`pcie_tl_rx.sv:513`) | 部分：測了 MPS + 4，等於 MPS 靠隨機 |
| CC-09 | 流量進行中改寫 Device Control 的 MPS | 新值對之後的 TLP 生效 | 正確，`mps` 為組合輸出。進行中的 MRd 分割會在下一個 chunk 改用新值 | 未覆蓋 |
| CC-10 | MPS 寫入超過 `MPS_SUPPORTED` 的值 | 規格未定義 | 以 `MPS_SUPPORTED` 生效，但讀回的是寫入值 (`pcie_tl_cfg_space.sv:183`) | 未覆蓋 |

### 3.2 位址與邊界

| ID | 情境 | 規格預期 | RTL 判定 | 現有測試 |
|---|---|---|---|---|
| CC-11 | 請求剛好結束在 4KB 邊界 (`addr[11:0] + len×4 = 0x1000`) | 合法 | 正確 | 部分 (隨機) |
| CC-12 | 請求跨越 4KB 邊界 | 不合法，接收端可選擇報 Malformed | 有差異 (G-17、G-18)：不檢查。BAR 為 4KB 時位址繞回 BAR 開頭 | 未覆蓋 (item 的 constraint 禁止) |
| CC-13 | BAR0 的第一個 DW 與最後一個 DW | 正常存取 | 正確 | 部分 (隨機) |
| CC-14 | 位址為 BAR base − 4 與 BAR base + size | UR | 正確 | 部分：`pcie_tl_ur_test` 用的是較遠的位址 |
| CC-15 | 64-bit 位址，低 32 bit 落在 BAR0 範圍 | UR (32-bit BAR 不解碼高位) | 正確 (`pcie_tl_rx.sv:317`) | 已由 `pcie_tl_ur_test` 覆蓋 |
| CC-16 | 位址低於 4GB 卻使用 4DW header | 發送端違規，接收端可選擇報 Malformed | 有差異 (G-17)：當成正常請求處理 | 未覆蓋 (`force_4dw` 未使用) |
| CC-17 | BAR0 尚未設定 (base = 0) 而 MSE = 1 | 位址 0 起的請求會命中 | 正確，符合規格但值得確認 | 未覆蓋 |
| CC-18 | MRd 從非 MPS 對齊的位址開始，長度跨過多個 MPS 邊界 | 第一包到下一個邊界為止，之後每包 ≤ MPS，所有中間包結束在 RCB 邊界 | 正確 (`pcie_tl_completer.sv:90-92`, `:219`) | 已由 `pcie_tl_rc_mem_test` 覆蓋 |
| CC-19 | Host 的 Completion 在每個 64B RCB 分割，第一包只有 1 DW | 全部收下並依序送給應用端 | 正確 | 部分：responder 會隨機分割，沒有保證最細的分割 |

### 3.3 Flow Control 與資源

| ID | 情境 | 規格預期 | RTL 判定 | 現有測試 |
|---|---|---|---|---|
| CC-20 | Header credit 計數器 (8-bit) 與 data credit 計數器 (12-bit) 回繞 | Modulo 運算下 gating 仍正確 | 正確 (`pcie_tl_pkg.sv:162-174`) | 未覆蓋：需要超過 256 個同類 TLP 或 4096 個 data credit |
| CC-21 | 應用端在沒有其他 outstanding 讀取時發出很大的 MRd | Endpoint 必須能收下所有 Completion | 有差異 (G-09)：不受預留限制，應用端收得慢時 `rx_ready` 會掉下 | 未覆蓋 (`max_rd_len` = 128) |
| CC-22 | 同一拍 Malformed NP 丟棄完成與 completer 取走另一個 NP | 兩者的 credit 都要歸還 | 正確 (`pcie_tl_rx.sv:700-707`) | 未覆蓋 |
| CC-23 | 對方的 PD credit 剛好等於一個 MPS 的 payload，以及少 1 | 前者可送，後者必須等 | 正確 | 已由 `pcie_tl_fc_stress_test` 覆蓋 (`init_pd` = 16) |
| CC-24 | 32 個 Tag 全部 outstanding | 不得再發出 MRd，MWr 不受影響；Tag 釋放後可立即重用 | 正確 (`pcie_tl_requester.sv:87-96`, `:149-151`) | 未覆蓋 |
| CC-25 | Tag 釋放與新 MRd 被接受發生在同一拍 | Tag 表正確更新，預留量加減同時生效 | 正確 (`pcie_tl_requester.sv:324-371`)。兩者不可能是同一個 Tag，因為釋放中的 Tag 當拍仍為 outstanding | 未覆蓋 |
| CC-26 | 對方不遵守 credit，RX 緩衝被塞滿 | Receiver Overflow，屬 Flow Control Protocol Error | 有風險：`rx_ready` 掉下形成 back-pressure，不回報任何錯誤 | 未覆蓋 (`obey_dut_credits` 沒有測試設為 0) |
| CC-27 | 單一 TLP 長度超過 `RX_FIFO_DEPTH` | Malformed | 有風險 (G-13)：RX 永久卡死 | 未覆蓋 |
| CC-28 | 應用端 MWr 的 `req_len` 超過 `P_DATA_DEPTH`，或 `wd_last` 位置與 `req_len` 不符 | 發送端責任 | 有風險 (G-07)：前者使 TX 永久卡死，後者送出錯位的 payload | 未覆蓋 |

### 3.4 TLP 屬性與特殊欄位

| ID | 情境 | 規格預期 | RTL 判定 | 現有測試 |
|---|---|---|---|---|
| CC-29 | MWr、MRd、CfgWr0、CplD 帶 TD = 1 | 不檢查 ECRC 的接收端忽略 digest，照常處理 | 正確：長度檢查計入 digest，資料階段結束後進 `S_DROP` 丟棄 | 未覆蓋 |
| CC-30 | 對 outstanding 讀取回的 Cpl (無資料，例如 UR) 帶 TD = 1 | 同上 | **有差異 (G-01，High)**：digest 殘留在 FIFO，RX 之後永久失去同步 | 未覆蓋 |
| CC-31 | Poisoned MWr (EP = 1) | 不得使用資料，記錄錯誤 | 已修正：丟棄並設 Detected Parity Error / Non-Fatal Error Detected | 已覆蓋 (`pcie_tl_poison_test`) |
| CC-32 | Poisoned CplD (EP = 1) | 通知 requester 資料無效 | 已修正：`cpl_poisoned` 標示，PER=1 時設 Master Data Parity Error | 已覆蓋 (`pcie_tl_poison_test`) |
| CC-33 | 請求帶非 0 的 TC 與 Attr | Completion 必須複製 | 正確 (`pcie_tl_completer.sv:175-176`) | 未覆蓋：`mk()` 固定為 0 |
| CC-34 | Cfg 請求帶 TC ≠ 0 | 可選擇報 Malformed | 正確：報 Malformed | 未覆蓋 |

### 3.5 Configuration

| ID | 情境 | 規格預期 | RTL 判定 | 現有測試 |
|---|---|---|---|---|
| CC-35 | CfgWr0 對 Command、BAR0、Device Control 做單 byte 寫入 | 只有被致能的 byte 改變 | 正確 (`rw_merge`，`pcie_tl_cfg_space.sv:93-100`) | 部分：只測 Interrupt Line |
| CC-36 | RW1C：寫 1 清除、寫 0 不變、BE 未致能時不清除 | 如左 | 正確 | 未覆蓋 |
| CC-37 | 錯誤事件與 RW1C 清除同拍 | 位元應保持為 1 | 正確 (`pcie_tl_cfg_space.sv:135-146`) | 未覆蓋 |
| CC-38 | 第一次 CfgWr0 的 Completion 所帶的 Completer ID | 規格未明確規定；多數實作使用新擷取的值 | 有差異 (G-21)：使用舊值 | Scoreboard 把舊值當成預期 (E-4) |
| CC-39 | 有 outstanding 讀取時 Host 用 CfgWr0 改變 Bus Number | 進行中的交易應以發出時的 Requester ID 比對 | 有差異 (G-27)：Completion 被判為 Unexpected，Tag 永遠不釋放 | 未覆蓋 |
| CC-40 | CfgWr0 對 Function ≠ 0 | UR，不寫入、不擷取 Bus/Dev | 正確 (`pcie_tl_completer.sv:100`, `:104`) | 未覆蓋 |
| CC-41 | Extended Register Number ≠ 0 的 CfgRd0 (offset ≥ 0x100) | 回 0，Status SC | 正確 | 未覆蓋 |

### 3.6 Completion 異常

| ID | 情境 | 規格預期 | RTL 判定 | 現有測試 |
|---|---|---|---|---|
| CC-42 | Completion 的 Requester ID 不符，或 Tag[7:5] ≠ 0 | Unexpected Completion，丟棄 | 正確 (`pcie_tl_rx.sv:328-329`) | 未覆蓋 |
| CC-43 | 讀取完成後又收到同一個 Tag 的 Completion | Unexpected Completion | 正確：Tag 已釋放 | 未覆蓋 |
| CC-44 | 多包 Completion 的中間包回 UR 或 CA | 該請求立即結束 | 正確：`cq_last` 在 Status ≠ SC 時成立 (`pcie_tl_rx.sv:325`) | 部分：UR 只出現在第一包 |
| CC-45 | Completion 回傳的資料量超過請求 | 錯誤 | 有差異 (G-10)：照常送給應用端，可能超出預留的緩衝 | 未覆蓋 |
| CC-46 | Completion 永遠不來 | Completion Timeout 後釋放資源並回報 | 已修正：逾時、隔離後釋放 Tag 與預留量 | 已覆蓋 (`pcie_adv_cto_test` 32 Tag 用盡後恢復) |
| CC-47 | Unexpected Completion 的 Status 為 UR | 不應影響 Received Master Abort | 有差異 (G-24)：仍會設定 | 未覆蓋 |

### 3.7 Link、Reset 與時序

| ID | 情境 | 規格預期 | RTL 判定 | 現有測試 |
|---|---|---|---|---|
| CC-48 | `link_up` 在 RX 封包中途掉下 | 丟棄未完成的 TLP，恢復後從乾淨狀態開始 | 正確：FIFO 與 `in_cnt` 清除 | 未覆蓋 |
| CC-49 | `link_up` 在 TX 封包中途掉下 | 未完成的 TLP 作廢 | 正確：TX 回 idle，封包被截斷而沒有 EOP，由 DLL 丟棄 | 未覆蓋 |
| CC-50 | `link_up` 在 completer 讀取 target 途中掉下，隨後很快恢復並收到新的 MRd | 新交易不得受舊交易影響 | 有風險 (G-14)：遲到的 `tgt_rdata_valid` 會混進新的 Completion | 未覆蓋 |
| CC-51 | `link_up` 掉下時應用端正在接收 Completion | 應用端需能得知交易終止 | 有風險：`cpl_valid` 直接消失，沒有 `cpl_eop` 或 `cpl_last` | 未覆蓋 |
| CC-52 | `link_up` 掉下後 Configuration Space 的狀態 | 回到預設值 | 有差異 (G-04)：保留 | 未覆蓋 |
| CC-53 | RX 連續封包，EOP 的下一拍就是 SOP | 正常處理 | 正確 | 已覆蓋 (`idle_cycles` = 0 佔 60%)，沒有覆蓋點 |
| CC-54 | 應用端先排入 MWr header 但遲遲不送 payload，同時有 Completion 要送 | 不應造成死結 | 有風險 (G-08)：所有 Completion 與 MRd 被擋住，直到 payload 到齊 | 未覆蓋 |
| CC-55 | Target 的 `tgt_rdata_valid` 與最後一次 `tgt_rd` 握手同拍，或延遲很久 | 正常 | 正確：completer 以收到的筆數判斷 | 已由 `pcie_tl_fc_stress_test` 覆蓋 |

### 3.8 建議優先建立的 directed test

| 順序 | 測試名稱 (建議) | 涵蓋的 corner case | 目的 |
|---|---|---|---|
| 1 | `pcie_tl_td_test` | CC-29、CC-30 | 重現 G-01，確認修正 |
| 2 | `pcie_tl_poison_test` | CC-31、CC-32 | 已實作，驗證 G-03 修正 |
| 3 | `pcie_tl_link_down_test` | CC-48 至 CC-52 | Link down 的各個時間點 |
| 4 | `pcie_tl_tag_full_test` | CC-24、CC-25、CC-21 | Tag 與預留量的極限 |
| 5 | `pcie_tl_cfg_rw1c_test` | CC-35 至 CC-37、CC-40、CC-41 | 暫存器屬性 |
| 6 | `pcie_tl_len_max_test` | CC-01、CC-02、CC-08 | 最大長度編碼 |
| 7 | `pcie_tl_fc_wrap_test` | CC-20、CC-22、CC-23 | 長時間流量使計數器回繞 |
| 8 | `pcie_tl_cpl_err_test` | CC-42 至 CC-47 | Completion 異常 |
| 9 | `pcie_tl_order_test` | CC-54 與 TL-ORD-002 至 006 | Ordering 與死結 |

---

## 4. 需要新增的檢查機制

| 編號 | 項目 | 說明 |
|---|---|---|
| CK-1 | 獨立的 Configuration Space 欄位屬性表 | 依規格逐欄位定義 RO / RW / RW1C 與 reset 值，取代與 RTL 同源的常數 (E-1)，並取消對錯誤位元的 mask (E-2) |
| CK-2 | RX credit 歸還檢查 | 在 link monitor 中記錄每個送進 DUT 的 TLP 應歸還的 credit，於逾時前比對 `fc_*_alloc` 的增量 |
| CK-3 | Ordering 檢查擴充 | 對 TX 上每個 Completion 與 MRd，確認沒有較早被接受而尚未送出的 MWr |
| CK-4 | 死結與活性監看 | 每個請求設定最大完成時間；`req_valid`、`np_valid`、`cpl_valid` 持續成立超過門檻即報錯 |
| CK-5 | Link down 預測 | Scoreboard 在 `link_up` 掉下時清除所有待比對項目，並檢查恢復後的 credit 初值 |
| CK-6 | SVA：FSM 與 FIFO | 以 `bind` 加入：FIFO 不得在滿時寫入或空時讀取、`p_pkt_cnt` 不得下溢、`rsv_total` 等於各 Tag 預留量的總和、`S_CPL_NODATA` 離開時 RX FIFO 頭端必須是 SOP 或為空 (可直接抓到 G-01) |
| CK-7 | Host responder 擴充 | 可設定回 CA、CRS、保留 Status、Poisoned、TD、資料量錯誤、不回應 |
| CK-8 | 修正隨機 BE 產生 | 依 Length 與位址對齊限制為合法組合，不合法組合改由專門的錯誤 sequence 產生 |

---

## 5. Functional Coverage 模型

### 5.1 現有 covergroup

| Covergroup | 取樣點 | 內容 | 不足之處 |
|---|---|---|---|
| `cg_rx` | 每個送進 DUT 的 TLP | kind、len (6 個區間)、addr64、First / Last BE、err、cfg_reg；`x_mem_len`、`x_mem_fbe` | 沒有 TD / EP / TC / Attr、Length 最大值、BAR 位置、封包間隔 |
| `cg_tx_cpl` | DUT 送出的每個 Completion | kind、status (SC / UR)、分割序號、Lower Address[1:0]、len | 沒有 Byte Count、沒有與 MPS 設定的 cross |
| `cg_app_req` | 應用端每個請求 | wr、addr64、len；`x_wr_len`、`x_wr_a64` | 沒有 BE、Tag、outstanding 數量 |
| `cg_app_cpl` | 應用端收到的每個 Completion | status (SC / UR / CA)、last；`x_sts_last` | `ca` bin 目前打不到 (E-10) |

### 5.2 建議新增或擴充的 covergroup

**`cg_rx` 擴充**

| Coverpoint / Cross | Bins |
|---|---|
| `cp_len` | 增加 `max` = 1024、`mps_exact`、`mps_plus1` |
| `cp_td`、`cp_ep` | 0、1 |
| `cp_tc` | 0、1..7 |
| `cp_attr` | 8 種組合 |
| `cp_hdr_fmt` | 3DW、4DW |
| `cp_bar_pos` | BAR 第一個 DW、最後一個 DW、結束在 BAR 尾端、base − 4、base + size、其他 miss |
| `cp_4k_end` | 結束位置剛好在 4KB 邊界、其他 |
| `cp_gap` | 與前一個 TLP 的間隔：0、1..3、4 以上 |
| `cp_bubble` | 封包內有無 valid 間隔 |
| `cp_msg_code` | 各類 Message Code 群組 |
| `x_kind_td` | kind × TD，必須包含 Cpl × TD = 1 |
| `x_kind_ep` | {MWr、CplD} × EP |
| `x_zero_len` | {MRd、MWr} × (Length 1 且 First BE 0) |
| `x_len_be_legal` | Length {1、2、3 以上} × First BE 型態 {全開、連續部分、不連續、0} × Last BE 型態 |
| `x_cfg_func` | {CfgRd0、CfgWr0} × Function {0、非 0} |

**`cg_cfg` (新增，於每次 Cfg 存取取樣)**

| Coverpoint / Cross | Bins |
|---|---|
| `cp_reg_range` | 各已實作暫存器、標準 header 內未實作、0x40..0xFF 未實作、Extended (≥ 0x100) |
| `cp_be` | 16 種 First BE |
| `x_reg_be` | 可寫暫存器 {Command、BAR0、Int Line、Device Control} × 單 byte BE |
| `cp_rw1c` | 每個 RW1C 位元：被設定、寫 1 清除、寫 0 保持 |
| `cp_set_clr_race` | 設定與清除同拍 |
| `cp_mps_prog` | 寫入值小於、等於、大於 Supported |
| `cp_bus_change` | Bus Number 第一次擷取、之後改變 |
| `cp_ro_write` | 對每個 RO 暫存器寫入非 0 值 |

**`cg_fc` (新增，於 TX 仲裁與 credit 變化時取樣)**

| Coverpoint / Cross | Bins |
|---|---|
| `cp_block_type` | 被 PH、PD、NPH、CPLH、CPLD 擋住各至少一次 |
| `cp_margin` | 送出時剩餘 credit：剛好足夠、有餘裕 |
| `cp_wrap` | 每個 `fc_*_cons` 與 `fc_*_alloc` 計數器至少回繞一次 |
| `cp_inf` | `fc_inf` 的代表性組合 |
| `cp_data_cred` | 單一 TLP 的 data credit：1、2..15、16、17 以上 |
| `cp_release` | 各類 credit 歸還事件 |
| `cp_simul_release` | 同一拍 P 與 NP 歸還、Malformed NP 與正常 NP 同拍歸還 |

**`cg_ord` (新增，於 TX 仲裁取樣)**

| Coverpoint | Bins |
|---|---|
| `cp_pending` | {P、Cpl、NP} 同時待送的 8 種組合 |
| `cp_np_behind_p`、`cp_cpl_behind_p` | NP 或 Cpl 因 P 待送而等待 |
| `cp_cpl_pass_np`、`cp_np_pass_cpl` | 因 credit 而發生的超越 |
| `cp_p_blocked` | P 因 credit 不足、因 payload 未到齊而等待 |

**`cg_req` 與 `cg_cpl` (新增)**

| Coverpoint / Cross | Bins |
|---|---|
| `cp_outstanding` | 同時 outstanding 的 Tag 數：0、1、2..15、16..31、32 (`full`) |
| `cp_tag` | 每個 Tag 值至少使用一次 |
| `cp_rsv_block` | MRd 因預留額度不足而等待 |
| `cp_bme` | BME = 0 時有請求等待 |
| `cp_wd_phase` | Payload 早於、同時、晚於 header |
| `cp_split_cnt` | 一筆讀取的 Completion 數：1、2、3..8、9 以上 |
| `cp_first_chunk` | 第一包的 DW 數：1、2..15、16 以上 |
| `cp_interleave` | 連續兩個 Completion 屬於同一個或不同的 Tag |
| `cp_bc` | Byte Count：1、2..3、4、5..4095、4096 |
| `x_status_pos` | Status {SC、UR、CA、CRS} × 出現位置 {第一包、中間包} |

**`cg_err` 與 `cg_link` (新增)**

| Coverpoint / Cross | Bins |
|---|---|
| `cp_malformed_kind` | 保留型別、payload 過短、過長、超過 MPS (MWr、CplD)、Cfg 欄位錯誤、截斷 header、1-DW 封包、缺少 SOP |
| `cp_ur_kind` | MRd miss、MWr miss、IO、Cfg1、MRdLk、Function ≠ 0、MSE = 0 |
| `cp_unexp_kind` | Tag 非 outstanding、Requester ID 不符、Tag 高位非 0、重複的最後一包 |
| `x_err_then_ok` | 每種錯誤之後接著一個成功的交易 |
| `cp_down_phase` | `link_up` 掉下時 RX parser 的狀態 (每個狀態)、TX 的狀態、completer 的狀態 |
| `x_down_outstanding` | Link down × outstanding Tag 數 {0、1 以上} |

**FSM 覆蓋 (以 `bind` 的 covergroup 或 VCS 的 FSM coverage)**

- RX parser：9 個狀態與 `architecture.md` 第 8.1 節列出的每一條轉移。
- Completer：4 個狀態、6 條轉移。
- TX：3 個狀態、7 條轉移，並與 `src_q` cross。

---

## 6. Pass / Fail 與 Sign-off 標準

### 6.1 單一測試的通過條件

1. `UVM_ERROR` 與 `UVM_FATAL` 數量為 0 (`pcie_tl_base_test::report_phase` 印出 `TEST PASSED`)。
2. 沒有任何 SVA 失敗。
3. Scoreboard 的 `check_phase` 沒有殘留的預期項目，事件次數與預測相符。
4. 測試在預定的逾時內自然結束，不是被 watchdog 終止。
5. 沒有預期外的 `UVM_WARNING`；允許的 warning 需列在白名單。

### 6.2 回歸

| 項目 | 標準 |
|---|---|
| 隨機測試 | 每個測試至少 50 個 seed，全部通過 |
| Directed 測試 | 第 3.8 節的 9 個測試全部通過 |
| 參數組合 | 至少 3 組：預設值；`MPS_SUPPORTED` = 0 且最小 credit；`BAR0_SIZE_LOG2` = 16 且 `MPS_SUPPORTED` = 2 |
| 失敗的 seed | 必須分析到根因並記錄，不得只靠換 seed 解決 |

### 6.3 Coverage 目標

| 類別 | 目標 | 備註 |
|---|---|---|
| Functional coverage | 100% | 排除項目需逐條審查並寫入排除檔 |
| Line / Statement | 100% | 同上 |
| Branch / Condition | ≥ 98% | 防禦性分支 (例如 `pcie_tl_rx.sv:617`、`:654` 的第二層長度檢查) 可在說明後排除 |
| Toggle | ≥ 95% | 位址高位與計數器高位可能需要專門的測試 |
| FSM state / transition | 100% | |
| Assertion | 每個斷言至少成功觸發一次，沒有 vacuous pass |

### 6.4 Sign-off 條件

1. 第 2 節的 P1 項目全部為「已覆蓋」，P2 項目至少 90%。
2. 第 3 節的每個 corner case 都有對應的測試或覆蓋點，且結果為通過，或已有核准的豁免。
3. `architecture.md` 第 10 節的 High 項目 (G-01、G-02、G-03) 全部修正並有測試證明；若決定不修，需在產品規格中列為已知限制。
4. Med 項目逐條有處置結論：修正、列為限制、或豁免。
5. 第 1.5 節的環境限制 E-1 至 E-10 全部處理。
6. 最近一次完整回歸全部通過，且之後沒有 RTL 或 testbench 的變更。
7. 沒有未結案的 High 或 Med 等級 bug。

### 6.5 尚未確認的事項

- 本計畫的所有「RTL 判定」來自程式碼閱讀，需在 VCS 上以實際測試確認，特別是 G-01 的觸發條件。
- 現有 9 個測試在 VCS 上的通過狀態與覆蓋率尚未量測。
- Message、Power Management、Completion Timeout 是否納入下一版範圍，需由專案負責人決定，這會影響 TL-REQ-010、TL-ERR-007、TL-ERR-015 的優先度。
