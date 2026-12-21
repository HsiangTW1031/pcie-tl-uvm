# PCIe AXI Bridge 學習指南 — Stage 2：AXI ↔ PCIe TLP

Stage 1 的指南帶你從波形看懂 PCIe [Transaction Layer](learning_guide.md#g-tl) (TL)。Stage 2 在同一顆 TL (`pcie_tl_top`，原封不動) 外面包了一層 [AXI](#g-axi4) bridge (`pcie_tl_axi_top`)，讓 [SoC](#g-soc-noc) 裡只會講 AXI 的 CPU、DMA 可以透過它發 PCIe 交易，[Host](learning_guide.md#g-rc) 對 [BAR0](learning_guide.md#g-bar) 的存取也會變成 SoC 上的 AXI 交易。這份指南沿用 Stage 1 的作法：每一課都從實際模擬抓出來的波形出發，逐欄位解碼，再對回 RTL。

這一級要你在波形上看懂的是 SoC 整合最常被問的幾件事：一個 AXI [burst](#g-burst) 變成幾個 [TLP](learning_guide.md#g-tlp)、AXI 位址怎麼變成 PCIe 位址、[AXI ID](#g-axi-id) 和 PCIe [Tag](learning_guide.md#g-tag) 是兩套獨立的編號、為什麼寫入的 B response 可以比 TLP 還早回來、PCIe 的錯誤怎麼變成 AXI 的 [`SLVERR`](#g-resp) / `DECERR`。

## 怎麼使用

1. **先讀完 Stage 1 的 L1–L5** ([learning_guide.md](learning_guide.md))。這一級假設你已經會解 TLP [header](learning_guide.md#g-header) ([Fmt/Type](learning_guide.md#g-fmt-type)、[Length](learning_guide.md#g-length)、[BE](learning_guide.md#g-be)、[Requester ID](learning_guide.md#g-bdf)、Tag)、懂 [MPS](learning_guide.md#g-mps) / [RCB](learning_guide.md#g-rcb) / [Byte Count](learning_guide.md#g-byte-count) / [Lower Address](learning_guide.md#g-lower-address)、懂 Tag 與 completion 的配對、懂 [flow control](learning_guide.md#g-credit) credit。L6 (錯誤) 和 L7 ([Completion Timeout](learning_guide.md#g-cto)) 可以等讀到 A6 再回頭看。各課用到 Stage 1 的觀念時，會直接連回那一課。
2. **編譯一次有波形的版本** (之後每課只要 `run` 和 `verdi`)。Stage 2 有自己的 Makefile，所有指令都要加 `-f Makefile.axi`，輸出檔名 (`simv_axi`、`csrc_axi`、`pcie_axi_*.log`、`pcie_axi_*.fsdb`) 和 Stage 1 的不衝突，兩套可以放在同一個 `sim/` 裡：

   ```tcsh
   cd sim
   make -f Makefile.axi comp WAVES=1 COV=0
   make -f Makefile.axi run   TEST=pcie_axi_reg_test SEED=1 VERB=UVM_MEDIUM
   make -f Makefile.axi verdi TEST=pcie_axi_reg_test SEED=1
   ```

   `run` 會產生 `<test>_<seed>.log` 與 `<test>_<seed>.fsdb`。`verdi` 會把 `sim/pcie_axi.rc` 裡的 fsdb 路徑填好 (產生 `verdi_axi_signals.rc`) 再開 Verdi，13 個訊號群組自動載入。注意 `make -f Makefile.axi clean` 會刪掉所有 `pcie_axi_*.log` 和 `pcie_axi_*.fsdb`。
3. **VERB 的選擇**：`VERB=UVM_MEDIUM` 會印出 link 上每一個 TLP 的摘要 (`LINK_MON`)，這是在波形上找時間點的主要依據。想看每一筆 [APB](#g-apb) 存取要用 `VERB=UVM_HIGH` (`APB_MON` 是 UVM_HIGH 訊息)，log 會變大很多。
4. 每一課開頭的「跑法」給出該課的 test 與 grep 指令，「先開哪些 Verdi 群組」用的是 `pcie_axi.rc` 裡的群組名稱。先自己在波形上做「練習」，再展開「答案」對照。
5. **專有名詞**：每一課 (以及這份指南開頭的說明) 裡，每個專有名詞第一次出現的地方都連到[名詞速查](#名詞速查)，PCIe 的名詞則連到 Stage 1 指南的名詞速查。看完定義按瀏覽器的上一頁 (Back) 鍵，就回到原來讀的位置。

**這份指南怎麼做出來的**：課文裡的時間、位址、資料，全部來自 Verilator 5.055 (uvm-core 2020.3.1) 用 seed 1 跑出來的 VCD，逐拍取值。在 VCS 上，即使同樣是 `SEED=1`，亂數序列也不一樣，所以以下這些會不同：時間點、隨機資料 (例如 `WDATA`)、隨機的 AXI 屬性 ([`AWCACHE`](#g-cache-prot)、`AWPROT`)、TB 隨機插入的空拍 (`tx_ready`、APB 傳輸之間的 IDLE)、隨機 test 的位址與長度。以下這些由 sequence 固定，VCS 上也一樣：[列舉](learning_guide.md#g-enumeration)的結果 (Bus 1 Dev 0、BAR0 = `F000_0000`、MPS = 256B)、APB 初始化寫的每一個值 ([ATU](#g-atu) 視窗、[`IB_BASE`](#g-ib-base)、[`CTRL.MRRS`](#g-ctrl-mrrs))、directed test 的 AXI 位址 / 長度 / [WSTRB](#g-wstrb) / ID，以及由它們推出來的 TLP 結構 (位址、Length、BE、順序、response)。

**用事件找時間，不要用時間找事件**：因為時間點一定不同，請用下面的方法在你自己的波形上找到同一個事件：

- **log 找大概的時間**：`LINK_MON` 那一行的時間是該 TLP **最後一拍 ([eop](learning_guide.md#g-sop-eop))** 的時間；`AXI_INIT` 那一行是 APB 初始化最後一筆寫入完成的時間；`APB_MON` (UVM_HIGH) 是 APB [access phase](#g-apb-phase) 完成的那一拍。Verilator 的 log 時間單位是 ps (`@ 1322000` = 1322 ns)。VCS 的 log 時間單位取決於 UVM package 編譯時的 timescale，請先拿一筆交易和 Verdi 的時間軸對照一次。
- **nWave 用值搜尋**：選一個訊號 (例如 `paddr`、`awaddr`、`tx_data`)，用 nWave 的搜尋 (By Value) 找課文給的值 (例如 `12c`、`80011e02`、`60000028`)，再確認同一拍的[握手](#g-handshake)成立：APB 是 `psel && penable` (本 bridge 的 `pready` 恆為 1)，AXI 是 `xVALID && xREADY`，link 是 `tx_valid && tx_ready` 且 `tx_sop=1`。
- **先找握手，再看資料**：AXI 和 APB 的資料只在握手那一拍有意義。課文的每一個列表都註明是在哪個握手條件下取值。

**怎麼讀課文的列表** (和 Stage 1 相同)：每一行的時間是一個 `clk` 上升緣 (週期 4 ns)，值是「這個 edge 之前」的值，也就是 flop 在這個 edge 看到的值。

- DUT 內部的 flop 在 `t` 那一行才出現新值，代表它在 `t - 4 ns` 那個 edge 被寫入；nWave 上的跳變在 `t - 4 ns`。
- TB driver 驅動的訊號 (APB 的 `psel/penable/paddr/pwdata`、[S_AXI](#g-s-axi-m-axi) 的 `awvalid/awaddr/wdata`、link 的 `rx_*`) 經過 clocking block 的 `output #1`，在 edge 之後 1 ns 才變。所以列表 `t` 那一行的值，在 nWave 上從 `t - 3 ns` 維持到 `t + 1 ns`，游標放在 `t` 就是列表的值。

## 課程順序

| 課 | 主題 | Test | 學到什麼 |
|---|---|---|---|
| [A1](#a1-暫存器apb-與-atu-初始化) | 暫存器、APB 與 ATU 初始化 | `pcie_axi_reg_test`、`pcie_axi_wr_smoke_test` (初始化段)、`pcie_axi_atu_test` (練習) | APB setup / access phase、暫存器表、[W1C](#g-w1c)、ATU 視窗與位址轉換、[STATUS](#g-status) 看 TL 的 `cfg_*`、為什麼要 `CTRL.MRRS` |
| [A2](#a2-outbound-寫入-aww---mwr-wstrb-切段-mps-early-b) | [Outbound](#g-outbound-inbound) 寫入 ([AW](#g-axi-channels)/W -> [MWr](learning_guide.md#g-mwr), WSTRB [切段](#g-segment), MPS, [Early B](#g-early-b)) | `pcie_axi_wr_smoke_test`、`pcie_axi_wr_strb_test`、`pcie_axi_wr_mps128_test` | AW/W 握手、WSTRB 分類與切段、依 MPS 切 MWr、First/Last BE、Early B |
| [A3](#a3-outbound-讀取-ar---mrd-mrrs-cpld-組回-依-ar-順序回-r) | Outbound 讀取 (AR -> [MRd](learning_guide.md#g-mrd), [MRRS](learning_guide.md#g-mrrs), [CplD](learning_guide.md#g-cpl) 組回, 依 AR 順序回 R) | `pcie_axi_rd_smoke_test`、`pcie_axi_rd_split_test`、`pcie_axi_rd_multi_id_test` | 依 MRRS 切 MRd、AXI ID 與 Tag、[reorder buffer](#g-reorder-buffer)、Byte Count / Lower Address 檢查、R 依 AR 順序 |
| [A4](#a4-inbound-host-存取-bar0---m_axi) | Inbound (Host 存取 BAR0 -> M_AXI) | `pcie_axi_ib_wr_test`、`pcie_axi_ib_rd_test`、`pcie_axi_ib_order_test` | [`tgt_*`](#g-tl-if) → 單拍 AXI、`IB_BASE` 轉換、`IB_AXI_ATTR`、讀取等較早的寫入收到 B ([IB-1](#g-ib-1)) |
| [A5](#a5-ordering-與-flush-read) | [Ordering](learning_guide.md#g-ordering) 與 [flush read](#g-flush-read) | `pcie_axi_smoke_test`、`pcie_axi_wr_then_rd_test`、`pcie_axi_fc_stress_test` | [Posted](learning_guide.md#g-posted) / [Non-Posted](learning_guide.md#g-non-posted) 的 ordering 規則、為什麼 Early B 之後要用讀取確認寫入到達 (flush read)、TL 的 `p_pending` 與 `sel_np` |
| [A6](#a6-錯誤回報-decerr--slverr-int_status-irq) | 錯誤回報 (DECERR / SLVERR, [INT_STATUS](#g-int-status-irq), irq) | `pcie_axi_atu_miss_test`、`pcie_axi_unsup_test`、`pcie_axi_rd_ur_test`、`pcie_axi_rd_poison_test`、`pcie_axi_rd_cto_test`、`pcie_axi_irq_test` | 每一種錯誤對應的 AXI response、狀態位元與 interrupt |
| [A7](#a7-link-down-與-bus-master-enable) | [Link down](learning_guide.md#g-link-up) 與 [Bus Master Enable](learning_guide.md#g-command) | `pcie_axi_link_down_wr_test`、`pcie_axi_link_down_rd_test`、`pcie_axi_link_down_idle_test`、`pcie_axi_bme_test` | link 掉下或 BME=0 時 AXI 側不會卡死、[`link_fell`](#g-link-fell) |

建議照順序讀。A1 是基礎：之後每一課的 test 都先跑一遍 A1 的初始化。A2、A3 是兩條主要的資料路徑，A4 是反方向。A5 要先懂 A2 的 Early B 和 A3 的讀取。A6、A7 要先懂 A2、A3 的正常行為。

## 名詞速查

課文裡每一課第一次出現的專有名詞都連到這裡。這一節只收 AXI、APB 與這個 bridge 自己的名詞；PCIe 的名詞 (RC、TLP、MWr、MPS…) 在 Stage 1 指南定義，列在最後的 [PCIe 名詞](#pcie-名詞)。

### SoC 整合與方向

<a id="g-soc-noc"></a>
**SoC / NoC / interconnect** (System on Chip / Network on Chip)：SoC 是把 CPU、DMA、DDR 控制器和各種周邊做在同一顆晶片上；晶片內部用 interconnect (大型、分散式的叫 NoC) 把各個 master 和 slave 接起來，有點像晶片內部的路由器。這個 bridge 掛在 interconnect 上：S_AXI 讓 CPU / DMA 打 PCIe，M_AXI 把 Host 對 BAR0 的存取送進 SoC，APB 給 CPU 設定暫存器，`irq` 接到 SoC 的 interrupt controller。詳見 [驗證環境長什麼樣子](#驗證環境長什麼樣子)。

<a id="g-outbound-inbound"></a>
**Outbound / Inbound** (出站 / 入站)：以 SoC 為中心看方向。Outbound 是 SoC 發起、往 PCIe Host 去 (S_AXI 的 AW/W → MWr、AR → MRd)；Inbound 是 Host 發起、存取這顆裝置的 BAR0 (MWr / MRd → `tgt_*` → M_AXI)。詳見 [A2](#a2-outbound-寫入-aww---mwr-wstrb-切段-mps-early-b)、[A3](#a3-outbound-讀取-ar---mrd-mrrs-cpld-組回-依-ar-順序回-r)、[A4](#a4-inbound-host-存取-bar0---m_axi)。

<a id="g-s-axi-m-axi"></a>
**master / slave、S_AXI / M_AXI**：AXI 交易一律由 master 發起、slave 回應 (例如 CPU 是 master、記憶體是 slave)。Bridge 有兩個 AXI port：S_AXI 是 slave port，讓 SoC 的 master 打進來 (outbound)；M_AXI 是 master port，由 bridge 對 SoC 的記憶體或周邊發出交易 (inbound)。TB 裡分別由 `s_agt` (扮演 master) 和 `m_agt` (扮演 slave 記憶體) 負責。詳見 [驗證環境長什麼樣子](#驗證環境長什麼樣子)。

<a id="g-tl-if"></a>
**TL 應用端介面** (`req_*` / `wd_*` / `cpl_*` / `cto_*` / `tgt_*`)：Stage 1 的 TL 給應用端用的自訂 valid/ready 介面，不是 AXI。`req_*` + `wd_*` 送出 MWr / MRd (header 和 payload 分開兩個介面)，`cpl_*` 交回 Completion，`cto_*` 報 Completion Timeout，`tgt_*` 是 Host 存取 BAR0 時每個 DW 一次握手的 target 介面。Bridge 的工作就是在 AXI 和這些介面之間轉換。詳見 [A2](#a2-outbound-寫入-aww---mwr-wstrb-切段-mps-early-b)、[A4](#a4-inbound-host-存取-bar0---m_axi)。

### AXI4 基本

<a id="g-axi4"></a>
**AXI4** (Advanced eXtensible Interface 4，Arm AMBA 規格的一部分)：SoC 內部最常用的高效能匯流排協定。讀和寫分開，共五個獨立的 channel，每個 channel 各自用 VALID / READY 握手，支援 burst 和多筆 outstanding。這個 bridge 的 S_AXI、M_AXI 都是資料寬度 32 bit 的 AXI4。詳見 [AXI4 / APB 速查](#axi4--apb-速查)。

<a id="g-axi-channels"></a>
**AW / W / B / AR / R channel**：AXI4 的五個 channel。寫入用 AW (位址，每個 burst 一次)、W (資料，每拍一次)、B (寫入回應，每個 burst 一次)；讀取用 AR (位址) 和 R (資料加回應，每拍一次)。各 channel 獨立握手，所以讀和寫之間沒有任何先後保證。詳見 [AXI4 / APB 速查](#axi4--apb-速查)。

<a id="g-handshake"></a>
**VALID / READY 握手** (handshake)：每個 channel 的送出端拉 `VALID`、接收端拉 `READY`，兩者在同一個 clock 上升緣都是 1 才算傳了一筆。送出端不可以等到 `READY` 才拉 `VALID`；`VALID` 一旦拉起，就要連同內容一起保持到握手完成。接收端的 `READY` 可以等 `VALID` 再給，也可以先給。看波形時只在握手那一拍取資料。詳見 [AXI4 / APB 速查](#axi4--apb-速查)。

<a id="g-burst"></a>
**burst / INCR / AxLEN / AxSIZE**：一筆 AXI 交易給一次位址、接著傳好幾拍資料，叫一個 burst。`AxLEN` = 拍數 − 1 (INCR 最多 256 拍)，`AxSIZE` 決定每拍 2^`AxSIZE` byte，`AxBURST` 選 FIXED / INCR / WRAP (Ax 代表 AW 或 AR)。這個 bridge 只接受 INCR (位址遞增)，FIXED、WRAP 回 SLVERR。詳見 [AXI4 / APB 速查](#axi4--apb-速查)、[A2](#a2-outbound-寫入-aww---mwr-wstrb-切段-mps-early-b)。

<a id="g-beat"></a>
**beat (拍)**：burst 裡的一次資料傳輸，也就是 W 或 R channel 的一次握手。這個 bridge 是 32 bit，一拍最多 4 byte (1 DW)；讀取一定回滿 `arlen+1` 拍。詳見 [A2](#a2-outbound-寫入-aww---mwr-wstrb-切段-mps-early-b)。

<a id="g-narrow"></a>
**narrow transfer**：`AxSIZE` 小於資料寬度的傳輸 (這裡是 `AxSIZE` < 2，每拍 1 或 2 byte)，常用在 byte / halfword 的暫存器存取。這個 bridge 只支援單拍的 narrow，多拍 narrow 回 SLVERR。詳見 [A3](#a3-outbound-讀取-ar---mrd-mrrs-cpld-組回-依-ar-順序回-r) 例 4。

<a id="g-wstrb"></a>
**WSTRB** (write strobe)：W channel 每個 byte lane 一個 bit，1 表示這個 byte 要寫，可以不連續 (例如 `0101`)。Bridge 把它變成 MWr 的 First / Last BE，所以 WSTRB 的樣式會決定一個 burst 被切成幾個 MWr；inbound 方向則是把 Host 的 BE 原樣放到 M_AXI 的 WSTRB。詳見 [A2](#a2-outbound-寫入-aww---mwr-wstrb-切段-mps-early-b)。

<a id="g-axi-id"></a>
**AXI ID** (`AWID` / `BID` / `ARID` / `RID`)：master 替每筆交易標的編號，slave 把同一個值放回 B / R，讓 master 對得上是哪一筆。同一個 ID 的回應必須依發出順序，不同 ID 可以亂序；這個 bridge 更嚴格，B 依 AW 順序、R 依 AR 順序。AXI ID 和 PCIe 的 Tag 是兩套互不相關的編號。詳見 [A3](#a3-outbound-讀取-ar---mrd-mrrs-cpld-組回-依-ar-順序回-r)。

<a id="g-outstanding"></a>
**outstanding**：已經發出、還沒收到回應的交易。允許多筆 outstanding，master 就不必一筆等一筆，吞吐量才上得去 (像餐廳一次接好幾桌的單)。這個 bridge 的 outbound 讀取最多 8 段 outstanding (`OB_RSEG_MAX`)，inbound 讀 8 筆、寫 1 筆 (`IB_RD_MAX` / `IB_WR_MAX`)。詳見 [A3](#a3-outbound-讀取-ar---mrd-mrrs-cpld-組回-依-ar-順序回-r)、[A4](#a4-inbound-host-存取-bar0---m_axi)。

<a id="g-resp"></a>
**OKAY / SLVERR / DECERR** (`BRESP` / `RRESP`)：AXI 的回應碼，寫入每個 burst 一個 `BRESP`，讀取每拍一個 `RRESP`。OKAY 是正常完成；SLVERR (slave error) 是交易到了 slave 但失敗；DECERR (decode error) 是這個位址沒有人認領。這個 bridge 只在 ATU miss 和 Host 回 UR (或保留的 status) 時回 DECERR，其他錯誤 (不支援的 burst、跨 4KB、`OB_EN=0`、link down、BME=0、CA、poisoned、Completion Timeout…) 都回 SLVERR；EXOKAY 永遠不回。詳見 [AXI4 / APB 速查](#axi4--apb-速查)、[A6](#a6-錯誤回報-decerr--slverr-int_status-irq)。

<a id="g-exclusive"></a>
**exclusive access** (`AxLOCK`)：AXI 用來做 semaphore 的機制 (讀和寫之間沒有別人改過才算成功)，成功時回 EXOKAY。這個 bridge 沒有把它對應到任何 PCIe 機制 (例如 AtomicOp)，而是忽略 `AxLOCK`，當一般交易處理、回 OKAY，master 由此知道 exclusive 沒有成功。詳見 [A6](#a6-錯誤回報-decerr--slverr-int_status-irq) 例 2。

<a id="g-cache-prot"></a>
**AxCACHE / AxPROT** (`IB_AXI_ATTR`)：AXI 的交易屬性。`AxCACHE` 描述記憶體型別 (bit0 = bufferable：回應可以由中途的 buffer 先給)，`AxPROT` 描述存取權限 (bit0 privileged、bit1 non-secure、bit2 instruction)。S_AXI 收到的這兩組被接受但忽略；M_AXI 發出的值來自 `IB_AXI_ATTR` 暫存器 (UVM 環境：`AxPROT=010` non-secure、`AxCACHE=0000` Device non-bufferable)。詳見 [A4](#a4-inbound-host-存取-bar0---m_axi)。

<a id="g-4kb-boundary"></a>
**4KB 邊界**：AXI 規定一個 burst 不可以跨 4KB 位址邊界，PCIe 的 Memory 請求也一樣。這個 bridge 的 ATU 以 4KB 為單位、只換 page number，所以合法的 AXI burst 轉換後不會跨 PCIe 的 4KB，不用再切；違規的 burst 在 AW / AR 握手那一拍就判定為 SLVERR，不送 TLP。詳見 [A2](#a2-outbound-寫入-aww---mwr-wstrb-切段-mps-early-b)。

### APB 與暫存器

<a id="g-apb"></a>
**APB / APB4** (Advanced Peripheral Bus)：AMBA 裡的低速設定匯流排，一次一筆，沒有 burst 也沒有 channel，用 `PSEL`、`PENABLE`、`PREADY` 控制。SoC 的 CPU 透過 APB 讀寫 bridge 的暫存器 (ATU 視窗、`CTRL`、`INT_STATUS`…)。這個 bridge 的 `PREADY` 恆為 1、`PSLVERR` 恆為 0，所以每筆剛好兩拍。詳見 [A1](#a1-暫存器apb-與-atu-初始化)。

<a id="g-apb-phase"></a>
**SETUP / ACCESS phase**：APB 每筆傳輸至少兩拍。SETUP (`PSEL=1`、`PENABLE=0`) 只有一拍，放好位址與資料；ACCESS (`PSEL=1`、`PENABLE=1`) 在 `PREADY=1` 那一拍完成。這個 bridge 的寫入在 ACCESS 那一拍結束的 edge 生效，讀取的 `PRDATA` 在 SETUP 結束的 edge 就載入。詳見 [A1](#a1-暫存器apb-與-atu-初始化) 例 1。

<a id="g-pstrb"></a>
**PSTRB**：APB4 寫入的 byte strobe，每個 byte 一個 bit，1 才寫入那個 byte；讀取時必須是 0。這個 bridge 的 W1C 清除也受 `PSTRB` 遮罩。詳見 [A1](#a1-暫存器apb-與-atu-初始化) 例 5。

<a id="g-w1c"></a>
**W1C / W1S / sticky**：暫存器位元的存取型別。W1C (Write-1-to-Clear) 寫 1 清除、寫 0 不變；W1S 在這份設計裡指「寫 1 觸發一次動作、讀回 0」(例如 `CTRL.CNT_CLR`)；sticky 是事件發生後一直保持 1，直到軟體清掉。`INT_STATUS` 是 sticky + W1C，同一拍「事件要設」和「軟體要清」時設定優先。詳見 [A1](#a1-暫存器apb-與-atu-初始化)。

<a id="g-status"></a>
**STATUS** (0x00C)：唯讀暫存器，把 TL 的 `link_up`、`cfg_mem_en`、`cfg_bus_master_en`、`cfg_mps`、`cfg_completer_id` 原樣讀出來，再加上 bridge 兩個方向是否閒置 (`OB_IDLE` / `IB_IDLE`)。SoC 軟體初始化時先等 `LINK_UP`、`MEM_EN`、`BUS_MASTER_EN` 都是 1。詳見 [A1](#a1-暫存器apb-與-atu-初始化) 例 1。

<a id="g-ob-ib-en"></a>
**CTRL.OB_EN / CTRL.IB_EN**：bridge 兩個方向的總開關，reset 後都是 0，初始化的最後一步才打開。`OB_EN=0` 時 S_AXI 的交易一律 SLVERR；`IB_EN=0` 時 Host 對 BAR0 的寫入被丟掉、讀取拿到 `IB_ERR_RDATA`，並設 `INT_STATUS.IB_DISABLED`。詳見 [A1](#a1-暫存器apb-與-atu-初始化)。

<a id="g-ctrl-mrrs"></a>
**CTRL.MRRS**：bridge 自己的 MRRS 暫存器 (`CTRL` bit[10:8]，編碼同 PCIe：`000`=128B … `101`=4096B)。Stage 1 的 TL 沒有把 Host 設定的 MRRS 輸出 (G-06)，所以由 SoC 軟體設成不大於 Host 的值 (UVM 環境設 `010` = 512B)；bridge 在 AR 握手時取樣，用它把讀取切成 MRd。詳見 [A1](#a1-暫存器apb-與-atu-初始化)、[A3](#a3-outbound-讀取-ar---mrd-mrrs-cpld-組回-依-ar-順序回-r)。

<a id="g-int-status-irq"></a>
**INT_STATUS / INT_ENABLE / irq**：`INT_STATUS` (0x010) 有 22 個 sticky、W1C 的事件位元 (link up / down、各種錯誤)；`INT_ENABLE` (0x014) 選哪些位元可以觸發中斷；`irq = |(INT_STATUS & INT_ENABLE)`，是給 SoC 本地 CPU 的 level、active-high 中斷，不是 PCIe 的 MSI / INTx。詳見 [A1](#a1-暫存器apb-與-atu-初始化)、[A6](#a6-錯誤回報-decerr--slverr-int_status-irq)。

<a id="g-ob-err"></a>
**OB_ERR_ADDR / OB_ERR_INFO** (inbound 是 `IB_ERR_ADDR` / `IB_ERR_INFO`)：只記錄第一個錯誤。Outbound 記出錯的 S_AXI 位址 (讀取是出錯那一段的起始位址，不一定是 `ARADDR`)、讀或寫、錯誤碼 (`CODE`) 與 AXI ID；inbound 記出錯的 M_AXI 位址、讀或寫，以及 M_AXI 回的 response (沒有 `CODE` 和 ID)。`VALID=1` 期間之後的錯誤不會覆蓋，軟體對 `VALID` 寫 1 (W1C) 解鎖後才記下一個。詳見 [A6](#a6-錯誤回報-decerr--slverr-int_status-irq)。

<a id="g-ib-base"></a>
**IB_BASE** (0x028)：Inbound 位址轉換的 base。M_AXI 位址 = `{IB_BASE[31:12], BAR0 offset[11:0]}`；UVM 環境設 `0x4000_0000`，所以 BAR0 offset `0x204` 變成 M_AXI 位址 `0x4000_0204`。詳見 [A4](#a4-inbound-host-存取-bar0---m_axi)。

<a id="g-ib-err-rdata"></a>
**IB_ERR_RDATA** (0x02C)：Inbound 讀取出錯 (M_AXI 回非 OKAY) 或 `IB_EN=0` 時回給 Host 的資料，預設 `FFFF_FFFF`。TL 的 target 介面不能回 CA，所以 CplD 的 Status 仍然是 SC，只是資料換成這個值。詳見 [A4](#a4-inbound-host-存取-bar0---m_axi)、[A6](#a6-錯誤回報-decerr--slverr-int_status-irq)。

### 位址轉換

<a id="g-atu"></a>
**ATU** (Address Translation Unit，位址轉換單元)：把 32 bit SoC 位址裡的幾段「視窗」對應到 64 bit PCIe 位址。這個 bridge 有 4 個視窗 (`ATU_NUM`)，以 4KB 為單位，多個視窗同時命中時編號小的優先；沒有任何視窗命中叫 ATU miss，回 DECERR、不送 TLP。轉換後位址高 32 bit 不是 0 時，TL 用 4DW header。詳見 [A1](#a1-暫存器apb-與-atu-初始化)。

### Bridge 的行為

<a id="g-segment"></a>
**段 / WSTRB 切段** (segment)：bridge 把一個 AXI burst 切成的一塊，每段將來就是一個 TLP。寫入依 WSTRB 的五種分類 (FULL / HEAD / TAIL / SPARSE / ZERO) 和 MPS 切段，每段一個 MWr；讀取依 `CTRL.MRRS` 切段，每段一個 MRd，記在 segment table (最多 8 段)。詳見 [A2](#a2-outbound-寫入-aww---mwr-wstrb-切段-mps-early-b)、[A3](#a3-outbound-讀取-ar---mrd-mrrs-cpld-組回-依-ar-順序回-r)。

<a id="g-store-forward"></a>
**store-and-forward**：先把一整包收齊才往下送。Bridge 等一段的 W 全部進了 buffer 才發 `req_valid`；TL 等一個 MWr 的 payload 全部到齊才送上 link，收 CplD 也是整包收完才交給 bridge。所以波形上會看到一段固定的延遲。詳見 [A2](#a2-outbound-寫入-aww---mwr-wstrb-切段-mps-early-b)。

<a id="g-early-b"></a>
**Early B**：寫入 burst 的最後一段交給 TL (最後一段的 `wd_last` 握手) 就回 B，不等 MWr 上 link，更不等 Host 寫入。因為 MWr 是 Posted，晚回也拿不到 Host 的任何資訊，而且之後經過同一個 bridge 的讀取一定排在 MWr 後面。代價：`BRESP=OKAY` 只代表「已在 TL 排隊」，B 之後若 link down，MWr 可能被 TL 清掉而 AXI 端不知道 (唯一線索是 `INT_STATUS.LINK_DOWN`)；`AWCACHE` 是 non-bufferable 的寫入也一樣提早回。詳見 [A2](#a2-outbound-寫入-aww---mwr-wstrb-切段-mps-early-b)、[A5](#a5-ordering-與-flush-read)、[A7](#a7-link-down-與-bus-master-enable)。

<a id="g-flush-read"></a>
**flush read**：寫完之後，經過同一個 bridge 對同一個目標做一次讀取，等資料回來。MRd 不會越過前面的 MWr，所以讀取完成就代表前面的寫入都已被 Host 處理 (有點像寄掛號信要等回執)。要用別的路徑 (例如 GPIO) 通知 Host「資料好了」之前，先做這一步。詳見 [A5](#a5-ordering-與-flush-read)。

<a id="g-reorder-buffer"></a>
**reorder buffer**：Outbound 讀取用來放 CplD 資料的 buffer (`OB_RBUF_DW` = 512 DW)。每段在送 MRd 之前就先預留好位置，CplD 不論先後都依 Tag 寫到對的位置，R 再依 AR 順序讀出。因為資料一定有地方放，bridge 的 `cpl_ready` 恆為 1，不會擋住 TL 的 RX。詳見 [A3](#a3-outbound-讀取-ar---mrd-mrrs-cpld-組回-依-ar-順序回-r)。

<a id="g-tag-map"></a>
**tag map**：bridge 內部 32 項的表，MRd 握手時記下「這個 Tag 屬於哪一段」，收到該 Tag 的最後一個 CplD、Completion Timeout 或 link down 時清掉。CplD 回來時靠它找回是哪一段。詳見 [A3](#a3-outbound-讀取-ar---mrd-mrrs-cpld-組回-依-ar-順序回-r)。

<a id="g-hol"></a>
**head-of-line blocking**：排在最前面的一筆卡住，後面已經準備好的也全部跟著等 (像收費站第一台車找不到零錢)。這個 bridge 的 R 一律依 AR 順序，所以最前面的讀取在等 Completion 或等逾時的時候，後面讀取的資料就算到了也要等。詳見 [A3](#a3-outbound-讀取-ar---mrd-mrrs-cpld-組回-依-ar-順序回-r)、[A6](#a6-錯誤回報-decerr--slverr-int_status-irq)。

<a id="g-ib-1"></a>
**規則 IB-1**：Inbound 的讀取 (一個 chunk 的 `tgt_rd`) 要等「它出現時已經被接受的所有寫入」都收到 B，才發 AR。AXI 的讀寫 channel 之間沒有順序，這樣才能保證 PCIe 的「MRd 不越過 MWr」，Host 先寫後讀一定讀到新值。詳見 [A4](#a4-inbound-host-存取-bar0---m_axi)。

<a id="g-ib-max"></a>
**IB_WR_MAX / IB_RD_MAX**：Inbound 同時 outstanding 的 M_AXI 寫入 / 讀取上限，預設 1 / 8。寫入只放 1 筆，是因為 AXI 不保證打到不同 slave 的寫入的生效順序，每筆等 B 才發下一筆，才符合 PCIe「Posted 不越過 Posted」。詳見 [A4](#a4-inbound-host-存取-bar0---m_axi)。

<a id="g-link-fell"></a>
**link_fell / kill_cnt**：寫入路徑的記帳。一個 burst 從 AW 被接受到產生 B 之間，只要 `link_up` 曾經是 0，這個 burst 就回 SLVERR、還沒送的段全部丟掉 (flush)。實作上用 `kill_cnt` 記「最舊的幾個 burst 要失敗」。詳見 [A7](#a7-link-down-與-bus-master-enable)。

<a id="g-doc-ids"></a>
**D-xx / G-xx 等編號**：課文引用設計文件條目的編號。D-xx 是 [stage2_axi_bridge.md](stage2_axi_bridge.md#14-開放決策) 第 14 節的開放決策 (例如 D-04：R 不亂序)，G-xx 是 [architecture.md](architecture.md#10-spec-gaps--規格差異) 列的 TL 規格差異 (例如 G-06：TL 沒有輸出 MRRS)；W-x、RD-x、R-x、TB-x、IB-a 這類是 stage2 文件附錄 C 的實作條目，O-xx 是第 8 節 ordering 分析表的條目，AX-xx 是測試清單 (12.7 節) 的編號；IB-1 則是第 7 節的規則 (見 [規則 IB-1](#g-ib-1))。

### PCIe 名詞

下面這些 PCIe 名詞在 Stage 1 指南 ([learning_guide.md](learning_guide.md)) 的名詞速查裡有定義，這裡不重複。課文裡每一課第一次出現時，直接連到 Stage 1 的定義。

- 角色與分層：[RC (Root Complex)](learning_guide.md#g-rc)、[EP (Endpoint)](learning_guide.md#g-ep)、[TL (Transaction Layer)](learning_guide.md#g-tl)、[Data Link Layer](learning_guide.md#g-dll)、[Requester / Completer](learning_guide.md#g-requester-completer)、[link up / link down](learning_guide.md#g-link-up)、[Gen / lane](learning_guide.md#g-gen)
- TLP 與欄位：[TLP](learning_guide.md#g-tlp)、[DW](learning_guide.md#g-dw)、[header (3DW / 4DW)](learning_guide.md#g-header)、[Fmt / Type](learning_guide.md#g-fmt-type)、[Length](learning_guide.md#g-length)、[First / Last DW BE](learning_guide.md#g-be)、[Byte Count](learning_guide.md#g-byte-count)、[Lower Address](learning_guide.md#g-lower-address)、[Tag](learning_guide.md#g-tag)、[Requester ID / Completer ID (BDF)](learning_guide.md#g-bdf)、[sop / eop 與 valid / ready](learning_guide.md#g-sop-eop)
- 交易種類：[Posted (P)](learning_guide.md#g-posted)、[Non-Posted (NP)](learning_guide.md#g-non-posted)、[Cpl / CplD](learning_guide.md#g-cpl)、[MWr](learning_guide.md#g-mwr)、[MRd](learning_guide.md#g-mrd)、[CfgRd0 / CfgWr0](learning_guide.md#g-cfg)
- 設定與列舉：[Configuration Space](learning_guide.md#g-config-space)、[Enumeration (列舉)](learning_guide.md#g-enumeration)、[ECAM](learning_guide.md#g-ecam)、[BAR](learning_guide.md#g-bar)、[Command register / BME](learning_guide.md#g-command)、[Device Control](learning_guide.md#g-devctl)、[MPS](learning_guide.md#g-mps)、[MRRS](learning_guide.md#g-mrrs)、[RCB](learning_guide.md#g-rcb)
- 流量控制與順序：[Flow control credit](learning_guide.md#g-credit)、[Ordering 規則](learning_guide.md#g-ordering)
- 錯誤：[Completion Status (SC / UR / CA)](learning_guide.md#g-cpl-status)、[UR](learning_guide.md#g-ur)、[CA](learning_guide.md#g-ca)、[Malformed](learning_guide.md#g-malformed)、[Poisoned](learning_guide.md#g-poisoned)、[Unexpected Completion](learning_guide.md#g-unexp-cpl)、[Completion Timeout (CTO)](learning_guide.md#g-cto)

## 驗證環境長什麼樣子

```
 tb_axi_top   (clk 4 ns, rst_n = power-on reset AND ctl_if.rst_req_n)
 +----------------------------------------------------------------------------------+
 |                                                                                  |
 |  axi4_master_agent "s_agt"            +------------------------------------+     |
 |  (plays the SoC master)  --- s_if --->| S_AXI    pcie_tl_axi_top  "dut"    |     |
 |                                       |                                    |     |
 |  axi4_slave_agent  "m_agt"            |  u_ob_wr  u_ob_rd  u_ob_arb  u_ib  |     |
 |  (SoC memory model)     <--- m_if ----| M_AXI    u_atu_wr u_atu_rd u_regs  |     |
 |                                       |              |                     |     |
 |  apb_master_agent  "apb_agt"          |              | req_* wd_* cpl_*    |     |
 |  (SoC CPU, registers)    --- p_if --->| APB, irq     | cto_* tgt_*         |     |
 |                                       |              v                     |     |
 |                                       |   +-----------------------------+  |     |
 |  pcie_link_agent  "link_agt"          |   | u_tl : pcie_tl_top          |  |     |
 |  (RC / Host model, reused from        |   | (stage 1 TL, unchanged)     |  |     |
 |   stage 1)              <-- link_if -->---| tx_* rx_* fc_* link_up      |  |     |
 |   + pcie_rc_enum_seq                  |   +-----------------------------+  |     |
 |   + pcie_rc_responder_seq (Host mem)  +------------------------------------+     |
 |                                                                                  |
 |  req_if : passive copy of dut.req_* / wd_* / cpl_* / cto_*  --> req_agt.mon      |
 |  tgt_if : passive copy of dut.tgt_* , cfg_* , err_*         --> tgt_agt.mon      |
 |  ctl_if : TB control (mid-test reset request, AX-47 knob)                        |
 |  bind checkers: pcie_axi_tl_chk (in u_tl), pcie_axi_ib_chk, pcie_axi_ob_rd_chk,  |
 |                 pcie_axi_regs_chk                                                |
 +----------------------------------------------------------------------------------+
```

各元件的角色 (UVM 元件名稱取自 `tb/axi/uvm/env/pcie_axi_env.sv:85-103`)：

| 元件 | 角色 |
|---|---|
| `s_agt` (`axi4_master_agent`，ACTIVE) | 扮演 SoC 裡的 AXI master，在 S_AXI 上發寫入 / 讀取 burst。五個 channel 各自一個 thread，可以調 AW 與 W 的先後、`bready` / `rready` 的樣式 |
| `m_agt` (`axi4_slave_agent`，ACTIVE) | 扮演 SoC 的記憶體，回應 bridge 在 M_AXI 上發出的單拍交易。內容以 BAR0 offset 為索引，和 Stage 1 TL scoreboard 的 BAR0 參考記憶體是同一份 |
| `apb_agt` (`apb_master_agent`，ACTIVE) | 扮演 SoC CPU 讀寫 bridge 暫存器。連續的傳輸之間有 30% 機率插一個 IDLE 拍 (`idle_pct`) |
| `link_agt` (`pcie_link_agent`，ACTIVE，Stage 1 重用) | RC / Host 模型：先用 `pcie_rc_enum_seq` 做列舉 (和 Stage 1 [L1](learning_guide.md#l1-configuration-與-enumeration) 一樣)，再用 `pcie_rc_responder_seq` 當 Host 記憶體，服務 DUT 發出的 MWr / MRd。Driver 被 factory 換成 `pcie_adv_link_driver`，所以測試中途可以讓 `link_up` 掉下 |
| `req_agt`、`tgt_agt` (PASSIVE，Stage 1 重用) | 只有 monitor。`req_if` / `tgt_if` 是 `tb_axi_top` 用階層參照接到 `dut` 內部 `u_tl` port 的被動 interface，讓 Stage 1 的 TL scoreboard 繼續檢查 TL 層 |
| `sb`、`ob_sb`、`ib_sb`、`tlp_chk`、`reg_pred` | TL scoreboard (Stage 1 的衍生 class)、outbound / inbound scoreboard、link 上 MWr / MRd 的檢查器、APB 暫存器鏡像 (每一筆 APB 讀取都會比對) |

每個 test 的基底流程 (`pcie_axi_base_vseq`，`tb/axi/uvm/seq/pcie_axi_vseqs.sv:44-52`)：列舉 → 啟動 Host 模型 → `pre_init()` (只有 `pcie_axi_reg_test` 用) → APB 初始化 (`pcie_axi_init_seq`) → `scenario()` (各 test 的本體) → `settle` (等所有 scoreboard 與 driver 閒置) → 結束檢查 (`STATUS` 每個欄位，含 `OB_IDLE = IB_IDLE = 1`；8 個計數器；`INT_STATUS` 只有預期的位元；Host 記憶體與 BAR 記憶體比對)。

**Bridge 內部** (`rtl/axi/pcie_tl_axi_top.sv` 檔頭的方塊圖，原樣照錄)：

```
//    SoC side                     bridge (rtl/axi)                          PCIe side
//
//                  +-------+
//  S_AXI AW/W  --->| ob_wr |--- ws_* ---+
//  S_AXI B     <---|       |            |
//                  +-------+            v
//                   u_atu_wr        +--------+  req_*, wd_*   +--------------+
//                                   | ob_arb |--------------->|              |---> tx_*
//                  +-------+        +--------+                |              |<--- rx_*
//  S_AXI AR    --->| ob_rd |--- rs_* ---^                     |     u_tl     |<--> fc_*
//  S_AXI R     <---|       |                                  | (pcie_tl_top |
//                  |       |<----------- cpl_*, cto_* --------|  unchanged)  |
//                  +-------+                                  |              |
//                   u_atu_rd                                  |              |
//                  +-------+                                  |              |
//  M_AXI       <-->|  ib   |<----------- tgt_* -------------->|              |
//                  +-------+                                  |              |
//                  +-------+                                  |              |
//  APB         <-->| regs  |<----------- cfg_*, err_* --------|              |
//  irq         <---|       |                                  +--------------+
//                  +-------+
//
// Not drawn: regs drives the ATU windows (u_atu_wr, u_atu_rd), CTRL.OB_EN
// (ob_wr, ob_rd), CTRL.MRRS (ob_rd) and CTRL.IB_EN (ib); ob_wr, ob_rd and ib
// report their error events (ev_*) to regs.
```

各條路徑：

- **Outbound 寫 (S_AXI AW/W → MWr，B 回給 master)**：`u_ob_wr` 在 AW 握手那一拍用 `u_atu_wr` 查表轉換位址，收 W [beat](#g-beat) 時依 WSTRB 與 MPS 切成一段一段 (每段將來是一個 MWr)，段的描述 (`ws_*`) 交給 `u_ob_arb`。`u_ob_arb` 把它變成 Stage 1 的 `req_*` / `wd_*` 送進 `u_tl`。B 在該 burst 最後一段交給 TL 之後就回 (Early B)，不等 TLP 上 link。見 [A2](#a2-outbound-寫入-aww---mwr-wstrb-切段-mps-early-b)。
- **Outbound 讀 (S_AXI AR → MRd，CplD → R)**：`u_ob_rd` 在 AR 握手那一拍用 `u_atu_rd` 查表，依 `CTRL.MRRS` 切成數個 MRd (`rs_*`)，同樣經 `u_ob_arb` 送進 TL。回來的 completion (`cpl_*`) 依 Tag 放進 reorder buffer，R 一律依 AR 接受的順序送出；逾時 (`cto_*`) 變成 `SLVERR`。見 [A3](#a3-outbound-讀取-ar---mrd-mrrs-cpld-組回-依-ar-順序回-r)。
- **仲裁 (`u_ob_arb`)**：TL 的 `req_*` 一次只能送一筆，寫段與讀段同時在等時交替送，避免互相餓死。
- **Inbound (Host 存取 BAR0 → M_AXI)**：TL 的 target 介面 (`tgt_*`) 每次給一個 [DW](learning_guide.md#g-dw)。`u_ib` 把 BAR0 offset 加上 `IB_BASE` 變成 SoC 位址，每個 DW 發一筆單拍 AXI 交易，讀回的資料再交還 TL 組 CplD。見 [A4](#a4-inbound-host-存取-bar0---m_axi)。
- **暫存器 (`u_regs`)**：APB slave。提供控制 (`CTRL`)、ATU 視窗、`IB_BASE` 等設定給各子模組，收集各子模組的錯誤事件與 TL 的 `err_*` 成 `INT_STATUS`，產生 `irq`；`STATUS` 直接反映 TL 的 `cfg_*` 與 `link_up`。見 [A1](#a1-暫存器apb-與-atu-初始化)、[A6](#a6-錯誤回報-decerr--slverr-int_status-irq)。
- **Link 側 (`tx_*`、`rx_*`、`fc_*`、`link_up`) 與 `cfg_*` / `err_*`** 由頂層 port 直接接到 `u_tl`，bridge 不經手。所以 link 上看到的 TLP 和 Stage 1 完全同一種格式。

## Verdi 訊號群組

`sim/pcie_axi.rc` 的群組由上而下大致依資料流的方向排列：S_AXI 寫 → `req`/`wd` → link TX → link RX → `cpl` → S_AXI 讀，接著是 inbound、APB 與 TL 的狀態。

| 群組 | 內容 | 什麼時候用 |
|---|---|---|
| "Clock / reset / link / irq" | `clk`、`rst_n`、`link_up`、`irq` | 每一課都開。找 reset 放開、link up 的時間；A6 看 `irq`，A7 看 `link_up` 掉下 |
| "1 S_AXI write: AW / W / B" | `aw*` (含 `awcache`、`awprot`)、`w*`、`b*` | A2：一個寫入 burst 的三個 channel；A1：AW 握手那一拍的位址轉換；A6、A7：`bresp` |
| "1b Outbound write internals (segments, link_fell)" | `u_ob_wr` 的 `seg_cnt`、`inflight`、`kill_cnt`、`failed`、`hd_fail` | A2：還有幾段在排隊；A7：burst 進行中 link 曾掉下 (`link_fell`) 的記帳 |
| "2 req + wd (bridge -> TL requester)" | `req_*`、`wd_*`、`u_requester` 的 `p_pending`、`p_valid` | A2、A3：bridge 切好的段以 Stage 1 的 [requester](learning_guide.md#g-requester-completer) 介面送進 TL (對照 [L4](learning_guide.md#l4-requester-應用端發出-mwr--mrd-與-tag-管理)) |
| "3 Link TX (DUT -> RC)" | `tx_*`、`u_tx` 的 `sel_np`、`cpl_p_ahead` | 解 MWr / MRd / CplD 的 header；A5 看 posted 與 non-posted 的先後 |
| "4 Link RX (RC -> DUT)" | `rx_*` | Host 送來的 CplD ([A3](#a3-outbound-讀取-ar---mrd-mrrs-cpld-組回-依-ar-順序回-r))、對 BAR0 的 MWr / MRd ([A4](#a4-inbound-host-存取-bar0---m_axi)) |
| "5 cpl / cto (TL requester -> bridge)" | `cpl_*`、`cto_*`、`u_ob_rd` 的 `exp_bc`、`exp_la`、`rb_used`、`u_requester` 的 `rsv_total` | A3：completion 交給 bridge、Byte Count / Lower Address 的檢查、reorder buffer 佔用量；A6：completion timeout |
| "6 S_AXI read: AR / R" | `ar*`、`r*` | A3：AR 與 R；A6：逐拍的 `rresp` |
| "7 Inbound: TL target (BAR0) side" | `tgt_if` 的 `wr_*`、`rd_*`、`rdata*`，`u_ib` 的 `wr_out`、`wr_ahead`、`rd_out`、`sq_head_syn` | A4、A5：Host 對 BAR0 的每一個 DW；讀取等待較早的寫入 |
| "8 M_AXI write" | M_AXI 的 `aw*`、`w*`、`b*` | A4：bridge 發出的單拍寫入、`awprot` / `awcache` |
| "9 M_AXI read" | M_AXI 的 `ar*`、`r*` | A4：bridge 發出的單拍讀取 |
| "10 APB / interrupts" | `psel`、`penable`、`pwrite`、`paddr`、`pprot`、`pwdata`、[`pstrb`](#g-pstrb)、`pready`、`prdata`、`pslverr`、`u_regs` 的 `int_status_q`、`int_enable_q` | A1：APB 傳輸與暫存器初始化；A6：`INT_STATUS` 的設定與 W1C 清除 |
| "11 TL errors / configuration" | `tgt_if` 的 `err_*` 與 `cfg_mem_en`、`cfg_bus_master_en`、`cfg_completer_id`、`cfg_mps` | A1：列舉後 TL 的設定 (和 `STATUS` 對照)；A6：TL 的錯誤脈衝；A7：BME |

`.rc` 沒有放 ATU 與暫存器的內部值。A1 會告訴你要手動加哪些 (`dut/u_regs`、`dut/u_atu_wr`、`dut/u_ob_wr` 底下)。`tb_axi_top` 用 `$fsdbDumpvars(0, tb_axi_top, "+all")` dump 全部訊號，所以這些內部訊號都在 fsdb 裡。

## AXI4 / APB 速查

這一節只列這份指南會用到的規則，依據是 Arm 的 AMBA AXI (AXI4 部分) 與 AMBA APB (APB4) 規格。

**AXI4 的五個 channel**

| Channel | 方向 (以 master 為準) | 這個 bridge 用到的訊號 |
|---|---|---|
| AW (write address) | master → slave | `awid`、`awaddr`、`awlen`、`awsize`、`awburst`、`awlock`、`awcache`、`awprot`、`awqos`、`awvalid` / `awready` |
| W (write data) | master → slave | `wdata`、`wstrb`、`wlast`、`wvalid` / `wready` (AXI4 沒有 `WID`，W 一律依 AW 的順序) |
| B (write response) | slave → master | `bid`、`bresp`、`bvalid` / `bready`，每個 burst 一個 |
| AR (read address) | master → slave | 和 AW 對應的 `ar*` |
| R (read data) | slave → master | `rid`、`rdata`、`rresp`、`rlast`、`rvalid` / `rready`，每個 beat 一個 |

**握手規則**：每個 channel 各自用 `VALID` / `READY` 握手，兩者在同一個上升緣都是 1 時完成一次傳輸。送出端拉起 `VALID` 不可以等 `READY`，拉起之後內容要保持到握手完成；接收端的 `READY` 可以等 `VALID` 再給，也可以先給。Channel 之間的相依關係只有幾條：B 要在該 burst 最後一個 W 握手之後 (AXI4 另外要求在 AW 握手之後)；R 要在對應的 AR 握手之後。AW 和 W 誰先誰後都合法，master 可以先送 W。

**Burst**：
- `AxBURST`：`00` FIXED (每拍同一個位址)、`01` INCR (位址遞增)、`10` WRAP (到邊界繞回)。這個 bridge 只支援 INCR，FIXED 和 WRAP 回 `SLVERR` ([A6](#a6-錯誤回報-decerr--slverr-int_status-irq))。
- `AxLEN` = beat 數 − 1。AXI4 的 INCR 最多 256 拍；FIXED 最多 16 拍；WRAP 只能 2、4、8、16 拍。
- `AxSIZE`：每拍的 byte 數 = 2^`AxSIZE`，不能超過資料寬度。這個 bridge 是 32-bit，所以 `AxSIZE` 最大是 2；`AxSIZE` < 2 ([narrow](#g-narrow)) 只支援單拍。
- 一個 burst 不可以跨過 [4KB](#g-4kb-boundary) 邊界 (PCIe 的 Memory 請求也有同樣的規定)。
- 起始位址可以不對齊；INCR burst 的第 k 拍 (k ≥ 1) 位於「對齊後的起始位址 + k × 2^`AxSIZE`」，第一拍只有從起始位址那個 byte 開始、到該拍對齊邊界為止的 lane 有效。

**WSTRB**：每個 byte lane 一個 bit，`wstrb[i]` 對應 `wdata[8i+7:8i]`。1 = 這個 byte 要寫。在該拍有效的 lane 範圍內，master 可以把任何 lane 的 strobe 設成 0 (所以一拍裡的 strobe 可以是 `0101` 這種不連續的樣式)；有效範圍外的 lane 必須是 0。

**ID 與順序**：同一個 ID 的交易，response 要依發出的順序回來；不同 ID 之間可以亂序。這個 bridge 比規格更嚴格：B 依 AW 的順序、R 依 AR 的順序，不同 ID 之間也不亂序 ([A3](#a3-outbound-讀取-ar---mrd-mrrs-cpld-組回-依-ar-順序回-r) 的 [D-04](#g-doc-ids))。

**xRESP 的編碼與這個 bridge 的用法**

| 值 | 名稱 | AXI 的意思 | 這個 bridge 什麼時候回 |
|---|---|---|---|
| `00` | OKAY | 正常完成 ([exclusive access](#g-exclusive) 不支援時也回 OKAY) | 正常的寫入 / 讀取。寫入是 Early B：TLP 還在 TL 裡排隊時就回 OKAY ([A2](#a2-outbound-寫入-aww---mwr-wstrb-切段-mps-early-b)) |
| `01` | EXOKAY | exclusive access 成功 | 永遠不回 (`AxLOCK` 被忽略，當一般交易處理) |
| `10` | SLVERR | 交易到了 slave，但 slave 回報錯誤 | 不支援的 burst (FIXED、WRAP、多拍 narrow、`AxSIZE` > 2)、`CTRL.OB_EN = 0`、跨 4KB、送 TLP 時 link down 或 BME = 0；讀取另外有 completion 為 [CA](learning_guide.md#g-ca) / [CRS](learning_guide.md#g-cpl-status)、[poisoned](learning_guide.md#g-poisoned)、completion timeout、link down 中斷、Byte Count / Lower Address 不符 ([A6](#a6-錯誤回報-decerr--slverr-int_status-irq)、[A7](#a7-link-down-與-bus-master-enable)) |
| `11` | DECERR | 位址解碼錯誤，這個位址沒有 slave (通常由 interconnect 的 default slave 產生) | ATU 沒有任何視窗命中；讀取的 completion 為 [UR](learning_guide.md#g-ur) 或保留的 status ([A6](#a6-錯誤回報-decerr--slverr-int_status-irq)) |

寫入的 `BRESP` 一個 burst 一個；讀取的 `RRESP` 每一拍各自有效，同一個 burst 裡可以有的拍 OKAY、有的拍 SLVERR。不論 response 是什麼，讀取都一定回滿 `arlen+1` 拍 (AXI 沒有提早結束 burst 的機制)。

**APB4**：APB 沒有獨立的 channel，一次一筆傳輸，每筆至少兩拍：

| Phase | `psel` | `penable` | 說明 |
|---|---|---|---|
| IDLE | 0 | 0 | 沒有傳輸 |
| SETUP | 1 | 0 | 只有一拍。`paddr`、`pwrite`、`pwdata`、`pstrb`、`pprot` 在這一拍放好 |
| ACCESS | 1 | 1 | 位址與控制要保持不變。`pready = 1` 的那一拍結束時傳輸完成；`pready = 0` 就繼續等 (wait state)。讀取時 master 在這一拍取 `prdata`；`pslverr` 也只在這一拍有意義 |

一筆傳輸完成後，若下一筆已經在等，可以直接進下一筆的 SETUP (`psel` 保持 1、`penable` 回到 0)，中間不需要 IDLE。APB4 的 `pstrb` 是寫入的 byte strobe，讀取時必須是 0；`pprot` 是保護屬性。這個 bridge 的 `pready` 恆為 1 (沒有 wait state)、`pslverr` 恆為 0，所以每筆傳輸剛好兩拍；`pprot` 接受但忽略。

---

## A1. 暫存器、APB 與 ATU 初始化

**目標**:
- 在波形上看懂一筆 [APB](#g-apb) 讀取和寫入：[SETUP](#g-apb-phase) / ACCESS 兩個 phase，`prdata` 在哪一拍準備好，暫存器在哪一個 edge 被寫入。
- 認識 bridge 的暫存器表：reset 值、RO / RW / [W1C](#g-w1c) / W1S、[`pstrb`](#g-pstrb) 逐 byte 寫入、唯讀的低位元。
- 看懂 4 個 [ATU](#g-atu) 視窗怎麼設定，並在 [AW](#g-axi-channels) [握手](#g-handshake)那一拍看到一個真實的 [AXI](#g-axi4) 位址被 `u_atu_wr` 轉成 64-bit PCIe 位址，再一路變成 link 上 [MWr](learning_guide.md#g-mwr) 的 [3DW](learning_guide.md#g-header) 或 4DW header。
- 從 [`STATUS`](#g-status) 讀到 [TL](learning_guide.md#g-tl) 的 `cfg_*` (link、[MSE](learning_guide.md#g-command)、BME、[MPS](learning_guide.md#g-mps)、[Completer ID](learning_guide.md#g-bdf))，把它和 Stage 1 [L1](learning_guide.md#l1-configuration-與-enumeration) 的[列舉](learning_guide.md#g-enumeration)連起來。
- 知道 [`CTRL.MRRS`](#g-ctrl-mrrs) 為什麼存在 ([G-06](#g-doc-ids)、D-01)，以及它在哪裡被使用、怎麼被檢查。

**跑法**:
```tcsh
cd sim
make -f Makefile.axi comp WAVES=1 COV=0
make -f Makefile.axi run   TEST=pcie_axi_reg_test SEED=1 VERB=UVM_MEDIUM
make -f Makefile.axi verdi TEST=pcie_axi_reg_test SEED=1
grep -E "ENUM|AXI_INIT|REG_CHK|TEST (PASSED|FAILED)" pcie_axi_reg_test_1.log
# 例 1~4 用 wr_smoke 的初始化段 (只有 1 筆讀取 + 31 筆寫入，比較好找)：
make -f Makefile.axi run   TEST=pcie_axi_wr_smoke_test SEED=1 VERB=UVM_HIGH
grep -E "enumeration done|APB_MON|AXI_INIT|LINK_MON" pcie_axi_wr_smoke_test_1.log
make -f Makefile.axi verdi TEST=pcie_axi_wr_smoke_test SEED=1
```

找時間點：`[ENUM] enumeration done` 那一行之後 APB 才開始動 (Verilator：1026 ns)。`pcie_axi_reg_test` 先做 1200 多筆 reset 值 / walking 1、0 / `pstrb` 檢查，最後才做初始化，所以 `[AXI_INIT]` 在很後面 (Verilator：12454 ns)；`pcie_axi_wr_smoke_test` 一列舉完就初始化，`[AXI_INIT]` 在 1322 ns。`[REG_CHK]` 在結尾印出 APB 寫入 / 讀取的總數與比對錯誤數 (reg_test：寫 663、讀 609、錯誤 0)。用 `VERB=UVM_HIGH` 時每一筆 APB 傳輸都有一行 `[APB_MON] APB WR 0x12c <- 20000000 strb=1111`，時間是 ACCESS phase 完成的那一拍。

**先開哪些 Verdi 群組**:
- "Clock / reset / link / irq": [`link_up`](learning_guide.md#g-link-up)、[`irq`](#g-int-status-irq)。
- "10 APB / interrupts": 全部。`int_status_q`、`int_enable_q` 是 `u_regs` 內部的暫存器。
- "11 TL errors / configuration": `cfg_mem_en`、`cfg_bus_master_en`、`cfg_completer_id`、`cfg_mps`，和 `STATUS` 讀回的值對照。
- "1 S_AXI write: AW / W / B": `awvalid`、`awready`、[`awid`](#g-axi-id)、`awaddr` (例 4 的位址轉換)。
- "3 Link TX (DUT -> RC)": `tx_sop`、`tx_data` (例 4 的 MWr header)。
- 手動加入 `dut/u_regs` 的 `apb_rd_setup`、`apb_wr`、`rd_mux`、`ob_en_q`、`ib_en_q`、`mrrs_q`、`atu_en_q`、`atu_base_q`、`atu_limit_q`、`atu_plo_q`、`atu_phi_q`、`ib_base_q`、`int_set`、`int_clr`。`atu_*_q` 是 packed 二維陣列 (`[3:0][19:0]` 等)，在 nWave 上是一整條 80 bit (`atu_base_q`、`atu_limit_q`、`atu_plo_q`) 或 128 bit (`atu_phi_q`) 的值，展開後才看得到各視窗。
- 手動加入 `dut/u_atu_wr` 的 `addr`、`w_hit`、`hit`、`hit_idx`、`pcie_addr`，以及 `dut/u_ob_wr` 的 `aw_fire`、`aw_rej`、`stg_pcie`、`stg_mps_dw`。

### 背景

**為什麼 bridge 需要自己的暫存器**：PCIe 那一側的設定 ([BAR0](learning_guide.md#g-bar)、MPS、BME) 由 [Host](learning_guide.md#g-rc) 透過 [Configuration Request](learning_guide.md#g-cfg) 寫進 TL 的 [config space](learning_guide.md#g-config-space) (Stage 1 [L1](learning_guide.md#l1-configuration-與-enumeration))。但 [SoC](#g-soc-noc) 這一側還有 Host 看不到、也不該由 Host 決定的事：SoC 位址的哪一段要轉到 PCIe 的哪裡 (ATU)、Host 存取 BAR0 時要打到 SoC 的哪裡 ([`IB_BASE`](#g-ib-base))、要不要讓 AXI 交易通過 ([`OB_EN`](#g-ob-ib-en) / `IB_EN`)、錯誤發生時要不要發 interrupt。這些由 SoC 自己的 CPU 透過 APB 設定。APB 是 SoC 裡最常見的低速設定匯流排，沒有獨立 channel，暫存器區塊只需要一個位址解碼器。

**這個 bridge 的 APB [slave](#g-s-axi-m-axi)** (`pcie_axi_regs`，附錄 C 的 R-1)：
- `pready` 恆為 1，`pslverr` 恆為 0，所以每筆傳輸剛好兩拍。未定義的 offset 讀 0、寫入無效，不回錯誤。
- **寫入**在 ACCESS phase 那一拍生效：`apb_wr = psel && penable && pwrite`，暫存器在這一拍結束的 edge 更新。
- **讀取**的 `prdata` 是一個 flop，在 SETUP phase 那一拍 (`apb_rd_setup = psel && !penable && !pwrite`) 結束的 edge 載入，整個 ACCESS phase 保持穩定。讀到的是 SETUP 那一拍的暫存器值。這樣 `prdata` 直接由 flop 驅動，沒有從 `paddr` 到 `prdata` 的組合路徑。
- `pstrb` 逐 byte 決定哪些 byte 要寫：寫入的結果 = `(舊值 & ~(可寫遮罩 & byte 遮罩)) | (新值 & 可寫遮罩 & byte 遮罩)`。唯讀 (RO) 的位元不論寫什麼都不變。
- `paddr` 只有 12 bit，bit[1:0] 被忽略 (一律以 [DW](learning_guide.md#g-dw) 對齊)。

**暫存器表** (規格第 10 節；位址相對於 bridge 的 base)：

| Offset | 名稱 | 欄位 (bit) | 型別 | Reset | 說明 |
|---|---|---|---|---|---|
| `0x000` | `ID` | 31:0 | RO | `5043_4158` | ASCII "PCAX" (`50`=P、`43`=C、`41`=A、`58`=X) |
| `0x004` | `VERSION` | 31:0 | RO | `0002_0000` | Stage 2，版本 0 |
| `0x008` | `CTRL` | `OB_EN` [0]、`IB_EN` [1]、[`MRRS`](learning_guide.md#g-mrrs) [10:8]、`CNT_CLR` [31] | RW / RW / RW / W1S | 0 | `OB_EN=0` 時 S_AXI 一律 [`SLVERR`](#g-resp)；`IB_EN=0` 時 [inbound](#g-outbound-inbound) 寫入丟棄、讀取回 [`IB_ERR_RDATA`](#g-ib-err-rdata)；`MRRS` 見下文；`CNT_CLR` 寫 1 清除所有計數器、讀回 0，而且要 `pstrb[3]=1` 才生效 |
| `0x00C` | `STATUS` | `LINK_UP` [0]、`MEM_EN` [1]、`BUS_MASTER_EN` [2]、`MPS` [6:4]、`OB_IDLE` [8]、`IB_IDLE` [9]、`COMPLETER_ID` [31:16] | RO | — | 直接反映 TL 的 `link_up`、`cfg_mem_en`、`cfg_bus_master_en`、`cfg_mps`、`cfg_completer_id`，以及 bridge 自己兩個方向是否閒置 |
| `0x010` | `INT_STATUS` | 21:0 | W1C | 0 | Sticky 事件，寫 1 清除 (A6 詳述各位元) |
| `0x014` | `INT_ENABLE` | 21:0 | RW | 0 | 1 = 該事件可以觸發 `irq` |
| `0x018` / `0x01C` | [`OB_ERR_ADDR`](#g-ob-err) / `OB_ERR_INFO` | — | RO / `VALID` W1C | 0 | 第一個 outbound 錯誤的位址、方向、錯誤碼、AXI ID ([A6](#a6-錯誤回報-decerr--slverr-int_status-irq)) |
| `0x020` / `0x024` | `IB_ERR_ADDR` / `IB_ERR_INFO` | — | RO / `VALID` W1C | 0 | 第一個 inbound 錯誤 ([A4](#a4-inbound-host-存取-bar0---m_axi)、[A6](#a6-錯誤回報-decerr--slverr-int_status-irq)) |
| `0x028` | `IB_BASE` | 31:12 | RW | 0 | Inbound 轉換的 base。低 12 bit (= `BAR0_SIZE_LOG2`) RO 0 |
| `0x02C` | `IB_ERR_RDATA` | 31:0 | RW | `FFFF_FFFF` | Inbound 讀取出錯或 `IB_EN=0` 時回給 Host 的資料 |
| `0x030` | [`IB_AXI_ATTR`](#g-cache-prot) | `PROT` [2:0]、`CACHE` [7:4] | RW | `PROT=010`、`CACHE=0000` | M_AXI 的 `AxPROT` / `AxCACHE`。預設 non-secure ([A4](#a4-inbound-host-存取-bar0---m_axi)) |
| `0x040`～`0x05C` | `CNT_*` (8 個) | 31:0 | RO | 0 | 已回 B 的寫入 [burst](#g-burst) 數、已送出的 MWr 數、讀取 burst 數、[MRd](learning_guide.md#g-mrd) 數、收到的 completion 數、inbound 寫 / 讀數、錯誤 response 數 |
| `0x100 + 0x20×n` | `ATU_CTRL` | `EN` [0] | RW | 0 | 視窗 n 致能 |
| `+0x04` | `ATU_AXI_BASE` | 31:12 | RW | 0 | 視窗起點 (SoC 位址)，低 12 bit RO 0 |
| `+0x08` | `ATU_AXI_LIMIT` | 31:12 | RW | 0 | 視窗最後一個 [4KB](#g-4kb-boundary) page (含)，低 12 bit **讀回 `FFF`** |
| `+0x0C` | `ATU_PCIE_BASE_LO` | 31:12 | RW | 0 | PCIe 位址 [31:12]，低 12 bit RO 0 |
| `+0x10` | `ATU_PCIE_BASE_HI` | 31:0 | RW | 0 | PCIe 位址 [63:32] |

**W1C 與 sticky 狀態位元**：`INT_STATUS` 的每個位元在事件發生時設 1，之後一直保持 (sticky)，直到軟體對該位元寫 1 才清除 (Write-1-to-Clear)；寫 0 不影響。W1C 的好處是軟體可以「讀到什麼就寫回什麼」，只清掉自己處理過的位元，不會誤清讀取之後才發生的新事件。同一拍「新事件」和「W1C 清除」同時發生時，設定優先 (新事件不會遺失)。W1C 也受 `pstrb` 遮罩：只清除 `pstrb` 對應 byte 裡的位元 (R-7)。`irq = |(INT_STATUS & INT_ENABLE)`，是 level、active-high 的訊號，給 **SoC 本地**的 interrupt controller，不是 PCIe 的 MSI / INTx。`INT_STATUS.LINK_UP` (bit 1) 在 `link_up` 0→1 時設定，reset 後 `link_up` 的上一拍值視為 0，所以 reset 後第一次 link up 也會設定 (R-5)。

**ATU (Address Translation Unit)**：SoC 的位址是 32 bit，PCIe 的 Memory 位址是 64 bit，而且 Host 那邊的記憶體位址和 SoC 毫無關係。ATU 把 SoC 位址空間裡的幾段「視窗」對應到 PCIe 位址空間。共 `ATU_NUM` = 4 個視窗，每個視窗以 4KB 為單位：

```
hit[n]    = EN[n] && (addr[31:12] >= AXI_BASE[n][31:12]) && (addr[31:12] <= AXI_LIMIT[n][31:12])
pcie_addr = {PCIE_BASE[n][63:12] + (addr[31:12] - AXI_BASE[n][31:12]), addr[11:0]}
```

- 多個視窗同時命中時，**編號最小的優先**。`AXI_LIMIT < AXI_BASE` 的視窗永遠不命中。沒有任何視窗命中就是 ATU miss：寫入回 `DECERR`、讀取每拍 `DECERR`，不產生任何 [TLP](learning_guide.md#g-tlp) ([A6](#a6-錯誤回報-decerr--slverr-int_status-irq))。
- 寫入和讀取各有一份查表 (`u_atu_wr`、`u_atu_rd`)，共用同一組視窗暫存器。查表是純組合邏輯，在 AW / AR **握手那一拍**用 `awaddr` / `araddr` 查，轉換後的位址隨交易鎖存。之後改 ATU 暫存器不影響已經接受的交易。
- 因為 `AXI_BASE`、`PCIE_BASE` 的低 12 bit 都是 0，轉換只換 page number、不動 page 內的 offset。AXI 規定 burst 不得跨 4KB，所以轉換後一定落在同一個 PCIe 4KB page 內，bridge 不需要另外做 PCIe 的 4KB 切割；命中判斷也只要看起始位址。
- 轉換後的位址高 32 bit 不是 0 時，TL 自動送 4DW header；是 0 時送 3DW header (PCIe 規定 4GB 以下的位址要用 3DW 格式，見 Stage 1 [L2](learning_guide.md#l2-completer-rc-讀寫-bar0-mwr--mrd--cpld) 的 3DW / 4DW header)。
- 安全的更新方法：**先清 `EN` → 改 base / limit / PCIe base → 再設 `EN`**。5 個暫存器不是同時更新的，`EN=1` 時改到一半的組合會被查表用到。其他視窗和進行中的交易不受影響，不需要關 `CTRL.OB_EN`。

TB 的預設視窗 (`pcie_axi_cfg` 的建構子，所有 test 共用，VCS 上相同)：

| 視窗 | AXI 範圍 | PCIe 起點 | 大小 | header |
|---|---|---|---|---|
| 0 | `8000_0000`～`8000_FFFF` | `0000_0000_1000_0000` | 64KB | 3DW |
| 1 | `8001_0000`～`8001_FFFF` | `0000_0001_2000_0000` | 64KB | 4DW (高於 4GB) |
| 2 | `9000_0000`～`9000_3FFF` | `0000_0000_4000_0000` | 16KB | 3DW |
| 3 | `A000_0000`～`A0FF_FFFF` | `0000_0002_0000_0000` | 16MB | 4DW |

**STATUS：從 SoC 這邊看 TL 的設定**：`STATUS` 把 TL 的 `cfg_*` 原樣讀出來。這些值是 Host 在列舉時寫進 config space 的 (Stage 1 [L1](learning_guide.md#l1-configuration-與-enumeration))：`MEM_EN` / `BUS_MASTER_EN` 來自 Command register (offset 0x04) 的 bit1 / bit2，`MPS` 是生效的 Max_Payload_Size ([Device Control](learning_guide.md#g-devctl) bit[7:5] 和 `MPS_SUPPORTED` 取小)，`COMPLETER_ID` 是 TL 從 CfgWr0 擷取的 `{Bus, Device, Function}`。SoC 軟體初始化時要先等 `LINK_UP`、`MEM_EN`、`BUS_MASTER_EN` 都是 1：BME=0 時 TL 不接受任何請求 (`req_ready=0`)，outbound 交易只會得到 `SLVERR` ([A7](#a7-link-down-與-bus-master-enable))。Outbound 寫入路徑在 AW 握手時取樣 `cfg_mps`，決定這個 burst 的 MWr 最長多長 ([A2](#a2-outbound-寫入-aww---mwr-wstrb-切段-mps-early-b))。

**為什麼要有 `CTRL.MRRS` (G-06 / 開放決策 D-01)**：PCIe 規定 [Requester](learning_guide.md#g-requester-completer) 送出的 MRd 長度不能超過 Device Control bit[14:12] 的 Max_Read_Request_Size (MRRS，編碼和 MPS 一樣：`000`=128B、`001`=256B … `101`=4096B)，讓系統軟體限制單一讀取請求的大小。Stage 1 的 TL 有解碼這個欄位 (`mrrs = devctl_q[14:12]`)，但沒有接到任何模組，也沒有輸出 port (G-06，Stage 1 [L3](learning_guide.md#l3-completion-拆分-mps--rcb--byte-count--lower-address)、[L4](learning_guide.md#l4-requester-應用端發出-mwr--mrd-與-tag-管理) 都提過)。Bridge 要把 AXI 讀取切成合法長度的 MRd，就必須知道 MRRS，可是在「不修改 Stage 1 檔案」的規則下，它從 port 上拿不到。規格比較了四個選項 (6.4)，決定採用 (a)：bridge 自己有一個 `CTRL.MRRS` 暫存器，由 SoC 軟體設成不大於 Host 設定的值；reset 值 `000` (128B) 是最小的編碼，在任何 Host 設定下都合法。代價是 Host 改了 Device Control，bridge 不會自動跟上。另外用一個 bind 進 `pcie_tl_top` 的 SVA (`a_mrd_len_mrrs`) 檢查送進 TL requester 介面的每個 MRd 請求 (`req_valid && !req_wr` 時的 `req_len`) 不超過 TL **內部**真正的 `mrrs`：模擬時軟體設錯會被抓到，RTL 仍然可以合成。`CTRL.MRRS` 在 AR 握手時取樣，讀取路徑另外把每個 MRd 限制在 256 DW 以內 ([A3](#a3-outbound-讀取-ar---mrd-mrrs-cpld-組回-依-ar-順序回-r))。TB 列舉時不改 Host 的 MRRS (Device Control reset 值 `2810h` 的 bit[14:12] = `010` = 512B)，所以初始化把 `CTRL.MRRS` 設成 `010`。

**軟體初始化順序** (規格 10.4；TB 的 `pcie_axi_init_seq` 照做)：
1. 輪詢 `STATUS`，等 `LINK_UP`、`MEM_EN`、`BUS_MASTER_EN` 都是 1 (Host 列舉完成)。
2. 依序設定每個 ATU 視窗 (每個視窗先清 `EN`，最後才設 `EN`)，再設 `IB_BASE`、`IB_AXI_ATTR`、`IB_ERR_RDATA`。TB 另外檢查 `IB_BASE` 的範圍沒有被任何致能的視窗解碼 (不得 loopback，規格 11.4)。
3. 設 `CTRL.MRRS`。
4. 清 `INT_STATUS` (寫全 1)、設 `INT_ENABLE`。順序很重要：reset 後 `INT_STATUS.LINK_UP` 已經是 1，如果先開 enable 再清，`irq` 會馬上拉起來。
5. 最後設 `CTRL.OB_EN = 1`、`IB_EN = 1`。在這之前 S_AXI 的交易一律 `SLVERR`，Host 對 BAR0 的讀取拿到 `IB_ERR_RDATA`。

**這個 bridge 相對真實產品的簡化**：`pprot` 被忽略，所有暫存器不分 secure / privileged；沒有 wait state，也不會回 `pslverr`；`OB_ERR_*` / `IB_ERR_*` 只記錄第一個錯誤；MRRS 要靠軟體同步 (D-01)；沒有 CDC，APB 和 AXI 用同一個時脈。

### 真實例子

以下時間、資料都來自 Verilator 跑 seed 1 的結果 (`clk` 週期 4 ns，列表的讀法見[怎麼使用](#怎麼使用)的「怎麼讀課文的列表」)。例 1～4 是 `pcie_axi_wr_smoke_test` 的初始化段，例 5、6 是 `pcie_axi_reg_test`，兩個 test 都是 TEST PASSED。

**關於 VCS 上的數值**：APB 寫入的值、ATU 設定、AXI 位址由 sequence 固定，VCS 上相同；但時間點不同 (列舉的時間、APB 傳輸之間隨機的 IDLE 拍都會變)，`awcache` / `awprot` 這類隨機屬性也不同。在 Verdi 裡不要找時間，改找事件：APB 在 `paddr` 上用 Search Value 找課文的位址 (例如 `00c`、`12c`)，確認那一拍 `psel=1`、`penable=1` 就是 ACCESS phase；AXI 在 `awaddr` 找 `80011e02`，確認 `awvalid && awready`；link 在 `tx_data` 找 `60000028`，確認 `tx_sop=1`。

**例 1：初始化的第一步，APB 讀 STATUS (`dut.u_regs`，每拍列出)**

```
      1030ns psel=0 penable=0 pwrite=0 paddr=000 apb_rd_setup=0 apb_wr=0 rd_mux=50434158 prdata=00000000
      1034ns psel=1 penable=0 pwrite=0 paddr=00c apb_rd_setup=1 apb_wr=0 rd_mux=01000317 prdata=00000000
      1038ns psel=1 penable=1 pwrite=0 paddr=00c apb_rd_setup=0 apb_wr=0 rd_mux=01000317 prdata=01000317
      1042ns psel=1 penable=0 pwrite=1 paddr=100 apb_rd_setup=0 apb_wr=0 rd_mux=00000000 prdata=01000317
      1046ns psel=1 penable=1 pwrite=1 paddr=100 apb_rd_setup=0 apb_wr=1 rd_mux=00000000 prdata=01000317
```

- 1034 ns 那一行是 SETUP phase (`psel=1 penable=0`)：`apb_rd_setup=1`，組合邏輯的讀取多工器 `rd_mux` 已經選到 `STATUS` 的值 `01000317`。這個 edge 把它載入 `prdata`。
- 1038 ns 那一行是 ACCESS phase (`penable=1`)：`prdata` 已經是 `01000317`，master 在這個 edge 取走。在 nWave 上，`prdata` 是在 1034 ns 那個 edge 跳變的，`psel` 則是 1031 ns (1030 ns 的 edge 之後 1 ns) 由 TB 拉高。
- 1042 ns 緊接著是下一筆 (寫 `ATU_CTRL` of 視窗 0) 的 SETUP，中間沒有 IDLE 拍：`psel` 保持 1、`penable` 回到 0。1046 ns 是它的 ACCESS，`apb_wr=1`。
- 寫入的那一拍 `prdata` 不變 (`01000317`)，因為 `prdata` 只在讀取的 SETUP 載入。所以不要在寫入的 ACCESS phase 看 `prdata`。

`STATUS = 01000317` 的解碼：

| Bit | 欄位 | 值 | 來源 |
|---|---|---|---|
| 31:16 | `COMPLETER_ID` | `0100` | `cfg_completer_id` = Bus 01、Dev 0、Func 0 (列舉的 CfgWr0 擷取，Stage 1 [L1](learning_guide.md#l1-configuration-與-enumeration)) |
| 9 / 8 | `IB_IDLE` / `OB_IDLE` | 1 / 1 | 兩個方向都沒有進行中的交易 |
| 6:4 | `MPS` | `001` | `cfg_mps` = 256B (Host 寫 Device Control `2830h`) |
| 2 / 1 / 0 | `BUS_MASTER_EN` / `MEM_EN` / `LINK_UP` | 1 / 1 / 1 | Command = `0006h` 之後的 `cfg_bus_master_en`、`cfg_mem_en`，以及 `link_up` |

`0100_0000 + 0300 + 0010 + 0007 = 0100_0317`。三個條件都已經成立，所以 `pcie_axi_init_seq` 的輪詢只讀了這一次就往下走。

**例 2：APB 寫 ATU 視窗 1 的 `PCIE_BASE_LO` 與 `PCIE_BASE_HI` (`dut.u_regs`，每拍列出)**

```
      1122ns psel=1 penable=1 pwrite=1 paddr=128 pwdata=8001ffff pstrb=f apb_wr=1 a_atu=1 a_win=1 a_atu_off=008 atu_en_q=1 atu_plo_q=00000000000000010000 atu_phi_q=...00000000
      1126ns psel=1 penable=0 pwrite=1 paddr=12c pwdata=20000000 pstrb=f apb_wr=0 a_atu=1 a_win=1 a_atu_off=00c atu_en_q=1 atu_plo_q=00000000000000010000 atu_phi_q=...00000000
      1130ns psel=1 penable=1 pwrite=1 paddr=12c pwdata=20000000 pstrb=f apb_wr=1 a_atu=1 a_win=1 a_atu_off=00c atu_en_q=1 atu_plo_q=00000000000000010000 atu_phi_q=...00000000
      1134ns psel=1 penable=0 pwrite=1 paddr=130 pwdata=00000001 pstrb=f apb_wr=0 a_atu=1 a_win=1 a_atu_off=010 atu_en_q=1 atu_plo_q=00000000002000010000 atu_phi_q=...00000000
      1138ns psel=1 penable=1 pwrite=1 paddr=130 pwdata=00000001 pstrb=f apb_wr=1 a_atu=1 a_win=1 a_atu_off=010 atu_en_q=1 atu_plo_q=00000000002000010000 atu_phi_q=...00000000
      1142ns psel=1 penable=0 pwrite=1 paddr=120 pwdata=00000001 pstrb=f apb_wr=0 a_atu=1 a_win=1 a_atu_off=000 atu_en_q=1 atu_plo_q=00000000002000010000 atu_phi_q=...100000000
      1146ns psel=1 penable=1 pwrite=1 paddr=120 pwdata=00000001 pstrb=f apb_wr=1 a_atu=1 a_win=1 a_atu_off=000 atu_en_q=1 atu_plo_q=00000000002000010000 atu_phi_q=...100000000
      1150ns psel=0 penable=0 pwrite=1 paddr=120 pwdata=00000001 pstrb=f apb_wr=0 a_atu=1 a_win=1 a_atu_off=000 atu_en_q=3 atu_plo_q=00000000002000010000 atu_phi_q=...100000000
```

(`atu_phi_q` 是 128 bit，前面的 0 省略。)

- 位址解碼：`paddr = 12c` → `a[11:8] = 1` 是 ATU 區、`a_win = a[7:5] = 1` 是視窗 1、`a_atu_off = a[4:0] = 00c` 是 `PCIE_BASE_LO`。
- `atu_plo_q` 是 `[3:0][19:0]`，每個視窗 5 個 hex digit，最右邊是視窗 0。1130 ns 那個 edge 寫入之後 (1134 ns 那一行)，從右數第二組變成 `20000`，也就是視窗 1 的 PCIe 位址 [31:12] = `20000` → `2000_0000`。最右邊的 `10000` 是先前寫好的視窗 0 (`1000_0000`)。
- 1138 ns 寫 `PCIE_BASE_HI = 1`，1142 ns 那一行 `atu_phi_q` 的視窗 1 (bit[63:32]) 變成 1。視窗 1 的 PCIe base = `0000_0001_2000_0000`。
- 1146 ns 寫 `ATU_CTRL = 1`，1150 ns 那一行 `atu_en_q` 從 `1` 變成 `3`：視窗 1 是在 base / limit / PCIe base 都寫好之後最後才致能的。

**例 3：初始化全貌 (`p_if`，只列 ACCESS phase：`--when psel,penable`)**

```
      1038ns pwrite=0 paddr=00c prdata=01000317        STATUS: link up, MSE, BME
      1046ns pwrite=1 paddr=100 pwdata=00000000        視窗 0: EN=0
      1054ns pwrite=1 paddr=104 pwdata=80000000               AXI_BASE
      1066ns pwrite=1 paddr=108 pwdata=8000ffff               AXI_LIMIT
      1074ns pwrite=1 paddr=10c pwdata=10000000               PCIE_BASE_LO
      1082ns pwrite=1 paddr=110 pwdata=00000000               PCIE_BASE_HI
      1094ns pwrite=1 paddr=100 pwdata=00000001               EN=1
      1102ns ... 1146ns  paddr=120..130, 120                 視窗 1 (同上 6 筆，中間 4 筆依序 80010000 / 8001ffff / 20000000 / 00000001)
      1158ns ... 1202ns  paddr=140..150, 140                 視窗 2 (90000000 / 90003fff / 40000000 / 00000000)
      1214ns ... 1262ns  paddr=160..170, 160                 視窗 3 (a0000000 / a0ffffff / 00000000 / 00000002)
      1270ns pwrite=1 paddr=028 pwdata=40000000        IB_BASE
      1282ns pwrite=1 paddr=030 pwdata=00000002        IB_AXI_ATTR: CACHE=0000, PROT=010
      1290ns pwrite=1 paddr=02c pwdata=ffffffff        IB_ERR_RDATA
      1298ns pwrite=1 paddr=008 pwdata=00000200        CTRL: MRRS=010 (512B), OB_EN=IB_EN=0
      1306ns pwrite=1 paddr=010 pwdata=003fffff        INT_STATUS: W1C 全部
      1314ns pwrite=1 paddr=014 pwdata=003fffff        INT_ENABLE: 全部致能
      1322ns pwrite=1 paddr=008 pwdata=00000203        CTRL: MRRS=010, IB_EN=1, OB_EN=1
```

同一段時間 `dut.u_regs` 的狀態 (`--change`，只列有變化的拍)：

```
       118ns link_up=1 cfg_mem_en=0 cfg_bus_master_en=0 cfg_mps=0 cfg_completer_id=0000 ob_en=0 ib_en=0 mrrs=0 atu_en=0 int_status_q=000000 int_enable_q=000000 irq=0
       122ns link_up=1 cfg_mem_en=0 cfg_bus_master_en=0 cfg_mps=0 cfg_completer_id=0000 ob_en=0 ib_en=0 mrrs=0 atu_en=0 int_status_q=000002 int_enable_q=000000 irq=0
       294ns link_up=1 cfg_mem_en=0 cfg_bus_master_en=0 cfg_mps=0 cfg_completer_id=0100 ob_en=0 ib_en=0 mrrs=0 atu_en=0 int_status_q=000002 int_enable_q=000000 irq=0
       894ns link_up=1 cfg_mem_en=0 cfg_bus_master_en=0 cfg_mps=1 cfg_completer_id=0100 ob_en=0 ib_en=0 mrrs=0 atu_en=0 int_status_q=000002 int_enable_q=000000 irq=0
      1010ns link_up=1 cfg_mem_en=1 cfg_bus_master_en=1 cfg_mps=1 cfg_completer_id=0100 ob_en=0 ib_en=0 mrrs=0 atu_en=0 int_status_q=000002 int_enable_q=000000 irq=0
      1098ns ... atu_en=1      (1094 ns 寫視窗 0 的 EN)
      1150ns ... atu_en=3
      1206ns ... atu_en=7
      1266ns ... atu_en=f
      1302ns ... mrrs=2 atu_en=f int_status_q=000002 int_enable_q=000000 irq=0
      1310ns ... mrrs=2 atu_en=f int_status_q=000000 int_enable_q=000000 irq=0
      1318ns ... mrrs=2 atu_en=f int_status_q=000000 int_enable_q=3fffff irq=0
      1326ns ... ob_en=1 ib_en=1 mrrs=2 atu_en=f int_status_q=000000 int_enable_q=3fffff irq=0
```

- 118 ns `link_up` 變 1，下一行 (122 ns) `INT_STATUS.LINK_UP` (bit 1) 就設定了：`link_q=0`、`link_up=1` 的那個 edge 產生 `int_set[1]`。
- 294 / 894 / 1010 ns 是 Stage 1 [L1](learning_guide.md#l1-configuration-與-enumeration) 看過的三件事 (擷取 Bus/Dev、寫 MPS、寫 Command)，這次從 bridge 的 `u_regs` 輸入看到；它們決定了例 1 讀到的 `STATUS`。
- 1306 ns 的 W1C 把 `int_status_q` 從 `000002` 清成 0 (1310 ns 那一行)，之後才在 1314 ns 開 `INT_ENABLE`，所以 `irq` 一直是 0。
- 1322 ns 寫 `CTRL = 00000203` 的那個 edge 之後 `ob_en=1`。log 的 `[AXI_INIT]` 印在 `@ 1322000`，就是這一筆。TB 在 1327 ns 拉起第一個 `awvalid`，1330 ns 那個 edge 就握手了 (例 4)。
- 寫入 `ATU_AXI_LIMIT = 8000ffff` 時，暫存器只存 bit[31:12] (`8000F`)；讀回時低 12 bit 填 `FFF`，所以讀回來仍然是 `8000ffff` (reg_test 在 12486 ns 讀回 `8000ffff`)。

**例 4：一個真實位址的 ATU 轉換，從 AW 到 link**

wr_smoke 的第一個 burst 是 `AWID=5`、`AWADDR=8001_1E02`、`AWLEN=3b` (60 拍)、`AWSIZE=2` (4 byte)、`AWBURST=1` (INCR)：

```
# s_if --when awvalid,awready
      1330ns awid=0005 awaddr=80011e02 awlen=3b awsize=2 awburst=1 awcache=8 awprot=1
      1650ns awid=0009 awaddr=80000400 awlen=0f awsize=2 awburst=1 awcache=a awprot=3
# dut.u_atu_wr (組合邏輯，每拍列出)
      1326ns addr=00000000 w_hit=0 hit=0 hit_idx=0 pcie_addr=0000000000000000
      1330ns addr=80011e02 w_hit=2 hit=1 hit_idx=1 pcie_addr=0000000120001e02
# dut.u_ob_wr
      1330ns s_axi_awvalid=1 s_axi_awready=1 aw_fire=1 aw_rej=0 stg_vld=0 stg_pcie=0000000000000000 stg_mps_dw=020
      1334ns s_axi_awvalid=0 s_axi_awready=0 aw_fire=0 aw_rej=0 stg_vld=1 stg_pcie=0000000120001e02 stg_mps_dw=040
```

| 步驟 | 值 | 說明 |
|---|---|---|
| `addr[31:12]` | `80011` | AW 的 page number |
| 哪個視窗命中 | `w_hit = 0010` (二進位) → 視窗 1 | 視窗 0 是 `80000`～`8000F`，不含 `80011`；視窗 1 是 `80010`～`8001F` |
| `addr[31:12] - AXI_BASE[1]` | `80011 - 80010 = 1` | 視窗內第 1 個 page |
| `PCIE_BASE[1][63:12] + 1` | `0000_0001_20000 + 1 = 0000_0001_20001` | |
| 接回 `addr[11:0]` | `0000_0001_2000_1E02` | `pcie_addr`，和 `u_atu_wr` 的輸出一致 |

- `u_atu_wr` 是純組合邏輯，輸入就是 `s_axi_awaddr` (不管 `awvalid`)。1326 ns 那一行 `awaddr` 還是 0 (TB 在 1327 ns 才把新位址放上去)。結果只有在 `aw_fire` 那一拍 (1330 ns) 才有意義，這個 edge 把它鎖進 `stg_pcie` (1334 ns 那一行)。
- `aw_rej=0` (`OB_REJ_NONE`)：`OB_EN=1`、INCR、`AWSIZE=2`、不跨 4KB (`awaddr[11:0] = 0xE02`，`addr[11:2] = 0x380 = 896`，`896 + 59 = 955 ≤ 1023`；最後一拍在 `0xE00 + 59×4 = 0xEEC`)、ATU 命中，五項檢查都通過。
- 同一個 edge 也鎖住了這個 burst 的 MPS：`stg_mps_dw` 從 reset 值 `020` (32 DW) 變成 `040` (64 DW = 256B)，來自 `cfg_mps = 1`。
- `awcache=8`、`awprot=1` 是 TB 隨機給的，bridge 不使用 (VCS 上會是別的值)。

轉換後的位址一路到 link (詳細的[切段](#g-segment)是 A2 的內容，這裡只看位址)：

```
# req_if --when req_valid,req_ready (第一段)
      1522ns req_wr=1 req_addr=0000000120001e00 req_len=028 req_first_be=c req_last_be=f req_tag=00
# link_if --when tx_valid,tx_ready (第一個 MWr 的 header 與第一個 payload DW)
      1694ns tx_sop=1 tx_eop=0 tx_data=60000028
      1702ns tx_sop=0 tx_eop=0 tx_data=010000fc
      1706ns tx_sop=0 tx_eop=0 tx_data=00000001
      1710ns tx_sop=0 tx_eop=0 tx_data=20001e00
      1714ns tx_sop=0 tx_eop=0 tx_data=3fbac94a
# 視窗 0 的 burst (AWADDR 8000_0400) 的 MWr
      2082ns tx_sop=1 tx_eop=0 tx_data=40000010
      2086ns tx_sop=0 tx_eop=0 tx_data=010000ff
      2090ns tx_sop=0 tx_eop=0 tx_data=10000400
```

| TLP | DW | 欄位 | Bits | 值 | 意義 |
|---|---|---|---|---|---|
| 視窗 1 MWr | DW0 `60000028` | [Fmt / Type](learning_guide.md#g-fmt-type) | 31:29 / 28:24 | `011` / `00000` | 4DW header 帶資料 → MWr 4DW |
| | | [Length](learning_guide.md#g-length) | 9:0 | `028` = 40 | 40 DW (段長由 MPS 與 [WSTRB](#g-wstrb) 決定，A2) |
| | DW1 `010000fc` | Requester ID / [Tag](learning_guide.md#g-tag) | 31:16 / 15:8 | `0100` / `00` | Requester ID = `cfg_completer_id` (Stage 1 [L4](learning_guide.md#l4-requester-應用端發出-mwr--mrd-與-tag-管理)) |
| | | [Last BE](learning_guide.md#g-be) / First BE | 7:4 / 3:0 | `1111` / `1100` | `AWADDR[1:0] = 2`，第一個 DW 只寫 byte 2、3 |
| | DW2 `00000001` | Address [63:32] | 31:0 | `00000001` | 來自 `ATU_PCIE_BASE_HI` |
| | DW3 `20001e00` | Address [31:2] | 31:2 | `20001e00` | `pcie_addr` 對齊到 DW (`...1E02` → `...1E00`) |
| 視窗 0 MWr | DW0 `40000010` | Fmt / Length | 31:29 / 9:0 | `010` / 16 | 3DW header 帶資料，16 DW |
| | DW2 `10000400` | Address [31:2] | 31:2 | `10000400` | `8000_0400` → `0000_0000_1000_0400`，高 32 bit 為 0 所以用 3DW |

**例 5：W1C 與 `pstrb` (`pcie_axi_reg_test`，`dut.u_regs`，只列 ACCESS phase 與清除後的那一拍)**

reg_test 在初始化之前檢查 `INT_STATUS`。這時只有 `LINK_UP` (bit 1) 是 1，`INT_ENABLE = 0`：

```
     11858ns psel=1 penable=1 pwrite=0 paddr=010 pwdata=00000000 pstrb=0 int_status_q=000002 int_clr=000000 prdata=00000002
     11870ns psel=1 penable=1 pwrite=1 paddr=010 pwdata=003fffff pstrb=e int_status_q=000002 int_clr=3fff00 prdata=00000002
     11878ns psel=1 penable=1 pwrite=0 paddr=010 pwdata=00000000 pstrb=0 int_status_q=000002 int_clr=000000 prdata=00000002
     11886ns psel=1 penable=1 pwrite=1 paddr=010 pwdata=00000001 pstrb=f int_status_q=000002 int_clr=000001 prdata=00000002
     11894ns psel=1 penable=1 pwrite=0 paddr=010 pwdata=00000000 pstrb=0 int_status_q=000002 int_clr=000000 prdata=00000002
     11902ns psel=1 penable=1 pwrite=1 paddr=010 pwdata=003fffff pstrb=f int_status_q=000002 int_clr=3fffff prdata=00000002
     11906ns psel=0 penable=0 pwrite=1 paddr=010 pwdata=003fffff pstrb=f int_status_q=000000 int_clr=000000 prdata=00000002
     11914ns psel=1 penable=1 pwrite=0 paddr=010 pwdata=00000000 pstrb=0 int_status_q=000000 int_clr=000000 prdata=00000000
```

| 時間 | 動作 | `int_clr` | 結果 |
|---|---|---|---|
| 11870 ns | 寫 `003fffff`，`pstrb = 1110` | `3fff00`：byte 0 被遮掉 | bit 1 在 byte 0，不清，仍是 `000002` |
| 11886 ns | 寫 `00000001`，`pstrb = 1111` | `000001` | 只清 bit 0 (本來就是 0)，bit 1 不受影響：寫 0 的位元不變 |
| 11902 ns | 寫 `003fffff`，`pstrb = 1111` | `3fffff` | 這個 edge 之後 (11906 ns 那一行) 變成 0，11914 ns 讀回 `00000000` |

**例 6：`irq` = `INT_STATUS & INT_ENABLE` (`pcie_axi_reg_test`，`INT_ENABLE` 的 walking 1 / 0)**

reg_test 對 `INT_ENABLE` 做 walking 1、0 時，`INT_STATUS.LINK_UP` 還沒被清掉 (例 5 在更後面)：

```
# dut.u_regs --when apb_wr
      1466ns paddr=014 pwdata=00000001 pstrb=f
      1490ns paddr=014 pwdata=fffffffe pstrb=f
      1506ns paddr=014 pwdata=00000002 pstrb=f
      1526ns paddr=014 pwdata=fffffffd pstrb=f
# dut.u_regs --change
      1462ns int_status_q=000002 int_enable_q=000000 irq=0
      1470ns int_status_q=000002 int_enable_q=000001 irq=0
      1494ns int_status_q=000002 int_enable_q=3ffffe irq=1
      1510ns int_status_q=000002 int_enable_q=000002 irq=1
      1530ns int_status_q=000002 int_enable_q=3ffffd irq=0
```

- 寫 `fffffffe` 讀回 `3ffffe`：`INT_ENABLE` 只有 22 bit (21:0)，bit 31:22 不存在。
- `irq` 只在 `INT_ENABLE` 的 bit 1 為 1 時 (`3ffffe`、`000002`) 是 1，因為 `INT_STATUS` 只有 bit 1 是 1。`irq` 是組合邏輯，和 `int_enable_q` 在同一個 edge 之後改變。
- 這也是為什麼初始化要先清 `INT_STATUS` 再開 `INT_ENABLE` (例 3)。

### 在波形上觀察

1. 每一筆 APB 傳輸都是 SETUP 一拍 (`psel=1 penable=0`) 加 ACCESS 一拍 (`psel=1 penable=1`)，`pready` 從頭到尾都是 1。連續的傳輸之間有時有 IDLE 拍 (`psel=0`)，那是 TB 的 `idle_pct` 隨機插的 (例如 wr_smoke 在 1054 ns 和 1066 ns 兩筆 ACCESS 之間，1058 ns 那一行 `psel=0`)，不影響內容；VCS 上 IDLE 出現的位置會不同。
2. 讀取：`prdata` 在 SETUP 那一拍結束的 edge 就變了，ACCESS 那一拍保持不變 (例 1)。寫入：暫存器在 ACCESS 那一拍結束的 edge 更新，所以新值出現在 ACCESS 的下一行 (例 2：1130 ns 寫、1134 ns 出現)。
3. 讀取時 `pstrb = 0`，`pwdata = 0` (APB4 規定讀取時 `pstrb` 必須是 0，`apb_if` 有一條 SVA 檢查)。`pprot` 一律是 `010`，bridge 不使用。
4. `INT_STATUS.LINK_UP` 在 `link_up` 上升後一拍就是 1，而且一直保持到 W1C (例 3 的 122 ns～1306 ns、例 5)。
5. ATU 的四個 `EN` 依序在每個視窗的最後一筆寫入之後才變 1 (`atu_en` 1→3→7→f)。
6. `CTRL.OB_EN` 是初始化的最後一筆。在 wr_smoke 裡第一個 AW 緊接著就握手，AW 握手那一拍 `u_atu_wr.pcie_addr` 是轉換後的位址，下一拍出現在 `u_ob_wr.stg_pcie` (例 4)。
7. 同一個 AW 握手的 edge 也鎖住 `cfg_mps` (`stg_mps_dw = 040`)。之後 Host 再改 MPS，不影響已經接受的 burst。
8. 視窗 1 (PCIe base 高於 4GB) 的 MWr 是 4DW header (`tx_data[31:24] = 60`)，視窗 0 的是 3DW (`40`)。DW2 / DW3 (或 3DW 的 DW2) 的位址就是 `pcie_addr` 對齊到 DW。
9. 結尾 (`settle` 之後) 的檢查會讀一次 `STATUS` 與 8 個計數器：wr_smoke 在 3790 ns 讀到 `CNT_OB_WR_BURST = 2`、3798 ns 讀到 `CNT_OB_MWR = 5`：2 個 AXI burst 變成 5 個 MWr (burst 1 在 MPS 256B 下是 4 個，burst 2 是 1 個)，這就是 [A2](#a2-outbound-寫入-aww---mwr-wstrb-切段-mps-early-b) 要看的切段。

### 對應 RTL

- `rtl/axi/pcie_axi_regs.sv:92-93`：`pready = 1`、`pslverr = 0`。`:129-130`：`apb_wr = psel && penable && pwrite`、`apb_rd_setup = psel && !penable && !pwrite`。`:131-135`：位址以 DW 對齊、`pstrb` 展開成 byte 遮罩 `bm`、ATU 區的解碼 (`a[11:8] == 1`、`a_win = a[7:5]`、`a_atu_off = a[4:0]`)。
- `rtl/axi/pcie_axi_regs.sv:137-140`：`merge()`，寫入結果 = 舊值與新值依「可寫遮罩 & byte 遮罩」合併，RO 位元與沒選到的 byte 不變。`:89`：`IB_BASE_WMASK`，低 `BAR0_SIZE_LOG2` bit 不可寫。
- `rtl/axi/pcie_axi_regs.sv:165-197`：所有暫存器的 reset 值 (`ib_err_rdata_q = FFFF_FFFF`、`ib_prot_q = 010`，其餘為 0)。
- `rtl/axi/pcie_axi_regs.sv:204-210`：`CTRL` 的寫入，`OB_EN` / `IB_EN` 在 byte 0、`MRRS` 在 byte 1。`:157`：`CNT_CLR` 要 `pstrb[3]`。`:222-231`：ATU 暫存器的寫入，base / limit / PCIe base low 只存 bit[31:12]。
- `rtl/axi/pcie_axi_regs.sv:144-154`：`int_set` (各子模組的事件、`link_up` 的兩個邊緣、TL 的 `err_*`) 與 `int_clr` (W1C，受 `bm` 遮罩)。`:235`：`int_status_q <= (int_status_q & ~int_clr) | int_set`，設定優先。`:323`：`irq = |(int_status_q & int_enable_q)`。
- `rtl/axi/pcie_axi_regs.sv:276-313`：讀取多工器 `rd_mux`。`:281`：`CTRL` 讀回 (`CNT_CLR` 讀 0)。`:282-283`：`STATUS` 的組成。`:307`：`ATU_AXI_LIMIT` 讀回時低 12 bit 填 `FFF`。`:315-318`：`prdata` 在 `apb_rd_setup` 那一拍載入。
- `rtl/axi/pcie_axi_atu.sv:25-28`：每個視窗的命中條件 `w_hit[n]`。`:30-41`：由最高編號往下掃，最後留下的是編號最小的命中視窗；`:38`：轉換公式。
- `rtl/axi/pcie_tl_axi_top.sv:419-439`：兩份 ATU 查表 (`u_atu_wr`、`u_atu_rd`) 共用 `atu_en/atu_axi_base/atu_axi_limit/atu_pcie_base`。`:471-476`：`u_ob_wr` 接 `ob_en`、`cfg_mps`、ATU。`:528-533`：`u_ob_rd` 接 `ob_en`、`mrrs`、ATU。`:740-744`：`u_regs` 的 `link_up` 與 `cfg_*` 直接來自 `u_tl`。
- `rtl/axi/pcie_axi_ob_wr.sv:115`：查表的輸入就是 `s_axi_awaddr`。`:119-127`：AW 的五項檢查，`:125` 是 ATU miss。`:411-419`：`aw_fire` 那一拍鎖住 `stg_pcie` (`:417`) 與 `stg_mps_dw` (`:418`)。`:453-455`：被拒絕的 burst 回 `SLVERR` / `DECERR`。
- `rtl/axi/pcie_axi_ob_rd.sv:175`：讀取的查表輸入是 `s_axi_araddr`。`:178`、`:197`：AR 握手時取樣 `CTRL.MRRS`，每個 MRd 最多 `min(32 << mrrs, 256)` DW。
- `rtl/pcie_tl_cfg_space.sv:75`：Device Control reset 值 `2810h` (MRRS = 512B)。`:183-184`：`mps` (上限檢查) 與 `mrrs`。`rtl/pcie_tl_top.sv:145`、`:221`：`mrrs` 只接到 cfg space 的輸出，沒有其他使用者 (G-06)。
- `tb/axi/sva/pcie_axi_tl_chk.sv:90-92`：D-01 的 bind SVA，送進 TL 的 MRd 請求 (`req_len`) 不得超過 TL 內部的 `mrrs`。
- `tb/axi/uvm/seq/pcie_axi_apb_seqs.sv:103-137`：初始化 sequence (`:108-111` 輪詢 `STATUS`、`:128` 設 MRRS、`:130-131` 先清 `INT_STATUS` 再設 `INT_ENABLE`、`:133` 最後開 `OB_EN` / `IB_EN`)；`:80-88`：設定一個 ATU 視窗，`EN` 最後寫。`tb/axi/uvm/common/pcie_axi_cfg.sv:188-193`：四個預設視窗；`:159-167`：`IB_BASE`、`MRRS` 等初始值。

### 練習

**練習 1**：在你的 `pcie_axi_wr_smoke_test` 波形找初始化的第一筆 APB 讀取 (`paddr = 00c`)，解出 `STATUS` 的每個欄位，並和 "11 TL errors / configuration" 群組的 `cfg_*` 對照。假設 Host 列舉時沒有寫 Device Control (MPS 維持 reset 值)，這一筆會讀到什麼？
<details><summary>答案</summary>

方法：`STATUS = {COMPLETER_ID[31:16], 6'b0, IB_IDLE[9], OB_IDLE[8], 1'b0, MPS[6:4], 1'b0, BME[2], MEM_EN[1], LINK_UP[0]}` (`pcie_axi_regs.sv:282-283`)。在 ACCESS phase (`psel && penable`) 看 `prdata`。
Verilator 例子 (1038 ns)：`01000317` → `COMPLETER_ID = 0100` (Bus 1 Dev 0 Func 0)、`IB_IDLE = OB_IDLE = 1`、`MPS = 001` (256B)、`BME = MEM_EN = LINK_UP = 1`，和同一時間的 `cfg_completer_id = 0100`、`cfg_mps = 1`、`cfg_mem_en = cfg_bus_master_en = 1` 一致。這些值由列舉決定，VCS 上應該相同。
如果沒有寫 Device Control，`cfg_mps = 0`，bit[6:4] = `000`，讀到 `01000307`。這時 outbound 寫入會以 128B 切 MWr (A2 的 `pcie_axi_wr_mps128_test` 就是讓 Host 把 MPS 設成 128B)。
</details>

**練習 2**：在 `pcie_axi_reg_test` 的波形找 `CTRL` (`paddr = 008`) 的 walking 0：寫 `fffffffe` 之後讀回什麼？寫 `fffffeff` 之後讀回什麼？再找 `IB_BASE` (`paddr = 028`) 那一筆 `pwdata = 12345678`、`pstrb = 1010` 的寫入，先預測讀回值再對照。
<details><summary>答案</summary>

方法：`CTRL` 只有 `OB_EN[0]`、`IB_EN[1]`、`MRRS[10:8]` 可以讀回，`CNT_CLR[31]` 是 W1S、讀回 0，其他位元不存在 (`pcie_axi_regs.sv:281`)。`IB_BASE` 的低 12 bit 唯讀為 0 (`:89`、`:212`)；`pstrb = 1010` 只寫 byte 3 和 byte 1。
Verilator 例子：1290 ns 寫 `fffffffe` → 1298 ns 讀回 `00000702` (`IB_EN = 1`、`MRRS = 111`、`OB_EN = 0`)；1354 ns 寫 `fffffeff` → 1362 ns 讀回 `00000603` (`MRRS = 110`，因為 bit 8 被寫 0)。
`IB_BASE` 原本是 0。byte 3 = `12`，byte 1 = `56`，但 bit[11:8] 唯讀為 0，所以 byte 1 只留下 `50`。讀回 `12005000` (Verilator：9854 ns 寫、9862 ns 讀回)。寫入的 `fffffffe` 也會讓 `CNT_CLR` 被觸發一次 (bit 31 = 1 且 `pstrb[3] = 1`)，因為這時計數器都是 0，看不出差別。這些值由 sequence 固定，VCS 上相同。
</details>

**練習 3**：在 `pcie_axi_reg_test` 的波形把 `irq`、`int_status_q`、`int_enable_q` 放在一起，找出 `INT_ENABLE` 做 walking 1 / 0 的那一段。`irq` 在哪幾筆寫入之後是 1？為什麼？如果 reg_test 在這之前先把 `INT_STATUS` 清掉，`irq` 會怎樣？
<details><summary>答案</summary>

方法：`irq = |(INT_STATUS & INT_ENABLE)` (`pcie_axi_regs.sv:323`)。先看 `int_status_q` 有哪些位元是 1，再看每次寫入後 `int_enable_q` 有沒有包含那些位元。
Verilator 例子：這段期間 `int_status_q = 000002`，只有 `LINK_UP` (bit 1，reset 後第一次 link up 設定的，R-5)。`irq` 只在 `int_enable_q` 的 bit 1 為 1 時是 1：1494 ns (`3ffffe`)、1510 ns (`000002`)，以及之後每一筆 walking 0 中 bit 1 沒被清掉的寫入 (例如 1570 ns 的 `3ffffb`)；寫 `000001`、`3ffffd`、`000004` 這類時是 0。整段 walking 結束時寫回 0，`irq` 回到 0。
如果先清掉 `INT_STATUS`，`int_status_q = 0`，不論 `INT_ENABLE` 寫什麼 `irq` 都是 0。這就是初始化要先清 `INT_STATUS` 再開 `INT_ENABLE` 的原因。
</details>

**練習 4**：在 `pcie_axi_wr_smoke_test` 找第二個 AW (`awid = 9`)。它命中哪個視窗？轉換後的 PCIe 位址是多少？它的 MWr 是 3DW 還是 4DW？寫出 MWr header 的每一個 DW，再到 "3 Link TX (DUT -> RC)" 驗證。最後預測 AXI 位址 `A012_3456` 會被轉成什麼、用哪一種 header。
<details><summary>答案</summary>

方法：`hit[n]` 看 `addr[31:12]` 落在哪個視窗的 `[AXI_BASE, AXI_LIMIT]`；`pcie_addr = {PCIE_BASE + (page - AXI_BASE), addr[11:0]}`；高 32 bit 為 0 用 3DW (DW0 = `40` + Length)，否則 4DW (`60` + Length)。
Verilator 例子：`awaddr = 80000400` (1650 ns)，`u_atu_wr` 在同一拍 `w_hit = 0001`、`hit_idx = 0`、`pcie_addr = 0000_0000_1000_0400`，下一行 `stg_pcie` 鎖住這個值。MWr (sop 2082 ns) = `40000010 / 010000ff / 10000400`：Fmt `010` (3DW 帶資料)、Length 16 (`awlen = 0f` + 1)、Requester ID `0100`、Tag `00`、Last / First BE `1111` / `1111`、位址 `1000_0400`。log：`MWR ... addr=0000000010000400 len=16 be=1111/1111` (eop `@ 2174000`)。位址、長度、BE 由 sequence 固定，VCS 上相同。
預測：`A012_3456` 的 page `A0123` 落在視窗 3 (`A0000`～`A0FFF`)，`A0123 - A0000 = 123`，`0000_0002_00000 + 123` → `0000_0002_0012_3456`，高 32 bit = 2，用 4DW header，DW2 = `00000002`、DW3 = `00123454` (對齊到 DW；位址的 bit[1:0] 由 First BE 表達，First BE 由該拍的 WSTRB 決定，見 A2)。這是推算，這兩個 test 沒有這筆交易。
</details>

**練習 5**：跑 `pcie_axi_atu_test` (`make -f Makefile.axi run TEST=pcie_axi_atu_test SEED=1 VERB=UVM_MEDIUM`)。它在中途把視窗 2 重新設成 `8000_8000`～`8000_FFFF` → `5000_0000` (和視窗 0 的上半段重疊)，然後寫 `8000_8100`。先預測這筆寫入會送到哪個 PCIe 位址，以及 `7FFF_FFFC` (視窗 0 下面一個 DW) 的寫入會得到什麼 response，再在波形上驗證。重設視窗 2 的 APB 寫入順序是什麼？
<details><summary>答案</summary>

方法：重疊時編號最小的視窗優先 (`pcie_axi_atu.sv:30-41`)；沒有命中就是 `DECERR`、不產生 TLP (`pcie_axi_ob_wr.sv:125`、`:455`)。在 `awaddr` 搜尋位址，看 `u_atu_wr` 的 `w_hit` / `hit_idx` / `pcie_addr`，再看對應的 `bid` / `bresp` 與 `tx_*`。
Verilator 例子：重設視窗 2 的 APB 寫入 (8790～8838 ns) 依序是 `140 ← 0` (清 EN)、`144 ← 80008000`、`148 ← 8000ffff`、`14c ← 50000000`、`150 ← 0`、`140 ← 1` (設 EN)；`atu_en` 在 8794 ns 那一行從 `f` 變 `b`，8842 ns 回到 `f`。9186 ns 的 AW `80008100`：`w_hit = 0101` (視窗 0 和 2 都命中)、`hit_idx = 0`、`pcie_addr = 0000_0000_1000_8100`，視窗 0 贏；B 在 9298 ns `OKAY`，log 有 `MWR ... addr=0000000010008100 len=8` (`@ 9338000`)，沒有任何 TLP 打到 `5000_8100`。
2814 ns 的 AW `7ffffffc`：`w_hit = 0000`、`hit = 0`，B 在 2834 ns `bresp = 3` (`DECERR`)，link 上沒有對應的 MWr。這些位址由 sequence 固定，VCS 上相同。
</details>

---

## A2. Outbound 寫入 (AW/W -> MWr, WSTRB 切段, MPS, Early B)

**目標**:
- 在波形上看懂 [AXI4](#g-axi4) 寫入的三個 [channel](#g-axi-channels) (AW / W / B) 的[握手](#g-handshake)，以及 bridge 什麼時候拉 `AWREADY` / `WREADY`、什麼時候回 `BVALID`。
- 會把一個 AXI [burst](#g-burst) 依 [WSTRB](#g-wstrb) 分成 FULL / HEAD / TAIL / SPARSE / ZERO 五類，自己推出它會變成幾個 [MWr](learning_guide.md#g-mwr)、每個 MWr 的位址、[Length](learning_guide.md#g-length)、First / [Last BE](learning_guide.md#g-be)，再到 link 上驗證。
- 會比較同一個 burst 在 [MPS](learning_guide.md#g-mps) = 256B 和 128B 時切法的差別，並知道 [4KB](#g-4kb-boundary) 規則為什麼不需要 bridge 另外處理。
- 會逐 bit 解碼 bridge 送出的 MWr ([3DW](learning_guide.md#g-header) 與 4DW header)，並把某一個 W [beat](#g-beat) 的資料一路追到 [TLP](learning_guide.md#g-tlp) payload 的某一個 [DW](learning_guide.md#g-dw)。
- 看懂兩層 [store-and-forward](#g-store-forward) (bridge 的段、[TL](learning_guide.md#g-tl) 的 P 佇列)，以及 [early B](#g-early-b)：B 比 MWr 上 link 還早，為什麼這樣做是合法的。

**跑法**:
```tcsh
cd sim
make -f Makefile.axi comp WAVES=1 COV=0
# 例 1、2、5：5.6 的 burst，MPS = 256B (UVM 環境 enumeration 設定的值)
make -f Makefile.axi run   TEST=pcie_axi_wr_smoke_test SEED=1 VERB=UVM_MEDIUM
make -f Makefile.axi verdi TEST=pcie_axi_wr_smoke_test SEED=1
# 例 3：同一個 burst，Host 先把 MPS 改成 128B，再加上 16 種 WSTRB x 6 種位置
make -f Makefile.axi run   TEST=pcie_axi_wr_strb_test SEED=1 VERB=UVM_MEDIUM
# 例 4：256 個全 FULL 的 burst (1..256 拍)，MPS = 128B
make -f Makefile.axi run   TEST=pcie_axi_wr_mps128_test SEED=1 VERB=UVM_MEDIUM
# 每個 MWr 一行摘要 (印出的時間是該 TLP eop 那一拍；Verilator 的單位是 ps，
# VCS 的單位依 UVM 的 timescale 而定，請先拿一筆交易和 Verdi 的時間軸對照)
grep "LINK_MON" pcie_axi_wr_smoke_test_1.log | grep MWR
```

**先開哪些 Verdi 群組** (`sim/pcie_axi.rc`):
- "1 S_AXI write: AW / W / B"：`awvalid/awready/awid/awaddr/awlen/awsize/awburst`、`wvalid/wready/wdata/wstrb/wlast`、`bvalid/bready/bid/bresp`。
- "1b Outbound write internals (segments, link_fell)"：`seg_cnt` ([段描述](#g-segment)佇列裡有幾個段)、`inflight` (已收 AW、還沒回 B 的 burst 數)。
- "2 req + wd (bridge -> TL requester)"：`req_valid/req_ready/req_wr/req_addr/req_len/req_first_be/req_last_be`、`wd_valid/wd_ready/wd_last/wd_data`，以及 TL 內部的 `p_pending`、`p_valid`。
- "3 Link TX (DUT -> RC)"：`tx_valid/tx_ready/tx_sop/tx_eop/tx_data`。
- "11 TL errors / configuration"：`cfg_mps` (0 = 128B，1 = 256B)、`cfg_completer_id` (MWr 的 [Requester ID](learning_guide.md#g-bdf))。
- 建議手動加入 `tb_axi_top/dut/u_ob_wr` 的 `wstate beat w_cls w_mstrb os_vld os_n os_close sp_push cb_mps_dw`，以及 `tb_axi_top/dut/u_ob_arb` 的 `state cnt`。`wstate` 是 enum：0 W_IDLE、1 W_DATA、2 W_DROP (`pcie_axi_ob_wr.sv:106`)；`w_cls` 是 enum：0 ZERO、1 FULL、2 HEAD、3 TAIL、4 SPARSE (`pcie_axi_pkg.sv:38-42`)；`u_ob_arb.state`：0 A_IDLE、1 A_HDR_W、2 A_DATA_W、3 A_FLUSH_W、4 A_HDR_R。

### 背景

**AXI4 寫入** (五個 channel、握手規則、`AxLEN` / `AxSIZE` / `AxBURST`、WSTRB、[`BRESP`](#g-resp) 的編碼見 [AXI4 / APB 速查](#axi4--apb-速查))。這一課會用到的幾點：
- AW 一個 burst 一次握手，`AWADDR` 是第一個 byte 的位址 (可以不對齊)；[`AWID`](#g-axi-id) 原樣放回 `BID`。
- W 每拍一次握手，最後一拍 `WLAST=1`。AXI4 沒有 `WID`，W 的順序就是 AW 的順序。
- B 一個 burst 一次握手，一定在該 burst 的 AW 握手和最後一個 W 握手之後。
- AW 和 W 誰先都合法，接收端可以等 `VALID` 才給 `READY`。所以 [master](#g-s-axi-m-axi) 可以先送 W 再送 AW，而 slave 可以在 AW 解碼完成之前讓 `WREADY=0`。這個 bridge 就是這樣做 (spec 5.1)，例 3 會看到 W 比 AW 早 216 ns 出現。
- **4KB 規則**：AXI 規定一個 burst 不可以跨 4KB 邊界，PCIe 也規定一個 Memory Request 不可以跨 4KB 邊界。[ATU](#g-atu) 的 `AXI_BASE` 和 `PCIE_BASE` 低 12 bit 都是 0，轉換只換 page number、不動 page 內的 offset，所以合法的 AXI burst 轉換後一定還在同一個 PCIe 4KB page 內，bridge 不需要再切 4KB (spec 4.2)。違規的 burst 在 AW 握手那一拍就被判掉：`size=2` 時 `cross = (awaddr[11:2] + awlen) > 1023`，回 `SLVERR`、不產生任何 TLP。

**這個 bridge 接受寫入的方式** (spec 3.7、5.1，附錄 C W-1、W-3)：
- AW 先進一個深度 1 的暫存級 (`stg_*`)，在握手那一拍完成 5.2 的檢查 ([OB_EN](#g-ob-ib-en)、INCR、size、4KB、ATU) 和 ATU 查表，同時對 `cfg_mps` 取樣 (`stg_mps_dw`)。之後改 MPS 不影響已接受的 burst。
- 一次只收一個 burst 的 W，burst 的結尾以 `awlen` 計數決定 (`WLAST` 只用來檢查)。上一個 burst 的最後一拍收下後，下一個 burst 立刻可以開始收 W，不必等上一個 burst 的 B。
- `AWREADY`、`WREADY`、`BVALID` 都是 flop 輸出。`WREADY` 用「下一拍」的佇列佔用量算：每一拍都要求段描述佇列 (`OB_WSEG_DEPTH` = 4) 和 W buffer (`OB_WBUF_DW` = 128 DW) 至少各有一個空位 (附錄 C W-6)。

**WSTRB 怎麼變成 MWr 的 BE**：一個 MWr 只有一組 First DW BE (第一個 DW) 和一組 Last DW BE (最後一個 DW)，中間的 DW 一律 4 個 byte 都寫。PCIe 的規則：Length = 1 時 Last BE 必須是 `0000`，First BE 可以是任何樣式 (包括不連續)；Length ≥ 2 時兩者都不能是 `0000`，而且整個請求寫的 byte 必須連續 (First BE 只能是 `1111/1110/1100/1000`，Last BE 只能是 `1111/0111/0011/0001`)。唯一的例外是 QW 對齊的 Length = 2，規格允許不連續的樣式，這個 bridge 不使用這個例外 (spec 5.3)。TL 不檢查 BE (架構書 5.4)，所以 bridge 必須自己保證。AXI 的 WSTRB 每一拍都可以任意，所以 bridge 先把 `wstrb` 和「這一拍合法的 lane」做 AND (只有第一拍可能不是 `1111`，例如 `awaddr[1:0]=2` 時是 `1100`)，再分成五類：

| 類別 | 遮罩後的 `wstrb` | 這個 DW 在 MWr 裡能放哪裡 |
|---|---|---|
| ZERO | `0000` | 不寫，不進 W buffer |
| FULL | `1111` | 任何位置 |
| HEAD | `1110`、`1100`、`1000` | 只能當一段的第一個 DW (First BE) |
| TAIL | `0111`、`0011`、`0001` | 只能當一段的最後一個 DW (Last BE) |
| SPARSE | 其餘 8 種 (`0010`、`0100`、`0110`、`0101`、`1010`、`1001`、`1011`、`1101`) | 只能自己成為一個 1-DW 的 MWr |

**切段規則** (segmenter，spec 5.3)：bridge 隨時維護一個「開啟中的段」(起點、目前 DW 數 `n`、First BE)。每收下一拍：

| 這一拍 | 有開啟中的段 | 沒有開啟中的段 |
|---|---|---|
| ZERO | 關閉目前的段 (Last BE = `1111`)，這拍不產生資料 | 這拍不產生資料 |
| FULL | 加入目前的段 | 開新段，First BE = `1111` |
| HEAD | 關閉目前的段，再開新段，First BE = `wstrb` | 開新段，First BE = `wstrb` |
| TAIL | 加入作為最後一個 DW，Last BE = `wstrb`，關閉 | 產生 1-DW 的段，關閉 |
| SPARSE | 關閉目前的段，再產生 1-DW 的段 (First BE = `wstrb`)，關閉 | 產生 1-DW 的段，關閉 |

另外兩個關閉條件：
- **MPS**：`n` 到 `mps_dw = 32 << cfg_mps` 時關閉 (128B → 32 DW，256B → 64 DW)。從段的起點開始數，不對齊 MPS 邊界。PCIe 只要求 MWr 的 payload ≤ MPS (收端看到超過 MPS 的 MWr 會判為 [Malformed](learning_guide.md#g-malformed)，見 [L3](learning_guide.md#l3-completion-拆分-mps--rcb--byte-count--lower-address))，沒有要求 MWr 對齊任何邊界；[RCB](learning_guide.md#g-rcb) 是 [Completion](learning_guide.md#g-cpl) 才有的規則。
- **最後一拍**：burst 結束，開啟中的段一定關閉。

**一拍兩次關閉**：開啟中的段遇到 SPARSE (或遇到最後一拍的 HEAD) 時，同一拍要關閉兩個段。段描述佇列每拍只能寫一筆，所以第二個段先放在 `os_close` 暫存器，下一拍再推入，那一拍 `WREADY=0` (附錄 C W-5)。例 2 會看到這一拍。

**兩層 store-and-forward**：
- **Bridge (段級)**：一段的所有 DW 都進了 W buffer、段描述 (位址、`len`、First / Last BE) 確定之後，才向 TL 發 `req_valid`。原因：`req_len` 和 Last BE 要等段關閉才知道；而且 TL 的 P header 一進佇列 `p_pending` 就成立，這段期間 TL 不送任何 [MRd](learning_guide.md#g-mrd)，如果 header 先進去、W 卻遲遲不來，TX 就被一個湊不齊的 MWr 卡住 (spec 5.4、架構書 [G-08](#g-doc-ids))。所以 `req` 握手之後，`wd_valid` 一路為 1，送滿 `req_len` 拍。
- **TL (封包級)**：TL 的 P header 佇列有東西時 `p_pending=1`，但要等整包 payload 進了 P data FIFO (`p_pkt_cnt != 0`) 才 `p_valid=1`，TX 才會選它。所以 `tx_sop` 一定在該 MWr 的 `wd_last` 之後 (Stage 1 的 [L4](learning_guide.md#l4-requester-應用端發出-mwr--mrd-與-tag-管理) 從 `req_if` 直接送過 MWr，這裡只是換成 bridge 來送)。

**3DW 或 4DW header**：由 TL 決定，看轉換後的位址 `addr[63:32]` 是不是 0 (`pcie_tl_tx.sv:86`)。PCIe 規定 4GB 以下的位址必須用 3DW (32-bit) 格式。這個 TB 的 ATU 視窗 0 (`0x8000_0000..0x8000_FFFF → 0x0_1000_0000`) 和視窗 2 是 3DW，視窗 1 (`0x8001_xxxx → 0x1_2000_xxxx`) 和視窗 3 是 4DW (`tb/axi/uvm/seq/pcie_axi_dir_vseqs.sv:9-13`)。

**MWr header** (bridge 送出的欄位；TL 組 header 的程式在 `pcie_tl_tx.sv:81-99`)：

| DW | Bit | 欄位 | Bridge 的 MWr |
|---|---|---|---|
| DW0 | 31:29 / 28:24 | [Fmt / Type](learning_guide.md#g-fmt-type) | 3DW：`010`/`00000` → DW0 最高 byte `40`；4DW：`011`/`00000` → `60` |
| DW0 | 22:20 / 15 / 14 / 13:12 | TC / TD / EP / Attr | 全部 0 (TC0、沒有 ECRC、沒有 poison、沒有 Relaxed Ordering / No Snoop) |
| DW0 | 9:0 | Length | 段的 DW 數 (≤ `mps_dw`) |
| DW1 | 31:16 | Requester ID | `cfg_completer_id` = `0100` (Bus 1 Dev 0 Fn 0) |
| DW1 | 15:8 | [Tag](learning_guide.md#g-tag) | MWr 不需要 Completion，TL 一律填 `00` (`pcie_tl_requester.sv:111`)。`req_if.req_tag` 在寫入時顯示的值不會出現在 TLP 上 |
| DW1 | 7:4 / 3:0 | Last BE / First BE | 段的 `lbe` / `fbe` |
| DW2 (4DW) | 31:0 | Address[63:32] | |
| DW3 (4DW) 或 DW2 (3DW) | 31:2 / 1:0 | Address[31:2] / 保留 | 低 2 bit 為 0 |

**Early B** (spec 5.5，附錄 C 的 D-11 採 (a))：一個 burst 的最後一段的 `wd_last` 握手完成 (或該段被丟棄)，就推一筆 B。不等 MWr 上 link，更不等 [Host](learning_guide.md#g-rc) 寫進記憶體。為什麼可以：
- MWr 是 [Posted](learning_guide.md#g-posted) Request，PCIe 上本來就沒有 Completion，Host 端的寫入錯誤也不會回報給 [Requester](learning_guide.md#g-requester-completer)。晚回 B 拿不到任何 Host 端的資訊。
- 之後經過同一個 bridge 的讀取一定看得到這筆寫入 (MRd 不可越過 MWr)，這是 [A5](#a5-ordering-與-flush-read) 的主題。
- 不在最後一拍 W 就回，而是等交給 TL，是因為交給 TL 之前 bridge 還能發現 [link down](learning_guide.md#g-link-up) / [BME](learning_guide.md#g-command) = 0 並回 `SLVERR`。
- 代價：`BRESP=OKAY` 的意思是「已交給 PCIe TL 排隊」。[`AWCACHE`](#g-cache-prot) 被忽略 (這次 run 的 `awcache` 是隨機的 `8`、`a`，兩個的 bit0 都是 0，也就是 non-bufferable)，non-bufferable 的寫入也一律 early B，整合時要把 PCIe 視窗當成 bufferable 的 Device 記憶體。

### 真實例子

以下時間、位址、資料都來自 Verilator 跑 seed 1 的結果 (`clk` 週期 4 ns，列表的讀法見[怎麼使用](#怎麼使用)的「怎麼讀課文的列表」)。TB 的 AXI master 驅動的 `awvalid/wvalid/wdata/wstrb/bready` 在 edge 之後 1 ns 才變。

**關於 VCS 上的數值**：VCS 的亂數序列不同，時間、`WDATA`、TB 隨機插入的空拍、`tx_ready` 的 backpressure 都會不一樣。相同的部分：`wr_smoke` 和 `wr_strb` 的位址、`AWLEN`、WSTRB 樣式、MPS 都是 sequence 固定的，所以 MWr 的位址、Length、BE、順序、`BRESP` 會和下面完全相同；`wr_mps128` 每個 burst 在 4KB page 內的 offset 是隨機的 (`pcie_axi_dir_vseqs.sv:89`)，位址會不同，但同一個 `AWLEN` 的切法規則相同。在 Verdi 裡不要找時間，改找事件：
- burst 的開始：在 "1 S_AXI write: AW / W / B" 找 `awvalid && awready` 而且 `awaddr = 80011e02` (5.6 的 burst，`awid = 5`)。
- 每個 MWr：在 "3 Link TX (DUT -> RC)" 找 `tx_sop=1` 而且 `tx_data[31:24] = 60` (4DW MWr) 或 `40` (3DW MWr)。
- B：在 "1 S_AXI write: AW / W / B" 找 `bvalid && bready` 而且 `bid = 5`。

#### 例 1：5.6 的 burst 在 MPS = 256B 下變成 4 個 MWr (`pcie_axi_wr_smoke_test`)

`wr_smoke` 送兩個 burst：burst 1 是 spec 5.6 的例子 (`AWADDR 0x8001_1E02`、60 拍、`AWID 5`，WSTRB 依序是 HEAD / FULL... / ZERO / FULL... / SPARSE / FULL... / TAIL)，burst 2 是視窗 0 的 16 拍全 FULL (`AWID 9`)。這個 UVM 環境在 [enumeration](learning_guide.md#g-enumeration) 時把 MPS 設成 256B (`cfg_mps=1`，`u_ob_wr.cb_mps_dw=040`)。spec 5.6 的表假設 MPS = 128B，所以那裡是 5 個 MWr，這裡只有 4 個。

```
# s_if --when awvalid,awready
      1330ns awvalid=1 awready=1 awid=0005 awaddr=80011e02 awlen=3b awsize=2 awburst=1 awcache=8
      1650ns awvalid=1 awready=1 awid=0009 awaddr=80000400 awlen=0f awsize=2 awburst=1 awcache=a
# s_if --when wvalid,wready (burst 1，節錄；第 k 拍標在行尾)
      1354ns wdata=3fbac94a wstrb=c wlast=0      beat 0   HEAD
      1358ns wdata=262623ac wstrb=f wlast=0      beat 1   FULL
      1510ns wdata=72c9bf76 wstrb=f wlast=0      beat 39  FULL
      1514ns wdata=aa4628df wstrb=0 wlast=0      beat 40  ZERO
      1518ns wdata=b095abb4 wstrb=f wlast=0      beat 41  FULL
      1550ns wdata=990a3c1b wstrb=f wlast=0      beat 49  FULL
      1554ns wdata=fef794d7 wstrb=5 wlast=0      beat 50  SPARSE
      1562ns wdata=220eee97 wstrb=f wlast=0      beat 51  FULL   (1558 那一拍 wready=0，見例 2)
      1594ns wdata=00ba62a2 wstrb=3 wlast=1      beat 59  TAIL
# req_if --when req_valid,req_ready
      1522ns req_wr=1 req_addr=0000000120001e00 req_len=028 req_first_be=c req_last_be=f
      1690ns req_wr=1 req_addr=0000000120001ea4 req_len=009 req_first_be=f req_last_be=f
      1734ns req_wr=1 req_addr=0000000120001ec8 req_len=001 req_first_be=5 req_last_be=0
      1746ns req_wr=1 req_addr=0000000120001ecc req_len=009 req_first_be=f req_last_be=3
      1850ns req_wr=1 req_addr=0000000010000400 req_len=010 req_first_be=f req_last_be=f
```

4KB 檢查：`awaddr[11:2] + awlen = 0xE02>>2 + 59 = 896 + 59 = 955 ≤ 1023`，不跨頁。ATU 視窗 1：`0x8001_1E02 → 0x1_2000_1E02`，DW 0 的位址是 `0x1_2000_1E00`，第 `k` 拍的 DW 位址是 `0x1_2000_1E00 + 4k` (`u_ob_wr.w_dwa`)。第一拍 `awaddr[1:0]=2`，合法 lane 遮罩是 `1100`，`wstrb=1100` 遮罩後不變，屬於 HEAD。

Segmenter 的動作 (對照 `u_ob_wr` 的 `os_n`、`seg_cnt`)：

| Beat | 類別 | 動作 | 結果 |
|---|---|---|---|
| 0 | HEAD | 開段 #1，First BE `1100` | |
| 1–39 | FULL | 加入段 #1，`os_n` 數到 `028` (40) | 40 < 64，MPS 不關閉 |
| 40 | ZERO | 關閉段 #1 (Last BE `1111`)，這拍資料不進 W buffer | 1518 那一行 `seg_cnt` 0→1 |
| 41–49 | FULL | 開段 #2 (位址 `0x1E00 + 4×41 = 0x1EA4`)，加入 | |
| 50 | SPARSE | 關閉段 #2 (9 DW)，再產生 1-DW 的段 #3 (First BE `0101`) | 一拍兩次關閉 |
| 51–58 | FULL | 開段 #4 (`0x1ECC`)，加入 | |
| 59 | TAIL (最後一拍) | 加入段 #4 作為最後一個 DW，Last BE `0011`，關閉 (eob = 1) | |

Link 上的 4DW MWr (`--when tx_valid,tx_ready`，每個 TLP 列出 header 4 拍、payload 第一拍和 [eop](learning_guide.md#g-sop-eop))：

```
      1694ns tx_sop=1 tx_eop=0 tx_data=60000028
      1702ns tx_sop=0 tx_eop=0 tx_data=010000fc
      1706ns tx_sop=0 tx_eop=0 tx_data=00000001
      1710ns tx_sop=0 tx_eop=0 tx_data=20001e00
      1714ns tx_sop=0 tx_eop=0 tx_data=3fbac94a
      1918ns tx_sop=0 tx_eop=1 tx_data=72c9bf76
      1926ns tx_sop=1 tx_eop=0 tx_data=60000009
      1930ns tx_sop=0 tx_eop=0 tx_data=010000ff
      1938ns tx_sop=0 tx_eop=0 tx_data=00000001
      1942ns tx_sop=0 tx_eop=0 tx_data=20001ea4
      1950ns tx_sop=0 tx_eop=0 tx_data=b095abb4
      1990ns tx_sop=0 tx_eop=1 tx_data=990a3c1b
      1998ns tx_sop=1 tx_eop=0 tx_data=60000001
      2006ns tx_sop=0 tx_eop=0 tx_data=01000005
      2010ns tx_sop=0 tx_eop=0 tx_data=00000001
      2014ns tx_sop=0 tx_eop=0 tx_data=20001ec8
      2018ns tx_sop=0 tx_eop=1 tx_data=fef794d7
      2026ns tx_sop=1 tx_eop=0 tx_data=60000009
      2030ns tx_sop=0 tx_eop=0 tx_data=0100003f
      2034ns tx_sop=0 tx_eop=0 tx_data=00000001
      2038ns tx_sop=0 tx_eop=0 tx_data=20001ecc
      2042ns tx_sop=0 tx_eop=0 tx_data=220eee97
      2074ns tx_sop=0 tx_eop=1 tx_data=00ba62a2
```

(1698 ns 那一拍 `tx_ready=0`，所以 DW1 出現在 1702 ns；同一個 TLP 內的其他跳號也是 RC 的 backpressure (`tx_ready=0`)。兩個 TLP 之間空一拍 (例如 1922、1994、2022 ns) 是 `tx_valid=0`：TX 送完一包回到 T_IDLE，下一拍才重新仲裁。)

MWr #1 逐 bit 解碼：

| DW | 欄位 | Bits | 值 | 意義 |
|---|---|---|---|---|
| DW0 `60000028` | Fmt / Type | 31:29 / 28:24 | `011` / `00000` | 4DW header、帶資料、Memory → MWr 4DW |
| | TC / TD / EP / Attr | 22:20 / 15 / 14 / 13:12 | 0 / 0 / 0 / 0 | |
| | Length | 9:0 | `0x028` = 40 | 40 DW (≤ 64 = MPS 256B) |
| DW1 `010000fc` | Requester ID | 31:16 | `0100` | Bus 1 Dev 0 Fn 0 = `cfg_completer_id` |
| | Tag | 15:8 | `00` | MWr 的 Tag 沒有意義，TL 填 0 |
| | Last BE / First BE | 7:4 / 3:0 | `1111` / `1100` | 第一個 DW 只寫 byte 2、3 |
| DW2 `00000001` | Address[63:32] | 31:0 | `00000001` | 位址 ≥ 4GB，所以是 4DW |
| DW3 `20001e00` | Address[31:2] / 保留 | 31:2 / 1:0 | `0x20001E00` / `00` | 位址 `0x1_2000_1E00` |
| payload DW0 | | 31:0 | `3fbac94a` | = beat 0 的 `WDATA`。little-endian：byte 2 (`0x1_2000_1E02`) = `ba`，byte 3 = `3f`；`4a`、`c9` 兩個 byte 會被 Host 忽略 |

這個 MWr 一共寫 40×4 − 2 = 158 bytes，用掉 PH 1、PD ceil(40/4) = 10 ([credit](learning_guide.md#g-credit) 的算法見 [L5](learning_guide.md#l5-flow-control-credits))。

另外三個 MWr 的重點欄位：

| MWr | DW0 | DW1 | 位址 (DW3) | Length | Last / First BE | 對應的 beat |
|---|---|---|---|---|---|---|
| #2 | `60000009` | `010000ff` | `20001ea4` | 9 | `1111` / `1111` | 41–49 |
| #3 | `60000001` | `01000005` | `20001ec8` | 1 | `0000` / `0101` | 50 |
| #4 | `60000009` | `0100003f` | `20001ecc` | 9 | `0011` / `1111` | 51–59 |

- #3 是 SPARSE 產生的 1-DW MWr：Length = 1 時 Last BE 必須是 `0000` (`pcie_axi_ob_wr.sv:226`，TL 也會再強制一次，`pcie_tl_requester.sv:110`)，First BE `0101` 不連續，只有很短的請求才允許 (Length 1，或 QW 對齊的 Length 2；這個 bridge 只用 Length 1)。payload `fef794d7` 只有 byte 0 (`d7`，位址 `...1EC8`) 和 byte 2 (`f7`，位址 `...1ECA`) 會寫入。
- #4 的 Last BE `0011` 來自最後一拍的 TAIL：最後一個 DW `00ba62a2` 只寫 byte 0、1 (`a2`、`62`，位址 `...1EEC`、`...1EED`)。
- Beat 40 (ZERO) 的資料 `aa4628df` 沒有進 W buffer：在 `wd_data` 和 `tx_data` 上都找不到它。

**一個 DW 的旅程** (段 #2 的第一個 DW)：`s_if` 1518 ns，beat 41，`wdata=b095abb4` → W buffer → `req_if` 1694 ns，`wd_data=b095abb4` (段 #2 的 `req` 在 1690 ns 握手，下一拍開始送 `wd`) → TL 的 P data FIFO → `link_if` 1950 ns，MWr #2 的 payload DW0 `b095abb4`。段 #2 的最後一個 DW `990a3c1b` 依序出現在 1550 ns (`wdata`)、1726 ns (`wd_data`，`wd_last=1`)、1990 ns (`tx_data`，`tx_eop=1`)。

burst 2 (視窗 0，3DW)：`req` 1850 ns，`0x0_1000_0400`、Length 16。link 上是 `40000010 / 010000ff / 10000400` + 16 DW payload (2082–2174 ns)，payload DW0 `a3f19fd8` 就是 burst 2 第 0 拍的 `wdata` (1686 ns)。

#### 例 2：`WREADY` 掉下的兩種原因 (`pcie_axi_wr_smoke_test`)

```
# u_ob_wr，每拍列出
      1550ns w_cls=1 w_mstrb=f w_fire=1 os_close=0 sp_push=0 s_axi_wready=1 w_last=0 beat=31
      1554ns w_cls=4 w_mstrb=5 w_fire=1 os_close=0 sp_push=1 s_axi_wready=1 w_last=0 beat=32
      1558ns w_cls=1 w_mstrb=f w_fire=0 os_close=1 sp_push=1 s_axi_wready=0 w_last=0 beat=33
      1562ns w_cls=1 w_mstrb=f w_fire=1 os_close=0 sp_push=0 s_axi_wready=1 w_last=0 beat=33
# u_ob_wr --change seg_cnt (節錄)
      1518ns seg_cnt=1
      1558ns seg_cnt=2
      1562ns seg_cnt=3
      1598ns seg_cnt=4
```

(`beat` 是 16 進位，`0x32` = 50。)

- **一拍兩次關閉**：1554 ns，beat 50 是 SPARSE (`w_cls=4`)，而段 #2 開著。同一拍：段 #2 推入佇列 (`sp_push=1`，`seg_cnt` 1→2)，1-DW 的段 #3 放進 `os_close`。`WREADY` 是用下一拍的狀態算的 flop，`os_close_n=1` 讓 1558 ns 那一拍 `s_axi_wready=0`。1558 ns 那個 edge 把段 #3 推入 (`seg_cnt` 2→3)，1562 ns `WREADY` 回到 1，master 送出 beat 51。`wvalid` 這段期間一直是 1，`wdata` 保持 `220eee97`。
- **段描述佇列滿**：burst 1 的最後一拍 (1594 ns) 關閉段 #4，`seg_cnt` 變成 4 (段 #1 正在送 `wd`，#2、#3、#4 排隊)，等於 `OB_WSEG_DEPTH`。burst 2 的 AW 在 1650 ns 握手，1658 ns `wstate=1` 開始等 W，但 `WREADY` 要等段 #1 完成 (`wd_last` 1682 ns，`ws_done`) 讓 `seg_cnt` 降到 3，1686 ns 才變 1。這 28 ns 是 bridge 內部 buffer 造成的 backpressure，和 link 無關。

另外注意 burst 2 的 AW 在 burst 1 的 B (1790 ns) 之前就被接受：`u_ob_wr.inflight` 在 1654 ns 變成 2。

#### 例 3：同一個 burst 在 MPS = 128B 下變成 5 個 MWr (`pcie_axi_wr_strb_test`)

`wr_strb` 一開始讓 Host 把 [Device Control](learning_guide.md#g-devctl) 寫成 `00002810` (bit[7:5] = `000`，128B)：log 1338 ns 有一筆 `CFGWR0 ... reg=0x048 ... d0=00002810`，`cfg_mps` 在 1366 ns 那一行從 1 變 0。之後的 5.6 burst 在 AW 握手時取樣到 32 DW (`stg_mps_dw=020`)。

```
# s_if --change awvalid awready / wvalid wready
      1414ns wvalid=1 wready=0          <- W 先出現，AW 還沒來
      1630ns awvalid=1 awready=1        <- AW 握手 (awid=0005 awaddr=80011e02 awlen=3b)
      1638ns wvalid=1 wready=1          <- beat 0 (b095abb4, wstrb=c)
      1842ns wvalid=1 wready=0
      1902ns wvalid=1 wready=1
# req_if --when req_valid,req_ready
      1770ns req_addr=0000000120001e00 req_len=020 req_first_be=c req_last_be=f
      1906ns req_addr=0000000120001e80 req_len=008 req_first_be=f req_last_be=f
      1946ns req_addr=0000000120001ea4 req_len=009 req_first_be=f req_last_be=f
      1990ns req_addr=0000000120001ec8 req_len=001 req_first_be=5 req_last_be=0
      2002ns req_addr=0000000120001ecc req_len=009 req_first_be=f req_last_be=3
# s_if --when bvalid,bready
      2046ns bid=0005 bresp=0
```

| | MPS 256B (`wr_smoke`) | MPS 128B (`wr_strb`) |
|---|---|---|
| beat 0–31 | 段 #1 繼續 (40 < 64) | 段 A：第 31 拍 `n = 32 = mps_dw`，關閉。`0x1E00`、32 DW、`1100/1111` |
| beat 32–39 | (同一段) | 段 B：`0x1E80`、8 DW、`1111/1111`，被 beat 40 的 ZERO 關閉 |
| beat 0–39 合計 | 段 #1：`0x1E00`、40 DW、`1100/1111` | A + B 兩個 MWr |
| beat 41–49 / 50 / 51–59 | `0x1EA4` 9 DW / `0x1EC8` 1 DW / `0x1ECC` 9 DW | 相同 |
| MWr 數 | 4 | 5 (和 spec 5.6 的表完全一樣) |

段 A 是 MPS 關閉的：beat 31 (1762 ns) 收下後 `seg_cnt` 0→1 (1766 ns)，`req` 1770 ns 握手。段 B 的起點 `0x1E80` 只是「從段 A 起點數 32 個 DW」的結果，剛好 128B 對齊是因為段 A 從 `0x1E00` 開始；例 4 會看到起點不對齊時，段的起點也不對齊。

1842–1902 ns 的 `WREADY=0` 比例 2 長：1838 ns 的 beat 50 (SPARSE) 造成一拍兩次關閉 (1842 ns `os_close=1`)，緊接著 `seg_cnt` 到 4 (A 正在送、B、C、D 排隊)，要等 A 的 `wd_last` (1898 ns) 才降到 3。

link 上 5 個 MWr 的 DW0 / DW1：`60000020/010000fc`、`60000008/010000ff`、`60000009/010000ff`、`60000001/01000005`、`60000009/0100003f`，`tx_sop` 在 1906、2078、2146、2206、2234 ns。

#### 例 4：全 FULL 的長 burst 和 MPS 切割、4KB (`pcie_axi_wr_mps128_test`)

這個 test 送 256 個 burst (1..256 拍)，每個在視窗 3 (`0xA000_0000.. → 0x2_0000_0000`，4DW) 自己的 4KB page 裡，offset 隨機 (VCS 上會不同)。log 結尾有 `[AXI_WR_BURST] 256 bursts at MPS 128B: 1152 MWr`。挑 71 拍的那一個 (`awlen=46`)：

```
# s_if --when awvalid,awready
     20514ns awid=0007 awaddr=a0047b68 awlen=46
# s_if --when wvalid,wready：beat 0 在 20922ns (54b112e0)，beat 70 在 21202ns (523c4ceb, wlast=1)
# req_if --when req_valid,req_ready
     21054ns req_addr=0000000200047b68 req_len=020 req_first_be=f req_last_be=f
     21190ns req_addr=0000000200047be8 req_len=020 req_first_be=f req_last_be=f
     21326ns req_addr=0000000200047c68 req_len=007 req_first_be=f req_last_be=f
# link_if，三個 MWr 的 header
     21242ns tx_sop=1 tx_data=60000020 / 010000ff / 00000002 / 00047b68   (eop 21402ns)
     21410ns tx_sop=1 tx_data=60000020 / 010000ff / 00000002 / 00047be8   (eop 21610ns)
     21618ns tx_sop=1 tx_data=60000007 / 010000ff / 00000002 / 00047c68   (eop 21666ns)
# s_if --when bvalid,bready
     21374ns bid=0007 bresp=0
```

- 4KB 檢查：`awaddr[11:2] + awlen = 0xB68>>2 + 70 = 730 + 70 = 800 ≤ 1023`。轉換後 `0x2_0004_7B68`，page offset `B68` 不變，最後一個 DW 在 `0x2_0004_7C80`，同一個 page。
- 切法：32 + 32 + 7 = 71。第 2 個 MWr 從 `0x7BE8` 開始，橫跨 128B 邊界 `0x7C00`；第 1 個也橫跨 `0x7B80`。這是合法的：MWr 只要 payload ≤ MPS、不跨 4KB。
- 如果是 MPS = 256B (`pcie_axi_wr_burst_test`，AX-03)：64 + 7，`0x7B68` 64 DW、`0x7C68` 7 DW。
- 另一個接近 page 尾端的例子：46 拍的 `awaddr=a002ef44` (9390 ns)，`0x3D1 + 45 = 1022 ≤ 1023`，最後一個 DW 在 `0xEFF8`，log 上是 `0x2_0002_EF44` 32 DW 和 `0x2_0002_EFC4` 14 DW。

#### 例 5：Store-and-forward 和 early B 的時間線 (`pcie_axi_wr_smoke_test`)

```
# 段 #1 (40 DW)
      1514ns beat 40 (ZERO) 收下 -> 段 #1 關閉
      1522ns req 握手 (u_ob_arb.state=1 A_HDR_W)
      1526ns..1682ns wd 40 拍 (wd_valid 一路為 1，wd_last 在 1682ns)
      1526ns p_pending=1 p_valid=0          <- header 已在 TL，payload 還沒齊
      1686ns p_pending=1 p_valid=1          <- 整包到齊
      1690ns tx_valid=1                     <- TX 選中
      1694ns tx_sop 被 RC 收下 ... 1918ns tx_eop
# burst 1 的 B
      1782ns 段 #4 的 wd_last 握手 (ws_done，eob=1 -> b_push)
      1790ns bvalid=1 bready=1 bid=0005 bresp=0
# 1790ns 時 link 的狀態
      MWr #1：1694ns 開始送，還沒送完 (eop 1918ns)
      MWr #2 / #3 / #4：tx_sop 在 1926 / 1998 / 2026ns，eop 2074ns
```

- TL 的 store-and-forward：`p_pending` 在 1526 ns 就是 1，但 `p_valid` 要等 `wd_last` (1682 ns) 之後的 1686 ns 才是 1，TX 才在 1690 ns 拉 `tx_valid`。
- Early B：B 比最後一個 MWr 的 `tx_eop` 早 284 ns，4 個 MWr 裡有 3 個連 `tx_sop` 都還沒出現。從 `wd_last` 到 B 是 2 拍：1782 ns 那個 edge `b_push` 把 `{BID, BRESP}` 寫進 B 佇列，1786 ns 那個 edge 輸出暫存器載入 (`bvalid` 在 1790 ns 那一行為 1)，`bready=1` 所以 1790 ns 握手。
- burst 2 一樣：`wd_last` 1914 ns，B (`bid=0009`) 1922 ns，它的 3DW MWr 在 2082–2174 ns 才上 link。
- 其他兩個 test 也一樣：`wr_strb` 的 5.6 burst，`wd_last` 2038 ns、B 2046 ns，這時段 A 還在送 (eop 2070 ns)，最後一個 MWr 的 eop 在 2314 ns；`wr_mps128` 的 71 拍 burst，`wd_last` 21354 ns、B 21374 ns，最後一個 MWr 的 eop 在 21666 ns。

### 在波形上觀察

1. AW 握手之前 `WREADY` 一定是 0，即使 `wvalid` 早就拉高 (例 3：1414–1638 ns)。AW 握手的下一拍 `awready` 掉一拍 (深度 1 的暫存級被佔用)，burst 被載入後又回到 1。
2. 每一拍 W 握手時，`u_ob_wr.w_cls` 就是這一拍的類別。`os_n` 在同一段內每個非 ZERO 的拍加 1，段關閉的那一拍 `sp_push=1`，下一行 `seg_cnt` 加 1。
3. 一拍兩次關閉 (開啟中的段遇到 SPARSE) 一定伴隨一拍 `os_close=1`、`WREADY=0`；`seg_cnt` 到 4 時 `WREADY` 也會掉，要等 `u_ob_arb` 送完一段。
4. 每次 `req_valid && req_ready` 之後的下一拍起，`wd_valid` 連續 `req_len` 拍為 1 (除非 `wd_ready=0`)，最後一拍 `wd_last=1`。`req_valid` 不會在一段的 W 還沒收完時出現。
5. `p_pending` 和 `p_valid` 之間的距離 = 一段的 `wd` 傳送時間；`tx_sop` 一定在 `p_valid` 之後。
6. 每個 MWr 在 link 上是 header (3 或 4 DW) + Length 個 DW；`tx_data[31:24]` 是 `40` 還是 `60` 只看轉換後的位址有沒有超過 4GB。
7. `bvalid && bready` 出現在最後一段的 `wd_last` 之後 2 拍，通常比最後一個 MWr 的 `tx_eop` 早很多。
8. Host 把 MPS 改成 128B 之後 (`cfg_mps` 1→0)，同一個 burst 的第一段從 40 DW 變成 32 DW，而且多出一個 MWr。

### 對應 RTL

- `rtl/axi/pcie_axi_ob_wr.sv:114-117`：AW 握手、ATU 查表位址、4KB 判斷式 `aw_cross`。`:119-127`：5.2 第 1–5 項的優先序。
- `rtl/axi/pcie_axi_ob_wr.sv:408-418`：`AWREADY` / `WREADY` 是 flop；AW 握手時鎖存轉換後的位址 `stg_pcie` 和 `stg_mps_dw <= size_enc_to_dw(cfg_mps)` (MPS 在 AW 取樣)。`rtl/axi/pcie_tl_axi_top.sv:472` 把 `u_tl` 的 `cfg_mps` 接進 `u_ob_wr`。
- `rtl/axi/pcie_axi_atu.sv:27`：視窗命中條件；`:38`：`pcie_addr = {PCIE_BASE + (addr[31:12] − AXI_BASE), addr[11:0]}`，page 內 offset 不變。
- `rtl/axi/pcie_axi_pkg.sv:45-53`：`strb_class()` 五類；`:58-69`：第一拍的合法 lane 遮罩 `lane_mask()`；`:72-81`：`size_enc_to_dw()` (0 → 32 DW、1 → 64 DW)。
- `rtl/axi/pcie_axi_ob_wr.sv:211-217`：`w_last` 由 beat 計數決定、`w_mstrb = wstrb & w_mask`、`w_cls`、DW 位址 `w_dwa`。
- `rtl/axi/pcie_axi_ob_wr.sv:274-279`：ZERO / HEAD / SPARSE 關閉開啟中的段；`:281-323`：各類別對這一拍 DW 的處理；`:325-326`：MPS 與最後一拍的關閉條件；`:333-336`：同一拍第二次關閉，延到下一拍 (`os_close`)；`:264-270`：下一拍推入 `os_close` 的段；`:339-342`：最後一拍沒有關閉任何段時推一筆無資料的 eob 項目；`:343`：ZERO 拍不進 W buffer。
- `rtl/axi/pcie_axi_ob_wr.sv:226`：1-DW 的段 Last BE 填 0。
- `rtl/axi/pcie_axi_ob_wr.sv:375-376`：`WREADY` 的條件 (下一拍不是 idle、沒有 `os_close`、段佇列與 W buffer 各有空位)。`:362-363`：最後一拍的同一個 edge 就能載入下一個 burst。
- `rtl/axi/pcie_axi_ob_wr.sv:491`：段佇列的頭交給 `ob_arb` (段已完整才在佇列裡，這就是段級 store-and-forward)。
- `rtl/axi/pcie_axi_ob_arb.sv:104-112`：`A_HDR_W` 等 `req_ready`；`:113-122`：`A_DATA_W` 送 `ws_len` 個 `wd`，最後一個完成時 `ws_done`；`:182-184`：`wd_valid`、`wd_last`。
- `rtl/axi/pcie_axi_ob_wr.sv:448`：`b_push = ws_done && seg_head.eob` (early B 的產生點)；`:476-486`：B 輸出暫存器。
- `rtl/pcie_tl_requester.sv:110-111`：Length 1 時 Last BE 強制為 0、MWr 的 Tag 填 0；`:203-212`：`p_pkt_cnt` 數完整的 payload，`p_pending` / `p_valid` (TL 的 store-and-forward)。
- `rtl/pcie_tl_tx.sv:81-99`：組 MWr header，`:86` `is64 = (addr[63:32] != 0)` 決定 3DW / 4DW。

### 練習

**練習 1**：在 `pcie_axi_wr_strb_test` 的波形上找 5.6 的 burst (`awid=5`、`awaddr=80011e02`)。列出 link 上每個 MWr 的位址、Length、First / Last BE，和 spec 5.6 的表比對，再說明為什麼 `wr_smoke` 的同一個 burst 少一個 MWr。
<details><summary>答案</summary>

方法：在 "3 Link TX (DUT -> RC)" 找 B 之前之後的 5 個 `tx_sop` 且 `tx_data[31:24]=60`；DW0[9:0] 是 Length，DW1[7:4]/[3:0] 是 Last/First BE，DW2:DW3 是位址。
Verilator：`0x1_2000_1E00` 32 DW `1100/1111`、`0x1_2000_1E80` 8 DW `1111/1111`、`0x1_2000_1EA4` 9 DW `1111/1111`、`0x1_2000_1EC8` 1 DW `0101/0000`、`0x1_2000_1ECC` 9 DW `1111/0011`，和 5.6 的表完全一樣 (test 本身也在 `check_5_6` 逐一比對，`pcie_axi_dir_vseqs.sv:120-135`)。`wr_strb` 在 burst 之前把 MPS 設成 128B (`cfg_mps=0`)，第 31 拍 `n=32` 就關閉；`wr_smoke` 的 MPS 是 256B，beat 0–39 是同一段，要等 beat 40 的 ZERO 才關閉，所以 A、B 合成一個 40 DW 的 MWr。這些值由 sequence 固定，VCS 上相同。
</details>

**練習 2**：`wr_strb` 第二部分的 burst `awaddr=800044a0` (`awlen=3`，WSTRB 依序是 `1111 / 0110 / 1111 / 1111`)。先預測它會變成幾個 MWr (位址、Length、BE)，以及 `WREADY` 會不會因為這個 burst 掉一拍，再到波形驗證。
<details><summary>答案</summary>

方法：視窗 0，`0x8000_44A0 → 0x1000_44A0` (3DW)。逐拍套切段規則：beat 0 FULL 開段；beat 1 `0110` 是 SPARSE，關閉目前的段 (1 DW，First BE `1111`、Last BE 0)，再產生 1-DW 的段 (First BE `0110`)，一拍兩次關閉；beat 2 FULL 開新段；beat 3 是最後一拍，關閉 (2 DW)。
預測：3 個 MWr，`0x1000_44A0` 1 DW `1111/0000`、`0x1000_44A4` 1 DW `0110/0000`、`0x1000_44A8` 2 DW `1111/1111`。Verilator log 第 132–134 行就是這三個 (eop 5310、5330、5358 ns)。beat 1 (5102 ns) 造成 `os_close=1`，5106 ns 那一行 `WREADY=0`；這個 test 的段佇列很常是滿的，所以那段 `WREADY=0` 一直延到 5158 ns，看 `os_close` 和 `seg_cnt` 才分得出兩個原因。位址和 WSTRB 是 sequence 固定的 (`pcie_axi_dir_vseqs.sv:163-176`，pattern 的位址 = `0x8000_4000 + (6x+p) × 0x20`，這裡 x=6、p=1)，VCS 上相同。
</details>

**練習 3**：解碼 `wr_smoke` 第二個 burst (`awid=9`) 的 MWr header 每一個欄位，並說明為什麼它是 3DW。
<details><summary>答案</summary>

方法：在 B (`bid=9`) 前後找 `tx_sop` 且 `tx_data[31:24]=40`。
Verilator (2082 ns 起)：DW0 `40000010` → Fmt `010` (3DW、帶資料)、Type `00000` (Memory)、TC/TD/EP/Attr 全 0、Length `0x010` = 16。DW1 `010000ff` → Requester ID `0100`、Tag `00`、Last BE `1111`、First BE `1111`。DW2 `10000400` → Address[31:2]，位址 `0x1000_0400`，bit[1:0]=00。`0x8000_0400` 落在視窗 0，轉成 `0x0_1000_0400`，`addr[63:32]=0`，TL 用 3DW (`pcie_tl_tx.sv:86`)；4GB 以下用 3DW 也是 PCIe 的要求。payload 16 DW，第一個 `a3f19fd8` 是 burst 2 第 0 拍的 `wdata` (VCS 上資料不同，header 相同)。
</details>

**練習 4**：在你的 `pcie_axi_wr_mps128_test` 波形上找 `awlen=46` (71 拍) 的那個 burst。先用它的 `awaddr` 驗證 4KB 判斷式，再預測它在 MPS 128B 會變成幾個 MWr、各自的位址和 Length；如果換成 MPS 256B 呢？
<details><summary>答案</summary>

方法：`cross = (awaddr[11:2] + awlen) > 1023`。全 FULL 的 burst 只有 MPS 和最後一拍會關閉段，所以段長依序是 `mps_dw, mps_dw, ..., 剩下的`，第 k 段起點 = 起點 + 4 × mps_dw × k。
Verilator：`awaddr=a0047b68`，`730 + 70 = 800 ≤ 1023` 不跨頁。MPS 128B：3 個 MWr，`0x2_0004_7B68` 32 DW、`0x2_0004_7BE8` 32 DW、`0x2_0004_7C68` 7 DW，BE 都是 `1111/1111` (req 21054 / 21190 / 21326 ns)。MPS 256B：2 個，`0x7B68` 64 DW、`0x7C68` 7 DW (最後一段的起點相同，因為 64 = 2 × 32)。VCS 上 offset 是隨機的，位址會不同，但段長一定是 32 / 32 / 7。整個 test 的 MWr 總數 = Σ ceil(n/32) (n = 1..256) = 32 × (1+2+…+8) = 1152，和 log 結尾的 `[AXI_WR_BURST] 256 bursts at MPS 128B: 1152 MWr` 一致 (sequence 也用 `CNT_OB_MWR` 計數器檢查同一個數，`pcie_axi_dir_vseqs.sv:98`，通過時不印訊息)。
</details>

**練習 5**：在 `wr_strb` 的 5.6 burst 上量三個時間：最後一段的 `wd_last` → B 握手；B 握手 → 最後一個 MWr 的 `tx_eop`。B 握手的那一刻，5 個 MWr 有幾個已經完整送上 link？為什麼這樣回 B 不會讓之後的 AXI 讀取讀到舊資料？
<details><summary>答案</summary>

方法：在 "2 req + wd (bridge -> TL requester)" 找最後一個 `wd_last` (屬於 Length 9、Last BE `0011` 的那一段)，在 "1 S_AXI write: AW / W / B" 找 `bid=5` 的 `bvalid && bready`，在 "3 Link TX (DUT -> RC)" 找 Length 9 的最後一個 MWr 的 `tx_eop`。
Verilator：`wd_last` 2038 ns，B 2046 ns (2 拍：B 佇列 + 輸出暫存器)；最後一個 MWr 的 eop 2314 ns，B 早了 268 ns。B 的時候 0 個 MWr 完整送出：段 A 在 1906 ns 開始送，eop 是 2070 ns；B..E 的 `tx_sop` 在 2078 ns 之後。讀不到舊資料的理由：B 之前所有 MWr 的 header 都已經在 TL 的 P 佇列裡，之後的 AR 產生的 MRd 握手一定比較晚；TL 在 `p_pending=1` 時不送 NP，link 上 PCIe 也不允許 MRd 越過 MWr，所以 Host 一定先處理寫入 ([A5](#a5-ordering-與-flush-read))。
</details>

---

## A3. Outbound 讀取 (AR -> MRd, MRRS, CplD 組回, 依 AR 順序回 R)

**目標**:
- 看懂一個 [AXI](#g-axi4) 讀取 [burst](#g-burst) 在 bridge 裡的完整流程：[AR](#g-axi-channels) [握手](#g-handshake) → 依 [`CTRL.MRRS`](#g-ctrl-mrrs) 切成幾段 (每段一個 [MRd](learning_guide.md#g-mrd)) → [TL](learning_guide.md#g-tl) 替每個 MRd 配一個 [Tag](learning_guide.md#g-tag) → [Host](learning_guide.md#g-rc) 回的 [CplD](learning_guide.md#g-cpl) 依 Tag 放回 [reorder buffer](#g-reorder-buffer) → R [beat](#g-beat) 依 AR 接受的順序送出，最後一拍 `RLAST`。
- 逐 bit 解出 bridge 送出的 MRd ([4DW](learning_guide.md#g-header) header) 和 Host 回的 CplD，並在 [`cpl_*`](#g-tl-if) 介面上找到同一組 [Byte Count](learning_guide.md#g-byte-count) / [Lower Address](learning_guide.md#g-lower-address)。
- 會自己算 bridge 對每個 CplD 的預期值 `exp_bc` / `exp_la`，知道不相符時 R 會變成什麼。
- 在波形上看到 [D-04](#g-doc-ids)：後面的段 (甚至別的 [`ARID`](#g-axi-id)) 的資料已經到了，R 還是停住，等前面的段。
- 看懂 [segment table](#g-segment) 滿的時候 `ARREADY` 怎麼被拉低，以及 Tag 什麼時候釋放、怎麼被重用。

**跑法**:
```tcsh
cd sim
make -f Makefile.axi comp WAVES=1 COV=0
make -f Makefile.axi run   TEST=pcie_axi_rd_split_test SEED=1 VERB=UVM_MEDIUM
make -f Makefile.axi verdi TEST=pcie_axi_rd_split_test SEED=1
grep LINK_MON pcie_axi_rd_split_test_1.log | grep "req_id=0100"
make -f Makefile.axi run   TEST=pcie_axi_rd_multi_id_test SEED=1 VERB=UVM_MEDIUM
grep LINK_MON pcie_axi_rd_multi_id_test_1.log | grep "req_id=0100" | head -40
grep AXI_MULTI_ID pcie_axi_rd_multi_id_test_1.log
make -f Makefile.axi run   TEST=pcie_axi_rd_smoke_test SEED=1 VERB=UVM_MEDIUM
grep LINK_MON pcie_axi_rd_smoke_test_1.log | grep "req_id=0100"
```

`rd_split` 用在例 1、例 2、練習 1、2、5；`rd_multi_id` 用在例 3、練習 3；`rd_smoke` 用在例 4、練習 4。`grep "req_id=0100"` 只留下 bridge 發的 MRd (DUT 的 [Requester ID](learning_guide.md#g-bdf) 是 Bus 1 Dev 0 Fn 0 = `0100`) 和 Host 回給它們的 CplD，[列舉](learning_guide.md#g-enumeration)階段 RC 自己的 Config 交易 (`req_id=0000`) 會被濾掉。

找時間點：`[AXI_INIT]` 之後 `scenario()` 才開始 (Verilator：`rd_split` 是 1326 ns)。`rd_split` 一開始用 [APB](#g-apb) 把 `CTRL.MRRS` 改成 0 (128B)，接著送 6.8 的讀取，log 的第一個 `DUT -> RC : MRD ... req_id=0100` 是 S0 (Verilator：`@ 1394000`，即 1394 ns，是 MRd 最後一拍的時間)。`rd_multi_id` 結尾的 `[AXI_MULTI_ID] 40 reads, N cycles of AR back-pressure` 印出 `ARVALID=1`、`ARREADY=0` 的總拍數 (Verilator：9889)。

**先開哪些 Verdi 群組**:
- "6 S_AXI read: AR / R"：`arvalid/arready/arid/araddr/arlen/arsize/arburst`、`rvalid/rready/rid/rdata/rresp/rlast`。
- "2 req + wd (bridge -> TL requester)"：`req_valid/req_ready/req_wr/req_addr/req_len/req_first_be/req_last_be/req_tag`。讀取時 `req_wr=0`，`req_tag` 在握手那一拍就是 TL 配給這個 MRd 的 Tag。
- "3 Link TX (DUT -> RC)"：`tx_sop/tx_eop/tx_data`，解 MRd header。
- "4 Link RX (RC -> DUT)"：`rx_sop/rx_eop/rx_data`，解 Host 回的 CplD。
- "5 cpl / cto (TL requester -> bridge)"：`cpl_valid/cpl_ready/cpl_sop/cpl_eop/cpl_last/cpl_tag/cpl_byte_count/cpl_lower_addr/cpl_data`，加上 `u_ob_rd` 的 `exp_bc`、`exp_la`、`rb_used` 和 TL `u_requester` 的 `rsv_total`。
- 建議手動加入 `tb_axi_top/dut/u_ob_rd` 的 `ar_fire alloc a_len a_last seg_off tail issp outp freep rs_valid rs_issued rs_tag c_seg c_rcv c_len c_mismatch c_wr fetch`，以及陣列 `st_rcv`、`st_out`、`st_base`、`st_tlive`、`tm_v` 的前幾個元素 (在 signal browser 展開陣列，選 `st_rcv[0]`、`st_rcv[1]` 等)。`tb_axi_top/dut/u_ob_arb` 的 `state` (4 = `A_HDR_R`)。

### 背景

**AXI 讀取的規則** (速查見 [AXI4 / APB 速查](#axi4--apb-速查))：[master](#g-s-axi-m-axi) 在 AR channel 送一次位址 (`ARADDR`、`ARLEN` = 拍數 − 1、`ARSIZE`、`ARBURST`、`ARID`)，slave 在 R channel 回 `ARLEN+1` 拍，每拍有自己的 `RDATA`、[`RRESP`](#g-resp)，每拍都帶 `RID` (= `ARID`)，最後一拍 `RLAST=1`。即使出錯，slave 也必須把所有拍數送完，AXI 沒有「提早結束 burst」的方法，所以錯誤是用逐拍的 `RRESP` 表示。同一個 ID 的多筆讀取，R 要依 AR 的順序回；不同 ID 之間 AXI 允許亂序，甚至交錯 (A 的第 3 拍、B 的第 1 拍、A 的第 4 拍…)。

**這條路徑的五個步驟** (spec 6.1；`rtl/axi/pcie_axi_ob_rd.sv` 檔頭)：

```
S_AXI AR --> [AR 檢查 + u_atu_rd 轉換] --> AR 佇列 (OB_AR_DEPTH = 2)
         --> 切段器：每拍最多配置一段，條件 = segment table 有空項 (OB_RSEG_MAX = 8)
                     且 reorder buffer 剩餘空間 >= 段長 (OB_RBUF_DW = 512 DW)
         --> rs_* --> u_ob_arb --> req_* (MRd) --> u_tl --> tx_*  (握手那一拍記下 req_tag -> tag map)
rx_* (CplD) --> u_tl --> cpl_* --> 依 cpl_tag 查 tag map --> Byte Count / Lower Address 檢查
         --> 寫入該段在 reorder buffer 的位置 (rcv++)
S_AXI R  <-- 依 segment table 的順序 (= AR 順序) 從 reorder buffer 讀出 (out++)
```

**切段：[MRRS](learning_guide.md#g-mrrs)**：PCIe 規定 [requester](learning_guide.md#g-requester-completer) 送出的 MRd 長度不可以超過 [Device Control](learning_guide.md#g-devctl) 的 Max_Read_Request_Size (offset 0x48 的 bit[14:12]，Stage 1 [L1](learning_guide.md#l1-configuration-與-enumeration) 練習 1 讀到的 reset 值是 512B)。Stage 1 的 TL 有解碼這個欄位但沒有輸出 (G-06)，bridge 看不到，所以 bridge 用自己的暫存器 `CTRL.MRRS` (offset 0x008 的 bit[10:8]，D-01 選項 (a))，由 [SoC](#g-soc-noc) 軟體設成不大於 Host 的設定 ([A1](#a1-暫存器apb-與-atu-初始化))。規則 (spec 6.3)：
- 每段最多 `seg_max = min(32 << MRRS, 256)` 個 [DW](learning_guide.md#g-dw)。`MRRS=0` 是 128B = 32 DW。上限 256 DW 是因為 TL 的 `req_len` 只接受 1..256 (G-20)。
- `MRRS` 在 AR 握手那一拍取樣，之後改 `CTRL.MRRS` 只影響下一個 AR。
- 從起點依序切，不對齊 MRRS 邊界：48 拍、MRRS = 128B 一定是 32 + 16，不管起點在哪裡。
- AXI burst 本身不能跨 [4KB](#g-4kb-boundary) ([AXI4 / APB 速查](#axi4--apb-速查))，[ATU](#g-atu) 視窗以 4KB 為單位 ([A1](#a1-暫存器apb-與-atu-初始化))，所以切出來的 MRd 也不會跨 4KB，TL 的限制自然滿足。
- 每段的 MRd 由 TL 依位址選 header 格式：位址 [63:32] ≠ 0 用 4DW header，否則 3DW (`pcie_tl_tx.sv:86-98`)。視窗 1 (`0x8001_xxxx` → `0x1_2000_xxxx`) 是 4DW，視窗 0 (`0x8000_xxxx` → `0x1000_xxxx`) 是 3DW。

**[First BE](learning_guide.md#g-be) / Last BE** (spec 6.3)：

| 情況 | First BE | Last BE |
|---|---|---|
| 第一段 | AXI 第一拍實際涵蓋的 lane：`ARSIZE=2` 時從 `ARADDR[1:0]` 到 lane 3 (例：`[1:0]=2` → `1100`)；單拍 [narrow](#g-narrow) (`ARSIZE<2`) 只有那幾個 lane (例：`ARSIZE=0`、`[1:0]=3` → `1000`) | `1111`；段長 1 時 `0000` |
| 其餘各段 | `1111` | `1111`；段長 1 時 `0000` |

多拍 burst 的最後一拍一定是完整的 DW，所以 Last BE 永遠是 `1111`。PCIe 規定 [Length](learning_guide.md#g-length) = 1 時 Last BE 必須是 `0000`，bridge (`rs_lbe`) 和 TL (`pcie_tl_requester.sv:110`) 都會這樣填。

**Tag：由 TL 決定，不是 bridge** (spec 6.5)：

| | AXI ID | PCIe Tag |
|---|---|---|
| 誰決定 | SoC 的 master | TL 的 requester：握手那一拍 `req_tag` 輸出編號最小的空 Tag (`pcie_tl_requester.sv:87-97`) |
| 單位 | 一個 AXI burst | 一個 MRd (一段) |
| 可以重複嗎 | 同一個 ID 可以有很多筆 [outstanding](#g-outstanding) | outstanding 期間唯一 |
| 用途 | master 配對 response；規定同 ID 的順序 | Host 的 Completion 帶回來，TL 和 bridge 靠它找回是哪個 MRd |

所以一個 `ARID` 的 burst 可能用掉好幾個 Tag (每段一個)。Bridge 在 MRd 握手那一拍把 `{valid, 段編號}` 寫進 32 項的 [tag map](#g-tag-map) (`tm_v[tag]`、`tm_seg[tag]`)，在該 Tag 的 `cpl_last`、[Completion Timeout](learning_guide.md#g-cto) (`cto_valid`) 或 [link down](learning_guide.md#g-link-up) 時清掉。`OB_RSEG_MAX = 8` 遠小於 32，所以正常情況下 Tag 不會用完。Tag 和 Requester ID 合起來是 Transaction ID，這部分在 Stage 1 [L4](learning_guide.md#l4-requester-應用端發出-mwr--mrd-與-tag-管理) 學過。

**Host 怎麼回 Completion** (Stage 1 [L3](learning_guide.md#l3-completion-拆分-mps--rcb--byte-count--lower-address))：
- 一個 MRd 可以用一個或多個 CplD 回。每個 CplD 不超過 [MPS](learning_guide.md#g-mps)；拆分時切點 (除了最後一個 CplD 的結尾) 要對齊 [RCB](learning_guide.md#g-rcb)，Root Complex 的 RCB 是 64B 或 128B。
- 同一個 MRd 的多個 CplD 依位址遞增的順序回；不同 MRd (不同 Tag) 的 CplD 之間沒有順序保證，可以交錯。
- **Byte Count** = 包含這一個 CplD 在內，這個 MRd 還剩多少 byte。**Lower Address** = 這個 CplD 第一個有效 byte 位址的 [6:0]。
- TL 只把通過 Transaction ID 比對的 CplD 交給 bridge，而且是整包收完才交 ([store-and-forward](#g-store-forward))。在 `cpl_*` 上，一個 [TLP](learning_guide.md#g-tlp) 的資料是連續的 beat，`cpl_sop` / `cpl_eop` 標出 TLP 的邊界，`cpl_tag`、`cpl_status`、`cpl_byte_count`、`cpl_lower_addr` 在整個 TLP 期間不變。`cpl_last` 只在該 MRd 最後一個 CplD 的最後一拍成立 (用 L3 的 `BC + LA[1:0] <= Length×4` 判斷)。
- TL **不檢查** Byte Count / Lower Address 是否接得上 (G-10)。例如中間一包遺失、最後一包有到，TL 照樣釋放 Tag。所以 bridge 自己檢查。

**Bridge 的一致性檢查** (spec 6.6，`rcv` = 這一段已經收到的 DW 數)：每個 CplD 的第一拍 (`cpl_sop`) 算出預期值：

```
rcv == 0 :  exp_bc = (len == 1) ? (First BE 裡 1 的個數) : (4*len - fbe_lo)    整段的 byte 數
            exp_la = {段起點位址[6:2], fbe_lo}
rcv  > 0 :  exp_bc = 4*(len - rcv)                                            剩下的 byte 數
            exp_la = {段起點位址[6:2] + rcv[4:0], 2'b00}
```

`fbe_lo` 是 First BE 第一個為 1 的 lane (只有 AR 的第一段可能不是 0)。`cpl_byte_count == exp_bc` 而且 `cpl_lower_addr == exp_la` 才收；不符的整包資料都不寫入，該段標成 terminated、之後的拍回 `SLVERR`，並設 [`INT_STATUS.OB_RD_CPL_ERR`](#g-int-status-irq) (練習 5，A6)。這個檢查保證「寫進 reorder buffer 的資料一定接在前一筆後面」，所以 bridge 可以邊收邊送 R。

**Reorder buffer 與 `cpl_ready = 1`**：一段在送 MRd **之前**，就先在 reorder buffer 配好 `len` 個 DW 的位置 (`st_base`，`rb_used` 增加 `len`)。因為資料一定有地方放，bridge 的 `cpl_ready` 恆為 1。這很重要：TL 的 RX parser 是單一路徑，如果 bridge 因為 AXI master 的 `RREADY` 慢而拉低 `cpl_ready`，parser 會停在這個 CplD，排在後面的 Host [MWr](learning_guide.md#g-mwr) / MRd ([inbound](#g-outbound-inbound)，A4) 也全部出不來，這就是 `docs/architecture.md` G-08 講的 [head-of-line blocking](#g-hol)。TL 自己也做同樣的事：每個 MRd 握手前，依最壞情況 (每 64B 一個 header) 在 RX buffer 預留 `len + 4×(ceil(len/16)+1)` DW，總量是 "5 cpl / cto (TL requester -> bridge)" 群組的 `rsv_total` (`pcie_tl_requester.sv:117-128`，Stage 1 [L4](learning_guide.md#l4-requester-應用端發出-mwr--mrd-與-tag-管理) 的「Tag 與預留」)。

**R 的順序 (D-04)**：輸出指標 (`outp`) 永遠指向 segment table 裡最舊、還沒讀完的一段，從 reorder buffer 讀出它的 `len` 拍之後才換下一段。
- 同一個 `ARID`：依 AR 順序，這是 AXI 的強制規則。
- 不同 `ARID`：AXI 允許亂序，但這個 bridge **不亂序、不交錯**。全部依 AR 順序永遠合法，硬體只需要一條環狀 buffer 和一個輸出指標。代價是 head-of-line blocking：前面那筆讀取慢，後面的讀取即使資料到齊也要等 (例 1、例 3)。
- 段內邊收邊送：只要 `out < rcv` 就可以送，不必等整段收齊。
- `RLAST`：AR 最後一段的最後一拍。每個 AR 剛好送 `ARLEN+1` 拍。
- `RRESP` (spec 6.7)：正常資料 `OKAY`；[poisoned](learning_guide.md#g-poisoned) CplD 的資料照給但 `SLVERR`；段被終止之後的拍 `RDATA=0`，[UR](learning_guide.md#g-ur) 回 `DECERR`，[CA](learning_guide.md#g-ca)、Completion Timeout、link down、Byte Count / Lower Address 不符回 `SLVERR`。錯誤的部分留到 A6。這一課的 test 全部是 `OKAY`。
- [`ARCACHE`](#g-cache-prot)、`ARPROT`、`ARLOCK`、`ARQOS` 被接受但忽略 (spec 1.3)，不影響 MRd (MRd 的 TC、Attr 永遠是 0)。

**一段什麼時候釋放** (附錄 C RD-1)：所有拍都讀出，**而且**它的 Tag 已經不在 tag map 裡 (`st_tlive=0`)，最舊的指標 `freep` 才前進。後一個條件是為了錯誤情況：一段被終止 (例如 Byte Count 不符) 之後，TL 仍可能交來同一個 Tag 的後續 CplD，直到 `cpl_last`。如果那時這個位置已經配給新的段，遲到的資料就會寫進新段。`ARREADY` 是 flop，等於「下一拍 AR 佇列還有空位」(RD-11)。AR 佇列只有 2 項，切段器拿不到 segment table 的空項時，佇列很快就滿，`ARREADY` 就掉下 (例 3)。

### 真實例子

以下時間、位址、資料都來自 Verilator 跑 seed 1 的結果 (`clk` 週期 4 ns，列表的讀法見[怎麼使用](#怎麼使用)的「怎麼讀課文的列表」)。TB 驅動的 `s_if` (`arvalid/araddr/rready`) 和 `rx_*` 在 edge 之後 1 ns 才變。

**關於 VCS 上的數值**：VCS 的亂數序列不同，時間點、TB 隨機插入的空拍 (`rready`、`tx_ready`)、`ARCACHE` / `ARPROT` 的隨機值都會不一樣。`rd_split` 的 Host 是 directed 模式 (由 test 逐包組 CplD，`host_kind = 2`)，所以它的 AR、MRd、Tag、CplD 的 header 與到達順序、資料和 R 的內容在 VCS 上應該和下面相同。`rd_smoke` 的 AR 是固定的，MRd 的位址、Length、BE 和例 4 那兩個短讀取的 CplD header (BC、LA) 也相同；但它用的是一般的 Host 模型 (`pcie_rc_responder_seq`)，CplD 的延遲與先後是隨機的，兩個同時送出的讀取拿到的 Tag 也可能對調。`rd_multi_id` 的長度、`ARID` 和 Host 的拆法、延遲都是隨機的，VCS 上會不同，但檢查方法相同。在 Verdi 裡找事件，不要找時間：
- AR：在 "6 S_AXI read: AR / R" 用 nWave 的 Search Value 找 `araddr = 80012040` (rd_split 第 1 輪) 或 `80013040` (第 2 輪)，確認同一拍 `arvalid && arready`。
- MRd：在 "3 Link TX (DUT -> RC)" 找 `tx_sop=1` 而且 `tx_data[31:24] = 20` (4DW MRd) 或 `00` (3DW MRd)。
- CplD：在 "4 Link RX (RC -> DUT)" 找 `rx_sop=1` 而且 `rx_data[31:24] = 4a`，用 DW2[15:8] 的 Tag 配對。
- R：`rvalid && rready` 而且 `rlast=1` 是一個 burst 的結尾。

#### 例 1：spec 6.8 的讀取，第 1 輪 (`pcie_axi_rd_split_test`)

`CTRL.MRRS = 0` (128B)。AR：`ARADDR = 0x8001_2040`、`ARLEN = 0x2f` (48 拍)、`ARSIZE = 2`、`ARID = 3`。視窗 1 把它轉成 `0x1_2000_2040`。

**AR 與切段**：

```
# s_if
      1362ns arvalid=1 arready=1 arid=0003 araddr=80012040 arlen=2f arsize=2 arburst=1 arcache=7 arprot=2
# dut.u_ob_rd
      1362ns ar_fire=1 ar_empty=1 alloc=0 a_len=000 a_last=0 seg_off=000 tail=0 issp=0 rs_valid=0 rs_issued=0 rs_tag=00 rb_used=000
      1366ns ar_fire=0 ar_empty=0 alloc=1 a_len=020 a_last=0 seg_off=000 tail=0 issp=0 rs_valid=0 rs_issued=0 rs_tag=00 rb_used=000
      1370ns ar_fire=0 ar_empty=0 alloc=1 a_len=010 a_last=1 seg_off=020 tail=1 issp=0 rs_valid=1 rs_issued=0 rs_tag=00 rb_used=020
      1374ns ar_fire=0 ar_empty=1 alloc=0 a_len=000 a_last=0 seg_off=000 tail=2 issp=0 rs_valid=1 rs_issued=1 rs_tag=00 rb_used=030
      1378ns ar_fire=0 ar_empty=1 alloc=0 a_len=000 a_last=0 seg_off=000 tail=2 issp=1 rs_valid=1 rs_issued=0 rs_tag=01 rb_used=030
      1382ns ar_fire=0 ar_empty=1 alloc=0 a_len=000 a_last=0 seg_off=000 tail=2 issp=1 rs_valid=1 rs_issued=1 rs_tag=01 rb_used=030
      1386ns ar_fire=0 ar_empty=1 alloc=0 a_len=000 a_last=0 seg_off=000 tail=2 issp=2 rs_valid=0 rs_issued=0 rs_tag=02 rb_used=030
# req_if --when req_valid,req_ready
      1374ns req_wr=0 req_addr=0000000120002040 req_len=020 req_first_be=f req_last_be=f req_tag=00
      1382ns req_wr=0 req_addr=00000001200020c0 req_len=010 req_first_be=f req_last_be=f req_tag=01
```

- 1362 ns：AR 握手，進 AR 佇列。`ARCACHE=7`、`ARPROT=2` 是 TB 的隨機值，bridge 不用。
- 1366 ns：切段器配置 S0，`a_len = 0x20` = 32 DW (`seg_max`)。1370 ns：配置 S1，剩下的 `48 − 32 = 16` DW，`a_last=1`，這一拍 AR 佇列 pop。一拍一段。
- `rb_used` 在配置的那個 edge 就加上段長 (下一行看到)：1370 ns 那一行 `0x020`、1374 ns 那一行 `0x030` (48 DW)。S1 的 reorder buffer 起點 `st_base[1] = 0x020`，也就是 S0 佔 [0..31]、S1 佔 [32..47]。
- 1374 ns：`u_ob_arb.state = 4` (`A_HDR_R`)，`req_valid && req_ready`，TL 在這一拍給 `req_tag = 00`，bridge 記進 `tm_v[0]` (1378 ns 那一行變 1)。1382 ns：S1 的 MRd 握手，`req_tag = 01`。
- TL 的 RX 預留 `rsv_total`：1378 ns 那一行 `0x2c` = 44 = 32 + 4×(2+1)，1386 ns 那一行 `0x44` = 68，多了 16 + 4×(1+1) = 24。

**S0 的 MRd (4DW header)**：

```
# link_if --when tx_valid,tx_ready
      1382ns tx_sop=1 tx_eop=0 tx_data=20000020
      1386ns tx_sop=0 tx_eop=0 tx_data=010000ff
      1390ns tx_sop=0 tx_eop=0 tx_data=00000001
      1394ns tx_sop=0 tx_eop=1 tx_data=20002040
```

| DW | 欄位 | Bits | 值 | 意義 |
|---|---|---|---|---|
| DW0 `20000020` | [Fmt / Type](learning_guide.md#g-fmt-type) | 31:29 / 28:24 | `001` / `00000` | 4DW header、無資料、Memory → MRd 4DW (速查表的 `20`) |
| | TC / TD / EP / Attr | 22:20 / 15 / 14 / 13:12 | 0 / 0 / 0 / 0 | TC0，沒有 Relaxed Ordering / No Snoop |
| | Length | 9:0 | `0x020` | 32 DW = 128 bytes = MRRS |
| DW1 `010000ff` | Requester ID | 31:16 | `0100` | DUT 自己：Bus 1 Dev 0 Fn 0 (`cfg_completer_id`) |
| | Tag | 15:8 | `00` | TL 配的 (= 1374 ns 的 `req_tag`) |
| | Last BE / First BE | 7:4 / 3:0 | `1111` / `1111` | 頭尾 DW 全部有效 |
| DW2 `00000001` | Address [63:32] | 31:0 | `0x0000_0001` | 位址在 4GB 以上，所以是 4DW |
| DW3 `20002040` | Address [31:2] | 31:2 | `0x2000_2040` | bit[1:0] 保留為 0。完整位址 `0x1_2000_2040` |

S1 的 MRd 在 1402–1414 ns：`20000010 / 010001ff / 00000001 / 200020c0` (練習 1)。

**Host 回的三個 CplD** (directed Host 依 spec 6.8 的順序：#1 S0 前半、#2 S1 全部、#3 S0 後半)：

```
# link_if --when rx_valid,rx_ready (header 三拍 + 第一個資料拍 + eop)
      1422ns rx_sop=1 rx_eop=0 rx_data=4a000010
      1426ns rx_sop=0 rx_eop=0 rx_data=00000080
      1430ns rx_sop=0 rx_eop=0 rx_data=01000040
      1434ns rx_sop=0 rx_eop=0 rx_data=48002040
      1494ns rx_sop=0 rx_eop=1 rx_data=48002040
      1738ns rx_sop=1 rx_eop=0 rx_data=4a000010
      1742ns rx_sop=0 rx_eop=0 rx_data=00000040
      1746ns rx_sop=0 rx_eop=0 rx_data=01000140
      1810ns rx_sop=0 rx_eop=1 rx_data=48002040
      2134ns rx_sop=1 rx_eop=0 rx_data=4a000010
      2138ns rx_sop=0 rx_eop=0 rx_data=00000040
      2142ns rx_sop=0 rx_eop=0 rx_data=01000000
      2146ns rx_sop=0 rx_eop=0 rx_data=480020c0
      2206ns rx_sop=0 rx_eop=1 rx_data=480020c0
```

CplD #1 逐 bit：

| DW | 欄位 | Bits | 值 | 意義 |
|---|---|---|---|---|
| DW0 `4a000010` | Fmt / Type | 31:29 / 28:24 | `010` / `01010` | 3DW 帶資料、Completion → CplD |
| | TC / TD / EP / Attr | 22:20 / 15 / 14 / 13:12 | 0 / 0 / 0 / 0 | 沒有 digest，不是 poisoned |
| | Length | 9:0 | `0x010` | 這包帶 16 DW |
| DW1 `00000080` | Completer ID | 31:16 | `0000` | Host (RC) |
| | Status / BCM | 15:13 / 12 | `000` / 0 | [SC](learning_guide.md#g-cpl-status) |
| | Byte Count | 11:0 | `0x080` | 128：整個 S0 還剩 128 byte (這是第一包，所以就是 S0 的總數) |
| DW2 `01000040` | Requester ID / Tag | 31:16 / 15:8 | `0100` / `00` | 回給 DUT 的 Tag 0 = S0 |
| | Lower Address | 6:0 | `0x40` | 第一個 byte 在 `...2040`，`0x2040 & 0x7F = 0x40` |

資料樣式是 test 預先寫進 Host 記憶體的 (`host_fill`：第 1 輪的值 = `0x6800_0000 ^ (i<<2) ^ 位址[31:0]`，`i` 是從讀取起點 `0x1_2000_2040` 算起的 DW 編號；第 2 輪用 `0x6800_0001`)，同一個 64B 區塊裡的值剛好相同，所以前 16 個 DW 都是 `48002040`。

#2 和 #3 跟 bridge 的預期值對照 (`dut.u_ob_rd`，在每個 `cpl_sop` 那一拍取值)：

```
# req_if --when cpl_valid (只列 sop / eop 拍)
      1514ns cpl_sop=1 cpl_eop=0 cpl_last=0 cpl_tag=00 cpl_byte_count=0080 cpl_lower_addr=40
      1574ns cpl_sop=0 cpl_eop=1 cpl_last=0 cpl_tag=00 cpl_byte_count=0080 cpl_lower_addr=40
      1830ns cpl_sop=1 cpl_eop=0 cpl_last=0 cpl_tag=01 cpl_byte_count=0040 cpl_lower_addr=40
      1890ns cpl_sop=0 cpl_eop=1 cpl_last=1 cpl_tag=01 cpl_byte_count=0040 cpl_lower_addr=40
      2226ns cpl_sop=1 cpl_eop=0 cpl_last=0 cpl_tag=00 cpl_byte_count=0040 cpl_lower_addr=00
      2286ns cpl_sop=0 cpl_eop=1 cpl_last=1 cpl_tag=00 cpl_byte_count=0040 cpl_lower_addr=00
# dut.u_ob_rd --when cpl_valid,cpl_sop
      1514ns c_seg=0 c_rcv=000 c_len=020 exp_bc=0080 exp_la=40 c_mismatch=0 c_wr=1
      1830ns c_seg=1 c_rcv=000 c_len=010 exp_bc=0040 exp_la=40 c_mismatch=0 c_wr=1
      2226ns c_seg=0 c_rcv=010 c_len=020 exp_bc=0040 exp_la=00 c_mismatch=0 c_wr=1
```

| # | Tag → 段 | Length | BC | LA | `rcv` | `exp_bc` 怎麼算 | `exp_la` 怎麼算 | `cpl_last` | 寫入 reorder buffer |
|---|---|---|---|---|---|---|---|---|---|
| 1 | 0 → S0 | 16 | 128 | `0x40` | 0 | 4×32 − 0 = 128 | `0x2040[6:2]`、`fbe_lo`=0 → `0x40` | 0 (128 > 64) | [0..15] |
| 2 | 1 → S1 | 16 | 64 | `0x40` | 0 | 4×16 = 64 | `0x20C0 & 0x7F` = `0x40` | 1 (64 ≤ 64) | [32..47]，S1 收齊 |
| 3 | 0 → S0 | 16 | 64 | `0x00` | 16 | 4×(32−16) = 64 | `0x10 + 16` 取 5 bit = 0 → `0x00` (位址 `0x2080`) | 1 | [16..31]，S0 收齊 |

注意 #3 的 Byte Count 64 的意義是「S0 還剩 64 byte」，不是「這包的長度」。兩者剛好相等，是因為 #3 是 S0 的最後一包。`rx` 的 [eop](learning_guide.md#g-sop-eop) (1494 ns) 到 `cpl_sop` (1514 ns) 差 20 ns，就是 TL 的 store-and-forward。`cpl_ready` 一直是 1。

**R：資料到了也要等** (D-04)：

```
# s_if --when rvalid,rready (beat 編號是第幾個握手)
 beat 0      1530ns rid=0003 rdata=48002040 rresp=0 rlast=0
 beat 15     1618ns rid=0003 rdata=48002040 rresp=0 rlast=0
 beat 16     2242ns rid=0003 rdata=480020c0 rresp=0 rlast=0
 beat 31     2326ns rid=0003 rdata=480020c0 rresp=0 rlast=0
 beat 32     2330ns rid=0003 rdata=48002040 rresp=0 rlast=0
 beat 47     2398ns rid=0003 rdata=48002040 rresp=0 rlast=1
# dut.u_ob_rd --change (節錄)
      1834ns st_rcv[0]=010 st_out[0]=010 st_rcv[1]=001 st_out[1]=000 outp=0 freep=0 tm_v[0]=1 tm_v[1]=1 rb_used=020 o_avail=0
      1894ns st_rcv[0]=010 st_out[0]=010 st_rcv[1]=010 st_out[1]=000 outp=0 freep=0 tm_v[0]=1 tm_v[1]=0 rb_used=020 o_avail=0
      2230ns st_rcv[0]=011 st_out[0]=010 st_rcv[1]=010 st_out[1]=000 outp=0 freep=0 tm_v[0]=1 tm_v[1]=0 rb_used=020 o_avail=1
      2290ns st_rcv[0]=020 st_out[0]=01c st_rcv[1]=010 st_out[1]=000 outp=0 freep=0 tm_v[0]=0 tm_v[1]=0 rb_used=014 o_avail=1
      2330ns st_rcv[0]=020 st_out[0]=020 st_rcv[1]=010 st_out[1]=004 outp=1 freep=1 tm_v[0]=0 tm_v[1]=0 rb_used=00c o_avail=1
```

- #1 的第一個 DW 在 1514 ns 寫入 (`c_wr=1`)，第一個 R beat 在 1530 ns：中間是 R 的三級管線 (RAM 讀出 `fetch` → 4 項 beat 佇列 → 輸出暫存器，附錄 C RD-2)，所有 S_AXI 輸出都由 flop 驅動。
- beat 0–15 在 1530–1618 ns 送出。之後 S0 的 `st_out[0] = st_rcv[0] = 0x10`，沒有新資料可送 (`o_avail=0`)。
- 1894 ns 那一行：#2 收完，S1 的 `st_rcv[1] = 0x10` 已經齊了，`tm_v[1]` 被 `cpl_last` 清掉，TL 的 `rsv_total` 也從 `0x44` 降到 `0x2c`。但 `outp` 還指著 S0，R 停住。從 beat 15 (1618 ns) 到 beat 16 (2242 ns)，R channel 空了 624 ns，S1 的 16 個 DW 一直在 buffer 裡等。
- #3 在 2226 ns 開始寫入，beat 16–31 接著送出；S0 的最後一拍 fetch 之後 `outp` 前進 (2310 ns 那一行 `outp=1`)，下一拍 `freep` 也前進 (2314 ns 那一行 `freep=1`，此時 `tm_v[0]` 已是 0)。S1 的 beat 32–47 緊接著送出，beat 47 `RLAST=1`。注意 `st_out` 和 `outp` 是 fetch (從 RAM 讀出) 的進度，比 R 握手早幾拍。
- `rb_used` 每 fetch 一拍就減 1，在 2330 ns 那一行 (beat 32 握手那一拍) 剩 `0x00c` (S1 還有 12 拍沒從 RAM 讀出)。
- 48 拍的 `RID` 都是 3，`RRESP` 都是 `00`。

#### 例 2：後面的段先回、而且拆成兩包 (`pcie_axi_rd_split_test` 第 2 輪)

AR：`ARADDR = 0x8001_3040`，其餘同例 1 (2430 ns 握手)。S0 = `0x1_2000_3040` 32 DW Tag 0，S1 = `0x1_2000_30C0` 16 DW Tag 1 (MRd 的 eop 在 2466、2490 ns)。這一輪 Host 先把 S1 分成兩包 8 DW 回，再回 S0 的兩包 16 DW：

```
# link_if --when rx_valid,rx_ready (只列 header 三拍)
      2498ns rx_sop=1 rx_data=4a000008    2502ns rx_data=00000040    2506ns rx_data=01000140
      2542ns rx_sop=1 rx_data=4a000008    2546ns rx_data=00000020    2550ns rx_data=01000160
      2826ns rx_sop=1 rx_data=4a000010    2830ns rx_data=00000080    2834ns rx_data=01000040
      2902ns rx_sop=1 rx_data=4a000010    2906ns rx_data=00000040    2910ns rx_data=01000000
# req_if --when cpl_valid (sop / eop 拍)
      2558ns cpl_sop=1 cpl_last=0 cpl_tag=01 cpl_byte_count=0040 cpl_lower_addr=40
      2586ns cpl_eop=1 cpl_last=0 cpl_tag=01 cpl_byte_count=0040 cpl_lower_addr=40
      2606ns cpl_sop=1 cpl_last=0 cpl_tag=01 cpl_byte_count=0020 cpl_lower_addr=60
      2634ns cpl_eop=1 cpl_last=1 cpl_tag=01 cpl_byte_count=0020 cpl_lower_addr=60
      2918ns cpl_sop=1 cpl_last=0 cpl_tag=00 cpl_byte_count=0080 cpl_lower_addr=40
      2978ns cpl_eop=1 cpl_last=0 cpl_tag=00 cpl_byte_count=0080 cpl_lower_addr=40
      2998ns cpl_sop=1 cpl_last=0 cpl_tag=00 cpl_byte_count=0040 cpl_lower_addr=00
      3058ns cpl_eop=1 cpl_last=1 cpl_tag=00 cpl_byte_count=0040 cpl_lower_addr=00
# s_if --when rvalid,rready
 beat 0      2934ns rid=0003 rdata=48003041 rresp=0 rlast=0
 beat 47     3170ns rid=0003 rdata=48003041 rresp=0 rlast=1
```

S1 在 2634 ns 就收齊了，但第一個 R beat 要等 S0 的第一包 (2918 ns 開始交給 bridge)，在 2934 ns 才出現。S1 的兩包：第 1 包 BC 64、LA `0x40` (S1 的總數、起點 `0x30C0`)；第 2 包 BC 32 (= 64 − 32)、LA `0x60` (起點 `0x30E0`)。

注意第 1 包停在 `0x30E0`，這**不是** 64B 邊界。PCIe 規定 Completer 拆分時，除了最後一包的結尾以外，切點必須對齊 RCB (Root Complex 是 64B 或 128B)，所以真實的 Host 不會這樣切。這是 directed Host (`cpl_chunks(s1, '{8, 8})`，`pcie_axi_dir_vseqs.sv:525`) 為了製造「後面的段分兩包先到」而刻意的寫法。Bridge 和 TL 都不檢查切點是否對齊 RCB；bridge 只檢查 Byte Count / Lower Address 接不接得上，這兩包接得上，所以照收。

#### 例 3：8 段 outstanding、segment table 滿、別的 ID 先到也要等 (`pcie_axi_rd_multi_id_test`)

這個 test 送 40 個讀取 (`ARADDR = 0x8000_8000 + i×0x100`，長度 1..64 拍隨機，`i` 是 3 的倍數時 `ARID=7`，其餘 0..5 隨機)，`CTRL.MRRS = 128B`，Host (`pcie_rc_responder_seq`) 延遲較長而且會在 64B RCB 上隨機拆分。視窗 0，所以 MRd 是 3DW (例：`00000020 / 010000ff / 10008000`)。前 7 個 AR：

| AR | 握手 | `ARID` | `ARADDR` | 拍數 | 段：PCIe 位址 / DW / Tag (MRd 握手時間) |
|---|---|---|---|---|---|
| AR0 | 1342 ns | 7 | `8000_8000` | 39 | `1000_8000` / 32 / 0 (1354)、`1000_8080` / 7 / 1 (1362) |
| AR1 | 1366 ns | 5 | `8000_8100` | 48 | `1000_8100` / 32 / 2 (1378)、`1000_8180` / 16 / 3 (1386) |
| AR2 | 1370 ns | 2 | `8000_8200` | 27 | `1000_8200` / 27 / 4 (1394) |
| AR3 | 1378 ns | 7 | `8000_8300` | 24 | `1000_8300` / 24 / 5 (1402) |
| AR4 | 1406 ns | 1 | `8000_8400` | 50 | `1000_8400` / 32 / 6 (1418)、`1000_8480` / 18 / 7 (1426) |
| AR5 | 1410 ns | 2 | `8000_8500` | 14 | 等 segment table：`1000_8500` / 14 / **0** (4830) |
| AR6 | 1418 ns | 7 | `8000_8600` | 28 | 等 segment table (MRd 的 eop 在 6150 ns，Tag 0) |

**Segment table 滿、`ARREADY` 掉下**：

```
# dut.u_ob_rd --change
      1414ns tail=7 issp=6 outp=0 freep=0 seg_room=1 ar_cnt=2 s_axi_arready=0
      1418ns tail=8 issp=6 outp=0 freep=0 seg_room=0 ar_cnt=1 s_axi_arready=1
      1422ns tail=8 issp=7 outp=0 freep=0 seg_room=0 ar_cnt=2 s_axi_arready=0
      ...
      4818ns tail=8 issp=8 outp=1 freep=0 seg_room=0 ar_cnt=2 s_axi_arready=0
      4822ns tail=8 issp=8 outp=1 freep=1 seg_room=1 ar_cnt=2 s_axi_arready=0
      4826ns tail=9 issp=8 outp=1 freep=1 seg_room=0 ar_cnt=1 s_axi_arready=1
# s_if
      1422ns arvalid=1 arready=0 arid=0005 araddr=80008700 arlen=3d     (一直到 4826 ns 才握手)
```

1418 ns 那一行 `tail − freep = 8` = `OB_RSEG_MAX`，`seg_room=0`，同一拍 AR6 握手。1422 ns 那一行 AR5、AR6 都在 AR 佇列裡 (`ar_cnt=2`)，所以從 1422 ns 起 `ARREADY=0`，AR7 (`ARID=5`、`0x8000_8700`) 一直等到 4826 ns。釋放的條件：AR0 的第一段 (Tag 0) 的 32 拍都讀出 (`st_out[0]=0x20`，4818 ns 那一行) 而且 Tag 0 已經不在 tag map (`tm_v[0]` 在 4786 ns 那一行變 0)，`freep` 在 4822 ns 那一行前進，AR5 的段立刻被配置 (4826 ns 那一行 `tail=9`)，它的 MRd 在 4830 ns 握手，拿到 Tag **0**：那時 Tag 1、2、5、7 還在等 Completion，Tag 3、4、6 已經收完 (見下表) 也是空的，但 0 是編號最小的空 Tag。

**CplD 的到達順序和 R 的順序** (LINK_MON 的 eop 時間，只列前幾個)：

| CplD (eop) | Tag | BC / LA / Length | 屬於 |
|---|---|---|---|
| 2222 ns | 7 | 72 / `0x00` / 16 | AR4 第二段的前 16 DW |
| 2878 ns | 6 | 128 / `0x00` / 32 | AR4 第一段，整段 |
| 3354 ns | 3 | 64 / `0x00` / 16 | AR1 第二段 |
| 3878 ns | 4 | 108 / `0x00` / 27 | AR2 |
| 4638 ns | 0 | 128 / `0x00` / 32 | AR0 第一段 |
| 5250 ns | 2 | 128 / `0x00` / 32 | AR1 第一段 |
| 6062 ns | 1 | 28 / `0x00` / 7 | AR0 第二段 |
| 6486 ns | 5 | 96 / `0x00` / 24 | AR3 |
| 11574 ns | 7 | 8 / `0x40` / 2 | AR4 第二段的最後 2 DW |

| R burst | `RID` | 第一拍 | `RLAST` |
|---|---|---|---|
| AR0 | 7 | 4674 ns | 6138 ns |
| AR1 | 5 | 6142 ns | 6398 ns |
| AR2 | 2 | 6402 ns | 6542 ns |
| AR3 | 7 | 6546 ns | 6654 ns |
| AR4 | 1 | 6658 ns | 11618 ns |
| AR5 | 2 | 11622 ns | 11682 ns |
| AR6 | 7 | 11686 ns | 11834 ns |

- AR4 (`ARID=1`) 的資料最早到 (2222、2878 ns)，但它的 R 在 6658 ns 才開始，因為 AR0–AR3 排在前面。AR0 的第一段在 4638 ns 才到，第二段 (Tag 1) 在 6062 ns 才到，所以 AR0 的 R 從 4674 ns 送到 6138 ns，中間停了一段。不同的 `ARID` 本來可以先送，這個 bridge 選擇不這樣做 (D-04)。
- AR4 的 beat 0–47 在 6658–6874 ns 送完，最後 2 拍要等 Tag 7 的第二包 (11574 ns)，beat 48、49 在 11610、11618 ns。這 4.7 us 之間 R channel 完全沒有動作，AR5 的資料 (Tag 0，5714 ns 就到了) 也只能等。這就是 head-of-line blocking。
- Tag 7 的兩包是合法的 RCB 拆分：段起點 `0x8480`、18 DW (72 byte)。第 1 包 16 DW 停在 `0x84C0` (64B 邊界)，BC 72、LA `0x00`；第 2 包 BC = 72 − 64 = 8、LA = `0x84C0 & 0x7F = 0x40`、Length 2，`8 + 0 ≤ 8` 是最後一包。`u_ob_rd` 在兩個 `cpl_sop` 算出 `exp_bc=0048 exp_la=00` (2242 ns) 和 `exp_bc=0008 exp_la=40` (11594 ns，`c_rcv=010`)，都相符。
- 同一個 `ARID=7` 的 AR0、AR3、AR6 依 AR 順序回，這是 AXI 的要求；這個 bridge 對所有 ID 都這樣做，所以自然成立。

#### 例 4：不對齊的起點與單拍 narrow 讀取 (`pcie_axi_rd_smoke_test`)

`rd_smoke` 的第 2、3 個讀取同時送出：`ARADDR = 0x9000_3006`、4 拍、`ARSIZE=2`、`ARID=2` (視窗 2 → `0x4000_3006`，3DW)；`ARADDR = 0xA000_0103`、1 拍、`ARSIZE=0` (1 byte)、`ARID=1` (視窗 3 → `0x2_0000_0103`，4DW)。

```
# req_if --when req_valid,req_ready
      2026ns req_addr=0000000040003004 req_len=004 req_first_be=c req_last_be=f req_tag=00
      2046ns req_addr=0000000200000100 req_len=001 req_first_be=8 req_last_be=0 req_tag=01
# link_if --when tx_valid,tx_ready
      2034ns tx_sop=1 tx_data=00000004    2038ns tx_data=010000fc    2042ns tx_eop=1 tx_data=40003004
      2054ns tx_sop=1 tx_data=20000001    2058ns tx_data=01000108    2062ns tx_data=00000002    2066ns tx_eop=1 tx_data=00000100
# link_if --when rx_valid,rx_ready (header)
      2226ns rx_sop=1 rx_data=4a000004    2230ns rx_data=0000000e    2234ns rx_data=01000006
      2430ns rx_sop=1 rx_data=4a000001    2434ns rx_data=00000001    2438ns rx_data=01000103
# dut.u_ob_rd --when cpl_valid,cpl_sop
      2270ns cpl_tag=00 c_len=004 c_fbe=c c_lo=2 exp_bc=000e exp_la=06 c_mismatch=0
      2462ns cpl_tag=01 c_len=001 c_fbe=8 c_lo=3 exp_bc=0001 exp_la=03 c_mismatch=0
```

- 第一筆：MRd 的位址是 DW 對齊的 `0x4000_3004` (bit[1:0] 不在 header 裡)，First BE `1100` 表示 `0x3004` 這個 DW 只有 byte 2、3 有效，也就是從 `0x3006` 開始。`fbe_lo = 2`，`exp_bc = 4×4 − 2 = 14`、`exp_la = {0x04[6:2], 2} = 0x06`，和 Host 回的 BC `0x00e`、LA `0x06` 相同。
- 第二筆：1 byte、`ARADDR[1:0] = 3` → First BE `1000`，Length 1 所以 Last BE `0000`。`exp_bc` = First BE 裡 1 的個數 = 1，`exp_la = 0x03`。MRd 是 4DW：DW2 `00000002` 是位址 [63:32]，DW3 `00000100` 是 [31:2]。
- R：第一筆 4 拍 (2286–2302 ns，`RID=2`)；第二筆 1 拍 (2478 ns，`RID=1`，`rdata=a5e50000`)，只有 lane 3 (`rdata[31:24]`) 是有效資料。AXI 規定 narrow 讀取時 master 只看該拍的有效 lane，bridge 把整個 DW 原樣交出。

### 在波形上觀察

1. `ARREADY` 是 flop：`rd_split` 一直是 1；`rd_multi_id` 在 segment table 滿、AR 佇列也滿 (`ar_cnt=2`) 時變 0，`[AXI_MULTI_ID]` 印出的就是這種拍數的總和。
2. 切段器每拍最多配置一段 (`alloc`)，`rs_valid` 接著拉起，`u_ob_arb.state` 進 4 (`A_HDR_R`) 後 `req_valid` 拉起；握手那一拍的 `req_tag` 就是這個 MRd 的 Tag，下一拍 `tm_v[tag]` 變 1。`rd_split` 的兩個 MRd 握手相差 8 ns。
3. `rb_used` 在配置時增加段長，每 fetch 一拍減 1，最大不超過 `OB_RBUF_DW = 512` (bind SVA `a_rbuf_occupancy` 檢查)。TL 的 `rsv_total` 在 MRd 握手時增加、在該 Tag 的 `cpl_last` 時減少。
4. `rx_eop` 之後約 5 拍 `cpl_sop` 才出現 (store-and-forward)；`cpl_ready` 從頭到尾都是 1。
5. 每個 `cpl_sop` 那一拍，"5 cpl / cto (TL requester -> bridge)" 群組裡的 `exp_bc` / `exp_la` 等於 `cpl_byte_count` / `cpl_lower_addr`。不在 `cpl_sop` 的拍，這兩個值隨 `rcv` 變化，沒有意義。
6. `st_out[i] <= st_rcv[i]` 永遠成立；R 停住的拍，最舊那段的 `st_out == st_rcv`，即使別的段已經收齊。
7. `cpl_last` 那一拍之後 `tm_v[tag]`、`st_tlive[段]` 變 0；段的所有拍讀出之後 `outp` 前進，`st_tlive=0` 時 `freep` 才前進。
8. 每一拍 `RID` = 該 AR 的 `ARID`；`RLAST` 只在 AR 最後一段的最後一拍；本課的 `RRESP` 全是 `00`。

### 對應 RTL

- `rtl/axi/pcie_axi_ob_rd.sv:174-188`：AR 握手 (`ar_fire`) 與接受時的檢查 ([`OB_EN`](#g-ob-ib-en)、INCR、`ARSIZE`、跨 4KB、ATU miss)；`:197` `seg_max = min(32 << mrrs, 256)` 在 AR 握手那一拍算好存進 AR 佇列。
- `rtl/axi/pcie_axi_ob_rd.sv:249-257`：切段器：`a_len = min(剩餘, seg_max)`、`a_last`、配置條件 `alloc = 有 AR && seg_room && rb_room`；`:262` 第一段的 First BE 用 `lane_mask` (`pcie_axi_pkg.sv:58`)；`pcie_axi_ob_rd.sv:280` 段長 1 時 Last BE = `0000`。
- `rtl/axi/pcie_axi_ob_arb.sv:79`：讀寫段同時在等時交替 (`pick_rd`)；`:132-140` `A_HDR_R` 保持 MRd 直到 `req_ready`；`:172-178` MRd 的 `req_*` 欄位；`:185` `rs_tag = req_tag`。
- `rtl/pcie_tl_requester.sv:87-97`：TL 選編號最小的空 Tag；`:117-128` RX 預留 `cpl_rsv(len)`。
- `rtl/axi/pcie_axi_ob_rd.sv:532-544`：tag map：MRd 握手時寫入，`cpl_last` (`c_clr`)、`cto_valid`、link down 時清除。
- `rtl/axi/pcie_axi_ob_rd.sv:297`：`cpl_ready = 1`；`:308-317` `exp_bc` / `exp_la`；`:320` `c_mismatch`；`:329-341` 一個 TLP 的去留在 `cpl_sop` 決定 (`c_sop_drop`、`drop_q`)、`c_wr`、`c_short`、`c_bcla_term`。
- `rtl/axi/pcie_axi_ob_rd.sv:400-408`：reorder buffer (`pcie_axi_ram`，33 bit = `{poisoned, data}`)，寫入位址 `st_base + rcv`。
- `rtl/axi/pcie_axi_ob_rd.sv:383-393`：輸出側：只看 `outp` 那一段 (`o_use_ram = out < rcv`、`o_avail`)，`free_seg` 要求 `!st_tlive`；`:413` RAM 讀出的拍 `RRESP` = poisoned ? `SLVERR` : `OKAY`；`:469` 一段最後一拍 fetch 後 `outp` 前進。
- `rtl/axi/pcie_axi_ob_rd.sv:474-476`：`rb_used` 配置時加段長、fetch 時減 1。
- `rtl/axi/pcie_axi_ob_rd.sv:548-566`：R 輸出暫存器；`:568-572` `ARREADY` = 下一拍 AR 佇列還有空位。

### 練習

**練習 1**：在你的 `rd_split` 波形上找 S1 的 MRd，逐欄位解碼。它在 reorder buffer 的哪裡？TL 為它預留多少 RX buffer？
<details><summary>答案</summary>

方法：在 "3 Link TX (DUT -> RC)" 找第二個 `tx_data[31:24]=20` 的 `tx_sop`；`st_base[1]` 是 reorder buffer 的起點；TL 的預留是 `len + 4×(ceil(len/16)+1)`。
Verilator (1402–1414 ns)：`20000010 / 010001ff / 00000001 / 200020c0`。DW0：Fmt `001`、Type `00000` = 4DW MRd，Length `0x010` = 16 DW；DW1：Requester ID `0100`、Tag `01`、Last/First BE `1111/1111`；DW2/DW3：位址 `0x1_2000_20C0` (= S0 起點 + 128 byte)。`st_base[1] = 0x020`，佔 [32..47]。TL 預留 16 + 4×(1+1) = 24 DW，`rsv_total` 從 `0x2c` 變 `0x44` (1386 ns 那一行)。這些值由 sequence 固定，VCS 上相同。
</details>

**練習 2**：`rd_split` 第 2 輪 (例 2) 的四個 CplD 依到達順序是 Tag 1 (8 DW)、Tag 1 (8 DW)、Tag 0 (16 DW)、Tag 0 (16 DW)。不看波形，算出每一包的 `exp_bc` / `exp_la`、哪幾包 `cpl_last=1`，並預測第一個 R beat 在哪一包交給 bridge 之後才出現。再到波形上驗證。
<details><summary>答案</summary>

方法：S1 起點 `0x30C0` (`[6:2]` = `0x10`)、16 DW；S0 起點 `0x3040` (`[6:2]` = `0x10`)、32 DW。套背景裡的公式。

| 包 | `rcv` | `exp_bc` | `exp_la` | `cpl_last` |
|---|---|---|---|---|
| Tag 1 #1 | 0 | 4×16 = 64 | `0x40` | 0 (64 > 32) |
| Tag 1 #2 | 8 | 4×(16−8) = 32 | `{0x10+8, 00}` = `0x60` | 1 |
| Tag 0 #1 | 0 | 128 | `0x40` | 0 |
| Tag 0 #2 | 16 | 64 | `{0x10+16 取 5 bit = 0, 00}` = `0x00` | 1 |

R 是依 AR 順序，第一拍來自 S0，所以要等 Tag 0 的第一包。Verilator：Tag 0 第一包的 `cpl_sop` 在 2918 ns，第一個 R beat 在 2934 ns；S1 早在 2634 ns 就收齊了。Tag 1 第 1 包停在 `0x30E0`，不是 RCB (64B) 邊界，真實 Host 不會這樣切 (例 2 的說明)。
</details>

**練習 3**：在你的 `rd_multi_id` 波形上，找一個「CplD 到得很早、但它所屬的 R burst 很晚才開始」的例子，量出資料在 reorder buffer 裡等了多久，並說明它在等哪一個段。另外找出 `ARREADY` 第一次長時間為 0 的那段時間，說明原因，以及是哪一個事件讓它恢復。
<details><summary>答案</summary>

方法：用 log 的 `RC -> DUT : CPLD ... req_id=0100` 列出每個 Tag 的到達時間，用 "2 req + wd (bridge -> TL requester)" 的 `req_tag` 把 Tag 對回段和 AR，再看 "6 S_AXI read: AR / R" 每個 burst 的第一拍。R 停住時看 `outp` 指的那一段，它的 `st_out == st_rcv`，就是在等它。`ARREADY` 看 `tail − freep` 和 `ar_cnt`。
Verilator：AR4 (`ARID=1`) 第一段 Tag 6 的 32 DW 在 2878 ns 就到了，它的 R 第一拍在 6658 ns，等了約 3.8 us。前面依序在等 AR0 的 Tag 0 (4638 ns 到)、AR0 的 Tag 1 (6062 ns 到)、AR3 的 Tag 5 (6486 ns 到)。AR4 的最後 2 拍又等 Tag 7 的第二包到 11574 ns，R channel 在 6874–11610 ns 之間沒有任何握手。`ARREADY` 從 1422 ns 起為 0：8 段都已配置 (`tail − freep = 8`)，AR5、AR6 塞滿 AR 佇列。4822 ns 那一行 `freep` 前進 (AR0 第一段讀完而且 Tag 0 已釋放)，AR5 的段被配置，4826 ns AR7 握手。VCS 上長度、ID、Host 的延遲都不同。`ARREADY` 的 back-pressure 一定會出現 (test 會檢查拍數大於 0)；「資料早到、R 要等前面的段」在 40 筆隨機讀取裡幾乎一定也找得到，但 test 沒有直接檢查它。
</details>

**練習 4**：`rd_smoke` 的第 2 筆讀取是 `ARADDR = 0x9000_3006`、`ARLEN = 3`、`ARSIZE = 2`。如果改成 `ARADDR = 0x9000_3005`、`ARLEN = 0`、`ARSIZE = 1` (2 byte)，MRd 的位址、Length、First / Last BE 和 Host 應該回的 BC / LA 是多少？R 的哪幾個 lane 有效？先用原本那筆在你的波形上驗證方法。
<details><summary>答案</summary>

方法：MRd 位址 = 轉換後的位址 & ~3；First BE = `lane_mask(ARADDR[1:0], ARSIZE)`；Length 1 時 Last BE = `0000`；`exp_bc` = First BE 的 1 的個數 (Length 1) 或 `4×len − fbe_lo`；`exp_la = {位址[6:2], fbe_lo}`。
原本那筆 (Verilator，VCS 相同)：`0x4000_3004`、Length 4、BE `1100/1111`、BC 14、LA `0x06`，對應 `exp_bc=000e exp_la=06`。
改成 2 byte：`ARSIZE=1`、`[1:0]=1`，`hi = 1 | 1 = 1`，First BE = lane 1..1 = `0010`。注意 `0x...3005` 對 2 byte 不對齊，AXI 的 narrow 單拍只有從起始位址到該 size 區塊結尾的 lane 有效，所以只有 lane 1 (1 byte)。MRd：`0x4000_3004`、Length 1、BE `0010/0000`；BC = 1、LA = `0x05`；R 只有 lane 1 (`rdata[15:8]`) 有效。這是推算的情境，test 裡沒有這一筆，可以對照 `pcie_axi_pkg.sv:58` 的 `lane_mask`。
</details>

**練習 5**：spec 6.8 最後一句：如果第 1 輪的 #1 (Tag 0 前半) 遺失，Host 只送 #2 和 #3。預測 bridge 對 #3 的檢查結果、48 個 R beat 的 `RDATA` / `RRESP`、`RLAST` 的位置，以及設哪一個 `INT_STATUS` 位元。
<details><summary>答案</summary>

方法：#3 到達時 S0 的 `rcv = 0`，所以 `exp_bc = 128`、`exp_la = 0x40`；#3 帶的是 BC 64、LA `0x00`，不符。`pcie_axi_ob_rd.sv:340` 的 `c_bcla_term` 成立：整包不寫入，S0 標 terminated、`term_resp = SLVERR` (`:519-521`)。#3 是 Tag 0 的 `cpl_last` (64 + 0 ≤ 64)，tag map 清掉。
R：S0 的 32 拍都在 `rcv` 之後，`RDATA = 0`、`RRESP = 10` (SLVERR)；S1 收齊、沒有終止，beat 32–47 照常送 `48002040`、`RRESP = 00`；beat 47 `RLAST=1`。AXI 的 RRESP 是逐拍的，一個 burst 裡有的拍 SLVERR、有的拍 OKAY 是合法的；master 怎麼處理 (例如把整個 burst 當成失敗) 由 master 自己決定。狀態：`INT_STATUS` bit 12 `OB_RD_CPL_ERR`，`OB_ERR_INFO.CODE = 9`、`OB_ERR_ADDR` = S0 的 AXI 起點 `0x8001_2040`，`CNT_ERR` 加 1。這個情境由 A6 的錯誤 test 驗證，這裡只要求預測。
</details>

---

## A4. Inbound (Host 存取 BAR0 -> M_AXI)

**目標**:
- 看懂 [Host](learning_guide.md#g-rc) 對 [BAR0](learning_guide.md#g-bar) 的 [MWr](learning_guide.md#g-mwr) / [MRd](learning_guide.md#g-mrd) 在 link RX 上的樣子 (就是 Stage 1 [L2](learning_guide.md#l2-completer-rc-讀寫-bar0-mwr--mrd--cpld) 的 [completer](learning_guide.md#g-requester-completer) 方向)，以及 [TL](learning_guide.md#g-tl) target 介面 [`tgt_*`](#g-tl-if) 怎麼把它拆成「一個 [DW](learning_guide.md#g-dw) 一次」的[握手](#g-handshake)。
- 看到 BAR0 offset 換成 [`IB_BASE`](#g-ib-base) + offset 的 [SoC](#g-soc-noc) 位址，每個 DW 變成一筆單拍 [AXI](#g-axi4) 交易 (`AxLEN=0`、`AxSIZE=2`、[INCR](#g-burst)、ID 0)，[`WSTRB`](#g-wstrb) 就是那個 DW 的 [Byte Enable](learning_guide.md#g-be)，[`AxPROT`](#g-cache-prot) / `AxCACHE` 來自 `IB_AXI_ATTR`。
- 看懂 [`IB_WR_MAX = 1`](#g-ib-max) (每筆寫入等 B 才收下一個 DW) 和 `IB_RD_MAX = 8` (讀取可以 pipeline 8 筆)。
- 看懂讀回來的 DW 由 TL completer 組成 [CplD](learning_guide.md#g-cpl) 回給 Host，[Byte Count](learning_guide.md#g-byte-count) / [Lower Address](learning_guide.md#g-lower-address) 和 Stage 1 [L3](learning_guide.md#l3-completion-拆分-mps--rcb--byte-count--lower-address) 是同一套。
- 在波形上看到規則 [IB-1](#g-ib-1)：MRd 要等它之前的寫入都收到 B 才發 [AR](#g-axi-channels)，所以一定讀到新值。

**跑法**:
```tcsh
cd sim
make -f Makefile.axi run   TEST=pcie_axi_ib_wr_test SEED=1 VERB=UVM_MEDIUM
make -f Makefile.axi verdi TEST=pcie_axi_ib_wr_test SEED=1
grep LINK_MON pcie_axi_ib_wr_test_1.log | grep -E "RC -> DUT : (MWR|MRD)" | head -30
make -f Makefile.axi run   TEST=pcie_axi_ib_rd_test SEED=1 VERB=UVM_MEDIUM
grep LINK_MON pcie_axi_ib_rd_test_1.log | grep -v -E "CFG|tag=0[0-8] " | head -40
make -f Makefile.axi run   TEST=pcie_axi_ib_order_test SEED=1 VERB=UVM_MEDIUM
grep LINK_MON pcie_axi_ib_order_test_1.log | grep -v -E "CFG|tag=0[0-8] " | head -12
grep -E "IB_SB|AXI_SLV" pcie_axi_ib_*_test_1.log
```

`ib_wr` 用在例 1、例 2、練習 1、2；`ib_rd` 用在例 3、例 4、練習 3、4；`ib_order` 用在例 5、練習 5。Host 送的 [TLP](learning_guide.md#g-tlp) 在 log 是 `RC -> DUT : MWR` / `MRD` ([Requester ID](learning_guide.md#g-bdf) `0000`)，DUT 回的 CplD 是 `DUT -> RC : CPLD ... req_id=0000`。[列舉](learning_guide.md#g-enumeration)用掉 [Tag](learning_guide.md#g-tag) 00–08，所以 Host 對 BAR0 的第一筆交易是 Tag `09`；`grep -v -E "CFG|tag=0[0-8] "` 就是把列舉的 Config 交易和它們的 Completion 濾掉。結尾的 `[IB_SB]` 印出 [inbound](#g-outbound-inbound) scoreboard 的統計 (`tgt_wr` 次數、被丟棄的寫入、最多同時 [outstanding](#g-outstanding) 的寫 / 讀)，`[AXI_SLV]` 印出 [M_AXI](#g-s-axi-m-axi) slave 收到的交易數。

**先開哪些 Verdi 群組**:
- "4 Link RX (RC -> DUT)"：Host 的 MWr / MRd。
- "7 Inbound: TL target (BAR0) side"：`wr_valid/wr_ready/wr_addr/wr_data/wr_be`、`rd_valid/rd_ready/rd_addr`、`rdata_valid/rdata`，以及 `u_ib` 的 `wr_out`、`wr_ahead`、`rd_out`、`sq_head_syn`。
- "8 M_AXI write"：`awvalid/awready/awid/awaddr/awlen/awsize/awburst/awcache/awprot`、`wvalid/wready/wdata/wstrb/wlast`、`bvalid/bready/bresp`。
- "9 M_AXI read"：`arvalid/arready/araddr/arcache/arprot`、`rvalid/rready/rdata/rresp`。
- "3 Link TX (DUT -> RC)"：DUT 回 Host 的 CplD。
- 建議手動加入 `tb_axi_top/dut/u_ib` 的 `wr_drop wr_acc aw_v w_v b_fire rd_rise rd_armed ar_v ar_pend`，以及 `tb_axi_top/dut/u_tl/u_completer` 的 `state chunk cur_addr` (state：1 `C_CHUNK`、2 `C_FETCH`、3 `C_SEND`，Stage 1 [L3](learning_guide.md#l3-completion-拆分-mps--rcb--byte-count--lower-address))。

### 背景

**Host 存取 BAR0**：列舉完成後 BAR0 = `0xF000_0000`、4 KB (Stage 1 [L1](learning_guide.md#l1-configuration-與-enumeration))。Host 寫 BAR0 用 MWr ([Posted](learning_guide.md#g-posted)，沒有 Completion)，讀用 MRd ([Non-Posted](learning_guide.md#g-non-posted)，DUT 一定要回 CplD)。Stage 1 的 TB 把 TL 的 target 介面接到一塊 BAR 記憶體模型；Stage 2 換成 `u_ib`，Host 存取 BAR0 就變成 SoC 上的 M_AXI 交易，所以 BAR0 可以對應到 SoC 的 DDR 或某一組周邊暫存器。這是很多 PCIe [Endpoint](learning_guide.md#g-ep) 讓 Host 直接看到 SoC 記憶體的作法。

**TL target 介面的行為** (spec 7.1；這些都是 Stage 1 TL 原本的行為，bridge 只能配合)：

| 項目 | 行為 |
|---|---|
| 寫入 | MWr 的**每個 DW** 做一次 `tgt_wr` 握手。`tgt_wr_addr` = BAR0 內的 offset (DW 對齊)。第一個 DW 用 First BE、最後一個用 Last BE、中間 `1111`。BE 可能是 `0000` (zero-length write) |
| 寫入的 back-pressure | `tgt_wr_ready=0` 時 RX parser 停在這個 MWr，排在後面的所有 TLP (包含 outbound 讀取的 CplD) 都出不來 |
| 讀取位址 | Completer 依 [MPS](learning_guide.md#g-mps) 對齊的區塊把 MRd 分成 chunk，每個 chunk 連續發出最多 `mps_dw` 個 `tgt_rd` 握手，不等資料。chunk 之間 `tgt_rd_valid` 會掉下 |
| 讀取資料 | `tgt_rdata_valid` 沒有 back-pressure，必須依位址發出的順序回來，一拍最多一筆 |
| 讀取一律整個 DW | `tgt_rd` 沒有 BE。BE 只影響 CplD 的 Byte Count / Lower Address。zero-length read 也會發一次 `tgt_rd` ([G-19](#g-doc-ids)) |
| 錯誤 | target 介面沒有錯誤輸入，completer 只會回 [SC](learning_guide.md#g-cpl-status) 或 [UR](learning_guide.md#g-ur) (UR 是 TL 自己判定的，例如不支援的請求)，不會回 [CA](learning_guide.md#g-ca) (G-22) |

**位址轉換** (spec 7.2)：`m_axi_awaddr / m_axi_araddr = {IB_BASE[31:12], tgt_addr[11:0]}` (`BAR0_SIZE_LOG2 = 12`)，bit[1:0] 清成 0。UVM 環境的 `IB_BASE = 0x4000_0000`，所以 BAR0 offset `0x204` → `0x4000_0204`。位址在 `tgt_*` 握手那一拍組好並鎖存，`AxPROT` / `AxCACHE` 也在同一拍從 `IB_AXI_ATTR` 鎖存 (附錄 C IB-b)，因為 AXI 要求 `VALID` 期間內容不變。

**寫入** (spec 7.3)：
- `tgt_wr_be == 0000`：接受 (`tgt_wr_ready=1`) 並丟棄，不發 AXI 交易。[`CTRL.IB_EN = 0`](#g-ob-ib-en) 時也接受並丟棄，另外設 [`INT_STATUS.IB_DISABLED`](#g-int-status-irq)。
- 其餘：鎖進深度 1 的 AW / W 暫存，`awvalid` 和 `wvalid` 同時拉起，各自保持到自己的 `ready`。AXI4 允許 AW 和 W 任意先後，B 必須在 AW 和 W 都握手之後。`WSTRB = tgt_wr_be`，`WLAST = 1`。
- `wr_out` (outstanding 的寫入數) 在 **`tgt_wr` 握手那一拍**加 1、B 握手時減 1。`tgt_wr_ready = (wr_out < IB_WR_MAX) && AW/W 暫存可用`，和讀取的狀態無關。
- **為什麼 `IB_WR_MAX` 預設是 1**：PCIe 規定 Posted 不可以越過 Posted。AXI 對同一個 [`AWID`](#g-axi-id) 只保證 B 依 AW 順序回來，不保證打到**不同 slave** 的寫入實際生效的先後 (例如 Host 先寫資料到 DDR、再寫一個旗標到周邊暫存器，兩筆同時在 interconnect 裡時旗標可能先生效)。每筆寫入等 B 才發下一筆，順序就由 B 保證。代價是吞吐量受 slave 的 AW→B 延遲限制 (附錄 C IB-f：slave 永遠 ready 時每 DW 3 cycle)。BAR0 只對應單一 slave 時可以調大 (D-13)。

**AXI 屬性 `IB_AXI_ATTR`** (offset `0x030`，UVM 初始化寫 `0x02`)：
- `AxPROT[2:0]`：bit 0 = 1 表示 privileged、bit 1 = 1 表示 non-secure、bit 2 = 1 表示 instruction access。預設 `010` = unprivileged、non-secure、data。Host 來的存取不應該被當成 secure 的存取。
- `AxCACHE[3:0]`：預設 `0000` = Device Non-bufferable，B 代表寫入已經到最終目的地。改成 bufferable 時 B 可能由中間的元件 (例如 interconnect 的 write buffer) 回，跨 slave 的 Posted 順序就要靠 interconnect 的實作，整合者要自己確認 (spec 7.3)。

**讀取** (spec 7.4)：
- 每個 `tgt_rd` 握手發一筆 AR (`arlen=0`、`arid=0`)。最多 `IB_RD_MAX = 8` 筆 outstanding (`rd_out`)。全部用同一個 ID，AXI 保證同 ID 的 R 依 AR 順序回來，剛好符合 `tgt_rdata`「依序、沒有 Tag」的要求。
- 回傳來源佇列：每個被接受的 `tgt_rd` 推入一項 (`AXI` = 已發 AR，或 `SYN` = `IB_EN=0` 時的合成回應)，`tgt_rdata_valid` 只由佇列的頭產生，所以合成回應不會插隊 ([A6](#a6-錯誤回報-decerr--slverr-int_status-irq))。
- 每次讀取都是整個 DW，即使 Host 只讀 1 byte 或做 zero-length read。**整合限制**：SoC 若把 read-to-clear、pop-on-read 的暫存器放在 BAR0 對應的範圍，Host 的 byte 讀取也會觸發副作用，bridge 看不到 BE，無法避免。
- [`rresp != OKAY`](#g-resp) 時，回給 Host 的仍然是 SC 的 CplD，資料換成 [`IB_ERR_RDATA`](#g-ib-err-rdata) (預設全 1)，因為 TL 沒有回 Completer Abort 的路徑 (D-05、A6)。

**CplD 回 Host**：由 TL 的 completer 產生，bridge 不經手。completer 在一個 chunk 的資料都回來後才送該 chunk 的 CplD ([store-and-forward](#g-store-forward))，chunk 在 MPS 對齊的邊界切 (這個環境 MPS = 256B = 64 DW)，Byte Count / Lower Address 的算法就是 Stage 1 [L3](learning_guide.md#l3-completion-拆分-mps--rcb--byte-count--lower-address) 例 1。

**規則 IB-1** (spec 7.4，[ordering](learning_guide.md#g-ordering) 的整體整理見 [A5](#a5-ordering-與-flush-read))：PCIe 規定 MRd 不可以越過同方向較早的 MWr，所以 Host「先寫後讀」一定要讀到新值。TL 的 RX parser 一次處理一個 TLP，所以在 `tgt_*` 上，較早的 MWr 的所有 `tgt_wr` 一定早於較晚的 MRd 的第一個 `tgt_rd_valid`。但 AXI 的寫 channel 和讀 channel 之間沒有順序：AXI 規定 master 若需要讀寫的順序，必須等寫入的 B 回來再發讀取。所以：

> 一個讀取 chunk 的 `tgt_rd`，要等「它出現時已被接受的所有寫入」都收到 B 才接受。
> ```
> tgt_rd_valid 0 -> 1 那一拍 : rd_armed <= 1;  wr_ahead <= wr_out_nxt   (含當拍的握手與 B)
> 每個 B 握手                 : wr_ahead != 0 時 wr_ahead <= wr_ahead - 1
> tgt_rd_ready = rd_armed && (wr_ahead == 0) && (rd_out < IB_RD_MAX) && AR 暫存可用
> ```

所有寫入用同一個 `AWID`，B 依 AW 順序回來，所以前 `wr_ahead` 個 B 就是那些較早的寫入。反方向不擋：PCIe 允許、而且為了避免死結要求 Posted 能越過 Non-Posted，所以 `tgt_wr_ready` 和讀取無關，M_AXI 上的讀和寫可以同時進行 (O-12)。用快照而不是「`wr_out == 0` 才讀」，是因為 Host 持續寫的時候 `wr_out` 可能一直不歸零，讀取會被餓死；快照只等固定數量的 B。

### 真實例子

以下時間、位址、資料都來自 Verilator 跑 seed 1 的結果 (`clk` 週期 4 ns，列表的讀法見[怎麼使用](#怎麼使用)的「怎麼讀課文的列表」)。

**關於 VCS 上的數值**：VCS 的亂數序列不同，時間點、寫入的資料、M_AXI slave 的 `AWREADY` / `WREADY` / `ARREADY` 隨機空拍與 B / R 的延遲都會不一樣。由 sequence 固定、VCS 上相同的部分：`ib_wr` 開頭 16 筆 1 DW 寫入的位址 (`0x200`、`0x204`… `0x23C`) 和 BE (`0000` 到 `1111` 依序)；`ib_rd` 的 directed 部分 (`0x104` 讀 128 DW、`0x000` 讀 256 DW、`0x3C0` 讀 100 DW、`0x500`–`0x50C` 四筆 byte 讀取、`0x600` 的 zero-length read、`0x604` 的 2 DW 讀取)；`IB_BASE`、`IB_AXI_ATTR`。`ib_wr` 的多 DW 寫入和 `ib_order` 的位址、長度是隨機的。在 Verdi 裡找事件：
- Host 的 TLP：在 "4 Link RX (RC -> DUT)" 找 `rx_sop=1` 而且 `rx_data[31:24] = 40` ([3DW](learning_guide.md#g-header) MWr) 或 `00` (3DW MRd)，DW2 就是 `F000_0xxx`。
- M_AXI：在 "8 M_AXI write" 找 `awvalid && awready` 而且 `awaddr = 4000_0xxx` (同一個 offset)；讀取在 "9 M_AXI read" 找 `arvalid && arready`。
- DUT 的 CplD：在 "3 Link TX (DUT -> RC)" 找 `tx_sop=1` 而且 `tx_data = 4a00xxxx`，DW2[15:8] 是 Host 的 Tag。

#### 例 1：zero-length write 被丟棄，1 DW 寫入變成一筆 M_AXI 寫入 (`pcie_axi_ib_wr_test`)

```
# link_if --when rx_valid,rx_ready
      1350ns rx_sop=1 rx_eop=0 rx_data=40000001
      1354ns rx_sop=0 rx_eop=0 rx_data=00000900
      1358ns rx_sop=0 rx_eop=0 rx_data=f0000200
      1362ns rx_sop=0 rx_eop=1 rx_data=57824c06
      1430ns rx_sop=1 rx_eop=0 rx_data=40000001
      1434ns rx_sop=0 rx_eop=0 rx_data=00000a01
      1438ns rx_sop=0 rx_eop=0 rx_data=f0000204
      1442ns rx_sop=0 rx_eop=1 rx_data=46fda264
```

| DW (第二個 MWr) | 欄位 | Bits | 值 | 意義 |
|---|---|---|---|---|
| DW0 `40000001` | [Fmt / Type](learning_guide.md#g-fmt-type) / [Length](learning_guide.md#g-length) | 31:29 / 28:24 / 9:0 | `010` / `00000` / 1 | 3DW 帶資料的 MWr，1 DW |
| DW1 `00000a01` | Requester ID / Tag | 31:16 / 15:8 | `0000` / `0a` | RC。MWr 是 Posted，Tag 不會被用來配對 |
| | Last BE / First BE | 7:4 / 3:0 | `0000` / `0001` | Length 1，只有 First BE 有意義：只寫 byte 0 |
| DW2 `f0000204` | Address [31:2] | 31:2 | `0xF000_0204` | BAR0 offset `0x204` |
| DW3 `46fda264` | data | 31:0 | | little-endian：byte 0 (offset `0x204`) = `0x64` (`bit[7:0]`) |

第一個 MWr (Tag `09`) 的 DW1 = `00000900`，First BE `0000`：zero-length write。

```
# tgt_if --when wr_valid,wr_ready
      1382ns wr_addr=00000200 wr_data=57824c06 wr_be=0
      1462ns wr_addr=00000204 wr_data=46fda264 wr_be=1
      1622ns wr_addr=00000208 wr_data=220eee97 wr_be=2
# dut.u_ib --change
      1382ns wr_out=0 wr_drop=1 wr_acc=0 aw_v=0 w_v=0 b_fire=0
      1462ns wr_out=0 wr_drop=0 wr_acc=1 aw_v=0 w_v=0 b_fire=0
      1466ns wr_out=1 wr_drop=0 wr_acc=0 aw_v=1 w_v=1 b_fire=0
      1618ns wr_out=1 b_fire=1 tgt_wr_valid=1 tgt_wr_ready=0
      1622ns wr_out=0 b_fire=0 tgt_wr_valid=1 tgt_wr_ready=1
# m_if
      1466ns awvalid=1 awready=0 awid=0000 awaddr=40000204 awlen=00 awsize=2 awburst=1 awcache=0 awprot=2 wvalid=1 wready=0 wdata=46fda264 wstrb=1 wlast=1
      1470ns (W 握手)  wvalid=1 wready=1
      1566ns (AW 握手) awvalid=1 awready=1 awaddr=40000204
      1618ns (B 握手)  bvalid=1 bready=1 bresp=0
```

- 1382 ns：offset `0x200`、`wr_be=0` 的 `tgt_wr` 握手。`wr_drop=1`，`tgt_wr_ready` 在這一拍是 1 (被丟棄的寫入一律接受)，`wr_out` 不變，M_AXI 上沒有任何交易。整個 `ib_wr` 有 763 次 `tgt_wr`、762 筆 M_AXI 寫入，差的就是這一筆 (log：`tgt_wr 763 (dropped 1)`)。
- 1462 ns：offset `0x204` 握手，`wr_acc=1`。下一拍 (1466 ns 那一行) `awvalid`、`wvalid` 同時拉起：`awaddr = 0x4000_0204` (`IB_BASE` + `0x204`)、`awlen=0`、`awsize=2` (4 byte)、`awburst=1` (INCR)、`awid=0`、`awcache=0`、`awprot=2`；`wdata` 原樣、`wstrb = 0001` = BE、`wlast=1`。
- slave 的 `WREADY` 先到，W 在 1470 ns 握手；`AWREADY` 很慢 (這個 test 設 `aw_ready_pct = 10`)，AW 拖到 1566 ns；B 在 1618 ns，在 AW 和 W 都握手之後，符合 AXI4。
- `wr_out` 從 1466 ns 那一行起為 1 = `IB_WR_MAX`，下一個 DW (`0x208`) 的 `tgt_wr_valid` 從 1538 ns 就在等，`tgt_wr_ready=0`，直到 B 之後 (1622 ns) 才握手。整個 test `wr_out` 最大就是 1 (log：`max writes / reads outstanding 1 / 8`)。

#### 例 2：多 DW 的 MWr 被拆成一個一個 AXI 寫入 (`pcie_axi_ib_wr_test`)

Host 的 Tag `19`：`40000002 / 0000193f / f00006c0 / f65600c2 / 79b57a96`。Length 2、First BE `1111`、Last BE `0011`，offset `0x6C0`。

```
# tgt_if --when wr_valid,wr_ready
      3034ns wr_addr=000006c0 wr_data=f65600c2 wr_be=f
      3134ns wr_addr=000006c4 wr_data=79b57a96 wr_be=3
# m_if 的 AW / W / B 握手
      3038ns W  wdata=f65600c2 wstrb=f        3090ns AW awaddr=400006c0      3130ns B bresp=0
      3142ns W  wdata=79b57a96 wstrb=3        3214ns AW awaddr=400006c4      3270ns B bresp=0
```

- 兩個 DW 變成兩筆獨立的單拍 AXI 寫入。第二筆 `WSTRB = 0011` = Last BE，只寫 `0x6C4`、`0x6C5` 兩個 byte。
- 第二個 DW 的 `tgt_wr` 要等第一筆的 B (3130 ns)，在 3134 ns 才握手：每個 DW 都是一次完整的 AW→B 來回。
- 這個 MWr 在 link 上 2086 ns 就收完了 (log 的 `LINK_MON` 時間)，但到 3034 ns 才交到 `tgt_*`：它前面有 Tag `0a`–`18` 的 15 筆 1 DW 寫入，每筆都要等自己的 B。2086 ns 時 `tgt_*` 才做到 offset `0x220` (2006 ns 握手)，`0x224`–`0x23C` 的 7 筆還排在它前面，它只能在 TL 的 RX buffer 裡等。`rx_ready` 一直是 1，Host 不會感覺到；能限制 Host 送多少寫入的是 TL 宣告的 Posted [credit](learning_guide.md#g-credit) (Stage 1 [L5](learning_guide.md#l5-flow-control-credits))。
- 同一個 test 最後 Host 讀回整個 BAR0：MRd Tag `31` 在 link 上 46270 ns 就收下了，但 `tgt_rd_valid` 到 66894 ns 才拉起，第一個 `tgt_rd` 握手在 66946 ns：MRd 不能越過前面的 MWr，TL 的 RX parser 要先把前面所有 MWr 的 DW 交完 (最後一個 `tgt_wr` 在 66866 ns)；接著 IB-1 再等最後那筆寫入的 B (66898 ns 那一行 `wr_ahead=1`，66942 ns B 握手)，66946 ns `tgt_rd_ready` 才變 1。

#### 例 3：byte 讀取：Host 只要 1 byte，M_AXI 讀整個 DW (`pcie_axi_ib_rd_test`)

```
# link_if --when rx_valid,rx_ready   (Host 的 MRd，Tag 0d)
     13118ns rx_sop=1 rx_eop=0 rx_data=00000001
     13122ns rx_sop=0 rx_eop=0 rx_data=00000d02
     13126ns rx_sop=0 rx_eop=1 rx_data=f0000504
# tgt_if --change
     13154ns rd_valid=1 rd_ready=0 rd_addr=00000504 rdata_valid=0
     13158ns rd_valid=1 rd_ready=1 rd_addr=00000504 rdata_valid=0
     13306ns rd_valid=0 rd_ready=0 rdata_valid=1 rdata=5b1b0000
# m_if
     13162ns arvalid=1 arready=1 arid=0000 araddr=40000504 arlen=00 arsize=2 arburst=1 arcache=0 arprot=2
     13306ns rvalid=1 rready=1 rdata=5b1b0000 rresp=0 rlast=1
# link_if --when tx_valid,tx_ready   (DUT 的 CplD)
     13314ns tx_sop=1 tx_eop=0 tx_data=4a000001
     13318ns tx_sop=0 tx_eop=0 tx_data=01000001
     13326ns tx_sop=0 tx_eop=0 tx_data=00000d05
     13330ns tx_sop=0 tx_eop=1 tx_data=5b1b0000
```

| TLP | DW | 欄位 | 值 | 意義 |
|---|---|---|---|---|
| MRd | DW0 `00000001` | Fmt / Type / Length | `000` / `00000` / 1 | 3DW MRd，1 DW |
| | DW1 `00000d02` | Req ID / Tag / Last BE / First BE | `0000` / `0d` / `0000` / `0010` | 只讀 byte 1 |
| | DW2 `f0000504` | Address | `0xF000_0504` | BAR0 offset `0x504` |
| CplD | DW0 `4a000001` | Fmt / Type / Length | `010` / `01010` / 1 | CplD，1 DW (Length 以 DW 為單位，即使只有 1 byte 有效) |
| | DW1 `01000001` | Completer ID / Status / BC | `0100` / `000` / 1 | DUT、SC、只剩 1 byte |
| | DW2 `00000d05` | Req ID / Tag / LA | `0000` / `0d` / `0x05` | `0x504[6:0]` = `0x04`，加上 First BE 開頭關掉的 1 個 byte |
| | data `5b1b0000` | | | 整個 DW 原樣回傳，Host 只取 byte 1 (`bit[15:8]`) |

- `tgt_rd_valid` 在 13154 ns 那一行拉起，這一拍 `rd_ready=0`：`rd_armed` 要下一拍才成立 (附錄 C IB-f)，所以每個 chunk 至少多 1 拍。13158 ns 握手，下一拍 (13162 ns) AR 握手。
- AR 沒有 byte 資訊：`araddr = 0x4000_0504`、`arsize=2`，SoC 端看到的是一筆完整 DW 的讀取 (spec 7.1 的整合限制)。
- R 在 13306 ns，同一拍就是 `tgt_rdata_valid` (`tgt_rdata = m_axi_rdata`，沒有多一級)。completer 收齊這個 chunk (只有 1 DW) 之後送 CplD。
- 同一段 directed 讀取的另外三筆 byte 讀取 (`0x500`、`0x508`、`0x50C`，First BE `0001`、`0100`、`1000`) 回的 CplD 都是 BC 1，LA 分別是 `0x00`、`0x0A`、`0x0F`。`0x600` 的 zero-length read (First / Last BE 都是 `0000`，Tag `10`) 也一樣發一次 `tgt_rd` 和一筆 M_AXI 讀取 (`araddr=40000600`)，回 `4a000001 / 01000001 / 00001000`：Length 1、BC 1、LA `0x00`，這是 PCIe 對 zero-length read 的規定 (Stage 1 G-19)。

#### 例 4：長讀取：chunk、AR pipeline、`IB_RD_MAX` (`pcie_axi_ib_rd_test`)

Host 的 Tag `09`：`00000080 / 000009ff / f0000104`，從 offset `0x104` 讀 128 DW (BE `1111/1111`)。

```
# dut.u_ib (每拍)
      1390ns tgt_rd_valid=1 tgt_rd_ready=0 tgt_rd_addr=00000104 rd_armed=0 rd_out=0 m_axi_arvalid=0
      1394ns tgt_rd_valid=1 tgt_rd_ready=1 tgt_rd_addr=00000104 rd_armed=1 rd_out=0 m_axi_arvalid=0
      1398ns tgt_rd_valid=1 tgt_rd_ready=1 tgt_rd_addr=00000108 rd_armed=1 rd_out=1 m_axi_arvalid=1 m_axi_araddr=40000104
      1402ns tgt_rd_valid=1 tgt_rd_ready=1 tgt_rd_addr=0000010c rd_armed=1 rd_out=2 m_axi_arvalid=1 m_axi_araddr=40000108
      ...
      1422ns tgt_rd_valid=1 tgt_rd_ready=1 tgt_rd_addr=00000120 rd_armed=1 rd_out=7 m_axi_arvalid=1 m_axi_araddr=4000011c
      1426ns tgt_rd_valid=1 tgt_rd_ready=0 tgt_rd_addr=00000124 rd_armed=1 rd_out=8 m_axi_arvalid=1 m_axi_araddr=40000120
      ...    (tgt_rd_ready=0，等 R)
      1510ns tgt_rd_valid=1 tgt_rd_ready=0 rd_out=8 m_axi_rvalid=1 m_axi_rready=1 tgt_rdata_valid=1
      1514ns tgt_rd_valid=1 tgt_rd_ready=1 tgt_rd_addr=00000124 rd_out=7 m_axi_rvalid=1 tgt_rdata_valid=1
# link_if --when tx_valid,tx_ready (三個 CplD 的 header)
      2554ns tx_sop=1 tx_data=4a00003f    2562ns tx_data=01000200    2570ns tx_data=00000904
      4002ns tx_sop=1 tx_data=4a000040    4018ns tx_data=01000104    4022ns tx_data=00000900
      4406ns tx_sop=1 tx_data=4a000001    4410ns tx_data=01000004    4418ns tx_data=00000900
```

- 1394–1422 ns 連續 8 次 `tgt_rd` 握手，AR 一拍一筆地送出 (`0x4000_0104`、`0x4000_0108`…)。`rd_out` 到 8 = `IB_RD_MAX`，1426 ns 起 `tgt_rd_ready=0`。slave 的 R 延遲是隨機的 (`r_lat` 1–40 拍)，第一個 R 在 1510 ns 回來，`rd_out` 降到 7，下一個 `tgt_rd` 立刻握手。
- Completer 的 chunk：`(0x104 >> 2) & 63 = 1`，到下一個 256B (MPS) 邊界 `0x200` 有 63 DW。第一個 chunk 的 `tgt_rd_valid` 從 1390 ns 到 2386 ns 共 63 次握手；CplD #1 `4a00003f / 01000200 / 00000904`：Length 63、BC `0x200` = 512 (= 128×4，整個請求)、LA `0x04`。第二個 chunk 等 CplD #1 送完 (2902 ns) 才開始 (2910 ns)，CplD #2 Length 64、BC `0x104` = 260 (= 512 − 252)、LA `0x00`；最後剩 1 DW：CplD #3 BC 4。這就是 Stage 1 [L3](learning_guide.md#l3-completion-拆分-mps--rcb--byte-count--lower-address) 例 1 的切法 (那裡 MPS = 128B)，只是資料從 M_AXI 來。
- R 的資料在 `tgt_rdata_valid` 那一拍就交給 completer，沒有 Tag：順序完全靠「同一個 `ARID` 的 R 依 AR 順序」。

#### 例 5：規則 IB-1：先寫後讀，讀取等 B (`pcie_axi_ib_order_test`)

這個 test 的第一組是 16 次「MWr 後立刻 MRd 同一個位址」，M_AXI slave 的 `AWREADY` 很慢 (`aw_ready_pct = 5`)、B 延遲 30–60 拍。看第三對 (Tag `0d` / `0e`，offset `0x78C`，1 DW)：

```
# link_if --when rx_valid,rx_ready
      2894ns rx_sop=1 rx_data=40000001    2898ns rx_data=00000d0f    2902ns rx_data=f000078c    2906ns rx_eop=1 rx_data=f8964e6a
      2918ns rx_sop=1 rx_data=00000001    2922ns rx_data=00000e0f    2926ns rx_eop=1 rx_data=f000078c
# dut.u_ib --change (節錄)
      2926ns tgt_wr_valid=1 tgt_wr_ready=1 tgt_rd_valid=0 tgt_rd_ready=0 wr_out=0 wr_ahead=0 rd_armed=0 m_axi_awvalid=0 m_axi_wvalid=0
      2930ns tgt_wr_valid=0 tgt_wr_ready=0 tgt_rd_valid=0 tgt_rd_ready=0 wr_out=1 wr_ahead=0 rd_armed=0 m_axi_awvalid=1 m_axi_wvalid=1 m_axi_wready=1
      2954ns tgt_rd_valid=1 tgt_rd_ready=0 wr_out=1 wr_ahead=0 rd_armed=0 m_axi_awvalid=1
      2958ns tgt_rd_valid=1 tgt_rd_ready=0 wr_out=1 wr_ahead=1 rd_armed=1 m_axi_awvalid=1
      3126ns tgt_rd_valid=1 tgt_rd_ready=0 wr_out=1 wr_ahead=1 rd_armed=1 m_axi_awvalid=1 m_axi_awready=1
      3322ns tgt_rd_valid=1 tgt_rd_ready=0 wr_out=1 wr_ahead=1 rd_armed=1 m_axi_bvalid=1
      3326ns tgt_rd_valid=1 tgt_rd_ready=1 wr_out=0 wr_ahead=0 rd_armed=1 rd_out=0
      3330ns tgt_rd_valid=0 tgt_rd_ready=1 wr_out=0 wr_ahead=0 rd_out=1 m_axi_arvalid=1 m_axi_arready=1
      3350ns rd_out=1 m_axi_rvalid=1 tgt_rdata_valid=1
# m_if 的握手
      2930ns W  wdata=f8964e6a wstrb=f      3126ns AW awaddr=4000078c      3322ns B bresp=0
      3330ns AR araddr=4000078c             3350ns R  rdata=f8964e6a rresp=0
# link_if --when tx_valid,tx_ready
      3358ns tx_sop=1 tx_data=4a000001    3362ns tx_data=01000004    3366ns tx_data=00000e0c    3370ns tx_eop=1 tx_data=f8964e6a
```

- 2926 ns：寫入的 `tgt_wr` 握手，`wr_out` 變 1。W 在 2930 ns 就握手了，但 `AWREADY` 一直不來。
- 2954 ns 那一行 `tgt_rd_valid` 拉起 (MRd 的第一個 chunk)。這一拍 `wr_out_nxt = 1`，所以下一行 `wr_ahead=1`、`rd_armed=1`：這個讀取要等 1 個 B。
- AW 在 3126 ns 才握手，B 在 3322 ns。B 那一拍 `wr_ahead` 減到 0，3326 ns `tgt_rd_ready=1`、`tgt_rd` 握手，3330 ns AR 握手，3350 ns R 回來的就是剛寫進去的 `f8964e6a`。CplD：Length 1、BC 4、LA `0x0C` (`0x78C & 0x7F`)，資料 `f8964e6a`。
- 讀取在 `tgt_*` 上等了 2954 → 3326 ns = 372 ns。如果沒有 IB-1，AR 會在 2958 ns 左右就送出，那時 AW 還卡在 bridge 的暫存級 (3126 ns 才被 slave 接受)。AXI 的讀寫 channel 之間沒有順序，slave 可能先處理讀取，回傳舊值，違反 PCIe 的「MRd 不越過 MWr」。注意 `wr_out` 是在 `tgt_wr` 握手時就加 1，不是在 AW 送出時；這正是為了涵蓋這種「寫入已經從 TL 交出來、但 AW 還沒被接受」的情況 (spec 7.3 的計數點)。
- 反方向：第二組 (Verilator 12734 ns 之後) Host 送 256 DW 的 MRd，接著連續送 MWr。12766 ns 起讀取的 `tgt_rd` 握手、`rd_out` 到 8；Tag `2a` 的寫入在 12850 ns 握手 (`tgt_wr_ready` 和 `rd_out` 無關)，12854 ns M_AXI 的 AW 和還沒回來的 8 筆讀取同時在進行。寫入沒有被讀取擋住 (O-12)。

### 在波形上觀察

1. 每個 `tgt_wr` / `tgt_rd` 握手都是一個 DW，`wr_addr` / `rd_addr` 是 BAR0 的 offset，每次加 4。M_AXI 的 `awaddr` / `araddr` = `0x4000_0000 | offset`。
2. M_AXI 的每筆交易都是 `awlen/arlen = 0`、`awsize/arsize = 2`、`awburst/arburst = 1`、`awid/arid = 0`、`wlast = 1`、`awcache/arcache = 0`、`awprot/arprot = 2`。
3. `wstrb` 永遠等於對應 `tgt_wr` 的 `wr_be`；`wr_be = 0` 的 `tgt_wr` 沒有對應的 AW。
4. `awvalid` 和 `wvalid` 在同一拍拉起，各自等自己的 `ready`；B 一定在兩者都握手之後。`bready` 恆為 1。
5. `wr_out` 永遠不超過 1 (`IB_WR_MAX`)；`wr_out = 1` 的期間 `tgt_wr_ready = 0` (除非那筆寫入會被丟棄)。
6. `rd_out` 最大 8；每個 chunk 的 `tgt_rd_valid` 上升那一拍 `tgt_rd_ready = 0`。
7. `tgt_rdata_valid` 和 `m_axi_rvalid && m_axi_rready` 同一拍 (`IB_EN = 1` 時)；`m_axi_rready` 只有在佇列頭是 `SYN` 時才會是 0 ([A6](#a6-錯誤回報-decerr--slverr-int_status-irq))。
8. 讀取 chunk 開始時若 `wr_ahead ≠ 0`，`tgt_rd_ready` 會保持 0，直到 `wr_ahead` 個 B 回來。
9. Completer 的 CplD 在一個 chunk 的資料全部回來之後才送；chunk 在 256B 邊界切，第一個 CplD 的 BC 是整個 MRd 的 byte 數。

### 對應 RTL

- `rtl/pcie_tl_rx.sv:352-355`：RX parser 在 `S_MWR` 對每個 DW 拉 `tgt_wr_valid`，`tgt_wr_ready=0` 就停住 (`f_pop` 跟著停)；`:367-373` `tgt_wr_addr` 每個 DW 加 4，`tgt_wr_be` 第一個用 First BE、最後一個用 Last BE、中間 `1111`。
- `rtl/pcie_tl_completer.sv:116`：`tgt_rd_valid` 在 `C_FETCH` 且還沒發滿 `chunk` 時成立；`:132` `tgt_rd_addr = cur_addr + 4×issue_cnt`；`:218-223` `chunk = min(remain, to_bound)` (`:91-92` 算到 MPS 邊界的 DW 數)；`:235-238` CplD 的 Byte Count 與 Lower Address。
- `rtl/axi/pcie_axi_ib.sv:118`：`wr_drop = (be == 0) || !ib_en`；`:123-124` `tgt_wr_ready` 只看 `wr_out < IB_WR_MAX` 和 AW/W 暫存，不看讀取；`:129-130` `b_fire`、`wr_out_nxt`。
- `rtl/axi/pcie_axi_ib.sv:144-151`：寫入接受時鎖存 `awaddr = {IB_BASE 高位, offset 低位} & ~3`、`awprot` / `awcache` (`IB_AXI_ATTR`)、`wdata`、`wstrb = tgt_wr_be`；`:167-176` 固定的 `awid=0`、`awlen=0`、`awsize=2`、INCR、`wlast=1`、`bready=1`。
- `rtl/axi/pcie_axi_ib.sv:194-196`：`rd_rise` 與 `tgt_rd_ready = rd_armed && wr_ahead == 0 && rd_out < IB_RD_MAX && AR 暫存可用`；`:237-240` `rd_armed`、`wr_ahead` 的快照與每個 B 遞減 (規則 IB-1)。
- `rtl/axi/pcie_axi_ib.sv:202`：讀取位址轉換；`:207-209` `tgt_rdata_valid` 只由回傳來源佇列的頭產生，`rresp` 錯誤或 `SYN` 時用 `IB_ERR_RDATA`；`:245-257` 推入佇列並發 AR；`:259` `m_axi_rready` (flop)；`:263-269` 固定的 AR 欄位。
- `rtl/axi/pcie_tl_axi_top.sv:617-622`：`u_ib` 的例化 (`BAR0_SIZE_LOG2`、`IB_RD_MAX`、`IB_WR_MAX` 由頂層參數傳入)。

### 練習

**練習 1**：`ib_wr` 一開始對 `0x200`–`0x23C` 送 16 筆 1 DW 寫入，First BE 依序是 `0000`、`0001`… `1111`。預測 M_AXI 上會有幾筆寫入、各自的 `awaddr` 和 `wstrb`，再在你的波形上驗證。被丟棄的那一筆在 "7 Inbound: TL target (BAR0) side" 上要怎麼認出來？
<details><summary>答案</summary>

方法：每個 BE ≠ 0 的 DW 一筆單拍寫入，`awaddr = 0x4000_0000 | offset`、`wstrb = BE`；BE = 0 的被丟棄。
15 筆：`0x4000_0204` `wstrb=1`、`0x4000_0208` `2`… `0x4000_023C` `f`。`0x200` 那一筆 (BE `0000`) 的 `tgt_wr` 照樣握手，而且 `wr_ready` 在那一拍是 1、`wr_out` 不變、M_AXI 上沒有對應的 AW (Verilator：1382 ns)。不連續的 BE (例如 `0101`、`1010`) 照樣原封不動變成 `WSTRB`：AXI 允許 strobe 不連續。位址和 BE 由 sequence 固定，VCS 上相同；`wdata` 是隨機的。
</details>

**練習 2**：在你的 `ib_wr` 波形上找一個 Length 3 以上的 MWr (例如 Verilator 的 Tag `1a`：offset `0xFA4`、Length 3、BE `1111/0111`)。預測它會變成哪幾筆 M_AXI 寫入，量出相鄰兩個 `tgt_wr` 握手的間隔，並說明這個間隔由什麼決定。
<details><summary>答案</summary>

方法：每個 DW 一筆寫入，中間 DW `wstrb=f`，最後一個 DW 用 Last BE；`IB_WR_MAX = 1`，所以下一個 `tgt_wr` 要等上一筆的 B。
Verilator：`0x4000_0FA4` `f`、`0x4000_0FA8` `f`、`0x4000_0FAC` `7`。`tgt_wr` 在 3274、3294、3442 ns。第一筆 AW / W 都在 3282 ns 握手、B 在 3290 ns，所以只隔 20 ns；第二筆 W 在 3298 ns 但 AW 等到 3426 ns、B 在 3438 ns，所以隔了 148 ns。間隔 = 這一筆的 AW / W 被 slave 接受 + slave 的 B 延遲 + 1 拍，主要由 slave 的 `AWREADY` 決定 (這個 test 只有 10% 的拍給 `AWREADY`)。VCS 上的長度、位址和時間都不同，方法相同。
</details>

**練習 3**：`ib_rd` 的第三筆 directed 讀取是 offset `0x3C0`、100 DW、BE `1111/1111`。不看波形，預測 DUT 會回幾個 CplD，各自的 Length、Byte Count、Lower Address，以及 M_AXI 上一共有幾筆讀取。
<details><summary>答案</summary>

方法：MPS = 256B = 64 DW。第一個 chunk = 64 − ((addr >> 2) & 63)，之後每個 64 DW，最後剩下的一個；BC 從 400 開始依序減去有效 byte 數；LA 第一個是 `addr[6:0]`，之後是 `0x00`。
`(0x3C0 >> 2) & 63 = 0xF0 & 63 = 48`，第一個 chunk = 16 DW (到 `0x400`)，接著 64 DW (到 `0x500`)，剩 20 DW。CplD：Length 16、BC 400、LA `0x40`；Length 64、BC 336、LA `0x00`；Length 20、BC 80、LA `0x00`。M_AXI 讀取 100 筆 (`0x4000_03C0`…`0x4000_054C`)。Verilator log：`bc=400 la=40 len=16`、`bc=336 la=00 len=64`、`bc=80 la=00 len=20` (Tag `0b`)。這筆讀取由 sequence 固定，VCS 上相同。
</details>

**練習 4**：`ib_rd` 裡 offset `0x604` 的讀取是 Length 2、First BE `1000`、Last BE `0001`。預測 DUT 回的 CplD (三個 header DW)、M_AXI 上有幾筆讀取，以及 Host 實際用到哪幾個 byte。
<details><summary>答案</summary>

方法：總 byte 數 = 2×4 − 3 (First BE 開頭關掉 3 個) − 3 (Last BE 結尾關掉 3 個) = 2；LA = `{0x604[6:2], 3}` = `0x07`；兩個 DW 不跨 256B 邊界，一個 CplD；`tgt_rd` 沒有 BE，兩個 DW 都讀。
CplD：`4a000002` (Length 2) / `01000002` (Completer ID `0100`、SC、BC 2) / `00001107` (Requester ID `0000`、Tag `11`、LA `0x07`)，後面兩個資料 DW。M_AXI 讀 2 筆：`0x4000_0604`、`0x4000_0608`，都是整個 DW。Host 只用 `0x607` (第一個 DW 的 `bit[31:24]`) 和 `0x608` (第二個 DW 的 `bit[7:0]`)。Verilator：AR 在 13914、13918 ns，CplD 在 14038–14062 ns，header 和預測相同 (Tag `11` 由 sequence 的順序決定，VCS 上相同)。
</details>

**練習 5**：在你的 `ib_order` 波形上找一對「MWr 後立刻 MRd 同一個位址」，量出從 MRd 的 `tgt_rd_valid` 上升到 `tgt_rd` 握手的時間，證明它就是在等那筆寫入的 B。接著思考：第二組 (長 MRd 和連續 MWr 混在一起) 裡，有沒有 chunk 開始時 `wr_ahead ≠ 0`、但那筆寫入其實在 link 上比 MRd **晚**到的情況？這樣等是必要的嗎？
<details><summary>答案</summary>

方法：在 "7 Inbound: TL target (BAR0) side" 找 `rd_valid` 的上升緣，看下一拍的 `wr_ahead`；在 "8 M_AXI write" 找對應的 B；B 握手的下一拍 `wr_ahead` 變 0，同一拍 `rd_ready` 變 1 (`tgt_rd_ready` 是組合邏輯)。第二組用 `wr_ahead` 不為 0 的 chunk，回頭在 log 比對那筆寫入的 MWr 和這個 MRd 在 link 上的先後。
第一部分 (Verilator，例 5)：`tgt_rd_valid` 2954 ns 那一行上升，`wr_ahead=1`；B 在 3322 ns；3326 ns 握手，等了 372 ns。
第二部分：有。Verilator 30114 ns 那一行，Tag `33` (offset `0xAEC`、256 DW，link 上 13354 ns) 的第二個 chunk (`0xB00`) 的 `tgt_rd_valid` 上升，下一行 (30118 ns) `wr_ahead=1`，那筆寫入是 offset `0x238` 的 DW (30102 ns 握手)，屬於 Tag `35` 的 MWr，在 link 上 13438 ns 才到，比這個 MRd 晚。PCIe 允許較晚的 MWr 越過較早的 MRd，讀到新值或舊值都合法 (spec 7.4 最後一段，scoreboard 兩種都接受)，所以這次等待不是必要的，只是保守。bridge 只在 chunk 出現的那一拍拍快照，分不出那時已經被接受的寫入在 link 上是比 MRd 早還是晚；多等幾個 B 只影響延遲，不會造成錯誤，而且一定會結束。VCS 上的位址和時間不同，用同樣方法找。
</details>

---

## A5. Ordering 與 flush read

**目標**:
- 分清楚 [Posted](learning_guide.md#g-posted) ([MWr](learning_guide.md#g-mwr)) 和 [Non-Posted](learning_guide.md#g-non-posted) ([MRd](learning_guide.md#g-mrd)) 在 [ordering](learning_guide.md#g-ordering) 上的差別，記住 PCIe 的幾條基本規則：MRd 不可以越過同方向較早的 MWr、MWr 必須能越過被擋住的 MRd。
- 能從波形證明 [early B](#g-early-b) 是安全的：B 比 MWr 上 link 早，但 B 之後的讀取在 link 上一定排在 MWr 後面，讀回來的一定是新資料。
- 了解軟體需要「確定寫到了」時的標準作法 ([flush read](#g-flush-read))，以及它的適用範圍。
- 在 [TL](learning_guide.md#g-tl) 的仲裁訊號上看到 Stage 1 [L5](learning_guide.md#l5-flow-control-credits) 講的 ordering：`p_pending=1` 時 `sel_np` 不會成立。

**跑法**:
```tcsh
cd sim
make -f Makefile.axi comp WAVES=1 COV=0
# 例 1：一筆單拍寫入，接著讀回
make -f Makefile.axi run   TEST=pcie_axi_smoke_test SEED=1 VERB=UVM_MEDIUM
make -f Makefile.axi verdi TEST=pcie_axi_smoke_test SEED=1
# 例 2、3：AX-15，48 組「寫入、等到 B → 再等 0/1/2/5/10/40 拍 → 讀同一個位址」，最後再把 link TX 擋住寫一筆
make -f Makefile.axi run   TEST=pcie_axi_wr_then_rd_test SEED=1 VERB=UVM_MEDIUM
make -f Makefile.axi verdi TEST=pcie_axi_wr_then_rd_test SEED=1
# 例 4：AX-53，credit 很少、讀寫混合 (參考用，全部隨機)
make -f Makefile.axi run   TEST=pcie_axi_fc_stress_test SEED=1 VERB=UVM_MEDIUM
# 每個 TLP 一行摘要，DUT -> RC 的 MWR / MRD 順序就是 link 上的順序
grep LINK_MON pcie_axi_wr_then_rd_test_1.log | grep -E "MWR|MRD|CPLD" | head -20
```

**先開哪些 Verdi 群組**:
- "1 S_AXI write: AW / W / B" 和 "6 S_AXI read: AR / R"：`bvalid/bready/bid` 和 `arvalid/arready/arid/araddr`，看 B 和下一個 [AR](#g-axi-channels) 的先後；`rvalid/rready/rdata/rresp/rlast` 看讀回的資料。
- "2 req + wd (bridge -> TL requester)"：`req_valid/req_ready/req_wr/req_addr/req_len`，`req_wr=1` 是 MWr、`req_wr=0` 是 MRd；`p_pending`、`p_valid`。
- "3 Link TX (DUT -> RC)"：`tx_sop/tx_data`，以及 `u_tl.u_tx.sel_np`。
- "4 Link RX (RC -> DUT)"：[Host](learning_guide.md#g-rc) 回的 [CplD](learning_guide.md#g-cpl)。
- "5 cpl / cto (TL requester -> bridge)"：`cpl_valid/cpl_data/cpl_last`。
- 建議手動加入 `tb_axi_top/dut/u_tl/u_tx` 的 `state sel_p p_ok np_valid np_ok` (state：0 T_IDLE、1 T_HDR、2 T_DATA)，以及 `tb_axi_top/link_if` 的 `fc_ph_limit fc_ph_cons fc_nph_limit fc_nph_cons` (pcie_axi.rc 沒有 [credit](learning_guide.md#g-credit) 的群組，要自己加)。

### 背景

**Posted 與 Non-Posted** (Stage 1 [L2](learning_guide.md#l2-completer-rc-讀寫-bar0-mwr--mrd--cpld)、[L4](learning_guide.md#l4-requester-應用端發出-mwr--mrd-與-tag-管理))：MWr 是 Posted，送出去就結束，沒有 Completion；MRd 是 Non-Posted，一定要等 CplD (或 Cpl 帶錯誤狀態) 回來。所以發送端永遠不知道 MWr 什麼時候「到了」，只知道 MRd 的資料什麼時候回來。

**PCIe 的 ordering 規則** (同一個方向、同一個 Traffic Class、沒有設 Relaxed Ordering / ID-Based Ordering 時；這個 bridge 送出的 [TLP](learning_guide.md#g-tlp) 都是 TC0、Attr = 0)：

| 後到的 TLP | 先到的 TLP | 可以越過嗎 | 為什麼 |
|---|---|---|---|
| MWr (Posted) | MWr (Posted) | 不可以 | 寫入的順序就是資料的順序 |
| MRd (Non-Posted) | MWr (Posted) | 不可以 | 讀取要看到之前所有的寫入 (本課的重點) |
| CplD / Cpl | MWr (Posted) | 不可以 | 收到 CplD 的一方要看得到資料之前的寫入 |
| MWr (Posted) | MRd (Non-Posted) | 必須能越過 | 避免 deadlock：NP 被擋住 (例如等 credit、等 Completion) 時，Posted 不可以跟著被擋 |

這幾條合起來就是 PCIe 的 Producer / Consumer 模型：生產者先寫資料、再寫旗標，消費者讀到旗標之後再讀資料，一定看到新資料。

**[AXI](#g-axi4) 的 ordering**：AXI 的讀和寫是獨立的 channel，彼此之間沒有任何順序保證，即使是同一個 ID。[master](#g-s-axi-m-axi) 如果需要「讀到剛剛寫的值」，必須先等到該寫入的 B，再送 AR (spec 8 的 O-4：B 之前送出的 AR 可能讀到新值也可能讀到舊值)。所以 B 的意義就是「之後的讀取一定看得到這筆寫入」。

**Early B 為什麼安全** (spec 5.5、8 的 O-2、O-3)：
1. B 在該 [burst](#g-burst) 所有 MWr 的 [header](learning_guide.md#g-header) 都在 TL 的 P 佇列裡 (或已送出) 之後才產生 ([A2](#a2-outbound-寫入-aww---mwr-wstrb-切段-mps-early-b))。
2. master 收到 B 才送 AR，所以這個讀取產生的 MRd 在 [`req_*`](#g-tl-if) 上的[握手](#g-handshake)一定比所有 MWr 晚。
3. TL 的 TX 仲裁：只要 P 佇列裡有 header (`p_pending=1`)，就不送任何 NP (`pcie_tl_tx.sv:149-150`)。所以 MRd 在 link 上一定排在這些 MWr 後面。
4. Link 和 Host 端都遵守「MRd 不可越過 MWr」，Host 先處理寫入，讀取的 CplD 帶回來的就是新資料。

這個論證不依賴 bridge 的仲裁方式 (`ob_arb` 讀寫交替)，只依賴「B 在 header 握手之後」。

**Flush read**：軟體需要確定寫入真的到了 Host (例如要通知 Host 去讀這塊資料) 時，PCIe 的慣用作法是寫完之後對同一個目標做一次讀取，等讀取的資料回來。因為 MRd 不會越過前面的 MWr，讀取完成就代表前面的寫入都已經被目的地處理。Host 端的驅動程式寫 [Endpoint](learning_guide.md#g-ep) 的暫存器之後讀一次同一個裝置，也是同一個道理 (方向相反)。適用範圍和限制 (spec 5.5)：
- 讀取必須經過同一個 bridge、送到同一個目標。如果軟體收到 B 之後改用別的路徑 (GPIO、另一條匯流排上的 doorbell) 通知 Host，Host 可能在 MWr 到達之前就去讀，看到舊值。正確順序是：寫 → 等 B → 經過 bridge 讀同一塊記憶體、等 R → 再用別的路徑通知。
- B 之後如果 [link down](learning_guide.md#g-link-up)，TL 會清掉佇列中的 MWr，資料遺失而 AXI 端不知道，唯一的線索是 [`INT_STATUS.LINK_DOWN`](#g-int-status-irq)。

**這個 TL 的實作 (比規格嚴格)**：Stage 1 [L5](learning_guide.md#l5-flow-control-credits) 講過，TL 的 TX 只要 `p_pending=1` 就不送 NP，即使那筆 NP 比 P 早進佇列，即使 P 是因為 payload 還沒齊或 credit 不夠才不能送 (架構書 6.4、[G-08](#g-doc-ids))。「P 越過較早的 NP」是規格允許 (而且要求做得到) 的，所以結果合法，代價是 MRd 可能等很久 (例 4)。Completion 則用 `cpl_p_ahead` 只等它出現之前已排入的 P (L5)。Bridge 內部，`ob_arb` 一次只提出一筆請求並保持到握手，讀寫交替 (`pcie_axi_ob_arb.sv:79-80`)。

### 真實例子

以下時間、資料都來自 Verilator 跑 seed 1 的結果 (`clk` 週期 4 ns，列表的讀法見[怎麼使用](#怎麼使用)的「怎麼讀課文的列表」)。

**關於 VCS 上的數值**：時間、資料、`tx_ready` 的空拍會不同。`smoke` 的位址和長度固定，TLP 結構會完全相同；`wr_then_rd` 的位址固定 (`0x8000_A000 + 0x40 × (it % 6)`)，但每組的長度是 1..16 隨機的；`fc_stress` 全部是隨機的，只能用來找同類型的事件。在 Verdi 裡不要找時間，改找事件：先找 `bvalid && bready`，往後找下一個 `arvalid && arready` (同一個位址)，再往後找 `req_valid && req_ready && req_wr=0` 和 link 上 `tx_sop` 且 `tx_data[31:24]=00` (3DW MRd) 的那一拍，最後比對它前面最近的 MWr (`tx_data[31:24]=40`) 的 `tx_eop`。

#### 例 1：一筆寫入、一筆讀回 (`pcie_axi_smoke_test`)

```
# s_if
      1330ns AW  awid=0003 awaddr=80000100 awlen=00 awsize=2
      1354ns W   wdata=3fbac94a wstrb=f wlast=1
      1374ns B   bid=0003 bresp=0
      1382ns AR  arid=0004 araddr=80000100 arlen=00 arsize=2
      1550ns R   rid=0004 rdata=3fbac94a rresp=0 rlast=1
# req_if --when req_valid,req_ready / wd
      1362ns req_wr=1 req_addr=0000000010000100 req_len=001 req_first_be=f req_last_be=0
      1366ns wd_data=3fbac94a wd_last=1
      1394ns req_wr=0 req_addr=0000000010000100 req_len=001 req_first_be=f req_last_be=0 req_tag=00
# link_if --when tx_valid,tx_ready
      1374ns tx_sop=1 tx_eop=0 tx_data=40000001
      1378ns tx_sop=0 tx_eop=0 tx_data=0100000f
      1382ns tx_sop=0 tx_eop=0 tx_data=10000100
      1386ns tx_sop=0 tx_eop=1 tx_data=3fbac94a
      1402ns tx_sop=1 tx_eop=0 tx_data=00000001
      1406ns tx_sop=0 tx_eop=0 tx_data=0100000f
      1410ns tx_sop=0 tx_eop=1 tx_data=10000100
# link_if --when rx_valid,rx_ready
      1490ns rx_sop=1 rx_eop=0 rx_data=4a000001
      1506ns rx_sop=0 rx_eop=0 rx_data=00000004
      1510ns rx_sop=0 rx_eop=0 rx_data=01000000
      1514ns rx_sop=0 rx_eop=1 rx_data=3fbac94a
# req_if --when cpl_valid,cpl_ready
      1534ns cpl_tag=00 cpl_data=3fbac94a cpl_last=1
```

| TLP | DW | 欄位 | 值 | 意義 |
|---|---|---|---|---|
| MWr | DW0 `40000001` | [Fmt/Type](learning_guide.md#g-fmt-type) / [Length](learning_guide.md#g-length) | `010`/`00000` / 1 | 3DW MWr，1 [DW](learning_guide.md#g-dw) |
| | DW1 `0100000f` | Req ID / [Tag](learning_guide.md#g-tag) / [Last BE](learning_guide.md#g-be) / First BE | `0100` / `00` / `0000` / `1111` | Length 1，Last BE 為 0 |
| | DW2 `10000100` | Address | `0x1000_0100` | 視窗 0：`0x8000_0100 → 0x0_1000_0100` |
| MRd | DW0 `00000001` | Fmt/Type / Length | `000`/`00000` / 1 | 3DW MRd，不帶資料 |
| | DW1 `0100000f` | Req ID / Tag / BE | `0100` / `00` / `0000`/`1111` | 讀取的 Tag 由 TL 配置，這次是 0 |
| | DW2 `10000100` | Address | `0x1000_0100` | 同一個位址 |
| CplD | DW0 `4a000001` | Fmt/Type / Length | `010`/`01010` / 1 | CplD |
| | DW1 `00000004` | [Completer ID](learning_guide.md#g-bdf) / Status / BC | `0000` / [SC](learning_guide.md#g-cpl-status) / 4 | TB 的 Host 模型用 ID `0000` |
| | DW2 `01000000` | Req ID / Tag / LA | `0100` / `00` / `00` | 配對到 DUT 的 tag 0 |
| | data | | `3fbac94a` | = 剛才寫的值 |

順序：`wd_last` 1366 → B 1374 (同一個 edge MWr 的 DW0 被 link 收下，MWr 的 [eop](learning_guide.md#g-sop-eop) 在 1386) → AR 1382 → MRd 在 `req` 上 1394 握手 → MRd 在 link 上 1402–1410，排在 MWr (eop 1386) 之後 → CplD 回來 → R 1550 讀到 `3fbac94a`。這個例子 TX 很閒，MWr 幾乎一到就送，看不出 early B 的提早量；例 2、3 讓 link 變慢。

#### 例 2：B 比 MWr 送完還早，MRd 在 TL 裡等 (`pcie_axi_wr_then_rd_test`，第 0 組)

這個 test 刻意讓 link 很慢：`tx_ready` 只有 25% 的機率為 1，PH 只有 2、PD 只有 16 (`pcie_axi_tests.sv:198-209`)。第 0 組：寫 8 拍到 `0x8000_A000` (`awid=0`)，收到 B 之後 0 拍就讀同一個位址 (`arid=4`)。

```
      1666ns AW  awid=0000 awaddr=8000a000 awlen=07
      1694ns..1722ns W 8 拍 (262623ac ... 5b791798)
      1730ns req MWr  req_addr=000000001000a000 req_len=008
      1734ns..1762ns wd 8 拍
      1766ns u_tx: state=0 sel_p=1 p_valid=1          <- TX 選中 MWr
      1770ns tx_valid=1 (tx_ready=0)
      1770ns B   bid=0000 bresp=0
      1778ns AR  arid=0004 araddr=8000a000 arlen=07
      1778ns tx_sop  tx_data=40000008                  <- MWr DW0 被 link 收下
      1790ns req MRd  req_wr=0 req_addr=000000001000a000 req_len=008 req_tag=00
      1794ns u_tx: state=1 np_valid=1                  <- MRd 在 NP 佇列，TX 還在送 MWr
      1970ns tx_eop  tx_data=5b791798                  <- MWr 送完
      1974ns u_tx: state=0 sel_np=1                    <- 這時才選 MRd
      1994ns tx_sop  tx_data=00000008 / 010000ff / 1000a000 (eop 2026ns)
      2106ns..2178ns rx CplD 4a000008 / 00000020 / 01000000 / 262623ac ...
      2214ns..2242ns R 8 拍，rdata = 262623ac ... 5b791798，rresp=0，2242ns rlast=1
```

- B (1770) 的時候，MWr 才剛被 TX 選中，DW0 都還沒被 link 收下；MWr 在 link 上要到 1970 ns 才送完 (3 + 8 = 11 DW，`tx_ready` 25%)。
- MRd 在 1790 ns 進入 TL，`np_valid=1` 一直等到 TX 送完 MWr 才被選 (1974 ns)。這裡 MWr 的 header 已經被 TX 取走 (`p_pending` 在 1770 ns 就是 0)，MRd 等的是 TX 本身 (TX 一次只送一個 TLP)。link 上的順序是 MWr (1778–1970) → MRd (1994–2026)。
- CplD 的 [Byte Count](learning_guide.md#g-byte-count) `0x20` = 32 bytes，[Lower Address](learning_guide.md#g-lower-address) `00`，payload 第一個 DW `262623ac` = 第 0 拍的 `wdata`。R 的 8 拍和 W 的 8 拍完全相同。

對照第 5 組 (等 40 拍才讀，`awaddr=8000a140`、9 拍)：`wd_last` 4962 ns，TX 在 4966 ns 選中 MWr，B 4970 ns，這時 `tx_ready=0`，MWr 的 DW0 到 5002 ns 才被收下，eop 5110 ns；AR 在 5138 ns，比 MWr 送完還晚，MRd 在 link 上 5158–5178 ns。B 一樣比 MWr 上 link 早 (早 32 ns 連第一個 DW 都還沒送)，但因為等了 40 拍，AR 到的時候 MWr 已經離開 TL。兩種情況讀回來的都是新資料。

#### 例 3：link TX 被擋住時寫入，B 照樣回來 (`pcie_axi_wr_then_rd_test` 最後一段)

48 組做完後，sequence 呼叫 `hold_tx(1)`：TB 的 link driver (`pcie_adv_link_driver`，定義在 `tb/uvm/env/pcie_adv_coverage.sv:62`) 在兩個 TLP 之間開始讓 `tx_ready` 一直為 0 (`:106-108`)，然後寫 16 拍到 `0x8000_A400` (`awid=9`)，等 B，確認 link 上還沒有這個 MWr，再 `hold_tx(0)` (`pcie_axi_dir_vseqs.sv:710-728`)。

```
      32714ns..32950ns tx_ready=0 (held)
      32730ns AW  awid=0009 awaddr=8000a400 awlen=0f
      32870ns req MWr  req_addr=000000001000a400 req_len=010
      32874ns p_pending=1 p_valid=0
      32934ns wd_last
      32938ns u_tx: sel_p=1 p_valid=1
      32942ns tx_valid=1 tx_ready=0
      32942ns B   bid=0009 bresp=0                    <- MWr 一個 DW 都還沒送出
      32954ns tx_sop  tx_data=40000010 (hold 放開，tx_ready=1)
      33270ns tx_eop  tx_data=42b8e779
```

如果 bridge 等 MWr 上了 link 才回 B，這個 test 會卡住：sequence 要先拿到 B 才放開 `tx_ready`，而 MWr 要 `tx_ready` 才能上 link，最後由 watchdog (`+TIMEOUT_US`，預設 5000 us) 報 UVM_FATAL。這一段就是在檢查 D-11(a) 的 early B。

#### 例 4：req 的順序和 link 的順序 (`pcie_axi_fc_stress_test`)

`fc_stress` 讀寫同時進行，PH 只有 4、NPH 只有 2、`tx_ready` 20%。1886–1974 ns 之間 bridge 交替送出讀寫 (`req_if --when req_valid,req_ready`)，下表把它和 link 上的順序對照 (`R` = MRd，`W` = MWr；寫入那幾行 `req_if.req_tag` 的值沒有意義，TLP 上的 Tag 是 0)：

| `req` 握手 | 請求 | link 上 `tx_sop` / `tx_eop` | DW0 / DW1 |
|---|---|---|---|
| 1886 ns | R0：`0x4000_1A9C`、58 DW、tag 0 | 1902 / 1970 ns | `0000003a` / `010000fc` |
| 1894 ns | R1：`0x1_2000_0F48`、46 DW、tag 1 | 2438 / 2606 ns | `2000002e` / `010001ff` |
| 1906 ns | W：`0x4000_3BA0`、3 DW | 1994 / 2074 ns | `40000003` / `0100007f` |
| 1926 ns | R2：`0x1_2000_2AE8`、61 DW、tag 2 | 2746 / 2818 ns | `2000003d` / `010002ff` |
| 1934 ns | W：`0x4000_0F48`、1 DW | 2122 / 2170 ns | `40000001` / `01000009` |
| 1954 ns | W：`0x4000_0F4C`、1 DW | 2178 / 2194 ns | `40000001` / `01000002` |
| 1974 ns | W：`0x4000_0F50`、1 DW | 2206 / 2326 ns | `40000001` / `0100000f` |

(R3、R4 在 1946、1966 ns 握手，它們的 MRd 分別在 3042 ns 和 19182 ns 才送完；2334 ns 有一個 DUT 自己的 CplD 插進來，它回應的是 RC 讀 [BAR0](learning_guide.md#g-bar) 的請求。)

- **規則有遵守**：R2 在 W `0x3BA0` 之後握手，link 上也在它之後 (2746 > 2074)。所有「比某個 W 晚進 TL 的 R」在 link 上都排在那個 W 後面。
- **P 越過 NP**：R1 比 W `0x3BA0`、`0xF48`、`0xF4C`、`0xF50` 都早進 TL，卻在它們全部送完之後才送 (2438 ns)。這是規格允許的，也正是 TL「`p_pending=1` 就不送 NP」的結果 (只要有 W 在 P 佇列，R1 就不會被選)。最後一個 W 在 2202 ns 離開 P 佇列 (`p_pending` 變 0) 之後，R1 還要等 TX 把這個 W 送完 (2326 ns)，再讓 2330 ns 被選中的 CplD 先走 (Completion 在仲裁裡排第一，`pcie_tl_tx.sv:147-148`)，2430 ns 才 `sel_np=1`。
- **MRd 等 credit 不足的 MWr**：4358–4470 ns 這 29 拍，TX 閒著 (`state=0`)，NP 佇列頭是 R4 (`np_valid=1`，NPH 還有餘額 `np_ok=1`，`fc_nph_limit=06`、`fc_nph_cons=04`)，但 P 佇列裡的 MWr 沒有 PH credit (`fc_ph_limit=0f`、`fc_ph_cons=0f`，`p_ok=0`)，所以 `sel_p=0`、`sel_np=0`。4474 ns `fc_ph_limit` 變 `10`，同一拍 `p_ok=1`、`sel_p=1` 選中那個 MWr (`fc_ph_cons` 在 4478 ns 那一行變 `10`，它在 4494 ns `tx_sop`)。規格沒有要求 R4 先走，所以這仍然合法，只是比規格保守。

#### 這兩個 test 檢查什麼

- `pcie_axi_smoke_test` (`pcie_axi_vseqs.sv:623-641`)：`axi_write` 會等到 B 才返回，接著 `axi_read` 同一個位址，檢查 `RDATA == WDATA`；最後 `check_wr_in_host` 檢查 Host 記憶體、`check_rd_vs_host` 檢查讀取和 Host 記憶體一致。
- `pcie_axi_wr_then_rd_test` (`pcie_axi_dir_vseqs.sv:681-730`)：48 組，每組寫 1..16 拍、等 `{0,1,2,5,10,40}` 拍、讀同一個位址，檢查 B 是 [`OKAY`](#g-resp)，並逐拍比較讀回的資料 (只比較 [WSTRB](#g-wstrb) 有寫的 byte)，錯誤訊息標籤是 `AXI_O3`。最後一段用 `hold_tx` 檢查「B 回來時 `ob_sb.mwr_log` 裡還沒有這個 MWr」，放開之後「剛好多 1 個 MWr」，再檢查 Host 記憶體。
- 另外每個 test 都有 [outbound](#g-outbound-inbound) scoreboard 比對每個 MWr / MRd 和 AXI 交易 (log 結尾的 `outbound scoreboard` 摘要)。

### 在波形上觀察

1. 每一組讀寫，`bvalid && bready` 一定在同一個位址的 `arvalid && arready` 之前 (sequence 等 B 才送 AR)。
2. MWr 的 `req` 握手 < `wd_last` < B 握手 < AR 握手 < MRd 的 `req` 握手，這個順序在所有組都成立；B 和 MWr 的 `tx_eop` 之間沒有固定順序 (第 0 組 B 在前，第 5 組 B 也在 MWr 的第一個 DW 之前)。
3. link 上，同一組的 MRd (`tx_data[31:24]=00`) 一定在 MWr (`40`) 的 `tx_eop` 之後才 `tx_sop`。
4. `u_tl.u_tx`：`p_pending=1` 的任何一拍 `sel_np` 都是 0。`np_valid=1` 而 `sel_np=0` 的拍，原因一定是 TX 正在送東西 (`state != 0`)、P 佇列有東西 (`p_pending=1`)、Completion 優先、NPH credit 不夠 (`np_ok=0`，`pcie_tl_tx.sv:124`)，或 link down。
5. CplD 的 payload 第一個 DW 等於 W 第 0 拍的 `wdata`，R 的每一拍等於 W 的對應拍。
6. `hold_tx` 那一段：`tx_ready` 長時間為 0，`tx_valid` 在 B 的同一拍已經是 1，B 先完成，`tx_sop` 被收下在 B 之後。

### 對應 RTL

- `rtl/axi/pcie_axi_ob_wr.sv:448`：`b_push = ws_done && seg_head.eob`，B 只在最後一段交給 TL (header 握手且 `wd_last` 握手) 之後產生，這是 O-3 論證的起點。
- `rtl/axi/pcie_axi_ob_arb.sv:79-80`：讀寫同時等待時交替 (上一個送的是寫，就先送讀)；`:132-140`：`A_HDR_R` 保持 MRd header 到 `req_ready`。
- `rtl/pcie_tl_requester.sv:211-212`：`p_pending` (P header 佇列不空) 與 `p_valid` (payload 到齊)。
- `rtl/pcie_tl_tx.sv:142-155`：TX 仲裁。`:147-148` Completion 只等 `cpl_p_ahead` 個較早的 P；`:149-150` `p_pending` 時只能選 P (`sel_p = p_valid && p_ok`)，NP 不會被選；`:151-152` 沒有任何 P 排隊時才選 NP。
- `tb/axi/uvm/seq/pcie_axi_dir_vseqs.sv:693-709`：48 組讀寫與資料比對；`:710-728`：`hold_tx` 的 early B 檢查。

### 練習

**練習 1**：在 `pcie_axi_smoke_test` 的波形上，依時間順序排出這些事件：W 的 `wlast` 握手、`wd_last`、B 握手、MWr 的 `tx_sop`、MWr 的 `tx_eop`、AR 握手、MRd 的 `req` 握手、MRd 的 `tx_sop`、CplD 的 `rx_eop`、R 握手。並寫出 MRd 三個 header DW 的值。
<details><summary>答案</summary>

方法：用 "1 S_AXI write: AW / W / B"、"2 req + wd (bridge -> TL requester)"、"3 Link TX (DUT -> RC)"、"4 Link RX (RC -> DUT)"、"6 S_AXI read: AR / R" 五個群組，依序找握手。MRd 的 header：Fmt/Type `00`、Length 1；DW1 = `{cfg_completer_id, tag, Last BE 0, First BE f}`；DW2 = 轉換後的位址。
Verilator：W 1354 → `wd_last` 1366 → B 1374 = MWr `tx_sop` 1374 → AR 1382 → MWr `tx_eop` 1386 (AR 比 MWr 的 eop 早，但 MRd 還要經過 bridge 和 TL) → MRd `req` 1394 → MRd `tx_sop` 1402 → CplD `rx_eop` 1514 → R 1550。MRd = `00000001 / 0100000f / 10000100`。位址、長度、BE 是 sequence 固定的，VCS 上 header 相同；Tag 由 TL 配置，第一個讀取通常也是 0。
</details>

**練習 2**：在 `wr_then_rd` 找第 0 組 (`awaddr=8000a000`，B 後 0 拍就讀) 和第 5 組 (`awaddr=8000a140`，B 後 40 拍才讀)。各自量 B 握手、AR 握手、MWr 的 `tx_eop`、MRd 的 `tx_sop`。兩組的 AR 分別在 MWr 送完之前還是之後？為什麼兩組都讀到新資料？
<details><summary>答案</summary>

方法：用 `araddr` 找 AR，往前找同位址的 B，再到 "3 Link TX (DUT -> RC)" 找同位址的 MWr (`40`) 和 MRd (`00`)。
Verilator 第 0 組：B 1770、AR 1778、MWr eop 1970、MRd sop 1994，AR 比 MWr 送完早 192 ns；MRd 在 1790 ns 進 TL 後在 NP 佇列等到 1974 ns。第 5 組：B 4970、MWr 第一個 DW 5002、MWr eop 5110、AR 5138、MRd sop 5158，AR 在 MWr 送完之後。兩組都讀到新資料，因為 B 之前 MWr 的 header 已經在 TL 裡，MRd 一定比它晚進 TL；TL 不讓 NP 越過排隊中的 P，TX 一次只送一個 TLP，所以 MRd 在 link 上一定在 MWr 之後；Host 依 PCIe 規則先處理寫入。VCS 上每組的長度和時間不同，但「MRd 的 `tx_sop` 在 MWr 的 `tx_eop` 之後」一定成立。
</details>

**練習 3**：`wr_then_rd` 最後一段在 `hold_tx(1)` 之後寫入。在波形上找出 `tx_ready` 被擋住的區間、B 握手、MWr 的第一個 DW 被收下的時間。如果 bridge 改成「最後一個 MWr 的 `tx_eop` 之後才回 B」，這個 test 會怎樣？
<details><summary>答案</summary>

方法：在 "3 Link TX (DUT -> RC)" 找 `tx_ready` 長時間為 0 的區間，期間會看到 `tx_valid` 拉起；在 "1 S_AXI write: AW / W / B" 找 `bid=9`。
Verilator：`tx_ready` 從 32714 到 32950 ns 為 0 (32954 ns 才變 1)；`tx_valid` 在 32942 ns 已經是 1；B 在 32942 ns；MWr 的 DW0 `40000010` 在 32954 ns 被收下，eop 33270 ns。如果 B 要等 MWr 上 link，sequence 等不到 B 就不會呼叫 `hold_tx(0)`，`tx_ready` 永遠是 0，MWr 永遠送不出去，兩邊互等，最後 watchdog 報 `WATCHDOG ... test did not finish` (UVM_FATAL)。即使不擋 TX，test 也會在 `chk(... mwr_log.size() == n0 ...)` 那一行報 `AXI_O3` 錯誤 (B 回來時 MWr 已經在 link 上)。
</details>

**練習 4**：在你的 `pcie_axi_fc_stress_test` 波形上：(a) 找一個 `req_wr=0` 的 `req` 握手，前面不久有 `req_wr=1` 的握手，確認 link 上這個 MRd 在那個 MWr 之後；(b) 找一段 `u_tl.u_tx.state=0`、`np_valid=1`、`np_ok=1`、`sel_np=0` 的區間，說明 MRd 為什麼沒有被選。
<details><summary>答案</summary>

方法：(a) 在 "2 req + wd (bridge -> TL requester)" 找握手，記下位址，到 "3 Link TX (DUT -> RC)" 用位址 (MWr 的 DW2/DW3、MRd 的 DW2/DW3) 找對應的 TLP。(b) 加入 `u_tx` 的 `p_pending p_valid p_ok`，看那段期間 P 的狀態。
Verilator：(a) W `0x4000_3BA0` 在 1906 ns 握手，R2 (`0x1_2000_2AE8`) 在 1926 ns；link 上 W 1994–2074 ns，R2 2746–2818 ns。(b) 4358–4470 ns：`p_pending=1`、`p_valid=1`、`p_ok=0` (PH 用完：`fc_ph_limit=0f`、`fc_ph_cons=0f`)，TL 只要 `p_pending=1` 就不選 NP (`pcie_tl_tx.sv:149-150`)，即使那個 MWr 比 MRd 晚進 TL。這比規格嚴格 (規格只禁止 NP 越過較早的 P)，但「P 越過 NP」是允許的，所以結果合法。這個 test 全部隨機，VCS 上的時間、位址、哪一個 MRd 被擋都會不同，要用上面的方法自己找。
</details>

**練習 5**：[SoC](#g-soc-noc) 上的軟體用這個 bridge 把一塊 [4KB](#g-4kb-boundary) 的資料寫到 Host 記憶體，然後透過一條 GPIO 通知 Host「資料好了」。這樣安全嗎？如果不安全，軟體最少要多做什麼？
<details><summary>答案</summary>

方法：問自己「GPIO 通知的時候，MWr 是不是一定已經被 Host 處理」。B 只代表 MWr 已交給 TL 排隊 ([A2](#a2-outbound-寫入-aww---mwr-wstrb-切段-mps-early-b) 例 5：B 的時候 4 個 MWr 裡有 3 個連 `tx_sop` 都還沒出現)，GPIO 不經過 PCIe，和 MWr 之間沒有任何 ordering。
不安全：Host 可能在 MWr 到達前就去讀，看到舊資料 (spec 5.5)。正確作法：寫完、收到最後一個 burst 的 B 之後，經過同一個 bridge 讀一次剛寫的區域 (例如最後一個 DW)，等到 R 回來 (而且 `RRESP=OKAY`)，再拉 GPIO。讀取的 MRd 不會越過前面的 MWr，R 回來就代表前面的寫入都已被 Host 處理。另外要檢查 `INT_STATUS.LINK_DOWN`：B 之後 link down 的話，TL 會清掉還沒送的 MWr。
</details>

---

## A6. 錯誤回報 (DECERR / SLVERR, INT_STATUS, irq)

**目標**:
- 知道 [AXI](#g-axi4) 和 PCIe 回報錯誤的方式有什麼不同，以及 bridge 怎麼把每一種 PCIe 側的結果變成 AXI 的 [`BRESP`](#g-resp) / `RRESP`：什麼時候是 `DECERR`、什麼時候是 `SLVERR`。
- 在波形上看到「被拒絕的交易」也一定完整結束：寫入照樣收下全部 W [beat](#g-beat) 才回 B，讀取照樣回滿 `arlen+1` 拍，而且一個 [TLP](learning_guide.md#g-tlp) 都不送。
- 看懂讀取的逐拍 `RRESP`：一個 [burst](#g-burst) 被切成幾段時，response 在段的邊界改變；[poisoned](learning_guide.md#g-poisoned) [CplD](learning_guide.md#g-cpl) 只影響它自己的那幾個 [DW](learning_guide.md#g-dw)，而且資料照給。
- 看懂 [Completion Timeout](learning_guide.md#g-cto) 在 bridge 這一層的樣子：R 一直等到 `cto_valid` 才出來，排在後面的讀取跟著等。
- 會讀 [`INT_STATUS`](#g-int-status-irq) / `INT_ENABLE` / `irq`，以及只記錄第一個錯誤的 [`OB_ERR_ADDR`](#g-ob-err) / `OB_ERR_INFO`，並在 [APB](#g-apb) 上看到 [W1C](#g-w1c) 清除、「同一拍設定優先」。

**跑法**:
```tcsh
cd sim
make -f Makefile.axi comp WAVES=1 COV=0
# 例 1：ATU miss；例 2：不支援的 burst；例 3：Host 回 UR
make -f Makefile.axi run   TEST=pcie_axi_atu_miss_test  SEED=1 VERB=UVM_MEDIUM
make -f Makefile.axi run   TEST=pcie_axi_unsup_test     SEED=1 VERB=UVM_MEDIUM
make -f Makefile.axi run   TEST=pcie_axi_rd_ur_test     SEED=1 VERB=UVM_MEDIUM
# 例 4：poisoned CplD；例 5：Completion Timeout；例 6：INT_ENABLE / irq / W1C
make -f Makefile.axi run   TEST=pcie_axi_rd_poison_test SEED=1 VERB=UVM_MEDIUM
make -f Makefile.axi run   TEST=pcie_axi_rd_cto_test    SEED=1 VERB=UVM_MEDIUM
make -f Makefile.axi run   TEST=pcie_axi_irq_test       SEED=1 VERB=UVM_MEDIUM
# 開波形 (其他 test 換 TEST=)
make -f Makefile.axi verdi TEST=pcie_axi_rd_ur_test SEED=1
# 用 log 找大概的時間 (LINK_MON 的時間是 TLP 最後一拍；Verilator 的單位是 ps，VCS 依 timescale 而定)
grep -E "LINK_MON.*(MRD|CPL )|LINK_MON.*CPLD" pcie_axi_rd_ur_test_1.log | grep -v CFG
# 被丟掉 / 只回一半 / 晚回的讀取，逾時上限
grep -E "AXI_HOST|AXI_CTO" pcie_axi_rd_cto_test_1.log
```

**先開哪些 Verdi 群組** (`sim/pcie_axi.rc`):
- "Clock / reset / link / irq"：`irq`。
- "1 S_AXI write: AW / W / B"：`awaddr/awburst/awsize/awlen`、`wvalid/wready/wlast`、`bvalid/bready/bid/bresp`。
- "6 S_AXI read: AR / R"：`araddr/arid/arlen`、`rvalid/rready/rid/rdata/rresp/rlast`，逐拍看 `rresp`。
- "2 req + wd (bridge -> TL requester)"：`req_valid`。被拒絕的交易在這裡一個 `req_valid` 都不會有。
- "3 Link TX (DUT -> RC)" 與 "4 Link RX (RC -> DUT)"：bridge 送出的 [MRd](learning_guide.md#g-mrd)，以及 [Host](learning_guide.md#g-rc) 回的 Cpl ([UR](learning_guide.md#g-ur))、poisoned CplD。
- "5 cpl / cto (TL requester -> bridge)"：`cpl_status`、`cpl_poisoned`、`cpl_byte_count`、`cpl_lower_addr`、`cto_valid`、`cto_tag`、`exp_bc`、`exp_la`。
- "10 APB / interrupts"：`psel/penable/pwrite/paddr/pwdata/pstrb/prdata`、`int_status_q`、`int_enable_q`。
- "11 TL errors / configuration"：`err_ur`、`err_unexp_cpl`、`err_poisoned`、`err_cpl_timeout`。
- 建議手動加入：
  - `tb_axi_top/dut/u_ob_wr`：`aw_rej stg_rej wstate wb_cnt sp_push b_push ev_atu_miss ev_unsup err_valid err_code`。`aw_rej` / `stg_rej`：0 NONE、1 UNSUP、2 MISS (`pcie_axi_pkg.sv:30-32`)；`wstate`：0 W_IDLE、1 W_DATA、2 W_DROP (`pcie_axi_ob_wr.sv:106`)。
  - `tb_axi_top/dut/u_ob_rd`：`ar_rej a_nodata a_resp c_sts_term c_term_resp ev_ur ev_poison t_term ev_cto err_valid err_code err_addr err_id`。
  - `tb_axi_top/dut/u_regs`：`int_set int_clr ob_err_vld_q ob_err_wr_q ob_err_code_q ob_err_id_q ob_err_addr_q`。

### 背景

**1. 兩邊的錯誤模型不一樣**

AXI 的錯誤是「每筆交易自己帶著」的：寫入一個 burst 回一個 `BRESP`，讀取每一拍各有一個 `RRESP`。不論 response 是什麼，交易都要照協定走完：[slave](#g-s-axi-m-axi) 要把這個 burst 的 W beat 全部收下才回 B (B 必須在最後一個 W [握手](#g-handshake)之後)，讀取一定回滿 `arlen+1` 拍、最後一拍 `RLAST=1`，AXI 沒有「提早結束 burst」的機制。

PCIe 則分三種情況 (見 Stage 1 [L6](learning_guide.md#l6-錯誤處理-ur--malformed--poisoned)、[L7](learning_guide.md#l7-completion-timeout))：
- **[Posted](learning_guide.md#g-posted) ([MWr](learning_guide.md#g-mwr))**：沒有 Completion。Host 那邊就算丟掉了，[requester](learning_guide.md#g-requester-completer) 也不會從 TLP 得知 (只能靠對方送 ERR Message / AER 回報給 RC 的軟體)。所以 bridge 的寫入錯誤全部來自 bridge 自己發現的事 (位址、burst 型式、link、[BME](learning_guide.md#g-command))。
- **[Non-Posted](learning_guide.md#g-non-posted) (MRd)**：Completion 的 Status 欄位 (DW1[15:13]) 告訴你結果：`000` [SC](learning_guide.md#g-cpl-status)、`001` UR、`010` CRS、`100` [CA](learning_guide.md#g-ca)。CplD 的 EP bit (DW0[14]) 表示資料已經壞了 (poisoned)。
- **Completion 一直沒來**：由 requester 的 Completion Timeout 判定 ([TL](learning_guide.md#g-tl) 的 `cto_valid`)。

Bridge 的做法是三層：(1) 當下用 AXI response 告訴 master 這筆交易失敗；(2) 把事件記在 sticky 的 `INT_STATUS`，第一個錯誤的位址與 ID 記在 `OB_ERR_ADDR` / `OB_ERR_INFO`，給軟體事後查；(3) `INT_ENABLE` 打開的位元會拉 `irq`。

**2. `DECERR` 和 `SLVERR` 怎麼選** (spec 4.3、6.7)

AXI 的 `DECERR` 是「這個位址沒有 slave」(通常由 [interconnect](#g-soc-noc) 的 default slave 回)，`SLVERR` 是「交易到了 slave，但 slave 回報錯誤」。這個 bridge 的規則：
- `DECERR`：**位址沒有人認領**。兩種情況：[ATU](#g-atu) 沒有任何視窗命中 (bridge 自己就是一個小位址解碼器)；Host 回 UR (或保留的 status 值)。UR 在 PCI 的語意就是 Master Abort，沒有裝置認領這個位址，TL 也因此在 [Configuration Space](learning_guide.md#g-config-space) 設 Status.Received Master Abort。
- `SLVERR`：其餘全部。不支援的 burst、[`OB_EN=0`](#g-ob-ib-en)、跨 [4KB](#g-4kb-boundary)、[link down](learning_guide.md#g-link-up)、BME=0、CA (裝置認領了但拒絕)、CRS (對 Memory 請求是違規)、poisoned 資料、Completion Timeout、[Byte Count](learning_guide.md#g-byte-count) / [Lower Address](learning_guide.md#g-lower-address) 不符。

這樣軟體看到 `DECERR` 就知道「ATU 沒設好，或 Host 那邊沒有這個位址」，看到 `SLVERR` 就知道「位址有人，但這次失敗了」。

**3. 錯誤對應總表** (spec 9.1、6.7，附錄 C RD-7 的記錄碼；A7 的 link / BME 那兩列這裡先列出來)

| 事件 | 在哪裡發現 | 有沒有 TLP | AXI response | `INT_STATUS` | `OB_ERR_INFO.CODE` |
|---|---|---|---|---|---|
| `OB_EN=0`、`AxBURST` 不是 INCR、`AxSIZE>2`、多拍 [narrow](#g-narrow)、跨 4KB | [AW](#g-axi-channels) / AR 握手那一拍 | 無 | 寫：B `SLVERR`；讀：全部拍 `SLVERR` | bit 2 `OB_UNSUP` | 1 |
| ATU miss | AW / AR 握手那一拍 | 無 | 寫：B `DECERR`；讀：全部拍 `DECERR` | bit 3 `OB_WR_ATU_MISS` / bit 4 `OB_RD_ATU_MISS` | 2 |
| 要送 MWr / MRd 時 link down 或 BME=0；寫入 burst 進行中 link 曾掉下 | `ob_arb` / 產生 B 時 | 不送 | `SLVERR` | bit 5 `OB_WR_NOT_READY` / bit 6 `OB_RD_NOT_READY` | 3 ([A7](#a7-link-down-與-bus-master-enable)) |
| Host 回 UR (`001`) 或保留的 status | 該 Cpl 的 `cpl_sop` | MRd 已送 | 該段還沒收到的拍 `DECERR`，`RDATA=0` | bit 7 `OB_RD_UR` | 4 |
| Host 回 CA (`100`) | 同上 | MRd 已送 | 該段剩下的拍 `SLVERR` | bit 8 `OB_RD_CA` | 5 |
| Host 回 CRS (`010`) | 同上 | MRd 已送 | 該段剩下的拍 `SLVERR` | bit 12 `OB_RD_CPL_ERR` | 9 |
| Poisoned CplD (EP=1) | 該 CplD 的 `cpl_sop` | MRd 已送 | **該 TLP 的每個 DW** `SLVERR`，資料照給 | bit 9 `OB_RD_POISON` + bit 19 `TL_POISONED` | 6 |
| Completion Timeout | `cto_valid` 且 `cto_tag` 命中 | MRd 已送 | 該段剩下的拍 `SLVERR` | bit 10 `OB_RD_CTO` + bit 20 `TL_CPL_TIMEOUT` | 7 |
| Link down 時有未完成的讀取段 | `link_up` 下降緣 | MRd 可能已送 | 該段剩下的拍 `SLVERR` | bit 11 `OB_RD_LINK_ABORT` | 8 ([A7](#a7-link-down-與-bus-master-enable)) |
| Byte Count / Lower Address 不符、資料不足 | `cpl_sop` / `cpl_last` ([A3](#a3-outbound-讀取-ar---mrd-mrrs-cpld-組回-依-ar-順序回-r)) | MRd 已送 | 該段剩下的拍 `SLVERR` | bit 12 `OB_RD_CPL_ERR` | 9 |

幾個共通的規則：
- **前五項在握手那一拍就決定**，優先序由上而下 (`OB_EN` → burst → size → 4KB → ATU)。所以一個 FIXED burst 即使位址也不在任何視窗裡，回的是 `SLVERR` 而不是 `DECERR` (例 2)。
- **被拒絕的寫入**：W beat 全部收下後丟掉，不進 W buffer；最後一拍收下時推一個「無資料的 eob 項目」到段佇列，讓 B 在 AW 的順序裡出來。**被拒絕的讀取**：在 [segment table](#g-segment) 佔一個 `nodata` 段，輪到它時送出 `arlen+1` 拍 `RDATA=0` 和對應的 response。兩者都不會擾亂其他交易的回應順序。
- **讀取的「剩下的拍」**：bridge 是邊收邊出 ([A3](#a3-outbound-讀取-ar---mrd-mrrs-cpld-組回-依-ar-順序回-r))，出錯之前已經收到的 DW 可能已經以 `OKAY` 送出。所以一個 burst 只要有任何一拍不是 `OKAY`，master 就應該把整個 burst 當作失敗。
- **Poisoned 例外**：poisoned 不會終止段，只把那一個 TLP 的 DW 標成「壞」([reorder buffer](#g-reorder-buffer) 每個 word 多一個 bit)，後面的 CplD 照常收。這和 TL 的做法一致：poisoned CplD 照常交付、`cpl_poisoned=1`、[Tag](learning_guide.md#g-tag) 照常釋放 ([L6](learning_guide.md#l6-錯誤處理-ur--malformed--poisoned))。

**4. `INT_STATUS`、`INT_ENABLE` 與 `irq`** (spec 9.1、10.2，附錄 C R-5、R-7)

| Bit | 名稱 | Bit | 名稱 | Bit | 名稱 |
|---|---|---|---|---|---|
| 0 | `LINK_DOWN` | 8 | `OB_RD_CA` | 16 | `TL_MALFORMED` |
| 1 | `LINK_UP` | 9 | `OB_RD_POISON` | 17 | `TL_UR` |
| 2 | `OB_UNSUP` | 10 | `OB_RD_CTO` | 18 | `TL_UNEXP_CPL` |
| 3 | `OB_WR_ATU_MISS` | 11 | `OB_RD_LINK_ABORT` | 19 | `TL_POISONED` |
| 4 | `OB_RD_ATU_MISS` | 12 | `OB_RD_CPL_ERR` | 20 | `TL_CPL_TIMEOUT` |
| 5 | `OB_WR_NOT_READY` | 13 | `IB_WR_ERR` | 21 | `OB_AXI_PROTO` |
| 6 | `OB_RD_NOT_READY` | 14 | `IB_RD_ERR` | | |
| 7 | `OB_RD_UR` | 15 | `IB_DISABLED` | | |

- 每一個 bit 都是 **sticky、W1C**：事件 (一拍的脈衝) 把它設成 1，之後一直保持，直到軟體對 `INT_STATUS` (offset `0x010`) 寫 1 清除。寫 0 不影響。W1C 也受 [`PSTRB`](#g-pstrb) 遮罩：`pstrb[1]=0` 時 bit 8..15 寫 1 也清不掉。
- **同一拍設定優先**：同一個 edge 上「事件要設」和「軟體要清」同一個 bit，結果是 1。否則軟體可能把剛發生、還沒讀到的事件清掉 (例 6 的最後一段)。
- `TL_*` 五個 bit 直接來自 TL 的 `err_*` 脈衝 (Stage 1 [L6](learning_guide.md#l6-錯誤處理-ur--malformed--poisoned)、L7 看過的那幾條線)。注意 Host 回 UR Completion **不會**讓 `err_ur` 跳：TL 的 `err_ur` 是「DUT 當 completer 收到不支援的請求」，DUT 收到 UR Completion 時 TL 只設 Configuration Space 的 Status.Received Master Abort。所以 bridge 另外用 `OB_RD_UR` 記錄這件事。
- `LINK_UP` 在 reset 後第一次 link up 也會設 (reset 後把「上一拍的 `link_up`」當成 0)。TB 的初始化序列最後會把 `INT_STATUS` 全部清掉，並把 `INT_ENABLE` 設成 `3FFFFF` (全部打開)。所以除了 `pcie_axi_irq_test`，其他 test 第一個錯誤一發生 `irq` 就變 1，而且因為沒有人清，會一直維持到 test 結束。
- `irq = |(INT_STATUS & INT_ENABLE)`，高電位有效的 level 訊號。它是 flop 輸出經過 AND / OR 的組合邏輯，不是 glitch-free (附錄 C 的 RTL 發現 5)，整合端需要的話自己同步。

**5. `OB_ERR_ADDR` / `OB_ERR_INFO`：只記第一個錯誤** (spec 10.1，附錄 C R-2、R-3、RD-9)

| 暫存器 | Bit | 欄位 | 說明 |
|---|---|---|---|
| `OB_ERR_ADDR` (`0x018`) | 31:0 | — | 寫入：該 burst 的 `AWADDR`；讀取：**該段**的起始 AXI 位址 (第一段是 `ARADDR`，其餘段是 DW 對齊的段起點) |
| `OB_ERR_INFO` (`0x01C`) | 0 | `VALID` | W1C。1 = 已鎖住 |
| | 1 | `IS_WRITE` | 1 = 寫入路徑 |
| | 7:4 | `CODE` | 1 unsup、2 ATU miss、3 not ready、4 UR、5 CA、6 poison、7 CTO、8 link abort、9 cpl err |
| | 23:8 | `ID` | [AXI ID](#g-axi-id) (不足 16 bit 補 0) |

- `VALID=0` 時，下一個錯誤會被記下並把 `VALID` 設成 1；`VALID=1` 期間之後的錯誤都不覆蓋 (`INT_STATUS` 照樣設)。軟體寫 `OB_ERR_INFO = 1` (要 `pstrb[0]=1`) 解鎖。解鎖後 ADDR / INFO 保留舊值，直到下一個錯誤。
- 同一拍「寫 1 解鎖」和「新的錯誤」同時發生：記下新的錯誤，`VALID` 維持 1 (和 `INT_STATUS` 的「設定優先」同一個原則)。
- 同一拍寫入路徑和讀取路徑都有錯誤時，記寫入路徑的；讀取路徑內部同一拍有多個來源時的優先序：link abort > not ready > Completion 錯誤 > CTO > AR 握手時的檢查。
- [Inbound](#g-outbound-inbound) 有另一組 `IB_ERR_ADDR` / `IB_ERR_INFO` ([A4](#a4-inbound-host-存取-bar0---m_axi))，規則相同。

**6. 軟體的典型處理順序**：`irq` → 讀 `INT_STATUS` 看是哪一類 → 讀 `OB_ERR_ADDR` / `OB_ERR_INFO` 看是哪一筆 → 寫 `OB_ERR_INFO = 1` 解鎖 → 寫 `INT_STATUS` 清掉處理過的 bit。`irq` 要等 `INT_STATUS & INT_ENABLE` 全部變 0 才會放掉。

### 真實例子

以下時間、位址、資料都來自 Verilator 跑 seed 1 的結果 (`clk` 週期 4 ns，列表的讀法見[怎麼使用](#怎麼使用)的「怎麼讀課文的列表」)。

**關於 VCS 上的數值**：VCS 的亂數序列不同，時間、隨機資料、TB 插入的空拍、Host 回 Completion 的延遲都會不一樣。這一課的錯誤交易全部是 sequence 寫死的 (位址、`AxLEN`、`AxBURST`、ID、UR 視窗、哪一個 CplD poisoned、丟掉哪一筆讀取)，所以 TLP 的位址 / [Length](learning_guide.md#g-length) / [BE](learning_guide.md#g-be)、Cpl 的 Status / Byte Count / Lower Address、每一拍的 `RRESP`、`INT_STATUS` 的值、`OB_ERR_*` 的內容在 VCS 上都相同。在 Verdi 裡不要找時間，改找事件：
- 錯誤的 AXI 交易：在 "1 S_AXI write: AW / W / B" 或 "6 S_AXI read: AR / R" 用 nWave 的 Search Value 找課文的 `awaddr` / `araddr` (例如 `70000100`、`80004000`)，再確認同一拍 `awvalid && awready` (或 `arvalid && arready`)。
- Host 回的 UR / poisoned：在 "4 Link RX (RC -> DUT)" 找 `rx_sop=1` 而且 `rx_data` 是 `0a000000` (Cpl) 或 `4a004010` (EP=1 的 CplD)。
- 狀態位元：在 "10 APB / interrupts" 對 `int_status_q` 找值改變的地方；APB 讀取找 `paddr=010` (INT_STATUS)、`01c` (OB_ERR_INFO)、`018` (OB_ERR_ADDR) 且 `psel && penable`。
- Completion Timeout：在 "5 cpl / cto (TL requester -> bridge)" 找 `cto_valid` 的上升緣。

#### 例 1：ATU miss，DECERR 而且沒有任何 TLP (`pcie_axi_atu_miss_test`)

ATU 的 4 個視窗 ([A1](#a1-暫存器apb-與-atu-初始化))：`0x8000_0000–0x8000_FFFF`、`0x8001_0000–0x8001_FFFF`、`0x9000_0000–0x9000_3FFF`、`0xA000_0000–0xA0FF_FFFF`。`0x7000_0100` 不在任何一個裡面。

```
# s_if --when awvalid,awready
      1362ns awid=0021 awaddr=70000100 awlen=07 awsize=2 awburst=1
# s_if --when wvalid,wready  (8 拍，中間的空拍是 TB 故意插的 w_gap)
      1370ns wdata=1eb34361 wstrb=f wlast=0
      1398ns wdata=32c2a24b wstrb=f wlast=0
      ...
      1466ns wdata=b316e722 wstrb=f wlast=0
      1478ns wdata=fa12e5b4 wstrb=f wlast=1
# s_if --when bvalid,bready
      1490ns bid=0021 bresp=3
# dut.u_ob_wr --change (節錄)
      1362ns aw_rej=2 stg_rej=0 wstate=0 wb_cnt=00 sp_push=0 b_push=0 ev_atu_miss=1 err_valid=1 err_code=2
      1366ns aw_rej=2 stg_rej=2 wstate=0 wb_cnt=00 sp_push=0 b_push=0 ev_atu_miss=0 err_valid=0 err_code=0
      1370ns aw_rej=2 stg_rej=2 wstate=2 wb_cnt=00 sp_push=0 b_push=0 ev_atu_miss=0 err_valid=0 err_code=0
      1478ns aw_rej=2 stg_rej=2 wstate=2 wb_cnt=00 sp_push=1 b_push=0 ...
      1482ns aw_rej=2 stg_rej=2 wstate=0 wb_cnt=00 sp_push=0 b_push=1 ...
# dut.u_regs --change
      1366ns int_status_q=000008 ob_err_vld_q=1 ob_err_wr_q=1 ob_err_code_q=2 ob_err_id_q=0021 ob_err_addr_q=70000100 irq=1
```

逐步看：
- **1362 ns (AW 握手那一拍)**：`aw_rej=2` (MISS)，同一拍 `ev_atu_miss=1`、`err_valid=1 err_code=2`。下一個 edge 寫進 `INT_STATUS` bit 3 (`000008`) 和 `OB_ERR_*`，所以 1366 ns 那一行就看得到。`INT_ENABLE` 在初始化時已經是 `3fffff`，`irq` 也在 1366 ns 變 1。
- **1370 ns 起**：`wstate=2` (W_DROP)。W 照樣一拍一拍收下 (`wready=1`)，但 `wb_cnt` 一直是 0：資料不進 W buffer。
- **1478 ns (最後一拍)**：`sp_push=1`，推進段佇列的是一個 `len=0`、`eob=1` 的無資料項目。`u_ob_arb` 在 `A_IDLE` 看到無資料項目就直接 `ws_done` (1482 ns)，`b_push=1`，B 在 1490 ns 握手，`bresp=3` (DECERR)。從最後一個 W 到 B 只有 3 拍。
- 整段期間 "2 req + wd (bridge -> TL requester)" 的 `req_valid` 一直是 0。TB 在 AW 之前和讀取之後各讀了一次 `CNT_OB_MWR` (`0x044`) / `CNT_OB_MRD` (`0x04C`)，四次都是 0。

接著的讀取 miss (16 拍，`araddr=b0000000`，`arid=5`)：

```
# s_if --when arvalid,arready
      1546ns arid=0005 araddr=b0000000 arlen=0f arsize=2 arburst=1
# dut.u_ob_rd --change
      1546ns ar_rej=2 ev_atu_miss=1 err_valid=1 err_code=2 a_nodata=0 alloc=0 a_resp=0
      1550ns ar_rej=2 ev_atu_miss=0 err_valid=0 err_code=0 a_nodata=1 alloc=1 a_resp=3
# s_if --when rvalid,rready  (16 拍全部 DECERR，RDATA=0)
      1566ns rid=0005 rdata=00000000 rresp=3 rlast=0
      ...
      1646ns rid=0005 rdata=00000000 rresp=3 rlast=1
```

AR 進 AR 佇列後，1550 ns 那一拍被切成一個 `nodata` 段 (`a_nodata=1`，`a_resp=3`)，不佔 reorder buffer，也不會交給 `ob_arb`。20 ns 後 R 就開始出來，16 拍全部是 `DECERR`。

APB 上 TB 怎麼確認 (`p_if --when psel,penable`，`prdata` 是 [access phase](#g-apb-phase) 那一拍的值)：

```
      1502ns pwrite=0 paddr=010 prdata=00000008       INT_STATUS：bit 3
      1510ns pwrite=0 paddr=01c prdata=00002123       OB_ERR_INFO
      1518ns pwrite=0 paddr=018 prdata=70000100       OB_ERR_ADDR
      1530ns pwrite=1 paddr=01c pwdata=00000001       W1C VALID (1534ns ob_err_vld_q=0)
      1658ns pwrite=0 paddr=010 prdata=00000018       INT_STATUS：bit 3 + bit 4
      1670ns pwrite=0 paddr=01c prdata=00000521       OB_ERR_INFO (讀取那一筆)
      1678ns pwrite=0 paddr=018 prdata=b0000000
```

| 值 | `[23:8]` ID | `[7:4]` CODE | `[1]` IS_WRITE | `[0]` VALID |
|---|---|---|---|---|
| `00002123` | `0x0021` | 2 (ATU miss) | 1 | 1 |
| `00000521` | `0x0005` | 2 (ATU miss) | 0 | 1 |

`INT_STATUS` 從 `08` 變 `18`：bit 3 沒有被清 (這個 test 只檢查 bit 有沒有設)，讀取 miss 再加上 bit 4。

#### 例 2：不支援的 burst，SLVERR (`pcie_axi_unsup_test`)

```
# s_if --when awvalid,awready / bvalid,bready
      1354ns awid=0011 awaddr=80000300 awlen=03 awsize=2 awburst=0      FIXED      -> 1402ns bid=0011 bresp=2
      1646ns awid=0013 awaddr=80000340 awlen=03 awsize=2 awburst=2      WRAP       -> 1682ns bid=0013 bresp=2
      1902ns awid=0015 awaddr=80000400 awlen=07 awsize=1 awburst=1      多拍 narrow -> 1970ns bid=0015 bresp=2
      2210ns awid=0017 awaddr=80000500 awlen=00 awsize=2 awburst=0      單拍 FIXED -> 2254ns bid=0017 bresp=2
      2374ns awid=00ff awaddr=70000300 awlen=03 awsize=2 awburst=0      FIXED 且 ATU miss -> 2406ns bid=00ff bresp=2
      2614ns awid=0018 awaddr=80000600 awlen=03 awsize=2 awburst=1 awlock=1               -> 2698ns bid=0018 bresp=0
# s_if --when rvalid,rready  (FIXED 讀取 arid=12，1494ns AR)
      1518ns rid=0012 rresp=2 rlast=0 rdata=00000000
      ...
      1530ns rid=0012 rresp=2 rlast=1 rdata=00000000
```

- 位址都在視窗 0 裡，但 burst 型式不支援，一律 `SLVERR`、`INT_STATUS` bit 2 (`000004`，1358 ns 起)、`OB_ERR_INFO.CODE=1`。
- 單拍的 FIXED 也是 `SLVERR`：規則只看 `awburst != INCR`，不管拍數。
- `awaddr=70000300` 同時是 FIXED 又 ATU miss，回 `SLVERR` (`ob_err_addr_q=70000300 code=1`，2378 ns)，因為 burst 檢查 (第 2 項) 排在 ATU (第 5 項) 前面。
- `awlock=1` ([exclusive access](#g-exclusive)) 照一般寫入執行，回 `OKAY`，永遠不回 `EXOKAY`。
- 最後 TB 把 `CTRL.OB_EN` 清成 0，`awid=1a` 的正常 INCR 寫入也回 `SLVERR` (3886 ns)；`OB_EN` 設回 1 之後 `awid=1c` 回 `OKAY`。

#### 例 3：Host 回 UR，RRESP 在段的邊界改變 (`pcie_axi_rd_ur_test`)

這個 test 讓 Host 模型對 `0x1000_4080–0x1000_40FF` 回 UR，並把 [`CTRL.MRRS`](#g-ctrl-mrrs) 設成 128B (32 DW)。第二筆讀取 96 拍 (`araddr=80004000`，`arid=42`)，切成 3 段，只有中間那段落在 UR 視窗裡。

```
# s_if --when arvalid,arready
      1754ns arid=0042 araddr=80004000 arlen=5f arsize=2 arburst=1
# link_if --when tx_valid,tx_ready (3 個 MRd)
      1774ns tx_sop=1 tx_data=00000020   1778ns 010000ff   1782ns 10004000   (tag 00)
      1790ns tx_sop=1 tx_data=00000020   1794ns 010001ff   1798ns 10004080   (tag 01)
      1806ns tx_sop=1 tx_data=00000020   1810ns 010002ff   1814ns 10004100   (tag 02)
# LINK_MON (Host 回的順序：tag 0、tag 2、最後才是 tag 1 的 UR)
      1966000 RC -> DUT : CPLD sts=0 bc=128 tag=00 la=00 len=32
      2266000 RC -> DUT : CPLD sts=0 bc=128 tag=02 la=00 len=32
      2366000 RC -> DUT : CPL  sts=1 bc=128 tag=01 la=00 len=0
# link_if --when rx_valid,rx_ready (tag 01 的 Cpl)
      2358ns rx_sop=1 rx_eop=0 rx_data=0a000000
      2362ns rx_sop=0 rx_eop=0 rx_data=00002080
      2366ns rx_sop=0 rx_eop=1 rx_data=01000100
```

| DW | 欄位 | Bits | 值 | 意義 |
|---|---|---|---|---|
| DW0 `0a000000` | [Fmt / Type](learning_guide.md#g-fmt-type) / Length | 31:29 / 28:24 / 9:0 | `000` / `01010` / 0 | Cpl，不帶資料 |
| DW1 `00002080` | [Completer ID](learning_guide.md#g-bdf) | 31:16 | `0000` | Host |
| | Status / BCM / Byte Count | 15:13 / 12 / 11:0 | `001` / 0 / `0x080` | UR，BC = 128 |
| DW2 `01000100` | Requester ID / Tag / Lower Address | 31:16 / 15:8 / 6:0 | `0100` / `01` / `00` | 回給 DUT 的 tag 1 |

```
# req_if --when cpl_valid,cpl_sop  (TL 交給 bridge)
      2430ns cpl_sop=1 cpl_eop=1 cpl_tag=01 cpl_status=1 cpl_byte_count=0080 cpl_lower_addr=00 cpl_last=1 cpl_data=00000000
# dut.u_ob_rd (2430ns 那一拍)
      2430ns c_fire=1 c_sts_term=1 ev_ur=1 c_term_resp=3 err_valid=1 err_code=4 err_addr=80004080 err_id=0042 c_seg=2 c_rcv=000 c_len=020
# s_if --when rvalid,rready (beat 編號在最前面)
       0  2002ns rid=0042 rdata=1a0b4000 rresp=0 rlast=0
      31  2154ns rid=0042 rdata=1a0b4000 rresp=0 rlast=0
      32  2446ns rid=0042 rdata=00000000 rresp=3 rlast=0
      63  2610ns rid=0042 rdata=00000000 rresp=3 rlast=0
      64  2614ns rid=0042 rdata=1a0b4000 rresp=0 rlast=0
      95  2754ns rid=0042 rdata=1a0b4000 rresp=0 rlast=1
```

- 無資料的 Cpl 在 [`cpl_*`](#g-tl-if) 上也佔一拍：`cpl_sop=cpl_eop=1`、`cpl_data=0`。`cpl_status=1` (UR) 一律視為最後一個 Completion (`cpl_last=1`)。
- 2430 ns 那一拍 `c_sts_term=1`：段 (`c_seg=2`) 還一個 DW 都沒收 (`c_rcv=0`)，被標成 `term`，`c_term_resp=3` (DECERR)。同一拍 `ev_ur=1`，`INT_STATUS` bit 7 (這個 test 第一筆讀取時就設了，`000080`)，`OB_ERR_*` 記下 `CODE=4`、`ID=42`、位址 `80004080`。注意位址是**第二段**的起點，不是 `ARADDR` (`80004000`)。
- R：beat 0–31 是第 1 段 (OKAY，2002–2154 ns)；beat 32–63 是第 2 段 (`DECERR`、`RDATA=0`)；beat 64–95 是第 3 段 (OKAY)。第 3 段的資料 2266 ns 就到了，但 R 依 AR 順序、段的順序輸出，所以要等第 2 段在 2430 ns 被終止，2446 ns 才開始送 beat 32。
- 這筆讀取期間 "11 TL errors / configuration" 的 `err_ur` 一直是 0 (原因見背景 4)。
- `rdata` 每拍都是 `1a0b4000` 不是 bug：TB 的 `host_fill` 寫入 `tag ^ (i<<2) ^ (addr + 4i)`，`addr` 低位沒有進位時兩項 XOR 互相抵消，結果是常數。

同一個 test 的第一筆讀取 (`arid=41`，32 拍，整段在 UR 視窗) 是全部 32 拍 `DECERR`；第三筆是單拍 narrow 讀取 `araddr=800040a1`、`arsize=0`，見練習 3。

#### 例 4：Poisoned CplD，只有那 16 個 DW 是 SLVERR (`pcie_axi_rd_poison_test`)

48 拍讀取 (`araddr=80006000`，`arid=61`)，一個 MRd (48 DW 小於 [MRRS](learning_guide.md#g-mrrs) 512B = 128 DW)。Host 模型 (手動模式) 分成 3 個 16 DW 的 CplD，只有中間那個 EP=1。

```
# link_if --when tx_valid,tx_ready
      1382ns tx_sop=1 tx_data=00000030   1386ns 010000ff   1390ns 10006000     MRd 48 DW，tag 0
# link_if --when rx_valid,rx_ready (3 個 CplD 的 header)
      1398ns rx_sop=1 rx_data=4a000010   1402ns 000000c0   1406ns 01000000
      1474ns rx_sop=1 rx_data=4a004010   1478ns 00000080   1482ns 01000040
      1550ns rx_sop=1 rx_data=4a000010   1554ns 00000040   1558ns 01000000
```

| CplD | DW0 | EP (DW0[14]) | Length | BC (DW1[11:0]) | LA (DW2[6:0]) | 對應 AXI beat |
|---|---|---|---|---|---|---|
| 1 | `4a000010` | 0 | 16 | `0xC0` = 192 | `0x00` | 0–15 |
| 2 | `4a004010` | **1** (`0x4000`) | 16 | `0x80` = 128 | `0x40` | 16–31 |
| 3 | `4a000010` | 0 | 16 | `0x40` = 64 | `0x00` | 32–47 |

三個 CplD 的 Byte Count 依序遞減 (192 → 128 → 64)，Lower Address `0x40` = 第 17 個 DW 的位址低 7 bit；第 3 個從 `0x1000_6080` 開始，低 7 bit 是 0 ([L3](learning_guide.md#l3-completion-拆分-mps--rcb--byte-count--lower-address))。

```
# req_if --when cpl_valid --change
      1570ns cpl_sop=1 cpl_eop=0 cpl_last=0 cpl_tag=00 cpl_byte_count=0080 cpl_lower_addr=40 cpl_poisoned=1
      1630ns cpl_sop=0 cpl_eop=1 cpl_last=0 cpl_tag=00 cpl_byte_count=0080 cpl_lower_addr=40 cpl_poisoned=1
# tgt_if: err_poisoned 1570ns 那一拍為 1
# dut.u_ob_rd (1570ns)
      1570ns ev_poison=1 err_valid=1 err_code=6 err_addr=80006000 exp_bc=0080 exp_la=40
# dut.u_regs
      1574ns int_status_q=080200 ob_err_vld_q=1 ob_err_code_q=6 ob_err_id_q=0061 ob_err_addr_q=80006000
# s_if --when rvalid,rready
       0  1506ns rid=0061 rdata=67006000 rresp=0 rlast=0
      15  1582ns rid=0061 rdata=67006000 rresp=0 rlast=0
      16  1586ns rid=0061 rdata=67006000 rresp=2 rlast=0
      31  1674ns rid=0061 rdata=67006000 rresp=2 rlast=0
      32  1678ns rid=0061 rdata=67006000 rresp=0 rlast=0
      47  1746ns rid=0061 rdata=67006000 rresp=0 rlast=1
```

- 1570 ns 的 `cpl_sop` 先過 Byte Count / Lower Address 檢查 (`exp_bc=0080`、`exp_la=40` 和 CplD 一致)，檢查通過才算 poisoned (`ev_poison=1`)；檢查不符的話會依「不符」處理 ([A3](#a3-outbound-讀取-ar---mrd-mrrs-cpld-組回-依-ar-順序回-r))。
- `cpl_poisoned` 在整個 TLP 都是 1，每個 DW 寫進 reorder buffer 時帶著這個 bit；讀出時這個 bit 讓該拍變 `SLVERR`。資料照給 (beat 16–31 的 `rdata` 和其他拍一樣是 Host 記憶體的值)。
- `INT_STATUS = 080200`：bit 9 `OB_RD_POISON` (bridge) + bit 19 `TL_POISONED` (TL 的 `err_poisoned`)。
- 下一筆是單拍讀取 `araddr=80006100` (`arid=62`)，唯一的 CplD 就是 poisoned (`4a004001 / 00000004 / 01000000 / bde50000`)：R 只有一拍，`rdata=bde50000 rresp=2 rlast=1` (1910 ns)。

#### 例 5：Completion Timeout，以及排在後面的讀取 (`pcie_axi_rd_cto_test`)

Test 先用 [CfgWr0](learning_guide.md#g-cfg) 把 Device Control 2 的 Completion Timeout Value 設成 `0001b` (log：`CFGWR0 ... reg=0x068 ... d0=00000001`)。依 [L7](learning_guide.md#l7-completion-timeout)，L = 64 us；TB 的 `CTO_TICK_CYCLES = 4`，所以 L = 256 cycle (log：`completion timeout limit 256 cycles`)，逾時落在 MRd 送出後 (256, 320] cycle，再加最多 32 cycle 的掃描延遲。

```
# s_if --when arvalid,arready
      1406ns arid=0071 araddr=80007000 arlen=0f      r ：Host 會丟掉它
      1470ns arid=0072 araddr=80007100 arlen=1f      r2
      1482ns arid=0071 araddr=80007200 arlen=07      r3：和 r 同一個 ID
# log
      1446000 DUT -> RC : MRD tag=00 addr=0000000010007000 len=16
      1446000 [AXI_HOST] dropping read tag 00 (no completion)
      1498000 DUT -> RC : MRD tag=01 addr=0000000010007100 len=32
      1522000 DUT -> RC : MRD tag=02 addr=0000000010007200 len=8
      1658000 RC -> DUT : CPLD sts=0 bc=32  tag=02 len=8
      1942000 RC -> DUT : CPLD sts=0 bc=128 tag=01 len=32
# req_if --when cto_valid
      2678ns cto_tag=00
# dut.u_ob_rd (2678ns)
      2678ns t_hit=1 t_term=1 ev_cto=1 err_valid=1 err_code=7 err_addr=80007000 err_id=0071
# dut.u_regs
      2682ns int_status_q=100400 ob_err_vld_q=1 ob_err_code_q=7 ob_err_id_q=0071 ob_err_addr_q=80007000
# s_if --when rvalid,rready (依 ID 分段)
      2694ns..2758ns  rid=0071  16 拍 rresp=2
      2766ns..2918ns  rid=0072  32 拍 rresp=0
      2922ns..2954ns  rid=0071   8 拍 rresp=0
```

- MRd tag 0 的最後一拍在 1446 ns 被 RC 收下 (TL 的 `np_sent_valid` 也在這一拍)，逾時在 2678 ns：差 1232 ns = 308 cycle，落在 (256, 320] 之內。`cto_valid` 只有一拍，`err_cpl_timeout` 是同一個脈衝。
- bridge 在 `cto_valid` 那一拍 (`t_hit`：[tag map](#g-tag-map) 裡有 tag 0) 把段標成 `term`、`SLVERR`，清掉 tag map 的 tag 0。`INT_STATUS = 100400`：bit 10 `OB_RD_CTO` + bit 20 `TL_CPL_TIMEOUT`，兩個永遠一起出現。
- **[Head-of-line blocking](#g-hol)**：r2、r3 的 CplD 在 1942 ns、1658 ns 就已經從 link 進來 (TL 分別在 1962 ns、1678 ns 開始交給 bridge，寫進 reorder buffer)，可是 R 依 AR 的順序輸出，必須等 r 結束。r 的 16 拍 `SLVERR` 在 2694 ns 開始，r2 在 2766 ns、r3 在 2922 ns 才出來，比資料到達晚了 800 ns 以上。這是 [D-04](#g-doc-ids)「R 不亂序」的代價：一筆讀取在等逾時，後面所有讀取都跟著等。
- r 的資料一個 DW 都沒收到，所以 16 拍全部 `SLVERR`、`RDATA=0`。如果只收到一部分 (Host 只回一半)，前面收到的拍會先以 `OKAY` 送出，剩下的才是 `SLVERR` (練習 4)。

同一個 test 的最後一段是「逾時之後才回」：`arid=73` 的 MRd (tag 0，7002 ns) 在 8054 ns 逾時，R 16 拍 `SLVERR` (8074–8150 ns)；Host 故意晚回的 CplD 在 8618–8690 ns 才進來 (`4a000010 / 00000040 / 01000000`)，TL 判成 [Unexpected](learning_guide.md#g-unexp-cpl)、丟掉 (`err_unexp_cpl` 8710 ns，`INT_STATUS` 變成 `140400`，多了 bit 18)。接著的同一個讀取 (9194 ns 的 AR) 拿到的是 **tag 1** (`req_tag=01`，9206 ns)：tag 0 還在 TL 的隔離期 (`u_requester.tag_busy=00000001`)，不會配出去 ([L7](learning_guide.md#l7-completion-timeout))。這筆讀取回 `OKAY`。

`OB_ERR_*` 的「只記第一個」也在這個 test 看得到：TB 在 2994 ns (APB access phase) 解鎖之後，4222 ns 那一行記下第一筆只回一半的讀取 (`ID=0`、`80007400`、`CODE=7`)，之後 5494、6782、8054 ns 又各有一次逾時，`OB_ERR_*` 都沒有變，一直到 10318 ns TB 再解鎖為止。6966 ns TB 用 W1C 把 `INT_STATUS` 全部清掉 (6970 ns 那一行變 0)，`ob_err_vld_q` 仍然是 1：兩者要分別清。

#### 例 6：INT_ENABLE、irq 與 W1C (`pcie_axi_irq_test`)

這個 test 對 22 個事件逐一做同一套動作。下面是第 3 號事件 (`OB_WR_ATU_MISS`) 那一輪：

```
# p_if --when psel,penable  (access phase；prdata 是這一拍的讀值，irq 是這個 edge 之前的值)
      5470ns pwrite=1 paddr=014 pwdata=00000000                 INT_ENABLE = 0
      5478ns pwrite=1 paddr=010 pwdata=003fffff                 W1C 全部
      5502ns pwrite=0 paddr=010 prdata=00000000
      5510ns pwrite=0 paddr=014 prdata=00000000
             (5522ns AW awaddr=70000000 -> 5558ns B bresp=3)
      6370ns pwrite=0 paddr=010 prdata=00000008                 bit 3 已設
      6402ns pwrite=0 paddr=014 prdata=00000000       irq=0      enable 全關：irq 不動
      6418ns pwrite=1 paddr=014 pwdata=00000008                 只開 bit 3
      6438ns pwrite=1 paddr=014 pwdata=003ffff7       irq=1      其他全開、只關 bit 3
      6462ns pwrite=0 paddr=010 prdata=00000008
      6470ns pwrite=0 paddr=014 prdata=003ffff7       irq=0
      6486ns pwrite=1 paddr=014 pwdata=00000008                 只開 bit 3
      6498ns pwrite=1 paddr=010 pwdata=00000008       irq=1      W1C bit 3
      6518ns pwrite=0 paddr=010 prdata=00000000
# dut.u_regs --change
      5526ns int_status_q=000008 int_enable_q=000000 irq=0
      6422ns int_status_q=000008 int_enable_q=000008 irq=1
      6442ns int_status_q=000008 int_enable_q=3ffff7 irq=0
      6490ns int_status_q=000008 int_enable_q=000008 irq=1
      6502ns int_status_q=000000 int_enable_q=000008 irq=0
```

- 事件在 5526 ns 設 bit 3，`INT_ENABLE=0`，`irq` 保持 0：**`INT_STATUS` 不受 enable 影響**，enable 只決定要不要拉 `irq`。
- APB 寫入在 access phase 那個 edge 生效：6418 ns 寫 `INT_ENABLE`，6422 ns 那一行 `int_enable_q=8`、`irq=1`。`irq` 是組合邏輯，和 `int_enable_q` 同一行改變。
- 6438 ns 把其他 21 個 bit 都打開、只關 bit 3：`irq` 回到 0，證明 `irq` 只看 `INT_STATUS & INT_ENABLE`。
- 6498 ns 的 W1C：access phase 那一拍 `int_clr=000008` (`pwdata & PSTRB 遮罩`)，6502 ns `int_status_q=0`、`irq=0`。

同一個 test 的最後一段，TB 一邊連續送不支援的 FIXED 讀取 (每個 AR 握手都會設 bit 2)，一邊連續 W1C bit 2：

```
# dut.u_regs (int_set = 這一拍的事件，int_clr = 這一拍的 W1C)
      30438ns int_set=000004 int_clr=000000 int_status_q=000000 irq=0     (30438ns arid=0 的 AR 握手)
      30442ns int_set=000004 int_clr=000004 int_status_q=000004 irq=1     (同一拍：arid=1 的 AR 握手 + APB W1C bit 2)
      30446ns int_set=000004 int_clr=000000 int_status_q=000004 irq=1
```

30442 ns 那一個 edge 同時有「設」和「清」，結果仍然是 1：設定優先。log 的 `W1C of INT_STATUS in the AR handshake cycle of an unsupported read: 27 times` 就是這種拍的數量 (bind checker `a_int_set_wins` 每一拍都檢查)。

### 在波形上觀察

1. 被拒絕的寫入：AW 握手那一拍 `u_ob_wr.aw_rej != 0`，之後 `wstate=2` (W_DROP)，`wready` 照常、`wb_cnt` 不動；最後一拍 `sp_push=1`，3 拍後 `bvalid`。"2 req + wd (bridge -> TL requester)" 的 `req_valid` 和 "3 Link TX (DUT -> RC)" 的 `tx_sop` 都不會因為它而動。
2. 被拒絕的讀取：AR 之後下一拍 `u_ob_rd.a_nodata=1`、`a_resp` = 3 (miss) 或 2 (unsup)，R 很快就出來，每一拍 `rdata=0`，拍數 = `arlen+1`。
3. `INT_STATUS` 的位元在事件那一拍的下一行出現；`OB_ERR_*` 和它同一行更新 (如果 `VALID` 原本是 0)。
4. 讀取錯誤的 response 改變的位置一定是段的邊界 (UR、CTO、link abort) 或 TLP 的邊界 (poisoned)。例 3 的邊界在 beat 32 和 64，例 4 在 beat 16 和 32。
5. UR / CA / CRS 的 Cpl 在 `cpl_*` 上只有一拍 (`cpl_sop=cpl_eop=1`)；`c_term_resp` 在那一拍是 3 (UR) 或 2 (CA / CRS)。
6. Poisoned CplD：`err_poisoned` 一拍、`cpl_poisoned` 整個 TLP；`RRESP=SLVERR` 的拍數 = 該 CplD 的 Length。
7. `cto_valid` 之前，R channel 完全不動，即使後面的讀取資料早就到了。"5 cpl / cto (TL requester -> bridge)" 群組的 `u_ob_rd.rb_used` 是 reorder buffer 的佔用量：例 5 從 1490 ns 到 2682 ns 一直是 `038` (16 + 32 + 8 DW，空間在 MRd 送出前就預留)，逾時之後才開始一拍一拍變小。
8. `irq` 只在 `int_status_q & int_enable_q` 非 0 時為 1；W1C 那一拍的下一行 `int_status_q` 變 0，`irq` 同一行掉。

### 對應 RTL

- `rtl/axi/pcie_axi_ob_wr.sv:119-127`：AW 握手時 5.2 第 1–5 項的判斷與優先序 (`OB_EN` → burst → size → 4KB → ATU)。`:369`：被拒絕的 burst 載入時進 `W_DROP`。`:272`：只有 `W_DATA` 才做切段；`:343`：W buffer 的 push 在 `W_DATA` 的分支裡；`:346-349`：`W_DROP` 的最後一拍推一個無資料的 eob 項目。
- `rtl/axi/pcie_axi_ob_wr.sv:453-458`：`BRESP` 的選擇 (UNSUP → `SLVERR`、MISS → `DECERR`、link / BME 失敗 → `SLVERR`)。`:500-502`：`ev_unsup`、`ev_atu_miss`、`ev_not_ready`；`:505-522`：錯誤記錄 (同一拍「較舊的 burst 的 not-ready」優先)。
- `rtl/axi/pcie_axi_ob_arb.sv:93`：`A_IDLE` 遇到無資料的寫入項目直接 `ws_done`。
- `rtl/axi/pcie_axi_ob_rd.sv:251-252`、`:263-264`：被拒絕的 AR 變成 `arlen+1` 拍的 `nodata` 段，response 為 `DECERR` (miss) 或 `SLVERR`。`:274-275`：`nodata` / `term` 的段不交給 `ob_arb`，直接略過。
- `rtl/axi/pcie_axi_ob_rd.sv:319-326`：`c_term_resp`，CA / CRS → `SLVERR`，其他非 SC (UR、保留值) → `DECERR`。`:330`：`c_sts_term` (段還沒收完時才終止)。`:333-334`：只有 SC 且通過檢查的資料才寫入。
- `rtl/axi/pcie_axi_ob_rd.sv:404`：寫進 reorder buffer 的是 `{cpl_poisoned, cpl_data}`；`:413`：讀出時 bit 32 為 1 就是 `SLVERR`，否則 `OKAY`；終止段 (`p1_ram=0`) 用段的 `st_resp`、資料 0。
- `rtl/axi/pcie_axi_ob_rd.sv:353-355`：`t_hit = cto_valid && tm_v[cto_tag]`，`t_term` 只在段還沒收完時終止。`:512-526`：段的終止原因「第一個為準」(link down > `rs_reject` > Completion 錯誤 > CTO)。`:537-538`：`cpl_last` 或 `cto_valid` 清掉 tag map。
- `rtl/axi/pcie_axi_ob_rd.sv:577-589`：讀取路徑的各個事件 (`ev_cto = cto_valid`，所以 `OB_RD_CTO` 每次逾時都設)；`:607-642`：錯誤記錄的優先序 (link abort > not ready > Completion > CTO > AR 檢查)。
- `rtl/axi/pcie_tl_axi_top.sv:692-709`：各子模組的事件組成 `int_ev`；`:717-721`：寫入與讀取同一拍都有錯誤時，`OB_ERR_*` 記寫入的。
- `rtl/axi/pcie_axi_regs.sv:142-154`：`int_set` (子模組事件、`link_up` 的兩個邊緣、TL 的五條 `err_*`) 與 `int_clr` (`pwdata & PSTRB 遮罩`)；`:235`：`int_status_q <= (int_status_q & ~int_clr) | int_set`，設定優先就是這一行。
- `rtl/axi/pcie_axi_regs.sv:237-247`：`OB_ERR_*` 只在 `VALID=0` (或同一拍解鎖) 時記錄；`:245-246`：W1C `VALID` 需要 `pstrb[0]`。`:287`：`OB_ERR_INFO` 的讀值格式。`:323`：`irq = |(int_status_q & int_enable_q)`。
- `rtl/pcie_tl_rx.sv:590`：TL 收到 UR Completion 時設 `set_rcv_ur` (Received Master Abort，`rtl/pcie_tl_cfg_space.sv:135`)，不是 `err_ur`。`rtl/pcie_tl_top.sv:185`：`err_cpl_timeout = cto_valid`。

### 練習

**練習 1**：在你的 `pcie_axi_atu_miss_test` 波形上找 `awaddr=70000100` 的寫入。(a) 它收了幾個 W beat？最後一個 W 到 B 隔幾拍？(b) 這段期間 link 上有沒有 MWr？用兩種方法確認。(c) TB 讀回的 `OB_ERR_INFO` 是多少？逐欄位解碼。
<details><summary>答案</summary>

方法：在 "1 S_AXI write: AW / W / B" 數 `wvalid && wready` 的拍數，找 `bid=21` 的 `bvalid && bready`；在 "2 req + wd (bridge -> TL requester)" 看 `req_valid`，在 "3 Link TX (DUT -> RC)" 看有沒有 `tx_sop` 且 `tx_data[31:24]=40/60`；APB 找 `paddr=01c` 的讀取。
Verilator：8 拍 (1370–1478 ns，`awlen=7`)，B 在 1490 ns (3 拍：無資料 eob 項目進段佇列 → `ws_done` / `b_push` → B 佇列 → `bvalid`)。`req_valid` 一直是 0；`CNT_OB_MWR` 在 AW 之前和之後都是 0。`OB_ERR_INFO=00002123`：ID `0x0021`、CODE 2 (ATU miss)、IS_WRITE 1、VALID 1，`OB_ERR_ADDR=70000100`。這些值由 sequence 固定，VCS 上相同 (時間不同)。
</details>

**練習 2**：`atu_miss_test` 的後半段同時送了幾筆 miss 和幾筆正常的交易。miss 的位址是 `0x7000_0000`、`0x8002_0000`、`0x9000_4000`、`0xB000_0000`。(a) 用 A1 的 4 個 ATU 視窗說明 `0x8002_0000` 和 `0x9000_4000` 為什麼 miss。(b) `OB_ERR_INFO` 在 1686 ns 解鎖後，下一個被記下的是哪一筆？為什麼不是 2074 ns 那個 `awaddr=70000000` 的寫入？
<details><summary>答案</summary>

(a) 視窗 1 是 `0x8001_0000–0x8001_FFFF`，`0x8002_0000` 剛好在它的上限之後；視窗 2 是 `0x9000_0000–0x9000_3FFF` (16KB)，`0x9000_4000` 也剛好超過上限。這兩個位址是故意挑的「視窗邊緣外一個 page」。
(b) 在 "10 APB / interrupts" 加 `u_regs.ob_err_*`：Verilator 1718 ns 記下的是 `ID=8`、`70000000`、IS_WRITE 0，也就是 1714 ns AR 握手的 256 拍讀取 miss。它比寫入的 AW (2074 ns) 早：那筆寫入用 W_LONG_FIRST 模式，master 在 1714 ns 先把 `wvalid` 拉起來 (bridge 還沒拿到 AW，`wready` 合法地保持 0)，等了一段時間才送 AW。`OB_ERR` 只記「時間上第一個」被偵測到的錯誤，偵測點是 AW / AR 握手那一拍，和 sequence 呼叫的順序無關。VCS 上的空拍不同，但這一筆 AW 晚送的結構相同，結果應該一樣；如果不一樣，就看是哪一個握手先發生。
</details>

**練習 3**：`rd_ur_test` 的第三筆讀取是單拍 narrow 讀取 `araddr=800040a1`、`arsize=0`、`arid=43`。先預測 bridge 送出的 MRd (位址、Length、First / Last BE) 和 Host 回的 UR Cpl 的 Byte Count、Lower Address，再到波形驗證。這筆讀取的 `RRESP` 和 `OB_ERR_ADDR` 是多少？
<details><summary>答案</summary>

方法：視窗 0，`0x8000_40A1 → 0x1000_40A1`。MRd 的位址是 DW 對齊的 `0x1000_40A0`，Length 1；`arsize=0` 只讀 1 個 byte，`addr[1:0]=1`，First BE = `0010`，Length 1 時 Last BE = `0000`。Host 回 UR 時這個 Host 模型照讀取的算法填 BC / LA (L6 看過 DUT 自己也是這樣做)：BC = First BE `0010` 的 byte 數 = 1，LA = `{addr[6:2], 01}` = `0x21`。
Verilator：log `MRD tag=00 addr=00000000100040a0 len=1 be=0010/0000` (2818 ns)，`CPL sts=1 bc=1 tag=00 la=21 len=0` (3002 ns)。R 只有一拍 `rresp=3` (DECERR)。`OB_ERR_ADDR=800040a1` (單段讀取，段起點就是 `ARADDR`，保留 byte offset)，CODE 4、ID `0x43` (3026 ns)。這些值 VCS 上相同。
</details>

**練習 4**：`rd_cto_test` 的第二部分讓 Host 在 [RCB](learning_guide.md#g-rcb) 上切 Completion，但**扣住最後一個**。找第一筆 (`araddr=80007400`、128 拍、`arid=0`)：(a) 從 log 的 CplD (BC、Length) 算出 bridge 會先送出幾拍 `OKAY`、幾拍 `SLVERR`；(b) 量 MRd 的最後一拍到 `cto_valid` 的時間，確認落在 L7 說的範圍；(c) `OKAY` 的拍是在逾時之前還是之後送出的？
<details><summary>答案</summary>

(a) log：MRd tag 1 len 128 (3030 ns)；CplD bc=512 len=32、bc=384 len=32、bc=256 len=48，共 112 DW。最後一個 (BC=64，16 DW) 被扣住，所以 112 拍 `OKAY`、16 拍 `SLVERR`。log 的 `partial completion: 112 OKAY beats, 16 SLVERR` 也這樣印。
(b) `cto_valid` 在 4218 ns (`cto_tag=01`)，差 1188 ns = 297 cycle，在 (256, 320] 之內 (L = 256 cycle；再加掃描延遲上限是 352)。
(c) 之前。112 拍 `OKAY` 在 3310–4170 ns 已經送完 (邊收邊出)，逾時之後 4234–4306 ns 才送剩下的 16 拍 `SLVERR`。所以 master 必須把「burst 中任何一拍不是 OKAY」當成整個 burst 失敗，已經用掉的資料也要作廢。
VCS 上 Host 的切法 (32 / 32 / 48 或其他) 是隨機的，`OKAY` 的拍數會不同，但一定是「前面一串 OKAY、最後一個 CplD 的 DW 數是 SLVERR」。第三筆 (`80007c00`) 在 Verilator 上就是 96 / 32。
</details>

**練習 5**：在 `pcie_axi_irq_test` 找第 7 號事件 (`OB_RD_UR`，對 `0x8000_C000` 的 4 拍讀取)。(a) `INT_STATUS` 在哪一拍設起來？那一拍 `cpl_*` 上是什麼？(b) TB 依序寫 `INT_ENABLE = 00000080`、`003fff7f`、`00000080`，再 W1C `00000080`，預測每一步之後 `irq` 的值。(c) 如果軟體改成寫 `INT_STATUS = 00000080` 但 `pstrb = 0001`，bit 7 會被清掉嗎？`pstrb = 0010` 呢？
<details><summary>答案</summary>

(a) 方法：在 "5 cpl / cto (TL requester -> bridge)" 找 `cpl_status=1` 的那一拍，下一行 `int_status_q` 的 bit 7 變 1。Verilator：MRd 在 10106 ns (log)，Host 的 Cpl UR 經 TL 交給 bridge 是 10254 ns 那一拍 (`cpl_sop=cpl_eop=1`、`cpl_status=1`、`cpl_tag=00`)，10258 ns 那一行 `int_status_q=000080`。這時 `INT_ENABLE=0`，`irq` 保持 0。
(b) `00000080`：1；`003fff7f`：0 (bit 7 被關掉，其他 bit 都是 0)；`00000080`：1；W1C 後：0。Verilator：11146 ns `irq=1`、11166 ns `irq=0`、11218 ns `irq=1`、11230 ns `int_status_q=0`、`irq=0`。
(c) bit 7 在 byte 0，`pstrb=0001` 時 `int_clr = pwdata & {..., 8{pstrb[0]}}`，bit 7 會被清掉。`pstrb=0010` 時 byte 0 的遮罩是 0，bit 7 不會被清 (`pcie_axi_regs.sv:153`，附錄 C R-7)。這一題的 (c) 波形上看不到 (TB 都用 `pstrb=f`)，答案來自 RTL。
</details>

---

## A7. Link down 與 Bus Master Enable

**目標**:
- 知道 Stage 1 的 [TL](learning_guide.md#g-tl) 在 [`link_up=0`](learning_guide.md#g-link-up) 時做了什麼 (清空佇列、[Tag](learning_guide.md#g-tag) 表、預留量、[credit](learning_guide.md#g-credit)，截斷正在傳的 [TLP](learning_guide.md#g-tlp))，以及它**不會**做的事：不回 [Completion](learning_guide.md#g-cpl)、不給中止指示、`req_ready` 維持 0。
- 看懂 bridge 怎麼讓 [AXI](#g-axi4) 側永遠不會卡住：寫入用 [`link_fell`](#g-link-fell) (`kill_cnt`) 讓進行中的 [burst](#g-burst) 回 [`SLVERR`](#g-resp)，已經送出 [header](learning_guide.md#g-header) 的段一定把 payload 送完；讀取在 `link_up` 下降緣終止所有未完成的段，R 照樣送滿每一拍。
- 分清楚 `LINK_DOWN`、`LINK_UP`、`OB_WR_NOT_READY`、`OB_RD_NOT_READY`、`OB_RD_LINK_ABORT` 各自在什麼時候設。
- 在波形上看到 [early B](#g-early-b) 唯一偵測不到的窗口：B 已經回 `OKAY`，[MWr](learning_guide.md#g-mwr) 還在 TL 裡，這時 link 掉下，資料就丟了。
- 看懂 [Bus Master Enable](learning_guide.md#g-command) = 0 時為什麼不能等 `req_ready`，以及 bridge 的處理 (`SLVERR` + `NOT_READY`)。
- 知道 link 或 BME 恢復後不需要軟體介入，以及一個已知限制：link 跳動之後才到的舊 Completion 可能被當成新讀取的資料。

**跑法**:
```tcsh
cd sim
make -f Makefile.axi comp WAVES=1 COV=0
# 例 1、2、3：link_down_wr；例 4、5：link_down_rd；例 6：bme；練習 4：link_down_idle
make -f Makefile.axi run   TEST=pcie_axi_link_down_wr_test   SEED=1 VERB=UVM_MEDIUM
make -f Makefile.axi run   TEST=pcie_axi_link_down_rd_test   SEED=1 VERB=UVM_MEDIUM
make -f Makefile.axi run   TEST=pcie_axi_bme_test            SEED=1 VERB=UVM_MEDIUM
make -f Makefile.axi run   TEST=pcie_axi_link_down_idle_test SEED=1 VERB=UVM_MEDIUM
# 開波形 (其他 test 換 TEST=)
make -f Makefile.axi verdi TEST=pcie_axi_link_down_wr_test SEED=1
# link down 時 Host 忘掉幾筆讀取、總結
grep -E "AXI_LD_RD|AXI_HOST" pcie_axi_link_down_rd_test_1.log
# BME 關 (d0=00000002) / 開 (d0=00000006)
grep -E "CFGWR0.*reg=0x004" pcie_axi_bme_test_1.log
```

**先開哪些 Verdi 群組** (`sim/pcie_axi.rc`):
- "Clock / reset / link / irq"：`link_up`。每一個例子都先在這裡找 `link_up` 的下降緣。
- "1 S_AXI write: AW / W / B"、"6 S_AXI read: AR / R"：`bresp`、逐拍的 `rresp`。
- "1b Outbound write internals (segments, link_fell)"：`seg_cnt`、`inflight` (已收 [AW](#g-axi-channels)、還沒產生 B 的 burst 數)、`kill_cnt` (要失敗的最舊 burst 數)、`failed`、`hd_fail`。
- "2 req + wd (bridge -> TL requester)"：`req_valid/req_ready`、`wd_valid/wd_ready/wd_last`、`p_pending`。
- "3 Link TX (DUT -> RC)"、"4 Link RX (RC -> DUT)"：哪些 MWr / [MRd](learning_guide.md#g-mrd) 真的上了 link，[Host](learning_guide.md#g-rc) 回的 CplD。
- "5 cpl / cto (TL requester -> bridge)"：[`cpl_*`](#g-tl-if)、`u_requester.rsv_total`。
- "10 APB / interrupts"：`int_status_q`。
- "11 TL errors / configuration"：`cfg_bus_master_en`、`err_unexp_cpl`。
- 建議手動加入：
  - `tb_axi_top/dut/u_ob_arb`：`state cnt ok ws_drop rs_reject`。`state`：0 A_IDLE、1 A_HDR_W、2 A_DATA_W、3 A_FLUSH_W、4 A_HDR_R (`pcie_axi_ob_arb.sv:68`)。
  - `tb_axi_top/dut/u_ob_wr`：`ws_fail ws_done b_push ev_not_ready`。
  - `tb_axi_top/dut/u_ob_rd`：`ld_edge ld_hit ev_link_abort ev_not_ready err_code err_addr err_id`。
  - `tb_axi_top/dut/u_tl/u_requester`：`wr_bal drop_pl drop_hdr tag_busy`。

### 背景

**1. TL 在 link down 時做什麼** (架構書 9.3)

`link_up` 是 TL 的輸入，代表下面的 [Data Link Layer](learning_guide.md#g-dll) 已經 up、flow control 初始化完成。Stage 1 的課都在 `link_up=1` 之後進行；`link_up=0` 時 TL 會：
- 清空所有佇列：[requester](learning_guide.md#g-requester-completer) 的 P header / P data / [NP](learning_guide.md#g-non-posted) FIFO、RX buffer；三個 FSM 回 idle。
- 清除 Tag 表與 RX 預留量 (`rsv_total` 回 0，見 [L3](learning_guide.md#l3-completion-拆分-mps--rcb--byte-count--lower-address) 的預留公式)；credit 計數回初值 ([L5](learning_guide.md#l5-flow-control-credits))。
- `rx_ready=0`；正在送的 TX TLP 和正在交給應用端的 Completion 被截斷，沒有 EOP。
- `req_ready=0` ([L4](learning_guide.md#l4-requester-應用端發出-mwr--mrd-與-tag-管理)：`req_ready` 要求 `link_up && bus_master_en`)。
- **不會**再有任何 Completion，也**不會**產生「讀取被中止」的指示：架構書 R-04 要求應用端自己觀察 `link_up`。
- [Configuration Space](learning_guide.md#g-config-space) **不重置**：BME、[MPS](learning_guide.md#g-mps)、Bus / Device Number 都保留。PCIe 規定 [Endpoint](learning_guide.md#g-ep) 的 link 進入 DL_Down 時要視同 hot reset (非 sticky 的暫存器回預設值)，這個 IP 沒有做到，是架構書列出的已知缺口 [G-04](#g-doc-ids)。所以在這個 TB 裡 link 回來之後不需要重新[列舉](learning_guide.md#g-enumeration)，舊設定直接沿用。

MWr 的 header 和 payload 是兩個獨立的 channel (`req_*`、`wd_*`)。Link 掉下時 FIFO 被清空，可能「header 收了、payload 還沒收完」。TL 用 `wr_bal` = 已接受的 MWr header 數 − 已接受的 `wd_last` 數 來記帳，這個值不因 link down 清除。Link 掉下那一刻 `wr_bal > 0` 表示有 payload 欠著，TL 就把接下來送來的這麼多筆 payload 收下丟掉 (`drop_pl`，`wd_ready=1`，link 還 down 也照收)。所以應用端只要把開了頭的 payload 送完，就不會卡住。

**2. 為什麼「不卡住」是 bridge 的責任**

AXI 規定每一筆交易都要結束：寫入一定有 B，讀取一定有 `arlen+1` 拍 R。對 [SoC](#g-soc-noc) 來說，一個永遠不回來的 load 就是 CPU 卡死。TL 在 link down 時什麼都不回，所以 bridge 必須自己看 `link_up`，自己合成 response。三條規則：
1. **不等 `req_ready`**：link down 或 BME=0 時 TL 的 `req_ready` 永遠是 0。`ob_arb` 在拉 `req_valid` 之前先看 `ok = link_up && bus_master_en`，不成立就直接讓這一項失敗 (寫入：把段從 W buffer 丟掉；讀取：`rs_reject`)。在 `A_HDR_W` / `A_HDR_R` 等[握手](#g-handshake)的途中 `ok` 掉下，就把 `req_valid` 撤回。AXI 不允許 `VALID` 撤回，但 `req_*` 不是 AXI，TL 在握手之前什麼都不記，撤回是安全的。
2. **header 握手了就一定把 payload 送完**：`A_DATA_W` 不看 `link_up`，送滿 `req_len` 個 `wd`。TL 用 `wr_bal` 丟掉它。
3. **不等 link down 之後的 Completion**：`link_up` 下降緣那一拍，所有還沒收完的讀取段都終止，[tag map](#g-tag-map) 全部清掉。

**3. 寫入路徑** (spec 5.5、9.2，附錄 C W-4、W-8)

每個 burst 有一個 `link_fell` 旗標：從 AW 被接受到 B 產生之間，只要有任何一拍 `link_up=0`，這個 burst 就回 `SLVERR`，還沒送出的段全部丟掉。實作上用計數器：`inflight` = 已接受 AW、還沒產生 B 的 burst 數；`link_up=0` 的每一拍 `kill_cnt <= inflight`；每產生一個 B，`kill_cnt` 減 1。B 依 AW 的順序產生，所以「最舊的 `kill_cnt` 個 burst」就是 `link_fell` 成立的那些。

為什麼 link 恢復了還要讓它失敗？Link 可能在段 A 的 payload 傳到一半時掉下，又在段 B 的 header 之前恢復。TL 已經把 A 清掉，B 照常送出；如果只看「送 header 那一刻的 `link_up`」，這個 burst 會回 `OKAY`，但 A 的資料其實沒寫到 Host。

| Link 掉下時，這個 burst 的狀態 | Bridge 的動作 | BRESP |
|---|---|---|
| W 還在收 | 照收 (AXI 不能中止 burst)。之後關閉的段全部 flush (`A_FLUSH_W`，一拍丟一個 [DW](learning_guide.md#g-dw)) | `SLVERR` (例 1) |
| 段在 W buffer、header 還沒握手 | 該段與之後的段 flush | `SLVERR` |
| Header 已握手、payload 送到一半 | **繼續送完**這一段的 `len` 個 DW (TL 丟掉)，之後的段 flush | `SLVERR` (例 2) |
| 最後一段的 `wd_last` 已握手 (B 已產生) | 無法更正，MWr 可能被 TL 清掉 | 已經回了 `OKAY` (例 3) |
| Link 還 down 時才收到 AW | 段一送到 `ob_arb` 就 flush | `SLVERR` (練習 4) |

`OB_WR_NOT_READY` (bit 5) 和 [`OB_ERR_*`](#g-ob-err) (CODE 3) 在這個 burst **產生 B 的時候**設，一個 burst 只報一次，`OB_ERR_ADDR` = `AWADDR`。

**4. 讀取路徑** (spec 9.2，附錄 C RD-6、RD-13)

`link_up` 下降緣那一拍 (`ld_edge`)：所有「已配置、還沒終止、還沒收完」的資料段 (不論 MRd 送出了沒有) 都標成 `term`、`SLVERR`；tag map 全部清掉；有任何一段被終止就設 `OB_RD_LINK_ABORT` (bit 11)，`OB_ERR_*` 記最舊的那一段 (CODE 8)。已經收到的 DW 照原本的 response 輸出 (通常是 `OKAY`)。`link_up=0` 那幾拍上的 `cpl_*` 一律不收 (`c_fire = cpl_valid && link_up`)；TL 截斷 Completion 之後，下一個 TLP 一定從新的 `cpl_sop` 開始 (附錄 C RD-10)。

Link 還 down 的時候才配置的段，由 `ob_arb` 在要發 MRd 時 `rs_reject`，設的是 `OB_RD_NOT_READY` (bit 6) 而不是 link abort。R channel 不受 link 影響，每一個 AR 都照樣送滿 `arlen+1` 拍。

**5. Bus Master Enable**

Command register bit 2。PCIe 規定 BME=0 時，function 不可以發出 Memory / I/O 請求。BME 只管「DUT 當 requester」的方向：Host 對 [BAR0](learning_guide.md#g-bar) 的存取 ([A4](#a4-inbound-host-存取-bar0---m_axi)) 和已經送出的 MRd 的 Completion 都不受影響。這個 TL 在 BME=0 時 `req_ready=0`，連 MWr 也送不進去 ([L4](learning_guide.md#l4-requester-應用端發出-mwr--mrd-與-tag-管理))。

Bridge 的處理和 link down 用同一個 `ok` 判斷：寫入的段被 flush，該 burst 回 `SLVERR`、`OB_WR_NOT_READY`；之後同一個 burst 的段也一律 flush (`hd_fail`，直到這個 burst 的 B 產生)。讀取的段 `rs_reject`，`SLVERR`、`OB_RD_NOT_READY`。[WSTRB](#g-wstrb) 全為 0 的寫入沒有任何段，不需要送 MWr，所以 BME=0 也回 `OKAY`。

**6. 恢復**

Link 回來、或 BME 設回 1 之後，新的交易直接正常運作，bridge 不需要軟體做任何事 (TL 的設定也還在)。[`INT_STATUS`](#g-int-status-irq) 的 `LINK_DOWN` / `LINK_UP` 留著給軟體知道發生過 link down。依 spec 5.5，軟體看到 `LINK_DOWN` 應該假設最近已回 `OKAY` 的寫入可能沒有送達。

**7. 已知限制：link 跳動之後才到的舊 Completion** (spec 6.6，附錄 C TB-18、C.9 的 RTL 發現 4)

情境：bridge 送出 MRd (tag 0)，Host 還沒回，link 掉下又回來。TL 把 Tag 表清了，bridge 把這筆讀取以 `SLVERR` 結束。Link 回來之後：
- TL 從最小的 FREE tag 開始配 (`pcie_tl_requester.sv:82-97`)，下一個 MRd 很可能又是 tag 0。
- 如果舊的 Completion 在新的 MRd 之前到：TL 看到沒有 [outstanding](#g-outstanding) 的 tag 0，判成 [Unexpected](learning_guide.md#g-unexp-cpl)、丟掉 (`TL_UNEXP_CPL`)。沒有傷害 (例 5 就是這樣)。
- 如果舊的 Completion 在新的 MRd 之後到，而且 [Byte Count](learning_guide.md#g-byte-count) / [Lower Address](learning_guide.md#g-lower-address) 剛好符合新請求的預期：TL 把它交給 bridge，bridge 的檢查也通過，於是把**舊的資料**以 `OKAY` 送給 [master](#g-s-axi-m-axi)。

Bridge 只看得到 `cpl_tag`、Byte Count、Lower Address，分不出「這是 link 掉下之前那一個 tag 0 的回應」。要解決只能在 TL (例如 link down 之後不要立刻重用 tag) 或 Host 端 (link down 時丟掉排隊中的 TLP)，而 D-02 決定不修改 TL，所以列為已知限制。真實的 link 在 link down 時會把傳送中的 TLP 丟掉，所以這種情況主要出現在模擬模型裡；TB 的 Host 模型也因此在 link down 時「忘掉」所有還沒回的讀取，已排隊的 Completion 把 tag 的 bit 7:5 改成 `111`，讓 TL 一定判成 Unexpected (TB-18)。

### 真實例子

以下時間、位址、資料都來自 Verilator 跑 seed 1 的結果 (`clk` 週期 4 ns，列表的讀法見[怎麼使用](#怎麼使用)的「怎麼讀課文的列表」)。

**關於 VCS 上的數值**：這一課的 link down 時間點、長度、隨機 burst 的長度、Host 回 Completion 的延遲都是亂數，VCS 上一定不同，所以「link 掉下時哪幾段已經送出、哪幾個 DW 已經收到」會不一樣。相同的是結構與規則：例 3 是不是 `OKAY`、例 4 每個 ID 有幾拍 `SLVERR`，都可以用下面教的方法從你自己的波形推出來。由 sequence 固定的部分 (例 5 的 `araddr=8000f000`、`arid=9`，例 6 的 `80002000`、80 拍與 100 拍、ID `31` / `32` / `33`) 在 VCS 上相同。在 Verdi 裡：
- 先在 "Clock / reset / link / irq" 對 `link_up` 找下降緣，再看前後的 `awvalid && awready` / `arvalid && arready`。
- `pcie_axi_link_down_wr_test` 有 24 次 link down，依序循環 4 種狀態 (`it % 4`：0 W 還在收、1 段在 bridge 裡等、2 payload 送到一半、3 剛回 B)。例 1、2、3 用的是第 1、3、4 次 link down (第 0、2、3 輪)；第 2 次 (第 1 輪) 留給練習 2。
- BME：在 "11 TL errors / configuration" 找 `cfg_bus_master_en` 的下降緣。

#### 例 1：W 還在收的時候 link 掉下 (`pcie_axi_link_down_wr_test` 第 0 輪)

200 拍的寫入 `awaddr=a0100000` (視窗 3，轉成 `0x2_0010_0000`，MPS 256B → 4 段：64 / 64 / 64 / 8 DW)。

```
# s_if
      1334ns awvalid=1 awready=1 awid=0000 awaddr=a0100000 awlen=c7
      3618ns wvalid=1 wready=1 wlast=1                         (最後一拍)
      3810ns bvalid=1 bready=1 bid=0000 bresp=2
# link_if --change link_up
      1730ns link_up=0
      1958ns link_up=1
# dut.u_ob_wr --change (節錄)
      1338ns inflight=01 kill_cnt=00 failed=0 hd_fail=0 seg_cnt=0 ws_fail=0 ws_done=0 ws_drop=0 b_push=0
      1730ns inflight=01 kill_cnt=00 failed=1 hd_fail=0 seg_cnt=0 ws_fail=0 ...
      1734ns inflight=01 kill_cnt=01 failed=1 hd_fail=0 seg_cnt=0 ws_fail=1 ...
      2046ns inflight=01 kill_cnt=01 ... seg_cnt=1 ws_fail=1                (第 1 段關閉)
      2302ns inflight=01 kill_cnt=01 ... seg_cnt=1 ws_fail=1 ws_done=1 ws_drop=1
      3802ns inflight=01 kill_cnt=01 ... seg_cnt=1 ws_fail=1 ws_done=1 ws_drop=1 b_push=1 ev_not_ready=1
      3806ns inflight=00 kill_cnt=00 failed=0 hd_fail=0 seg_cnt=0 ws_fail=0 ...
# dut.u_ob_arb --change state
      2050ns state=3   2306ns state=0   2770ns state=3   3026ns state=0
      3514ns state=3   3770ns state=0   3774ns state=3   3806ns state=0
# req_if --change req_valid req_ready
      1730ns req_valid=0 req_ready=0
      1958ns req_valid=0 req_ready=1
# dut.u_regs
      1734ns int_status_q=000001
      1962ns int_status_q=000003
      3806ns int_status_q=000023 ob_err_vld_q=1 ob_err_wr_q=1 ob_err_code_q=3 ob_err_id_q=0000 ob_err_addr_q=a0100000
```

- 1730 ns `link_up=0`：`failed` 立刻變 1 (它包含 `!link_up`)，下一行 `kill_cnt = inflight = 1`。TL 的 `req_ready` 在 link down 期間是 0。
- W 照收：`wready` 不看 `link_up`，link down 期間 (1730–1958 ns) 也有 W 握手，200 拍一直收到 3618 ns。
- 第 1 段在 2046 ns 才關閉，這時 link 已經回來 (1958 ns)，但 `ws_fail=1` (`kill_cnt != 0`)，`ob_arb` 進 `A_FLUSH_W` (state 3)，一拍丟一個 DW，64 拍後 (2302 ns) `ws_done && ws_drop`。之後的 3 段也一樣。整個 burst 期間 `req_valid` 從來沒有拉起來，link 上沒有任何一個屬於它的 MWr。
- 最後一段 (8 DW) flush 完的 3802 ns `b_push=1`、`ev_not_ready=1`，B 在 3810 ns 回 `SLVERR`。`INT_STATUS`：1734 ns `LINK_DOWN` (bit 0)、1962 ns `LINK_UP` (bit 1)、3806 ns `OB_WR_NOT_READY` (bit 5)，合起來 `000023`。
- 恢復：下一筆寫入 (`awaddr=a0103000`，12 拍，`awid=5`，4158 ns) 回 `OKAY` (4350 ns)，MWr `0x2_0010_3000` [Length](learning_guide.md#g-length) 12 在 4422 ns 上 link，TB 讀回比對正確。

這個 test 從頭到尾沒有解鎖 `OB_ERR_*`，所以 `OB_ERR_ADDR` 一直停在第一個錯誤 `a0100000`。之後 25 個 `SLVERR` 的 burst 都只設 `INT_STATUS`。

#### 例 2：Payload 送到一半 link 掉下 (`pcie_axi_link_down_wr_test` 第 2 輪)

TB 先讓 link 端不收 TLP (`hold_tx`，`tx_ready` 保持 0)，再送 256 拍的寫入 (`awaddr=a0108000`，`awid=2`)，等到第 1 段的 payload 送到 1/4 到 3/4 之間時讓 link 掉下。

```
# req_if --when req_valid,req_ready
      9926ns req_wr=1 req_addr=0000000200108000 req_len=040
# dut.u_ob_arb --change state cnt (節錄)
      9926ns state=1 cnt=000
      9930ns state=2 cnt=000
      9994ns state=2 cnt=010           link 掉下時已送 16 個 DW
     10182ns state=2 ...
     10190ns state=0
     10194ns state=3                   第 2 段開始 flush
# dut.u_tl.u_requester --change
      9930ns link_up=1 wd_valid=1 wd_ready=1 wd_last=0 wr_bal=001 drop_pl=000 req_ready=1
      9994ns link_up=0 wd_valid=1 wd_ready=0 wd_last=0 wr_bal=001 drop_pl=000 req_ready=0
      9998ns link_up=0 wd_valid=1 wd_ready=1 wd_last=0 wr_bal=001 drop_pl=001 req_ready=0
     10098ns link_up=1 wd_valid=1 wd_ready=1 wd_last=0 wr_bal=001 drop_pl=001 req_ready=1
     10186ns link_up=1 wd_valid=1 wd_ready=1 wd_last=1 wr_bal=001 drop_pl=001 req_ready=1
     10190ns link_up=1 wd_valid=0 wd_ready=1 wd_last=0 wr_bal=000 drop_pl=000 req_ready=1
# dut.u_ob_wr (節錄)
     10186ns ws_done=1 ws_drop=0                 第 1 段：payload 送完 (TL 丟掉)
     10446ns ws_done=1 ws_drop=1                 第 2 段 flush
     10706ns ws_done=1 ws_drop=1                 第 3 段 flush
     10966ns ws_done=1 ws_drop=1 b_push=1 ev_not_ready=1
# s_if
     10686ns wlast=1
     10974ns bid=0002 bresp=2
```

- 9926 ns 第 1 段的 header 握手，`wr_bal` 變 1 (header 收了、`wd_last` 還沒收)。MWr 還沒有完整的 payload，TL 不會開始送 ([store-and-forward](#g-store-forward)，[A2](#a2-outbound-寫入-aww---mwr-wstrb-切段-mps-early-b))，所以 `tx_valid` 一直是 0。
- 9994 ns `link_up=0`：TL 的 FIFO 被清空 (`p_pending` 1 → 0)；`wd_ready` 掉一拍 (`drop_pl` 還沒載入)。下一拍 `drop_pl = wr_bal = 1`，`wd_ready=1`，TL 開始把剩下的 payload 收下丟掉。
- `ob_arb` 留在 `A_DATA_W`，不管 link，把 64 個 DW 送完 (10186 ns `wd_last`)。`drop_pl` 和 `wr_bal` 同時回到 0，TL 的記帳對齊了。如果 bridge 在這裡停下來不送，`drop_pl` 會一直是 1，link 回來之後下一個 MWr 的 payload 會被 TL 當成這一筆欠的 payload 丟掉，header 和 payload 從此錯開。
- 第 1 段的 `ws_done` 沒有 `ws_drop`，但這個 burst 的 `kill_cnt` 已經是 1，後面 3 段都 flush，B 回 `SLVERR`。link 上沒有出現 `0x2_0010_8000` 的 MWr。

#### 例 3：B 已經回 OKAY 之後 link 掉下 (`pcie_axi_link_down_wr_test` 第 3 輪)

240 拍的寫入 (`awaddr=a010c000`，`awid=3`) → 4 段：64 / 64 / 64 / 48 DW。

```
# req_if --when req_valid,req_ready
     12782ns req_addr=000000020010c000 req_len=040
     13046ns req_addr=000000020010c100 req_len=040
     13310ns req_addr=000000020010c200 req_len=040
     13574ns req_addr=000000020010c300 req_len=030
# req_if --when wd_valid,wd_ready,wd_last
     13766ns wd_last=1                            最後一段交給 TL
# s_if --when bvalid,bready
     13774ns bid=0003 bresp=0                     early B：OKAY
# LINK_MON (MWr 的最後一拍)
     13378000 MWR addr=000000020010c000 len=64
     13722000 MWR addr=000000020010c100 len=64
     14038000 MWR addr=000000020010c200 len=64
# link_if
     14038ns tx_valid=1 tx_ready=1 tx_eop=1 link_up=1
     14042ns tx_valid=0 tx_ready=0 tx_eop=0 link_up=0
# dut.u_tl.u_requester --change
     14042ns link_up=0 p_pending=1
     14046ns link_up=0 p_pending=0
```

- B 在 13774 ns 回 `OKAY`：4 段都已經交給 TL ([A2](#a2-outbound-寫入-aww---mwr-wstrb-切段-mps-early-b) 的 early B)。
- 這時 link 上只送完了前 2 個 MWr ([eop](learning_guide.md#g-sop-eop) 13378、13722 ns)。第 3 個在 14038 ns 送完，下一拍 link 就掉了。第 4 個 MWr (`0x2_0010_c300`，48 DW) 還在 TL 的 P 佇列裡 (`p_pending=1`)，14046 ns 被清掉，從來沒有上 link。
- Bridge 這時已經沒有任何辦法更正 `BRESP`。軟體唯一的線索是 `INT_STATUS.LINK_DOWN`。這就是 spec 5.5 / 9.2 寫的「唯一偵測不到的窗口」，也是 early B 的代價。TB 的 [outbound](#g-outbound-inbound) scoreboard 把這種 DW 記成「EITHER」(可能寫到、也可能沒寫到)。

#### 例 4：Link 掉下時 4 個讀取在進行中 (`pcie_axi_link_down_rd_test` 第 0 輪)

[`CTRL.MRRS`](#g-ctrl-mrrs) 設成 128B (32 DW)，Host 回 Completion 的延遲是 20–200 cycle。4 個 AR 被切成 8 個 MRd：

| AR | `araddr` / 拍數 | MRd (tag：Length) | link 掉下前收到的 CplD |
|---|---|---|---|
| `arid=0` (1346 ns) | `80008000` / 7 | 0：7 | 無 |
| `arid=1` (1374 ns) | `80008200` / 48 | 1：32、2：16 | 無 |
| `arid=2` (1382 ns) | `80008400` / 51 | 3：32、4：19 | tag 3 (1654 ns) |
| `arid=3` (1410 ns) | `80008600` / 88 | 5：32、6：32、7：24 | tag 7 (1954 ns)、tag 6 (2634 ns 進 link，見下) |

```
# link_if --change link_up
      2710ns link_up=0
      2794ns link_up=1
# req_if --when cpl_valid (tag 6 的 CplD 交給 bridge)
      2654ns cpl_sop=1 cpl_eop=0 cpl_tag=06 cpl_last=0
      ...
      2710ns cpl_sop=0 cpl_eop=0 cpl_tag=06 cpl_last=0      (這一拍 link_up=0，bridge 不收)
# dut.u_ob_rd
      2710ns ld_edge=1 ev_link_abort=1 err_addr=80008000 err_id=0000 ld_hit=77
# dut.u_regs
      2714ns int_status_q=000801 ob_err_vld_q=1 ob_err_code_q=8 ob_err_id_q=0000 ob_err_addr_q=80008000
      2798ns int_status_q=000803
# s_if --when rvalid,rready (連續相同 ID / RRESP 的拍合併)
      rid=0  SLVERR  7 拍 (2726ns 起)
      rid=1  SLVERR 48 拍 (2754ns 起)
      rid=2  OKAY   32 拍 (2986ns 起)    tag 3
      rid=2  SLVERR 19 拍 (3154ns 起)    tag 4
      rid=3  SLVERR 32 拍 (3234ns 起)    tag 5
      rid=3  OKAY   14 拍 (3390ns 起)    tag 6 的前 14 個 DW
      rid=3  SLVERR 18 拍 (3458ns 起)    tag 6 的後 18 個 DW
      rid=3  OKAY   24 拍 (3542ns 起)    tag 7
```

- `ld_hit=77` (8 個段中的第 0、1、2、4、5、6 段)：tag 3 和 tag 7 的段已經收完，不受影響；其他 6 段在 2710 ns 那一拍全部終止。`OB_ERR_*` 記最舊的段 (`arid=0`，`80008000`)。`INT_STATUS`：`OB_RD_LINK_ABORT` + `LINK_DOWN` = `000801`，link 回來後加 `LINK_UP` = `000803`。
- Tag 6 的 CplD 已經完整進了 link (2634 ns eop)，但 TL 是 store-and-forward，2654 ns 才開始交給 bridge，一拍一個 DW。2710 ns link 掉下，TL 把它截斷 (沒有 `cpl_eop`)，bridge 只收到 14 個 DW (2654–2706 ns)。這 14 個 DW 照常以 `OKAY` 輸出，後面 18 拍 `SLVERR`。
- R 從 2726 ns 開始送，那時 link 還是 down 的 (2710–2794 ns)：bridge 不需要 link 就能把每一個 AR 送完。`arid=2` 的前 32 拍資料 1654 ns 就到了，但要排在 `arid=0`、`1` 後面 (R 依 AR 順序)，`arid=0` 的段一直沒有資料，直到 link down 終止它，R 才開始動。
- Host 模型在 2710 ns 印出 `link down: 5 reads forgotten`：tag 0、1、2、4、5 (tag 6 它已經回了)。

#### 例 5：Link 回來之後才到的舊 Completion (`pcie_axi_link_down_rd_test` 最後一段)

Test 讓 Host 改成手動模式，收下 MRd 但先不回；接著讓 link 掉下 20 cycle；link 回來之後才把 Completion 送出去。

```
# s_if --when arvalid,arready
      35766ns arid=0009 araddr=8000f000 arlen=0f
# link_if --when tx_valid,tx_ready (MRd tag 0)
      35786ns tx_sop=1 tx_data=00000010   35790ns 010000ff   35794ns 1000f000
# link_if --change link_up
      35806ns link_up=0        35886ns link_up=1
# dut.u_ob_rd / u_requester
      35806ns ld_edge=1 ev_link_abort=1 err_code=8 err_addr=8000f000 err_id=0009
      35810ns rsv_total=0000   (35806ns 那一行還是 0018)
# s_if --when rvalid,rready
      35822ns rid=0009 rresp=2 rlast=0 rdata=00000000
      ...
      35890ns rid=0009 rresp=2 rlast=1 rdata=00000000
# link_if --when rx_valid,rx_ready (Host 在 link 回來之後才回)
      36746ns rx_sop=1 rx_data=4a000010   36750ns 00000040   36754ns 01000000   ... 36818ns eop
# dut.u_tl.u_rx.state / tgt_if
      36838ns state=8 (S_DROP)  err_unexp_cpl=1
# dut.u_regs
      36842ns int_status_q=040843
# 接著的新讀取
      37250ns arid=000a araddr=8000f000 arlen=0f
      37278000 DUT -> RC : MRD tag=00 addr=000000001000f000 len=16       (LINK_MON)
```

- `rsv_total` 在 link down 時從 `0x18` 變 0：TL 為這個 16 DW 的 MRd 預留了 `16 + 4 × (ceil(16/16) + 1)` = 24 DW (L3 的預留公式)，link down 一起清掉。
- R 的 16 拍 `SLVERR` 在 35822–35890 ns，大部分在 link 還 down 的期間就送完了。
- Host 的 CplD：tag 0、BC = `0x40` = 64、LA = 0、Length 16。TL 的 Tag 表已經清了，tag 0 不是 outstanding，判成 Unexpected，丟掉 (`S_DROP`)，`INT_STATUS` bit 18 `TL_UNEXP_CPL`。
- 新的讀取 37278 ns 的 MRd **又是 tag 0**、同一個位址、同樣 16 DW，它預期的 Completion 正好是 BC 64、LA 0。舊的 CplD 只要再晚約 460 ns (eop 落在 37278 ns 之後)，就會被 TL 交給 bridge、通過 bridge 的檢查，以 `OKAY` 回給 master。這次的資料剛好相同 (同一個位址、Host 記憶體沒有變)，但如果中間有人寫過那個位址，master 就會拿到舊資料。這就是背景 7 的已知限制。

#### 例 6：Bus Master Enable = 0 (`pcie_axi_bme_test`)

```
# LINK_MON：RC 寫 Command = 0x0002 (MSE=1、BME=0)
      1338000 RC -> DUT : CFGWR0 tag=09 bdf=01:00.0 reg=0x004 be=1111 d0=00000002
# tgt_if --change cfg_bus_master_en / req_if
      1366ns cfg_bus_master_en=0        1366ns req_ready=0
# 寫入：80 拍，MPS 256B → 64 + 16 DW 兩段
      1458ns awid=0031 awaddr=80002000 awlen=4f
      1722ns u_ob_wr.seg_cnt=1         1786ns seg_cnt=2
      1726ns u_ob_arb.state=3 (flush 64 DW)      1978ns ws_done=1 ws_drop=1
      1982ns hd_fail=1                           1986ns state=3 (flush 16 DW)
      2046ns ws_done=1 ws_drop=1 b_push=1 ev_not_ready=1
      2054ns bid=0031 bresp=2
      2050ns int_status_q=000020 ob_err_vld_q=1 ob_err_wr_q=1 ob_err_code_q=3 ob_err_id_q=0031 ob_err_addr_q=80002000
# 讀取：100 拍，MRRS 512B → 1 段
      2102ns arid=0032 araddr=80002000 arlen=63
      2110ns u_ob_arb.rs_reject=1  u_ob_rd.ev_not_ready=1 err_code=3 err_addr=80002000
      2114ns int_status_q=000060
      2126ns..2634ns rid=0032 rresp=2 (100 拍，rdata=0，最後一拍 rlast=1)
# WSTRB 全 0 的寫入
      2682ns awid=0033 awaddr=80002400 awlen=03      (4 拍 wstrb=0)
      2714ns bid=0033 bresp=0
# BME 打開
      2798000 RC -> DUT : CFGWR0 tag=0a reg=0x004 d0=00000006
      2826ns cfg_bus_master_en=1
      2898000 DUT -> RC : MRD tag=00 addr=0000000010003000 len=17     (BME 打開後 bridge 發出的第一個請求)
```

- BME=0 的整段期間 (1366–2826 ns)，TL 的 `req_ready=0`，bridge 也從來沒有拉 `req_valid` (`ob_arb` 的 `ok=0`)。如果 bridge 傻傻地拉著 `req_valid` 等 `req_ready`，這個 burst 會一直卡著，後面的 burst 也全部卡住。
- 寫入：第 1 段 flush 完 (1978 ns) 設 `hd_fail`，第 2 段也直接 flush；B 回 `SLVERR`，`OB_WR_NOT_READY` (bit 5)。
- 讀取：段一交給 `ob_arb` 就 `rs_reject`，100 拍全部 `SLVERR`，`OB_RD_NOT_READY` (bit 6)。
- WSTRB 全 0 的 4 拍寫入沒有任何段 (ZERO 拍不寫，A2)，只有一個無資料的 eob 項目，不需要送 MWr，所以回 `OKAY`。
- BME 打開之後 bridge 發出的第一個請求是 2898 ns 的 MRd：BME 關閉期間 link 上沒有任何 bridge 發出的請求。DUT 在 1378 ns 仍然送出了回應 [CfgWr0](learning_guide.md#g-cfg) 的 Cpl，因為 BME 只管請求，不管 Completion。之後 TB 在流量進行中把 BME 關、開三次，每一個 burst 都正常結束 (`OKAY` 或 `SLVERR`)，最後的寫入 / 讀取回 `OKAY`。

### 在波形上觀察

1. `link_up` 下降的那一拍，`u_ob_wr.failed` 同一行變 1，下一行 `kill_cnt` = `inflight`。`kill_cnt` 只在產生 B 時減 1，所以 link 回來之後它仍然維持，直到那些 burst 的 B 都出去。
2. `kill_cnt != 0` 期間關閉的段，`u_ob_arb.state` 走 `0 → 3 → 0`，在 state 3 停留的拍數 = 該段的 DW 數；`req_valid` 不會拉起來。
3. Header 已握手的段：link 掉下時 `u_ob_arb.state` 停在 2，`wd_valid` 一直是 1；TL 的 `wd_ready` 只掉一拍，之後 `drop_pl` 非 0、`wd_ready=1`，直到 `wd_last`。
4. 寫入的 `OB_WR_NOT_READY` 在 B 產生時才設 (例 1 是 link 掉下後 2 us)；讀取的 `OB_RD_LINK_ABORT` 在 `link_up` 下降緣的下一行就設。
5. 從 `link_up` 掉下的下一行起，TL 的 `rsv_total` 是 0、`p_pending` 是 0、`tx_valid` 是 0 (例 5 的 35806 ns 那一行 `rsv_total` 還是 `0018`，例 3 的 14042 ns 那一行 `p_pending` 還是 1)。`cpl_valid` 只可能在 `link_up` 剛掉下的那一拍還是 1 (例 4 的 2710 ns)，bridge 用 `c_fire = cpl_valid && link_up` 把它擋掉；之後就不會再出現。
6. R channel 在 link down 期間照樣有 `rvalid && rready`；被終止的段 `rdata=0`、`rresp=2`。
7. Link 回來之後第一個 MRd 的 tag 從 0 開始 (`LINK_MON` 的 `tag=00`)，和 link down 之前用到哪個 tag 無關。
8. `cfg_bus_master_en=0` 期間 "2 req + wd (bridge -> TL requester)" 的 `req_ready` 一直是 0，`req_valid` 也一直是 0。

### 對應 RTL

- `rtl/pcie_tl_requester.sv:149-151`：`req_ready` 要求 `link_up && bus_master_en` (例外：link down 後要丟掉的 MWr header)。`:163-178`：`wr_bal` 記帳，`link_up=0` 時載入 `drop_pl` / `drop_hdr`。`:181-198`：三個 FIFO 都以 `clr(!link_up)` 清空。`:200`：`wd_ready = drop_pl_now || (link_up && !pd_full)`。
- `rtl/pcie_tl_requester.sv:316-320`：link down 時 `rsv_total` 清 0、所有 tag 回 `TS_FREE`。`:82-97`：Tag 從最小的 FREE tag 開始配。`rtl/pcie_tl_rx.sv:114`：`rx_ready = link_up && ...`。`rtl/pcie_tl_rx.sv:327-329`：Completion 只有在 `tag_outstanding` 時才算 expected，否則是 Unexpected。
- `rtl/axi/pcie_axi_ob_arb.sv:76`：`ok = link_up && bus_master_en`。`:92-103`：`A_IDLE` 在 `ws_fail || !ok` 時進 `A_FLUSH_W`，讀取在 `!ok` 時 `rs_reject`。`:104-112`：`A_HDR_W` 等握手途中 `!ok` 就撤回並 flush。`:113-122`：`A_DATA_W` 不看 `link_up`，送滿 `ws_len` 個 `wd`。`:123-131`：`A_FLUSH_W` 一拍丟一個 DW，結束時 `ws_done && ws_drop`。`:132-140`：`A_HDR_R` 同樣可以 `rs_reject`。`:170-173`：`req_valid = ok`。
- `rtl/axi/pcie_axi_ob_wr.sv:448-451`：`b_push`、`inflight_n`、`failed = kill_cnt != 0 || !link_up || hd_fail`、`ws_fail`。`:468-469`：`link_up=0` 時 `kill_cnt <= inflight_n`，每個 B 減 1。`:470-471`：`hd_fail` (同一個 burst 有段被丟掉之後，後面的段也丟)。`:456`：`failed || ws_drop` → `SLVERR`。`:502`：`ev_not_ready` 在 B 產生時。
- `rtl/axi/pcie_axi_ob_rd.sv:235`：`ld_edge = link_up_q && !link_up`。`:298`：`c_fire = cpl_valid && link_up`，link down 的拍上的 Completion 不收。`:360-364`：`ld_hit` (已配置、沒有 `nodata`、沒有終止、`rcv < len`)。`:513-515`：下降緣終止段、`SLVERR`。`:534-535`：tag map 全清。`:581`：`ev_not_ready = rs_reject && !ld_edge`。`:587`：`ev_link_abort`。`:592-605`：`OB_ERR_*` 記最舊的被終止段。
- `rtl/axi/pcie_axi_regs.sv:146-147`：`LINK_DOWN` / `LINK_UP` 由 `link_up` 的邊緣產生。

### 練習

**練習 1**：在你的 `pcie_axi_link_down_wr_test` 波形上找第 1 次 link down (第 0 輪，W 還在收)。(a) 那一刻 `inflight` 和 `kill_cnt` 各是多少？(b) 這個 burst 被切成幾段？每一段在 `u_ob_arb` 的 state 3 停留幾拍？(c) link 上有沒有出現這個 burst 的 MWr？`BRESP` 是什麼？ 接著找第 2 次 link down (第 1 輪：TB 停住 `tx_ready`，連續送 3 個寫入)。(d) link 掉下時 `inflight` 是多少？`kill_cnt` 變成多少？(e) 這一輪 3 個寫入的 `BRESP` 各是什麼？如果其中有 `OKAY` 的 (Verilator 上是 `awid=2`)，為什麼它沒有被判成 `link_fell`？
<details><summary>答案</summary>

方法：`link_up` 下降緣那一行看 "1b Outbound write internals (segments, link_fell)" 的 `inflight`，下一行看 `kill_cnt`；`awlen+1` 拍全 FULL、MPS 256B，段長是 64, 64, ..., 剩下的；state 3 的拍數 = 段的 DW 數。
(a)～(c) Verilator：`inflight=1`、`kill_cnt` 0 → 1 (1730 → 1734 ns)。200 拍 → 64 / 64 / 64 / 8，state 3 依序停 64、64、64、8 拍。`req_valid` 一直是 0，link 上沒有 `0x2_0010_xxxx` 的 MWr，B 3810 ns `SLVERR`。VCS 上 link 掉下的時間不同。這一輪 sequence 在 AW 之後 20–150 拍就讓 link 掉下，而 200 拍、帶隨機空拍的 W 至少要 200 拍才收得完，所以 link 通常在 W 收完之前就掉下，結果是全部 flush、`SLVERR`。如果你的波形上第 1 段已經開始送 (state 1 → 2)，就對照例 2 的情況。
(d)、(e) 的方法：同 (a)，再對每一個 `bid` 看 `bresp`，並比較它的 AW 握手時間和 `link_up` 下降緣的先後。
(d)、(e) Verilator：link 5130–5346 ns 掉下，`inflight=2` (4734 ns 的 `awid=0` 和 4742 ns 的 `awid=1`)，5134 ns `kill_cnt=2`。`bid=0` 5794 ns `SLVERR`、`bid=1` 6378 ns `SLVERR`、`bid=2` 6882 ns `OKAY`。`awid=2` 的 AW 在 6106 ns 才握手，那時 link 早就回來了，它不在 link down 那一刻的 `inflight` 裡，所以不算 `link_fell`。`kill_cnt` 只算「link 為 0 的那些拍上已經接受 AW 的 burst」。VCS 上的長度與時間會不同，所以 3 筆裡哪幾筆是 `SLVERR` 可能不一樣，判斷方法相同：AW 在 `link_up` 下降緣之前被接受、B 在那之後才產生的 burst 回 `SLVERR`；AW 在 link 回來之後才被接受的 burst 不受影響。
</details>

**練習 2**：在你的波形上找第 4 次 link down (第 3 輪，剛回完 B)。B 回了什麼？link 掉下時，這個 burst 的 MWr 有幾個已經完整上了 link？其他的 MWr 去哪了？軟體可以從哪裡知道這件事？
<details><summary>答案</summary>

方法：找 `link_up` 下降緣之前最近的 `bvalid && bready`；在 "3 Link TX (DUT -> RC)" 數那之前的 MWr `tx_eop`；看 TL 的 `p_pending` 在 link 下降緣有沒有從 1 變 0。
Verilator：`bid=3` 13774 ns `OKAY`。4 個 MWr 中 3 個上了 link (eop 13378、13722、14038 ns)，第 4 個 (`0x2_0010_c300`，48 DW) 在 TL 的 P 佇列裡，14042 ns link 掉下，14046 ns `p_pending` 變 0，被清掉了。`BRESP` 已經是 `OKAY` 無法更正，軟體只能從 `INT_STATUS.LINK_DOWN` 推斷「最近的寫入可能沒送達」，需要時用讀取確認 ([A5](#a5-ordering-與-flush-read))。VCS 上的時間點不同：sequence 在 B 之後等 0–6 拍的隨機時間，`link_bounce` 再等目前這個 TLP 送完 (在 TLP 邊界才讓 link 掉下)，所以丟掉的 MWr 數可能是 0 到 burst 的最後幾個，要在你的波形上重新數。
</details>

**練習 3**：在 `pcie_axi_link_down_rd_test` 找第 1 次 link down (第 0 輪的 4 個讀取)。只用 "3 Link TX (DUT -> RC)" 的 MRd、"4 Link RX (RC -> DUT)" / "5 cpl / cto (TL requester -> bridge)" 的 CplD，以及 `link_up` 下降緣的時間，預測每一個 [`rid`](#g-axi-id) 的 `RRESP` 序列 (幾拍 OKAY、幾拍 SLVERR，依序)，再到 "6 S_AXI read: AR / R" 驗證。哪一段最容易預測錯？
<details><summary>答案</summary>

方法：MRRS 128B，每個 AR 依 32 DW 切段；每一段要看 link 掉下之前 bridge 收到幾個 DW (看 `cpl_valid && cpl_tag` 的拍數，只算 `link_up=1` 的拍)：收滿的段全 `OKAY`，一個都沒收到的段全 `SLVERR`，收到一部分的段前面 `OKAY`、後面 `SLVERR`。
Verilator：`rid=0` 7 SLVERR；`rid=1` 48 SLVERR；`rid=2` 32 OKAY + 19 SLVERR；`rid=3` 32 SLVERR + 14 OKAY + 18 SLVERR + 24 OKAY。最容易錯的是 tag 6：它的 CplD 在 2634 ns 已經完整進了 link，只看 "4 Link RX (RC -> DUT)" 會以為 32 拍都 `OKAY`；但 TL 2654 ns 才開始交給 bridge，link 在 2710 ns 掉下時只交了 14 個 DW。所以要看 `cpl_*`，不能只看 `rx_*`。
</details>

**練習 4**：跑 `pcie_axi_link_down_idle_test`。這個 test 讓 link 掉下很久 (4000 cycle)，在 link 還 down 的時候送一個 64 拍的寫入和一個 200 拍的讀取。(a) 預測 `BRESP`、`RRESP`，以及 `INT_STATUS` 依序出現的值。(b) 讀取的 `OB_ERR_INFO.CODE` 是 3 還是 8？為什麼？
<details><summary>答案</summary>

(a) 方法：link 已經 down，`ok=0`：寫入的段一送到 `ob_arb` 就 flush (link 一直沒回來，`kill_cnt` 也非 0)，B `SLVERR`；讀取的 2 段 (MRRS 512B → 128 + 72) 一送到 `ob_arb` 就 `rs_reject`，200 拍全 `SLVERR`。Verilator：link 1334–17334 ns down；`awid=1` (1390 ns) 的 B 1942 ns `SLVERR`；`arid=2` (1994 ns) 的最後一拍 3006 ns `SLVERR`。`INT_STATUS`：1338 ns `000001` (LINK_DOWN) → 1938 ns `000021` (+ OB_WR_NOT_READY) → 2006 ns `000061` (+ OB_RD_NOT_READY) → 17338 ns `000063` (+ LINK_UP)。link 回來之後的寫入 / 讀取回 `OKAY` (B 18342 ns、R 最後一拍 19390 ns)。
(b) 3 (not ready)。Link abort (8) 只給「`link_up` 下降緣那一拍已經存在、還沒收完」的段；這兩段是 link 已經 down 之後才配置的，由 `rs_reject` 結束 (附錄 C RD-6、RD-13)。Verilator：`OB_ERR_INFO` 記 `ID=2`、`80009000`、CODE 3 (2006 ns)。這些值由 sequence 固定，VCS 上相同 (時間不同)。
</details>

**練習 5**：在 `pcie_axi_bme_test` 的後半段，TB 一邊送 60 個隨機的寫入 / 讀取，一邊把 BME 關、開三次。挑一個 BME=0 期間正在進行的寫入 burst，從它的段被 `ob_arb` 處理的時間，判斷它的 `BRESP` 應該是什麼，再驗證。為什麼同一個 burst 裡，前面的段送出去了、後面的段被丟掉時，回的是 `SLVERR`？Host 那邊會看到什麼？
<details><summary>答案</summary>

方法：找 `cfg_bus_master_en` 的下降緣與上升緣 (log 的 `CFGWR0 ... reg=0x004 d0=00000002` / `00000006`)。對這段期間的寫入，看它每一段在 `u_ob_arb` 是走 state 1 → 2 (送出) 還是 state 3 (flush)：只要有一段 flush (`ws_drop`)，`hd_fail` 就讓同一個 burst 後面的段也 flush，`BRESP=SLVERR`；所有段都在 BME=1 時送出就是 `OKAY`。Verilator 的 BME=0 期間在 log 5062000 → 7050000、7582000 → 8062000、10518000 → 12274000 (ps) 這三段。
前面的段已經以 MWr 送到 Host，資料已經寫進去了，後面的段沒有寫。AXI 的 `SLVERR` 本來就不保證「什麼都沒寫」(spec 5.5)，它的意思是「這個 burst 沒有完整完成」。Host 那邊看到的是一部分位址被寫了新值、一部分還是舊值；TB 的 scoreboard 把這些 DW 記成 EITHER。VCS 上 BME 切換的時間是隨機的，挑到的 burst 不同，判斷方法相同。
</details>
