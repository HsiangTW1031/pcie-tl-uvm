# PCIe Transaction Layer IP — Stage 2：AXI Bridge 架構設計書

| 項目 | 內容 |
|---|---|
| 新頂層模組 | `pcie_tl_axi_top` (`rtl/axi/pcie_tl_axi_top.sv`，尚未存在，本文件即其實作依據) |
| 定位 | 把既有的 `pcie_tl_top` 包成可以掛在 SoC interconnect / NoC 上的元件：AXI4 slave (outbound)、AXI4 master (inbound)、APB4 (暫存器)、一條 `irq` |
| 硬性規則 | `rtl/` 與 `tb/` 底下**既有檔案一律不修改**。所有內容都是新檔案 (`rtl/axi/`、`tb/axi/`、新的 filelist 與 Makefile)。凡是需要動到既有檔案才能做到的功能，一律列在第 14 節的開放決策，不預設 |
| 文件依據 | TL 行為全部取自 `rtl/*.sv` 原始碼與 `docs/architecture.md` (下稱「架構書」)；AXI 規則依 Arm 公開的 AMBA AXI and ACE Protocol Specification (AXI4 部分)、APB 依 AMBA APB Protocol Specification；PCIe 規則只引用架構書已整理的內容與廣為人知的 Transaction Layer 規則，沒有 PCI-SIG 規格書可對照的地方會標「待確認」 |
| 狀態 | 設計規格，第 14 節的開放決策待確認。RTL、TB 皆未實作 |

> 行號標示慣例與架構書相同：`檔名:行號` 為該檔案目前的行號。架構書中部分行號是舊版的 (例如 `pcie_tl_requester.sv:99-112`)，本文件一律引用目前檔案的行號。
>
> 名詞：**outbound** = SoC 發起、往 PCIe Host 的方向 (AXI slave port → MWr / MRd)；**inbound** = Host 發起、存取 BAR0 的方向 (tgt_* → AXI master port)。DW = 4 bytes。

---

## 1. 目的與範圍

### 1.1 目的

Stage 1 的 `pcie_tl_top` 對應用端提供的是自訂的 valid/ready 介面 (`req_*`、`wd_*`、`cpl_*`、`tgt_*`)。SoC 裡的 CPU、DMA、NoC 只會講 AXI。Bridge 的工作就是在兩種協定之間做三件事：

1. **協定轉換**：AXI burst ↔ TLP (切割、Byte Enable、Tag、Completion 重組)。
2. **位址轉換**：SoC 位址空間 ↔ PCIe 64-bit 位址空間 (outbound ATU)；BAR0 offset ↔ SoC 位址 (inbound)。
3. **錯誤與狀態轉換**：PCIe 的 UR / CA / Poisoned / Completion Timeout / link down ↔ AXI 的 `SLVERR` / `DECERR`、狀態暫存器、interrupt。

作為學習教材，這一級要讓你在波形上看到「一個 AXI burst 變成幾個 TLP」、「AXI ID 與 PCIe Tag 是兩套獨立的編號」、「Posted 語意讓 B response 可以提早回」這三件 SoC 整合最常被問的事。

### 1.2 功能清單

| 類別 | 功能 | 章節 |
|---|---|---|
| Outbound 寫 | AXI4 `INCR` burst (1..256 beat) → 一個或多個 MWr；依生效的 MPS (`cfg_mps`) 與 WSTRB 樣式切割 | 5 |
| Outbound 讀 | AXI4 `INCR` burst → 一個或多個 MRd；依 MRRS 切割；Completion 依 Tag 重組，R channel 依 AR 接受順序輸出 | 6 |
| Outbound ATU | `ATU_NUM` 個視窗 (預設 4)，4KB 粒度，AXI 32-bit → PCIe 64-bit | 4 |
| Inbound | `tgt_wr_*` / `tgt_rd_*` 的每個 DW → 一筆單拍 AXI4 交易；BAR0 offset 加上 `IB_BASE` | 7 |
| 暫存器 | APB4 slave：控制、狀態、ATU、W1C 錯誤位元、interrupt enable/status、除錯計數器 | 10 |
| 錯誤處理 | 每一種 PCIe / AXI 錯誤都有確定的 AXI response、狀態位元與 interrupt；AXI 側不會因為 link down 或 BME=0 卡死 | 9 |
| Narrow transfer | 只支援**單拍**的 narrow transfer (`AxLEN=0` 且 `AxSIZE<2`)，用於 byte / halfword 暫存器存取 | 5.2、6.2 |

### 1.3 明確的非目標與處理方式

| 項目 | 決定 | 理由 | Bridge 的行為 |
|---|---|---|---|
| `FIXED` burst | 不支援 | FIXED 是給 FIFO 型周邊用的 (同一位址重複存取)。PCIe MWr/MRd 的位址一定遞增，要支援就得把每一拍拆成獨立的 1-DW TLP，對學習沒有新東西 | 回 `SLVERR`，不產生 TLP |
| `WRAP` burst | 不支援 | WRAP 用於 cache line fill，需要在 wrap 邊界切成兩段 TLP | 回 `SLVERR`，不產生 TLP。**整合注意**：CPU 若把 PCIe 視窗對應成 Normal cacheable 記憶體，line fill 會送出 WRAP 而得到 `SLVERR`。MMU 請把視窗對應成 Device 或 Normal non-cacheable，或由 interconnect 把 WRAP 轉成 INCR |
| 多拍 narrow transfer (`AxLEN>0` 且 `AxSIZE<2`) | 不支援 | 多個 beat 落在同一個 DW，需要 beat 合併邏輯與 byte lane 追蹤，複雜度高而實務上大多由 interconnect 的 upsizer 處理掉 | 回 `SLVERR`，不產生 TLP |
| Exclusive access (`AxLOCK=1`) | 不支援，視為一般存取 | AXI 規定不支援 exclusive 的 slave 回 `OKAY` (不是 `EXOKAY`)，master 由此得知 exclusive 失敗。PCIe 沒有對應機制 | 忽略 `AxLOCK`，照一般交易處理，永遠不回 `EXOKAY` |
| `AxCACHE`、`AxPROT`、`AxQOS` (S_AXI) | 接受但忽略 | TL 的 TC / Attr 固定為 0 (架構書 3.6)，沒有地方可以對應 | Port 存在 (方便接 interconnect)，內部不使用。**刻意的偏離**：`AWCACHE[0]=0` (non-bufferable) 的寫入在 AXI 的定義是 response 必須來自最終目的地，本 bridge 一律提早回 B (5.5)。見 5.5 的整合規則與 D-11 |
| `AxREGION`、`AxUSER`、`xUSER` | 沒有 port | AXI4 的選用訊號 | — |
| AXI 資料寬度 64 / 128 bit | 不支援 | 見 3.1 與 D-03 | — |
| 不同 ARID 之間的 R 亂序 / 交錯 | 不做 | 見 6.6 與 D-04 | R 嚴格依 AR 接受順序 |
| Inbound burst 合併 | 不做 | `tgt_*` 介面一次一個 DW，沒有 TLP 長度資訊 (`pcie_tl_rx.sv:352-373`、`pcie_tl_completer.sv:116-132`)，要合併就得猜測或緩衝 | 每個 DW 一筆 `AxLEN=0` 的交易 |
| Inbound 讀取錯誤回 CA | 做不到 | Target 介面沒有錯誤輸入 (G-22)，要做就得改既有檔案 | 見 7.5 與 D-05 |
| MSI / MSI-X / INTx | 不做 | TL 沒有 Message TX 路徑 (架構書 1.2) | `irq` 是給 **SoC 本地 CPU** 的 level interrupt，不是 PCIe interrupt |
| CDC、低功耗介面、AXI parity | 不做 | 全設計單一時脈 `clk`，APB 也用同一個時脈 | — |
| Bridge 自己的讀取 watchdog | 第一版不做 | 讀取的等待時間由 TL 的 Completion Timeout 界定 (架構書 9.5)。Host 若用 Device Control 2 把 timeout 關掉，遺失的 Completion 會讓讀取無限等待 | 見 9.3 與 D-12 |

---

## 2. 方塊圖

```
                                   pcie_tl_axi_top
 +---------------------------------------------------------------------------------------+
 |                                                                                       |
 |  S_AXI (AXI4 slave, 32-bit data)                                                      |
 |  AW,W ---> +-------------------+  seg hdr / data                                      |
 |  B   <---  | pcie_axi_ob_wr    |----------------+                                     |
 |            | ATU 查表, WSTRB   |                |                                     |
 |            | 分類, MWr 切段,   |                v                                     |
 |            | W buffer, B 產生  |        +----------------+   req_* (valid/ready/wr/   |
 |            +-------------------+        | pcie_axi_ob_arb|   addr/len/first_be/       |
 |                    ^  atu_*             | req 仲裁       |   last_be), wd_*           |
 |            +-------+-------+            | (一次一筆,     |-------------+              |
 |            | pcie_axi_atu  |            |  握手前不換)   |             |              |
 |            | (組合查表 x2) |            +----------------+             v              |
 |            +-------+-------+                    ^             +------------------+    |
 |                    v  atu_*                     |             |                  |    |
 |  AR  --->  +-------------------+  MRd seg       |             |   pcie_tl_top    |    |
 |  R   <---  | pcie_axi_ob_rd    |----------------+   req_tag   |   (u_tl, 原封    |    |
 |            | ATU 查表, MRd 切段|<-----------------------------|    不動)         |    |
 |            | Tag map (32),     |   cpl_* (valid/data/sop/eop/ |                  |    |
 |            | segment table,    |<---- last/tag/status/        |  requester       |    |
 |            | reorder buffer,   |      byte_count/lower_addr/  |  tx   -----------+--> tx_*, fc_*_cons
 |            | R 產生            |      poisoned), cto_valid/tag|  rx   <----------+--- rx_*, fc_*_limit
 |            +-------------------+   cpl_ready = 1 (恆為 1)     |  completer       |--> fc_*_alloc
 |                                                               |  cfg_space       |    |
 |  M_AXI (AXI4 master, 32-bit data, 只發單拍交易)               |                  |    |
 |  AW,W <--- +-------------------+   tgt_wr_valid/addr/data/be  |                  |    |
 |  B    ---> | pcie_axi_ib       |<-----------------------------|                  |    |
 |  AR   <--- | BAR0 offset +     |   tgt_wr_ready               |                  |    |
 |  R    ---> | IB_BASE,          |----------------------------->|                  |    |
 |            | 讀等待較早的寫    |   tgt_rd_valid/addr          |                  |    |
 |            | (wr_ahead),       |<-----------------------------|                  |    |
 |            | 回傳來源佇列,     |   tgt_rd_ready,              |                  |    |
 |            | 錯誤記錄          |   tgt_rdata_valid/tgt_rdata  |                  |    |
 |            +-------------------+ ---------------------------->|                  |    |
 |  APB4 slave                                                   +------------------+    |
 |  PSEL.. -> +-------------------+  cfg_mem_en, cfg_bus_master_en, cfg_mps,   |         |
 |  PRDATA <- | pcie_axi_regs     |<-- cfg_completer_id, err_malformed, err_ur,|         |
 |            | CTRL/STATUS/ATU/  |    err_unexp_cpl, err_poisoned,            |         |
 |  irq  <--- | INT/counters      |    err_cpl_timeout, link_up  <-------------+         |
 |            +-------------------+                                                      |
 |                 |  ob_en, ib_en, mrrs, atu regs, ib_base  --> 各子模組                |
 |                 ^  事件脈衝 (ATU miss, UR, CA, CTO ...)   <-- 各子模組                |
 +---------------------------------------------------------------------------------------+
        link_up, tx_*, rx_*, fc_* 直接由頂層 port 接到 u_tl (pass-through)
```

各區塊驅動 / 接收的 TL port：

| Bridge 子模組 | 驅動的 TL 輸入 | 觀察的 TL 輸出 |
|---|---|---|
| `pcie_axi_ob_arb` | `req_valid`、`req_wr`、`req_addr`、`req_len`、`req_first_be`、`req_last_be`、`wd_valid`、`wd_data`、`wd_last` | `req_ready`、`req_tag`、`wd_ready` |
| `pcie_axi_ob_rd` | `cpl_ready` (恆為 1) | `cpl_*` 全部、`cto_valid`、`cto_tag` |
| `pcie_axi_ib` | `tgt_wr_ready`、`tgt_rd_ready`、`tgt_rdata_valid`、`tgt_rdata` | `tgt_wr_valid/addr/data/be`、`tgt_rd_valid/addr` |
| `pcie_axi_regs` | 無 | `cfg_*`、`err_*` |
| 全部 | — | `link_up` (它是頂層輸入，bridge 與 TL 同一拍看到，架構書 9.3 R-04) |

---

## 3. 參數與 Port 清單 (`pcie_tl_axi_top`)

### 3.1 三個寬度決定

**資料寬度 = 32 bit (固定，不是參數)。** TL 的 datapath 每拍 1 DW (`wd_data`、`cpl_data`、`tgt_*` 都是 32 bit)。把 AXI 做成 64 bit 不會提高吞吐量，因為 TL 一拍還是只吃 1 DW，卻要加上寬度轉換、跨 lane 的 WSTRB 處理與 unaligned 起點的合併邏輯。SoC 若是 64-bit 匯流排，用 interconnect 的 downsizer 接。此決定列為 D-03。

**S_AXI ID 寬度 = 參數 `S_AXI_ID_W` (預設 8)。** Bridge 只是把 ID 存起來再原樣放回 `BID` / `RID`，任何寬度都可以。預設取 8 是因為 interconnect 會在 master 的 ID 前面加上 master 編號的位元，slave 看到的 ID 比 master 送出的寬。AXI ID 與 PCIe Tag 無關 (見 6.5)。

**位址寬度**：S_AXI 為 32 bit (ATU 的 base / limit 是 32-bit 暫存器)；M_AXI 為 32 bit；PCIe 側 64 bit 由 ATU 的 target 欄位提供。

### 3.2 Parameter

| 名稱 | 型別 | 預設 | 說明 |
|---|---|---|---|
| `VENDOR_ID` … `CTO_TICK_CYCLES` | — | 同 `pcie_tl_top` | 12 個參數原樣傳給 `u_tl` (`pcie_tl_top.sv:19-30`) |
| `S_AXI_ID_W` | int | 8 | Outbound slave port 的 ID 寬度，1..16 |
| `M_AXI_ID_W` | int | 1 | Inbound master port 的 ID 寬度；bridge 永遠送 0 |
| `ATU_NUM` | int | 4 | Outbound 視窗數，1..8 |
| `OB_WBUF_DW` | int | 128 | Outbound 寫資料緩衝深度 (DW)。2 的次方，且 ≥ `32 << MPS_SUPPORTED` (一個最大的段) |
| `OB_WSEG_DEPTH` | int | 4 | 已切好、等待送進 TL 的 MWr 段描述佇列深度。2 的次方，≥ 2 |
| `OB_RBUF_DW` | int | 512 | Reorder buffer 深度 (DW)。2 的次方且 ≥ 256 |
| `OB_RSEG_MAX` | int | 8 | 同時存在的讀取段 (segment) 數。2 的次方，2..32 |
| `OB_AR_DEPTH` | int | 2 | AR 佇列深度。2 的次方，≥ 2 |
| `IB_RD_MAX` | int | 8 | Inbound 同時 outstanding 的讀取數 (也是回傳來源佇列的深度)。2 的次方，≥ 2 |
| `IB_WR_MAX` | int | 1 | Inbound 同時 outstanding 的 AXI 寫入數，1..15。預設 1 的理由見 7.3 與 D-13 |

以上限制在 `pcie_tl_axi_top` 以 elaboration 期的 `$fatal` 檢查。「2 的次方、≥ 2」來自 `pcie_tl_fifo` 的限制 (`pcie_tl_fifo.sv:3`「DEPTH must be a power of two」；DEPTH = 1 時指標切片會變成 `[-1:0]`)。深度 1 的暫存級一律用一般的 register 實作，不用 `pcie_tl_fifo`。

### 3.3 Port：系統與 Link 側 (pass-through)

| 名稱 | 方向 | 寬度 | 說明 |
|---|---|---|---|
| `clk` | input | 1 | 唯一的時脈。AXI 的 `ACLK`、APB 的 `PCLK` 都是它 |
| `rst_n` | input | 1 | Active-low reset，同時作為 `ARESETn`、`PRESETn`。可以非同步拉低，但**必須同步於 `clk` 放開** (AXI 對 `ARESETn` 的要求)。Bridge 內不含 reset synchronizer，由 SoC 的 reset 控制器負責 |
| `link_up` | input | 1 | 同 `pcie_tl_top`。Bridge 也直接使用 |
| `tx_valid`、`tx_data[31:0]`、`tx_sop`、`tx_eop` | output | — | 直接接 `u_tl` (架構書 4.2) |
| `tx_ready` | input | 1 | 同上 |
| `rx_valid`、`rx_data[31:0]`、`rx_sop`、`rx_eop` | input | — | 同上 |
| `rx_ready` | output | 1 | 同上 |
| `fc_ph_limit[7:0]`、`fc_pd_limit[11:0]`、`fc_nph_limit[7:0]`、`fc_npd_limit[11:0]`、`fc_cplh_limit[7:0]`、`fc_cpld_limit[11:0]`、`fc_inf[5:0]` | input | — | 同上 |
| `fc_ph_cons[7:0]`、`fc_pd_cons[11:0]`、`fc_nph_cons[7:0]`、`fc_npd_cons[11:0]`、`fc_cplh_cons[7:0]`、`fc_cpld_cons[11:0]` | output | — | 同上 |
| `fc_ph_alloc[7:0]`、`fc_pd_alloc[11:0]`、`fc_nph_alloc[7:0]`、`fc_npd_alloc[11:0]` | output | — | 同上 |
| `cfg_mem_en`、`cfg_bus_master_en`、`cfg_completer_id[15:0]`、`cfg_mps[2:0]` | output | — | 由 `u_tl` 直接輸出，bridge 內部也使用 |
| `err_malformed`、`err_ur`、`err_unexp_cpl`、`err_poisoned`、`err_cpl_timeout` | output | 1 | 單拍脈衝，直接輸出，同時鎖存到 `INT_STATUS` |
| `irq` | output | 1 | Level、active-high：`(INT_STATUS & INT_ENABLE) != 0`。給 SoC 本地的 interrupt controller |

`req_*`、`wd_*`、`cpl_*`、`cto_*`、`tgt_*` 不再出現在頂層，全部由 bridge 內部使用。

### 3.4 Port：S_AXI (AXI4 slave，outbound)

| 名稱 | 方向 | 寬度 | 說明 |
|---|---|---|---|
| `s_axi_awid` | input | `S_AXI_ID_W` | 寫位址 ID，原樣回到 `s_axi_bid` |
| `s_axi_awaddr` | input | 32 | 起始 byte 位址，可以不對齊 |
| `s_axi_awlen` | input | 8 | beat 數 − 1 |
| `s_axi_awsize` | input | 3 | 支援 `2` (4 bytes)；`0`、`1` 只在 `awlen=0` 時支援 |
| `s_axi_awburst` | input | 2 | 只支援 `2'b01` (INCR) |
| `s_axi_awlock` | input | 1 | 忽略 |
| `s_axi_awcache` | input | 4 | 忽略 (見 1.3、5.5) |
| `s_axi_awprot` | input | 3 | 忽略 |
| `s_axi_awqos` | input | 4 | 忽略 |
| `s_axi_awvalid` / `s_axi_awready` | input / output | 1 | AW 握手 |
| `s_axi_wdata` | input | 32 | 寫資料。byte lane `i` = `bit[8i+7:8i]`，與 TL 的 payload 排列相同 (架構書 5.3)，不需要 byte swap |
| `s_axi_wstrb` | input | 4 | Byte strobe，處理規則見 5.3 |
| `s_axi_wlast` | input | 1 | 最後一拍。Bridge 以 `awlen` 計數決定 burst 的結尾，`wlast` 只用於檢查 (5.3) |
| `s_axi_wvalid` / `s_axi_wready` | input / output | 1 | W 握手 |
| `s_axi_bid` | output | `S_AXI_ID_W` | |
| `s_axi_bresp` | output | 2 | `OKAY(00)` / `SLVERR(10)` / `DECERR(11)`，永遠不回 `EXOKAY(01)` |
| `s_axi_bvalid` / `s_axi_bready` | output / input | 1 | B 握手 |
| `s_axi_arid`、`s_axi_araddr[31:0]`、`s_axi_arlen[7:0]`、`s_axi_arsize[2:0]`、`s_axi_arburst[1:0]`、`s_axi_arlock`、`s_axi_arcache[3:0]`、`s_axi_arprot[2:0]`、`s_axi_arqos[3:0]` | input | — | 與 AW 對應欄位相同的支援範圍 |
| `s_axi_arvalid` / `s_axi_arready` | input / output | 1 | AR 握手 |
| `s_axi_rid` | output | `S_AXI_ID_W` | |
| `s_axi_rdata` | output | 32 | 讀資料。未被請求的 byte lane 內容不保證 |
| `s_axi_rresp` | output | 2 | 每一拍各自有效，見 6.7 |
| `s_axi_rlast` | output | 1 | 該 burst 的第 `arlen+1` 拍 |
| `s_axi_rvalid` / `s_axi_rready` | output / input | 1 | R 握手 |

### 3.5 Port：M_AXI (AXI4 master，inbound)

訊號是完整的 AXI4 (可以直接接 AXI4 interconnect)，但行為是 AXI4-Lite 的等級：每筆交易 1 拍。選 AXI4 訊號而不是 AXI4-Lite 的理由：SoC 的主幹通常是 AXI4，少一個 protocol converter；TB 的 AXI4 slave agent 也可以和 outbound 的 master agent 共用 interface 與 item。行為只做單拍的理由見 1.3。

| 名稱 | 方向 | 寬度 | 值 / 說明 |
|---|---|---|---|
| `m_axi_awid` | output | `M_AXI_ID_W` | 固定 0 |
| `m_axi_awaddr` | output | 32 | `{IB_BASE[31:N], tgt_wr_addr[N-1:0]}`，N = `BAR0_SIZE_LOG2`，DW 對齊 |
| `m_axi_awlen` | output | 8 | 固定 0 |
| `m_axi_awsize` | output | 3 | 固定 2 |
| `m_axi_awburst` | output | 2 | 固定 `01` (INCR) |
| `m_axi_awlock`、`m_axi_awqos[3:0]` | output | — | 固定 0 |
| `m_axi_awprot[2:0]` | output | 3 | `IB_AXI_ATTR.PROT`，reset 值 `010` (unprivileged、**non-secure**、data)。存取來自晶片外的 PCIe Host，預設不得是 Secure；`000` 會把 Secure world 開放給外部 |
| `m_axi_awcache[3:0]` | output | 4 | `IB_AXI_ATTR.CACHE`，reset 值 `0000` (Device non-bufferable：B 來自最終目的地)。改成 bufferable 的後果見 7.3 |
| `m_axi_awvalid` / `m_axi_awready` | output / input | 1 | |
| `m_axi_wdata[31:0]`、`m_axi_wstrb[3:0]` | output | — | `tgt_wr_data`、`tgt_wr_be` |
| `m_axi_wlast` | output | 1 | 固定 1 |
| `m_axi_wvalid` / `m_axi_wready` | output / input | 1 | |
| `m_axi_bid`、`m_axi_bresp[1:0]` | input | — | `bid` 不檢查 |
| `m_axi_bvalid` / `m_axi_bready` | input / output | 1 | `bready` 恆為 1 |
| `m_axi_arid`、`m_axi_araddr[31:0]`、`m_axi_arlen[7:0]`、`m_axi_arsize[2:0]`、`m_axi_arburst[1:0]`、`m_axi_arlock`、`m_axi_arcache[3:0]`、`m_axi_arprot[2:0]`、`m_axi_arqos[3:0]` | output | — | 與 AW 相同的值 (`arprot` / `arcache` 同樣來自 `IB_AXI_ATTR`)；位址來自 `tgt_rd_addr` |
| `m_axi_arvalid` / `m_axi_arready` | output / input | 1 | |
| `m_axi_rid`、`m_axi_rdata[31:0]`、`m_axi_rresp[1:0]`、`m_axi_rlast` | input | — | `rid`、`rlast` 不檢查 (單拍) |
| `m_axi_rvalid` / `m_axi_rready` | output / input | 1 | `rready` = 回傳來源佇列的頭不是「合成回應」(7.4)。正常情況下恆為 1；只在 `IB_EN=0` 的合成回應輪到輸出的那一拍為 0 |

### 3.6 Port：APB4 slave (暫存器)

選 APB 而不是 AXI4-Lite 的理由：SoC 的低速設定匯流排幾乎都是 APB；APB 沒有獨立 channel，暫存器區塊只需要一個解碼器；也讓這個專案多練一種協定。

| 名稱 | 方向 | 寬度 | 說明 |
|---|---|---|---|
| `paddr` | input | 12 | Byte 位址，bit[1:0] 忽略 |
| `pprot` | input | 3 | APB4 的保護訊號。接受但忽略 (所有暫存器不分 secure / privileged) |
| `psel` | input | 1 | |
| `penable` | input | 1 | |
| `pwrite` | input | 1 | |
| `pwdata` | input | 32 | |
| `pstrb` | input | 4 | 逐 byte 寫入。讀取時 master 應送 0，bridge 不檢查 |
| `prdata` | output | 32 | |
| `pready` | output | 1 | 恆為 1 (沒有 wait state) |
| `pslverr` | output | 1 | 恆為 0。未定義的 offset 讀 0、寫入無效 |

### 3.7 給整合者的介面特性摘要

| 特性 | 值 | 說明 |
|---|---|---|
| S_AXI 寫入接受能力 | 1 筆進行中 + 1 筆 AW 暫存 | 第三個 AW 要等第一個 burst 的 W 收完 |
| S_AXI write interleave | 不適用 | AXI4 沒有 WID，W 依 AW 順序 |
| S_AXI 讀取接受能力 | `OB_AR_DEPTH` 筆在佇列 + 已切段的 (受 `OB_RSEG_MAX` 與 `OB_RBUF_DW` 限制) | |
| S_AXI read reordering depth | 1 | 所有 R 依 AR 順序，不交錯 (D-04) |
| S_AXI 支援的 burst | INCR，`AxSIZE=2` (1..256 拍)；`AxSIZE<2` 只限單拍 | 其餘回 `SLVERR` |
| S_AXI 記憶體型別建議 | Device (bufferable 視同 non-bufferable 處理) 或 Normal non-cacheable | 不要對應成 cacheable (WRAP)；寫入 response 一律是 early B (5.5) |
| M_AXI 發出的交易 | 單拍、`AxSIZE=2`、ID 固定 0 | 同時最多 `IB_WR_MAX` 筆寫、`IB_RD_MAX` 筆讀；讀與寫可以同時進行 |
| M_AXI 的整合限制 | 所接 slave 的回應不得依賴 S_AXI 上的交易 (不得 loopback) | 見 11.4；`IB_BASE` 的範圍不得與任何致能的 ATU 視窗指向同一個 bridge |
| M_AXI 讀取的副作用 | 每次 inbound 讀取都是整個 DW 的 AXI 讀取 | 見 7.1；不要把 read-to-clear / FIFO 型暫存器放進 BAR0 對應的範圍 |

---

## 4. Outbound 位址轉換 (ATU)

### 4.1 視窗定義

共 `ATU_NUM` 個視窗，每個視窗 5 個暫存器 (位址見 10.3)：

| 欄位 | 寬度 | 說明 |
|---|---|---|
| `EN` | 1 | 視窗致能 |
| `AXI_BASE[31:12]` | 20 | 視窗在 SoC 位址空間的起點。低 12 bit 固定為 0 |
| `AXI_LIMIT[31:12]` | 20 | 視窗最後一個 4KB page (含)。低 12 bit 讀回 `FFF` |
| `PCIE_BASE[63:12]` | 52 | 對應的 PCIe 位址起點。低 12 bit 固定為 0 |

命中條件與轉換：

```
hit[n]    = EN[n] && (addr[31:12] >= AXI_BASE[n][31:12]) && (addr[31:12] <= AXI_LIMIT[n][31:12])
pcie_addr = {PCIE_BASE[n][63:12] + (addr[31:12] - AXI_BASE[n][31:12]), addr[11:0]}
```

- 多個視窗同時命中時，編號最小的優先。軟體不應設定重疊的視窗。
- `AXI_LIMIT < AXI_BASE` 的視窗永遠不命中。
- 查表在 AW / AR 被接受的那一拍進行，轉換後的位址隨交易鎖存，之後改 ATU 暫存器不影響已接受的交易。所以更新一個視窗的安全作法只需要：**先清該視窗的 `EN` → 改 base / limit / target → 再設 `EN`**。其他視窗與進行中的交易都不受影響，不需要關掉 `CTRL.OB_EN`。不可以在 `EN=1` 時改 (5 個暫存器不是同時更新，中間狀態會被查表用到)。
- 位址高 32 bit 非 0 時 TL 自動用 4DW header (架構書 3.6 步驟 4)，bridge 不需處理。

### 4.2 為什麼對齊到 4KB，以及轉換後的 4KB 問題

PCIe 規定 Memory 請求不得跨越 4KB 邊界，TL 把這個責任交給應用端 (架構書 4.3 最後一條)。AXI 也規定 burst 不得跨越 4KB 邊界。因為 `AXI_BASE` 與 `PCIE_BASE` 的低 12 bit 都是 0，轉換只改變 page number、不改變 page 內的 offset，所以：

> 一個合法的 AXI burst (不跨 4KB) 經過轉換後一定落在單一個 PCIe 4KB page 內，bridge **不需要**另外做 4KB 切割。

同樣的理由，命中判斷只看起始位址就夠了：整個 burst 在同一個 page，而視窗的粒度就是 page，所以不會有「起點命中、尾端超出視窗」的情況 (對照 TL 自己的 G-18)。

防呆：master 違規送出跨 4KB 的 burst 時，bridge 以 `SLVERR` 拒絕、不產生任何 TLP，並設 `INT_STATUS.OB_UNSUP`，避免把違規傳到 PCIe 上 (在那裡會是 Malformed TLP)。判斷式必須用 AXI 的定義：INCR burst 的第 k 拍位於「**對齊後**的起始位址 + k × size」，所以不對齊的起點不能直接拿來加總長度。

```
一般式 : ((addr[11:0] & ~((1 << size) - 1)) + ((len + 1) << size)) > 4096
本設計 : size = 2 的 burst  ->  cross = (addr[11:2] + len) > 1023     (11-bit 加法)
         單拍 narrow         ->  不可能跨頁，不需檢查
```

兩個容易判錯的合法例子：`awaddr[11:0] = 0xFFE, awsize = 2, awlen = 0` (只涵蓋 DW `0xFFC` 的 lane 2–3)；`awaddr[11:0] = 0xFF2, awsize = 2, awlen = 3` (四拍位於 `FF2`、`FF4`、`FF8`、`FFC`，最後一個 byte 是 `FFF`)。兩者都不跨頁，若用「`addr[11:0]` + 位元組總數」會被誤判。

### 4.3 Miss

沒有任何視窗命中：回 `DECERR`，不產生 TLP，設 `INT_STATUS.OB_WR_ATU_MISS` 或 `OB_RD_ATU_MISS`，並記錄 `OB_ERR_ADDR` / `OB_ERR_INFO`。寫入仍然要把整個 burst 的 W beat 收完才回 B；讀取要回滿 `arlen+1` 拍 (AXI 沒有提早結束 burst 的機制)。

> AXI 規格中 `DECERR` 通常由 interconnect 的 default slave 產生。Bridge 本身也是一個小型的位址解碼器，用 `DECERR` 表示「沒有東西在這個位址」符合常見作法，也讓軟體能分辨「ATU 沒設」與「PCIe 那邊出錯」。

---

## 5. Outbound 寫入路徑 (AW / W → MWr)

### 5.1 流程

```
AW 接受 -> 檢查/ATU -> 開始收 W (以 awlen 計數)
W beat  -> WSTRB 遮罩與分類 -> 切段 (segmenter) -> W buffer (DW) + 段描述佇列
段完成  -> ob_arb: burst 尚未失敗 且 link_up && cfg_bus_master_en ?
             是 -> req_valid (MWr header) 握手 -> wd_* 送出 len 個 DW (最後一個 wd_last)
             否 -> 從 W buffer 丟掉該段, 標記本 burst 失敗 (之後的段也一律丟棄)
burst 的最後一段的 wd_last 握手完成 (或被丟棄) -> B
```

AXI 握手規則的落實：

- AXI 允許 W 先於 AW 到達。Bridge 在 AW 被接受並解碼完成之前讓 `s_axi_wready = 0`。這是合法的：slave 可以等 `AWVALID` 再給 `WREADY`；不合法的是 master 等 `READY` 才給 `VALID`。
- 一次只處理一個寫入 burst。下一個 AW 可以先被接受進深度 1 的暫存級，但它的 W 要等前一個 burst 的最後一拍收完才開始收 (AXI4 沒有 WID，W 的順序就是 AW 的順序)。
- `BVALID` 一定在該 burst 的 AW 握手與最後一個 W beat 握手之後 (AXI4 的 write response dependency)。
- 所有 S_AXI 輸出都由 flop 驅動，`VALID` 不依賴 `READY`，`VALID` 成立後到握手前 payload 不變。

### 5.2 接受時的檢查 (優先序由上而下)

| 序 | 條件 | Response | 狀態位元 |
|---|---|---|---|
| 1 | `CTRL.OB_EN = 0` | `SLVERR` | `OB_UNSUP` |
| 2 | `awburst != INCR` | `SLVERR` | `OB_UNSUP` |
| 3 | `awsize > 2`，或 `awsize < 2` 且 `awlen != 0` | `SLVERR` | `OB_UNSUP` |
| 4 | 跨 4KB (4.2 的判斷式) | `SLVERR` | `OB_UNSUP` |
| 5 | ATU miss | `DECERR` | `OB_WR_ATU_MISS` |
| 6 | (送段時才檢查) `link_up = 0` 或 `cfg_bus_master_en = 0`；或 burst 進行中 `link_up` 曾經掉下 (5.5 的 `link_fell`) | `SLVERR` | `OB_WR_NOT_READY` |

第 1–5 項被拒絕的 burst：W beat 全部收下後丟棄，不佔 W buffer，不產生 TLP。

`awsize > 2` 在 32-bit 資料匯流排上本身就是 AXI 違規 (size 不得超過資料寬度)，合規的 master 不會送。這個分支是防禦性邏輯，code coverage 以 AX-49 (關閉 master 端 SVA 後故意違規) 涵蓋。

### 5.3 WSTRB 處理規則 (精確定義)

背景：MWr 只有一組 First DW BE 與一組 Last DW BE，中間的 DW 一律全寫。廣為人知的 PCIe 規則是：Length > 1 時 First BE 與 Last BE 都不得為 0；Length ≥ 3 DW 時 BE 必須與中間的資料連續 (First BE 只能是 `1111/1110/1100/1000`，Last BE 只能是 `1111/0111/0011/0001`)；不連續的 BE 只在很短的請求才允許。TL 不檢查這些 (架構書 5.4「BE 合法性：不檢查」)，所以 bridge 必須自己保證。本設計採取保守作法：**不連續的樣式一律獨立成 1-DW 的 MWr** (2 DW QW 對齊時允許不連續的例外不使用；細節待有規格書時確認，保守作法在任何版本都合法)。

**Burst 的結尾**：以 `awlen` 的 beat 計數器決定，不依賴 `wlast` (AXI 允許 slave 忽略 `WLAST`)。第 `awlen+1` 拍若 `wlast = 0`，或較早的拍 `wlast = 1`，設 `INT_STATUS.OB_AXI_PROTO`，行為仍以計數器為準。

**合法 lane 遮罩**：AXI 規定每一拍只有該拍涵蓋的 byte lane 可以有 strobe。Bridge 先把 `wstrb` 與合法 lane 遮罩做 AND 再分類；遮罩外有 strobe 時設 `OB_AXI_PROTO`。

```
第一拍 : lo = awaddr[1:0];  hi = awaddr[1:0] | ((1 << awsize) - 1);  mask = lane lo..hi
其餘拍 : mask = 1111                                         (只有 awsize = 2 會有其餘拍)
```

`awsize = 2` 時每個 W beat 剛好是一個 DW。把每一拍 (遮罩後) 的 `wstrb` 分成五類：

| 類別 | `wstrb` 值 | 意義 |
|---|---|---|
| ZERO | `0000` | 這個 DW 不寫 |
| FULL | `1111` | 整個 DW |
| HEAD | `1110`、`1100`、`1000` | 高位 byte 連續到 DW 尾端，只能當一段的**第一個** DW |
| TAIL | `0111`、`0011`、`0001` | 低位 byte 從 DW 開頭連續，只能當一段的**最後一個** DW |
| SPARSE | 其餘 8 種 (`0010`、`0100`、`0110`、`0101`、`1010`、`1001`、`1011`、`1101`) | 只能獨立成 1-DW 的 MWr |

Segmenter 維護一個「開啟中的段」(起始位址、目前 DW 數 `n`、First BE)。對每一個被接受的 W beat (第 `k` 拍，DW 位址 = `(pcie_addr & ~3) + 4k`)：

| 這一拍的類別 | 有開啟中的段 | 沒有開啟中的段 |
|---|---|---|
| ZERO | 關閉目前的段 (Last BE = `1111`)。這一拍不產生資料 | 這一拍不產生資料 |
| FULL | 加入目前的段 | 開新段，First BE = `1111` |
| HEAD | 關閉目前的段 (Last BE = `1111`)，再開新段，First BE = `wstrb` | 開新段，First BE = `wstrb` |
| TAIL | 加入目前的段作為最後一個 DW，Last BE = `wstrb`，關閉 | 產生 1-DW 的段，First BE = `wstrb`，關閉 |
| SPARSE | 關閉目前的段 (Last BE = `1111`)，再產生 1-DW 的段，First BE = `wstrb`，關閉 | 產生 1-DW 的段，First BE = `wstrb`，關閉 |

另外兩個關閉條件：

- **MPS**：`n` 到達 `mps_dw = 32 << mps_q` 時關閉 (128B → 32 DW，256B → 64 DW)。`mps_q` 是在該 burst 的 AW 被接受時對 `cfg_mps` 取樣的值。切割以「從段的起點數 DW 數」為準，不對齊 MPS 邊界 (PCIe 只要求 payload ≤ MPS，沒有要求 MWr 對齊)。
- **最後一拍** (beat 計數器到 `awlen`)：burst 結束，關閉。

關閉時的 Last BE：1-DW 的段送 `req_last_be = 0` (TL 也會強制為 0，`pcie_tl_requester.sv:110`)；多 DW 的段，最後一個 DW 是 FULL 就是 `1111`，是 TAIL 就是該 `wstrb`。

由此保證的不變式 (列為 SVA，見 12.5)：送給 TL 的每一段 `1 ≤ req_len ≤ mps_dw`；`req_len ≥ 2` 時 First BE ∈ {F,E,C,8}、Last BE ∈ {F,7,3,1}；段不跨 4KB。

特殊情況：

- 整個 burst 的 `wstrb` 全為 0：不產生任何 TLP，回 `OKAY`。
- 單拍 narrow 寫入 (`awlen=0`、`awsize<2`)：遮罩後照上表處理，`wstrb` 自然落在 ZERO / HEAD / TAIL / SPARSE 其中一類，產生零或一個 1-DW 的 MWr。
- 不對齊的起始位址 (`awaddr[1:0] != 0`、`awsize=2`)：第一拍只有 `awaddr[1:0]` 以上的 lane 合法，但 master 可以只打其中**任意子集** (例如 `awaddr[1:0]=1` 時送 `0010`)，不一定是 HEAD 類。不論是哪一類，照表處理即可。`req_addr` 的 bit[1:0] 被 TL 忽略 (`pcie_tl_requester.sv:107`)。

### 5.4 把段送進 TL

Bridge 採 **段級 store-and-forward**：一段的所有 DW 都進了 W buffer、段描述 (位址、`len`、First/Last BE) 確定之後，才向 TL 發 header。理由有三個，都來自 TL 的實際行為：

1. `req_len` 與 Last BE 要到段關閉才知道 (被 WSTRB 樣式決定)。
2. TL 的 P header 一進佇列 `p_pending` 就成立 (`pcie_tl_requester.sv:211`)，但要等完整的 payload 進了 data FIFO 才 `p_valid` (`:212`)。`p_pending` 成立期間，TX 仲裁不送任何 MRd，也不送「在這個 header 排入之後才出現」的 Completion (`pcie_tl_tx.sv:139-152` 的 `cpl_p_ahead`；較早就 valid 的 Completion 仍可先走)。若 header 先進去而 AXI master 的 W 遲遲不來，TX 的這些流量就被一個湊不齊的 MWr 卡住 (架構書 G-08)。Store-and-forward 保證的是：**header 握手之後，payload 的到齊不再依賴 AXI W channel 的進度**，只依賴 TL 自己的 `wd_ready`。(`p_pending` 實際維持多久還取決於 PH/PD credit 與 `tx_ready`，那是 link 的事。)
3. `req_len` 超過 P data FIFO (預設 128 DW) 會永久卡死 (G-07)。段長 ≤ `mps_dw` ≤ 64 DW (預設 `MPS_SUPPORTED=1`) 恆小於 128。

送出步驟 (`pcie_axi_ob_arb`)：

1. 取得仲裁 (見 11.2)。若該 burst 已被標記失敗，或 `link_up = 0`，或 `cfg_bus_master_en = 0`：不發 `req_valid`，把該段的 DW 從 W buffer 丟掉，標記 burst 失敗 (5.2 第 6 項)。這個檢查是必要的：這兩個條件下 `req_ready` 對新的寫入恆為 0 (`pcie_tl_requester.sv:149-151`)，等下去 AXI 會卡死。
2. `req_valid = 1`、`req_wr = 1`、`req_addr`、`req_len`、`req_first_be`、`req_last_be`，保持到握手。等待中若 `link_up` 或 `cfg_bus_master_en` 掉下，撤回 `req_valid` 並走步驟 1 的失敗路徑。撤回是安全的：requester 在握手前不鎖存任何東西 (`req_fire = req_valid && req_ready`，`:153-156`)。
3. 握手後，送 `len` 個 `wd_*` beat，最後一個帶 `wd_last`。`wd_valid` 一路為 1；`wd_ready` 可能因 P data FIFO 滿而暫時為 0 (`:200`)，等它即可。**一旦 header 握手成功，不論之後 link 狀態如何，一定把剛好 `len` 個 DW 送完。** 這是 TL 的 `wr_bal` 機制要求的：link down 時 TL 清掉佇列，並以 `wr_bal` 記住應用端「還欠」的 payload，之後照數丟棄，期間 `wd_ready` 維持 1 (`pcie_tl_requester.sv:141-178`、`:200`，架構書 9.3 R-01)。Bridge 若自作主張停送，TL 的 header / payload 對應會永久錯位。
4. 因為永遠是 header 先握手、payload 後送，`wr_bal < 0` (payload 先到) 的情況不會發生，`drop_hdr` 路徑 (`req_ready` 的第一項) 也就不會被用到。

### 5.5 B response 的時機 (posted 語意)

**規則：一個 burst 的所有段都已交給 TL (每一段的 header 握手、且最後一段的 `wd_last` 握手完成)，或已被丟棄，就回 B。** 不等 TLP 真的送上 link，更不等 Host 寫入。

`BRESP` 的決定：

- 每個 burst 有一個 `link_fell` 旗標：從 AW 被接受到 B 產生之間，只要有任何一拍 `link_up = 0` 就設起來。旗標成立的 burst 一律回 `SLVERR`，尚未送出的段全部丟棄。只在「送 header 的那一刻」看 `link_up` 的準位是不夠的：link 可能在段 A 的 payload 傳送中掉下又在段 B 的 header 之前恢復，TL 已經把 A 清掉 (`pcie_tl_requester.sv:181-198` 的 FIFO `clr`)，而段 B 照常送出，沒有 `link_fell` 的話會回 `OKAY`。
- 任何一段因 BME=0 被丟棄：`SLVERR`。
- 其餘：`OKAY`。

為什麼可以提早回：

- MWr 是 Posted request，PCIe 上本來就沒有 Completion。TL 的應用介面沒有「MWr 已送出」的指示，Host 端的錯誤 (例如 MWr 打到沒人認領的位址) 在 PCIe 上也是靜默丟棄。所以「晚回 B」得不到 Host 端的任何資訊。
- **順序論證**：AXI master 收到 B 之後才發的 AR，讀到的必須是新資料。B 發出時該 burst 的 MWr header 已全部在 TL 的 P header 佇列裡 (或已送出)。之後的 AR 產生的 MRd 走同一個 `req_*` channel，握手時間一定在後。TL 的 TX 仲裁保證 MRd 不會越過任何已排入的 Posted (`p_pending` 成立時不送 NP，`pcie_tl_tx.sv:149-152`，架構書 6.4)。上了 link 之後，PCIe 的 ordering 規則同樣不允許 Non-Posted 越過 Posted。所以 Host 一定先看到寫入。這個論證不依賴 bridge 的仲裁策略，只依賴「B 在 header 握手之後」。

為什麼不再更早 (例如最後一個 W beat 收到就回)：交給 TL 之前 bridge 還有機會發現 link down / BME = 0 並回 `SLVERR`；一旦回了 `OKAY` 就無法更正。等到最後一段的 `wd_last` 只多幾十個 cycle，卻讓「burst 進行中 link 掉下」全部都能回報。

提早回的代價與適用範圍 (必須讓軟體與整合者知道)：

- `BRESP = OKAY` 的意思是「已交給 PCIe TL 排隊」，不是「已寫到 Host」。
- **對 AXI 記憶體型別的偏離**：`AWCACHE[0] = 0` (non-bufferable) 的寫入，AXI 要求 response 來自最終目的地。本 bridge 不看 `AWCACHE`，一律 early B。整合規則：把 PCIe 視窗當成「bufferable 的 Device」來使用 (Arm 的 Device-nGnRE)，不要假設 nGnRnE 的語意。需要「確定寫到了」的軟體，照 PCIe 的慣用手法在寫入後對同一裝置做一次讀取 (讀取的 Completion 回來就代表前面的 Posted 都已被 Host 處理)。是否提供硬體模式列為 D-11。
- **順序論證只涵蓋經過這個 bridge 的讀取** (以及 Host 讀 BAR0 的 CplD：它不會越過較早排入的 MWr)。若軟體在 B 之後用**別的路徑**通知 Host (例如 GPIO、另一條匯流排上的 doorbell)，Host 可能在 MWr 到達前就去讀資料而看到舊值。
- B 之後若 link down，TL 會清掉佇列中的 MWr (架構書 9.3)，資料遺失而 AXI 側無從得知。唯一的線索是 `INT_STATUS.LINK_DOWN`。軟體看到這個位元應假設最近的寫入可能沒有送達。
- 一個 burst 被切成多段時，可能前幾段已送出、後面的段因 link down / BME 被丟棄，此時 `BRESP = SLVERR`，但部分資料已經寫到 Host。AXI 的 `SLVERR` 本來就不保證「完全沒寫」。

### 5.6 範例：一個 AXI burst 變成 5 個 MWr

設定：`cfg_mps = 0` (128B = 32 DW)；ATU 視窗 0：`AXI_BASE = 0x8000_0000`、`AXI_LIMIT = 0x8FFF_FFFF`、`PCIE_BASE = 0x0000_0001_2000_0000`。

AXI：`AWADDR = 0x8000_1E02`、`AWLEN = 59` (60 拍)、`AWSIZE = 2`、`AWBURST = INCR`、`AWID = 5`。
涵蓋 DW 位址 `0xE00` 到 `0xEEC` (page 內 offset)；4KB 檢查：`addr[11:2] + awlen = 0x380 + 59 = 955 ≤ 1023`，不跨頁。轉換後 DW 0 的位址 = `0x1_2000_1E00`。第一拍的合法 lane 遮罩 = `1100`。

| Beat | `WSTRB` | 類別 | Segmenter 動作 |
|---|---|---|---|
| 0 | `1100` | HEAD | 開段 A (不對齊起點，只寫 byte 2、3) |
| 1–31 | `1111` | FULL | 加入段 A；第 31 拍時 `n = 32 = mps_dw`，關閉 A |
| 32–39 | `1111` | FULL | 開段 B，加入 |
| 40 | `0000` | ZERO | 關閉 B；這一拍不寫 |
| 41–49 | `1111` | FULL | 開段 C，加入 |
| 50 | `0101` | SPARSE | 關閉 C；產生 1-DW 的段 D |
| 51–58 | `1111` | FULL | 開段 E，加入 |
| 59 (最後一拍) | `0011` | TAIL | 加入 E 作為最後一個 DW，關閉 |

送上 link 的 TLP (全部是 4DW header，因為位址 ≥ 4GB；Tag = 0、TC/Attr = 0，架構書 3.6)：

| MWr | Address | Length (DW) | First BE | Last BE | 對應的 beat |
|---|---|---|---|---|---|
| A | `0x1_2000_1E00` | 32 | `1100` | `1111` | 0–31 |
| B | `0x1_2000_1E80` | 8 | `1111` | `1111` | 32–39 |
| C | `0x1_2000_1EA4` | 9 | `1111` | `1111` | 41–49 |
| D | `0x1_2000_1EC8` | 1 | `0101` | `0000` | 50 |
| E | `0x1_2000_1ECC` | 9 | `1111` | `0011` | 51–59 |

`BID = 5`、`BRESP = OKAY` 在 MWr E 的最後一個 `wd` beat (`wd_last`) 握手之後發出，此時 A–E 可能都還在 TL 的 P 佇列等 credit，還沒上 link。

---

## 6. Outbound 讀取路徑 (AR → MRd → CplD → R)

### 6.1 流程

```
AR 接受 -> 檢查/ATU -> 切成 1..N 個讀取段 (segment)
每一段: 配置 segment table 項目 + reorder buffer 空間  (配不到就等)
        -> ob_arb: 檢查 link_up && BME -> req_valid (MRd) 握手, 記下 req_tag -> tag map
cpl_* : 依 cpl_tag 查 tag map -> 檢查 Byte Count / Lower Address -> 寫入該段在 reorder buffer 的位置
R     : 依 segment table 的順序 (= AR 順序) 從 reorder buffer 讀出
```

### 6.2 接受時的檢查

與 5.2 相同的六項 (狀態位元換成 `OB_RD_ATU_MISS`、`OB_RD_NOT_READY`；第 6 項只看發 MRd 當時的 `link_up` / BME，已發出的 MRd 遇到 link down 由 9.2 處理)。被拒絕的讀取在 segment table 佔一個「無資料段」(`nodata = 1`，長度 = `arlen+1`，不佔 reorder buffer)，輪到它時輸出 `arlen+1` 拍 `RDATA = 0`、對應的 `RRESP`，最後一拍 `RLAST`。這樣錯誤回應自然排在正確的順序裡。

### 6.3 切割規則

- 一個 AR 涵蓋 `ndw = arlen + 1` 個 DW (`arsize = 2`)，或 1 個 DW (單拍 narrow)。起始 DW 位址 = `pcie_addr & ~3`。
- 每段最多 `seg_max = min(mrrs_dw, 256)` 個 DW，`mrrs_dw = 32 << mrrs_q`。`mrrs_q` 是在該 AR 被接受時對 `CTRL.MRRS` 取樣的值 (與 `mps_q` 在 AW 接受時取樣相同)，所以軟體隨時可以改 `CTRL.MRRS`，新值從下一個 AR 生效。從起點依序切，不對齊 MRRS 邊界。
- 4KB：同 4.2，不需額外切割。
- First BE：第一段的 First BE 取自 AXI 第一拍實際涵蓋的 lane，其餘段為 `1111`：

  ```
  lo  = araddr[1:0]
  hi  = (araddr[1:0] | ((1 << arsize) - 1))        // 該 beat 所在的 size 對齊區塊的最後一個 lane
  fbe = lane lo..hi 為 1
  ```

  例如 `arsize=2, araddr[1:0]=1` → `1110`；`arsize=0, araddr[1:0]=2` → `0100`；`arsize=1, araddr[1:0]=2` → `1100`。
- Last BE：`1111` (段長 1 時送 0，TL 也會強制)。多拍 burst 的最後一拍一定是完整的 DW。
- TL 的限制都被滿足：`req_len` 在 1..256 之間 (G-20)，不跨 4KB。

### 6.4 MRRS 的來源 (G-06) — 開放決策 D-01

問題：規格要求 requester 的 MRd 不得超過 Device Control 的 Max_Read_Request_Size。`pcie_tl_cfg_space` 有解碼這個欄位 (`mrrs = devctl_q[14:12]`，`pcie_tl_cfg_space.sv:184`；reset 值 `010b` = 512B，`:75`)，也拉到了 `pcie_tl_top` 內部 (`pcie_tl_top.sv:145`、`:221`)，但沒有接到任何模組，也沒有輸出 port。Bridge 從 port 上拿不到它。

| 選項 | 作法 | 優點 | 缺點 |
|---|---|---|---|
| (a) Bridge 暫存器 | `CTRL.MRRS[2:0]`，reset 值 `000b` (128B)。SoC 軟體負責設成不大於 Host 設定的值 | 不動既有檔案。128B 是 MRRS 的最小編碼，預設值在任何 Host 設定下都合法 | Host 改了 Device Control，bridge 不會自動跟上；預設 128B 讀取效率低 |
| (b) `pcie_tl_top` 加 `cfg_mrrs` 輸出 | 在 `pcie_tl_top.sv` 加一個 output 與一行 `assign cfg_mrrs = mrrs;` | 正確解法，自動跟隨 Host | **修改既有檔案**；`tb/tb_top.sv` 的 DUT 例化若用具名連接則不受影響，但仍違反硬性規則 |
| (c) 階層參照 | `pcie_tl_axi_top` 內直接寫 `u_tl.mrrs` | 不動既有檔案，自動跟隨 | 在 RTL 中做 hierarchical reference 多數合成流程不接受，是壞習慣 |
| (d) 在 `rx_*` 上監聽 CfgWr0 | 新邏輯在 pass-through 的 `rx_*` 上解出寫到 Device Control 的 CfgWr0，自己維護一份 MRRS 鏡像 | 不動既有檔案、可合成、自動跟隨 | 要複製一份 TL 的接受條件 (BE、Malformed、poisoned 被丟棄、credit 等)，任何一處不一致鏡像就會錯；為一個 3-bit 欄位重做半個 parser |

**建議：(a) 作為 RTL 行為，再用 (c) 的手法只做檢查。** 也就是 RTL 用暫存器；另外在新的 checker 檔案裡用 `bind` 掛進 `pcie_tl_top`，以一條 SVA 檢查「TL 送出的每個 MRd 的 `req_len` ≤ `32 << mrrs`」(bind 進去的 checker 看得到內部的 `mrrs`)。這樣模擬時軟體設錯會被抓到，而 RTL 仍可合成、既有檔案不動。日後若允許改既有檔案，(b) 只要改兩行，`CTRL.MRRS` 可以保留成「上限」(取兩者較小值)。

本文件其餘部分以 (a) 為準。

### 6.5 Tag 與 AXI ID 的關係

這是兩套完全獨立的編號，bridge 用兩張表把它們接起來：

| | AXI ID | PCIe Tag |
|---|---|---|
| 誰決定 | SoC master | TL 的 requester：握手當拍由 `req_tag` 輸出最小的空 Tag (`pcie_tl_requester.sv:87-97`) |
| 數量 | `2^S_AXI_ID_W` | 32 (5 bit) |
| 對應的單位 | 一個 AXI 交易 (burst) | 一個 MRd TLP (一個**段**) |
| 可否重複 | 同一個 ID 可以有多筆 outstanding | Outstanding 期間唯一 |
| 作用 | master 用來配對回應；規定同 ID 的回應順序 | Host 的 Completion 帶回來，用來找回是哪個 MRd |

- **Segment table**：環狀佇列，`OB_RSEG_MAX` 項，依配置順序 (= AR 接受順序、同一個 AR 內依位址順序)。每項：

  | 欄位 | 說明 |
  |---|---|
  | `state` | `FREE` / `ALLOC` (已配置未發出) / `ISSUED` (MRd 已握手) / `DONE` (資料到齊或已終止) |
  | `id` | `ARID` |
  | `addr` | 該段起始 DW 的 PCIe 位址低 7 bit (`[6:2]` 供 Lower Address 檢查)；另存該段對應的 AXI 位址，出錯時寫入 `OB_ERR_ADDR` |
  | `fbe_lo` | First BE 的第一個有效 lane (`lo`，6.3)；只有 AR 的第一段可能非 0 |
  | `len` | 段長 (DW) |
  | `base` | 在 reorder buffer 的起始位置 |
  | `rcv` | 已寫入的 DW 數 |
  | `out` | 已從 R 輸出的 DW 數 |
  | `last_seg` | 是該 AR 的最後一段 (決定 `RLAST`) |
  | `term`、`term_resp` | 已終止：`rcv` 之後的 beat 不會有資料，用 `term_resp` 回應 |
  | `nodata` | 6.2 的錯誤段 |

- **Tag map**：32 項，`{valid, seg_idx}`。MRd 握手那一拍 (`req_valid && req_ready && !req_wr`) 以 `req_tag` 為索引寫入；該 Tag 的最後一個 completion beat (`cpl_last`)、`cto_valid` 或 link down 時清除。

`OB_RSEG_MAX` (預設 8) 遠小於 32，所以正常情況下 Tag 不會用盡。但 Completion Timeout 之後 Tag 會被隔離一段時間 (QUAR / DRAIN，`pcie_tl_requester.sv:360-366`)，那時 `req_ready` 對讀取可能暫時為 0，bridge 只是等待。

### 6.6 Completion 重組與 reorder buffer

TL 交給應用端的 Completion 流有這些性質 (全部來自 RTL)：

- 只有通過比對的 Completion 才會出現在 `cpl_*` (`pcie_tl_rx.sv:327-329`)；Unexpected 的被 TL 丟掉。
- 一個 TLP 的資料是連續的 beat，`cpl_sop` / `cpl_eop` 標出 TLP 邊界；`cpl_tag`、`cpl_status`、`cpl_byte_count`、`cpl_lower_addr`、`cpl_poisoned` 在整個 TLP 期間不變 (`:377-386`)。
- 不同 Tag 的 Completion 以 TLP 為單位交錯；同一個 Tag 的多個 Completion (Host 在 RCB 邊界分割) 依位址遞增 (PCIe 對 completer 的要求；TB 的 `pcie_rc_responder_seq` 也是這樣做)。
- `cpl_last` 在該請求最後一個 Completion 的最後一拍成立；`Status ≠ SC` 的 Completion 一律視為最後一個 (架構書 3.7 步驟 5)。
- 無資料的 Cpl 也佔一拍，`cpl_data = 0`、`cpl_sop = cpl_eop = 1` (`:359`、`:377-379`)。
- **TL 不檢查的事 (G-10)**：Byte Count 與 Lower Address 的一致性、總資料量。中間某一筆 Completion 遺失但最後一筆有到時，Tag 照樣被釋放、不會逾時 (架構書 9.5 的限制)。隔離期之後才到的舊 Completion 可能配對到重新配出的 Tag (同上)。所以 bridge 不能假設「到手的資料一定是連續、屬於這個請求的」。

重組方式：

- 每個資料 beat 寫到 `rbuf[(base + rcv) mod OB_RBUF_DW]`，`rcv++`。
- **每個 Completion TLP 的第一拍 (`cpl_sop`，status = SC) 做一致性檢查，不符就不收**：

  ```
  exp_bc = (rcv == 0) ? ((len == 1) ? (hi - lo + 1) : (4*len - fbe_lo))   // 整段的 byte 數
                      : 4 * (len - rcv);                                   // 剩餘的 byte 數
  exp_la = (rcv == 0) ? {addr[6:2], fbe_lo}
                      : {addr[6:2] + rcv[4:0], 2'b00};
  ok     = (cpl_byte_count == exp_bc) && (cpl_lower_addr == exp_la);
  ```

  `ok = 0`：這個 TLP 的資料**全部不寫入**，段標成 `term`、`term_resp = SLVERR`，設 `OB_RD_CPL_ERR`；該 Tag 之後的資料 (直到 `cpl_last` 清掉 tag map) 一律丟棄。這樣「中間遺失一筆」時，後面那筆的資料不會被寫到錯的位置再以 `OKAY` 送出；在 mismatch 之前已收下、已輸出的 DW 本身是正確的。
- Reorder buffer 每個 word 33 bit：`{bad, data[31:0]}`，`bad = cpl_poisoned`。
- `cpl_status != SC` 的 beat **不寫入資料** (不論該 TLP 有沒有帶 payload；TL 會把帶資料的非 SC Completion 當資料送出來，G-10)，而是把段標成 `term`。
- `cpl_last` 且 status = SC：若 `rcv == len` 則段為 `DONE`；若 `rcv < len` (Host 少給資料) 標成 `term`、`term_resp = SLVERR`，設 `OB_RD_CPL_ERR`。
- `rcv == len` 之後又來資料 (Host 多給)：丟棄，設 `OB_RD_CPL_ERR`。Bridge 必須自己擋，否則會寫壞下一段的空間。
- 已知限制：
  - Host 對 MRd 回 Status = SC 但不帶資料的 Cpl (違規) 時，`cpl_*` 介面上看起來和 1-DW 的 CplD 一樣。Byte Count / Lower Address 檢查通過的話，bridge 會把它當成一個 DW 的 0 收下；段長 > 1 時後續會因資料不足或檢查不符而以 `SLVERR` 結束。
  - 隔離期之後才到、又剛好通過 Byte Count / Lower Address 檢查的舊 Completion 無法分辨 (TL 的 Tag 重用限制，bridge 這一層解決不了)。

**空間預留 (避免死結的關鍵)**：MRd 握手之前，該段的 `len` 個 DW 已經在 reorder buffer 配置好。空間在 R beat 握手讀出時歸還。因此 bridge 的 `cpl_ready` **恆為 1**：TL 的 RX parser 永遠不會因為 AXI master 的 `RREADY` 慢而卡在 `S_CPL_DATA`，也就不會擋住後面的 inbound MWr / MRd (架構書 G-08 的 head-of-line blocking)。這和 TL 自己對 RX buffer 做 Completion 預留是同一個想法 (架構書 6.3)，只是往上再做一層。

**Buffer 大小**：`OB_RBUF_DW` ≥ 最大的段 (256 DW)。預設 512 DW 可容納兩個最大的 burst。TL 那邊每個 MRd 另外預留 `len + 4 × (ceil(len/16) + 1)` DW 的 RX buffer (`pcie_tl_requester.sv:117-128`)，256 DW 的段要 324 DW，預設 `CPL_BUDGET = 1696` DW 可以同時容納 5 個。

**R channel 順序**：輸出指標永遠指向 segment table 最舊的一項，把它的 `len` 個 beat 輸出完才換下一項。

- 同一個 `ARID` 的回應依 AR 順序：成立 (AXI 的強制規則)。
- 不同 `ARID`：AXI **允許**亂序與交錯，但不要求。本設計**不亂序、不交錯** (D-04)。理由：(1) 全部依 AR 順序輸出永遠合法；(2) 只需要一條環狀 buffer 加一個輸出指標，不需要 per-ID 佇列；(3) 你在波形上可以清楚看到「資料已經到了 buffer，但因為前面的段還沒齊而等待」。代價是 head-of-line blocking：前一個讀取慢 (或正在等 Completion Timeout)，後面的讀取即使資料到齊也要等。
- 段內可以邊收邊出：只要 `out < rcv` 就可以輸出，不必等整段到齊 (能這樣做是因為每個 TLP 在寫入前已通過上面的一致性檢查)。
- `RLAST`：`last_seg` 的段的最後一拍。每個 AR 一定剛好輸出 `arlen+1` 拍。

### 6.7 逐拍的 RRESP

AXI 的 `RRESP` 每一拍獨立，而且出錯也必須把 burst 的所有拍送完。對應方式：

| 這一拍的來源 | `RDATA` | `RRESP` |
|---|---|---|
| 正常的 CplD 資料 (`bad = 0`) | 資料 | `OKAY` |
| Poisoned CplD 的資料 (`bad = 1`) | 資料照給 (不可信任) | `SLVERR` |
| 段已 `term`，位置 ≥ `rcv`：UR Completion (`001`)，或**保留的 status** (規格要求視為 UR，架構書 G-10) | 0 | `DECERR` |
| 同上：CA Completion (`100`) | 0 | `SLVERR` |
| 同上：CRS (`010`，對 Memory 請求屬違規)、資料不足、Byte Count / Lower Address 不符 | 0 | `SLVERR` |
| 同上：Completion Timeout (`cto_valid` 且 `cto_tag` 命中) | 0 | `SLVERR` |
| 同上：link down | 0 | `SLVERR` |
| `nodata` 段 (ATU miss) | 0 | `DECERR` |
| `nodata` 段 (不支援的請求、`OB_EN=0`、BME=0、link down 時發出) | 0 | `SLVERR` |

- UR 對應 `DECERR` 的理由：UR 在 PCI 的語意是 Master Abort (沒有裝置認領這個位址，TL 也因此設 Status.Received Master Abort，架構書 9.2)，和 AXI 的 decode error 同義。CA 是裝置認領了但拒絕，對應 `SLVERR`。
- 一個 burst 被切成多段時，各段是獨立的 MRd，可能有的成功有的失敗，`RRESP` 會在段的邊界改變。
- Completion Timeout：架構書 9.5 說「之前已送出的部分資料作廢」。在 bridge 這一層，逾時前已收到的 DW 可能已經以 `OKAY` 輸出了 (邊收邊出)，其餘的拍回 `SLVERR`。Master 只要看到 burst 中任何一拍非 `OKAY` 就應該把整個 burst 視為失敗。TL 保證 `cto_valid` 之後、隔離期之內不會再有該 Tag 的資料 (`cpl_hold` 與隔離機制，`pcie_tl_requester.sv:288-291`、`:360-366`)，所以 bridge 在 `cto_valid` 當拍清掉 tag map 即可。

### 6.8 範例：被切割、Completion 交錯的讀取

設定：`CTRL.MRRS = 0` (128B = 32 DW)；ATU 同 5.6；RC 的 RCB = 64 bytes。

AXI：`ARADDR = 0x8000_2040`、`ARLEN = 47` (48 拍 = 192 bytes)、`ARSIZE = 2`、`ARID = 3`。轉換後 `0x1_2000_2040`。

切成兩段：

| 段 | MRd Address | Length | First/Last BE | TL 配的 Tag | Reorder buffer | TL 的 RX 預留 |
|---|---|---|---|---|---|---|
| S0 | `0x1_2000_2040` | 32 | `F` / `F` | 0 | [0..31] | 32 + 4×(2+1) = 44 DW |
| S1 | `0x1_2000_20C0` | 16 | `F` / `F` | 1 | [32..47] | 16 + 4×(1+1) = 24 DW |

Host 回的 Completion (到達順序由上而下)：

| # | Tag | Length | Byte Count | Lower Addr | 檢查 (`exp_bc` / `exp_la`) | `cpl_last` | 寫入位置 | 當下 R channel |
|---|---|---|---|---|---|---|---|---|
| 1 | 0 | 16 | 128 | `0x40` | 4×32 = 128 / `0x40` | 0 | [0..15] | 輸出 beat 0–15 (`RID=3`、`OKAY`) |
| 2 | 1 | 16 | 64 | `0x40` | 4×16 = 64 / `0x40` | 1 | [32..47]，S1 完成，Tag 1 釋放 | **停住**：S0 的 beat 16 還沒到，S1 的資料只能等 |
| 3 | 0 | 16 | 64 | `0x00` | 4×(32−16) = 64 / `0x00` | 1 | [16..31]，S0 完成，Tag 0 釋放 | 輸出 beat 16–31，接著 beat 32–47，第 47 拍 `RLAST = 1` |

觀察重點：一個 `ARID = 3` 的交易用掉了 Tag 0 與 Tag 1；#2 比 #3 早到但晚輸出；Byte Count 是「這個 MRd 還剩多少 byte」而不是這包的長度；Lower Address 是該包第一個 byte 位址的低 7 bit。若 #1 遺失，#3 的 Byte Count (64) 與預期 (128) 不符，S0 整段以 `SLVERR` 結束。

---

## 7. Inbound 路徑 (BAR0 → M_AXI)

### 7.1 TL target 介面的實際行為

| 項目 | 行為 | 位置 |
|---|---|---|
| 寫入 | MWr 的每個 DW 各做一次 `tgt_wr` 握手。位址 = BAR0 內的 offset (已用 `bar0_mask` 遮罩)、DW 對齊。第一個 DW 用 First BE、最後一個用 Last BE、其餘 `1111`；BE 可能為 0 (zero-length write) 或不連續。`tgt_wr_ready = 0` 時 RX parser 停在 `S_MWR`，**排在後面的所有 TLP (包含 outbound 讀取的 Completion) 都出不來** | `pcie_tl_rx.sv:352-373` |
| 讀取位址 | Completer 把 MRd 依 MPS 對齊的區塊分 chunk，每個 chunk 連續發出最多 `mps_dw` 個 `tgt_rd` 握手 (不等資料回來)。chunk 之間 `tgt_rd_valid` 會掉下 | `pcie_tl_completer.sv:116`、`:132`、`:218-223` |
| 讀取資料 | `tgt_rdata_valid` 沒有 back-pressure，必須依位址發出的順序回傳，沒有 Tag，一拍最多一筆 | 架構書 4.2 |
| 讀取一律整個 DW | `tgt_rd` 沒有 BE。BE 只影響 Byte Count / Lower Address，不會傳到 target。Zero-length read 也會發出一次 `tgt_rd` (G-19) | 架構書 5.4、G-19 |
| Link down | `tgt_rd_valid` 被 `link_up` gate；已發出未回的讀取被標為 stale，回來時丟棄。**每個已握手的 `tgt_rd` 都必須剛好回一個 `tgt_rdata_valid`**，否則 `rd_out` / `rd_stale` 計數會錯 | `pcie_tl_completer.sv:114-131` |
| 沒有錯誤輸入 | Completer 只會回 SC 或 UR | G-22 |

整合限制 (由上表第 4 列而來，與 G-22 並列)：Host 的 byte 讀取、zero-length (flush) 讀取，在 M_AXI 上都是一筆完整 DW 的 AXI 讀取。SoC 側若把 read-to-clear 或 pop-on-read 的暫存器放在 BAR0 對應的範圍，會被這些讀取觸發副作用。Bridge 無法避免 (它看不到 BE)。

### 7.2 位址轉換

```
m_axi_awaddr / m_axi_araddr = { IB_BASE[31:N], tgt_addr[N-1:0] }     N = BAR0_SIZE_LOG2
```

`IB_BASE` 的低 N bit 固定為 0 (BAR 大小對齊)。只有一個 BAR，所以只有一組轉換。位址在 `tgt_wr` / `tgt_rd` 握手那一拍組好並鎖存；軟體請在 `CTRL.IB_EN = 0` 時改 `IB_BASE`。

### 7.3 寫入

- `tgt_wr_be == 0`：直接接受並丟棄，不發 AXI 交易 (不會改變任何東西，省一筆交易)。
- `CTRL.IB_EN = 0` (握手當拍的值)：接受並丟棄，設 `INT_STATUS.IB_DISABLED`。
- 其餘：鎖進深度 1 的 AW/W 暫存，AW 與 W 同時提出 (`awvalid`、`wvalid` 各自保持到自己的 `ready`，互不等待；slave 即使等兩個 VALID 都到才給 READY 也不會互鎖)，`wstrb = tgt_wr_be`、`wlast = 1`。
- **計數點**：`wr_out` 在 **`tgt_wr_valid && tgt_wr_ready` 握手那一拍**加 1 (被丟棄的寫入不計)，B 握手時減 1。不可以改成「AW 發出時」才加：寫入被 TL 交出來之後、AW 被 `awready` 接受之前，它已經是「較早的寫入」，必須被 7.4 的規則 IB-1 看見，否則後面的讀取會搶在它前面。
- `tgt_wr_ready = (wr_out < IB_WR_MAX) && AW/W 暫存為空` (或該筆會被丟棄)。**不依賴讀取的狀態。**
- `bresp != OKAY`：見 7.5。

**`IB_WR_MAX` 預設為 1 的理由**：PCIe 要求 Posted 不得越過 Posted。同一個 AWID 的多筆寫入同時 outstanding 時，AXI 只保證 **B 的順序**，不保證打到**不同 slave** 的寫入實際生效的先後。例如 Host 先寫資料到 DDR、再寫一個旗標到周邊暫存器；兩筆若同時在 interconnect 裡，旗標可能先生效。`IB_WR_MAX = 1` 表示每筆寫入等 B 回來才發下一筆，順序由 B 保證。代價是 inbound 寫入的吞吐量受 slave 的 AW→B 延遲限制。BAR0 只對應到單一 slave 時可以調大 (D-13)。

同樣的理由，`IB_AXI_ATTR.CACHE` 預設 `0000` (non-bufferable)：B 代表寫入已到最終目的地。改成 bufferable 時，B 可能來自中間的元件，AXI 要求給出 response 的中間元件自己負責之後交易的可見性與順序，在單一路徑上 IB-1 仍成立，但跨 slave 的 Posted 順序就得靠 interconnect 的實作，整合者要自行確認。

### 7.4 讀取與順序

PCIe 的規則是 Non-Posted (MRd) 不得越過較早的 Posted (MWr)：Host 先寫後讀，讀到的必須是新值。TL 的 RX parser 是單一路徑、一次處理一個 TLP，所以在 `tgt_*` 介面上，**較早的 MWr 的所有 `tgt_wr` 握手一定早於較晚的 MRd 的第一個 `tgt_rd_valid`**。但 AXI 的寫入 channel 與讀取 channel 之間沒有任何順序保證。AXI 規格的說法是：master 若需要讀寫之間的順序，必須等前一筆交易完成 (收到 B) 再發下一筆。所以：

> **規則 IB-1**：一個讀取 chunk 的 `tgt_rd` 要等「它出現時已被接受的所有寫入」都收到 B 才接受。
>
> 實作 (`wr_ahead` 快照，與 TL TX 的 `cpl_p_ahead` 是同一個手法)：
> ```
> tgt_rd_valid 由 0 變 1 的那一拍 : rd_armed <= 1;  wr_ahead <= wr_out_nxt   (含當拍的握手與 B)
> 每個 B 握手                     : if (wr_ahead != 0) wr_ahead <= wr_ahead - 1
> tgt_rd_ready = rd_armed && (wr_ahead == 0) && (rd_out < IB_RD_MAX) && AR 暫存為空
> tgt_rd_valid 掉下 (chunk 結束或 link down) : rd_armed <= 0
> ```
> 所有寫入用同一個 AWID，B 依 AW 順序回來，所以前 `wr_ahead` 個 B 正好就是較早的那些寫入。

反方向 (較晚的 MWr 與較早的 MRd)：PCIe 允許、而且為了避免死結**要求** Posted 能越過 Non-Posted。因此 bridge **不**讓讀取擋住寫入：`tgt_wr_ready` 與讀取狀態無關，M_AXI 上讀與寫可以同時進行。

為什麼不做「有讀取時不收寫入」的類別序列化 (草稿階段曾考慮)：`tgt_wr_ready = 0` 會讓 RX parser 停在 `S_MWR`，排在那個 MWr 後面的 Completion 全部被擋住，outbound 讀取的延遲就變成取決於 M_AXI 讀取的延遲，等於把 6.6 用預留空間消掉的 head-of-line blocking 又放回來。用快照而不是「`wr_out == 0` 才讀」的理由：讀取等待期間 Host 若持續送寫入，`wr_out` 可能一直不歸零而餓死讀取；快照只等固定數量的 B，一定會結束。

較晚的寫入與較早的讀取打到同一個位址時，讀到新值或舊值都合法 (PCIe 本來就不保證)，scoreboard 兩者都接受 (12.4)。

讀取本身：

- 每個 `tgt_rd` 握手發一筆 AR (`arlen = 0`、`arid = 0`)。可以 pipeline：最多 `IB_RD_MAX` 筆 outstanding。`rd_out` 在 `tgt_rd` 握手時加 1、`tgt_rdata_valid` 時減 1。全部用同一個 ID，AXI 保證同 ID 的 R 依 AR 順序回來，剛好符合 `tgt_rdata` 「依序回傳、沒有 Tag」的要求。
- **回傳來源佇列** (深度 `IB_RD_MAX`)：每個被接受的 `tgt_rd` 依序推入一個項目，1 bit：`AXI` (已發 AR，等 R) 或 `SYN` (合成回應，不發 AR)。`tgt_rdata_valid` 只由佇列的**頭**產生：
  - 頭是 `AXI`：`m_axi_rready = 1`，`rvalid` 那一拍產生 `tgt_rdata_valid`，`tgt_rdata = rdata` (`rresp` 為錯誤時改用 `IB_ERR_RDATA`)。
  - 頭是 `SYN`：`m_axi_rready = 0` 一拍，同一拍以 `IB_ERR_RDATA` 產生 `tgt_rdata_valid`。
  
  這樣合成回應不會插到較早的 AXI 讀取前面，也不會和某一拍的 `rvalid` 撞在一起 (一拍只會有一個 `tgt_rdata_valid`)。
- `CTRL.IB_EN` 在每個 `tgt_rd` 握手當拍取樣：為 0 時推入 `SYN`、設 `IB_DISABLED`；為 1 時推入 `AXI` 並發 AR。所以軟體在有讀取 outstanding 時切換 `IB_EN` 也不會打亂順序。
- Link down 不影響已發出的 AXI 交易 (AXI 交易不能中止)。R 回來時照樣給 `tgt_rdata_valid`，由 completer 的 `rd_stale` 丟棄。`SYN` 項目也照樣回。

### 7.5 M_AXI 的錯誤，以及 TL 能 / 不能回報什麼

| 事件 | PCIe 側看到的 | Bridge 的處理 |
|---|---|---|
| `bresp = SLVERR / DECERR` | 什麼都看不到。MWr 是 Posted，沒有 Completion | 設 `INT_STATUS.IB_WR_ERR`；`IB_ERR_ADDR` / `IB_ERR_INFO` 記錄第一筆 |
| `rresp = SLVERR / DECERR` | **Successful Completion**，資料 = `IB_ERR_RDATA` (預設 `0xFFFF_FFFF`) | 設 `INT_STATUS.IB_RD_ERR`；記錄同上 |

讀取錯誤的正確作法是回 Completer Abort，但 target 介面沒有錯誤輸入、completer 也沒有 CA 路徑 (G-22，`pcie_tl_completer.sv:232-234` 只會填 `CPL_SC`)。要做到必須修改 `pcie_tl_completer.sv` 與 `pcie_tl_top.sv`，因此列為 D-05。預設回全 1 是沿用 PCI「讀不到東西就讀到全 1」的慣例，Host 驅動程式多半會把它當成異常值；真正可靠的通知管道是 SoC 本地的 `irq`。

---

## 8. Ordering 分析

| # | 規則 (來源) | Bridge / TL 如何滿足 | 依賴 |
|---|---|---|---|
| O-1 | PCIe：Posted 不得越過 Posted (outbound) | 寫入路徑單一管線：W 依 AW 順序、段依位址順序、一次一個 `req`；TL 的 P header / data FIFO 是先進先出 | 5.1、`pcie_tl_requester.sv:181-192` |
| O-2 | PCIe：Non-Posted 不得越過 Posted | TL TX：`p_pending` 時不送 NP | `pcie_tl_tx.sv:149-152`，架構書 6.4 |
| O-3 | AXI 語意：收到 B 之後發的 AR 必須讀到新資料 | B 在所有 MWr header 握手 (且 payload 交完) 之後才發 (5.5) → 之後的 MRd 在 `req_*` 上一定較晚 → O-2 → link 上 MRd 在 MWr 之後 → Host 依 PCIe 規則先處理寫入。只涵蓋經過本 bridge 的讀取 (5.5 的適用範圍) | 5.5、O-2 |
| O-4 | AXI：AR 與尚未回 B 的 AW 之間沒有順序 | 不保證，也不需要。讀取可能看到新值或舊值 | — |
| O-5 | PCIe：Posted 可以 (且必須能) 越過被擋住的 Non-Posted (outbound) | Link 上：TL TX 在 NP 因 credit 被擋時仍會送 P。Bridge 內部：`ob_arb` 一次只提出一筆請求並保持到握手，等待中的 MRd 會暫時擋住 MWr。在不 loopback 的前提下不會形成死結 (11.4)，但比規則保守，列為 D-07 | 11.2、11.4 |
| O-6 | AXI：同一個 `AWID` 的 B 依 AW 順序 | 寫入 burst 逐一處理，B 依 AW 順序，對所有 ID 都成立 | 5.1 |
| O-7 | AXI：同一個 `ARID` 的 R 依 AR 順序；一個 burst 的 beat 依位址順序 | Segment table 依 AR 順序配置、輸出指標依序前進 | 6.6 |
| O-8 | AXI：不同 `ARID` 的 R 可以亂序 / 交錯 | 允許但不使用，全部依 AR 順序 | D-04 |
| O-9 | PCIe：同一個請求的多個 Completion 依位址遞增；不同請求的 Completion 可以任意順序 | 段內用 `rcv` 計數器依序寫入，並以 Byte Count / Lower Address 驗證連續性；段與段之間用 tag map 分開，可任意交錯 | 6.6 |
| O-10 | PCIe：Completion 不得越過較早的 Posted (同方向) | TL TX 的 `cpl_p_ahead`：Completion 只等它 valid 當時已排入的 P header。Bridge 送 header 時 payload 已齊，不會讓這些 P 湊不齊而拖住 CplD | `pcie_tl_tx.sv:139-168`、5.4 |
| O-11 | PCIe inbound：MRd 不得越過較早的 MWr | 規則 IB-1：`wr_out` 在 `tgt_wr` 握手時計數，讀取等 `wr_ahead` 個 B 回來才發 AR | 7.3、7.4 |
| O-12 | PCIe inbound：MWr 可以 (且必須能) 越過較早的 MRd | `tgt_wr_ready` 不依賴讀取狀態；M_AXI 上讀寫並行 | 7.4 |
| O-13 | `tgt_rdata` 必須依 `tgt_rd` 的順序，一拍一筆 | 所有 AR 同一個 ID (AXI 保證同 ID 依序)；合成回應經回傳來源佇列排在正確位置 | 7.4 |
| O-14 | AXI4：W 的順序等於 AW 的順序 (沒有 WID) | S_AXI：依 AW 順序收 W。M_AXI：AW 與 W 一對一同時提出 | 5.1、7.3 |
| O-15 | PCIe inbound：Posted 不得越過 Posted | AW 依 `tgt_wr` 順序發出；`IB_WR_MAX = 1` 時每筆等 B 才發下一筆，跨 slave 也依序。`IB_WR_MAX > 1` 只保證同一個 slave 內的順序 | 7.3、D-13 |

---

## 9. 錯誤處理與 link down

### 9.1 對應表

| 事件 | 偵測點 | AXI response | `INT_STATUS` 位元 | 其他記錄 |
|---|---|---|---|---|
| Outbound 寫：`OB_EN=0`、非 INCR、size 不支援、跨 4KB | AW 接受 | B `SLVERR` | `OB_UNSUP` | `OB_ERR_*` |
| Outbound 寫：ATU miss | AW 接受 | B `DECERR` | `OB_WR_ATU_MISS` | `OB_ERR_*` |
| Outbound 寫：送段時 `link_up=0` 或 BME=0；或 burst 進行中 link 曾掉下 (`link_fell`) | `ob_arb` / `ob_wr` | B `SLVERR` | `OB_WR_NOT_READY` | `OB_ERR_*` |
| Outbound 寫：B 已回 `OKAY` 之後 link down，MWr 被 TL 清掉 | 無法偵測 | (已回 `OKAY`) | 只有 `LINK_DOWN` | — |
| Outbound 寫：`wstrb` 超出合法 lane、`wlast` 位置不對 | W 接收 | 不影響 response (strobe 被遮罩、結尾依 `awlen`) | `OB_AXI_PROTO` | — |
| Outbound 讀：`OB_EN=0`、非 INCR、size 不支援、跨 4KB | AR 接受 | R 全部 `SLVERR` | `OB_UNSUP` | `OB_ERR_*` |
| Outbound 讀：ATU miss | AR 接受 | R 全部 `DECERR` | `OB_RD_ATU_MISS` | `OB_ERR_*` |
| Outbound 讀：發 MRd 時 `link_up=0` 或 BME=0 | `ob_arb` | 該段 `SLVERR` | `OB_RD_NOT_READY` | `OB_ERR_*` |
| 收到 UR Completion，或保留的 status | `cpl_status = 001`；`011`、`101`–`111` | 該段剩餘的拍 `DECERR` | `OB_RD_UR` | TL：Status.Received Master Abort (只有真正的 UR) |
| 收到 CA Completion | `cpl_status = 100` | 該段剩餘的拍 `SLVERR` | `OB_RD_CA` | TL：Status.Received Target Abort |
| 收到 CRS (對 Memory 請求屬違規) | `cpl_status = 010` | 該段剩餘的拍 `SLVERR` | `OB_RD_CPL_ERR` | — |
| Poisoned CplD | `cpl_poisoned = 1` | 該 TLP 的每個 DW `SLVERR` (資料照給) | `OB_RD_POISON`、`TL_POISONED` | TL：Detected Parity Error 等 (架構書 9.4) |
| Completion Timeout | `cto_valid`、`cto_tag` | 該段剩餘的拍 `SLVERR` | `OB_RD_CTO`、`TL_CPL_TIMEOUT` | TL：Non-Fatal Error Detected |
| Completion 的 Byte Count / Lower Address 不符、資料不足 | 6.6 | 該段剩餘的拍 `SLVERR` | `OB_RD_CPL_ERR` | `OB_ERR_*` |
| Completion 資料過多 | 6.6 | 多的丟棄，response 不變 | `OB_RD_CPL_ERR` | — |
| Link down 時有 outstanding 的讀取 | `link_up` 下降緣 | 所有未完成的段剩餘的拍 `SLVERR` | `OB_RD_LINK_ABORT`、`LINK_DOWN` | — |
| Inbound 寫：`bresp` 錯誤 | M_AXI B | — (PCIe 側無回報) | `IB_WR_ERR` | `IB_ERR_*` |
| Inbound 讀：`rresp` 錯誤 | M_AXI R | — (PCIe 側收到 SC + `IB_ERR_RDATA`) | `IB_RD_ERR` | `IB_ERR_*` |
| Inbound 存取時 `IB_EN=0` | `tgt_*` 握手 | — (寫入丟棄；讀取收到 SC + `IB_ERR_RDATA`) | `IB_DISABLED` | — |
| TL 事件：Malformed / UR / Unexpected Cpl / Poisoned | `err_*` 脈衝 | — | `TL_MALFORMED`、`TL_UR`、`TL_UNEXP_CPL`、`TL_POISONED` | TL 的 Device Status |
| Link 狀態變化 | `link_up` 邊緣 | — | `LINK_DOWN`、`LINK_UP` | `STATUS.LINK_UP` |

所有 `INT_STATUS` 位元都是 sticky、W1C；同一拍設定與清除時設定優先 (與 TL 的 cfg space 相同，`pcie_tl_cfg_space.sv:134`)。`irq = (INT_STATUS & INT_ENABLE) != 0`。

### 9.2 Link down 時各路徑的行為

TL 在 `link_up = 0` 時清空所有 FIFO、Tag 表、預留量，之後**不會**再有任何 Completion，也不產生中止指示 (架構書 9.3 R-04)。Bridge 自己觀察 `link_up`：

| 路徑 | 當下狀態 | 行為 |
|---|---|---|
| Outbound 寫 | Burst 還在收 W | 設 `link_fell`。繼續把 W 收完 (AXI 不能中止 burst)，所有尚未送出的段都丟棄，回 `SLVERR` |
| | 段在 W buffer、header 尚未握手 | 設 `link_fell`。丟棄該段與之後的段，回 `SLVERR` |
| | Header 已握手、payload 送到一半 (任何一段，含最後一段) | **繼續送完 `len` 個 DW** (TL 以 `wr_bal` 丟棄，`wd_ready = 1`)。設 `link_fell`，之後的段丟棄，回 `SLVERR`。即使 link 在下一段之前就恢復也一樣 |
| | 最後一段的 `wd_last` 已握手 (B 已產生) | 無法更正，見 5.5。這是唯一偵測不到的窗口 |
| Outbound 讀 | 段 `ALLOC` (未發出) | 標 `term`、`SLVERR`，不發 MRd |
| | 段 `ISSUED` | 標 `term`、`SLVERR`；tag map 全部清除。已收到的 DW 仍以原本的 response 輸出 |
| | Completion TLP 收到一半 | `cpl_*` 被截斷、沒有 `cpl_eop` (架構書 9.3)。Bridge 不依賴 `cpl_eop`，同上處理 |
| | R channel | 繼續把每個 AR 的 `arlen+1` 拍輸出完 |
| Inbound | AXI 交易進行中 | 照常完成。讀回的資料 (與合成回應) 照樣回給 TL (被 `rd_stale` 丟棄)。`wr_out`、`wr_ahead`、回傳來源佇列都**不**因 link down 清除 |
| 新的 AXI 交易 (link 仍 down) | — | 立即以 `SLVERR` 完成，不會卡住 |

Link 恢復後不需要軟體介入就能繼續使用。但 TL 不會重置 Configuration Space (G-04)，BME、MPS、Bus/Device Number 都保留舊值；真實系統中 Host 會重新列舉。

### 9.3 Completion Timeout

逾時由 TL 判定 (架構書 9.5，逾時發生在 MRd 送出後 (L, 1.25L])，bridge 只對 `cto_valid` 反應 (6.7)。AXI 讀取的最長等待時間因此約為 1.25L 加上 MRd 在 TL 內排隊的時間。

**已知限制**：Host 以 Device Control 2 bit 4 關閉逾時的話，遺失的 Completion 會讓該讀取 (以及排在它後面的所有讀取，因為 R 不亂序) 永遠等下去，只有 link down 能解除。對 SoC 而言這代表 CPU 的一個 load 永遠不返回。第一版不做 bridge 層的 watchdog：TL 在這種情況下也永遠不釋放該 Tag 與它的 RX 預留量，bridge 的 watchdog 只能讓 AXI 交易結束，資源仍然洩漏。完整的選項與取捨見 D-12。

### 9.4 Poisoned

- 收到 poisoned CplD：6.7。
- 收到 poisoned MWr：TL 整包丟棄 (架構書 9.4)，`tgt_wr` 不會出現，bridge 只鎖存 `err_poisoned`。
- Bridge 不會讓 TL 送出 EP=1 的 TLP (TL 沒有這個能力)。

---

## 10. 暫存器表 (APB，offset 相對於 bridge 的 base)

存取型別：RO、RW、W1C (寫 1 清除)、W1S (寫 1 觸發，讀回 0)。未列出的 bit 讀 0、寫入無效。

### 10.1 一般暫存器

| Offset | 名稱 | Bit | 欄位 | 型別 | Reset | 說明 |
|---|---|---|---|---|---|---|
| `0x000` | `ID` | 31:0 | — | RO | `0x5043_4158` ("PCAX") | 識別碼 |
| `0x004` | `VERSION` | 31:0 | — | RO | `0x0002_0000` | Stage 2，版本 0 |
| `0x008` | `CTRL` | 0 | `OB_EN` | RW | 0 | Outbound 致能。0 時 S_AXI 的交易一律 `SLVERR` |
| | | 1 | `IB_EN` | RW | 0 | Inbound 致能。0 時寫入被丟棄、讀取回 `IB_ERR_RDATA`。在每個 `tgt_*` 握手當拍取樣 |
| | | 10:8 | `MRRS` | RW | `000` | MRd 的最大長度編碼 (0:128B … 5:4096B；6、7 視為 5)。在 AR 接受時取樣。D-01 選項 (a) |
| | | 31 | `CNT_CLR` | W1S | 0 | 清除所有計數器 |
| `0x00C` | `STATUS` | 0 | `LINK_UP` | RO | — | `link_up` 目前的值 |
| | | 1 | `MEM_EN` | RO | — | `cfg_mem_en` |
| | | 2 | `BUS_MASTER_EN` | RO | — | `cfg_bus_master_en` |
| | | 6:4 | `MPS` | RO | — | `cfg_mps` (生效的 MPS) |
| | | 8 | `OB_IDLE` | RO | 1 | Outbound 沒有任何進行中的 AXI 交易、段或 MRd |
| | | 9 | `IB_IDLE` | RO | 1 | `wr_out == 0 && rd_out == 0` 且 AW/W/AR 暫存皆空 |
| | | 31:16 | `COMPLETER_ID` | RO | — | `cfg_completer_id` |
| `0x010` | `INT_STATUS` | 21:0 | 見 10.2 | W1C | 0 | Sticky 事件 |
| `0x014` | `INT_ENABLE` | 21:0 | 同上 | RW | 0 | 1 = 該事件可觸發 `irq` |
| `0x018` | `OB_ERR_ADDR` | 31:0 | — | RO | 0 | 第一個 outbound 錯誤的 AXI 位址 (讀取為該段的起始位址)。`OB_ERR_INFO.VALID` 為 1 時鎖住 |
| `0x01C` | `OB_ERR_INFO` | 0 | `VALID` | W1C | 0 | 寫 1 解除鎖定 |
| | | 1 | `IS_WRITE` | RO | 0 | |
| | | 7:4 | `CODE` | RO | 0 | 1:unsup 2:ATU miss 3:not ready 4:UR 5:CA 6:poison 7:CTO 8:link abort 9:cpl err |
| | | 23:8 | `ID` | RO | 0 | AXI ID (不足 16 bit 補 0) |
| `0x020` | `IB_ERR_ADDR` | 31:0 | — | RO | 0 | 第一個 inbound 錯誤的 M_AXI 位址 |
| `0x024` | `IB_ERR_INFO` | 0 | `VALID` | W1C | 0 | |
| | | 1 | `IS_WRITE` | RO | 0 | |
| | | 5:4 | `RESP` | RO | 0 | 收到的 `bresp` / `rresp` |
| `0x028` | `IB_BASE` | 31:N | — | RW | 0 | Inbound 轉換的 base，N = `BAR0_SIZE_LOG2`；低 N bit RO 0。請在 `IB_EN = 0` 時修改 |
| `0x02C` | `IB_ERR_RDATA` | 31:0 | — | RW | `0xFFFF_FFFF` | Inbound 讀取出錯或 `IB_EN=0` 時回給 Host 的資料 |
| `0x030` | `IB_AXI_ATTR` | 2:0 | `PROT` | RW | `010` | `m_axi_awprot` / `m_axi_arprot`。預設 non-secure |
| | | 7:4 | `CACHE` | RW | `0000` | `m_axi_awcache` / `m_axi_arcache`。改成 bufferable 前先讀 7.3 |
| `0x040` | `CNT_OB_WR_BURST` | 31:0 | — | RO | 0 | 已回 B 的寫入 burst 數 |
| `0x044` | `CNT_OB_MWR` | 31:0 | — | RO | 0 | 已握手的 MWr header 數 |
| `0x048` | `CNT_OB_RD_BURST` | 31:0 | — | RO | 0 | 已送出 `RLAST` 的讀取 burst 數 |
| `0x04C` | `CNT_OB_MRD` | 31:0 | — | RO | 0 | 已握手的 MRd 數 |
| `0x050` | `CNT_OB_CPL` | 31:0 | — | RO | 0 | 收到的 Completion TLP 數 (`cpl_valid && cpl_sop`) |
| `0x054` | `CNT_IB_WR` | 31:0 | — | RO | 0 | M_AXI 寫入交易數 |
| `0x058` | `CNT_IB_RD` | 31:0 | — | RO | 0 | M_AXI 讀取交易數 |
| `0x05C` | `CNT_ERR` | 31:0 | — | RO | 0 | 非 `OKAY` 的 B 數 + 含非 `OKAY` 拍的 R burst 數 (S_AXI) |

計數器 32 bit、溢位回繞、不受 link down 影響，只由 `CNT_CLR` 或 reset 清除。`CNT_OB_MWR / CNT_OB_WR_BURST` 與 `CNT_OB_MRD / CNT_OB_RD_BURST` 的比值直接反映切割的程度。

### 10.2 `INT_STATUS` / `INT_ENABLE` 位元

| Bit | 名稱 | 設定條件 |
|---|---|---|
| 0 | `LINK_DOWN` | `link_up` 1 → 0 |
| 1 | `LINK_UP` | `link_up` 0 → 1 |
| 2 | `OB_UNSUP` | 5.2 / 6.2 的第 1–4 項 |
| 3 | `OB_WR_ATU_MISS` | |
| 4 | `OB_RD_ATU_MISS` | |
| 5 | `OB_WR_NOT_READY` | 送 MWr 時 link down 或 BME=0；或 burst 進行中 link 曾掉下 |
| 6 | `OB_RD_NOT_READY` | 送 MRd 時 link down 或 BME=0 |
| 7 | `OB_RD_UR` | UR 或保留的 status |
| 8 | `OB_RD_CA` | |
| 9 | `OB_RD_POISON` | |
| 10 | `OB_RD_CTO` | |
| 11 | `OB_RD_LINK_ABORT` | Link down 時有未完成的讀取段 |
| 12 | `OB_RD_CPL_ERR` | CRS、資料量不符、Byte Count / Lower Address 不符、tag map 查無此 Tag |
| 13 | `IB_WR_ERR` | |
| 14 | `IB_RD_ERR` | |
| 15 | `IB_DISABLED` | |
| 16 | `TL_MALFORMED` | `err_malformed` |
| 17 | `TL_UR` | `err_ur` |
| 18 | `TL_UNEXP_CPL` | `err_unexp_cpl` |
| 19 | `TL_POISONED` | `err_poisoned` |
| 20 | `TL_CPL_TIMEOUT` | `err_cpl_timeout` (與 bit 10 同時設定，保留是為了與 TL 的 `err_*` 一一對應) |
| 21 | `OB_AXI_PROTO` | S_AXI master 違規：`wstrb` 超出合法 lane、`wlast` 位置與 `awlen` 不符 |

### 10.3 ATU 視窗 (n = 0 .. `ATU_NUM`−1，base = `0x100 + 0x20 × n`)

| Offset | 名稱 | Bit | 型別 | Reset | 說明 |
|---|---|---|---|---|---|
| `+0x00` | `ATU_CTRL` | 0 `EN` | RW | 0 | 視窗致能。改其他欄位前先清 0 (4.1) |
| `+0x04` | `ATU_AXI_BASE` | 31:12 | RW | 0 | 低 12 bit RO 0 |
| `+0x08` | `ATU_AXI_LIMIT` | 31:12 | RW | 0 | 低 12 bit 讀回 `0xFFF` |
| `+0x0C` | `ATU_PCIE_BASE_LO` | 31:12 | RW | 0 | PCIe 位址 [31:12]，低 12 bit RO 0 |
| `+0x10` | `ATU_PCIE_BASE_HI` | 31:0 | RW | 0 | PCIe 位址 [63:32] |

### 10.4 軟體初始化順序 (供 TB 的 sequence 與日後的驅動參考)

1. 等 `STATUS.LINK_UP = 1`，Host 完成列舉 (`STATUS.BUS_MASTER_EN = 1`、`MEM_EN = 1`)。
2. 設 ATU 視窗 (最後才設各視窗的 `EN`)、`IB_BASE`、`IB_AXI_ATTR`。確認 `IB_BASE` 的範圍不會經由 SoC 的位址解碼回到本 bridge 的 S_AXI (不得 loopback，11.4)。
3. 設 `CTRL.MRRS` (不大於 Host 設定的 MRRS)。
4. 清 `INT_STATUS`、設 `INT_ENABLE`。
5. 設 `CTRL.OB_EN = 1`、`IB_EN = 1`。

---

## 11. 主要內部結構

### 11.1 佇列與 buffer

| 名稱 | 模組 | 深度 (參數) | 寬度 | 實作 | 用途 |
|---|---|---|---|---|---|
| AW 暫存級 | `ob_wr` | 1 | id + addr + len + size + burst | register | 讓下一個 AW 可以提早被接受 |
| W buffer | `ob_wr` | `OB_WBUF_DW` (128) | 32 | `pcie_tl_fifo` | 已分段的寫資料 (只存要寫的 DW) |
| 寫段描述佇列 | `ob_wr` | `OB_WSEG_DEPTH` (4) | addr64 + len + fbe + lbe + last_of_burst | `pcie_tl_fifo` | 已關閉、等待送進 TL 的段 |
| B 佇列 | `ob_wr` | 2 | id + resp | `pcie_tl_fifo` | |
| AR 佇列 | `ob_rd` | `OB_AR_DEPTH` (2) | 同 AW | `pcie_tl_fifo` | |
| Segment table | `ob_rd` | `OB_RSEG_MAX` (8) | 見 6.5 | register 陣列 + 頭尾指標 | 讀取段的狀態 |
| Tag map | `ob_rd` | 32 | 1 + log2(`OB_RSEG_MAX`) | register 陣列 | Tag → 段 |
| Reorder buffer | `ob_rd` | `OB_RBUF_DW` (512) | 33 | 雙埠 RAM | 寫入 = completion beat，讀出 = R |
| Inbound AW/W、AR 暫存 | `ib` | 各 1 | — | register | M_AXI 輸出由 flop 驅動 |
| 回傳來源佇列 | `ib` | `IB_RD_MAX` (8) | 1 | `pcie_tl_fifo` | 7.4 |

`pcie_tl_fifo` 是 first-word-fall-through，直接例化 (例化不算修改)；深度必須是 2 的次方且 ≥ 2 (3.2)。注意 bridge 的 FIFO **不**以 `link_up` 作為 `clr`：AXI 交易必須完成，不能憑空消失。

### 11.2 FSM 與仲裁

| FSM | 狀態 | 說明 |
|---|---|---|
| `ob_wr` 接收 | `W_IDLE` → `W_DATA` (以 `awlen` 計數收 W、切段) → `W_DROP` (被拒絕的 burst：收完丟棄) → `W_RESP` (等最後一段交完或丟棄，推 B) | 一次一個 burst；`link_fell` 在 `W_DATA` / `W_RESP` 期間累積 |
| `ob_rd` 切段 | `R_IDLE` → `R_SEG` (逐段配置 segment table 與 buffer 空間) | 空間不足就停在 `R_SEG` |
| `ob_rd` 輸出 | 沒有明確 FSM：輸出指標 + `out` 計數器 + 一級 FWFT 輸出暫存 | |
| `ob_arb` | `A_IDLE` → `A_HDR_W` (MWr header) → `A_DATA_W` (payload) → `A_IDLE`；`A_IDLE` → `A_HDR_R` (MRd) → `A_IDLE`；`A_FLUSH_W` (丟棄一段) | 見下 |
| `ib` | 沒有明確 FSM：`wr_out`、`rd_out`、`wr_ahead` / `rd_armed`、回傳來源佇列 | 7.3、7.4 |

`ob_arb` 的仲裁規則：

- `A_IDLE` 時若寫段與讀段都在等，交替優先 (上一次送的是寫，這次就送讀)，避免互相餓死。
- 一旦提出 `req_valid` 就保持到握手 (遵守架構書 4.3 的介面約定)，唯一的例外是 `link_up` 或 BME 掉下時撤回 (5.4 步驟 2)。
- `A_DATA_W` 期間不提出新的 `req`。`wd_valid` 恆為 1 直到 `wd_last` 握手；速率由 `wd_ready` 決定，P data FIFO 未滿時每拍 1 DW。
- 保持到握手的代價：等待中的 MRd (缺 Tag 或預留量，Completion Timeout 之後的隔離期最長約 2.25L) 會擋住後面的 MWr。改善方式見 D-07 選項 (c)。

### 11.3 吞吐量預期

| 路徑 | 穩態 | 說明 |
|---|---|---|
| Outbound 寫 | 接近 1 DW / cycle | 每個 MWr 在 link 上多 3 或 4 個 header DW；每段在 bridge 內多 1 cycle 的 header 握手。MPS=256B、64-bit 位址時效率約 64/68 |
| Outbound 寫延遲 | 第一個 DW 進 W buffer 到上 link 至少一整段 | 段級 store-and-forward 的代價 |
| Outbound 讀 | R 最高 1 beat / cycle | 實際受 Host 的 Completion 延遲、MRRS、`OB_RSEG_MAX` 限制 |
| Inbound 寫 | 每個 DW 一次 AW→B 來回 (`IB_WR_MAX = 1`) | 順序優先於吞吐量；單一 slave 時可調大 `IB_WR_MAX` 到接近 1 DW / cycle |
| Inbound 讀 | 最高 1 DW / cycle (pipeline `IB_RD_MAX` 筆) | 每個 chunk 開始前要等較早的寫入收到 B |

這是學習用的設計，沒有面積與時序目標。要求是所有 AXI / APB 輸出由 flop 驅動，沒有從輸入到輸出的組合路徑。

### 11.4 死結分析

先畫出「誰在等誰」(A → B 表示 A 要前進需要 B 先發生)：

```
S_AXI W 接收      -> W buffer 空間 -> ob_arb 送出寫段
ob_arb 送寫段     -> (D-07(a)) 排在前面的讀段先握手 ; req_ready(wr) = P hdr FIFO 未滿
                  -> TL TX 送 P -> PH/PD credit, tx_ready                    [Host]
ob_arb 送讀段     -> req_ready(rd) = NP FIFO 未滿 && 有空 Tag && rsv_ok
                  -> NP FIFO : TL TX 送 NP -> P 佇列排空 + NPH credit        [Host]
                  -> Tag / rsv : Completion 被 RX parser 交付, 或逾時
S_AXI R 輸出      -> master 的 RREADY                                        [SoC master]
RX parser 前進    -> cpl_ready                (恆為 1, 不等任何東西)
                  -> S_MWR : tgt_wr_ready -> M_AXI AW/W/B                    [SoC slave]
                  -> S_NP_PUSH : completer 有空 -> C_FETCH : tgt_rd_ready / tgt_rdata
                                 -> M_AXI AR/R, 以及 wr_ahead 個 B           [SoC slave]
                               -> C_SEND : TL TX 送 Cpl -> CPLH/CPLD credit, 較早的 P  [Host]
```

逐項結論：

1. **AXI R 的 back-pressure 不會傳回 PCIe RX**：reorder buffer 的空間在 MRd 發出前就預留好，`cpl_ready` 恆為 1。Parser 不會因為 S_AXI master 而停。
2. **RX parser 仍然會因為 M_AXI 而停**：`tgt_wr_ready` 或 completer 被 M_AXI 的 slave 拖住時，parser 停在 `S_MWR` / `S_NP_PUSH`，排在後面的 Completion 出不來，outbound 讀取跟著等。這是 `tgt_*` 介面沒有緩衝的必然結果，bridge 只能做到「不額外加長」：`tgt_wr_ready` 不依賴讀取狀態 (7.4)，M_AXI 的 `bready` 恆為 1、`rready` 最多為 0 一拍。
3. **Outbound 寫不會讓 TL TX 卡在湊不齊的 MWr**：header 握手時 payload 已在 W buffer，且段長 ≤ MPS ≤ P data FIFO 深度 (G-07、G-08 的 TX 部分)。
4. **`ob_arb` 的 head-of-line blocking 不是死結 (在第 7 點的前提下)**：等待握手的 MRd 會擋住後面的 MWr。MRd 的解除條件是 NP FIFO 有空 (需要 P 佇列已排空與 NPH credit) 或 Completion 被交付 / 逾時，兩者都不需要**被它擋住的那個 MWr**。反過來，等待握手的 MWr (P header FIFO 滿) 擋住 MRd，只需要 PH/PD credit。
5. **Link down / BME=0 不會讓 AXI 卡住**：這兩個條件下 `req_ready` 為 0，bridge 在提出請求前與等待中都會檢查並改走錯誤路徑 (5.4、9.2)。
6. **Inbound 的 IB-1 不會餓死、不會互鎖**：讀取只等快照下來的固定數量的 B，B 的回來不依賴讀取。寫入不等讀取。
7. **TL 的 Completion 預留**：`req_ready` 對讀取的條件包含 `rsv_ok` (`pcie_tl_requester.sv:128`)。Bridge 的段長 ≤ 256 DW，預留量 324 DW ≤ `CPL_BUDGET` (≥ 1284，`pcie_tl_top.sv:135`)，所以單一段一定有機會被接受。
8. **整合限制：不得 loopback。** 上圖中標 [SoC slave] 的邊若又回到本 bridge 的 S_AXI (也就是 `IB_BASE` 對應的 SoC 位址被解碼到某個 ATU 視窗)，就形成環路：parser 等 M_AXI → M_AXI 等 S_AXI → S_AXI 的讀取等 Completion (在 parser 後面)，或 S_AXI 的寫入等 W buffer → 等 `ob_arb` → 等被擋的 MRd → 等 Completion (在 parser 後面)。只有 Completion Timeout 能打破，而且會留下假的 CTO 錯誤；Host 關掉逾時就永遠不會打破。**M_AXI 所接的 slave，其回應不得依賴 S_AXI 上任何交易的完成。** 一般的記憶體或暫存器 slave 不會有這個問題。Bridge 的 RTL 不檢查這一點 (兩個 port 在 SoC 中不一定屬於同一張位址表)；TB 的初始化 sequence 會檢查 `IB_BASE` 範圍與致能的 ATU 視窗不重疊 (12.3)。

---

## 12. 驗證計畫

### 12.1 原則

- 既有的 `tb/` 檔案一律不修改。新環境放在 `tb/axi/`，新的 package `pcie_axi_uvm_pkg` 以 `import pcie_tl_uvm_pkg::*;` 重用既有的 class。
- 必須在兩個模擬器上都能跑：VCS X-2025.06-SP1 (內建 UVM 1.2) 與 Verilator 5.x + uvm-core 2020.3.1，與既有環境相同 (`sim/Makefile`、`sim/Makefile.verilator`)。寫法上的限制見 12.9。
- 計畫不依賴任何商用 VIP。公司若有 Synopsys AXI VIP / AXI assertion IP 的授權，可以另外掛在 `s_if` / `m_if` 上做交叉檢查，但不列入通過標準。

### 12.2 環境架構

```
 tb_axi_top
 +------------------------------------------------------------------------------------------+
 |  pcie_link_if  <------------------------->  tx_*, rx_*, fc_*, link_up                    |
 |  axi4_if  s_if (master 側驅動)  <-------->  s_axi_*          +-------------------------+ |
 |  axi4_if  m_if (slave  側驅動)  <-------->  m_axi_*          |  pcie_tl_axi_top (DUT)  | |
 |  apb_if   p_if                  <-------->  p*, irq          |    u_tl : pcie_tl_top   | |
 |  pcie_req_if  (被動, 以階層參照接 dut.u_tl 的 req_/wd_/cpl_/cto_)                       | |
 |  pcie_tgt_if  (被動, 以階層參照接 dut.u_tl 的 tgt_/cfg_/err_)  +----------------------+ |
 |  bind pcie_tl_top  pcie_axi_tl_chk  (SVA: bridge 對 TL 介面的義務)                       |
 +------------------------------------------------------------------------------------------+

 pcie_axi_env
   既有元件 (重用)                              新元件
   -----------------------------------------   ------------------------------------------------
   pcie_link_agent     (ACTIVE: RC + DLL,       axi4_master_agent  (ACTIVE, S_AXI: 扮演 SoC master)
     driver 以 factory 換成 pcie_adv_link_driver) axi4_slave_agent   (ACTIVE, M_AXI: 反應式記憶體)
   pcie_req_agent      (PASSIVE: 只有 monitor)  apb_master_agent   (ACTIVE)
   pcie_tgt_agent      (PASSIVE: 只有 monitor)  pcie_axi_tl_scoreboard (繼承 pcie_adv_scoreboard)
   pcie_tl_coverage                             pcie_axi_ob_scoreboard / pcie_axi_ib_scoreboard
   pcie_rc_enum_seq, pcie_rc_responder_seq,     pcie_axi_tlp_checker (訂閱 link monitor 的 tx_ap)
   pcie_rc_mem_rand_seq, pcie_mem_model,        pcie_axi_reg_model (手寫的暫存器鏡像, 不用 uvm_reg)
   pcie_adv_rc_seq 的 helper                    pcie_axi_coverage, pcie_axi_vseqr, pcie_axi_host_seq
```

`tb_axi_top` 給 DUT 的參數必須與 `pcie_tl_env_cfg` 的假設一致，包含 `CTO_TICK_CYCLES = 4` (`tb/tb_top.sv:44`)。

重用的方式與理由：

| 既有元件 | 在新環境的角色 | 說明 |
|---|---|---|
| `pcie_link_agent` + `pcie_link_sequencer` | ACTIVE | RC 模型：送 Cfg / MWr / MRd、提供 credit、隨機 `tx_ready`。`pcie_axi_base_test` 套用與 `pcie_adv_base_test` 相同的 factory override：`pcie_link_driver → pcie_adv_link_driver` (`pcie_adv_tests.sv:30`)，否則測試中途無法讓 `link_up` 掉下 |
| `pcie_tl_env_cfg` | 內嵌在 `pcie_axi_cfg` | `pcie_rc_base_seq::pre_body` 與 `pcie_tl_scoreboard::build_phase` 都以 `"env_cfg"` 這個名字從 `uvm_config_db` 取 (`pcie_rc_seqs.sv:21-23`、`pcie_tl_scoreboard.sv:132`)。`pcie_axi_env` 必須用同一個名字發布，且 `link_agt.seqr` 與 scoreboard 都看得到。`req_cfg.vif`、`tgt_cfg.vif` 要指到被動的 interface |
| `pcie_rc_enum_seq` | 原樣使用 | 列舉：設 BAR0、Command (MSE/BME)、Device Control (MPS)。**不改 MRRS**，Device Control 的 MRRS 維持 reset 值 512B (`pcie_tl_cfg_space.sv:75`) |
| `pcie_rc_responder_seq` | 原樣使用 (隨機測試) | Host 記憶體：服務 DUT 的 MWr / MRd，Completion 在 RCB 分割、隨機延遲、不同 Tag 交錯；`ur_base/ur_limit` 產生 UR；`ep_pct` 產生 poisoned CplD；`drop_pct` / `partial_pct` / `late_pct` 產生 Completion Timeout。**它做不到的事**：收到 MWr 立刻寫入 `host_mem` (`pcie_rc_seqs.sv:421-426`)，沒有「延後處理寫入」的選項；每次隨機挑一個 pending 的讀取回應，無法指定「後面的段先回」 |
| `pcie_adv_rc_seq` (`pcie_adv_seqs.sv`) | 只繼承它的 helper | 新的 `pcie_axi_host_seq extends pcie_adv_rc_seq`，使用 `mk_cpl`、`get_dut_req`、`send`、`settle`、`link_bounce` (`:65`、`:171`、`:194`、`:249`)。它的 `pre_body` 要求 `vsqr` 是 `pcie_tl_vseqr`、`vsqr.sb` 能 cast 成 `pcie_adv_scoreboard`、`pcie_adv_link_driver::inst` 存在 (`:45-55`)，所以 `pcie_axi_vseqr` 必須 `extends pcie_tl_vseqr` 並填好 `link_seqr`、`cfg`、`sb`。**既有的 `pcie_adv_*_dir` 場景不能直接拿來跑**：它們用 `app_req()` 在 `vsqr.req_seqr` 上驅動應用端 (`:136-153`)，而 `pcie_req_agent` 在新環境是 passive，沒有那個 sequencer。CA / CRS、link flap 的 director 要在 `tb/axi/` 重寫，用 AXI sequence 取代 `app_req` |
| `pcie_req_agent`、`pcie_tgt_agent` | `is_active = UVM_PASSIVE` | 兩者都支援 passive (`pcie_req_agent.sv:222`、`pcie_tgt_agent.sv:134`)。Monitor 透過 `tb_axi_top` 內以階層參照驅動的 interface 觀察 `dut.u_tl` 的內部 port |
| `pcie_tl_scoreboard` / `pcie_adv_scoreboard` | 以 factory 換成新檔案中的衍生 class `pcie_axi_tl_scoreboard extends pcie_adv_scoreboard` | 繼續檢查 TL 層：`req_*` → link 上的 TLP、RX TLP → `tgt_*`、CplD 內容等，等於免費得到「bridge 沒有違反 TL 介面約定」的檢查。需要衍生的原因見下表 |
| `pcie_mem_model` | Host 記憶體 (`link_cfg.host_mem`)；M_AXI slave 的記憶體也用這個 class | 既有 scoreboard 對 BAR0 讀取資料的預測來自它**自己的** `shadow` (`pcie_tl_scoreboard.sv:92`、`:137-138`)，以 `tgt_cfg.mem.seed_pattern` 為背景樣式、以 BAR offset 為索引，在 link 上看到 MWr 時更新。所以 M_AXI slave 的記憶體必須**以 BAR offset (`axi_addr − IB_BASE`) 為索引、使用同一個 `seed_pattern`**，預測才會成立 |

既有 scoreboard 在 bridge 環境下已知會誤報的情況 (全部在新檔案的衍生 class 或 vseq 中處理，不修改既有檔案)：

| # | 情況 | 既有行為 | 處理 |
|---|---|---|---|
| (a) | Link down (AX-38..40、AX-47、AX-55) | `check_phase` 把 TL 已接受又清掉的 MWr 報成「應用端的寫入沒送出」，未回的 `app_rd` 也會報 | 每次 link 掉下後呼叫 `flush_link_down()` (`pcie_adv_coverage.sv:32`；`link_bounce` 已內含，`pcie_adv_seqs.sv:256`) |
| (b) | Host 少給 / 多給資料 (AX-41) | `write_cpl` 報「returned N DW, requested M」(`pcie_tl_scoreboard.sv:474-478`) | 衍生 class 提供開關，該測試把這條降級並自行檢查 |
| (c) | `IB_EN = 0` 或 `be` 被 bridge 丟棄的寫入 (AX-42、AX-45) | `shadow` 已更新，但 slave 記憶體沒被寫到，之後的 BAR0 讀取不符 | Inbound scoreboard 把被丟棄的寫入通知衍生 class，還原 `shadow` 的該 DW |
| (d) | M_AXI 讀取錯誤 / `IB_EN = 0` 的讀取 (AX-42、AX-45) | CplD 的資料是 `IB_ERR_RDATA`，與 `shadow` 不符 | 衍生 class 對被 inbound scoreboard 標記的 DW 改以 `IB_ERR_RDATA` 為預期 |
| (e) | M_AXI 寫入回錯誤而 slave 沒寫入 (AX-42) | 同 (c) | 同 (c) |

較晚的 MWr 與較早的 MRd 競爭 (7.4 允許新舊值)：既有 scoreboard 在 link 上看到 MRd 時取快照、之後的寫入記在 `later` (`pcie_tl_scoreboard.sv:208-216`、`:228-234`)，本來就是兩者都接受，不需處理。

### 12.3 新 agent

| Agent | 內容 |
|---|---|
| `axi4_master_agent` | Sequence item = 一個 burst (id、addr、len、size、burst、lock/cache/prot/qos、每拍 data/strb、每拍 resp)。Driver 五個 channel 各自一個 thread；可設定：AW 與 W 的相對時序 (AW 先 / W 先 / 同時 / **W 全部送完後再拖很多拍才給 AW**)、W beat 之間的間隔、`bready` / `rready` 的樣式 (恆 1、隨機、VALID 之後才給、VALID 為 0 時亂跳)、同時 outstanding 的交易數、`AxLOCK/AxCACHE/AxPROT/AxQOS` 隨機。Monitor 重組寫入與讀取交易，送到 analysis port |
| `axi4_slave_agent` | 反應式：`awready` / `wready` / `arready` 的樣式可調，包含**等 `AWVALID` 與 `WVALID` 都到才給任何一個 READY** 的模式 (合法，用來抓 `pcie_axi_ib` 的 AW/W 互等 bug)；B 與 R 的延遲可調；記憶體為 `pcie_mem_model` (以 BAR offset 為索引，12.2)；可對指定位址範圍或下 N 筆交易回 `SLVERR` / `DECERR` (此時不寫入記憶體)。同一個 interface 檔案、不同 clocking block |
| `apb_master_agent` | `write(addr, data, strb)` / `read(addr, data)` 兩個 task 式的 sequence，可連續傳輸 (中間沒有 IDLE)；讀取時 `pstrb = 0`；monitor 送出每筆存取 |
| `pcie_axi_reg_model` | 手寫的 class：各暫存器的 reset 值、可寫遮罩、W1C 遮罩；提供 `predict` 與 `check`。初始化時檢查 `IB_BASE` 範圍不與致能的 ATU 視窗重疊 (TB 中 M_AXI 與 S_AXI 沒有相連，這是防止測試設定出 11.4 第 8 點禁止的組態)。不使用 `uvm_reg` (見 12.9) |

### 12.4 Scoreboard

**`pcie_axi_ob_scoreboard` (outbound，端到端)**

- 參考模型：一份 `pcie_mem_model` 作為「預期的 Host 記憶體」，背景樣式與 `host_mem` 相同；ATU 鏡像 (來自 APB monitor)；每個 DW 一個狀態：`KNOWN` (值確定) 或 `EITHER` (新舊值都可接受)。
- AXI 寫入 (monitor 在 B 握手時送出)，與 `pcie_axi_tlp_checker` 在 link 上實際看到的 MWr 序列對照。寫入是逐一處理的，所以預期的 TLP 序列依 AW 握手順序排列，以「預期序列的下一個」比對，不用位址集合 (多個 burst 寫同一位址時集合會混淆)：
  - 預期的 `BRESP` 由模型算出 (5.2 的檢查表 + 當時的 link / BME 狀態 + burst 期間是否有 link down)。
  - `OKAY`、其所有預期的 MWr 都出現在 link 上：每一拍依 (遮罩後的) `wstrb` 寫進預期記憶體，狀態 `KNOWN`。
  - `OKAY`、但 B 之後到 MWr 上 link 之前發生 link down (MWr 被 TL 清掉)：涉及的 DW 標成 `EITHER`，計數並印出該 link down 的時間窗，不報錯。
  - `SLVERR` (`OB_WR_NOT_READY`)：已上 link 的段照實寫入；其餘的段不得出現在 link 上。因為 link down 當下正在傳的段可能被截斷，涉及的 DW 標成 `EITHER`。
  - 第 1–5 項被拒絕的 burst：預期序列中沒有任何 MWr，link 上多出來就報錯。
  - 測試結束、流量靜止後 (`settle`)，對所有被寫過的 DW 比對 `host_mem` 與預期記憶體 (`EITHER` 的 DW 接受新舊兩個值)。這就是「AXI write → Host 記憶體的轉換後位址」的端到端檢查。
- AXI 讀取 (R 的最後一拍握手時送出)：
  - 每拍預期的 `RRESP` 與資料：`OKAY` 的拍只比對 AXI 有效的 byte lane (第一拍依位址與 size 計算)。
  - 資料的預期值取自預期記憶體。若某筆寫入的 [AW 握手, B 握手] 區間與這筆讀取的 [AR 握手, 最後一拍] 區間重疊，該位址新舊值都接受；若寫入的 B 握手早於這筆讀取的 AR 握手，**必須**是新值 (O-3 的檢查)。
  - 錯誤注入的測試：預期的錯誤拍位置由 host 模型的設定推算 (UR 視窗、被 drop 的讀取等)。
- 順序：同一個 ID 的 B / R 依發出順序；所有 R 依 AR 順序 (本設計的更強性質，D-04 若改變則放寬)。
- 每個 AR 剛好 `arlen+1` 拍、`RLAST` 只在最後一拍。

**`pcie_axi_tlp_checker` (訂閱 `link_agt.mon.tx_ap`，檢查 DUT 送出的每個 TLP)**

- MWr：`Length ≤ 32 << cfg_mps`；不跨 4KB；BE 合法 (5.3 的不變式)；位址落在某個致能的 ATU 視窗的 PCIe 範圍內。
- MRd：`Length ≤ 32 << CTRL.MRRS`，且 ≤ Host 的 Device Control MRRS。Host 的 MRRS 取自既有 scoreboard 的 `cfgm` 鏡像 (reset 值 512B；只有測試明確以 CfgWr 改寫時才會變)；不跨 4KB。
- 依序輸出每個 MWr 給 outbound scoreboard；統計每個 AXI burst 產生的 TLP 數，供 coverage 使用。

**`pcie_axi_ib_scoreboard` (inbound)**

- 預測來源：既有 scoreboard 已經檢查「RX 的 MWr → `tgt_wr`」與「`tgt_rdata` → CplD」。新 scoreboard 只需檢查 `tgt_*` ↔ M_AXI 這一段：
  - 每個 `be != 0` 且當拍 `IB_EN = 1` 的 `tgt_wr` 握手對應一筆 M_AXI 寫入：位址 = `IB_BASE | offset`、`wdata`、`wstrb = be`、`awlen = 0`；順序一致。其餘的不得出現，並通知 `pcie_axi_tl_scoreboard` (12.2 的 (c))。
  - 每個 `tgt_rd` 握手 (當拍 `IB_EN = 1`) 對應一筆 AR；`tgt_rdata` 的第 n 筆等於第 n 個 `tgt_rd` 的結果 (`rdata`、或錯誤 / `IB_EN = 0` 時的 `IB_ERR_RDATA`)；一拍最多一個 `tgt_rdata_valid`。
  - 規則 IB-1：對每一筆 AR，凡是 `tgt_wr` 握手早於「該 chunk 的 `tgt_rd_valid` 上升」的寫入，其 B 握手都早於該 AR 的握手。
  - 寫入不被讀取擋住：`rd_out != 0` 期間仍觀察到 `tgt_wr` 握手 (coverage，不是檢查)。
  - `IB_WR_MAX = 1` 時：任何時刻未回 B 的寫入不超過 1 筆。
- 端到端：RC 的 MWr → M_AXI slave 記憶體內容 (測試結束時比對 slave 記憶體與 `pcie_axi_tl_scoreboard` 的 `shadow`)；RC 的 MRd 讀回值由既有的 CplD 檢查涵蓋 (前提是 12.2 的索引與 seed 約定)。

**暫存器與 interrupt**：每個測試結束時讀 `INT_STATUS`，與 scoreboard 累積的預期事件集合比對 (多設或少設都報錯)；`irq` 的值隨時等於 `(INT_STATUS & INT_ENABLE) != 0` (SVA)。

### 12.5 Protocol checker / SVA

全部放在新檔案，以 `` `ifndef PCIE_NO_SVA `` 包住 (與既有 interface 相同的開關)；master 端的合法性檢查另有 `AXI_ALLOW_ILLEGAL` 開關，供故意違規的測試使用。只使用 `|->`、`|=>`、`$stable`、`$past`、`$isunknown`，需要計數的檢查寫在 monitor class 裡 (Verilator 對複雜 sequence 的支援有限)。

| 位置 | 檢查 |
|---|---|
| `axi4_if` (兩個 port 共用) | 五個 channel 各一條：`VALID && !READY` 的下一拍 `VALID` 仍為 1 且 payload 不變 |
| | `VALID` 時 payload 無 X；reset 放開後所有 `VALID` 與 `READY` 都不是 X |
| | Reset 期間、以及 reset 放開後的第一個上升緣，`AWVALID`、`WVALID`、`ARVALID`、`BVALID`、`RVALID` 為 0 |
| | (master 端合法性，可關閉) `AxBURST != 2'b11`；`AxSIZE ≤ 2`；burst 不跨 4KB (4.2 的一般式)；`WSTRB` 不超出合法 lane |
| `axi4_if` 的 monitor (class) | `WLAST` 剛好在第 `AWLEN+1` 拍 (master 端，可關閉)；`RLAST` 剛好在第 `ARLEN+1` 拍 |
| | `BVALID` 只在對應的 AW 握手與最後一個 W beat 握手之後；`BID` 等於最舊的未回應寫入的 ID (同 ID 內) |
| | `RID` 對應到一筆 outstanding 的 AR；同 ID 的 R 依 AR 順序；沒有多餘的 B / R |
| | S_AXI 專用：`BRESP`、`RRESP` 不等於 `EXOKAY` |
| | M_AXI 專用：`AWLEN = ARLEN = 0`、`AxSIZE = 2`、`AxBURST = INCR`、`WLAST = 1`、`AxID = 0`、位址 DW 對齊且在 `IB_BASE` 的 BAR 範圍內、`AxPROT` / `AxCACHE` 等於 `IB_AXI_ATTR` |
| `apb_if` | `PSEL` 期間 `PADDR` / `PWRITE` / `PWDATA` / `PSTRB` / `PPROT` 穩定；`PENABLE` 只在 `PSEL` 的第二拍；讀取時 `PSTRB = 0`；`PREADY` / `PSLVERR` 在 access phase 無 X |
| `pcie_axi_tl_chk` (`bind` 到 `pcie_tl_top`) | MWr：`req_valid && req_wr` 時 `1 ≤ req_len ≤ 32 << mps` |
| | MRd：`req_valid && !req_wr` 時 `1 ≤ req_len ≤ 32 << mrrs` (這裡的 `mrrs` 是 TL 內部真正的 Device Control 值，D-01) |
| | `req_addr[11:2] + req_len ≤ 1024` (不跨 4KB) |
| | `req_len ≥ 2` 的 MWr：First BE ∈ {F,E,C,8}、Last BE ∈ {F,7,3,1} |
| | `link_up && cfg_bus_master_en` 持續成立時，`req_valid && !req_ready` 的下一拍 `req_valid` 仍為 1 且 `req_*` 不變 |
| | Header 握手後，在下一個 MWr header 握手之前剛好有 `req_len` 個 `wd` beat，最後一個帶 `wd_last` (以計數器輔助)；header 握手之前沒有 `wd_valid` |
| | `cpl_ready` 恆為 1；`tgt_rdata_valid` 的累計數不超過 `tgt_rd` 握手的累計數 |
| `pcie_tl_axi_top` 內 (或 bind 到 `pcie_axi_ib`) | `tgt_rd` 握手時 `wr_ahead == 0`；`wr_out ≤ IB_WR_MAX`；`rd_out ≤ IB_RD_MAX` |
| | `tgt_wr_ready` 不依賴讀取：`(wr_out < IB_WR_MAX) && AW/W 暫存為空` 時 `tgt_wr_ready = 1` |
| | 回傳來源佇列的頭是 `SYN` 時 `m_axi_rready = 0`；`tgt_rdata_valid` 時佇列非空 |
| | Reorder buffer 的佔用量不超過 `OB_RBUF_DW` |
| | `irq == ((int_status & int_enable) != 0)` |

### 12.6 Functional coverage (`pcie_axi_coverage`)

| Covergroup | Coverpoint / cross |
|---|---|
| `cg_axi_hs` (S_AXI 與 M_AXI 各一份，每個 channel) | VALID 與 READY 的關係：VALID 先 / READY 先 / 同拍；VALID 等待的拍數 (0、1、2–7、≥8)；VALID 為 0 時 READY 有變化；連續握手 (back-to-back)。寫入的 AW 與 W 相對時序：AW 先 / W 第一拍先 / W 全部先 / 同拍。M_AXI：slave 等兩個 VALID 都到才 READY |
| `cg_axi_attr` | `AxLOCK`、`AxCACHE`、`AxPROT`、`AxQOS` 的值都出現過 (S_AXI：證明忽略時行為不變)；`IB_AXI_ATTR` 的值 × M_AXI 上觀察到的值 |
| `cg_axi_id` | 同時 outstanding 的交易：相同 ID / 不同 ID；AW 暫存滿時的 back-pressure；AR 佇列滿時的 back-pressure |
| `cg_ob_wr` | `awlen` (1、2、3–15、16–63、64–255、256 拍)；`awsize` (0/1/2)；起始位址 `[1:0]`；起始位址在 page 內的位置 (page 開頭、中間、結尾剛好到 4KB、**不對齊的起點落在 page 最後一個 DW**)；`BRESP` |
| `cg_ob_strb` | 每拍的 WSTRB 類別 (ZERO/FULL/HEAD/TAIL/SPARSE)；類別 × 位置 (第一拍 / 中間 / 最後一拍)；整個 burst 全 ZERO；第一拍：16 種 `wstrb` × `awaddr[1:0]` × `awsize` (合法組合) |
| `cg_ob_split` | 每個寫入 burst 產生的 MWr 數 (0、1、2、3–4、≥5)；關閉原因 (MPS / ZERO / HEAD / TAIL / SPARSE / 最後一拍)；`cfg_mps` × 是否因 MPS 切割 |
| `cg_ob_rd` | `arlen`、`arsize`、起始位址 `[1:0]`；每個 burst 的 MRd 數 (1、2、3–4、≥5)；`CTRL.MRRS` 的值；同時 outstanding 的段數 (1、2–4、5–7、滿) |
| `cg_ob_cpl` | 每個段的 Completion 數 (1、2、≥3)；不同 Tag 交錯 (有 / 無)；「後面的段先到齊」(reorder buffer 真的發生等待)；`rready` back-pressure 下 buffer 滿；Byte Count / Lower Address 檢查失敗的位置 (第一筆 / 中間 / 最後一筆) |
| `cg_ob_err` | `RRESP` 每拍的樣式 (全 OKAY、全錯、前段 OKAY 後段錯、段邊界改變)；錯誤種類 (UR/保留 status/CA/CRS/poison/CTO/link/ATU/unsup/not-ready/cpl-err) × 讀 / 寫 |
| `cg_atu` | 命中的視窗編號；miss；位址在視窗的第一個 / 最後一個 page；PCIe 位址 ≥ 4GB (4DW header) 與 < 4GB (3DW)；流量進行中更新另一個視窗 |
| `cg_ib` | 寫入 `wstrb` 的值；`be == 0` 被丟棄；讀取 pipeline 深度；`tgt_rd_valid` 上升時 `wr_out` 的值 (0、1、>1) (IB-1 生效)；讀取等待 `wr_ahead` 期間有新的 `tgt_wr` 被接受；`rd_out != 0` 時 `tgt_wr` 握手 (寫入越過讀取)；`bresp` / `rresp` 的值；**有讀取 outstanding 時 `IB_EN` 由 1→0 與 0→1**；合成回應排在 AXI 回應之後 / 之前 |
| `cg_order` | B 之後 N 拍內對同一位址發 AR (N = 0、1、2–10、>10)；outbound 與 inbound 流量同時存在 |
| `cg_link` | Link down 發生時 outbound 寫的狀態 (收 W 中 / 段在 buffer / header 等握手 / payload 送到一半 (非最後一段 / 最後一段) / B 已產生 / 閒置) × outbound 讀的狀態 (無 / ALLOC / ISSUED 未收資料 / 收到一半)；link down 的長度 (短到在下一段 header 之前就恢復 / 長) |
| `cg_reg` | 每個 `INT_STATUS` 位元曾被設定、曾被 W1C 清除、設定與清除同拍；`irq` 0→1 與 1→0 |

### 12.7 測試清單

基底測試 `pcie_axi_base_test`：套用 12.2 的 factory override → reset → link up → RC 列舉 (`pcie_rc_enum_seq`) → 啟動 host 模型 → APB 依 10.4 初始化 (預設 4 個 ATU 視窗，其中一個對應 ≥ 4GB 的位址；`CTRL.MRRS` ≤ 512B)。

**Directed 與基本功能**

| ID | 測試名稱 | 內容 | 證明的事 |
|---|---|---|---|
| AX-01 | `pcie_axi_reg_test` | 讀所有暫存器的 reset 值；RW 位元 walking 1/0 (含 `pstrb` 逐 byte)；RO 寫入無效；未定義 offset 讀 0；連續傳輸 | 暫存器表正確 |
| AX-02 | `pcie_axi_smoke_test` | 一筆單拍寫入、一筆單拍讀回 | 最基本的 AXI → MWr / MRd → R 通路；ATU 轉換 |
| AX-03 | `pcie_axi_wr_burst_test` | `awlen` 0..255 的 directed 掃描 (全 FULL)，MPS = 256B | Burst 依 MPS 切割；資料與位址正確；每個 burst 一個 B |
| AX-04 | `pcie_axi_wr_mps128_test` | Host 把 MPS 設為 128B 後重複 AX-03 | 使用的是生效的 `cfg_mps` |
| AX-05 | `pcie_axi_wr_strb_test` | 5.6 的範例原樣重現；再對每一種 WSTRB 類別 × 位置做 directed | 5.3 的切段表每一格 |
| AX-06 | `pcie_axi_wr_zero_strb_test` | 整個 burst 的 WSTRB 全 0；只有一拍非 0 | 不產生 TLP 仍回 `OKAY`；ZERO 的切段 |
| AX-07 | `pcie_axi_wr_unaligned_test` | 起始位址 `[1:0]` = 1、2、3，第一拍的 `wstrb` 掃過合法 lane 的所有子集 (含 `0010` 這類 SPARSE)；單拍 `awsize` = 0、1 | 不對齊與單拍 narrow 的 First BE；第一拍不一定是 HEAD |
| AX-08 | `pcie_axi_hs_test` | W 先於 AW (含 W 全部送完後很久才給 AW)；AW 與 W 同拍；W beat 之間有長間隔；`bready` / `rready` 各種樣式；M_AXI slave 等兩個 VALID 才 READY | AXI 握手相依規則 (`cg_axi_hs`)；store-and-forward 不讓 TL TX 卡住；`pcie_axi_ib` 的 AW/W 不互等 |
| AX-09 | `pcie_axi_rd_burst_test` | `arlen` 0..255 掃描，`CTRL.MRRS` = 512B | 依 MRRS 切割；資料正確；`RLAST` 位置 |
| AX-10 | `pcie_axi_rd_mrrs_test` | 先由 RC 以 CfgWr 把 Device Control 的 MRRS (offset 0x48 的 bit 14:12；TL 的 `cfg_reg` 編號 = 18，見 `pcie_tl_cfg_space.sv:128`) 設成不小於待測值，再把 `CTRL.MRRS` 依序設 128B、256B、512B、1024B | 段長隨 `CTRL.MRRS` 改變，且新值在下一個 AR 生效；bind 的 SVA 確認不超過 Host 的設定 |
| AX-11 | `pcie_axi_rd_split_test` | 6.8 的範例：用 `pcie_axi_host_seq` (directed，以 `get_dut_req` / `mk_cpl` 逐包控制) 在 RCB 分割並讓後面的段先回 | Completion 交錯時依 Tag 重組；R 依 AR 順序 |
| AX-12 | `pcie_axi_rd_multi_id_test` | 多個不同 `ARID` 與相同 `ARID` 的讀取同時 outstanding，段數達到 `OB_RSEG_MAX` | ID 與 Tag 的對應；同 ID 順序；segment table 滿時的 back-pressure |
| AX-13 | `pcie_axi_rd_backpressure_test` | `rready` 長時間為 0 | Reorder buffer 滿時停止發 MRd；`cpl_ready` 仍為 1；RX 不停頓 (inbound 流量同時進行) |
| AX-14 | `pcie_axi_rd_unaligned_test` | 不對齊起點與單拍 narrow 讀取 | 6.3 的 First BE 公式；6.6 的 `exp_bc` / `exp_la` 在 `fbe_lo != 0` 時正確；只比對有效 lane |
| AX-15 | `pcie_axi_wr_then_rd_test` | 寫入後，在 B 握手後第 0、1、N 拍對同一位址讀取，重複多次；RC 以很少的 P credit 與低 `tx_ready` 機率讓 MWr 在 TL 內排隊很久 | **Early B 的順序論證 (O-3)**：一定讀到新值。(不用「Host 延後處理寫入」：既有 responder 沒有這個功能，而且 host 模型若在回應較晚的 MRd 之前沒先套用較早的寫入，是模型自己違反 P→NP 順序，會造成假的 O-3 失敗) |
| AX-16 | `pcie_axi_atu_test` | 每個視窗的第一個 / 最後一個 page；3DW 與 4DW 位址；重疊視窗的優先序；停用視窗；流量進行中以「清 EN → 改 → 設 EN」更新另一個視窗 | ATU 命中與轉換；4.1 的更新程序 |
| AX-17 | `pcie_axi_4k_test` | Burst 剛好結束在 4KB 邊界、從 page 第一個 DW 開始；`awaddr[11:0] = 0xFFE, len = 0` 與 `0xFF2, len = 3` (4.2 的兩個例子，讀寫各一)；單拍 narrow 在 page 最後一個 byte；轉換後的 target 與 AXI base 的 page number 不同 | 4KB 檢查不誤判合法的 burst；轉換後不跨 4KB (SVA 與 TLP checker 把關) |
| AX-18 | `pcie_axi_ib_wr_test` | RC 以各種 Length / BE 寫 BAR0；slave 的 `awready` 很慢 | `tgt_wr` → M_AXI 單拍寫入；`be == 0` 被丟棄；`IB_BASE` 轉換；`IB_WR_MAX = 1` 的序列化 |
| AX-19 | `pcie_axi_ib_rd_test` | RC 讀 BAR0 (含跨 MPS 邊界的長讀取、byte 讀取、zero-length 讀取)，slave 的 R 延遲隨機 | AR pipeline；`tgt_rdata` 順序；每次讀取都是整個 DW (7.1 的整合限制在波形上可見) |
| AX-20 | `pcie_axi_ib_order_test` | RC 連續「MWr 後立刻 MRd 同一位址」，slave 的 **`awready` 很慢**、B 延遲很長；另一組：MRd 進行中 RC 持續送 MWr | **規則 IB-1 (O-11)**：讀到新值，即使 AW 還卡在暫存級；讀取不被後來的寫入餓死；寫入不被讀取擋住 (O-12) |
| AX-21 | `pcie_axi_ib_attr_test` | 改 `IB_AXI_ATTR`，檢查 M_AXI 的 `AxPROT` / `AxCACHE` | 預設 non-secure；可程式化 |

**錯誤注入**

| ID | 測試名稱 | 內容 | 證明的事 |
|---|---|---|---|
| AX-30 | `pcie_axi_atu_miss_test` | 寫與讀打到沒有視窗的位址 | `DECERR`；不產生 TLP；寫入的 W 被收完；讀取回滿拍數；狀態位元與 `OB_ERR_*` |
| AX-31 | `pcie_axi_unsup_test` | FIXED、WRAP、多拍 narrow、`AxLOCK=1`、`OB_EN=0` | 前三者與 `OB_EN=0` 回 `SLVERR`；exclusive 照常執行並回 `OKAY` |
| AX-32 | `pcie_axi_4k_cross_test` | 違規的跨 4KB burst (定義 `AXI_ALLOW_ILLEGAL`) | `SLVERR`、不產生 TLP |
| AX-33 | `pcie_axi_bme_test` | Host 清除 BME 後發寫與讀；流量進行中清除 BME；再設回 | `SLVERR`、不卡住；`req_valid` 撤回是安全的；恢復後正常 |
| AX-34 | `pcie_axi_rd_ur_test` | 讀取打到 host 模型的 UR 視窗；多段的 burst 只有其中一段落在 UR 視窗 | UR → `DECERR`；`RRESP` 在段邊界改變 |
| AX-35 | `pcie_axi_rd_ca_crs_test` | 新寫的 director (`pcie_axi_host_seq`) 讓 Host 回 CA、CRS、保留 status | CA、CRS → `SLVERR`；保留 status → `DECERR` + `OB_RD_UR` |
| AX-36 | `pcie_axi_rd_poison_test` | `ep_pct` > 0；directed：分割的 Completion 中只有一包 poisoned | 只有該包的 DW 是 `SLVERR`，資料仍送出 |
| AX-37 | `pcie_axi_rd_cto_test` | `drop_next` (完全不回)、`partial_next` (只回前半)、`late_next` (逾時後、**隔離期內**才回) | 逾時 → 剩餘的拍 `SLVERR`；隔離期內遲到的 Completion 被 TL 當 Unexpected 丟棄，不影響後續讀取；排在後面的讀取在逾時後繼續 |
| AX-38 | `pcie_axi_link_down_wr_test` | 在 `cg_link` 列出的每個寫入狀態下讓 link 掉下再恢復 (以 `link_bounce`) | 寫入一定完成 (回 B)；header 握手後 payload 送滿 `len`；恢復後 header / payload 對應正確 |
| AX-39 | `pcie_axi_link_down_rd_test` | 在每個讀取狀態下讓 link 掉下再恢復 | 所有 AR 都回滿拍數；link down 前發出的 MRd 的 Completion 若在恢復後才到，被 TL 當 Unexpected 丟棄 (Tag 已清) |
| AX-40 | `pcie_axi_link_down_idle_test` | Link down 期間發新的寫與讀 | 立即 `SLVERR`，不卡住 |
| AX-41 | `pcie_axi_cpl_len_test` | `pcie_axi_host_seq`：少給資料、多給資料、**遺失中間一筆 Completion 但最後一筆有到**、Byte Count 或 Lower Address 錯誤 | Bridge 的防護 (TL 的 G-10 不檢查)：錯位的資料不會以 `OKAY` 送出 |
| AX-42 | `pcie_axi_ib_err_test` | M_AXI slave 對寫回 `SLVERR`、對讀回 `DECERR`；`IB_EN=0` | Host 讀到 `IB_ERR_RDATA` 且 Completion 為 SC；狀態位元；`IB_ERR_*` |
| AX-43 | `pcie_axi_mps_change_test` | 流量靜止後 Host 改 MPS (256B ↔ 128B)，軟體改 `CTRL.MRRS`，再繼續 | 新的值在下一個 burst 生效 |
| AX-44 | `pcie_axi_irq_test` | 逐一觸發每個事件，檢查 `irq` 與 enable 遮罩、W1C、設定與清除同拍 | Interrupt 邏輯 |
| AX-45 | `pcie_axi_ib_en_toggle_test` | 長的 inbound 讀取進行中 (R 延遲長、多筆 outstanding) 反覆切換 `IB_EN` | 合成回應與 AXI 回應的順序正確、同一拍不會有兩個回應 (O-13) |
| AX-46 | `pcie_axi_link_pulse_test` | 多段的寫入 burst：link 在某一段的 payload 傳送中掉下，並在下一段 header 之前恢復 | `link_fell`：回 `SLVERR`，之後的段不送出 (沒有這個旗標會回 `OKAY` 而資料遺失) |
| AX-47 | `pcie_axi_mrrs_neg_test` | `CTRL.MRRS` 設得比 Host 的 Device Control MRRS 大 | 負面測試：bind 的 MRRS SVA 與 TLP checker **必須**報錯 (以 report catcher 計數並視為預期)；證明檢查有效 |
| AX-48 | `pcie_axi_reset_test` | 雙向流量進行中拉 `rst_n`，重新列舉後再跑一輪 | Reset 後所有 VALID 為 0、狀態乾淨；scoreboard 於 reset 時清空 |
| AX-49 | `pcie_axi_proto_viol_test` | (定義 `AXI_ALLOW_ILLEGAL`) `wstrb` 超出合法 lane、`wlast` 太早 / 沒給、`awsize = 3` | 遮罩生效、結尾依 `awlen`、`OB_AXI_PROTO` 設定；`awsize > 2` 回 `SLVERR` (5.2 的防禦分支) |

**隨機與壓力**

| ID | 測試名稱 | 內容 | 證明的事 |
|---|---|---|---|
| AX-50 | `pcie_axi_ob_rand_test` | 隨機的合法寫 / 讀 burst：長度、位址、WSTRB、ID、`AxCACHE/PROT/QOS/LOCK`、所有 channel 的 back-pressure | Outbound 的一般正確性 |
| AX-51 | `pcie_axi_ib_rand_test` | 重用 `pcie_rc_mem_rand_seq`，M_AXI slave 延遲隨機 | Inbound 的一般正確性 |
| AX-52 | `pcie_axi_mixed_rand_test` | AX-50 與 AX-51 同時，加上 RC 的 Cfg 存取 | 雙向同時；`ob_arb` 仲裁；RX 不因 outbound 讀取停頓 |
| AX-53 | `pcie_axi_fc_stress_test` | RC 給很少的 P / NP credit、`tx_ready` 機率低、Completion 延遲長 | Credit 不足時的 back-pressure 一路傳回 AXI；沒有死結 |
| AX-54 | `pcie_axi_err_rand_test` | AX-50 加上隨機的 UR 視窗、poisoned、drop、ATU miss、不支援的 burst | 錯誤與正常流量混合時 response 仍正確、順序不亂 |
| AX-55 | `pcie_axi_link_flap_rand_test` | AX-52 加上隨機的 link down / up (長短都有) | 任何時刻 link down 都不會卡住或錯位 |

### 12.8 Regression 與通過標準

- Regression：上表全部測試 × seed 1..5 (與既有 regression 相同的作法)，VCS 與 Verilator 各跑一次。
- 既有的 23 個測試 (`sim/Makefile` 的 `TESTS`) 必須原樣通過，且 `git status` 顯示 `rtl/*.sv`、`tb/` 既有檔案、`sim/Makefile*`、`sim/rtl.f`、`sim/tb.f` 沒有任何變更。這是「沒有動到既有檔案」的客觀證據。
- 通過標準：
  1. 每個測試印出 `TEST PASSED`，`UVM_ERROR` 與 `UVM_FATAL` 為 0，沒有 SVA 失敗 (AX-47 的預期失敗除外，數量必須符合)。
  2. 每個測試結束時 scoreboard 的佇列全空、`STATUS.OB_IDLE = IB_IDLE = 1`、`INT_STATUS` 與預期集合相同。`EITHER` 狀態的 DW 數量印在 log 中，沒有 link down 的測試必須為 0。
  3. Functional coverage：12.6 的 covergroup 合計 100% (無法達到的 bin 要有書面的排除理由)。
  4. Code coverage (只有 VCS，範圍 `rtl/axi/`)：line / branch / FSM ≥ 95%，未覆蓋的部分逐項說明。防禦性分支 (`awsize > 2`、lane 遮罩、`wlast` 不符) 由 AX-49 涵蓋，不列排除。
  5. 5.6 與 6.8 的兩個範例在波形上與文件逐項相符 (AX-05、AX-11)。

### 12.9 兩個模擬器共用的寫法限制

| 項目 | 作法 |
|---|---|
| UVM 版本差異 (1.2 與 IEEE 1800.2-2020) | 只用兩邊都有的 API：`uvm_config_db`、factory 的 `type_id::create` 與 `set_type_override_by_type`、`uvm_analysis_imp_decl`、明確的 `phase.raise_objection`。不用 `starting_phase`、`set_config_*`、`uvm_resource_db` 的舊介面 |
| `uvm_reg` | 不使用。Verilator 對 RAL 的支援與編譯時間都是風險，手寫的鏡像 class 足夠 |
| DPI | Verilator 以 `+define+UVM_NO_DPI` 編譯 (既有 Makefile 即如此)，所以不用 `uvm_hdl_*` 後門、不用 regex 比對 |
| 約束 | 保持簡單 (範圍、`inside`、`dist`、簡單的蘊含)。WSTRB 樣式這類結構化的隨機用程序碼產生，不靠 solver |
| SVA | 只用簡單的 implication 與取樣函式；計數型檢查寫在 class 裡 |
| `bind`、階層參照 | 兩個模擬器都支援，只用在 `tb_axi_top` 與 checker |
| 波形 | 沿用 `+define+DUMP_FSDB` (VCS/Verdi) 與 `+define+DUMP_VCD` |

---

## 13. 檔案規劃

全部是新檔案。

### 13.1 RTL

| 檔案 | 內容 |
|---|---|
| `rtl/axi/pcie_axi_pkg.sv` | Response 編碼、WSTRB 分類與 lane 遮罩函式、段描述 struct、暫存器 offset 常數 |
| `rtl/axi/pcie_axi_atu.sv` | ATU 組合查表 (例化兩份：寫、讀) |
| `rtl/axi/pcie_axi_ob_wr.sv` | AW/W 接收、檢查、切段、W buffer、`link_fell`、B 產生 |
| `rtl/axi/pcie_axi_ob_rd.sv` | AR 接收、檢查、切段、segment table、tag map、Completion 一致性檢查、reorder buffer、R 產生 |
| `rtl/axi/pcie_axi_ob_arb.sv` | `req_*` / `wd_*` 的仲裁與驅動、link / BME 檢查 |
| `rtl/axi/pcie_axi_ib.sv` | `tgt_*` ↔ M_AXI、`wr_out` / `wr_ahead` (IB-1)、回傳來源佇列、錯誤記錄 |
| `rtl/axi/pcie_axi_regs.sv` | APB slave、所有暫存器、`irq`、計數器 |
| `rtl/axi/pcie_axi_ram.sv` | 簡單雙埠 RAM (reorder buffer 用) |
| `rtl/axi/pcie_tl_axi_top.sv` | 頂層：參數檢查、例化 `pcie_tl_top` (`u_tl`) 與以上各模組 |

### 13.2 TB

| 檔案 | 內容 |
|---|---|
| `tb/axi/if/axi4_if.sv` | AXI4 interface、master / slave / monitor clocking block、SVA |
| `tb/axi/if/apb_if.sv` | APB4 interface (含 `pprot`、`pstrb`)、SVA |
| `tb/axi/sva/pcie_axi_tl_chk.sv` | `bind` 到 `pcie_tl_top` 的 checker (12.5) |
| `tb/axi/sva/pcie_axi_int_chk.sv` | `bind` 到 `pcie_axi_ib` / `pcie_tl_axi_top` 的內部不變式 (12.5 最後一組) |
| `tb/axi/tb_axi_top.sv` | 時脈 / reset、DUT (參數與既有 `tb_top` 相同)、interface、被動的 `pcie_req_if` / `pcie_tgt_if` 連接、bind、波形 dump |
| `tb/axi/uvm/pcie_axi_uvm_pkg.sv` | Package：`import pcie_tl_uvm_pkg::*` 後 include 以下檔案 |
| `tb/axi/uvm/common/axi4_item.sv` | AXI burst item |
| `tb/axi/uvm/common/pcie_axi_cfg.sv` | Agent 與環境的設定物件 (內含既有的 `pcie_tl_env_cfg`) |
| `tb/axi/uvm/axi_agent/axi4_master_agent.sv` | Driver、monitor、sequencer、agent |
| `tb/axi/uvm/axi_agent/axi4_slave_agent.sv` | 反應式 slave 記憶體、monitor、agent |
| `tb/axi/uvm/apb_agent/apb_master_agent.sv` | APB driver、monitor、agent |
| `tb/axi/uvm/env/pcie_axi_reg_model.sv` | 暫存器鏡像 |
| `tb/axi/uvm/env/pcie_axi_tl_scoreboard.sv` | `extends pcie_adv_scoreboard`：12.2 的 (b)–(e) 偏差處理 |
| `tb/axi/uvm/env/pcie_axi_ob_scoreboard.sv` | Outbound 端到端 scoreboard |
| `tb/axi/uvm/env/pcie_axi_ib_scoreboard.sv` | Inbound scoreboard |
| `tb/axi/uvm/env/pcie_axi_tlp_checker.sv` | Link 上 TLP 的合法性檢查與 MWr 序列輸出 |
| `tb/axi/uvm/env/pcie_axi_coverage.sv` | 12.6 的 covergroup |
| `tb/axi/uvm/env/pcie_axi_env.sv` | 環境與 `pcie_axi_vseqr` (`extends pcie_tl_vseqr`) |
| `tb/axi/uvm/seq/pcie_axi_seqs.sv` | AXI master 的 sequence (directed burst、隨機、WSTRB 樣式) |
| `tb/axi/uvm/seq/pcie_axi_apb_seqs.sv` | 初始化、ATU 設定、狀態檢查 |
| `tb/axi/uvm/seq/pcie_axi_host_seq.sv` | `extends pcie_adv_rc_seq`：directed 的 Host (指定 Completion 順序、CA/CRS/保留 status、資料量 / Byte Count 錯誤、link bounce) |
| `tb/axi/uvm/seq/pcie_axi_vseqs.sv` | Virtual sequence |
| `tb/axi/uvm/test/pcie_axi_tests.sv` | 12.7 的所有測試 |

### 13.3 Sim

| 檔案 | 內容 |
|---|---|
| `sim/rtl_axi.f` | `-f rtl.f` 加上 `../rtl/axi/*.sv` (pkg 在最前) |
| `sim/tb_axi.f` | `+incdir+../tb/uvm`、`+incdir+../tb/axi/uvm`、既有的三個 interface 與 `pcie_tl_uvm_pkg.sv`、新的 interface / checker / package / `tb_axi_top.sv`。**不**包含 `../tb/tb_top.sv` |
| `sim/Makefile.axi` | VCS：`comp` (輸出 `simv_axi`、`-top tb_axi_top`、coverage 目錄 `cov_axi.vdb`)、`run TEST= SEED=`、`regress`、`cov`、`verdi`。選項沿用既有 `Makefile` |
| `sim/Makefile.axi.verilator` | Verilator：`uvm` (`-Mdir obj_axi`、`--top-module tb_axi_top`)、`uvm_run`、`uvm_regress`。選項沿用既有 `Makefile.verilator` |
| `sim/pcie_axi.rc` | Verdi 訊號群組：S_AXI、M_AXI、APB、`req/wd/cpl`、`tgt`、link (第 15 節的觀察清單) |
| `docs/stage2_axi_bridge.md` | 本文件 |

使用方式：`make -f Makefile.axi comp && make -f Makefile.axi run TEST=pcie_axi_smoke_test SEED=1`。既有的 `Makefile` 完全不動；是否把 AXI 目標併入既有 Makefile 列為 D-08。

---

## 14. 開放決策

| ID | 問題 | 選項 | 取捨 | 建議 |
|---|---|---|---|---|
| D-01 | MRRS 從哪裡來 (G-06) | (a) Bridge 暫存器 `CTRL.MRRS`，預設 128B；(b) `pcie_tl_top` 加 `cfg_mrrs` 輸出 (改既有檔案，兩行)；(c) RTL 內階層參照 `u_tl.mrrs`；(d) 在 `rx_*` 上監聽 CfgWr0 自己維護鏡像 | 見 6.4 | **(a)**，另以 bind 的 SVA 對照 TL 內部真正的值。日後允許改檔時再做 (b) |
| D-02 | 是否允許修改任何既有檔案 | (a) 完全不改；(b) 只允許「加 port、不改行為」的變更 (D-01(b)、D-05 的 port)；(c) 允許功能性修改 | (a) 最安全，既有 regression 的結果不需重新確認，但 G-06、G-22 只能繞過；(b)、(c) 要重跑既有的 23 個測試並更新架構書 | **Stage 2 維持 (a)**。把 D-01(b)、D-05(b) 留到 bridge 驗證完成後，作為獨立的小階段一次處理 |
| D-03 | AXI 資料寬度 | (a) 固定 32 bit；(b) 參數化 32 / 64 | (b) 需要寬度轉換與跨 lane 的 WSTRB 處理，TL 每拍 1 DW 所以吞吐量不會增加；SoC 可用 interconnect 的 width converter | **(a)** |
| D-04 | 不同 `ARID` 的 R 是否亂序 | (a) 不亂序，全部依 AR 順序；(b) per-ID 佇列，先到齊的先出 | (b) 消除跨 ID 的 head-of-line blocking (例如一筆讀取在等 Completion Timeout 時其他 ID 仍可完成)，但需要 per-ID 的順序追蹤與輸出仲裁，scoreboard 也要放寬 | **(a)**。等基本功能穩定後，(b) 是很好的進階練習 |
| D-05 | Inbound 讀取出錯時如何回報 Host (G-22) | (a) 回 SC + `IB_ERR_RDATA`，靠本地 `irq`；(b) 在 completer 加 `tgt_rdata_err` 輸入並回 CA (改 `pcie_tl_completer.sv`、`pcie_tl_top.sv`，屬功能性修改) | (a) Host 無法可靠得知錯誤；(b) 正確但動到既有 RTL 與既有 scoreboard 的預測 | **(a)**；(b) 與 D-02 一起決定 |
| D-06 | Inbound 讀取如何等待較早的寫入 (規則 IB-1 的形式) | (a) `wr_ahead` 快照：只等讀取出現時已接受的寫入；(b) 等 `wr_out == 0`；(c) 類別序列化 (有讀取時不收寫入) | (a) 多一個計數器，不餓死、寫入不被擋；(b) 最簡單，但 Host 持續寫入時讀取可能餓死；(c) scoreboard 最簡單，但會讓 RX parser 停在 `S_MWR`、擋住 outbound 讀取的 Completion (7.4)，並違反「Posted 必須能越過 Non-Posted」的精神，**不建議** | **(a)** |
| D-07 | `ob_arb` 是否讓 MWr 越過等待中的 MRd | (a) 不越過，提出的請求保持到握手；(b) MRd 等待時撤回、改送 MWr；(c) 先以 `req_valid = 0` 送出 MRd 的 `req_wr` / `req_len`，觀察 `req_ready`，只在 `req_ready = 1` 的那一拍才拉 `req_valid` | (a) 最簡單，11.4 已說明不 loopback 時不會死結，但寫入可能被缺 Tag / 預留量的讀取擋住最長約 2.25L；(b) 違反架構書 4.3「valid 後保持穩定」的文字約定；(c) 握手一定在拉 valid 的同一拍完成，所以從不違反 4.3，等待中的 MWr 也可以先走。它依賴 TL 的一個實作性質：`req_ready` 只由 `req_wr`、`req_len` 與內部狀態決定，不看 `req_valid` (`pcie_tl_requester.sv:128`、`:149-151`)，要加一條 bind SVA 固定這個假設；另外會多一條 `req_ready → req_valid` 的組合路徑 | **第一版 (a)**；功能穩定後改 (c) 是很好的練習 (對照 O-5) |
| D-08 | Sim 流程 | (a) 獨立的 `Makefile.axi*`；(b) 併入既有 `Makefile` (改既有檔案) | (b) 使用上方便，但違反硬性規則 | **(a)** |
| D-09 | `OB_EN` / `IB_EN` 的 reset 值 | (a) 0 (軟體明確開啟)；(b) 1 | (a) 軟體開啟前 Host 讀 BAR0 會得到 `IB_ERR_RDATA`；(b) ATU 未設定時所有 outbound 都是 `DECERR`，`IB_BASE = 0` 時 Host 會存取到 SoC 位址 0 | **(a)** |
| D-10 | UR Completion 對應的 AXI response | (a) `DECERR`；(b) 一律 `SLVERR` | (a) 軟體可分辨「沒人認領」與「裝置拒絕」；部分 SoC 的 bus fault handler 不區分兩者 | **(a)** |
| D-11 | 寫入 response 的模式 (`AWCACHE[0] = 0` 的語意) | (a) 一律 early B，文件載明偏離 (5.5)；(b) 加 `CTRL` 模式位元：B 延到該 burst 最後一個 MWr 的 `tx_eop` (bridge 在 pass-through 的 `tx_*` 上數 MWr，不動既有檔案)；(c) flush 模式：burst 的最後一個 MWr 之後自動發一筆 1-DW、First BE = `0000` 的 zero-length MRd，Completion 回來才回 B (非 SC → `SLVERR`) | (a) 最簡單；需要確認的軟體自己做一次讀取。(b) 只能證明「上了 link」，仍不是最終目的地，且 link down 的漏洞窗口只是縮小。(c) 是 PCIe 的標準手法，靠 O-2 保證正確，B 真的代表 Host 已處理；代價是每個寫入 burst 多一個 MRd 來回、佔用 Tag，寫入延遲大增，且 Host 端的 zero-length read 可能有副作用 | **Stage 2 採 (a)**。(c) 適合作為後續的選用功能 |
| D-12 | Bridge 層的讀取 watchdog (Host 關閉 Completion Timeout 時) | (a) 不做 (9.3 的已知限制)；(b) 加 `OB_RD_TIMEOUT` 暫存器 (0 = 關閉) 與 per-segment 的計時：到期後該段以 `SLVERR` 結束、設新的狀態位元；tag map 項目保留並標成 discard，直到 TL 釋放該 Tag (`cpl_last` / `cto_valid` / link down) 才歸還 reorder buffer 空間 | (b) 讓 AXI 交易一定會結束，但 TL 的 Tag 與 RX 預留量仍然洩漏 (TL 自己沒有逾時就永遠不放)，洩漏累積到 `CPL_BUDGET` 後新的讀取還是發不出去，也要對停在 `ALLOC` 的段計時才完整。真正的解法在 Host (不要關閉逾時) 或 link reset | **第一版 (a)**；若 SoC 整合要求「任何 AXI 交易都有上界」再做 (b) |
| D-13 | Inbound 寫入的 outstanding 數 (`IB_WR_MAX`) | (a) 1：每筆等 B；(b) > 1 | (a) 跨 slave 也保證 Posted 順序 (O-15)，吞吐量低；(b) 快，但只在 BAR0 對應到單一 slave、或 interconnect 保證跨 slave 順序時安全 | **預設 (a)**，參數可調 |

---

## 15. 學習重點：完成後在波形上看什麼

建議用 `sim/pcie_axi.rc` 把訊號分成 S_AXI / `req+wd` / link TX / link RX / `cpl` / R 幾個群組，由上而下就是資料流的方向。

| # | 測試 | 看什麼 | 想通的事 |
|---|---|---|---|
| 1 | AX-05 (5.6 的範例) | `s_axi_w*` 的 60 拍 → `req_valid/req_len/req_first_be/req_last_be` 出現 5 次 → `tx_sop` 出現 5 次 | 一個 AXI burst 不等於一個 TLP。切割點由 MPS 與 WSTRB 決定。數一下 `tx_*` 上每個 TLP 的 DW 數：4 (header) + Length |
| 2 | AX-05 | 每一段最後一個 W beat 到該段 `req_valid` 的距離；`req` 握手到 `wd_last` 的距離 | 段級 store-and-forward：header 發出時 payload 已經齊了，所以 `wd_valid` 一路為 1 (`wd_ready` 偶爾會因 P data FIFO 滿而掉)。對照 `u_tl.u_requester.p_pending` 與 `p_valid`：兩者幾乎同時成立，不會出現「有 header 卻湊不齊 payload」的長時間 |
| 3 | AX-15 | `s_axi_bvalid` 的時間點 vs. 最後一個 MWr 的 `tx_eop` | **Early B**：B 比 TLP 上 link 還早。接著看緊跟的 `s_axi_arvalid` → `req_wr = 0` 的握手 → link 上 MRd 的 `tx_sop` 一定在所有 MWr 之後。再看 `p_pending` 為 1 時 `u_tl.u_tx.sel_np` 不會成立 (架構書 6.4) |
| 4 | AX-11 (6.8 的範例) | `s_axi_arid = 3` 一筆 → `req_tag` 出現 0 與 1 → `rx_*` 上三個 CplD 的 Tag 欄位 → `cpl_tag` | AXI ID 與 PCIe Tag 是兩套編號。一個 ID 用了兩個 Tag；Tag 由 TL 配置 |
| 5 | AX-11 | 第 2 個 CplD (Tag 1) 的 `cpl_valid` 期間 `s_axi_rvalid` 為 0；第 3 個到了才繼續 | Reorder buffer 的作用與代價 (head-of-line blocking)。對照每個 CplD header 的 Byte Count 與 Lower Address，以及 bridge 內的 `exp_bc` / `exp_la` |
| 6 | AX-13 | `s_axi_rready = 0` 很久：`cpl_ready` 仍為 1、`rx_ready` 仍為 1、新的 `req_valid` (MRd) 不再出現 | 預留空間再發請求，才能保證 back-pressure 不會傳到 link。這和 TL 自己的 Completion 預留 (`u_tl.u_requester.rsv_total`) 是同一個原理，往上又做了一層 |
| 7 | AX-34 | 多段的讀取中只有一段落在 UR 視窗：`s_axi_rresp` 在段的邊界從 `OKAY` 變 `DECERR` 再變回 `OKAY` | AXI 的 response 是逐拍的；出錯也要把 `arlen+1` 拍送完 |
| 8 | AX-37 | 被 drop 的 MRd：`cto_valid` 脈衝 → `s_axi_rresp = SLVERR`；同時看排在後面的讀取何時才出來 | Completion Timeout 的時間尺度；不亂序造成的等待 |
| 9 | AX-38 / AX-46 | Link down 落在 payload 送到一半：`link_up` 掉下後 `wd_valid/wd_ready` 繼續握手到 `wd_last`；AX-46 中 link 很快恢復，但下一段沒有 `req_valid`，B 是 `SLVERR` | TL 的 `wr_bal` 機制 (架構書 9.3 R-01) 與 bridge「header 握手後一定送滿 `len`」的義務如何配合；為什麼只看 `link_up` 的準位不夠、要記住「曾經掉過」 |
| 10 | AX-20 | RC 的 MWr → `tgt_wr_*` 握手 (`wr_out` 加 1) → `m_axi_awvalid` 等很久才被接受 → `m_axi_bvalid`；之後 `tgt_rd_valid` 等到 `wr_ahead` 歸零才被接受 → `m_axi_arvalid`。另一組：讀取進行中 `tgt_wr` 照樣握手 | AXI 的寫入與讀取 channel 之間沒有順序，bridge 靠「等 B」來保證 PCIe 的「讀不得越過較早的寫」；計數點必須在 `tgt_wr` 握手而不是 AW。對照 TL TX 的 `cpl_p_ahead`：同一個「快照之後倒數」的手法 |
| 11 | AX-18 / AX-19 | 一個 8-DW 的 MWr 變成 8 筆 `m_axi_awlen = 0` 的交易；Host 的 1-byte 讀取在 M_AXI 上是完整 DW 的讀取 | Inbound 沒有 burst、沒有 byte 粒度讀取的原因：`tgt_*` 介面沒有長度與讀取 BE 資訊。這是 Stage 1 介面設計留下的限制 |
| 12 | AX-53 | RC 不給 PD credit：`tx_valid` 停 → `wd_ready` 掉 → W buffer 滿 → `s_axi_wready` 掉 | Flow control 的 back-pressure 如何一級一級從 link 傳回 SoC master |
| 13 | AX-44 | 觸發一個錯誤 → `INT_STATUS` 位元設定 → `irq` 拉高 → APB 寫 1 清除 → `irq` 放掉 | Sticky W1C 與 level interrupt 的標準作法，對照 TL cfg space 的 RW1C 位元 |
| 14 | AX-45 | `IB_EN` 切到 0 時還有 AR 沒回：`m_axi_rready` 在合成回應輪到的那一拍掉下一拍，`tgt_rdata_valid` 每拍最多一個 | 沒有 Tag、沒有 back-pressure 的回傳通道，順序只能靠一條佇列維持 |
| 15 | AX-41 | 遺失中間一筆 Completion：最後一筆的 `cpl_byte_count` 與 `exp_bc` 不符 → 資料不進 buffer → 剩餘的拍 `SLVERR` | Byte Count / Lower Address 的用途；TL 不檢查的 (G-10)，上層要自己把關 |

---

## 附錄 A：本文件引用的 TL 行為索引

| 行為 | 位置 |
|---|---|
| `req_ready` 的條件 (link、BME、P header FIFO、NP FIFO、Tag、預留)；不依賴 `req_valid` | `rtl/pcie_tl_requester.sv:149-151` |
| Tag 配置 (最小的空 Tag)、`req_tag` | `rtl/pcie_tl_requester.sv:87-97` |
| `req_addr` 低 2 bit 忽略、`req_len = 1` 時 Last BE 強制為 0 | `rtl/pcie_tl_requester.sv:106-112` |
| Completion 預留公式與 `rsv_ok` | `rtl/pcie_tl_requester.sv:117-128` |
| `wr_bal`、link down 後丟棄 payload / header | `rtl/pcie_tl_requester.sv:141-178` |
| P header / P data / NP FIFO (link down 時 `clr`) | `rtl/pcie_tl_requester.sv:181-198` |
| `wd_ready` | `rtl/pcie_tl_requester.sv:200` |
| `p_pending`、`p_valid` | `rtl/pcie_tl_requester.sv:211-212` |
| Tag 狀態機、Completion Timeout、隔離、link down 時 Tag 回 FREE | `rtl/pcie_tl_requester.sv:243-373` |
| TX 仲裁 (Cpl / P / NP)、`cpl_p_ahead` | `rtl/pcie_tl_tx.sv:139-168` |
| `tgt_wr_*` 的位址與 BE；`S_MWR` 等 `tgt_wr_ready` | `rtl/pcie_tl_rx.sv:352-373` |
| `cpl_*` 輸出、Completion 比對 | `rtl/pcie_tl_rx.sv:327-329`、`:357-361`、`:379-388` |
| `tgt_rd_*`、`rd_out` / `rd_stale`、chunk | `rtl/pcie_tl_completer.sv:114-132`、`:218-241` |
| `mrrs`、`mps`、`bus_master_en` 的解碼；Device Control reset 值 | `rtl/pcie_tl_cfg_space.sv:75`、`:180`、`:183-184` |
| `mrrs` 在頂層未使用；`CPL_BUF_DEPTH`、`P_DATA_DEPTH`、`CPL_BUDGET` | `rtl/pcie_tl_top.sv:124-135`、`:145`、`:221`、`:336` |
| FIFO 深度必須是 2 的次方 | `rtl/pcie_tl_fifo.sv:3` |
| 介面約定、ordering、link down、poisoned、timeout、gaps | `docs/architecture.md` 4.3、6.3、6.4、9.2–9.5、10 (G-04、G-06、G-07、G-08、G-10、G-19、G-20、G-22) |
| TB：adv sequence 的前置條件、`app_req`、helper、`link_bounce` | `tb/uvm/seq/pcie_adv_seqs.sv:45-55`、`:136-153`、`:65`、`:171`、`:194`、`:249-256` |
| TB：factory override；`env_cfg`；`shadow`；responder 立即寫入 | `tb/uvm/test/pcie_adv_tests.sv:29-30`；`tb/uvm/seq/pcie_rc_seqs.sv:21-23`；`tb/uvm/env/pcie_tl_scoreboard.sv:92`、`:132-138`；`tb/uvm/seq/pcie_rc_seqs.sv:421-426` |

## 附錄 B：實作時需要確認的事項

| # | 事項 |
|---|---|
| 1 | PCIe 對不連續 Byte Enable 的確切允許範圍 (本設計一律獨立成 1-DW MWr，屬保守作法)；沒有規格書時維持現狀即可 |
| 2 | `pcie_axi_host_seq` 繼承 `pcie_adv_rc_seq` 後，`pre_body` 的三個前置條件 (12.2) 在新環境中都滿足；`pcie_adv_link_driver` 的 `bounce` 在 `tb_axi_top` 的 `link_up` 接法下正常運作 |
| 3 | `pcie_axi_tl_scoreboard` 需要覆寫或旁路的既有檢查是否都是 virtual / protected 可及 (12.2 的 (b)–(e))；若某個檢查寫死在非 virtual 的函式裡，改用 `uvm_report_catcher` 依 ID 降級 |
| 4 | `pcie_rc_responder_seq` 與 `mk_cpl` 產生的 Byte Count / Lower Address 是否與 6.6 的 `exp_bc` / `exp_la` 逐位元一致 (特別是 First BE 不是 `1111` 的單 DW 讀取)；AX-14 會驗證 |
| 5 | Verilator 對 `bind` 到帶參數模組的支援狀況 (5.x 應可)；不行的話把 checker 改為在 `tb_axi_top` 例化並以階層參照接線 |
| 6 | AX-10 寫 Device Control 的 CfgWr：確認既有 RC sequence 寫 cfg register 的 API (Device Control 已確認為 offset 0x48、`cfg_reg` = 18，`pcie_tl_cfg_space.sv:128`、`:170`) |

## 附錄 C：實作與規格差異

本附錄記錄 RTL / TB 實作與本文件其餘章節不同、或本文件沒有寫明而由實作決定的地方。每一項都附理由。章節編號指本文件。

第 14 節的開放決策已決定 (2026-12-16)：D-01 採 (a) Bridge 暫存器 `CTRL.MRRS` + bind SVA 檢查；D-02 採 (a) 完全不改既有檔案；D-04 採 (a) R 全部依 AR 順序；D-11 採 (a) Early B (業界 PCIe AXI bridge 的一般作法，需要確認寫入到達時由軟體做一次讀取)；其餘各項依第 14 節的「建議」欄。RTL (`rtl/axi/`) 與 TB (`tb/axi/`) 已依此實作；本文件開頭的「狀態」欄與第 14 節不改 (本文件只維護本附錄)。

### C.1 Outbound 寫入路徑 (`pcie_axi_ob_wr`、`pcie_axi_ob_arb`)

| # | 規格 | 實作 | 理由 |
|---|---|---|---|
| W-1 | 11.2：`ob_wr` 接收 FSM 為 `W_IDLE → W_DATA / W_DROP → W_RESP`，`W_RESP` 等最後一段交完才推 B | 沒有 `W_RESP`。最後一個 W beat 收下後 FSM 立即可以載入下一個 burst (同一拍就能從 AW 暫存級載入)。B 改由 `ob_arb` 處理完該 burst 的 **eob 項目** (見 W-2) 時產生 | 讓 burst N 的段在 TL 排隊時，burst N+1 的 W 已經可以進 W buffer，否則每個 burst 結尾都有最多一整段 (≤ 64 DW) 的空檔。B 仍嚴格依 AW 順序 (段描述佇列是 FIFO)，B 仍在該 burst 最後一段的 `wd_last` 握手 (或丟棄) 之後，5.5 的規則不變 |
| W-2 | 11.1：段描述佇列的欄位含 `last_of_burst` | 欄位名 `eob`。另外加入 **無資料項目** (`len = 0`、`eob = 1`)：被拒絕的 burst (5.2 第 1–5 項)，以及最後一拍沒有關閉任何段的 burst (最後一拍 ZERO 且沒有開啟中的段、整個 burst 全 ZERO)，在最後一拍推入一個無資料項目。`ob_arb` 在 `A_IDLE` 直接完成它 (不碰 TL，不計入讀寫交替) | 每個 burst 剛好一個 eob 項目，B 的產生點與順序因此統一，被拒絕的 burst 也不會越過前面還在送的 burst 先回 B |
| W-3 | 3.7：「1 筆進行中 + 1 筆 AW 暫存」 | 進行中的 burst 數 = AW 暫存 1 + 正在收 W 的 1 + 已收完 W、段還在佇列中的 burst。後者以新增的 burst context 佇列 (`{AWID, AWADDR, 拒絕原因}`，深度 `2 × OB_WSEG_DEPTH`) 為上限，佇列滿時不載入下一個 burst | W-1 的結果。context 佇列在 B 產生時提供 `BID` 與錯誤記錄用的位址 |
| W-4 | 5.5 / 9.2：每個 burst 一個 `link_fell` 旗標 | 以計數器實作：`inflight` = 已接受 AW、尚未產生 B 的 burst 數；任何一拍 `link_up = 0` 時 `kill_cnt <= inflight` (含當拍接受的 AW、扣掉當拍產生的 B)；每產生一個 B 且 `kill_cnt != 0` 時減 1。最舊的 `kill_cnt` 個 burst 即為 `link_fell` 成立的 burst。產生 B 的那一拍 `link_up = 0` 也視為 `link_fell` | 進行中的 burst 不只一個 (W-3)，計數器等價於「每個進行中的 burst 各有一個旗標」，且不需要逐 burst 的暫存器。與 TL 的 `wr_bal`、`cpl_p_ahead` 同一種快照手法 |
| W-5 | 5.3：一拍可能同時關閉兩段 (開啟中的段遇到 SPARSE；開啟中的段遇到最後一拍的 HEAD) | 第一段當拍推入段描述佇列，第二段留在暫存器 (`os_close`) 於下一拍推入；該拍 `s_axi_wready = 0` | 段描述佇列每拍只寫一筆。代價是這兩種樣式各多 1 個 cycle |
| W-6 | 5.1：所有 S_AXI 輸出由 flop 驅動 | `WREADY` 為 flop，以下一拍的佇列佔用量計算，條件保守：每一拍都要求段描述佇列至少 1 個空位、W buffer 至少 1 個空位 (ZERO 拍、`W_DROP` 也一樣)。`AWREADY` = 下一拍 AW 暫存級為空 (flop，reset 期間為 0)。B 為深度 2 的 B 佇列 + 1 級輸出暫存器 | 讓 VALID / READY / payload 都直接來自 flop，沒有輸入到輸出的組合路徑 |
| W-7 | 5.3：`OB_AXI_PROTO` (WSTRB 超出合法 lane、`wlast` 位置不符) | 被拒絕的 burst (`W_DROP`) 只檢查 `wlast` 位置，不檢查 lane | FIXED / WRAP / 多拍 narrow 的合法 lane 不是 5.3 的遮罩公式，用它檢查會誤報 |
| W-8 | 9.1：`OB_WR_NOT_READY` 與 `OB_ERR_*` (code 3) 的偵測點為 `ob_arb` / `ob_wr` | 在該 burst **產生 B 時** 設定，`OB_ERR_ADDR` = 該 burst 的 `AWADDR`、`OB_ERR_INFO.ID` = `AWID`。沒有任何段的 burst (全 ZERO) 若 `link_fell` 成立，同樣回 `SLVERR` 並設 `OB_WR_NOT_READY` | 一個 burst 只報一次，且與 `BRESP` 一致；5.5 的 `link_fell` 是 burst 層級的規則，不看有沒有段 |
| W-9 | 5.2 優先序 | 第 1–5 項被拒絕的 burst 一律回 `SLVERR` / `DECERR`，即使 burst 期間 link 掉過，也不設 `OB_WR_NOT_READY` | 第 1–5 項在 AW 接受時就決定，優先於第 6 項 |
| W-10 | 11.2：`A_FLUSH_W` 丟棄一段 | 每拍從 W buffer 丟 1 DW，丟一段需要 `len` 拍 | `pcie_tl_fifo` 每拍只能讀一筆；段長 ≤ MPS，影響很小 |
| W-11 | (未規定) `ob_wr` ↔ `ob_arb` 介面 | `ws_valid/ws_addr/ws_len/ws_fbe/ws_lbe` = 段描述佇列的頭 (eob 項目在 B 佇列滿時不提出)；`ws_fail` = 該 burst 已失敗 (`kill_cnt != 0` 或已有段被丟棄)；`wb_data` = W buffer 的頭；`ob_arb` 回 `ws_done` (項目完成)、`ws_drop` (與 `ws_done` 同拍：該段因 link / BME 被丟棄)、`wb_pop` (W buffer 讀出 1 DW) | 供後續修改與 bind checker 參考 |
| W-12 | (未規定) `ob_rd` ↔ `ob_arb` 介面 | `rs_valid/rs_addr/rs_len/rs_fbe/rs_lbe` 由 `ob_rd` 保持到 `rs_issued` (MRd header 握手，當拍 `rs_tag` = `req_tag`) 或 `rs_reject` (要發 MRd 時 `link_up = 0` 或 BME = 0，或等待握手時掉下而撤回) 為止 | 同上。`ob_arb` 的讀寫交替 (11.2) 已實作；讀取端見 C.4 |

### C.2 暫存器 (`pcie_axi_regs`)

| # | 規格 | 實作 | 理由 |
|---|---|---|---|
| R-1 | 10：`PRDATA` (未規定時序) | `PRDATA` 為 flop，在讀取的 setup phase (`PSEL && !PENABLE`) 載入，access phase 期間穩定。讀到的是 setup 那一拍的值 | 11.3 要求 APB 輸出由 flop 驅動，且 `PREADY` 恆為 1 |
| R-2 | 10.1：`OB_ERR_INFO.VALID` / `IB_ERR_INFO.VALID` W1C | 同一拍「寫 1 清除」與「新的錯誤」同時發生時，記錄新的錯誤 (VALID 維持 1)。VALID 清除後 ADDR / INFO 保留舊值直到下一個錯誤 | 與 `INT_STATUS`「設定優先」的原則一致 |
| R-3 | 10.1：`OB_ERR_*` 記錄「第一個」錯誤 | 寫入路徑與讀取路徑同一拍回報時記錄寫入路徑的 (`INT_STATUS` 兩邊的位元都會設)；`ob_wr` 內部同一拍有「B 的 not-ready」與「AW 的 unsup / miss」時記錄前者 (較舊的 burst) | 同一拍的兩個錯誤沒有先後，選一個固定的規則 |
| R-4 | 10.1：計數器只由 `CNT_CLR` 或 reset 清除 | `CNT_CLR` 與某個計數事件同一拍時，計數器 = 該拍的增量 (不會遺失事件)。`CNT_ERR` 同一拍可能加 2 (B 與 R 各一) | 規格未規定；這樣 TB 的鏡像只需「先清再加」 |
| R-5 | 10.2：`LINK_UP` = `link_up` 0 → 1 | reset 後 `link_up` 的上一拍值視為 0，所以 reset 後第一次 link up 也會設 `LINK_UP` | 規格未規定 reset 後的初值 |
| R-6 | 10.1：`CTRL.MRRS` 6、7 視為 5 | 暫存器原樣存 3 bit、原樣讀回；換算由使用端做 (`pcie_axi_pkg::size_enc_to_dw`，6、7 → 1024 DW；讀取切段另有 256 DW 上限) | 「視為 5」是行為，不是暫存器值 |
| R-7 | 10.1：RW 欄位逐 byte 寫入 | `CTRL.CNT_CLR` 需要 `PSTRB[3] = 1` 才生效；`INT_STATUS` 的 W1C 也受 `PSTRB` 遮罩 | `PSTRB` 的一般語意 |

### C.3 頂層與其他

| # | 規格 | 實作 | 理由 |
|---|---|---|---|
| T-1 | 3.2 的 elaboration 檢查 | 另外檢查 `M_AXI_ID_W ≥ 1`、`BAR0_SIZE_LOG2 ≤ 31` | `IB_BASE` 的遮罩以 32 bit 計算；寬度 0 的 port 不合法 |
| T-2 | 13.1：`pcie_axi_atu` | 多一個 `hit_idx` 輸出 (命中的視窗編號)，頂層不使用 | 供波形與 coverage (`cg_atu`) |
| T-3 | 13.1：`pcie_axi_ram` | 讀取為同步 (`re` 之後一拍 `rdata`)，儲存陣列不 reset | 可對應到 RAM macro |
| T-4 | 13.3：`sim/Makefile.axi.verilator` 有 `uvm`、`uvm_run`、`uvm_regress` | 已加入 (`-Mdir obj_axi`、`--top-module tb_axi_top`、`-o Vtb_axi`，另加 `--assert` 讓 interface / bind 的 SVA 生效；`uvm_regress` 預設 `SEEDS="1 2 3 4 5"` (12.8)，摘要在 `regress_axi_vl.log`，log 中有 `Assertion failed` 或 `[SVA]` 時一律記為 FAILED)。另保留 `lint`、`smoke` (`tb/axi/smoke/tb_axi_smoke.sv`，不用 UVM；`GPARAMS="-G..."` 可改 bridge 參數，`uvm` 目標同樣接受) 與 `smoke_wr4` (同一個 smoke TB 以 `-GIB_WR_MAX=4` 編譯到 `obj_axi_smoke_wr4`，量測 inbound 寫入吞吐量，見 TB-43)。VCS 的 `sim/Makefile.axi` 與 `sim/pcie_axi.rc` 見 C.7 TB-11 | 先有可執行的 directed 測試，再加 UVM |
| T-5 | (13.2 沒有列) | 新增 `tb/axi/smoke/tb_axi_smoke.sv`：與 `tb/smoke/tb_smoke.sv` 相同風格的 directed 測試 (RC 模型、APB / AXI master task、5.3 的參考模型) | RTL 早期驗證 |
| T-6 | 6、7 | `pcie_axi_ob_rd`、`pcie_axi_ib` 已實作 (先前的 placeholder 已移除)。與規格的差異見 C.4、C.5 | — |
| T-7 | (13.2 沒有列) `tb_axi_smoke` 的 Host 模型 | 自動模式：MRd 的 Completion 在 128B 位址邊界分割 (RCB)，每包不超過最小的 MPS。手動模式 (`host_manual`)：MRd 交給測試本身，由測試逐包組 Completion (6.8 的分割與跨 Tag 亂序、UR、遺失中間一筆、poisoned、只回一半等 Completion Timeout)。M_AXI slave 記憶體可調 `AWREADY` 機率、B 延遲、指定位址回 `SLVERR` | 不分割的 CplD 在 MPS = 128B 時超過 MPS，被 TL 判為 Malformed |

### C.4 Outbound 讀取路徑 (`pcie_axi_ob_rd`)

| # | 規格 | 實作 | 理由 |
|---|---|---|---|
| RD-1 | 6.5：segment table 每項有 `state` (`FREE/ALLOC/ISSUED/DONE`)，環狀佇列 + 頭尾指標 (11.1) | 不存 `state` 欄位，改用四個指標 `freep ≤ outp ≤ issp ≤ tail` 與每項的旗標 (`vld`、`nodata`、`term`、`tlive`) 表示：`[issp, tail)` = 已配置未發出 (或待略過的 `nodata` / `term` 項)、`issp` 之前 = 已發出、`outp` 之前 = 已讀出。**一項要等所有拍都讀出、而且它的 Tag 已不在 tag map 中 (`tlive = 0`) 才釋放** (`freep` 前進) | 被 `term` 的段 (例如 Byte Count 不符) 在讀出完之後，TL 仍可能交來該 Tag 的後續 Completion，直到 `cpl_last` / `cto_valid` / link down。若此時該項已被重新配置，遲到的資料會寫進新段。`tlive` 保證這種資料只會遇到原本那個已 `term` 的段而被丟棄 |
| RD-2 | 6.6：reorder buffer 的空間在 R beat **握手**讀出時歸還 | R 的輸出是三級：fetch (RAM 同步讀) → 4 項的 beat 佇列 → 輸出暫存器。空間在 **fetch** (RAM 讀出) 時歸還，佇列與輸出暫存器各自持有該拍的資料 | `pcie_axi_ram` 是同步讀，而 S_AXI 輸出必須由 flop 驅動；管線中的拍已不再需要 RAM 的位置。佔用量仍 ≤ `OB_RBUF_DW` (SVA `a_rbuf_occupancy`)，等於多了最多 6 拍的緩衝 |
| RD-3 | 11.2：`ob_rd` 切段 FSM `R_IDLE → R_SEG` | 沒有明確 FSM：AR 佇列的頭加一個 `seg_off` 計數器，每拍最多配置一段；條件 = segment table 有空項，且 (資料段) reorder buffer 剩餘 ≥ 段長。最後一段配置時 pop AR 佇列 | 等價，邏輯較少 |
| RD-4 | 6.2：被拒絕的 AR 佔一個長度 `arlen+1` 的 `nodata` 段 | 同規格。另外：合法的單拍 narrow 讀取 `arlen = 0`，所以所有 AR 的拍數都直接取 `arlen + 1` | — |
| RD-5 | 6.6：`exp_bc` 在 `len == 1` 時為 `hi − lo + 1` | 每段存 First BE (`fbe`)；`lo` 由 `fbe` 的第一個 1 求得，`len == 1` 時 `exp_bc = popcount(fbe)` (`fbe` 連續，與 `hi − lo + 1` 相同) | 少存一個欄位 |
| RD-6 | 9.2：link down 由 `link_up` 下降緣觸發 | 下降緣那一拍：所有已配置、未 `term`、`rcv < len` 的資料段 (未發出或已發出) 標 `term`、`SLVERR`，tag map 全清，設 `OB_RD_LINK_ABORT` (有任何一段被終止時)。link 仍 down 期間才配置的段，由 `ob_arb` 在發 MRd 時以 `rs_reject` 拒絕，設的是 `OB_RD_NOT_READY` 而不是 `OB_RD_LINK_ABORT`。下降緣那一拍 `ob_arb` 正好提出 MRd 而回 `rs_reject` 時，該段已由下降緣終止，只算 link abort (RD-13)。`link_up = 0` 的拍上的 `cpl_*` 一律忽略 | 與 6.2 第 6 項、9.2「新的 AXI 交易 (link 仍 down) 立即 SLVERR」、9.1 的偵測點一致 |
| RD-7 | 6.6 / 9.1 / 10.1：各種 Completion 錯誤的狀態位元與 `OB_ERR_*` | `term_resp` 只取第一個終止原因。記錄 (`OB_ERR_INFO.CODE`)：UR 與保留 status → 4；CA → 5；CRS → 9 (9.1 把 CRS 歸在 `OB_RD_CPL_ERR`)；Byte Count / Lower Address 不符、`cpl_last` 時資料不足 → 9；poisoned → 6 (在該 TLP 的第一拍、且該 TLP 通過檢查時)；CTO → 7 (只在該段仍未完成時)。**資料過多** (`rcv == len` 之後的資料) 與 **tag map 查無此 Tag** 只設 `OB_RD_CPL_ERR`，不寫 `OB_ERR_*` (9.1 該列為「—」；查無 Tag 時沒有段可記錄)。已 `term` 的段再收到的 Completion 直接丟棄，不再設任何位元 | 規格未逐項指定記錄碼 |
| RD-8 | 10.2：`OB_RD_CTO` 與 `TL_CPL_TIMEOUT` 同時設定 | `OB_RD_CTO` 在每個 `cto_valid` 都設定 (即使該段已因其他原因 `term`)，所以兩個位元永遠一起出現 | 符合 10.2 bit 20 的說明 |
| RD-9 | 10.1：`OB_ERR_*` 記錄第一個錯誤 | `ob_rd` 同一拍有多個來源時的優先序：link abort > not ready (`rs_reject`) > Completion 錯誤 > CTO > AR 接受時的檢查。link abort 記錄最舊的被終止段；讀取段的 `OB_ERR_ADDR` 是該段起點的 AXI 位址 (第一段為 `ARADDR`，其餘段為 DW 對齊的起點) | 同一拍的錯誤沒有先後，選一個固定的規則 |
| RD-10 | 6.6：Byte Count / Lower Address 檢查 | 一個 TLP 的去留在 `cpl_sop` 那一拍決定，以一個 flop 套用到同一 TLP 的其餘拍 (不依賴 `cpl_eop`)。poisoned 但檢查不符的 TLP 依「不符」處理 (不寫入) | TLP 的 beat 連續 (6.6)；link down 截斷的 TLP 之後一定從新的 `cpl_sop` 開始 |
| RD-11 | 3.7 / 6.1：AR 接受 | AR 佇列 `OB_AR_DEPTH` (`pcie_tl_fifo`)；`ARREADY` 為 flop = 下一拍佇列仍有空位，reset 期間為 0 | 所有 S_AXI 輸出由 flop 驅動 |
| RD-12 | 10.1：`STATUS.OB_IDLE` | 一個已 `term` 但 Tag 尚未被 TL 釋放的段仍算「進行中」：`OB_IDLE` 要等 `cpl_last` / `cto_valid` / link down。`OB_IDLE` 也**不**涵蓋已回 B (D-11 early B)、但 MWr 仍排在 TL 內的寫入：軟體不能把 `OB_IDLE = 1` 解讀為「寫入都已上 link」 | 該 MRd 在 TL 裡確實還沒結束；TL 內部的佇列 bridge 看不到 (D-02) |
| RD-13 | 9.1 / 9.2：link down 設 `OB_RD_LINK_ABORT`，link 仍 down 時的新段設 `OB_RD_NOT_READY` | `ev_not_ready = rs_reject && !ld_edge`：`link_up` 下降緣那一拍的 `rs_reject` 不設 `OB_RD_NOT_READY`，也不寫 `OB_ERR_*` (該拍記錄的是 link abort)。原本同一個段會依 `ob_arb` 當拍是否正好提出 MRd 而得到 `INT_STATUS = 0x843` 或 `0x803` | RTL review 發現 3。狀態位元不應取決於內部仲裁時序；回歸：`tb_axi_smoke` Test 19(b) (舊 RTL 得到 `0x843`，失敗) 與 UVM outbound scoreboard 的精確 INT 位元預測 (TB-37) |
| RD-14 | 6.6 / RD-7：已完成的段 (`rcv == len`) 再收到的資料只設 `OB_RD_CPL_ERR`、不寫 `OB_ERR_*` | `c_sts_term` / `c_bcla_term` 另加 `c_rcv < c_len` 條件；已完成而未 `term` 的段收到一個新的 TLP (status 錯或 BC/LA 不符) 時改走 `c_late`：只設 `OB_RD_CPL_ERR` (`ev_cpl_err`)，不 `term`、不寫 `OB_ERR_*` | RTL review 發現 5 (第 1 點)。與 RD-7 的文字一致；經由 TL 應該到不了 (通過檢查而完成該段的 TLP 必定是 `cpl_last`)，所以沒有新增測試，只以 smoke / UVM 全部回歸確認沒有行為改變 |

### C.5 Inbound 路徑 (`pcie_axi_ib`)

| # | 規格 | 實作 | 理由 |
|---|---|---|---|
| IB-a | 7.3：`tgt_wr_be == 0` 直接丟棄；`IB_EN = 0` 丟棄並設 `IB_DISABLED` | `IB_EN = 0` 時的每一個 `tgt_wr` / `tgt_rd` 握手都設 `IB_DISABLED`，包含 `be == 0` 的寫入 | 規格兩條同時成立時沒有定義；「關閉時有存取」對軟體才是有用的資訊 |
| IB-b | 3.5：`m_axi_axprot` / `m_axi_axcache` = `IB_AXI_ATTR` | 在 `tgt_*` 握手那一拍和位址一起鎖存到 AW / AR 暫存級 | AXI 要求 `VALID` 期間 payload 不變；軟體可能在交易等待 `READY` 時改 `IB_AXI_ATTR` |
| IB-c | 11.1：回傳來源佇列用 `pcie_tl_fifo`，1 bit | 自己的暫存器環 (`IB_RD_MAX` 項)，每項 `{SYN, M_AXI 位址}`。`m_axi_rready` 是 flop，由「下一拍的佇列頭」計算 (佇列空時為 1) | `pcie_tl_fifo` 看不到下一個項目，無法讓 `rready` 由 flop 驅動；位址供 `IB_ERR_ADDR` 使用 |
| IB-d | 7.5：`IB_ERR_ADDR` 記錄出錯的 M_AXI 位址 | 寫入另有一個位址 FIFO (深度 = 不小於 `max(2, IB_WR_MAX)` 的 2 的次方)，B 依 AW 順序回來時取出 | B 不帶位址 |
| IB-e | 10.1：`CNT_IB_WR` / `CNT_IB_RD` = M_AXI 交易數 | 在 AW / AR 握手時計數 | 規格未指定計數點 |
| IB-f | 7.3 / 7.4：`tgt_wr_ready = (wr_out < IB_WR_MAX) && AW/W 暫存為空`、`tgt_rd_ready = rd_armed && (wr_ahead == 0) && (rd_out < IB_RD_MAX) && AR 暫存為空`；11.3：inbound 讀最高 1 DW / cycle、寫在 `IB_WR_MAX` 大時接近 1 DW / cycle | 「暫存為空」改為「暫存為空，或當拍正在握手而清空」：`tgt_wr_ready = wr_drop \|\| ((wr_out < IB_WR_MAX) && (!aw_v \|\| m_axi_awready) && (!w_v \|\| m_axi_wready))`、`tgt_rd_ready = rd_armed && (wr_ahead == 0) && (rd_out < IB_RD_MAX) && (!ar_v \|\| m_axi_arready)`；暫存級在清空的同一拍重新載入 (既有的「載入優先於清除」寫法)。M_AXI 的輸出仍全部由 flop 驅動，多出的只是 `m_axi_*ready → tgt_*_ready` 的內部組合路徑。每個 chunk 的 `tgt_rd_valid` 上升那一拍仍是 `tgt_rd_ready = 0` (`rd_armed` 下一拍才成立)；`IB_EN = 0` 的讀取同樣適用 | RTL review 發現 2：照虛擬碼實作時最快只有 2 cycle / DW，達不到 11.3。修正後 (slave 永遠 ready、32 DW)：讀 1.00 cycle / DW；寫在 `IB_WR_MAX = 4` 時 1.00、預設 `IB_WR_MAX = 1` 時 3.00 (每 DW 一次 AW→B 來回，11.3 的「順序優先」)。修正前分別是 2.00 / 2.00 / 3.00。回歸：`tb_axi_smoke` Test 19(a) 與 `smoke_wr4` |
| IB-g | 7.5：記錄第一筆錯誤 | 同一拍 B 錯誤與 R 錯誤：記錄寫入 | 同 R-3 |
| IB-h | (未規定) M_AXI slave 送出沒有對應 AW 的 B | `b_fire = m_axi_bvalid && m_axi_bready && (wr_out != 0)`：`wr_out = 0` 時的 B 照樣握手 (`bready` 恆為 1) 但忽略，不遞減 `wr_out`、不 pop 位址 FIFO、不動 `wr_ahead`、不設 `IB_WR_ERR` | RTL review 發現 1：原本 `wr_out` 會從 0 下溢成最大值，`tgt_wr_ready` 永遠為 0，下一個 Host MWr 讓 TL RX parser 停在 `S_MWR`，之後所有 TLP (含 outbound 讀取的 Completion) 都被擋住，link down 也救不回來 (9.2 不清 `wr_out`)。這是 slave 的違規 (或只 reset bridge 而 interconnect 沒有 reset 時遲到的 B)，但不應讓整個 RX 死結。回歸：`tb_axi_smoke` Test 19(c) (舊 RTL：SVA `a_wr_out_max` 失敗；關閉 SVA 時 inbound 寫入卡住、outbound 讀取逾時) |
| IB-i | (未規定) M_AXI slave 送出沒有對應 AR 的 R | 新增計數器 `ar_pend` (AR 已握手、R 尚未收到的筆數)；`r_fire = m_axi_rvalid && m_axi_rready && (ar_pend != 0)`，只有 `r_fire` 會 pop 回傳來源佇列、送出 `tgt_rdata`、設 `IB_RD_ERR`。`ar_pend = 0` 時的 R 握手後忽略 | RTL review 發現 1 的「相關、未修」部分：原本真實讀取的 AR 還在等 `ARREADY` 時，一個多餘的 R 會被當成該讀取的資料回給 Host，真正的 R 之後被丟掉。回歸：`tb_axi_smoke` Test 19(d) (舊 RTL 回傳 `DEADBEEF`，失敗) |

### C.6 Bind checker (`tb/axi/sva`)

| # | 規格 | 實作 | 理由 |
|---|---|---|---|
| S-1 | 12.5 / 13.2：`pcie_axi_int_chk.sv` bind 到 `pcie_axi_ib` / `pcie_tl_axi_top` | 檔案內三個 checker 模組，各自 bind 到用到內部訊號的子模組：`pcie_axi_ib_chk` → `pcie_axi_ib` (IB-1、`wr_out` / `rd_out` 上限、`tgt_wr_ready` 不依賴讀取 (`a_wr_ready_indep`：條件依 IB-f 改為「AW/W 暫存為空或當拍握手」，因此 checker 多接 `m_axi_awready` / `m_axi_wready`)、`SYN` 時 `rready = 0`、`tgt_rdata_valid` 時佇列非空)；`pcie_axi_ob_rd_chk` → `pcie_axi_ob_rd` (reorder buffer 佔用量、`cpl_ready`)；`pcie_axi_regs_chk` → `pcie_axi_regs` (`irq`、S-6)。`bind` 敘述寫在 TB 頂層 (目前是 `tb_axi_smoke`，之後的 `tb_axi_top` 照抄) | bind 進子模組只需要該模組自己的訊號名稱，不需要 `u_ib.xxx` 這類階層參照 |
| S-2 | 12.5：`pcie_axi_tl_chk` 的 MRd 長度上限 `32 << mrrs` (D-01) | `mrrs` 的 6、7 (保留) 視為 4096B；MPS 同樣規則 | 與 TL 的解碼方式一致 |
| S-3 | 12.5：「`link_up && cfg_bus_master_en` 持續成立時」`req_*` 保持到握手 | 寫成 `(req_valid && !req_ready && link_up && BME) \|=> (!(link_up && BME) \|\| (req_valid && $stable(...)))` | 下一拍 link / BME 掉下時允許撤回 (5.4 步驟 2) |
| S-4 | 12.5：`wd` beat 數、`tgt_rdata_valid` 累計數 | checker 內的小計數器 (`wd_rem`、`rd_cnt`) 加上 `\|->` | 12.5 / 12.9：計數型檢查不用複雜 sequence |
| S-5 | 12.8 第 1 點：沒有任何 SVA 失敗 | 新檔 `tb/axi/sva/pcie_axi_sva_pkg.sv` (`package pcie_axi_sva_pkg; int unsigned n_fail;`)；`axi4_if`、`apb_if`、`pcie_axi_tl_chk`、`pcie_axi_int_chk` 的每一個 `else` 都先 `n_fail++` 再 `$error`。UVM 基底測試在 `check_phase` (與 `pre_abort`) 讀 `n_fail`，非 0 就 `uvm_error("SVA_FAIL")`；`tb_axi_smoke` 結束時同樣檢查。`sim/tb_axi.f` 與 Verilator Makefile 的 SVA 清單加入這個檔案 (在 `axi4_if.sv` 之前) | TB review H3：VCS 的 `$error` 只印訊息、模擬繼續，測試仍會印出 `TEST PASSED`。兩個 Makefile 的 regress 也另外以 `[SVA]` / `Offending` / `Assertion failed` 判定失敗 |
| S-6 | 10.2 / R-2：`INT_STATUS` 同一拍設定與 W1C 時設定優先；W1C 受 `PSTRB` 遮罩 (R-7) | `pcie_axi_regs_chk` 多接 `int_set` / `int_clr`：`a_int_set_wins` (有設定的位元下一拍必為 1)、`a_int_w1c` (只被清除的位元下一拍必為 0)，並計數同拍設定與清除的次數 `n_set_clr` (經 `pcie_axi_tb_ctl_if.n_set_clr` 給 UVM)；AX-44 要求這個次數有增加 | TB review M2 (MUT 14)：TB-29 原本無法確認同拍的優先權 |

### C.7 UVM 環境 (`tb/axi/uvm`、`tb/axi/tb_axi_top.sv`)

| # | 規格 | 實作 | 理由 |
|---|---|---|---|
| TB-1 | 12.2：被動的 `pcie_req_if` / `pcie_tgt_if` 以階層參照接 `dut.u_tl` 的 port | 參照的是 `pcie_tl_axi_top` 內接到 `u_tl` port 的線 (`dut.req_valid`、`dut.tgt_rdata`…)，與 `u_tl` 的 port 是同一條線。其中 `drv_cb` 的 output (`req_valid/req_wr/req_addr/req_len/req_first_be/req_last_be/wd_*/cpl_ready`、`wr_ready/rd_ready/rdata_valid/rdata`)：Verilator 用 continuous assign，其他模擬器用 `initial begin dst = src; forever @(src) dst = src; end` (`` `AXI_TB_COPY `` 巨集；先複製一次再等變化，所以 time 0 之後不再變化的 `cpl_ready = 1` 也會複製到)；其餘訊號一律 continuous assign。`s_if` / `m_if` 上所有 DUT 輸出 (S_AXI 的 `AWREADY/WREADY/B*/ARREADY/R*`、M_AXI 的 `AW*/W*/BREADY/AR*/RREADY`) 也一樣：DUT port 先接到 `tb_axi_top` 的區域變數，再以 `` `AXI_TB_COPY `` 複製進 interface (`axi4_if` 的每個變數都是 `mst_cb` 或 `slv_cb` 的 output) | 既有的 req / tgt driver 雖然不會啟動，仍會被編譯，它們以 nonblocking 指定經由 virtual interface 寫這些變數。Verilator 不接受同一變數同時有 blocking 與 nonblocking 指定 (`BLKANDNBLK`，`always @(*)` 內寫 `<=` 也一樣)，但接受 continuous assign；IEEE 規定變數不能同時有 continuous 與 procedural driver，所以 VCS 走 procedural 的寫法 (多個 procedural driver 合法)。原本的 `always @(*)` 在 time 0 不執行，來源不再變化時 interface 會一直是 X (TB review H1)；`axi4_if` 原本直接接 DUT 輸出 port (TB review H2)。VCS 這一支沒有實際編譯過 (本機沒有 VCS)，只以 slang 檢查 |
| TB-2 | 12.3：AW / W 相對時序含「W 全部送完後再拖很多拍才給 AW」 | `W_LONG_FIRST`：W 先開始送，AW 在 `addr_delay + 20 + 8 × aw_w_gap` 拍之後才拉 `AWVALID`，**不等**全部 W 送完 | AXI 允許 slave 在看到 AW 之前讓 `WREADY = 0`；若 master 堅持「W 全部握手後才給 AW」，遇到這種 slave 會死結 (這是 master 的違規，不是 DUT 的錯)。本 DUT 的 W 暫存深度足夠時，長 burst 仍會出現 W 幾乎送完才給 AW 的情況 (`cg_aw_w` 量測) |
| TB-3 | 12.5：M_AXI 的「位址在 `IB_BASE` 的 BAR 範圍內」「`AxPROT` / `AxCACHE` 等於 `IB_AXI_ATTR`」列在 monitor | 放在 `pcie_axi_ib_scoreboard` (逐筆比對預期的 AW / AR 位址與屬性) | 需要暫存器鏡像與 `tgt_*` 的對應；monitor 只做與暫存器無關的結構檢查 (`len = 0`、`size = 2`、INCR、ID 0、DW 對齊、`WLAST = 1`) |
| TB-4 | 12.5：`axi4_if` 的 SVA 含「`WSTRB` 不超出合法 lane」 | 在 `axi4_monitor` (class) 檢查，與 `WLAST` 位置的檢查放在一起；同樣可由 `cfg.chk_master` 或 interface 的 `master_chk_en` 關閉，`AXI_ALLOW_ILLEGAL` 只關閉 interface 內的 SVA | 合法 lane 取決於該拍是 burst 的第幾拍，需要逐 burst 的狀態 (12.5 / 12.9：計數型檢查寫在 class) |
| TB-5 | 12.2：以衍生 class 處理既有 scoreboard 的 (b)–(e) | `pcie_axi_tl_scoreboard` 多一個 `axi_tx_imp`，`link_agt.mon.tx_ap` 接到它而不是 `tx_imp`：在呼叫既有的 `write_tx` 之前，把「被 inbound scoreboard 標記的 DW 的 `IB_ERR_RDATA`」加入該讀取預期項目的 `later` 清單 (既有的「新舊值都接受」機制) ((d))；被丟棄 / 回錯誤的寫入由 `ib_write_lost` 把 `shadow` 的該 DW 改回 slave 記憶體的值 ((c)、(e))；(b) 以 report catcher 把 `SB_APPCPL` 的長度錯誤降為 warning (`demote_cpl_len`)。`flush_link_down` 沿用既有的 | 既有的 `write_tx` / `write_cpl` / `flush_link_down` 都不是 virtual，衍生 class 無法覆寫，只能在它們前面加一層 |
| TB-6 | 12.3 (未規定) interface 的 ID 寬度 | `axi4_if` 的 ID 欄位固定 16 bit；`tb_axi_top` 只把低 `S_AXI_ID_W` / `M_AXI_ID_W` bit 接到 DUT，DUT 輸出的 ID 補 0 | UVM class 不需要參數化的 virtual interface (兩個模擬器的支援程度不同) |
| TB-7 | 6.4 / 12.4：MRRS 在 AR 接受時取樣 | 暫存器鏡像記下 CTRL 最後一次寫入的時間與寫入前的值 (`ctrl_now()`)：與 APB 寫入同一個 timestep 的 AXI 握手用舊值；TLP checker 的 MRd 上限取「目前與前一個 `CTRL.MRRS`」中較大者 | APB 寫入與 AXI 握手在同一個 clock edge 時，RTL 用的是寫入前的暫存器值；MRd 可能在 CTRL 改變之後才上 link |
| TB-8 | 12.7 (沒有列) | 新增兩個 smoke 等級的測試：`pcie_axi_wr_smoke_test` (5.6 的 WSTRB 樣式，`AWADDR = 0x8001_1E02`、60 拍、ID 5，加上 window 0 的 16 拍 FULL burst；寫完後直接比對 `host_mem`) 與 `pcie_axi_rd_smoke_test` (`CTRL.MRRS = 128B`、`0x8000_2040` 的 48 拍讀取 = 2 個 MRd，加上不對齊的 4 拍讀取與 1 byte 的 narrow 讀取；直接比對 `host_mem` 與預先寫入的值)。環境預設 MPS = 256B，所以 5.6 的段 A 是 40 DW 而不是 32 DW；逐項重現 5.6 的表格留給 AX-05 (MPS 128B) | 第一批測試先證明 outbound 寫 / 讀兩條路徑端到端可用；除了 scoreboard，vseq 本身也直接比對 Host 記憶體 |
| TB-9 | 12.7 AX-01 | `pcie_axi_reg_test` 在初始化 **之前** 檢查 reset 值、walking 1/0 (CTRL、INT_ENABLE、IB_BASE、IB_ERR_RDATA、IB_AXI_ATTR、window 1 的五個暫存器)、逐 byte `pstrb`、RO 寫入、`INT_STATUS` W1C (含 R-5 的 `LINK_UP`)、未定義 offset (`0x034/038/03C/060/0FC/114/180/200/FFC`) 讀 0、8 筆同時排隊的連續傳輸；初始化之後再讀回設定值。計數器只檢查 reset 值與 RO | 初始化前沒有流量，暫存器可以任意寫；計數器的遞增由之後的功能測試涵蓋 |
| TB-10 | 12.6 | `pcie_axi_coverage` 的 covergroup 都已定義並接上；`report_phase` 印出 18 個 covergroup 的 `get_inst_coverage()`。尚未完成的 12.6 項目與 coverage 收斂見 TB-39 | coverage closure 需要 VCS (Verilator 的 covergroup 支援有限)，本機沒有 |
| TB-11 | 13.3：`sim/Makefile.axi` (VCS) | `comp` (→ `simv_axi`、`-top tb_axi_top`、`-Mdir=csrc_axi`、`cov_axi.vdb`、`comp_axi.log`)、`run`、`regress` (`SEEDS`)、`cov` (`urgReport_axi`)、`verdi` (`pcie_axi.rc` → `verdi_axi_signals.rc`)、`clean`；`WAVES` / `COV` 的處理與每個 test / seed 一個 fsdb 同既有 `Makefile` (`simv_axi_opts.mk`)。Code coverage 以 `cm_axi.cfg` 限定在 `tb_axi_top.dut`、排除 `u_tl` (12.8 第 4 點：範圍 `rtl/axi/`)；`cm_axi.cfg` 是原始檔，Makefile 不再自動產生，`clean` 也不再刪除它。`SEEDS ?= 1 2 3 4 5` (12.8)；`regress` 的 log 中有 `Offending` 或 `[SVA]` 時記為 FAILED (S-5)。`PARAMS=` 可傳 `-pvalue+` | 所有輸出檔名與既有 VCS flow 不同，兩個 flow 可在同一個 `sim/` 並存。本機沒有 VCS，這個 Makefile 沒有實際執行過 |
| TB-12 | (未規定) | `tb_axi_top` 的 `` `define AXI_TB_MUTATE `` 會把 S_AXI 的一個 W 資料 bit 與一個 R 資料 bit 反相，用來確認 scoreboard 真的會報錯 (wr / rd / smoke 測試都必須 FAIL) | Checker 自我檢查；預設不定義 |
| TB-13 | 12.2：`pcie_axi_host_seq` | 目前只有 helper：`get_mrd` (途中的 MWr 依序寫入 `host_mem`)、`apply_mwr`、`cpl_chunks` (指定每包 DW 數，Byte Count / Lower Address 依 6.6，可指定其中一包 poisoned)、`cpl_status` (無資料、非 SC)。AX-11 / AX-35 / AX-41 的 director 還沒寫 | 第一批測試只用 `pcie_rc_responder_seq` |
| TB-14 | 12.7：基底測試 | `pcie_axi_base_test extends uvm_test` (不是 `pcie_tl_base_test`，因為 env 型別不同)，factory override 與 banner / watchdog / `pre_abort` 與既有基底測試相同；掛上既有的 `pcie_adv_fc_checker`，沒有掛 `pcie_adv_coverage`。基底 vseq 的流程：列舉 → `pcie_rc_responder_seq` → `pre_init()` → 10.4 初始化 → `scenario()` → `settle` (TL / outbound / inbound scoreboard、兩個 driver 與 monitor 都閒置 `settle_quiet` 拍) → 結束檢查 (12.8 第 2 點：`STATUS.OB_IDLE = IB_IDLE = 1`、`INT_STATUS` 與預期集合相同、Host 記憶體與 BAR 記憶體比對) | 12.8 的通過標準在每個測試結束時自動執行 |

### C.8 12.7 測試清單的實作 (AX-03 .. AX-55) 與 TB 第二批

測試以 `` `PCIE_AXI_TEST `` 巨集 (一個 test class 對應一個 vseq) 定義在 `tb/axi/uvm/test/pcie_axi_tests.sv`；vseq 在 `seq/pcie_axi_dir_vseqs.sv` (AX-03..21)、`seq/pcie_axi_err_vseqs.sv` (AX-30..49)、`seq/pcie_axi_rand_vseqs.sv` (AX-50..55)。兩個 Makefile 的 `TESTS` 列出全部 49 個測試。TB-10 (coverage 收斂) 仍未完成；TB-13 已由 TB-17 取代。

| # | 規格 | 實作 | 理由 |
|---|---|---|---|
| TB-15 | 12.7 AX-32 / AX-49：定義 `AXI_ALLOW_ILLEGAL` 另外編譯 | 不另外編譯：測試在執行期把 `axi4_if.master_chk_en` 設 0 (關閉 interface 內 master 合法性 SVA)、`s_cfg.chk_master = 0` (關閉 monitor 的 `WLAST` / `WSTRB` 檢查)，違規的 burst 送完後再打開 | 同一個 binary 跑全部測試 (Verilator 每次編譯約 3 分鐘)；只有違規的那幾筆不檢查，其餘時間 checker 照常有效。`AXI_ALLOW_ILLEGAL` 仍可用 |
| TB-16 | 12.2 (a)：link down 時呼叫 `flush_link_down` | `pcie_axi_tl_scoreboard` 自己觀察 `link_up` 下降緣，兩拍後呼叫既有的 `flush_link_down`；requester 的請求流改接 `axi_req_imp`：header 在最近一次 link-down 之前握手的 MWr (TL 已清掉，但 monitor 在 `wd_last` 才發佈) 不交給既有的 `write_req` | Bridge 在 link down 後仍會把已握手 header 的 payload 送完 (9.2)，monitor 因此在 link down 之後才發佈這筆 MWr；既有 scoreboard 會把它當成「待送出的寫入」而一直等 |
| TB-17 | 12.2 / 12.7 AX-11 / AX-35 / AX-41：`pcie_axi_host_seq` 是逐包控制的 director | 兩種模式：自動 (類似 `pcie_rc_responder_seq`：RCB 切割、延遲、`drop/partial/late` 的百分比與 `*_next`、`poison_next`、`ep_pct`、依 MRd 位址的 status 視窗 `add_status_window` 回 UR / CA / CRS / 保留 status) 與手動 (`get_mrd` 取得 bridge 的 MRd，`cpl_chunks` / `cpl_status` / `cpl_raw` 逐包產生 Completion)；手動 / 自動可在測試中切換 (`manual`)。AX-35 用 status 視窗 (自動模式) 而不是手動模式 | Status 視窗讓一個多段 burst 只有某一段收到 CA / CRS / 保留 status，與 AX-34 的 UR 視窗用法相同 |
| TB-18 | (未規定) Host 模型與 link down | `pcie_axi_host_seq` 在 `pcie_adv_link_driver.n_bounce` 改變時忘掉所有尚未回完的讀取；已交給 link driver、還在等 link / credit 的 Completion 把 Tag 的 bit 7:5 改成 `111`，使 TL 把它當成 Unexpected 丟棄 (TL scoreboard 從 link 上的 TLP 預測這件事，`TL_UNEXP_CPL` 也因此設定) | 既有的 link driver 會把 link down 期間排隊的 TLP 在 link 恢復後送出；TL 在 link down 後 Tag 從 0 重新配置，舊的 Completion 可能剛好對上新的讀取 (link_flap 測試 seed 8 實際發生：位元組數與資料錯位)。真實的 link 會丟掉這些 TLP |
| TB-19 | (未規定) 既有 requester monitor 與被截斷的 Completion | `pcie_axi_tl_scoreboard` 記錄 link-down (或 reset) 當下是否有 Completion 只收到 `cpl_sop` 而沒有 `cpl_eop`；有的話啟動一次 report catcher，把既有 monitor 下一次的 `REQ_MON "completion SOP before EOP"` 降為 info (`REQ_MON_CUT_CPL`)，次數印在 report | 架構書 9.3：link down 時 `cpl_*` 被截斷、沒有 `cpl_eop`，是合法行為；既有的 monitor 不在 link down 時清除它的暫存 (不能修改既有檔案) |
| TB-20 | (未規定) outbound scoreboard 與 link down | link-down 下降緣後 4 拍，把「AW 在下降緣之前、還沒在 link 上出現」的預期 MWr 段全部改為 `EITHER` (`flush_dead_segs`)；`check_host_mem` 之前也先處理尾端被清掉的段。`BRESP`：AW 之後、最後一個 W 之前 link 曾掉下 → 必須 `SLVERR`；最後一個 W 之後才掉下 → `OKAY` 或 `SLVERR` | 9.1：B 已回 `OKAY` 之後 MWr 被 TL 清掉是偵測不到的窗口，這些 DW 可能保持舊值。原本只有在下一個 MWr 出現時才處理，最後一筆寫入被清掉時 (link_flap seed 9) 結尾的記憶體比對會誤報；B 在 bridge 內部產生的時間點 TB 看不到 |
| TB-21 | 12.2 (c) / (e)：被丟棄的 inbound 寫入 | `ib_write_lost` 之後該 DW 為 relaxed (讀取接受任何值)，只有在「完整寫入落地、且其值等於 shadow」時才恢復精確比對 (`ib_write_landed(off, full, data)`) | AX-45：較早被接受的寫入在 M_AXI 上比較晚落地、較晚的寫入因 `IB_EN = 0` 被丟棄時，原本會在較早的寫入落地時就恢復精確比對，而 shadow 持有的是丟棄當時 slave 記憶體的舊值 |
| TB-22 | 12.7 AX-48：「雙向流量進行中拉 `rst_n`」 | 新的 `pcie_axi_tb_ctl_if` (`tb/axi/if`，加入 `sim/tb_axi.f`)：`rst_n = por_n & rst_req_n`。測試先以 `link_bounce` 讓 link 掉下 (300 拍)，等 requester port 連續 16 拍沒有 `req_valid / wd_valid / cpl_valid` 後拉 `rst_req_n` 20 拍；reset 時 vseq 呼叫 `ob_sb.reset()`、`ib_sb.reset()`、`tl_sb.axi_reset()`、`rm.reset()`，丟棄 link sequencer 中 RC 不等待的讀取留下的 Completion，link 恢復後重新列舉、依 10.4 初始化，再跑一輪流量。S_AXI master driver 在 reset 時中止所有進行中的 burst (`aborted`) | Link / RC 模型與既有的 monitor 都不模擬 reset：放在 link-down 期間，它們看到的是一般的 link down；既有 requester monitor 會把半個 MWr payload 帶過 reset (同 TB-19)。AXI 兩側仍是在 burst 進行中被 reset (每輪中止數個 burst)，`a_rst_valid` 確認 reset 期間與之後第一拍所有 VALID 為 0 |
| TB-23 | 12.7 AX-47：以 report catcher 計數 | `mrrs_expect = 1` 時 `pcie_axi_tl_chk.a_mrd_len_mrrs` 以 `disable iff` 關閉，改由同一個 checker 裡的 `always` 區塊用相同條件與 `$sampled` 值累加 `n_mrrs_viol` (若在 assertion 的 action block 裡計數，VCS 仍會對每次失敗印出自己的 `Offending` 報告，regress 會判成 SVA 失敗)。兩者經 `pcie_axi_tb_ctl_if` 由 `tb_axi_top` 以階層參照連到 bind 的 checker。測試同時在 `req_if` 上計算「`req_valid` 且為超過 Host MRRS 的 MRd」的拍數，要求 SVA 失敗次數等於這個拍數、TLP checker 被 catcher 攔下的次數等於這種 MRd 的個數 | SVA 每拍評估，`req_valid` 等待 `req_ready` 的每一拍都算一次失敗；Verilator 的 `$error` 會停止模擬，無法事後計數 |
| TB-24 | 12.7 AX-15：B 握手後第 0、1、N 拍讀取 | 讀取在 `axi_issue` 回報 B 完成後的 0、1、2、5、10、40 拍發出 (`addr_delay = 0`)；第 0 拍實際上是 driver 看到 B 的下一個時脈 | AR 不能與它依賴的 B 在同一拍由同一個 sequence 決定；O-3 的最嚴格情況 (B 之後 1 拍內的 AR) 已涵蓋 |
| TB-25 | 12.7 AX-38：「`cg_link` 列出的每個寫入狀態」 | 以時序製造四種狀態，各 6 次：W 還在收 (慢 W)、段在 bridge 內等 header 握手 (`hold_tx(1)` 擋住 link TX)、payload 送到一半 (監看 `req_if`)、B 之後；每次之後同一 page 再寫一筆並讀回比對 | `cg_link` 的取樣由 coverage 統計；測試保證每種狀態都被打到 |
| TB-26 | 12.7 AX-46 | 以 `hold_tx(1)` 擋住 link TX 後送 256 拍 (4 段 × 64 DW) 的寫入，在第 1 或第 2 段的 payload 送到 1/4~3/4 時讓 link 掉下 2~6 拍；檢查 `SLVERR`、`CNT_OB_MWR` 等於該段序號 + 1 (之後沒有 header)、`OB_ERR_INFO.CODE = 3` | TX 被擋住時 TL 的 P data FIFO 只容納兩個 MPS payload (`P_DATA_DEPTH = 2 × CPL_BUF_DEPTH`)，第 3 段的 payload 不會開始；`hold_tx` 讓 `bounce` 立即生效 (不必等 TLP 邊界) |
| TB-27 | 12.7 AX-40 | Link down 4000 拍期間的寫入 → B `SLVERR`、讀取 → 每拍 `SLVERR`，並確認回應時 link 仍為 down | 全 0 WSTRB 的寫入在 link down 時沒有段可送，`OKAY` 或 `SLVERR` 由「link 曾在 burst 期間掉下」決定，規格沒有定義，不列入 |
| TB-28 | 12.7 AX-41「少給資料」 | 以 Byte Count = 實際資料量 (8 DW 的 CplD 宣稱 BC = 32B，請求 16 DW) 製造：bridge 由 BC 不符判定 (6.6)，16 拍全部 `SLVERR` | 經過 TL 時，TL 以 Byte Count 判定 `cpl_last`；若 BC 與剩餘量相符而資料較少，TL 不會把它當最後一包而等到逾時。所以 bridge 的 `c_short` (資料不足但 `cpl_last`) 分支經由 TL 無法到達，code coverage 須列為排除項 |
| TB-29 | 12.7 AX-44：「設定與清除同拍」 | 60 筆背靠背的不支援讀取 (每筆設定 `OB_UNSUP`) 與 40 次 W1C 同時進行，統計 W1C 與 AR 握手同拍的次數 (log)；正確性由 `a_irq` (每拍 `irq == \|(INT_STATUS & INT_ENABLE)`)、`a_int_set_wins` / `a_int_w1c` (S-6) 與結束時的狀態保證，這段期間 `OB_UNSUP` 在預期模型中改為 may；測試要求 `ctl_if.n_set_clr` (同拍設定與清除的次數) 有增加 | 由 APB 時序對準 RTL 內部的設定脈衝需要階層參照；同拍時的優先權由 bind SVA 檢查 (S-6)，模型只要求最後一次 W1C 之後為 0 |
| TB-30 | 12.7 AX-44：每個事件 | 22 個位元逐一以實際事件觸發 (LINK_DOWN / UP：`link_bounce`；UR / CA / CRS：Host 的 status 視窗；POISON / CTO / LINK_ABORT：`poison_next` / `drop_next`；IB_*：slave 的 `err_next_*` 與 `IB_EN = 0`；TL_MALFORMED：RC 送超過 MPS 的 MWr；TL_UR：RC 讀 BAR0 外；TL_UNEXP_CPL：RC 對已完成的 Tag 送 CplD；TL_POISONED：poisoned MWr；OB_AXI_PROTO：`WLAST` 太早)，每個位元檢查：`INT_ENABLE = 0` 時 `irq = 0`、只開該位元時 `irq = 1`、只遮掉它時 `irq` 依其他位元、W1C 後清除 | — |
| TB-31 | 12.7 AX-54 | Host UR 視窗 (w2 的 `0x9000_1000..0x9000_1FFF`)、`ep_pct = 3`、`drop_pct = 2` (Completion Timeout 範圍 `0010` = 16384 拍，S_AXI 最多 4 個讀取 outstanding)、5% ATU miss、5% 不支援的 burst (FIXED / WRAP / 多拍 narrow) | 逾時較短時，正常但排隊較久的讀取也會逾時，遲到的 Completion 可能在隔離期之後才到而對上重新配置的 Tag (錯誤注入以外的假錯誤) |
| TB-32 | 12.7 AX-52 / AX-55 | AX-52：`pcie_rc_mem_rand_seq` (300 筆) 與 outbound 隨機流量、RC 的 Cfg 讀取同時；AX-55：RC 側改用不等待 Completion 的背景流量 (`pcie_axi_rc_bg_seq`)，link down 長 (200~2000 拍) 短 (2~40 拍) 隨機 | 會等待 Completion 的 RC 讀取在 link down 時永遠等不到 (TL 清掉 NP 而不回應)，會卡住 sequence |
| TB-33 | 12.7 AX-53 (configure) | `init_ph = 4`、`init_pd = 32` (兩個 256B MWr)、`init_nph = 2`、`init_npd = 2`、`tx_ready_pct = 20`、credit 回收 20~100 拍、Host Completion 延遲 50~300 拍；檢查 `req_ready` 與 S_AXI `AWREADY` / `ARREADY` 確實出現 back-pressure | — |
| TB-34 | 12.8：每個測試 seed 1..5、VCS 與 Verilator | 只在 Verilator 5.055 + uvm-core 2020.3.1 跑。第一次實作時 49 個測試 × seed 1..15 全部通過；依兩份 review 修正 RTL / TB 之後重跑 49 個測試 × seed 1..5 (12.8)。VCS 只做 slang 語意檢查，沒有實際編譯 | 本機沒有 VCS |
| TB-35 | 15：`sim/pcie_axi.rc` 的群組 | 依資料流排序：S_AXI AW/W/B → outbound 寫入內部 (`seg_cnt`、`inflight`、`kill_cnt`) → `req + wd` (含 `u_tl.u_requester.p_pending / p_valid`) → link TX (含 `u_tl.u_tx.sel_np / cpl_p_ahead`) → link RX → `cpl / cto` (含 `u_ob_rd.exp_bc / exp_la / rb_used`、`u_tl.u_requester.rsv_total`) → S_AXI AR/R → inbound (`tgt_*`、`u_ib.wr_out / wr_ahead / rd_out / sq_head_syn`) → M_AXI → APB 與 `u_regs.int_status_q / int_enable_q` → TL 錯誤 / 設定 | 15 節逐項觀察的訊號都在同一個視窗內由上而下；沒有 VCS / Verdi，訊號路徑只對照 RTL 原始碼確認 |
| TB-36 | 12.4：讀取的錯誤拍位置依 Host 模型的設定**預測** | `pcie_axi_host_seq` 對每個收到的 MRd 發佈一筆命運記錄 (`pcie_axi_mrd_fate`：位址、長度、Tag、收到時間、`MF_OK / DROP / PARTIAL / LATE / STATUS / MANUAL`、status、已送出的 DW 數、每個 DW 是否 poisoned)，放在 `pcie_axi_cfg.mrd_fates`。outbound scoreboard 逐段 (依 AR 時取樣的 MRRS 切段) 以位址 / 長度與時間窗 (`[AR, 最後一拍 R]`，有 link down 時到下降緣為止) 找最舊、未用過的記錄，得到嚴格的 RRESP 樣式：`OK` 全 OKAY (poisoned 的 DW 為 SLVERR)、`DROP` 全 SLVERR、`PARTIAL` 已送出的 DW 為 OKAY 之後 SLVERR、`STATUS` 全部依 6.7 / D-10 (UR / 保留 → DECERR，CA / CRS → SLVERR)、`LATE` 可以在任何位置轉為 SLVERR (逾時與 Completion 的先後)。只有 `[AR, 最後一拍 R]` 期間出現過 link down 或 BME = 0 的讀取，才接受「OKAY 前綴後轉 SLVERR」的提早結束；手動模式的 MRd 由 directed 測試自己檢查。錯誤拍的 `RDATA` 必須為 0 (poisoned 的拍除外)。原本整個測試有效的 `allow_rd_err` / `allow_rd_decerr` 不再使用 (欄位保留，標為 obsolete) | TB review H4：原本只預測 Host UR 視窗與 AR 時的拒絕，其他錯誤只是「允許」，多出或少掉的 SLVERR 都不會被發現 (review 的 MUT 22 只被 `reset_test` 抓到) |
| TB-37 | 12.4：`INT_STATUS` 多出或少掉的位元都是錯誤 | TB-36 的每一段依預測的原因設定**必須**出現的位元 (UR / CA / CRS→`OB_RD_CPL_ERR` / poisoned→`OB_RD_POISON`)；DROP / PARTIAL / LATE 的 `OB_RD_CTO` 由 TL 的 `cto_valid` 事件預測 (RD-8)。只有 link down / BME = 0 期間的讀取才把 `NOT_READY` / `LINK_ABORT` / `CTO` 設為 may，手動模式把讀取 Completion 錯誤的五個位元設為 may | TB review M1：原本一個錯誤段會讓 7 個 OB_RD 位元都變成 may 直到下一次 W1C (MUT 8 存活)。RD-13 的修正也依賴這個預測 |
| TB-38 | 12.4 / 12.8 第 2 點：暫存器與狀態的比對 | (1) 計數器：`pcie_axi_reg_model` 的 predictor 由 monitor 事件推算 8 個計數器 (`cnt_exp`：S_AXI B、`req` 的 MWr / MRd header 握手、R 最後一拍、`cpl_sop`、M_AXI AW / AR、錯誤回應；`CNT_CLR` (CTRL bit 31 且 `PSTRB[3]`) 那一拍的值 = 當拍增量 (R-4)；reset 清 0)，每個測試結束時全部讀回比對。(2) `STATUS` 全欄位比對：completer ID、保留位元 0、`OB_IDLE = IB_IDLE = 1`、MPS、BME、Memory Enable、`LINK_UP`。(3) 忙碌時的 idle 位元：AX-37 (CTO) 在被丟棄的讀取還在等的時候要求 `OB_IDLE = 0`；AX-19 (inbound 讀，`r_lat = 300`) 在讀取進行中要求 `IB_IDLE = 0`。(4) AX-01 加上 `CTRL`、`INT_ENABLE`、`IB_AXI_ATTR`、window 1 的 ATU 暫存器的單一 byte `PSTRB` 寫入 / 讀回，以及 `PSTRB = 1110` 的 `INT_STATUS` W1C (`LINK_UP` 必須保留) | TB review M2 (MUT 3、4、6、14、15、20、26)。`OB_ERR_ADDR` / `IB_ERR_ADDR` 仍不在 reg model 中預測 (見 C.9) |
| TB-39 | 12.6 / 12.8 第 3 點：功能 coverage | 修正三個無法命中的取樣來源：M_AXI 的 `cg_aw_w` 由 M_AXI monitor 的寫入流取樣 (`m_wr_imp`，`wait_both` = slave 的 `aw_ready_mode == RDY_WAIT_BOTH`)；inbound `rd_out` 由 M_AXI AR / R 握手推算 (`cg_order.cp_both`)；`sample_ob_rd` 改傳 AR 時取樣的 MRRS 編碼 (`cp_mrrs.m_big`，AX-10 現在跑 MRRS 0..7)。新增 `cg_link_len` (link down 長度 1-3 / 4-40 / 41-1000 / >1000 拍)。`report_phase` 印出全部 18 個 covergroup 的 `get_inst_coverage()`。**未實作** (12.6 有列、目前沒有 coverpoint)：AW / AR 佇列滿的 back-pressure、後面的段先完成、reorder buffer 滿、BC / LA 錯誤的位置、錯誤種類 × 讀 / 寫、流量中更新 ATU、IB 讀 pipeline 深度、合成回應與 AXI 回應的順序；`cg_link` 只有 4 個寫入狀態 (12.6 列 7 個)。設定與清除同拍改由 S-6 的計數確認 | TB review M3。Coverage 收斂需要 VCS 的 covergroup 實作與 URG 報告，本機沒有 VCS；未實作的項目在 coverage closure 時補上 |
| TB-40 | 12.3 / 12.7：刺激的數值範圍 | 隨機流量的 AXI ID 取 `0 .. (1 << S_AXI_ID_W) − 1`；AX-12 把 window 3 改成 PCIe base `64'hFEDC_BA98_7654_0000` (並多一筆 `0xB000_FFC0` 的 16 拍寫讀)；AX-10 把 Host MRRS 設為 4096B (`set_host_mrrs(5)`) 後跑 `CTRL.MRRS = 0..7`；AX-31 加入「不支援且 ATU miss」的寫 (FIXED，`0x7000_0300`、ID `0xFF`) 與讀 (WRAP，`0x7000_0340`、ID `0xFE`)，依 5.2 的優先序必須 `SLVERR` 並設 `OB_UNSUP`；隨機測試有 15% 的 burst 落在 512B 的熱區 (`0x8001_0F00` 起、長度 ≤ 64 拍)，讓同一個 DW 的讀寫重疊 | TB review M4 (MUT 1、2、7、19、24) |
| TB-41 | 12.9 / 12.5 / 12.4 | (1) `axi4_item` / `apb_item` 的 constraint (`c_id`、`c_burst`、`c_size`、`c_4k`、`c_knobs`、`c_apb`) 與 `post_randomize` 刪除，欄位不再是 `rand`：整個 TB 的刺激都是程序式的 `$urandom` (12.9 允許)。(2) M_AXI monitor 的 AW / AR 結構檢查加上 `AxLOCK == 0`、`AxQOS == 0`。(3) outbound scoreboard 的參考切段器改用自己的 WSTRB 分類函式 (`ref_class`)，不再呼叫 RTL 的 `pcie_axi_pkg::strb_class` | TB review M5、M6 (MUT 9)、L1：沒有被 `randomize()` 用到的 constraint 在兩個模擬器上都沒有被驗證過；參考模型不應與 DUT 共用同一個函式 |
| TB-42 | 12.7 AX-41 / AX-15 | (1) AX-41 (`cpl_len`)：`pcie_axi_tl_scoreboard` 累計被 catcher 降級的 `SB_APPCPL` 長度錯誤次數 (`n_cpl_len_demoted()`)，directed 部分結束時要求剛好 3 次，然後 `demote_cpl_len(0)` 關閉。(2) AX-15 (`wr_then_rd`)：以 `hold_tx(1)` 擋住 link TX 後寫 1 筆，要求 B 回來時 `mwr_log` 裡還沒有這筆 MWr (D-11 early B)，放開後剛好出現 1 筆 MWr，再比對 Host 記憶體 | TB review L5、L6：catcher 原本一直開著且沒有比對次數；early B 原本無法觀察，晚回 B 的實作也會通過 |
| TB-43 | (RTL review 的回歸) | `tb_axi_smoke` 新增 Test 19：(a) inbound 吞吐量 (slave 永遠 ready、32 DW 的 MRd / MWr)：讀 ≤ 1.2 cycle / DW；寫在 `IB_WR_MAX ≥ 4` 時 ≤ 1.2、否則 ≤ 3.2 (`smoke_wr4` 以 `IB_WR_MAX = 4` 跑同一個測試)；(b) 在 `ob_arb` 提出 MRd 的那一拍讓 link 掉下 (最多重試 12 次，並確認真的打到這個情境)，要求只有 `OB_RD_LINK_ABORT`、沒有 `OB_RD_NOT_READY`；(c) inbound 閒置時 M_AXI slave 送 1 個多餘的 B，之後 inbound 寫與讀都要正常；(d) inbound 讀的 AR 被 slave 擋住時送 1 個多餘的 R (`DEADBEEF`)，Host 必須讀到正確資料。M_AXI slave 模型多了 `slv_fast`、`slv_ar_hold`、`inj_b`、`inj_r`。結束時另外要求 `pcie_axi_sva_pkg::n_fail == 0` | 修正前的 RTL：讀 2.00 cycle / DW、`INT_STATUS = 0x843`、多餘的 B 觸發 `a_wr_out_max` (關閉 SVA 時之後的讀取逾時)、多餘的 R 被當成資料回給 Host |
| TB-44 | 12.5：X 檢查；12.8：VCS | `axi4_if` / `apb_if` 的 `$isunknown` 檢查在 Verilator (2-state) 上恆為真；RTL 還沒有在 4-state 模擬器上跑過。`pcie_axi_ram` 的儲存陣列不 reset (T-3)，但只有已收到資料的拍會被讀出 (`nodata` / `term` 的拍輸出 0)，所以 R 通道不應出現 X；第一次 VCS 執行時需要特別注意 `rdata` / `prdata` | TB review L3。本機沒有 4-state 模擬器 |

### C.9 兩份 review (RTL、TB) 中未採用或只記錄的項目

| 項目 | 處理 | 理由 |
|---|---|---|
| RTL 發現 4：link 跳動後遲到的 Completion 對上新的 MRd (同 Tag、同 BC / LA) 而回 OKAY 與錯的資料 | 不修改 RTL，維持 6.6 的「已知限制」與 TB-18 | Tag 由 TL 擁有，TL 在 link down 後從 0 重新配置；bridge 只看得到 `cpl_tag` / BC / LA，無法分辨新舊 link 期間的 Completion。只能在 TL 或 Host 處理 (D-02 不能改 TL) |
| RTL 發現 5：`irq` 是 flop 的組合 AND / OR，不是 glitch-free | 不修改 | 11.3 只要求 AXI / APB 的輸出由 flop 驅動；`irq` 是位準訊號，來源全是 flop，與既有 `pcie_tl_top` 的中斷輸出相同。需要時由整合端同步 |
| RTL 發現 5：AW 接受後、送出前 Host 調小 MPS，可能送出超過 MPS 的 MWr | 不修改 | 5.3 規定 MPS 在 AW 接受時取樣；改 MPS 前須由軟體讓 bridge 靜止 (與 MRRS 相同) |
| RTL 發現 5：`STATUS.OB_IDLE` 不涵蓋仍在 TL 內的 MWr | 只記錄 (RD-12) | early B (D-11a) 的必然結果；TL 內部狀態 bridge 看不到 |
| TB L2：部分 bind SVA 重述 RTL 的運算式 (`a_irq`、`a_rbuf_occupancy`、`a_wr_out_max`、`a_rd_out_max`) | 保留，不計入功能 coverage | 它們仍能抓到對那一行的修改；功能由 scoreboard 與 directed 測試涵蓋 |
| TB L7：沒有發現 UVM 1.2 / Verilator 專屬 API 的問題 | 無須處理 | — |
| TB M2：`OB_ERR_ADDR` / `IB_ERR_ADDR` 的比對遮罩為 0 | 不在 reg model 中預測 | 「第一個錯誤」取決於同一拍多個來源的優先序 (R-3、RD-9) 與 W1C 時序；這兩個暫存器由 directed 錯誤測試逐案比對 (`ob_err_expect`、AX-42 / AX-43)，review 的 MUT 13 / 25 也被它們抓到 |
| TB M3：12.6 未實作的 coverpoint | 列在 TB-39 | 見 TB-39 |
| TB H2：`axi4_if` 變數同時有 continuous driver 與 clocking block output | 已依 review 修正 (TB-1)，但無法確認 VCS 原本是否真的會報錯 | 本機沒有 VCS；slang 不檢查這條規則。採取兩種模擬器都合法的寫法 |
