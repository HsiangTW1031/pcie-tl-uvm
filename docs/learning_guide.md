# PCIe Transaction Layer 學習指南 — Stage 1：從波形學 protocol

這份指南用這個 repo 的 IP 和它的 UVM 環境，帶你在 Verdi 波形上一步一步看懂 PCIe [Transaction Layer](#g-tl) (TL)。手邊沒有 PCI-SIG spec 也能讀：每一課要用到的欄位和規則，都在課文的「背景」裡交代，並註明這個 IP 和真實 PCIe 裝置不同的地方。

每一課的例子，都是從實際模擬抓出來的 [TLP](#g-tlp)，逐 bit 解碼；課文經過兩輪獨立查核，比對對象是 RTL 和波形。

## 怎麼使用

1. 先編譯一次有波形的版本（之後每課只要 `make run` 和 `make verdi`）：

   ```bash
   cd sim
   make clean
   make comp WAVES=1 COV=0
   ```

2. 每一課開頭的「跑法」給出該課的 test。`VERB=UVM_MEDIUM` 會在 log 印出每一個 TLP 的摘要（`LINK_MON` 那幾行），用來在波形上找時間點。
3. `make verdi TEST=<test> SEED=1` 會自動載入 `sim/pcie_tl.rc` 的 10 個訊號群組，各課的「先開哪些 Verdi 群組」用的就是這些群組名稱。
4. 先自己在波形上做「練習」，再展開「答案」對照。
5. 課文裡的專有名詞，在每一課第一次出現時會連到 [名詞速查](#名詞速查)。看完定義後按瀏覽器的「上一頁」(Back 鍵，Windows 上是 Alt+←) 就能回到原來讀的位置。

**關於數值**：課文裡的時間、位址、資料，是在 Verilator 上用 seed 1 跑出來的。在 VCS 上，即使同樣是 `SEED=1`，亂數序列也不同，所以時間和隨機欄位（位址、長度、資料、backpressure 的空拍）會不一樣。不過 TLP 的結構、欄位的意義、計算方法都一樣。少數值是由 sequence 固定的（例如 [enumeration](#g-enumeration) 的 Bus 號碼和 [BAR0](#g-bar) 位址），在 VCS 上也會相同，課文裡會特別註明。找不到對應的交易時，用課文教的方法搜尋：例如在 `rx_sop=1` 那一拍看 `rx_data[31:24]` 的 [Fmt/Type](#g-fmt-type)。

## 課程順序

| 課 | 主題 | Test | 學到什麼 |
|---|---|---|---|
| [L1](#l1-configuration-與-enumeration) | Configuration 與 Enumeration | `pcie_tl_enum_test` | [CfgRd0/CfgWr0](#g-cfg)、[Cpl/CplD](#g-cpl)、[BDF](#g-bdf) 擷取、BAR sizing、[Command](#g-command) / [Device Control](#g-devctl) |
| [L2](#l2-completer-rc-讀寫-bar0-mwr--mrd--cpld) | [Completer](#g-requester-completer)：[RC](#g-rc) 讀寫 BAR0 | `pcie_tl_rc_mem_test` | [MWr](#g-mwr) ([posted](#g-posted))、[MRd](#g-mrd) → CplD、[3DW](#g-header)/4DW header、[Byte Enable](#g-be)、target 介面 |
| [L3](#l3-completion-拆分-mps--rcb--byte-count--lower-address) | Completion 拆分 | `pcie_tl_mps128_test` | [MPS](#g-mps)、[RCB](#g-rcb)、[Byte Count](#g-byte-count)、[Lower Address](#g-lower-address) 的計算 |
| [L4](#l4-requester-應用端發出-mwr--mrd-與-tag-管理) | Requester 與 [Tag](#g-tag) | `pcie_tl_app_dma_test` | 應用端介面 → TLP、Tag、Requester ID、completion 回到應用端 |
| [L5](#l5-flow-control-credits) | [Flow Control](#g-credit) | `pcie_tl_fc_stress_test` | 6 種 credit、limit / consumed 的 modulo 計算、credit 不足時的停頓 |
| [L6](#l6-錯誤處理-ur--malformed--poisoned) | 錯誤處理 | `pcie_tl_ur_test`、`pcie_tl_err_test`、`pcie_tl_poison_test` | [UR](#g-ur)、[Malformed](#g-malformed)、[Poisoned](#g-poisoned) (EP) 的處理方式與錯誤訊號 |
| [L7](#l7-completion-timeout) | [Completion Timeout](#g-cto) | `pcie_tl_cpl_timeout_test` | Timeout 範圍設定、tag 的生命週期、逾時後才到的 completion |

建議照順序讀。L1、L2 是基礎，L3 要先懂 L2 的 CplD，L5 用到 L2 和 L4 的 TLP 長度，L7 要先懂 L4 的 tag。

## 名詞速查

課文中每一課第一次出現的專有名詞都連到這裡。每一條只做簡短說明，細節請點最後的「詳見」回到課文。

### 角色與拓樸

<a id="g-rc"></a>
**RC** (Root Complex)：PCIe 樹狀拓樸的根，也就是 Host 端 (CPU / 記憶體那一側)，負責開機時的 Enumeration，並發出 Config 與 Memory 請求。本 TB 由 UVM 的 RC 模型扮演，它的 Requester ID 是 `0000`；課文裡 `rx_*` 是 RC → DUT，`tx_*` 是 DUT → RC。詳見 [L1](#l1-configuration-與-enumeration)。

<a id="g-ep"></a>
**EP** (Endpoint)：掛在 PCIe 樹末端的裝置 (例如網卡、SSD)，本 repo 的 DUT 就是一個 Endpoint，只有 Function 0，Enumeration 之後的 ID 是 Bus 1 / Dev 0 / Fn 0 = `0100`。注意課文裡單獨出現的「EP」多半是指 TLP header 的 EP bit (見 [Poisoned](#g-poisoned))，不是 Endpoint。詳見 [L1](#l1-configuration-與-enumeration)。

<a id="g-requester-completer"></a>
**Requester / Completer** (請求者 / 完成者)：發出請求的一方是 Requester，處理請求並回 Completion 的一方是 Completer；這是「這一筆交易」裡的角色，不是固定身分。本 IP 兩種都做：RC 讀寫 BAR0 時 DUT 是 Completer，應用端從 `req_*` 發 MWr / MRd 時 DUT 是 Requester。詳見 [L2](#l2-completer-rc-讀寫-bar0-mwr--mrd--cpld)、[L4](#l4-requester-應用端發出-mwr--mrd-與-tag-管理)。

<a id="g-bdf"></a>
**BDF / Requester ID / Completer ID** (Bus / Device / Function)：16-bit 的裝置 ID = Bus[15:8] / Device[7:3] / Function[2:0]，相當於裝置的門牌地址。Requester ID 是發請求那一方的 BDF，Completer ID 是回 Completion 那一方的 BDF；本 IP 從收到的 CfgWr0 擷取 Bus / Device (`cfg_completer_id`，本 TB 是 `0100`)，RC 是 `0000`。詳見 [L1](#l1-configuration-與-enumeration)。

<a id="g-enumeration"></a>
**Enumeration** (列舉)：開機時軟體透過 RC 用 Config Request 逐一探查每個 BDF：讀 Vendor ID 判斷有沒有裝置 (讀到 `FFFFh` 表示沒有)、量 BAR 大小、分配位址、設定 Device Control，最後打開 Command。本 TB 由 `pcie_rc_enum_seq` 執行，固定把 DUT 設成 bus 1、BAR0 = `F0000000`。詳見 [L1](#l1-configuration-與-enumeration)。

<a id="g-ecam"></a>
**ECAM** (Enhanced Configuration Access Mechanism)：CPU 上的軟體存取 Configuration Space 的方法：把一段記憶體位址對應到所有裝置的 config space，位址 = `base + (Bus<<20 | Dev<<15 | Fn<<12 | offset)`，RC 再把這個 load / store 轉成 CfgRd / CfgWr TLP。舊式 PC 用 I/O port `0xCF8` (寫位址) / `0xCFC` (讀寫資料)，只能存取前 256 byte。本 TB 的 RC 模型直接送 Config TLP，波形上看不到這一層；Config TLP 本身見 [L1](#l1-configuration-與-enumeration)。

<a id="g-link-up"></a>
**link up / link down**：`link_up` 是本 IP 的輸入，代表下層的 Data Link Layer 已經連線、而且 flow control 初始化完成，要等它變 1 才會有 TLP。`link_up=0` (link down) 時 IP 清空所有 FIFO、FSM 回 idle、credit 計數器回到初值、Tag 表清除，但 Configuration Space 保留 (G-04)。詳見 [L1](#l1-configuration-與-enumeration)、[L5](#l5-flow-control-credits)。

### 分層與介面

<a id="g-tl"></a>
**TL** (Transaction Layer)：PCIe 三層架構的最上層，負責組裝 / 解析 TLP、flow control credit、ordering、Completion 配對與錯誤檢查。本 repo 的 IP 只實作這一層，下面的 Data Link Layer 和 Physical Layer 都抽象成介面。詳見 [共通觀念](#共通觀念tlp-在這個-ip-介面上的樣子)。

<a id="g-dll"></a>
**DLL / PHY** (Data Link Layer / Physical Layer)：TL 下面的兩層。DLL 幫每個 TLP 加 Sequence Number 和 LCRC、用 ACK / NAK 重送出錯的封包，並用 DLLP (InitFC / UpdateFC) 交換 credit；PHY 負責編碼、lane 與 link 訓練 (LTSSM)。本 IP 沒有這兩層，改用 `link_up`、`rx_*` / `tx_*`、`fc_*` port 抽象化。詳見 [共通觀念](#共通觀念tlp-在這個-ip-介面上的樣子)、[L5](#l5-flow-control-credits)。

<a id="g-gen"></a>
**Gen1～Gen7 / lane** (PCIe 世代與通道數)：每一代主要提高單一 lane 的速率：Gen1 2.5、Gen2 5、Gen3 8、Gen4 16、Gen5 32、Gen6 64、Gen7 128 GT/s，Gen6 起改用 PAM4 與 Flit mode；lane 是一組收發差動線，x1 / x4 / x16 表示並排幾組。本 IP 沒有 PHY，config space 固定回報 2.5 GT/s x1 (Gen1)，但 TL 的觀念各世代通用。詳見 [這份 IP 在 PCIe 世代中的位置](#這份-ip-在-pcie-世代中的位置)。

<a id="g-sop-eop"></a>
**valid / ready、sop / eop** (交握與封包起訖)：本 IP 的介面 (`rx_*`、`tx_*`、`req_*`、`cpl_*`、`wr_*`…) 都是自訂的 valid / ready 交握，不是 AXI：clock edge 上 `valid && ready` 同時為 1 才算傳了一拍。link 端一拍一個 DW，`sop` 標 TLP 的第一個 DW、`eop` 標最後一個；`ready=0` (backpressure) 時送端要保持資料不動。詳見 [共通觀念](#共通觀念tlp-在這個-ip-介面上的樣子)。

<a id="g-saf"></a>
**Store-and-forward** (先收完再處理)：本 IP 的 RX 要等整個 TLP 收進 buffer、核對實際長度之後才開始解析，所以 `wr_valid`、`cpl_*` 一定比 `rx_eop` 晚幾拍，判成 Malformed 的封包連一個 DW 都不會寫進 target。詳見 [L2](#l2-completer-rc-讀寫-bar0-mwr--mrd--cpld)、[L6](#l6-錯誤處理-ur--malformed--poisoned)。

<a id="g-endian"></a>
**Payload endianness** (byte 排列)：本 IP 的 header DW 照 spec 圖示放 (Byte 0 在 `bit[31:24]`)，payload 則是 little-endian (位址 A+0 的 byte 在 `bit[7:0]`)。spec 只規定 byte 在 link 上的傳送順序，怎麼排進 32-bit bus 是各家 IP 自己的約定，換 IP 時要重新確認。詳見 [L2](#l2-completer-rc-讀寫-bar0-mwr--mrd--cpld)。

### TLP 與欄位

<a id="g-tlp"></a>
**TLP** (Transaction Layer Packet)：TL 之間交換的封包 = header (3 或 4 DW) + payload (0～1024 DW) + 選配的 ECRC digest (1 DW)。在本 IP 的介面上，就是從 `sop` 到 `eop` 的一串 DW。詳見 [共通觀念](#共通觀念tlp-在這個-ip-介面上的樣子)。

<a id="g-dw"></a>
**DW** (Double Word)：4 byte = 32 bit，PCIe 計算長度的基本單位 (Length 欄位、data credit 都以 DW 計算)。本 IP 的 link 介面是 32-bit，一拍剛好一個 DW。詳見 [共通觀念](#共通觀念tlp-在這個-ip-介面上的樣子)。

<a id="g-header"></a>
**TLP header / 3DW、4DW**：TLP 開頭描述「這是什麼交易」的 3 或 4 個 DW，由 DW0 的 Fmt[0] 決定。Memory Request 只有位址 ≥ 4 GB (`addr[63:32]≠0`) 時才用 4DW (多一個 DW 放高 32 bit)，Config 與 Completion 一律 3DW；本 IP 收到 4 GB 以下卻用 4DW 的請求也照樣接受 (G-17)。詳見 [L2](#l2-completer-rc-讀寫-bar0-mwr--mrd--cpld)。

<a id="g-fmt-type"></a>
**Fmt / Type**：DW0 的 `[31:29]` Fmt 與 `[28:24]` Type，合起來決定 TLP 種類；Fmt[1]=1 表示帶 payload，Fmt[0]=1 表示 4DW header。在 `sop` 那拍看 `data[31:24]` 就能認出：`00`/`20` MRd、`40`/`60` MWr、`04`/`44` CfgRd0/CfgWr0、`0A`/`4A` Cpl/CplD。詳見 [共通觀念的速查表](#共通觀念tlp-在這個-ip-介面上的樣子)、[L2](#l2-completer-rc-讀寫-bar0-mwr--mrd--cpld)。

<a id="g-length"></a>
**Length**：DW0 `[9:0]`，單位是 DW，`0` 代表 1024。MWr / CplD 是 payload 的 DW 數；MRd 沒有 payload，Length 表示要讀幾個 DW；Config 一定是 1。詳見 [L2](#l2-completer-rc-讀寫-bar0-mwr--mrd--cpld)。

<a id="g-be"></a>
**First DW BE / Last DW BE** (Byte Enable)：DW1 的 `[3:0]` / `[7:4]`，標出第一個與最後一個 DW 裡哪些 byte 有效 (中間的 DW 全部有效)，`BE[i]` 對應 `data[8i+7:8i]`；Length=1 時只看 First BE，Last BE 必須是 `0000`。本 IP 的 MRd 一律讀整個 DW，BE 只用來算 Byte Count 和 Lower Address。詳見 [L2](#l2-completer-rc-讀寫-bar0-mwr--mrd--cpld)。

<a id="g-tag"></a>
**Tag / Transaction ID**：Requester 放在 Non-Posted 請求 DW1 `[15:8]` 的編號，Completer 會原樣抄回 Completion；{Requester ID, Tag} 合稱 Transaction ID，用來把回應對回原本的請求，就像餐廳的取餐號碼牌。本 IP 只用 5-bit Tag (32 個，沒有 Extended Tag)，永遠先給最小的空號，MWr 的 Tag 固定填 0。詳見 [L4](#l4-requester-應用端發出-mwr--mrd-與-tag-管理)。

<a id="g-ecrc"></a>
**TD / ECRC digest**：DW0 `[15]` TD=1 表示 TLP 尾端多一個 ECRC (end-to-end CRC) DW。ECRC 檢查在 spec 中是選配；本 IP 收到時多收這 1 DW 後直接丟掉、不檢查，自己發的 TLP 一律 TD=0。詳見 [L2](#l2-completer-rc-讀寫-bar0-mwr--mrd--cpld)。

### 交易類型

<a id="g-posted"></a>
**P** (Posted)：送出去就結束、對方不回 Completion 的請求，像寄平信。包含 MWr 和 Message，使用 PH / PD credit。詳見 [L2](#l2-completer-rc-讀寫-bar0-mwr--mrd--cpld)。

<a id="g-non-posted"></a>
**NP** (Non-Posted)：對方一定要回 Completion 的請求，像寄掛號要等回執。包含 MRd、CfgRd0 / CfgWr0、IO，使用 NPH / NPD credit；Requester 要等 Completion 回來 (或逾時) 才能釋放 Tag。詳見 [L2](#l2-completer-rc-讀寫-bar0-mwr--mrd--cpld)。

<a id="g-mwr"></a>
**MWr** (Memory Write)：寫記憶體位址的 Posted 請求，Fmt/Type `40` (3DW) / `60` (4DW)。本 IP 收到打中 BAR0 的 MWr 會轉成 target 端的 `wr_*`；應用端用 `req_wr=1` 也能發 MWr 給 Host。詳見 [L2](#l2-completer-rc-讀寫-bar0-mwr--mrd--cpld)、[L4](#l4-requester-應用端發出-mwr--mrd-與-tag-管理)。

<a id="g-mrd"></a>
**MRd** (Memory Read)：讀記憶體位址的 Non-Posted 請求，Fmt/Type `00` (3DW) / `20` (4DW)，回應是一個或多個 CplD。RC 讀 BAR0 時本 IP 當 Completer 回 CplD；應用端用 `req_wr=0` 發 MRd 時本 IP 當 Requester，資料從 `cpl_*` 交回。詳見 [L2](#l2-completer-rc-讀寫-bar0-mwr--mrd--cpld)、[L4](#l4-requester-應用端發出-mwr--mrd-與-tag-管理)。

<a id="g-cfg"></a>
**CfgRd0 / CfgWr0** (Configuration Read / Write, Type 0)：讀寫 Configuration Space 的 Non-Posted 請求，Fmt/Type `04` / `44`，用 BDF 而不是位址定址，Length 固定是 1；CfgRd0 回 CplD (1 DW 資料)，CfgWr0 回 Cpl。本 IP 只處理 Function 0 的 Type 0，Type 1 (CfgRd1 / CfgWr1) 和 Function≠0 一律回 UR。詳見 [L1](#l1-configuration-與-enumeration)。

<a id="g-cpl"></a>
**Cpl / CplD** (Completion / Completion with Data)：回應 Non-Posted 請求的 TLP，Fmt/Type `0A` (Cpl，不帶資料) / `4A` (CplD，帶資料)，DW2 抄回 Requester ID 和 Tag。讀取成功回 CplD，寫入 (CfgWr0) 或出錯 (UR) 回 Cpl；一筆大的讀取可以拆成好幾個 CplD (見 [RCB](#g-rcb))。詳見 [L2](#l2-completer-rc-讀寫-bar0-mwr--mrd--cpld)。

<a id="g-msg"></a>
**Msg / MsgD** (Message)：不需要回應的 Posted 訊息 (例如中斷、錯誤回報、電源管理)，多半依 ID 或隱含的方式 (例如「送給 RC」) 路由，而不是依位址；Type 為 `10rrr`，`rrr` 就是路由方式。本 IP 收到後直接丟掉 (credit 照還)，不當成錯誤，這是簡化 (G-11)。詳見 [L6](#l6-錯誤處理-ur--malformed--poisoned)。

### Completion 欄位與拆分

<a id="g-cpl-status"></a>
**Completion Status** (SC / UR / CA)：Completion DW1 `[15:13]`：`000` SC (成功)、`001` UR (不支援)、`010` CRS (請稍後重試，PCIe 6.0 起改稱 RRS)、`100` CA (Completer Abort)。本 IP 送出的只有 SC 和 UR；Status=SC 只代表請求成功，資料有沒有損壞要另外看 EP bit。詳見 [共通觀念](#共通觀念tlp-在這個-ip-介面上的樣子)、[L6](#l6-錯誤處理-ur--malformed--poisoned)。

<a id="g-byte-count"></a>
**Byte Count**：Completion DW1 `[11:0]`，表示「包含這一個在內，這筆讀取還剩多少 byte 沒送」，`0` 代表 4096；第一個 CplD 的值就是整筆請求的有效 byte 數 (依 First / Last BE 扣掉無效的 byte)。Config 的 Completion 一律是 4。詳見 [L3](#l3-completion-拆分-mps--rcb--byte-count--lower-address)。

<a id="g-lower-address"></a>
**Lower Address**：Completion DW2 `[6:0]`，這個 CplD 第一個有效 byte 的位址低 7 bit。第一個 CplD 是 `{addr[6:2], First BE 前面的 0 個數}` (從 bit0 往上數到第一個 1，例如 First BE=`1000` 時 LA[1:0]=3)，之後的 CplD 從 DW 對齊處開始 (LA[1:0]=00)；本 IP 用 `BC + LA[1:0] ≤ Length×4` 判斷是不是最後一個。詳見 [L3](#l3-completion-拆分-mps--rcb--byte-count--lower-address)。

<a id="g-mps"></a>
**MPS** (Max_Payload_Size)：一個 TLP 最多能帶的 payload，由 Device Control `[7:5]` 設定 (`000`=128B、`001`=256B…)，同時限制 MWr 和 CplD。本 IP 預設最大支援 256B (`MPS_SUPPORTED=1`)，Device Control 設得更大時以 256B 生效；UVM 環境大多數 test 在 Enumeration 時設成 256B (64 DW)，`pcie_tl_mps128_test` 維持 128B。收到 payload 超過 MPS 的 TLP 判為 Malformed。詳見 [L3](#l3-completion-拆分-mps--rcb--byte-count--lower-address)。

<a id="g-mrrs"></a>
**MRRS** (Max_Read_Request_Size)：Requester 一筆 MRd 最多能要求的資料量，由 Device Control `[14:12]` 設定，本 IP 的 reset 值是 `010` = 512B。本 IP 沒有遵守 (G-06)：`req_len` 最大 1024 DW 都會變成一筆 MRd，真實元件要依 MRRS 切成多筆。詳見 [L3](#l3-completion-拆分-mps--rcb--byte-count--lower-address)。

<a id="g-rcb"></a>
**RCB** (Read Completion Boundary)：Completer 把一筆讀取拆成多個 CplD 時，除了最後一個以外，每個 CplD 都要結束在 RCB 對齊的位址上。Root Complex 的 RCB 是 64B 或 128B (由 Link Control 的 RCB bit 回報)；Endpoint 可以選擇實作這個 bit 讓軟體設定，其他元件是 128B。本 IP 在 MPS 對齊的邊界切 (一定也是 128B 邊界，所以 RCB 是 64B 或 128B 都合法)，TB 的 Host 模型則用 64B。詳見 [L3](#l3-completion-拆分-mps--rcb--byte-count--lower-address)。

### Configuration Space 暫存器

<a id="g-config-space"></a>
**Configuration Space** (組態空間)：每個 Function 一塊 4 KB 的暫存器空間 (前 256 B 與 PCI 相容，0x100 以上是 Extended)，存放 ID、BAR、Command、各種 Capability，只能用 CfgRd / CfgWr 存取。本 IP 只實作 architecture.md 第 7 節列出的暫存器 (例如 0x10 BAR0、0x48 Device Control)，其他 offset 讀回 0。詳見 [L1](#l1-configuration-與-enumeration)。

<a id="g-bar"></a>
**BAR** (Base Address Register)：Configuration Space 裡告訴系統「我需要多大的位址空間、被分配到哪裡」的暫存器；軟體寫全 1 再讀回，就能算出大小 (BAR sizing)。本 IP 只有 BAR0 (offset 0x10)：32-bit、non-prefetchable、預設 4 KB，本 TB 分配到 `F0000000`。詳見 [L1](#l1-configuration-與-enumeration)。

<a id="g-command"></a>
**Command register** (MSE / BME)：offset 0x04 的 `[15:0]`。bit1 Memory Space Enable (MSE) 為 0 時 BAR0 不解碼 (對 BAR0 的 MRd 回 UR)；bit2 Bus Master Enable (BME) 為 0 時裝置不能主動發請求，本 IP 的 `req_ready` 會一直是 0。兩者分別輸出到 `cfg_mem_en`、`cfg_bus_master_en`。詳見 [L1](#l1-configuration-與-enumeration)。

<a id="g-devctl"></a>
**Device Control** (DevCtl / DevCtl2)：PCIe Capability 裡的控制暫存器，本 IP 在 offset 0x48：`[7:5]` MPS、`[14:12]` MRRS，reset 值 `2810`；同一個 DW 的高 16 bit 是 Device Status (錯誤狀態位元)。Device Control 2 (0x68) 的 `[3:0]` 設定 Completion Timeout 的範圍。詳見 [L1](#l1-configuration-與-enumeration) (DevCtl2 見 [L7](#l7-completion-timeout))。

<a id="g-rw1c"></a>
**RW1C** (Read / Write 1 to Clear)：狀態位元的存取方式：硬體事件把它設成 1，軟體寫 1 才清成 0，寫 0 不影響。本 IP 的 Status 與 Device Status 錯誤位元都是 RW1C。詳見 [L6](#l6-錯誤處理-ur--malformed--poisoned)。

### Flow Control 與 Ordering

<a id="g-credit"></a>
**Flow Control credit** (PH / PD / NPH / NPD / CplH / CplD)：接收端事先宣告自己有多少 buffer，發送端只在 credit 夠的時候才送，所以不會把對方塞爆，就像停車場有空位才能開進去。P / NP / Cpl 三類各有 header (1 個 TLP = 1 credit) 和 data (4 DW = 1 credit) 兩個池，共 6 種；宣告 0 代表無限 (infinite credit)，本 TB 預設 RC 對 Completion 宣告無限 (`fc_inf = 6'b110000`，波形上以 hex 顯示為 `30`)。本 IP 用 `fc_*_limit` / `fc_*_cons` / `fc_*_alloc` 三組累加計數器，以 mod 2^8 / 2^12 判斷能不能送。詳見 [L5](#l5-flow-control-credits)。

<a id="g-ordering"></a>
**Ordering rules** (順序規則)：PCIe 規定 Posted 必須能越過被擋住的 Non-Posted (避免死結)，反過來 Non-Posted 不可以越過較早的 Posted，Completion 一般也不可以越過較早的 Posted。本 IP 的 TX 只要 P 佇列不空就不送 NP，Cpl 則只等比它早排入的 P；而且 P 只要 header 已排入，即使 payload 還沒到齊也照樣擋住後面的 NP 和 Cpl (比 spec 嚴格)；RX parser 則會讓 MWr 被前面卡住的 MRd 擋住 (head-of-line blocking，G-08)，這是和 spec 不同的地方。詳見 [L5](#l5-flow-control-credits) (另見 [L2](#l2-completer-rc-讀寫-bar0-mwr--mrd--cpld)、[L4](#l4-requester-應用端發出-mwr--mrd-與-tag-管理))。

### 錯誤處理

<a id="g-ur"></a>
**UR** (Unsupported Request)：格式正確、但這個裝置不支援的請求。本 IP 判成 UR 的情況：沒打中 BAR0、MSE=0、位址高 32 bit 不為 0、IO / MRdLk / CfgRd1 / CfgWr1、Function≠0。Non-Posted 回 Status=UR 的 Cpl；Posted (MWr) 沒有 Completion 可回，只丟掉並發 `err_ur`；兩者都會設 Device Status 的 UR Detected。詳見 [L6](#l6-錯誤處理-ur--malformed--poisoned)。

<a id="g-ca"></a>
**CA** (Completer Abort)：請求本身合法、但 Completer 因為自己內部的問題無法完成時回的 Status `100`。本 IP 永遠不會送 CA (target 端沒有錯誤輸入，G-22)；本 IP 當 Requester 收到 CA Completion 時，照樣交給應用端 (`cpl_status`) 並釋放 Tag，同時設 Status 的 Received Target Abort。詳見 [L6](#l6-錯誤處理-ur--malformed--poisoned)。

<a id="g-malformed"></a>
**Malformed TLP** (格式錯誤)：TLP 本身壞掉，例如實際長度和 header 不符、payload 超過 MPS、保留的 Fmt/Type、Config 的 Length≠1。本 IP 整包丟掉、不回 Completion，發 `err_malformed` 並設 Device Status 的 Fatal Error Detected；能從 Fmt/Type 歸類成 P / NP 的照 header 的 Length 歸還 credit，保留的 Fmt/Type 無法歸類，不歸還 (G-28)。詳見 [L6](#l6-錯誤處理-ur--malformed--poisoned)。

<a id="g-poisoned"></a>
**Poisoned TLP / EP bit**：DW0 `[14]` EP=1 表示「格式正確，但 payload 已經壞了」，只對帶資料的 TLP 有意義。本 IP：打中 BAR0 的 poisoned MWr 整包丟掉；poisoned CfgWr0 不寫暫存器並回 Cpl UR；自己讀取得到的 poisoned CplD 照常交給應用端並拉 `cpl_poisoned=1`；以上都會發 `err_poisoned`。詳見 [L6](#l6-錯誤處理-ur--malformed--poisoned)。

<a id="g-unexp-cpl"></a>
**Unexpected Completion**：對不到任何 outstanding 請求的 Completion (Requester ID 不符、或 Tag 沒有在等，例如逾時之後才到)。本 IP 把它丟掉並發 `err_unexp_cpl` 一拍，沒有專屬的狀態位元可記錄 (G-05)；但如果它的 Status 是 UR / CA，仍會設 Status 的 Received Master / Target Abort (G-24)。詳見 [L6](#l6-錯誤處理-ur--malformed--poisoned)、[L7](#l7-completion-timeout)。

<a id="g-cto"></a>
**Completion Timeout**：Requester 等 Completion 超過時限，就宣告該筆讀取失敗，否則 Tag 和 RX buffer 預留量會永遠被佔住。本 IP 依 Device Control 2 `[3:0]` 選基準值 L (64 us / 4096 us / 預設 16384 us)，實際在 (L, 1.25L] 再加最多 32 cycle 內逾時，發 `cto_valid` / `err_cpl_timeout`，Tag 先隔離一段時間才回收。詳見 [L7](#l7-completion-timeout)。

<a id="g-aer"></a>
**AER / ERR_* Message** (Advanced Error Reporting)：真實裝置除了設 Device Status，還會依設定送 ERR_COR / ERR_NONFATAL / ERR_FATAL Message 給 RC，有 AER 的裝置還會記錄更細的錯誤種類。本 IP 兩者都沒有 (G-05)，只輸出 `err_*` pulse 並設狀態位元。詳見 [L6](#l6-錯誤處理-ur--malformed--poisoned)。

## 共通觀念：TLP 在這個 IP 介面上的樣子

- **介面**：link 端是 32-bit stream，一拍一個 [DW](#g-dw) (Double Word，4 byte)，用 [`valid`/`ready`](#g-sop-eop) 交握，`sop` 標第一個 DW、`eop` 標最後一個 DW。`rx_*` 是 RC → DUT，`tx_*` 是 DUT → RC。真實的晶片中，這個介面下面還有 [Data Link Layer](#g-dll) (加 Sequence Number 和 LCRC、ACK/NAK 重送) 和 Physical Layer；這個 IP 沒有這兩層，所以這裡看到的就是 TL 之間直接交換的 TLP。
- **Header 的 bit 排列**：`sop` 那一拍是 DW0。header DW 的 `bit[31:24]` 是 Byte 0，和 spec 圖上的排列一致。payload 則是 [little-endian](#g-endian)：位址 A+0 的 byte 在 `bit[7:0]` (見 `docs/architecture.md` 5.2、5.3)。
- **DW0 的共通欄位**：`[31:29]` Fmt (header 3DW 或 4DW、有無資料)、`[28:24]` Type、`[22:20]` TC、`[15]` [TD](#g-ecrc)、`[14]` EP (poisoned)、`[13:12]` Attr、`[9:0]` [Length](#g-length) (單位 DW，`0` 代表 1024)。
- **三大類交易**：Posted (MWr、[Message](#g-msg)：不回 completion)、[Non-Posted](#g-non-posted) (MRd、Cfg、IO：一定要回 completion)、Completion (Cpl、CplD)。Flow control 和 [ordering](#g-ordering) 規則都以這三類為單位。

**DW0 最高 byte (Fmt/Type) 速查表**：在 `sop` 那一拍看 `data[31:24]` 就知道是哪一種 TLP。

| `data[31:24]` | Fmt | Type | TLP | 類別 | 這個 IP |
|---|---|---|---|---|---|
| `00` / `20` | 000 / 001 | 00000 | MRd 3DW / 4DW | Non-Posted | 收 (BAR0)、發 (應用端讀) |
| `40` / `60` | 010 / 011 | 00000 | MWr 3DW / 4DW | Posted | 收 (BAR0)、發 (應用端寫) |
| `04` / `44` | 000 / 010 | 00100 | CfgRd0 / CfgWr0 | Non-Posted | 收 |
| `05` / `45` | 000 / 010 | 00101 | CfgRd1 / CfgWr1 | Non-Posted | 收到回 UR |
| `02` / `42` | 000 / 010 | 00010 | IORd / IOWr | Non-Posted | 收到回 UR |
| `01` / `21` | 000 / 001 | 00001 | MRdLk 3DW / 4DW | Non-Posted | 收到回 UR |
| `0A` / `4A` | 000 / 010 | 01010 | Cpl / CplD | Completion | 收、發 |
| `30`～`37` / `70`～`77` | 001 / 011 | 10rrr | Msg / MsgD | Posted | 收到後丟棄 |
| 其他 | | | 保留或不支援的組合 (例如 CplLk `0B` / `4B`、AtomicOp) | | 收到判 Malformed |

Completion 的 [Status](#g-cpl-status) (`DW1[15:13]`)：`000` SC (成功)、`001` UR (Unsupported Request)、`010` CRS (Configuration Request Retry Status)、`100` [CA](#g-ca) (Completer Abort)。

各類 TLP 怎麼處理，以 `rtl/pcie_tl_pkg.sv` 和 `docs/architecture.md` 3.5 為準。Fmt、Type 每個值的意思，以及所有組合 (包括錯誤情況) 的完整對照，見 `docs/architecture.md` 5.2。

## 這份 IP 在 PCIe 世代中的位置

這個 IP 的 [config space](#g-config-space) 回報 2.5 GT/s x1 ([Gen1](#g-gen))，因為沒有 PHY，這兩個值是固定的常數。TL 的核心概念 (TLP 格式、credit、ordering、completion 規則) 從 Gen1 到 Gen5 基本相同，後來的世代主要是加上擴充，例如 Gen4 加入 10-bit Tag (16 GT/s 以上的 Completer 必須支援) 與 Scaled Flow Control。Gen6 / Gen7 改用 Flit mode，TLP 放進固定大小的 flit 裡，並加上 FEC；header 格式也有新的版本，但 posted / non-posted / completion、tag、credit 這些觀念都沿用。所以這份指南學到的東西，是讀新世代資料的基礎。

## 學習路線

- **Stage 1 (這份指南)**：從波形學 TL protocol。
- **Stage 2：AXI bridge**：在 `pcie_tl_top` 外面包一層 AXI ↔ TLP bridge，練習 SoC 整合時會遇到的問題：位址轉換、AXI ID 與 PCIe tag 的對應、burst 的拆分與 completion 的重組、ordering、錯誤對應。程式放在新的 `rtl/axi/`、`tb/axi/`，不修改現有的 TL 檔案。波形教程見 [learning_guide_stage2.md](learning_guide_stage2.md)。
- **Stage 3：簡化版 Data Link Layer**：Sequence Number、LCRC、ACK/NAK、replay buffer、DLLP 的 credit 更新。
- **Stage 4：寬 datapath**：一拍多個 DW、一拍內有多個 TLP 的起訖，這是 Gen4 以上高頻寬設計的基本功。

---

## L1. Configuration 與 Enumeration

**目標**:
- 看懂 [CfgRd0 / CfgWr0](#g-cfg) [TLP](#g-tlp) 的 3 個 header [DW](#g-dw) ([Fmt/Type](#g-fmt-type) `04h`/`44h`、Bus/Device/Function、Register Number)，以及它回的 [Cpl / CplD](#g-cpl) ([Completer ID](#g-bdf)、[Status](#g-cpl-status)、[Byte Count](#g-byte-count))。
- 在波形上看到 [Endpoint](#g-ep) 從 CfgWr0 擷取 Bus/Device Number (`cfg_completer_id`)，以及「第一個 CfgWr0 的 Cpl 仍帶舊 ID」這個 IP 特有的行為。
- 從波形算出 [BAR](#g-bar) 大小 (寫全 1，讀回 size mask)，並看到 [Command](#g-command) (MSE/BME) 與 [Device Control](#g-devctl) ([MPS](#g-mps)) 寫入後 `cfg_mem_en`、`cfg_bus_master_en`、`cfg_mps` 跟著改變。
- 看懂每個 Config Request 用掉多少 [NP](#g-non-posted) [credit](#g-credit)、DUT 如何歸還 credit。

**跑法**:
```bash
cd sim
make comp WAVES=1 COV=0
make run   TEST=pcie_tl_enum_test SEED=1 VERB=UVM_MEDIUM
make verdi TEST=pcie_tl_enum_test SEED=1
grep -E "LINK_MON|RC_SEQ|ENUM" pcie_tl_enum_test_1.log   # 每個 TLP 一行摘要，用來找時間點
```

**先開哪些 Verdi 群組**:
- "Clock / link": `clk`、[`link_up`](#g-link-up) (要等 `link_up=1` 之後才有 TLP)。
- "RC -> DUT (rx TLPs)": `rx_valid`、`rx_ready`、`rx_sop`、`rx_eop`、`rx_data`，Config Request 從這裡進來。
- "DUT -> RC (tx TLPs)": `tx_valid`、`tx_ready`、`tx_sop`、`tx_eop`、`tx_data`，Cpl / CplD 從這裡出去。
- "Flow control: DUT RX advertised": `fc_nph_alloc`、`fc_npd_alloc` (Config Request 屬於 Non-Posted)。
- "Flow control: DUT TX consumed": `fc_cplh_cons`、`fc_cpld_cons`；"Flow control: RC limits (DUT TX)": `fc_inf` (bit 順序是 `{cpld,cplh,npd,nph,pd,ph}`；這個 test 是 `30`，也就是 cplh/cpld 為無限 credit)。
- "Errors / config": `cfg_completer_id`、`cfg_mem_en`、`cfg_bus_master_en`、`cfg_mps`、`err_ur`、`err_malformed`。
- 建議另外手動加入 `dut.u_completer` 的 `np_valid`、`np_ready`、`cfg_wr_en`、`cfg_wr_reg`、`cfg_wr_data`、`buf_wr`、`buf_din`，以及 `dut.u_cfg` 的 `bus_q`、`dev_q`、`bar0_q`、`cmd_q`、`devctl_q`、`int_line_q`。

### 背景

**[Enumeration](#g-enumeration) 在做什麼**: 開機時 [Root Complex](#g-rc) (RC，也就是 Host 端) 還不知道 link 上有什麼裝置，只能用 Configuration Request 逐一詢問。沒有裝置的 BDF 會回 [UR](#g-ur)，RC 交給軟體的讀值是全 1 (`FFFFFFFF`)，所以軟體讀到 Vendor ID = `FFFFh` 就當作那個位置沒有裝置。軟體的典型流程是：讀 Vendor/Device ID 確認裝置存在 → 對每個 BAR 寫全 1 再讀回，推算需要多大的位址空間 → 把分配好的 base address 寫進 BAR → 設定 PCIe Capability 裡的 Device Control (例如 MPS) → 最後打開 Command register 的 Memory Space Enable 與 Bus Master Enable。`pcie_rc_enum_seq` (`tb/uvm/seq/pcie_rc_seqs.sv`) 照這個順序跑，`full_dump=1` 時再把 0x00~0x5C 全部讀一遍，並測試 [byte enable](#g-be) 寫入與寫入 RO 暫存器。

**Config Request 怎麼定址**: Memory Request 用位址定址，Config Request 則用 ID 定址：Bus (8 bit) / Device (5 bit) / Function (3 bit)，合稱 BDF。Type 0 (CfgRd0/CfgWr0) 由收到它的那條 bus 上的裝置直接處理；Type 1 給更下游的 bus 用，由 bridge/switch 往下轉送，到了目標 bus 的上游 bridge (secondary bus number 相符) 才轉成 Type 0 送出。所以 Endpoint 只會收到 Type 0；這個 IP 收到 Type 1 一律回 UR (architecture.md 3.5)。Config Request 屬於 Non-Posted，一定要回 Completion：成功時讀的回 CplD (帶 1 DW 資料)，寫的回 Cpl (不帶資料)；回 UR 等非 SC 狀態時，讀也只回不帶資料的 Cpl (見練習 5)。

**CfgRd0 / CfgWr0 header** (3 DW，`rx_data[31:24]` 是 Byte 0，見 architecture.md 5.2):

| DW | Bit | 欄位 | 說明 |
|---|---|---|---|
| DW0 | 31:29 | Fmt | `000` = [3DW](#g-header) 無資料 (CfgRd0)，`010` = 3DW 有資料 (CfgWr0) |
| DW0 | 28:24 | Type | `00100` = Cfg Type 0。所以 DW0 的最高 byte：CfgRd0 = `04h`，CfgWr0 = `44h` |
| DW0 | 22:20 / 15 / 14 / 9:0 | TC / [TD](#g-ecrc) / [EP](#g-poisoned) / [Length](#g-length) | Config 的 Length 一定是 1、TC 一定是 0；不符合時這個 IP 判為 [Malformed](#g-malformed)。規格另外要求 Attr (bit 13:12) 為 0，這個 IP 不檢查 (G-17) |
| DW1 | 31:16 | Requester ID | 發出者 (RC) 的 BDF，本 TB 是 `0000` |
| DW1 | 15:8 | [Tag](#g-tag) | 用來配對 Completion |
| DW1 | 7:4 / 3:0 | Last DW BE / First DW BE | Length=1，所以只有 First BE 有意義，它就是寫入時的 byte mask。規格要求 Length=1 時 Last BE 必須是 `0000`，這個 IP 不檢查 (G-17) |
| DW2 | 31:24 / 23:19 / 18:16 | Bus / Device / Function | 目標裝置 |
| DW2 | 11:8 / 7:2 | Ext Register Number / Register Number | 兩者合起來是 10-bit 的 DW index，乘 4 就是 byte offset (最大 0xFFC)。RTL 直接取 `hdr[2][11:2]` 當 `cfg_reg` |

CfgWr0 的第 4 個 DW 是寫入資料。注意這個 IP 的 payload 是 [little-endian](#g-endian)：`bit[7:0]` 是 offset+0 的 byte，`First BE[i]` 對應 `bit[8i+7:8i]` (architecture.md 5.3)，和 header 的排列方向相反。規格只定義 link 上的 byte 傳送順序 (header 和 data 都是 Byte 0 先送)，byte 怎麼排進 32-bit bus 是各家 IP 自己的約定，換別家 IP 時要重新確認。

**Completion header** (3 DW，DUT 一律送 3DW、BCM=0，見 architecture.md 3.8):

| DW | Bit | 欄位 | Config 時的值 |
|---|---|---|---|
| DW0 | 31:24 | Fmt/Type | Cpl = `0Ah` (Fmt 000、Type 01010)，CplD = `4Ah` (Fmt 010) |
| DW0 | 9:0 | Length | CplD = 1；Cpl 由 RTL 填 0 (規格上 Cpl 的 Length 欄位是 Reserved) |
| DW1 | 31:16 | Completer ID | DUT 自己的 BDF = `{bus, dev, func}` |
| DW1 | 15:13 | Status | `000` SC、`001` UR、`010` CRS (PCIe 6.0 起改稱 RRS)、`100` [CA](#g-ca) |
| DW1 | 11:0 | Byte Count | Config 一律 4 |
| DW2 | 31:16 / 15:8 | Requester ID / Tag | 從 request 原樣複製回去，RC 靠這兩個欄位配對 |
| DW2 | 6:0 | [Lower Address](#g-lower-address) | Config 一律 0 |

**Endpoint 怎麼知道自己的 Bus/Device Number**: Endpoint 沒有暫存器可以讓軟體直接設定 BDF，而是在收到發給自己的 CfgWr0 時，從 DW2 抓下 Bus 和 Device 欄位。這個 IP 在每個成功的 CfgWr0 被 completer 取走的那一拍擷取 (`cfg_capture_en = cfg_wr_en`)，結果從 `cfg_completer_id` 輸出，之後送出的 Completion 的 Completer ID、自己發出 [MRd](#g-mrd)/[MWr](#g-mwr) 的 Requester ID 都用這個值。Reset 後是 `0000`。

**BAR sizing**: BAR 的低位元是唯讀的。軟體寫全 1 之後讀回，可寫的高位元會讀到 1，唯讀的低位元讀到 0。去掉最低 4 個屬性位元 (bit0=0 表示 Memory BAR，bit[2:1]=00 表示 32-bit，bit3 表示 prefetchable) 之後取反再加 1，就是 BAR 大小。這個 IP 只有 BAR0：32-bit、non-prefetchable，大小 `2^BAR0_SIZE_LOG2`，預設 4 KB (architecture.md 7)。

**Command / Device Control**: Command (offset 0x04 的 bit[15:0]) 的 bit1 = Memory Space Enable (MSE)，bit2 = Bus Master Enable (BME)。MSE=0 時 BAR0 不解碼 (對 BAR0 的 MRd 會回 UR)，BME=0 時 `req_ready` 為 0，app 端無法發出請求。Device Control (offset 0x48 的 bit[15:0]) 的 bit[7:5] 是 Max_Payload_Size：`000`=128B、`001`=256B，依此類推 (128 << 值)。規格規定軟體不可以設超過 Device Capabilities 宣告的值 (設了結果未定義)；這個 IP 的做法是超過 `MPS_SUPPORTED` (預設 `001`=256B) 時以 `MPS_SUPPORTED` 生效 (`pcie_tl_cfg_space.sv:183`)。

**這個 IP 相對真實裝置的簡化** (architecture.md 3.3、3.4、6.1、7、10):
- [Config space](#g-config-space) 只實作 architecture.md 7 列出的暫存器；其他 offset 和 0x100 以上的 Extended Config Space 都讀回 0、寫入無效，但仍回 SC。
- Function ≠ 0 回 Cpl UR，不寫暫存器、不擷取 BDF。沒有 CRS (也就是「我還沒準備好，請重試」) 和 CA (G-22)。
- 第一個 CfgWr0 的 Cpl 帶的是擷取前的 Completer ID (reset 後為 `0000`)，見 G-21。
- `link_up` 掉下時 config space 不會重置，Bus/Dev 也保留 (G-04)。
- 只檢查 Length=1 與 TC=0，不檢查 Attr、BE 合法性 (G-17)。
- 真實 PCIe 的 credit 初值靠 [Data Link Layer](#g-dll) 的 InitFC 交換，之後收端釋放 buffer 時送 UpdateFC DLLP 告訴對方新的累計值。這個 IP 沒有 DLL，直接把累計值 (CREDITS_ALLOCATED) 用 `fc_*_alloc` port 交給 TB，所以本課說的「歸還 credit」在波形上就是 `fc_*_alloc` 增加。

### 真實例子

以下時間、資料都來自 Verilator 跑 seed 1 的結果 (`clk` 週期 4 ns；Verilator log 裡的 `@ 194000` 單位是 ps，也就是 194 ns；VCS log 的時間單位取決於 UVM package 編譯時的 timescale，請對照 Verdi 時間軸確認)。這個 test 的 header 內容由固定設定決定 (bus 1、dev 0、BAR0=`F0000000`、tag 從 0 遞增)，所以 VCS 的值應該相同；但時間點和 `tx_ready`/`rx_valid` 的空拍 (TB 隨機 backpressure) 會不一樣，請以你自己的波形為準。在 Verdi 裡找同一筆交易的方法：用 log 的 `LINK_MON` 那一行時間定位 (那是 eop 的時間)，或在 nWave 選 `rx_data` 用 Search Value 找 `44000001` (CfgWr0) 或 `04000001` (CfgRd0)，並確認同一拍 `rx_sop=1`；回應則在 `tx_data` 找 `0a000000` (Cpl) 或 `4a000001` (CplD)，再用 DW2[15:8] 的 Tag 配對。

**怎麼讀下面的列表**: 每一行的時間是一個 `clk` 上升緣，值是「這個 edge 之前」的值，也就是 flop 在這個 edge 看到的值。所以如果某個暫存器在 `t` 那一行才出現新值，它其實是在前一個 edge (`t - 4 ns`) 被寫入的；在 Verdi 裡看到的跳變也會在 `t - 4 ns`。例如下面的 `290ns bar0_q=fffff000`，在 nWave 上是 286 ns 那個 edge 之後就變了。TB 驅動的 `rx_*` 和 `tx_ready` 則不同：driver 的 clocking block 有 `output #1`，它們在 edge 之後 1 ns 才變，所以 nWave 上 `t` 那一行的值會從 `t - 3 ns` 一直維持到 `t + 1 ns`，游標放在 `t` 上看到的就是列表的值。

**例 1: CfgWr0 對 BAR0 寫全 1 (tag 01)，同時擷取 Bus/Device**

```
       250ns rx_sop=1 rx_eop=0 rx_data=44000001
       254ns rx_sop=0 rx_eop=0 rx_data=0000010f
       258ns rx_sop=0 rx_eop=0 rx_data=01000010
       262ns rx_sop=0 rx_eop=1 rx_data=ffffffff
```

| DW | 欄位 | Bits | 值 | 意義 |
|---|---|---|---|---|
| DW0 `44000001` | Fmt / Type | 31:29 / 28:24 | `010` / `00100` | 3DW 帶資料、Cfg Type 0 → CfgWr0 |
| | TC / TD / EP / Attr | 22:20 / 15 / 14 / 13:12 | 0 / 0 / 0 / 0 | |
| | Length | 9:0 | 1 | 1 DW |
| DW1 `0000010f` | Requester ID | 31:16 | `0000` | RC = Bus 0 Dev 0 Func 0 |
| | Tag | 15:8 | `01` | |
| | Last BE / First BE | 7:4 / 3:0 | `0` / `f` | 4 個 byte 都寫 |
| DW2 `01000010` | Bus / Dev / Func | 31:24 / 23:19 / 18:16 | `01` / 0 / 0 | 目標 01:00.0 |
| | Ext Reg / Reg | 11:8 / 7:2 | 0 / `0x10>>2 = 4` | `cfg_reg = 0x004` → byte offset 0x10 = BAR0 |
| DW3 | data | 31:0 | `ffffffff` | 寫全 1 |

[Completer](#g-requester-completer) 在 286 ns 那個 edge 取走這個請求 (這一拍 `np_valid && np_ready`)，同一個 edge 發生了三件事 (新值出現在 290 ns 那一行)：

```
       282ns np_valid=0 np_ready=1 cfg_wr_en=0 cfg_wr_reg=004 cfg_wr_data=00000000 completer_id=0000
       286ns np_valid=1 np_ready=1 cfg_wr_en=1 cfg_wr_reg=004 cfg_wr_data=ffffffff completer_id=0000
       290ns np_valid=0 np_ready=0 cfg_wr_en=0 cfg_wr_reg=004 cfg_wr_data=ffffffff completer_id=0100
       286ns bar0_q=00000000 bus_q=00 dev_q=00
       290ns bar0_q=fffff000 bus_q=01 dev_q=00
       286ns fc_nph_alloc=09 fc_npd_alloc=008
       290ns fc_nph_alloc=0a fc_npd_alloc=009
```
- `bar0_q` 寫入 `ffffffff & BAR0_WMASK(fffff000)` = `fffff000`，低 12 bit 唯讀為 0。
- `bus_q` 從 00 變 01，`completer_id` = `{01, 00000, 000}` = `0100`。
- NP credit 歸還：NPH +1 (09→0a)，NPD + ceil(1/4) = +1 (008→009)。

DUT 回的 Cpl (302/306 ns 的 `tx_ready=0` 是 RC 的 backpressure，`tx_data` 保持不動)：

```
       294ns tx_valid=1 tx_ready=1 tx_sop=1 tx_eop=0 tx_data=0a000000
       298ns tx_valid=1 tx_ready=1 tx_sop=0 tx_eop=0 tx_data=00000004
       302ns tx_valid=1 tx_ready=0 tx_sop=0 tx_eop=1 tx_data=00000100
       306ns tx_valid=1 tx_ready=0 tx_sop=0 tx_eop=1 tx_data=00000100
       310ns tx_valid=1 tx_ready=1 tx_sop=0 tx_eop=1 tx_data=00000100
```

| DW | 欄位 | Bits | 值 | 意義 |
|---|---|---|---|---|
| DW0 `0a000000` | Fmt / Type / Length | 31:29 / 28:24 / 9:0 | `000` / `01010` / 0 | Cpl (無資料) |
| DW1 `00000004` | Completer ID | 31:16 | `0000` | 注意不是 `0100`：`desc_q.cpl_id` 和 `bus_q` 在同一個 edge 更新，鎖到的是舊值 (G-21) |
| | Status / BCM / Byte Count | 15:13 / 12 / 11:0 | `000` / 0 / 4 | SC |
| DW2 `00000100` | Requester ID / Tag / Lower Addr | 31:16 / 15:8 / 6:0 | `0000` / `01` / 0 | 和 request 的 tag 01 配對 |

**例 2: CfgRd0 讀回 BAR0 size mask (tag 02)**

(只列 `valid && ready` 的拍；實際上 CplD 的 DW0 從列表 418 ns 那一拍就已經放在 `tx_data` 上 (nWave 上是 414 ns 的 edge 之後)，但那拍 `tx_ready=0`，434 ns 也有一拍 `tx_ready=0`)

```
       382ns rx_sop=1 rx_eop=0 rx_data=04000001
       386ns rx_sop=0 rx_eop=0 rx_data=0000020f
       390ns rx_sop=0 rx_eop=1 rx_data=01000010
       ---
       422ns tx_sop=1 tx_eop=0 tx_data=4a000001
       426ns tx_sop=0 tx_eop=0 tx_data=01000004
       430ns tx_sop=0 tx_eop=0 tx_data=00000200
       438ns tx_sop=0 tx_eop=1 tx_data=fffff000
```
Request：DW0 `04000001` → Fmt `000`、Type `00100` = CfgRd0，Length 1；DW1 tag `02`、First BE `f`；DW2 同例 1，Reg 4 = BAR0。Completer 在 410 ns 取走請求，同一拍把 `cfg_rd_data` 寫進 completion buffer (`buf_wr=1 buf_din=fffff000`)。

| DW | 欄位 | Bits | 值 | 意義 |
|---|---|---|---|---|
| DW0 `4a000001` | Fmt / Type / Length | 31:29 / 28:24 / 9:0 | `010` / `01010` / 1 | CplD，1 DW |
| DW1 `01000004` | Completer ID | 31:16 | `0100` | Bus 01 = ID[15:8] (= DW1[31:24])，Dev 0 = ID[7:3] (= DW1[23:19])，Func 0 = ID[2:0] (= DW1[18:16])；擷取後的新值 |
| | Status / Byte Count | 15:13 / 11:0 | `000` / 4 | SC，4 bytes |
| DW2 `00000200` | Req ID / Tag / Lower Addr | 31:16 / 15:8 / 6:0 | `0000` / `02` / 0 | |
| data | BAR0 | 31:0 | `fffff000` | bit0=0 Memory、bit[2:1]=00 32-bit、bit3=0 non-prefetchable |

BAR 大小計算 (和 `pcie_rc_enum_seq` 一樣)：`fffff000 & fffffff0 = fffff000` → 取反 `00000fff` → +1 = `0x1000` = 4096 bytes，和 log 的 `[ENUM] BAR0: 32-bit non-prefetchable memory, 4096 bytes` 一致。接著 RC 在 tag 03 寫入 `f0000000`，tag 0d 讀回 `f0000000`。

**例 3: 打開 MPS=256B 與 MSE/BME (tag 07、08)**

(rx 只列 `valid && ready` 的拍；下半段只列有變化的拍)

```
       850ns rx_sop=1 rx_eop=0 rx_data=44000001
       854ns rx_sop=0 rx_eop=0 rx_data=0000070f
       858ns rx_sop=0 rx_eop=0 rx_data=01000048
       862ns rx_sop=0 rx_eop=1 rx_data=00002830
       966ns rx_sop=1 rx_eop=0 rx_data=44000001
       970ns rx_sop=0 rx_eop=0 rx_data=0000080f
       974ns rx_sop=0 rx_eop=0 rx_data=01000004
       978ns rx_sop=0 rx_eop=1 rx_data=00000006
---
       730ns cfg_mem_en=0 cfg_bus_master_en=0 cfg_completer_id=0100 cfg_mps=0
       890ns cfg_mem_en=0 cfg_bus_master_en=0 cfg_completer_id=0100 cfg_mps=1
      1006ns cfg_mem_en=1 cfg_bus_master_en=1 cfg_completer_id=0100 cfg_mps=1
```

| TLP | DW2 → Reg | 資料 (little-endian) | 結果 |
|---|---|---|---|
| tag 07 | `01000048`：Reg = `0x48>>2` = 18 (`cfg_wr_reg=012`) = Device Control | `00002830`：bit[15:0] = `2830`。bit[7:5] = `(0x2830>>5)&7` = `001` | MPS = 128<<1 = 256B。`devctl_q` 2810→2830，`cfg_mps` 0→1 (886 ns 的 edge 寫入，列表 890 ns 出現新值) |
| tag 08 | `01000004`：Reg = 1 = Command/Status | `00000006`：bit1=1 (MSE)、bit2=1 (BME) | `cmd_q` 0000→0006，`cfg_mem_en`、`cfg_bus_master_en` 同時變 1 (1002 ns 的 edge 寫入，列表 1006 ns 出現新值) |

tag 07 之前，RC 先用 tag 06 讀 Device Control 得到 reset 值 `00002810` ([MRRS](#g-mrrs)=`010`=512B、bit4 Enable Relaxed Ordering=1、bit11 Enable No Snoop=1，這三個都和規格的預設值相同)，只改 bit[7:5] 再寫回，也就是 read-modify-write。兩筆寫入都回 Cpl：`0a000000 / 01000004 / 00000700` 與 `0a000000 / 01000004 / 00000800`，Completer ID 已經是 `0100`。

### 在波形上觀察

1. `rx_valid && rx_ready` 期間 `rx_sop` 在 DW0 拉高、`rx_eop` 在最後一個 DW 拉高：CfgRd0 是 3 拍，CfgWr0 是 4 拍。中間 `rx_valid=0` 的空拍是 RC 插入的 (例如 3270~3278 ns，tag 22 的 DW2 和 DW3 之間)，不影響內容。
2. [Store-and-forward](#g-saf)：DUT 要等整包收完才開始解析。例 2 中 `rx_eop` 在 390 ns，`dut.u_completer.np_valid && np_ready` 在 410 ns，`tx_sop` 在 414 ns 的 edge 由 DUT 拉高 (列表 418 ns 那一行開始為 1)，422 ns 的 edge 才被 RC 收下。
3. CfgWr0 的副作用 (`cfg_wr_en`、`bus_q`、`bar0_q`/`cmd_q`/`devctl_q` 更新、`fc_nph_alloc`/`fc_npd_alloc` 增加) 都在 completer 取走請求的同一個 edge 發生，早於 Cpl 送出。
4. `tgt_if.cfg_completer_id` 在第一個 CfgWr0 之後從 `0000` 變 `0100`；比較 tag 00、01 的 Completion DW1[31:16] (`0000`) 與之後所有 Completion 的值 (`0100`)。
5. `tx_ready=0` 時 `tx_valid`/`tx_data`/`tx_eop` 保持不變 (302~306 ns)。`fc_cplh_cons` 在 TX 仲裁選中這個 Completion 時就加 1，和 `tx_valid`/`tx_sop` 第一拍在同一個 edge 改變 (例 1：列表 290 ns 還是 01，294 ns 已是 02)，不是在 eop 才加。
6. CplD 讓 `fc_cplh_cons` +1、`fc_cpld_cons` +1；Cpl 只讓 `fc_cplh_cons` +1 (例 1：cpld_cons 保持 001)。`fc_inf=30` 表示 RC 宣告 Completion credit 無限，DUT TX 不會因 Completion credit 被擋。
7. CfgRd0 歸還 NPH 1、NPD 0 (列表 218 ns 那一行：nph 08→09，npd 保持 008)；CfgWr0 歸還 NPH 1、NPD 1。
8. `cfg_mps`、`cfg_mem_en`、`cfg_bus_master_en` 只在對應的 CfgWr0 (`wr_reg=012`、`001`) 的 `wr_en` 那一拍之後改變；其他 CfgWr0 (例如 BAR0、Interrupt Line) 不影響它們。

### 對應 RTL

- `rtl/pcie_tl_rx.sv:298`：Type `00100` 依 Fmt[1] 分成 `K_CFGWR0` / `K_CFGRD0`；Fmt[0]=1 (4DW) 判為 `K_BAD` (Malformed)。
- `rtl/pcie_tl_rx.sv:514-515`：Config 的 Length ≠ 1 或 TC ≠ 0 判為 Malformed。`:529-530`：`cfg_bdf = hdr[2][31:16]`、`cfg_reg = hdr[2][11:2]`。`:573-574`：Function ≠ 0 標成 UR。
- `rtl/pcie_tl_completer.sv:100-106`：`cfg_wr_en = np_rel_valid && kind==K_CFGWR0 && !ur`，BE 取自 First BE，同一個訊號當作 Bus/Dev 擷取的 enable。`:138-140`：CfgRd0 在取走請求的那一拍把 `cfg_rd_data` 寫進 completion buffer。
- `rtl/pcie_tl_completer.sv:172-181`：`desc_q.cpl_id <= completer_id` (舊值，G-21)，Byte Count 預設 4、Lower Address 預設 0。`:194-201`：CfgRd0 → CplD Length 1；CfgWr0 → Cpl。
- `rtl/pcie_tl_cfg_space.sv:126`：BAR0 寫入經 `BAR0_WMASK` 遮罩 (sizing 的關鍵)；`:148-151`：擷取 `bus_q`/`dev_q`；`:179-187`：`mem_en=cmd_q[1]`、`bus_master_en=cmd_q[2]`、`mps` 上限檢查、`completer_id={bus_q, dev_q, FUNC_NUM}`。
- `rtl/pcie_tl_tx.sv:105-109`：組 Cpl/CplD header (`0Ah`/`4Ah`、`{cpl_id, status, 0, byte_count}`、`{req_id, tag, 0, lower_addr}`)。

### 練習

**練習 1**：在你的波形上找 Device Control 的 CfgRd0 (log 中 `CfgRd  0x048` 的第一筆)，解出 request DW2 的 Register Number、`cfg_reg`，以及 CplD 資料裡的 MPS 與 MRRS。
<details><summary>答案</summary>

方法：request DW2[7:2] 是 Register Number，DW2[11:8] 是 Ext Reg，合起來的 10 bit 就是 `cfg_reg`；CplD 的資料 DW 取 bit[7:5] 為 MPS、bit[14:12] 為 MRRS。
Verilator 例子 (tag 06，734~742 ns)：DW2 = `01000048`，Reg = `0x48 >> 2` = 18 = `0x012`，Ext Reg = 0。CplD (770~782 ns) = `4a000001 / 01000004 / 00000600 / 00002810`。`0x2810`：bit[7:5] = `(0x2810>>5)&7` = 0 → MPS 128B (reset 值)；bit[14:12] = `(0x2810>>12)&7` = 2 → MRRS 128<<2 = 512B。
</details>

**練習 2**：`full_dump` 的最後一段對 0x03C 做兩次 CfgWr0：tag 21 寫 `000000a5`、First BE=`0001` (二進位，波形上 DW1 = `00002101`)；tag 22 寫 `ffffff00`、First BE=`1110` (二進位，DW1 = `0000220e`)。先預測 tag 23 的 CfgRd0 會讀到什麼，再對照波形。
<details><summary>答案</summary>

方法：0x03C 的 bit[7:0] 是 Interrupt Line (RW)，bit[15:8] 是 Interrupt Pin (RO 0)，其餘為 0 (`pcie_tl_cfg_space.sv:118,127,167`)。寫入要同時通過 BE mask 與 RW mask。
第一次 BE=`0001` 只寫 byte 0 → `int_line_q = a5` (3162 ns 的 edge 寫入，列表 3166 ns 那一行出現新值)。第二次 BE=`1110` 不含 byte 0，而 byte 1~3 不可寫 → 沒有任何改變 (3310 ns 後 `int_line_q` 仍是 `a5`)。讀回 `000000a5`，與 log `CfgRd  0x03c -> 000000a5` 相符。兩次寫入都回 SC，Byte Count 仍是 4 (Config 的 BC 不看 BE，`pcie_tl_completer.sv:178`)。
</details>

**練習 3**：預測 test 結束時 `fc_nph_alloc`、`fc_npd_alloc`、`fc_cplh_cons`、`fc_cpld_cons` 的值。提示：從 log 數出 CfgRd0 和 CfgWr0 各有幾筆。
<details><summary>答案</summary>

方法：初值 NPH=8、NPD=8 (`RX_NPH_CREDITS`/`RX_NPD_CREDITS`)；每筆 Config 歸還 NPH 1，CfgWr0 另外歸還 NPD 1。DUT 每送一個 Cpl/CplD 用掉 CPLH 1，CplD 另外用掉 CPLD 1。
Verilator 例子：log 中 RC→DUT 共 38 個 TLP，CfgWr0 有 7 筆 (tag 01、03、07、08、21、22、24)，CfgRd0 有 31 筆。
`fc_nph_alloc` = 8+38 = 46 = `0x2e`；`fc_npd_alloc` = 8+7 = 15 = `0x00f`；`fc_cplh_cons` = 38 = `0x26`；`fc_cpld_cons` = 31 = `0x01f`。波形 3574 ns 之後就是 `2e / 00f / 26 / 01f`。
</details>

**練習 4**：在你的 log 裡哪幾個 Completion 的 Completer ID 不是 `0100`？各自的原因是什麼？
<details><summary>答案</summary>

方法：看每個 Completion DW1[31:16] (或 log 的 `cpl_id=`)，對照 `cfg_completer_id` 什麼時候改變。
Verilator 例子：tag 00 (CfgRd0 0x000，238 ns) 與 tag 01 (第一個 CfgWr0，310 ns) 都是 `0000`。tag 00 是因為還沒有任何 CfgWr0，`bus_q` 仍是 reset 值 0。tag 01 是因為 `desc_q.cpl_id` 在 286 ns 那個 edge 鎖存 `completer_id` 的舊值，而 `bus_q` 在同一個 edge 才變 01 (`pcie_tl_completer.sv:172`、`pcie_tl_cfg_space.sv:148-151`，G-21)。tag 02 之後都是 `0100`。
</details>

**練習 5**：假設 RC 送一個 CfgRd0 給 Function 1 (DW0 `04000001`、DW1 `0000xx0f`、DW2 `01010010`)，預測 DUT 回的 TLP (每個 DW)，以及 `err_ur`、`cfg_completer_id` 和 NP credit 的變化。
<details><summary>答案</summary>

方法：DW2[18:16] = 1 ≠ `completer_id[2:0]` → `np_q.ur=1` (`pcie_tl_rx.sv:573-574`)。completer 看到 `ur` 時送 Status=UR、無資料的 Cpl，Byte Count 維持預設 4 (`pcie_tl_completer.sv:183-191`)；`np_q.ur` 讓 `err_ur` 脈衝一拍 (`pcie_tl_rx.sv:645`)，Device Status 的 Unsupported Request Detected 被設 1。
Verilator 的值 (bus 1、dev 0 已擷取)：DW0 = `0a000000` (Cpl)；DW1 = Completer ID `0100`、Status `001` (bit[15:13] → `0x2000`)、BC 4 → `01002004`；DW2 = `0000` + tag + `00`。不寫暫存器，也不擷取 Bus/Dev，`cfg_completer_id` 保持 `0100`；NPH 仍然歸還 1、NPD 歸還 0。
這個情境不在 `pcie_tl_enum_test` 裡，但 `pcie_tl_ur_test` 會送 (`pcie_rc_ur_seq` 的 case 7)。用 `make run TEST=pcie_tl_ur_test SEED=1 VERB=UVM_MEDIUM` 跑 (`LINK_MON` 是 UVM_MEDIUM 訊息，Makefile 預設 `VERB=UVM_LOW` 時不會印)，在它的 log 找 `CFGRD0 ... bdf=01:00.1` 那一行 (各 case 順序是隨機的，VCS 的位置會不同)。Verilator seed 1 的例子是 tag 09：request 1122~1130 ns (DW2 = `01010000`，讀 offset 0x000)，回的 Cpl 1166~1174 ns = `0a000000 / 01002004 / 00000900`；`err_ur` 在 1154 ns 那一行為 1、`devsts_q` 0000→0008 (bit3 = UR Detected)、`fc_nph_alloc` 11→12、`fc_npd_alloc` 不變、`cfg_completer_id` 保持 `0100`，和上面的預測一致。
</details>

---

## L2. Completer: RC 讀寫 BAR0 (MWr / MRd / CplD)

**目標**:
- 看懂 Memory Request header 的 3 個 [DW](#g-dw)：[Fmt/Type](#g-fmt-type)、[Length](#g-length)、[Requester ID](#g-bdf)、[Tag](#g-tag)、[First/Last DW BE](#g-be)、Address，以及 [3DW](#g-header) 和 4DW header 怎麼區分。
- 分清楚 [Posted](#g-posted) ([MWr](#g-mwr)，不回 [Completion](#g-cpl)) 和 [Non-Posted](#g-non-posted) ([MRd](#g-mrd)，一定要回 CplD)，並在波形上追到一筆 MRd 怎麼變成 CplD。
- 知道 RX 端的 [TLP](#g-tlp) 怎麼轉成 target port 的 `wr_*` beat (MWr) 和 `rd_*` / `rdata` beat (MRd)，以及 payload 的 [little-endian](#g-endian) byte 排列。
- 會算 CplD 的 [Byte Count](#g-byte-count) 和 [Lower Address](#g-lower-address) (分割的細節留到 L3)。

**跑法**:
```bash
cd sim
make comp WAVES=1 COV=0
make run TEST=pcie_tl_rc_mem_test SEED=1 VERB=UVM_MEDIUM   # 產生 pcie_tl_rc_mem_test_1.log 和 pcie_tl_rc_mem_test_1.fsdb
make verdi TEST=pcie_tl_rc_mem_test SEED=1
grep LINK_MON pcie_tl_rc_mem_test_1.log | grep "MWR\|MRD\|CPLD" | head -40   # 每筆 TLP 一行，時間單位是 ps
```

**先開哪些 Verdi 群組**:
- "Clock / link"：`clk` (週期 4 ns)、[`link_up`](#g-link-up)。
- "RC -> DUT (rx TLPs)"：`rx_valid/rx_ready/rx_sop/rx_eop/rx_data`，MWr、MRd 從這裡進來。
- "DUT -> RC (tx TLPs)"：`tx_valid/tx_ready/tx_sop/tx_eop/tx_data`，CplD 從這裡出去。
- "Target (BAR0) side"：`wr_valid/wr_ready/wr_addr/wr_data/wr_be` (MWr 的結果)，`rd_valid/rd_ready/rd_addr/rdata_valid/rdata` (MRd 的讀取)。
- "Flow control: DUT RX advertised"：`fc_ph_alloc/fc_pd_alloc` (MWr 處理完歸還)、`fc_nph_alloc` (MRd 被 completer 收下就歸還)。
- "Flow control: DUT TX consumed"：`fc_cplh_cons/fc_cpld_cons` (每送出一個 CplD 就增加)。
- "Flow control: RC limits (DUT TX)"：只需要看 `fc_inf`，bit 順序是 `{cpld, cplh, npd, nph, pd, ph}`。
- 例 1、例 2 還會用到 `dut.u_rx.state` (3 = `S_MWR`、5 = `S_NP_PUSH`) 和 `dut.u_completer.np_valid/np_ready`。這些不在 `pcie_tl.rc` 裡，要自己從 `tb_top/dut/u_rx`、`tb_top/dut/u_completer` 加進來。

### 背景

**Posted 和 Non-Posted。** MWr (Memory Write) 是 Posted：送出去就結束，接收端不回任何 TLP。MRd (Memory Read) 是 Non-Posted：接收端 ([Completer](#g-requester-completer)) 必須回一個或多個 Completion。帶資料的 Completion 叫 CplD。Requester 靠 CplD 裡的 **Requester ID + Tag** 把資料對回原本的請求。本課裡 [RC](#g-rc) (Root Complex，也就是 Host 端) 是 Requester，DUT 是 Completer。

**DW0 (所有 TLP 共用)**，`bit[31:24]` 是 Byte 0 (architecture.md 5.2)：

| bits | 欄位 | 說明 |
|---|---|---|
| 31:29 | Fmt | Fmt[1]=1 表示帶 payload；Fmt[0]=1 表示 4DW header。`000` 3DW 無資料、`001` 4DW 無資料、`010` 3DW 帶資料、`011` 4DW 帶資料 |
| 28:24 | Type | `00000` = Memory。Fmt+Type 合起來決定種類：MRd = `000/001`+`00000`、MWr = `010/011`+`00000`、CplD = `010`+`01010` |
| 22:20 | TC | Memory 請求的 TC 本 IP 不使用，只複製到 Completion (Cfg 請求會檢查 TC=0) |
| 15 | [TD](#g-ecrc) | 1 = TLP 尾端多一個 ECRC digest DW |
| 14 | [EP](#g-poisoned) | Poisoned。本課的 test 都是 0 |
| 9:0 | Length | payload 的 DW 數，0 代表 1024。**MRd 雖然沒有 payload，Length 仍表示要讀幾個 DW** |

所以在 `rx_data` 上只要看最高的 byte：`0x40` = 3DW MWr、`0x60` = 4DW MWr、`0x00` = 3DW MRd、`0x20` = 4DW MRd、`0x4A` = CplD。

**DW1 (Memory Request)**：`[31:16]` Requester ID (Bus[15:8]/Dev[7:3]/Func[2:0]；RC 是 0x0000)、`[15:8]` Tag、`[7:4]` Last DW BE、`[3:0]` First DW BE。

**DW2 (3DW)**：`[31:2]` Address[31:2]，`[1:0]` reserved。位址永遠是 DW 對齊的，第一個 byte 從哪裡開始，由 First DW BE 表示。**4DW** 時 DW2 = Address[63:32]，DW3 = Address[31:2] + 2'b00。spec 規定 4 GB 以下的位址必須用 3DW header。這個 IP 的 [BAR0](#g-bar) 是 32-bit、4 KB，所以 RC 在 `pcie_tl_rc_mem_test` 裡只送 3DW。

**Byte Enable。** `BE[i]` 對應 payload DW 的 `bit[8i+7:8i]`。First BE 套用在第一個 DW，Last BE 套用在最後一個 DW，中間的 DW 全部有效。Length=1 時只看 First BE，Last BE 要填 0。

**Payload endianness (architecture.md 5.3)。** Payload 是 little-endian：位址 A+0 的 byte 放在 `bit[7:0]`，A+3 放在 `bit[31:24]`。這和 header 的排列方向相反 (header 的 Byte 0 在 `bit[31:24]`)。`tgt_if` 的 `wr_data/rdata` 用同一個規則。注意：spec 只規定 byte 上線的順序 (都是 Byte 0 先送，payload 的 Byte 0 就是最低位址)。4 個 byte 要怎麼排進 32-bit bus，是 IP 自己的約定。header 照 spec 的圖示放、payload 用 little-endian，是這個 IP 的做法，很多 Hard IP 也這樣排。

**Completion header (3DW)**：DW1 = `{Completer ID[31:16], Status[15:13], BCM[12], Byte Count[11:0]}`，DW2 = `{Requester ID[31:16], Tag[15:8], R[7], Lower Address[6:0]}`。
- [Status](#g-cpl-status) `000` = SC (Successful Completion)。
- Byte Count = 包含這一個 CplD 在內，這筆請求**還剩**多少 byte 沒送 (0 代表 4096)。第一個 CplD 的 Byte Count 就是整筆請求的總 byte 數：Length=1 時依 First BE 查表；Length>1 時為 `Length*4 - First BE 前面的 0 個數 - Last BE 後面的 0 個數` (`pcie_tl_pkg.sv:142`)。
- Lower Address = 這個 CplD 第一個有效 byte 的位址低 7 bit。第一個 CplD 是 `{addr[6:2], First BE 前面的 0 個數}`，之後的 CplD 是 `{addr[6:2], 2'b00}`。
- Completer ID = DUT 的 Bus/Dev/Func，是 [enumeration](#g-enumeration) 時從 [CfgWr0](#g-cfg) 擷取的 (本 test 中為 bus 1 → `0x0100`)。

**這個 IP 和真實裝置的差異** (都在 architecture.md)：
- 沒有 [PHY](#g-dll)/DLL。TLP 直接以 32-bit DW stream 進出，每拍 1 DW (1.2)。
- RX 是 [store-and-forward](#g-saf)：整包到齊、長度核對過才開始解析 (3.1、9.1)。所以 `wr_valid` 至少比 `rx_eop` 晚幾拍。
- 只有一個 32-bit BAR0。Address[63:32]≠0 視為 BAR miss：MWr 直接丟掉並發 `err_ur` 脈衝 (Posted 不回 Completion)，MRd 回 Cpl [UR](#g-ur) (3.1 第 5 步；MRd 見 `pcie_tl_rx.sv:571`)。位址低於 4 GB 卻用 4DW header 的請求，spec 規定不能這樣送 (接收端可以選擇當 [Malformed](#g-malformed))，本 IP 照樣接受 (G-17)。
- 不檢查 BE 的合法性 (5.4、G-17)。MRd 一律讀整個 DW，BE 只影響 Byte Count 和 Lower Address (5.4)。如果 BAR 後面是 read-clear 的暫存器，這樣讀會有副作用。BAR0 宣告的是 non-prefetchable (表示讀取可能有副作用)，真實設計一般會把 BE 傳給 target，只動被 enable 的 byte。
- 不檢查 ECRC。TD=1 時 RX 多收 1 DW 後丟掉 (1.2)。ECRC 檢查在 spec 裡是選配，不檢查時忽略 digest 是合法的。
- RX parser 一次只處理一個 TLP。MRd 在 `S_NP_PUSH` 等 completer 時，後面的 MWr 也會被擋住 (G-08，head-of-line blocking)，下面的例 1 看得到。spec 的 [ordering](#g-ordering) 規則要求 Posted 必須能越過被擋住的 Non-Posted (避免死結)，所以這是真正的 spec 差異。
- MWr 的 Length > [MPS](#g-mps) 時判定為 Malformed (8.1)。這點和 spec 相同 (CplD 也一樣檢查)，列在這裡只是提醒。

### 真實例子

以下時間、位址、資料都來自 Verilator 跑 seed 1 的結果。VCS 的 `SEED=1` 是另一條亂數序列，所以數值和時間會不一樣，但結構相同。在 Verdi 裡找對應交易的方法：在 "RC -> DUT" 群組對 `rx_sop` 做 rising-edge search，看那一拍的 `rx_data[31:24]` (`40` = MWr、`00` = MRd)。也可以直接拿 log 裡 `[LINK_MON]` 那行的時間 (單位是 ps，標的是 [`eop`](#g-sop-eop) 那一拍) 跳過去。找 CplD 就在 "DUT -> RC" 群組找 `tx_sop` 且 `tx_data[31:24]=4a`。表中的時間是 `clk` 上升緣，值是這個 edge 前一刻的值 (也就是 flop 在這個 edge 會取到的值)。在 Verdi 裡對照時要分兩種訊號：TB 驅動的 `rx_*`、`tx_ready`、`wr_ready`、`rd_ready`、`rdata_valid/rdata` 是 clocking block 在 edge 後 1 ns 才改 (`output #1`，`tb/if/pcie_link_if.sv:51`、`tb/if/pcie_tgt_if.sv:35`)，cursor 放在 edge 上看到的就是表中的值；DUT 的輸出 (`rx_ready`、`tx_valid/tx_sop/tx_data`、`wr_*`、`rd_valid/rd_addr`、`fc_*`) 和內部暫存器是在 edge 當下改變，cursor 剛好在 edge 上時顯示的是 edge 之後的新值，所以它們在 Verdi 裡的跳變會落在表中時間的前一個 edge (例如例 2 的 `tx_sop` 在 14554 ns 拉高，表中是 14558 ns)。最簡單的做法是把 cursor 放在 edge 前 1 ns (例如 1601 ns)，兩種訊號都會和表一致。

**例 1：MWr，有 partial byte enable (tag 0x0E)**

Log：`@ 1618000 ... RC -> DUT : MWR req_id=0000 tag=0e addr=00000000f0000e54 len=2 be=1100/0001 d0=e6738b8f`
```
      1602ns rx_valid=1 rx_ready=1 rx_sop=1 rx_eop=0 rx_data=40000002
      1606ns rx_valid=1 rx_ready=1 rx_sop=0 rx_eop=0 rx_data=00000e1c
      1610ns rx_valid=1 rx_ready=1 rx_sop=0 rx_eop=0 rx_data=f0000e54
      1614ns rx_valid=1 rx_ready=1 rx_sop=0 rx_eop=0 rx_data=e6738b8f
      1618ns rx_valid=1 rx_ready=1 rx_sop=0 rx_eop=1 rx_data=4abda402
```

| DW | 欄位 | bits | 值 | 意義 |
|---|---|---|---|---|
| DW0 `40000002` | Fmt | 31:29 | `010` | 3DW header，帶資料 |
| | Type | 28:24 | `00000` | Memory，所以是 MWr |
| | TC/Attr/TH/TD/EP/AT | 22:10 | 全 0 | |
| | Length | 9:0 | `0x002` | 2 DW payload |
| DW1 `00000e1c` | Requester ID | 31:16 | `0x0000` | RC (bus 0 dev 0 fn 0) |
| | Tag | 15:8 | `0x0e` | spec 對 Posted 請求的 Tag 沒有定義意義，接收端不能拿來檢查。TB 只是照樣填了遞增的 tag |
| | Last DW BE | 7:4 | `0001` | 最後一個 DW 只有 byte 0 有效 |
| | First DW BE | 3:0 | `1100` | 第一個 DW 只有 byte 2、3 有效 |
| DW2 `f0000e54` | Address[31:2] | 31:2 | → `0xF0000E54` | BAR0 = 0xF0000000，所以 offset = 0xE54 |
| | Reserved | 1:0 | `00` | |
| Data0 `e6738b8f` | BE=1100 | | `[31:24]=e6` `[23:16]=73` | 0xE56←0x73、0xE57←0xE6；`8f`、`8b` 不寫 |
| Data1 `4abda402` | BE=0001 | | `[7:0]=02` | 0xE58←0x02 |

這筆 MWr 總共只寫 3 個 byte。[Credit](#g-credit) 計算：PH 1 個、PD `ceil(2/4)` = 1 個。

Target 端 (`tgt_if`)。注意它在 rx 收完約 3.5 us (5082-1618 = 3464 ns) 之後才出現：
```
      5078ns wr_valid=0 wr_ready=0 wr_addr=000003d4 wr_data=e6738b8f wr_be=f
      5082ns wr_valid=1 wr_ready=1 wr_addr=00000e54 wr_data=e6738b8f wr_be=c
      5086ns wr_valid=1 wr_ready=1 wr_addr=00000e58 wr_data=4abda402 wr_be=1
```
- `wr_addr` 是 BAR 內的 offset (已用 mask 去掉 BAR base)，每拍加 4。第一拍 `wr_be` 用 First BE (`c`)，最後一拍用 Last BE (`1`)。`wr_data` 直接是 payload DW，沒有做 byte swap。
- 為什麼延遲：前面的 MRd tag 0x0B (1254 ns) 被 parser 卡在 `S_NP_PUSH` (`dut.u_rx.state=5`)，從 1406 ns 一直卡到 4854 ns。MWr 0x0E 在 1602 ns 到的時候，parser 早就卡住了。completer 要先送完 tag 0x0A 的 3 個 CplD (最後一個的 eop 在 4850 ns) 才收得下 0x0B，4854 ns 那拍 `np_ready=1` 才握手。之後 parser 依序處理後面的 TLP：先是兩筆比較早到的 MWr (tag 0x0C、0x0D，`S_MWR` 的取樣在 4874~4998 ns、5018~5062 ns)，才輪到這筆 (G-08)。
- `fc_ph_alloc` 0x0b→0x0c、`fc_pd_alloc` 0x052→0x053 在 5094 ns 那拍看到：最後一個 DW 在 5086 ns 被 pop，下一個 edge (5090 ns) 更新 alloc，所以取樣表上在 5094 ns 才看到新值。
- 交叉驗證：之後的 MRd tag 0x14 從 0xF0000E58 開始讀，它的第一個 CplD 第一個 data DW 是 `59cc0002`，`[7:0]=02` 正是這筆 MWr 寫進 0xE58 的 byte。

**例 2：MRd → CplD (tag 0x16)**

Log：`@ 14186000 RC -> DUT : MRD req_id=0000 tag=16 addr=00000000f0000734 len=2 be=1111/1111`，`@ 14578000 DUT -> RC : CPLD cpl_id=0100 sts=0 bc=8 req_id=0000 tag=16 la=34 len=2 d0=5b970000`
```
rx (link_if):
     14178ns rx_sop=1 rx_eop=0 rx_data=00000002
     14182ns rx_sop=0 rx_eop=0 rx_data=000016ff
     14186ns rx_sop=0 rx_eop=1 rx_data=f0000734
target (tgt_if, --when rd_valid,rd_ready / --when rdata_valid):
     14502ns rd_addr=00000734
     14506ns rd_addr=00000738
     14530ns rdata=5b970000
     14550ns rdata=5b940000
tx (link_if):
     14558ns tx_valid=1 tx_ready=1 tx_sop=1 tx_eop=0 tx_data=4a000002
     14562ns tx_valid=1 tx_ready=1 tx_sop=0 tx_eop=0 tx_data=01000008
     14566ns tx_valid=1 tx_ready=0 tx_sop=0 tx_eop=0 tx_data=00001634
     14570ns tx_valid=1 tx_ready=1 tx_sop=0 tx_eop=0 tx_data=00001634
     14574ns tx_valid=1 tx_ready=1 tx_sop=0 tx_eop=0 tx_data=5b970000
     14578ns tx_valid=1 tx_ready=1 tx_sop=0 tx_eop=1 tx_data=5b940000
```

MRd header：

| DW | 欄位 | bits | 值 | 意義 |
|---|---|---|---|---|
| `00000002` | Fmt / Type | 31:24 | `000` / `00000` | 3DW、無資料，所以是 MRd |
| | Length | 9:0 | 2 | 要讀 2 DW (MRd 沒有 payload，只有 3 拍) |
| `000016ff` | Requester ID / Tag | 31:8 | `0000` / `0x16` | CplD 必須原樣帶回這兩個值 |
| | Last BE / First BE | 7:0 | `f` / `f` | 全部 byte 有效 |
| `f0000734` | Address | 31:2 | 0xF0000734 | offset 0x734 |

CplD header：

| DW | 欄位 | bits | 值 | 意義 |
|---|---|---|---|---|
| `4a000002` | Fmt / Type | 31:24 | `010` / `01010` | 3DW 帶資料的 Completion，所以是 CplD |
| | Length | 9:0 | 2 | 本包 2 DW data |
| `01000008` | Completer ID | 31:16 | `0x0100` | bus 1、dev 0、fn 0 |
| | Status / BCM | 15:12 | `000` / 0 | SC |
| | Byte Count | 11:0 | 8 | `2*4 - 0 - 0` = 8 |
| `00001634` | Requester ID / Tag | 31:8 | `0000` / `0x16` | 和 MRd 相同 |
| | Lower Address | 6:0 | `0x34` | 0x734 的 bit[6:0] = `011_0100`，First BE=`1111`，所以前面沒有 0，LA[1:0]=00 |

時序：parser 在 14194~14474 ns 正在把前一筆 MWr (tag 0x15，55 DW) 寫進 target，所以這筆 MRd 雖然 14186 ns 就到了，要等到 14494 ns 那拍才在 `S_NP_PUSH` 和 completer 握手。`fc_nph_alloc` 0x17→0x18 在握手那個 edge 更新，取樣表上在 14498 ns 看到，這就是 completer 收下請求、歸還 1 個 NPH (MRd 的 NPD = 0)。completer 在 `C_FETCH` 送出 2 次 `rd_valid`，target 依 TB 的隨機延遲回 2 次 `rdata_valid`，之後進 `C_SEND`。14566 ns 時 RC 拉低 `tx_ready`，`tx_valid` 維持 1，`tx_data` 保持 `00001634`。`fc_cplh_cons` 0x16→0x17、`fc_cpld_cons` 0x08b→0x08c (`ceil(2/4)`=1)：14558 ns (sop 那拍) 取樣到的就已經是新值，也就是 TX 一選中這個 CplD 就先記帳，不等整包送完。RC 宣告 Completion credit 為無限 (`fc_inf=30`，bit4 = cplh、bit5 = cpld)，所以不會被 credit 擋住。

**例 3 (簡述)：大的 MRd 會被拆成多個 CplD (tag 0x0A，細節見 L3)**
```
      1194ns rx_sop=1 rx_eop=0 rx_data=00000097     MRd 3DW, Length 0x97 = 151 DW
      1198ns rx_sop=0 rx_eop=0 rx_data=00000aff     ReqID 0000, Tag 0x0a, BE f/f
      1202ns rx_sop=0 rx_eop=1 rx_data=f0000b18     addr 0xF0000B18
```
3 個 CplD 的 header (從 `tx_sop` 握手那拍開始的 3 拍)：`2390ns 4a00003a/0100025c/00000a18`、`3818ns 4a000040/01000174/00000a00`、`4698ns 4a00001d/01000074/00000a00`。後兩包的 `tx_sop` 在前一拍 (3814、4694 ns) 就已經是 1，但那拍 `tx_ready=0`，所以 `tx_data` 保持到下一拍才被收下。
- Length 依序是 58 + 64 + 29 = 151 DW。
- Byte Count 依序是 0x25c = 604 = 151*4、0x174 = 372 = 604-58*4、0x74 = 116 = 372-64*4。
- Lower Address 依序是 0x18、0x00、0x00。
- 第一包 58 DW 的原因：MPS 是 256 B (64 DW)，0xB18 是第 0x2C6 = 710 個 DW，710 mod 64 = 6，所以到 64-DW 邊界還有 64-6 = 58 DW。spec 只要求每個 CplD ≤ MPS，而且除了最後一包以外，每包都要結束在 [RCB](#g-rcb) (64 或 128 B) 邊界上。切在 MPS 對齊邊界是這個 IP 的選擇 (architecture.md 3.2 第 2 步)，剛好也符合 RCB 規則。

### 在波形上觀察

1. `rx_sop` 那一拍的 `rx_data[31:24]`：`40` 後面接 Length 個 payload DW；`00` (MRd) 在 TD=0 時只有 3 拍，`rx_eop` 落在 DW2。TD=1 (`rx_data[15]`=1) 時兩者最後都會多 1 拍 ECRC digest，`rx_eop` 落在 digest 上，例如例 1 提到的 MRd tag 0x0B (`00008088`，1238~1254 ns，中間 1250 ns 有一拍 `rx_valid=0`)。
2. MWr 從頭到尾不會有任何 `tx_*` 回應。在 RC 下一次重用這個 tag 之前，對同一個 tag 搜尋 `tx_data` 都找不到東西，這就是 Posted。
3. `rx_eop` 之後幾拍 parser 才開始 pop (store-and-forward)：`wr_data` 會先依序經過 header DW (例 1 的 5066~5074 ns 可以看到 `40000002`、`00000e1c`、`f0000e54` 經過，那時 `wr_valid=0`)，接著 `wr_valid=1`。`wr_data` 直接接 RX FIFO 的輸出，所以 `wr_valid=0` 的拍子上它的值沒有意義。
4. `wr_be`：第一拍 = First BE、最後一拍 = Last BE、中間 `f`；Length=1 時只有一拍，用 First BE。`wr_valid=1` 且 `wr_ready=0` 時 `wr_addr/wr_data/wr_be` 保持不動 (`wr_valid=0` 的拍子上這三個值沒有意義)。
5. MRd：`rd_valid` 連續送出 (被 `rd_ready` 節流)，`rdata_valid` 晚幾拍依序回來；收齊 chunk 個 `rdata` 之後 `tx_sop` 才出現 (completer 先把資料收進 buffer，再送 CplD)。
6. CplD 的 DW2 `[15:8]` 等於 MRd DW1 `[15:8]` (Tag)，DW2 `[31:16]` 等於 MRd 的 Requester ID。
7. `tx_valid=1 && tx_ready=0` 時 `tx_data` 保持不變，而且 `sop` 到 `eop` 之間 `tx_valid` 不會掉下 (architecture.md 4.3)。
8. Credit 歸還：MWr 的最後一個 DW 在 edge T 被 parser pop，`fc_ph_alloc` +1、`fc_pd_alloc` +ceil(Length/4) 在下一個 edge 更新 (取樣表上在 T+8 ns 看到)。MRd 則是 completer 收下請求的那個 edge 就讓 `fc_nph_alloc` +1 (取樣表上在下一拍看到)。

### 對應 RTL

- `rtl/pcie_tl_rx.sv:266-279`：從 `hdr[0..3]` 拆出 Fmt/Type/TD/EP/Length/Requester ID/Tag/BE/Address (280-285 是 Completion 欄位)。`:279` 依 Fmt[0] 選 DW2 或 DW3 當 Address[31:2]，並把 `[1:0]` 補 0。
- `rtl/pcie_tl_rx.sv:470`：收到 DW0 時用 `f_data[29]` (Fmt[0]) 決定 header 要收 3 個還是 4 個 DW。
- `rtl/pcie_tl_rx.sv:317`：BAR0 hit = `mem_en` 且 Address[63:32]==0 且 mask 後等於 BAR base。miss 的 MWr 在 `:544` 起的 `K_MWR` 分支丟掉並發 `set_ur`，miss 的 MRd 在 `:571` 標成 UR。
- `rtl/pcie_tl_rx.sv:367`：`tgt_wr_addr = (wr_addr_q + cnt*4) & bar0_mask`、`tgt_wr_data = f_data`。`:370` 起依 `cnt` 選 First BE / Last BE / `4'hF`。`:548` 在 Length=1 時讓 Last BE 也用 First BE。
- `rtl/pcie_tl_rx.sv:704-712`：credit 歸還。`np_rel_valid` (= `np_valid && np_ready`，`pcie_tl_completer.sv:95`) 讓 `fc_nph_alloc` 加 1；`pkt_end` 之後 `fc_ph_alloc/fc_pd_alloc` 加上 `S_DECIDE` 算好的 `pend_ph/pend_pd`。
- `rtl/pcie_tl_completer.sv:116` / `:132`：`C_FETCH` 時送出 `tgt_rd_valid`、`tgt_rd_addr = cur_addr + issue_cnt*4`。`:205` 用 `calc_byte_count` (`rtl/pcie_tl_pkg.sv:142`) 算總 Byte Count；`:235-238` 填 CplD 的 Byte Count 和 Lower Address。
- `rtl/pcie_tl_tx.sv:102` 起：`build_cpl_hdr`，`:108` DW1 = `{cpl_id, status, 0, byte_count}`，`:109` DW2 = `{req_id, tag, 0, lower_addr}`。

### 練習

**1.** 在自己的波形裡找一筆 `rx_data[15]` (TD) = 1 的 MWr，逐 bit 解碼，並說明它在 target 端會產生幾拍 `wr_valid`。Verilator 的例子 (tag 0x1A，log `@ 14770000`)：`40008001 / 00001a09 / f0000850 / 46b884eb / d16e57d1`。
<details><summary>答案</summary>

方法：DW0 拆 Fmt/Type/TD/Length，DW1 拆 Tag/BE，DW2 取位址，接著 payload 依 BE 對 byte，最後檢查 DW 總數 = header + Length + TD。

- `40008001`：Fmt=`010`、Type=`00000`，所以是 3DW MWr。bit15 TD=1，Length=1。
- `00001a09`：Requester ID 0、Tag 0x1A、Last BE=`0000` (Length=1 時必須是 0)、First BE=`1001`。
- `f0000850`：offset 0x850。
- `46b884eb`：BE=1001，所以只寫 byte0 和 byte3：0x850←0xEB、0x853←0x46。這是不連續的 BE，Length=1 時合法，本 IP 也不檢查 (5.4)。
- `d16e57d1`：這是 ECRC digest (3+1+1 = 5 拍)。本 IP 不檢查 ECRC，直接丟掉 (architecture.md 1.2)。

Target 端只有 1 拍：`15054ns wr_addr=00000850 wr_data=46b884eb wr_be=9`。digest 不會出現在 `wr_*` 上。
</details>

**2.** 在自己的波形裡找一筆 First BE ≠ `f` 的 MRd，先自己算第一個 CplD 的 Byte Count 和 Lower Address，再和 `tx_data` 對照。Verilator 例子：tag 0x14，addr 0xF0000E58，Length 66，BE 1000/1111。
<details><summary>答案</summary>

方法：Byte Count = Length*4 - First BE 前面的 0 個數 (從 bit0 往上數，數到第一個 1 為止) - Last BE 後面的 0 個數 (從 bit3 往下數)。Lower Address = `{addr[6:2], First BE 前面的 0 個數}`。

First BE=`1000`，前面有 3 個 0；Last BE=`1111`，後面沒有 0。Byte Count = 66*4 - 3 - 0 = 261 = 0x105。addr[6:0] = 0x58，加 3 得 LA = 0x5B。

波形：`13062ns 4a00002a / 01000105 / 0000145b`，log 是 `bc=261 la=5b len=42`。第一包 42 DW 是因為 0xE58/4 = 918，918 mod 64 = 22，64-22 = 42 (L3 會詳細講)。
</details>

**3.** 預測 credit：MWr tag 0x15 的 DW0 是 `40000037`。這筆 MWr 處理完後，`fc_ph_alloc` 和 `fc_pd_alloc` 各增加多少？大約在哪一拍變化？
<details><summary>答案</summary>

Length = 0x37 = 55 DW。PH +1，PD + ceil(55/4) = 14 = 0x0e (`data_credits()` = (55+3)>>2)。變化時間是 parser 消耗掉最後一個 payload DW 之後的下一個 edge (不是 `rx_eop` 那拍，因為要等它從 RX FIFO 被寫到 target)。

Verilator：`14190ns fc_ph_alloc=0e fc_pd_alloc=05a` → `14482ns fc_ph_alloc=0f fc_pd_alloc=068`，0x068-0x05a = 0x0e。這筆 MWr 的 `rx_eop` 在 14174 ns，最後一個 payload DW (`wr_addr=4d0`，`wr_be=3`) 在 14474 ns 寫出，下一個 edge (14478 ns) 更新 alloc，所以取樣表上在 14482 ns 看到。中間就是 `S_MWR` 一拍一拍寫 target (會被 `wr_ready` 節流) 的時間。
</details>

**4.** 如果 RC 把例 2 的 MRd 改用 4DW header 送：`20000002 / 000016ff / 00000000 / f0000734`，DUT 會怎麼處理？如果 DW2 改成 `00000001` 呢？
<details><summary>答案</summary>

方法：看 `pcie_tl_rx.sv:470` (Fmt[0] 決定收 4 DW)、`:279` (4DW 時位址取 DW3)、`:317` (BAR hit 要求 Address[63:32]==0)。

- DW2 = 0：`h_addr_hi`=0，所以仍然 hit，回的 CplD 和例 2 完全相同 (Byte Count 8、LA 0x34)。spec 規定 4 GB 以下必須用 3DW，但依 architecture.md G-17，本 IP 不擋這種情況。
- DW2 = 1：位址是 0x1_F0000734，BAR miss，所以回 Cpl (Fmt `000`、Type `01010`，DW0 = `0a000000`)，Status=`001` (UR)，不帶資料。Byte Count / Lower Address 仍照原請求算 (8 / 0x34，見 `pcie_tl_completer.sv` 的 `np_req.ur` 分支)。parser 在 `S_NP_PUSH` 握手時也會發一個 `err_ur` 脈衝。`pcie_adv_bar_len_test` 裡有 4DW 的直接測試 (`mwr_4dw`、`mrd_4dw`)，可以用來看真的波形。
</details>

**5.** Endianness：例 1 的 MWr 寫完之後，MRd tag 0x14 (First BE `1000`，從 0xE58 開始) 的第一個 CplD 第一個 data DW 是 `59cc0002`。哪個 byte 是 Requester 真正要的？哪個 byte 是例 1 寫進去的？
<details><summary>答案</summary>

Little-endian：`[7:0]`=0x02 在 0xE58、`[15:8]`=0x00 在 0xE59、`[23:16]`=0xCC 在 0xE5A、`[31:24]`=0x59 在 0xE5B。

First BE=`1000`，所以 Requester 只要 0xE5B = 0x59。CplD 的 LA[1:0]=3 告訴 Requester 第一個有效 byte 在 byte lane 3。本 IP 對 MRd 一律讀整個 DW (5.4)，所以 0xE58~0xE5A 也會出現在 data 裡。其中 0xE58 = 0x02 正是例 1 用 Last BE `0001` 寫進去的 `4abda402` 的 `[7:0]`。
</details>

---

## L3. Completion 拆分: MPS / RCB / Byte Count / Lower Address

**目標**:
- 搞懂一筆 [MRd](#g-mrd) 為什麼會回來好幾個 [CplD](#g-cpl)，以及每個 CplD 最長能多長 ([MPS](#g-mps))、可以在哪裡切 ([RCB](#g-rcb) / 對齊邊界)。
- 會從 CplD header 算出 [Byte Count](#g-byte-count) (BC) 和 [Lower Address](#g-lower-address) (LA)，也知道 [First/Last BE](#g-be) 怎麼影響這兩個值。
- 會判斷「這是不是這個請求的最後一個 CplD」，並在 app 端用 `cpl_last` 驗證你的判斷。
- 分清楚兩個方向：DUT 當 [Completer](#g-requester-completer) 時自己切 (tx_*)，DUT 當 Requester 時 Host 切好送進來 (rx_* → cpl_*)。

**跑法**:
```bash
cd sim
make comp WAVES=1 COV=0
make run   TEST=pcie_tl_mps128_test SEED=1 VERB=UVM_MEDIUM
make verdi TEST=pcie_tl_mps128_test SEED=1
# 對照組 (MPS=256B)，練習 2 會用到
make run   TEST=pcie_tl_rc_mem_test SEED=1 VERB=UVM_MEDIUM
# 從 log 找交易 (log 印的時間是 TLP 的 EOP 那一拍；Verilator 的單位是 ps，
# VCS 的單位依 UVM 的 timescale 而定，請先拿一筆交易和 Verdi 的時間對照確認)
# DUT 當 Completer (例 1、練習 2)：
grep LINK_MON pcie_tl_mps128_test_1.log | grep -E "RC -> DUT : MRD|DUT -> RC : CPLD" | head -40
# DUT 當 Requester (例 2、練習 3)：
grep LINK_MON pcie_tl_mps128_test_1.log | grep -E "DUT -> RC : MRD|RC -> DUT : CPLD" | head -40
```

**先開哪些 Verdi 群組**:
- "Errors / config": `cfg_mps` (0 = 128B，1 = 256B)。
- "RC -> DUT (rx TLPs)": `rx_sop/rx_eop/rx_data`，看 [RC](#g-rc) 發來的 MRd，以及 Host 回給 DUT 的 CplD。
- "DUT -> RC (tx TLPs)": `tx_sop/tx_eop/tx_data`，看 DUT 自己切出來的 CplD。
- "App requester: request / write data": `req_valid/req_ready/req_wr/req_addr/req_len/req_first_be/req_last_be/req_tag`。
- "App requester: completions / timeout": `cpl_valid/cpl_ready/cpl_sop/cpl_eop/cpl_last/cpl_tag/cpl_byte_count/cpl_lower_addr/cpl_data`。
- "Flow control: DUT TX consumed": `fc_cplh_cons/fc_cpld_cons`。
- "Flow control: RC limits (DUT TX)": `fc_inf`，看 RC 是不是宣告 Completion [credit](#g-credit) 無限。
- "Target (BAR0) side": `rd_valid/rd_ready/rd_addr`，看 completer 每個 chunk 讀了哪些 [DW](#g-dw)。
- 另外手動加 `tb_top/dut/u_completer` 的 `state chunk off_dw to_bound cur_addr remain bc_rem first_chunk` (pcie_tl.rc 裡沒有)，切法一目了然。`off_dw/to_bound` 是組合邏輯 wire，但 `tb_top.sv` 用 `$fsdbDumpvars(0, tb_top, "+all")` dump 全部訊號，所以 FSDB 裡有 (Verilator 的 VCD 裡也有)。

### 背景

**MPS (Max_Payload_Size)**：一個 [TLP](#g-tlp) 最多能帶多少 payload。軟體寫在 [Device Control](#g-devctl) 的 bit[7:5]：`000`=128B、`001`=256B。Device Capabilities bit[2:0] 宣告硬體能支援的上限 (本 IP 讀回 `00008001`，支援 256B)。規格上這些暫存器是用「PCIe Capability 起點 + 偏移」來定義的：Device Capabilities 是 +0x04、Device Control 是 +0x08、Link Control 是 +0x10。本 IP 的 Capability Pointer (0x34) = 0x40，所以實際位址是 0x44 / 0x48 / 0x50，換一顆 IP 時要先看它的 Capability 放在哪裡。MPS 同時限制 [MWr](#g-mwr) 和 CplD。收到 payload 超過 MPS 的 TLP 是 [Malformed](#g-malformed) (本 IP：`pcie_tl_rx.sv:513` 檢查 MWr、`:516` 檢查 CplD)。本 IP 的生效值 = min(DevCtl[7:5], MPS_SUPPORTED) (`pcie_tl_cfg_space.sv:183`)。

**為什麼要拆**：MRd 本身不帶資料，[Length](#g-length) 欄位最大可以表示 1024 DW (規格上 Requester 送出的長度還不能超過 [Max_Read_Request_Size](#g-mrrs)，也就是 Device Control bit[14:12]；本 IP 沒有遵守，見 G-06)。但回應的 CplD 每個都不能超過 MPS，所以一筆讀取常常要用好幾個 CplD 回。同一個請求的多個 CplD 依位址遞增的順序回來。不同請求 (不同 [Transaction ID](#g-tag)) 的 CplD 之間沒有順序保證，可以交錯。

**RCB (Read Completion Boundary)**：Completer 要拆的時候，切點 (除了最後一個 CplD 的結尾) 必須落在 RCB 的自然對齊位址上。規格上 Root Complex 的 RCB 是 64B 或 128B (由 Root Port 的 Link Control bit 3 回報)；[Endpoint](#g-ep)、Switch 等其他元件當 Completer 時，RCB 固定是 128B。Endpoint 自己的 Link Control bit 3 (0 = 64B、1 = 128B) 是讓軟體告訴它「上游 Root Complex 的 RCB 是多少」，不是 Endpoint 切 CplD 的單位。所以起點沒有對齊時，第一個 CplD 必須停在「某一個」RCB 邊界，不一定是最近的那個 (例 2 的第 1 個 CplD 就跨過 0x8C0，停在 0x900)，或者一次把整個請求回完。單一 CplD 跨過 RCB 邊界沒問題，RCB 只規定「在哪裡切」。規格允許、但不要求 Completer 拆分：請求不超過 MPS 時，回一個 CplD 就可以了。本 IP 的 Link Control 讀回 0 (RO，見 architecture.md 10.2 G-12)，意思是「Root Complex 的 RCB 是 64B」，而且軟體沒辦法改成 128B；本 IP 自己當 Completer 時，依規格 RCB 是 128B。

**本 IP 在兩個方向的做法**:
- DUT 當 Completer (`pcie_tl_completer.sv`)：只在 **MPS 對齊**的邊界切，每個 chunk = min(剩餘 DW, 到下一個 MPS 邊界的 DW 數) (architecture.md 3.2 第 2 點、8.2)。128B 和 256B 的 MPS 邊界都是 128B 對齊，所以符合 Endpoint 當 Completer 時的 RCB (128B)，當然也符合 64B。另一方面，只要跨過 MPS 對齊邊界就一定會切，即使總長度很短 (練習 4)。Completer 一次只處理一個 [NP](#g-non-posted) 請求，因此 DUT 送出的 CplD 不會在不同請求之間交錯。
- DUT 當 Requester：Host (TB 的 `pcie_rc_responder_seq`) 有 50% 機率在 64B RCB 上切 (`chunk = 到 RCB 的 DW + 16×{0,1,2}`)，另外 50% 不主動切 (`chunk = 剩餘 DW`)。兩種情況最後都會再截到 MPS 對齊邊界 (`tb/uvm/common/pcie_tl_cfg.sv` 的 `rcb_bytes=64`、`split_pct=50`，`tb/uvm/seq/pcie_rc_seqs.sv:522-530`)。因為 Endpoint 宣告 Completion credit 無限，requester 要先依「最壞情況每 64B 一個 header」預留 RX 緩衝：`len + 4×(ceil(len/16)+1)` DW (architecture.md 6.3，`pcie_tl_requester.sv:117-120`)。
- 本 IP 不檢查 CplD 的 BC/LA 是否前後一致 (G-10)，也不遵守 MRRS (G-06)。

**Completion header ([3DW](#g-header)) bit 位置** (architecture.md 5.2，TX 組法見 `pcie_tl_tx.sv:106-109`):

| DW | bits | 欄位 |
|---|---|---|
| DW0 | 31:29 / 28:24 | [Fmt](#g-fmt-type)=`010` (有 data) 或 `000` (無 data) / Type=`01010`，合起來 CplD 是 `0x4A`、Cpl 是 `0x0A` |
| DW0 | 15 / 14 / 9:0 | [TD](#g-ecrc) (1 = 尾巴多一個 ECRC digest DW) / [EP](#g-poisoned) (poisoned) / Length (DW 數) |
| DW1 | 31:16 / 15:13 / 12 / 11:0 | [Completer ID](#g-bdf) / [Status](#g-cpl-status) (000=SC) / BCM (固定 0) / **Byte Count** (0 代表 4096) |
| DW2 | 31:16 / 15:8 / 7 / 6:0 | Requester ID / Tag / Reserved / **Lower Address** |

- **Byte Count** = 「包含這一個 CplD 在內，這個請求**還剩**多少有效 byte」。第一個 CplD 的 BC 就是整個請求的 byte 數，之後每個遞減。
- 請求的總 byte 數 (`pcie_tl_pkg.sv:142-157`)：Length>1 時 = Length×4 − (First BE 開頭被關掉的 byte 數) − (Last BE 結尾被關掉的 byte 數)。例如 First BE `1000` 表示只有 byte3 有效，開頭關掉 3 個；Last BE `0111` 表示結尾關掉 1 個。Length=1 時依 First BE 查表 (`0011` → 2)。
- **Lower Address** = 這個 CplD 第一個有效 byte 的 byte 位址 [6:0]。第一個 CplD 是 `{addr[6:2], First BE 開頭被關掉的 byte 數}`，之後的 CplD 從 DW 對齊位址開始，所以 LA[1:0]=00。
- 怎麼判斷最後一個 (`pcie_tl_pkg.sv:107-117`)：`BC + LA[1:0] <= Length×4` 就是最後一個 (Cpl 無 data 或 Status≠SC 也算最後)。意思是剩下的 byte 全部裝得進這個 CplD。
- 怎麼判斷一個 CplD 屬於哪個請求：看 Transaction ID = DW2 的 {Requester ID, Tag}，光看 Tag 不夠。不同 Requester 可以同時用同一個 Tag，這次 run 裡 tag 09 就兩個方向都有。
- Credit：每個 CplD 用掉 CPLH 1 + CPLD ceil(Length/4) (1 credit = 4 DW)。
- 附帶一提，`cpl_*` (還有 `req_*`/`wd_*`，以及 target 端的 `wr_*`/`rd_*`) 都是本 IP 自訂的 [valid/ready](#g-sop-eop) 介面，不是 AXI。整合到 SoC 時，一般會在 IP 外面包一層 AXI bridge，再接到 interconnect / NoC。這屬於整合層的事，不在本 IP 範圍內。

### 真實例子

以下時間、位址、資料都來自 Verilator、seed 1 的 `pcie_tl_mps128_test` (log 結果是 TEST PASSED)。VCS 的亂數序列不同，所以你看到的值和時間會不一樣，但結構相同。在 Verdi 裡可以這樣找等價的交易：在 "RC -> DUT (rx TLPs)" 找 `rx_sop` 上升緣而且 `rx_data[31:24]=00`/`20` (MRd 3DW/4DW) 的那一拍。Length 大於 32 的一定會被拆，小於等於 32 但跨過 128B 對齊邊界的也會被拆 (練習 4)。或在 "DUT -> RC (tx TLPs)" 找 `tx_data[31:24]=4A` 的 CplD。用 DW2[31:16] 的 Requester ID 加上 DW2[15:8] 的 Tag，把同一個請求的 CplD 串起來。先確認 [Enumeration](#g-enumeration) 有寫 DevCtl：rx 上 [CfgWr0](#g-cfg) 的 DW2 是 `01000048` (Bus 1 Dev 0 Fn 0，reg 0x48)，payload 是 `00002810`，bit[7:5]=000，也就是 128B (`pcie_tl_rc_mem_test` 寫的是 `00002830`，即 256B)。`vcd_beats` 的值是在 clk 上升緣前取樣。

**例 1：DUT 當 Completer。RC 讀 218 DW，DUT 切成 8 個 CplD (MPS=128B)**

```
# RC -> DUT MRd (link_if, --when rx_valid,rx_ready)
      1070ns rx_sop=1 rx_eop=0 rx_data=000000da
      1074ns rx_sop=0 rx_eop=0 rx_data=0000097f
      1078ns rx_sop=0 rx_eop=1 rx_data=f0000344
# DUT -> RC 第 1 個 CplD (--when tx_valid,tx_ready，payload 中間省略)
      1690ns tx_sop=1 tx_eop=0 tx_data=4a00000f
      1698ns tx_sop=0 tx_eop=0 tx_data=01000367
      1702ns tx_sop=0 tx_eop=0 tx_data=00000944
      1706ns tx_sop=0 tx_eop=0 tx_data=5a8b0000
      1782ns tx_sop=0 tx_eop=1 tx_data=5a850000
```

| TLP | DW | 欄位 | bits | 值 | 意義 |
|---|---|---|---|---|---|
| MRd | DW0 `000000da` | Fmt/Type | 31:24 | 0x00 | 3DW MRd |
| | | Length | 9:0 | 0x0DA | 218 DW |
| | DW1 `0000097f` | Requester ID / Tag | 31:16 / 15:8 | 0000 / 0x09 | RC，tag 09 |
| | | Last BE / First BE | 7:4 / 3:0 | 0111 / 1111 | 最後一個 DW 少最高 byte |
| | DW2 `f0000344` | Address | 31:2 | 0xF0000344 | [BAR0](#g-bar) (0xF0000000) offset 0x344 |
| CplD#1 | DW0 `4a00000f` | Fmt/Type / Length | 31:24 / 9:0 | 0x4A / 15 | CplD，15 DW |
| | DW1 `01000367` | Completer ID | 31:16 | 0x0100 | Bus 1 Dev 0 Fn 0 |
| | | Status / BCM / BC | 15:13 / 12 / 11:0 | 000 / 0 / 0x367 | SC，BC=871 |
| | DW2 `00000944` | Req ID / Tag / LA | 31:16 / 15:8 / 6:0 | 0000 / 0x09 / 0x44 | 第一個 byte 在 ...44 |

算法：總 byte 數 = 218×4 − 0 − 1 = **871**。MPS 128B = 32 DW。0x344 在 128B 區塊內的 DW offset = (0x344>>2)&31 = 17，所以 to_bound = 32−17 = **15** DW (結尾 0x344+60 = 0x380，剛好是 128B 邊界)。LA = 0x344[6:0] = 0x44 (First BE=1111，不用加 offset)。`u_completer` 在 1102ns 進入 C_CHUNK (`state=1`)，`cur_addr=344`，這時 `off_dw=011`、`to_bound=00f` (這兩個是組合邏輯 wire，Verilator 的 VCD 和 VCS 的 FSDB 裡都有，只是 pcie_tl.rc 沒放，要手動加)。target 端讀了 15 次 (`rd_addr` 0x344..0x37c)。log 裡 tag 09 (req_id 0000) 的全部 CplD:

| # | 起始 offset | Length | BC (log) | 驗算 | LA |
|---|---|---|---|---|---|
| 1 | 0x344 | 15 | 871 | 218×4−1 | 0x44 |
| 2 | 0x380 | 32 | 811 | 871−60 | 0x00 |
| 3 | 0x400 | 32 | 683 | 811−128 | 0x00 |
| 4–7 | 0x480..0x600 | 32 | 555, 427, 299, 171 | 每次 −128 | 0x00 |
| 8 | 0x680 | 11 | 43 | 11×4−1 (Last BE 0111) | 0x00 |

合計 15+6×32+11 = 218 DW。第 8 個：43+0 ≤ 44，是最後一個。`fc_cpld_cons` 從 0x005 加到 0x03c，增加 55 = 4+6×8+3。`fc_cplh_cons` 從 0x09 加到 0x11，增加 8。

**例 2：DUT 當 Requester。App 讀 128 DW，Host 回 5 個 CplD (RCB 64B + MPS 128B)**

```
# req_if (--when req_valid,req_ready)
      1042ns req_wr=0 req_addr=df2e975c86469894 req_len=080 req_first_be=8 req_last_be=f req_tag=00
# link_if rx (--when rx_valid,rx_ready，節錄：各 CplD 的 header 拍、部分 payload 和 eop)
      1218ns rx_sop=1 rx_eop=0 rx_data=4a00001b
      1222ns rx_sop=0 rx_eop=0 rx_data=000001fd
      1226ns rx_sop=0 rx_eop=0 rx_data=01000017
      1230ns rx_sop=0 rx_eop=0 rx_data=a6570000
      1426ns rx_sop=1 rx_eop=0 rx_data=4a000020
      1430ns rx_sop=0 rx_eop=0 rx_data=00000194
      1434ns rx_sop=0 rx_eop=0 rx_data=01000000
      1758ns rx_sop=1 rx_eop=0 rx_data=4a000020
      1762ns rx_sop=0 rx_eop=0 rx_data=00000114
      1974ns rx_sop=1 rx_eop=0 rx_data=4a008020
      1978ns rx_sop=0 rx_eop=0 rx_data=00000094
      2114ns rx_sop=0 rx_eop=1 rx_data=d16e57d1
      2186ns rx_sop=1 rx_eop=0 rx_data=4a000005
      2190ns rx_sop=0 rx_eop=0 rx_data=00000014
      2194ns rx_sop=0 rx_eop=0 rx_data=01000000
      2214ns rx_sop=0 rx_eop=1 rx_data=a6d60000
# req_if app 端 (--when cpl_valid,cpl_ready，只列 sop/eop 拍)
      1354ns cpl_sop=1 cpl_eop=0 cpl_last=0 cpl_tag=00 cpl_byte_count=01fd cpl_lower_addr=17 cpl_data=a6570000
      1494ns cpl_sop=0 cpl_eop=1 cpl_last=0 cpl_tag=00 cpl_byte_count=01fd cpl_lower_addr=17
      2314ns cpl_sop=1 cpl_eop=0 cpl_last=0 cpl_tag=00 cpl_byte_count=0014 cpl_lower_addr=00 cpl_data=a6d20000
      2346ns cpl_sop=0 cpl_eop=1 cpl_last=1 cpl_tag=00 cpl_byte_count=0014 cpl_lower_addr=00
```

請求：位址低 12 bit = 0x894，First BE `1000` 表示第一個有效 byte 在 0x897，Last BE `1111`，總 byte 數 = 128×4 − 3 − 0 = **509** (0x1FD)。

| # | DW0 | Length | 起始位址 | BC (DW1[11:0]) | 驗算 | LA (DW2[6:0]) | BC+LA[1:0] ≤ Len×4 ? |
|---|---|---|---|---|---|---|---|
| 1 | 4a00001b | 27 | 0x894 | 0x1FD=509 | 總數 | 0x17 = 0x14+3 | 512 ≤ 108 否 |
| 2 | 4a000020 | 32 | 0x900 | 0x194=404 | 509−(108−3) | 0x00 | 404 ≤ 128 否 |
| 3 | 4a000020 | 32 | 0x980 | 0x114=276 | 404−128 | 0x00 | 否 |
| 4 | 4a008020 | 32 | 0xA00 | 0x094=148 | 276−128 | 0x00 | 否 (TD=1，尾巴多 digest `d16e57d1`) |
| 5 | 4a000005 | 5 | 0xA80 | 0x014=20 | 148−128 | 0x00 | 20 ≤ 20 是，`cpl_last=1` |

第 1 個為什麼是 27 DW：0x894 到下一個 64B 邊界 0x8C0 是 11 DW。Host 的選項是 11+16×{0,1,2} (11/27/43) 或不切 (剩餘 128 DW)，最後都要截到 MPS 邊界 (0x900，27 DW)。除了 11 以外，選 27、選 43 (截成 27)、不切 (截成 27) 結果都是 27，剛好停在 128B 邊界 0x900 (MPS 上限)，所以從波形分不出 Host 這次有沒有切、選的是哪一個。第 1 個只扣 105 byte (108 − 開頭 3 個無效 byte)。Host (TB) 的寫法在 `pcie_rc_seqs.sv:539`，和 DUT Completer 的 `bc_rem - chunk*4 + first_be_offset` (`pcie_tl_completer.sv:248-249`) 是同一個公式。payload 是 [little-endian](#g-endian) (本 IP stream 的約定，architecture.md 5.3)，`a6570000` 只有 byte3 (bits[31:24]=0xA6) 是有效資料。另一筆 1 DW 讀取 (tag 01，First BE `0011`) 回來 BC=2、LA=0x70，app 端在 1202ns 直接 `cpl_sop=cpl_eop=cpl_last=1`。

### 在波形上觀察

1. `cfg_mps` 在 CfgWr0 寫 reg 0x48 之後的值：mps128_test 是 0，rc_mem_test 是 1。DevCtl 的 reset 值 (`00002810`) 本來就是 128B，所以 mps128 的 `cfg_mps` 從頭到尾都是 0，看不到變化；rc_mem 會在寫入後 (Verilator 是 890ns) 從 0 變成 1。
2. `u_completer.state`：C_CHUNK(1) → C_FETCH(2) → C_SEND(3) 對每個 chunk 跑一輪。`chunk` 在 C_CHUNK 那一拍算出來、拍末寫進暫存器，所以要到 C_FETCH 才看得到新值 (例 1：1102ns state=1 時 chunk 還是 000，1106ns state=2 時變成 00f)。第一輪是 `to_bound` (0x00f)，中間幾輪是 0x020，最後一輪是剩下的 0x00b。
3. C_FETCH 期間 `tgt_if.rd_valid/rd_ready` 的握手次數正好等於 `chunk`，`rd_addr` 連續遞增。
4. 每次 `tx_sop` 且 `tx_data[31:24]=4A`，同一個請求的 CplD，DW1[11:0] 遞減的量等於前一個 CplD 的有效 byte 數。同一個請求的 `cur_addr` 只會往上走 (address 遞增)。
5. `u_completer.cpl_valid` 拉起到 `tx_sop` 之間可能有延遲：例 1 在 1386ns 就 valid，但要等 1690ns 才送。原因有兩段：1386ns 時 TX 正在送一筆 MWr (`u_tx.state=2`，EOP 在 1498ns)；佇列裡還有一筆比 CplD 早排入的 MWr (`u_tx.cpl_p_ahead=01`)，要先讓它走 (1502ns 被選中、1682ns 送完，architecture.md 6.4)。1686ns `sel_cpl=1`，1690ns 才出 `tx_sop`。
6. rx 端不同請求的 CplD 交錯 (Verilator log 第 73–107 行，tag 03/01/04/08/00/0a/09 混在一起；VCS 的 log 行號會不一樣)，但同一個請求的 LA/BC 依序前進。注意這段裡的 tag 09 是 DUT 自己發的 MRd (req_id 0100) 的 CplD，和例 1 那個 RC 發的 tag 09 (req_id 0000) 不是同一筆，這就是為什麼要用 Requester ID + Tag 來分。
7. app 端 `cpl_sop` 比 rx 的 EOP 晚幾拍出現 ([store-and-forward](#g-saf)，例 2 第 1 個：rx EOP 1334ns → `cpl_sop` 1354ns)。`cpl_last` 只在最後一個 CplD 的 eop 拍為 1，而且要搭配 `cpl_valid&&cpl_ready` 才算數 (2338–2342ns `cpl_ready=0` 時它就先掛著)。
8. 每個 CplD 被 TX 選中的那個 clk 邊緣，`fc_cplh_cons` +1、`fc_cpld_cons` +ceil(Len/4) (32 DW → +8，15 DW → +4)，在波形上和 `tx_sop` 同一拍變化。"Flow control: RC limits (DUT TX)" 裡的 `fc_inf=30` 是 bit4 (CPLH) 和 bit5 (CPLD) 為 1，表示 RC 宣告 Completion credit 無限，只計數不擋。

### 對應 RTL

- `rtl/pcie_tl_cfg_space.sv:183`：生效 MPS = min(DevCtl[7:5], MPS_SUPPORTED)，送給 completer 和 rx。
- `rtl/pcie_tl_completer.sv:91-92`：`off_dw` / `to_bound`，算出到下一個 MPS 對齊邊界還有幾個 DW。
- `rtl/pcie_tl_completer.sv:219`：`chunk = min(remain, to_bound)`，決定這個 CplD 的 Length。
- `rtl/pcie_tl_completer.sv:235-238`：BC 填 `bc_rem`，LA 第一個 chunk 填 `{cur_addr[6:2], first_be_offset}`，之後填 `{cur_addr[6:2],2'b00}`。
- `rtl/pcie_tl_completer.sv:248-249`：送完一個 CplD 後更新 `bc_rem`，第一個 chunk 要把 First BE 的 offset 加回來。
- `rtl/pcie_tl_pkg.sv:107-117`：`cpl_is_last()`，用 `BC + LA[1:0] <= Length×4` 判斷最後一個。rx 在 `rtl/pcie_tl_rx.sv:325` 呼叫它 (`h_cpl_last`)，`:588` 存進 `cq_last`，`:383` 再和 `cpl_eop` 做 AND 得到 `cpl_last`。[Completion timeout](#g-cto) 的 ingress snoop 也在 `:189` 用同一個函式。

### 練習

**1.** 在你的波形上找例 1 那個請求的第 2 個 CplD，解出 Length、BC、LA，並驗證 BC 和第 1 個 CplD 的關係。(Verilator 值：`4a000020 / 0100032b / 00000900`)
<details><summary>答案</summary>
方法：DW0[9:0] 是 Length，DW1[11:0] 是 BC，DW2[6:0] 是 LA。用前一個 CplD 的 BC 減去它的有效 byte 數，應該等於這個 BC。
Verilator：Length=0x20=32 DW，BC=0x32B=811，Status=000，LA=0x00 (起點 offset 0x380，128B 對齊)。第 1 個 CplD 是 15 DW、First BE=1111，有效 60 byte，871−60=811，對得上。
</details>

**2.** 如果同一個 MRd (offset 0x344、218 DW、First/Last BE = 1111/0111) 發生在 MPS=256B (`pcie_tl_rc_mem_test`)，DUT 會送幾個 CplD？各自的 Length/BC/LA 是多少？再到 rc_mem 的 log 找一筆真的長讀取驗證你的方法。
<details><summary>答案</summary>
方法：mps_dw=64，第一個 chunk = 64 − ((addr>>2)&63)，之後每個 64 DW，最後一個是剩下的。BC 依序減去有效 byte 數。
預測：(0x344>>2)&63 = 209&63 = 17，所以第一個 47 DW (結尾 0x400)，接著 64、64，剩 218−175 = 43。BC 依序是 871、683 (871−188)、427、171 (=43×4−1)，LA 依序是 0x44、0x00、0x00、0x00，一共 4 個 (MPS=128B 時是 8 個)。
真實驗證：rc_mem log 中 tag 0a 的請求是 `addr=f0000b18 len=151 be=1111/1111`。(0xb18>>2)&63 = 6，所以第一個 58 DW。log 實際是 58/64/29 DW，BC 604/372/116，LA 0x18/00/00。604−232 = 372，372−256 = 116，都對得上。
</details>

**3.** mps128 log 中 app 讀取 tag 04 (`addr=...ae6cf438 len=128 be=1111/1111`) 的 Host CplD 是：`bc=512 la=38 len=18`、`bc=440 la=00 len=32`、`bc=312 la=00 len=16`、`bc=248 la=40 len=16`、`bc=184 la=00 len=32`、`bc=56 la=00 len=14`。為什麼第 4 個的 LA 是 0x40？哪一個會讓 `cpl_last=1`？在你的波形上用同樣方法找一個 LA=40 的 CplD。
<details><summary>答案</summary>
方法：逐一累加起始位址 (前一個起點 + Length×4)，LA = 起點[6:0]，再對每個 CplD 套 `BC+LA[1:0] ≤ Len×4`。
起點依序是 0x438 (到 64B 邊界 2 DW，到 MPS 邊界 0x480 是 18 DW；Host 選 2+16、選 2+32 再被截短，或不切 (128 被截短)，結果都是 18，只有選 2+0 才會不一樣)、0x480、0x500、0x540、0x580、0x600。第 4 個從 0x540 開始，因為第 3 個只走了 16 DW (64B)，停在 64B 邊界，不是 128B 邊界，所以 LA=0x540&0x7F=0x40。這正是 Root Complex 的 RCB=64B 允許的切點 (Endpoint 當 Completer 時就不能這樣切)。前 5 個 BC 都大於 Len×4。第 6 個 56+0 ≤ 56，所以它的 eop 拍 `cpl_last=1`，在 `cpl_valid && cpl_ready` 成立的那一拍釋放 tag 04 (`pcie_tl_rx.sv:678`)。
</details>

**4.** 預測：RC 對 BAR0 offset 0x1FC 發 MRd，Length=2、First BE=1100、Last BE=0011，MPS=128B。DUT 會回什麼？
<details><summary>答案</summary>
方法：先用 `calc_byte_count` 算總數，再用 `to_bound` 判斷會不會切，最後套 LA 和 BC 的更新公式。
總數 = 2×4 − 2 − 2 = 4 byte。(0x1FC>>2)&31 = 31，to_bound = 1，所以整個請求才 2 DW (有效 4 byte)，也會在 0x200 切成 2 個 CplD (本 IP 只要跨過 MPS 對齊邊界就切。規格其實允許只回一個 Length 2、BC 4、LA 0x7E 的 CplD)。#1：Length 1，BC=4，LA={0x1F,2'b10}=0x7E，4+2 ≤ 4 不成立，不是最後一個。#2：起點 0x200，Length 1，BC = 4 − 4 + 2 = 2，LA=0x00，2 ≤ 4 成立，是最後一個。各吃 CPLH 1 + CPLD 1。這是推算出來的結果，本次 run 沒有這筆交易，可以在 `pcie_tl_pkg.sv:142` 和 `pcie_tl_completer.sv:219,248` 對照。
</details>

**5.** 不看波形，預測例 1 的 8 個 CplD 一共讓 `fc_cpld_cons` 和 `fc_cplh_cons` 增加多少，再到 "Flow control: DUT TX consumed" 驗證。
<details><summary>答案</summary>
方法：每個 CplD 的 CPLD = ceil(Len/4)，CPLH = 1。
15 DW → 4，32 DW → 8 (共 6 個 = 48)，11 DW → 3，CPLD 合計 55，CPLH 合計 8。Verilator 實測：送第 1 個之前 `fc_cpld_cons=005`、`fc_cplh_cons=09`；counter 在 TX 選中 CplD 的那個邊緣就會更新，所以最後一個 CplD 的 `tx_sop` (7378ns) 那一拍取樣就已經是 `03c` 和 `11`，差值 0x37=55 和 8。這段時間沒有其他 Completion 插進來 (每次增加的量依序是 4、8、8、8、8、8、8、3)。
</details>

---

## L4. Requester: 應用端發出 MWr / MRd 與 Tag 管理

**目標**:
- 看懂應用端的一筆 `req_*` / `wd_*` 請求怎麼變成 `tx_*` 上的 [MWr](#g-mwr) / [MRd](#g-mrd) [TLP](#g-tlp)，以及為什麼位址在 4GB 以下用 [3DW](#g-header) header、4GB 以上 (高 32 bit 不為 0) 才用 4DW header。
- 了解一個 [Tag](#g-tag) 從配置、outstanding 到釋放的過程 (32 個 tag，永遠先給最小的空 tag)，還有 [Requester ID](#g-bdf) 和 [Bus Master Enable](#g-command) 在其中扮演的角色。
- 會用 [Byte Count](#g-byte-count) / [Lower Address](#g-lower-address) 追蹤「一筆 MRd 被拆成好幾個 [CplD](#g-cpl)」，看懂 `cpl_sop` / `cpl_eop` / `cpl_last` 的差別。
- 觀察多筆讀取同時 outstanding 時，不同 tag 的 Completion 交錯回來的樣子。

**跑法**:
```bash
cd sim
make comp WAVES=1 COV=0
make run TEST=pcie_tl_app_dma_test SEED=1 VERB=UVM_MEDIUM
make verdi TEST=pcie_tl_app_dma_test SEED=1
# 先用 log 找時間點：LINK_MON 印出的時間是該 TLP 最後一拍 (eop) 的時間
# (LINK_MON 是 UVM_MEDIUM 訊息，所以 VERB 一定要給 UVM_MEDIUM)
grep LINK_MON pcie_tl_app_dma_test_1.log | grep -E "DUT -> RC : (MWR|MRD)|RC -> DUT : CPLD" | head -20
```

**先開哪些 Verdi 群組**:
- "Clock / link": `clk`、[`link_up`](#g-link-up)
- "App requester: request / write data": 整組都要。重點是 `req_valid/req_ready`、`req_wr`、`req_addr`、`req_len`、`req_first_be/req_last_be`、`req_tag`、`wd_valid/wd_ready/wd_last/wd_data`
- "DUT -> RC (tx TLPs)": `tx_valid/tx_ready/tx_sop/tx_eop/tx_data`
- "RC -> DUT (rx TLPs)": `rx_valid/rx_ready/rx_sop/rx_eop/rx_data`
- "App requester: completions / timeout": `cpl_valid/cpl_ready`、`cpl_sop/cpl_eop/cpl_last`、`cpl_tag`、`cpl_byte_count`、`cpl_lower_addr`、`cpl_status`、`cpl_data`，另外 `cto_valid` 在這個 test 應該一直是 0
- "Flow control: RC limits (DUT TX)" 加 "Flow control: DUT TX consumed": `fc_ph_*`、`fc_pd_*`、`fc_nph_*` 的 limit 和 cons，以及 `fc_inf`
- "Errors / config": `cfg_bus_master_en`、`cfg_completer_id`、`err_unexp_cpl`
- 群組裡沒有、要自己加的訊號 (從 `tb_top/dut/u_requester` 拉): `tag_busy[31:0]`、`tag_outstanding[31:0]`、`free_tag[4:0]` (和 `req_tag` 是同一條線)、`rsv_total[15:0]`、`p_pending`、`p_valid`、`np_valid`、`np_full`。另外加 `tb_top/dut/u_tx/state` (0 = T_IDLE、1 = T_HDR、2 = T_DATA)

### 背景

**[Posted](#g-posted) 和 [Non-Posted](#g-non-posted) 的差別。** MWr 是 Posted：送出去就算完成，對方不回任何東西。MRd 是 Non-Posted：對方 (這裡是 [RC](#g-rc)) 一定要回 CplD 把資料帶回來。[Requester](#g-requester-completer) 會在 MRd 裡放一個 **Tag**，RC 回 CplD 時照抄這個 Tag 和 Requester ID，Requester 就靠 (Requester ID, Tag) 這組值認出這個 CplD 是回給哪一筆讀取的。

**Memory Request 的 header** (bit[31:24] 是 Byte 0，見 architecture 5.2):

| DW | bits | 欄位 | 本 IP TX 填的值 |
|---|---|---|---|
| DW0 | 31:29 | [Fmt](#g-fmt-type): bit31 = 1 表示 TLP Prefix，一般 TLP 為 0；bit30 表示有沒有 data；bit29 = 0 為 3DW、1 為 4DW | MWr `01x`，MRd `00x` |
| DW0 | 28:24 | Type, `00000` 代表 Memory | `00000` |
| DW0 | 22:20 / 15 / 14 / 13:12 | TC / [TD](#g-ecrc) / [EP](#g-poisoned) / Attr[1:0] (Attr[2] 在 bit 18) | 全部 0 (architecture 3.6 第 5 點) |
| DW0 | 9:0 | [Length](#g-length)，以 [DW](#g-dw) 為單位，0 代表 1024 | `req_len[9:0]` (`req_len` 是 11 bit，1..1024) |
| DW1 | 31:16 | Requester ID = {Bus[15:8], Dev[7:3], Func[2:0]} | `cfg_completer_id` |
| DW1 | 15:8 | Tag | MWr 固定 0 (spec 沒有規定 Posted Request 的 Tag 要填什麼，接收端也不用它來比對；這是本 IP 自己的選擇)；MRd 為 `{3'b000, tag[4:0]}` |
| DW1 | 7:4 / 3:0 | [Last DW BE](#g-be) / First DW BE | `req_len==1` 時 Last BE 強制為 0 (spec 規定 1 DW 的請求 Last BE 必須是 0000) |
| DW2 | 31:2 | 3DW 時為 Address[31:2] (bit[1:0] 保留為 00) | |
| DW2/DW3 | | 4DW 時 DW2 = Address[63:32]、DW3 = Address[31:2] | |

在波形上，`tx_data[31:24]` 這個 byte 就能直接看出 TLP 種類: `0x00` 是 MRd 3DW、`0x20` 是 MRd 4DW、`0x40` 是 MWr 3DW、`0x60` 是 MWr 4DW、`0x4a` 是 CplD、`0x0a` 是 Cpl。這顆 IP 只在 `req_addr[63:32] != 0` 時才用 4DW (`pcie_tl_tx.sv:86-87`)；位址在 4GB 以下一律用 3DW。這也是 spec 的規定：4GB 以下的位址不可以用 4DW header。

**Byte Enable**: First BE 指 payload 第一個 DW 裡哪些 byte 有效，Last BE 指最後一個 DW。payload 是 [little-endian](#g-endian)，BE[i] 對應 `data[8i+7:8i]` (architecture 5.3)。

**Completion (CplD) header**:

| DW | bits | 欄位 |
|---|---|---|
| DW0 | 31:24 | `0x4a` (Fmt 010 = 3DW 帶 data，Type 01010 = Cpl)；9:0 為 Length |
| DW1 | 31:16 / 15:13 / 12 / 11:0 | Completer ID / [Status](#g-cpl-status) (000 = SC) / BCM / **Byte Count** (0 代表 4096) |
| DW2 | 31:16 / 15:8 / 6:0 | Requester ID / Tag / **Lower Address** |

- **Byte Count** 是「包含這個 CplD 在內，這筆讀取還剩多少 byte 沒送」。
- **Lower Address** 是這個 CplD 第一個有效 byte 的位址 bit[6:0]。應用端看 `LA[1:0]` 就知道第一個 DW 從哪個 byte 開始有效。
- Completer 可以把一筆讀取拆成多個 CplD，但同一筆讀取的 CplD 一定要依位址遞增的順序回來；不同 tag 之間才可以亂序。
- 本 TB 的 RC 模型每次從還沒回完的讀取裡隨機挑一筆來回 (`tb/uvm/seq/pcie_rc_seqs.sv:497`)。有 50% 的機率 (`split_pct`) 會在 64-byte ([RCB](#g-rcb)) 邊界切：這個 CplD 先送到下一個 64B 邊界，再多帶 0 到 2 個完整的 64B 區塊 (`pcie_rc_seqs.sv:525-528`)；不論有沒有切，CplD 都不會超過 [MPS](#g-mps)，也不會跨過 MPS 對齊的邊界 (`pcie_rc_seqs.sv:522-530`)。所以每個切點都落在 64B 對齊的位址上。
- 本 IP 判斷「最後一個 CplD」的規則 (`pcie_tl_pkg.sv:107-117`): 不帶 data、Status ≠ SC，或 `Byte Count + LA[1:0] <= Length×4`，三者之一成立即是。

**Tag 與預留**:
- Tag 只有 5 bit (32 個)，沒有 Extended Tag (architecture 1.2)。
- Tag 的狀態依序為 FREE → QUEUED (應用端握手) → ACTIVE (MRd 最後一拍送出，此時 `tag_outstanding` 才為 1) → ARRIVED (最後一個 CplD 已進 RX buffer、還沒交付完，`tag_outstanding` 仍為 1) → FREE (應用端收走最後一個 CplD 的最後一拍)。逾時的話會改走 QUAR → DRAIN → FREE (見 `pcie_tl_requester.sv:219-235`，L7 再細看)。
- [Endpoint](#g-ep) 對 Completion 宣告無限 [credit](#g-credit)，所以應用端每發一筆 MRd，IP 在握手那一拍就要先在 RX buffer 預留 `len + 4×(ceil(len/16)+1)` 個 DW (architecture 6.3)，總量不能超過 `CPL_BUDGET`。依 tb 的參數，`pcie_tl_top.sv:126` 算出 2048 − 4×(8+8) − 4×(64+8) = 1696 DW。
- 文件 6.3 的第二點 (接受條件裡的「`rsv_total == 0` 或」) 和最後一點 (第一筆讀取一定接受) 都是舊描述。現在的 RTL 沒有這個例外 (`pcie_tl_requester.sv:126-128`，G-09 已修正)。

**Flow control**: MWr 消耗 PH 1 個加 PD `ceil(len/4)` 個；MRd 只消耗 NPH 1 個 (architecture 6.2)。

**[Ordering](#g-ordering)**: spec 的 ordering 表規定 Read Request 不可以越過較早的 Posted Request (只有 IDO 有例外)，所以 MRd 排在較早的 MWr 後面本來就是 spec 的要求。本 IP 的做法是：只要 P header 佇列不是空的，MRd 就不能送。比 spec 更嚴格的地方在於，即使那筆 MWr 的 payload 還沒到齊、TX 其實閒著，MRd 也一樣被擋 (architecture 6.4、G-08)。

**Bus Master Enable (Command bit 2)** 為 0 時 `req_ready` 一直是 0。這條規則在 RTL 裡對 MWr 也成立 (`pcie_tl_requester.sv:149-151`)，architecture 3.7 只寫了 MRd 的部分。唯一的例外是 link down 之後，要被丟棄的 MWr header 不管 BME 都會 ready=1 (`req_wr && drop_hdr_now` 那一項)。

**和真實元件的差異**:
- 不遵守 [MRRS](#g-mrrs) (G-06)。`req_len` 最大 1024 DW 都會變成一筆 MRd 送出；真實元件要依 MRRS 切成多筆。
- MWr 長度不檢查 MPS (G-07)。應用端要自己保證 `req_len` 不超過 MPS。
- 不檢查請求有沒有跨 4KB 邊界 (spec 禁止跨 4KB)，要由應用端保證 (architecture 4.3)。
- TC / Attr 固定為 0，沒有 Relaxed Ordering / No Snoop；TD = 0，不產生 ECRC。
- RX 不檢查 Byte Count 和 Lower Address 是否一致 (G-10)。

### 真實例子

以下的時間、位址、資料都來自 Verilator、seed 1 的 run。VCS 的亂數序列不同，`pcie_app_rand_seq` 的讀寫比例、位址、長度、BE，以及 RC 模型的 CplD 回覆順序、切法、延遲都是亂數，所以你看到的數值和時間會不一樣，也不保證有同樣的情境 (例如 tag 0 不一定是 4DW、不一定被拆成 3 個 CplD)。會一樣的只有 TLP 格式、交易流程和訊號之間的因果關係；Requester ID 0x0100 ([enumeration](#g-enumeration) 固定設定 bus 1、dev 0) 和 RC 的 credit 初始值這類設定值也相同。在 Verdi 找對應交易的方法:
- 先用上面的 grep 從 log 找 `DUT -> RC : MRD` 或 `MWR` 的時間。這次 run 的 log 時間單位是 ps (4354000 = 4354 ns)，你的 log 請以自己的單位為準。
- 或者在 nWave 加一條 `tx_data[31:24]` 的 sub-bus，用 search by value 找 `20` (MRd 4DW)、`40` (MWr 3DW)，對 `rx_data[31:24]` 找 `4a` (CplD)。payload 的 DW 也可能剛好是這些值，所以一定要確認那一拍 `tx_sop` / `rx_sop` = 1。
- 時脈週期是 4 ns。
- **列表的時間慣例**: 列表上的時間是 clk 上升緣，值是那個上升緣「之前」的值 (也就是 flop 取樣到的值)。`valid && ready` 的握手就發生在列出來的那個上升緣。暫存器的輸出在 Verdi 上會畫在前一個上升緣 (早 4 ns)。例如列表寫 `tag_outstanding` 在 4358ns 變 1，在 Verdi 上會看到它在 4354ns 那個 edge 就跳起來。

**例 1: 3DW MWr (32-bit 位址，Length 9，First BE = 1110)**

```
# req_if: 握手 (req_valid && req_ready)
      5158ns req_wr=1 req_addr=000000006a738ee4 req_len=009 req_first_be=e req_last_be=f req_tag=06
# req_if: wd_* 在 5162..5210ns 收了 9 拍，wd_last=1 在 5210ns (data 首拍 c77550dd，末拍 f6702c42)
# link_if --when tx_valid,tx_ready
      5470ns tx_sop=1 tx_eop=0 tx_data=40000009
      5474ns tx_sop=0 tx_eop=0 tx_data=010000fe
      5478ns tx_sop=0 tx_eop=0 tx_data=6a738ee4
      5482ns tx_sop=0 tx_eop=0 tx_data=c77550dd
      5486ns tx_sop=0 tx_eop=0 tx_data=2dff1191
      5498ns tx_sop=0 tx_eop=0 tx_data=77f71fd8
      5510ns tx_sop=0 tx_eop=0 tx_data=bd6e391a
      ...(5514-5526ns 共 4 拍)
      5530ns tx_sop=0 tx_eop=1 tx_data=f6702c42
```

| DW | 欄位 | bits | 值 | 意義 |
|---|---|---|---|---|
| DW0 `40000009` | Fmt / Type | 31:29 / 28:24 | 010 / 00000 | 3DW、帶 data、Memory，所以是 MWr |
| | TC, TD, EP, Attr | | 0 | IP 固定值 |
| | Length | 9:0 | 0x009 | 9 DW |
| DW1 `010000fe` | Requester ID | 31:16 | 0x0100 | Bus 1, Dev 0, Func 0，等於 `cfg_completer_id` |
| | Tag | 15:8 | 0x00 | 本 IP 的 MWr 一律填 0。握手時的 `req_tag=06` 對 MWr 沒有意義 |
| | Last BE / First BE | 7:4 / 3:0 | f / e | 第一個 DW 的 byte0 不寫 |
| DW2 `6a738ee4` | Address[31:2] | 31:2 | 位址 0x6a738ee4 (bit[1:0] 保留為 00) | addr[63:32]=0，所以用 3DW |
| Data0 `c77550dd` | | | | 0x6a738ee4 的 byte (`dd`) 被 BE 遮掉；0x6a738ee5 起依序寫入 `50`、`75`、`c7` |

有效 byte 數 = 9×4 − 1 (First BE 前面有 1 個 0) − 0 (Last BE 尾端沒有 0) = 35 byte。

Credit 在 TX 選中這筆的那一拍累加 (5462ns 的 edge，列表在 5466ns 取樣到新值):
- `fc_ph_cons` 由 0x0f 變成 0x10 (+1)。
- `fc_pd_cons` 由 0x0b1 變成 0x0b4 (+3，ceil(9/4)=3)。
- 檢查式: PH 為 (0x2e − (0x0f+1)) mod 256 = 0x1e ≤ 128，PD 為 (0x1a1 − (0x0b1+3)) mod 4096 = 0x0ed ≤ 2048，所以可以送。
- 5490-5494ns 和 5502-5506ns 這兩段 `tx_ready=0` (各 2 拍，sop 那拍 5466ns 也有 1 拍)，這是 [DLL](#g-dll) 模型在 backpressure，這段期間 `tx_data` 保持不變。

**例 2: 兩筆 outstanding 的 4DW MRd (tag 0、tag 1)，tag 0 被拆成 3 個 CplD**

```
# req_if 握手
      1214ns req_wr=0 req_addr=c325d75605e09df0 req_len=058 req_first_be=c req_last_be=f req_tag=00
      3294ns req_wr=0 req_addr=497a316bdfbf355c req_len=080 req_first_be=f req_last_be=f req_tag=01
# link_if --when tx_valid,tx_ready
      4342ns tx_sop=1 tx_eop=0 tx_data=20000058
      4346ns tx_sop=0 tx_eop=0 tx_data=010000fc
      4350ns tx_sop=0 tx_eop=0 tx_data=c325d756
      4354ns tx_sop=0 tx_eop=1 tx_data=05e09df0
      4362ns tx_sop=1 tx_eop=0 tx_data=20000080
      4366ns tx_sop=0 tx_eop=0 tx_data=010001ff
      4370ns tx_sop=0 tx_eop=0 tx_data=497a316b
      4378ns tx_sop=0 tx_eop=1 tx_data=dfbf355c
# dut.u_requester --change (1000..6000ns 的完整輸出)
      1002ns tag_busy=00000000 tag_outstanding=00000000 rsv_total=0000 free_tag=00   <- 視窗內第一個取樣 (起始值)
      1218ns tag_busy=00000001 tag_outstanding=00000000 rsv_total=0074 free_tag=01   <- tag 0 握手 (1214)
      3298ns tag_busy=00000003 tag_outstanding=00000000 rsv_total=0118 free_tag=02   <- tag 1 握手 (3294)
      3334ns tag_busy=00000007 tag_outstanding=00000000 rsv_total=015f free_tag=03   <- tag 2 握手 (3330，len 0x33)
      3378ns tag_busy=0000000f tag_outstanding=00000000 rsv_total=0197 free_tag=04   <- tag 3 握手 (3374，len 0x28)
      4346ns tag_busy=0000001f tag_outstanding=00000000 rsv_total=021f free_tag=05   <- tag 4 握手 (4342，len 0x68)
      4358ns tag_busy=0000001f tag_outstanding=00000001 rsv_total=021f free_tag=05   <- tag 0 的 MRd 送完 (eop 4354)
      4382ns tag_busy=0000001f tag_outstanding=00000003 rsv_total=021f free_tag=05   <- tag 1 的 MRd 送完 (eop 4378)
      4830ns tag_busy=0000003f tag_outstanding=00000003 rsv_total=0228 free_tag=06   <- tag 5 握手 (4826，len 1，預留 9 DW)
      5798ns tag_busy=0000003e tag_outstanding=00000002 rsv_total=01b4 free_tag=00   <- tag 0 最後一個 CplD 交付完 (5794)
```

tag 0 的 MRd 解碼:

| DW | 欄位 | 值 | 意義 |
|---|---|---|---|
| `20000058` | Fmt / Type / Length | 001 / 00000 / 0x58 | 4DW、不帶 data，所以是 MRd，讀 88 DW |
| `010000fc` | RID / Tag / LBE / FBE | 0x0100 / 0x00 / f / c | First BE 1100，前 2 byte 不要 |
| `c325d756` | Address[63:32] | 0xc325d756 | 高 32 bit 不為 0，所以用 4DW |
| `05e09df0` | Address[31:2] | 0x05e09df0 | |

- MRd 只消耗 NPH: `fc_nph_cons` 在 4338ns 的 edge 由 00 加到 01 (列表在 4342ns 取樣到 01)，第二筆在 4358ns 的 edge 加到 02 (limit 0x10)。
- 預留量: 88 + 4×(ceil(88/16)+1) = 88 + 4×7 = 116 = 0x74；tag 1 為 128 + 4×9 = 164 = 0xa4；0x74 + 0xa4 = 0x118，和波形相符。
- tag 0 在 1214ns 就被接受了，卻到 4342ns 才送出。原因是這段期間 P 佇列幾乎一直不是空的 (`p_pending=1`)；P 佇列變空的那幾段 (最長的一段是 4138-4334ns)，TX 都正在送前一筆 MWr (`u_tx.state != 0`)，到 4338ns TX 回到 idle 才選中這筆 MRd。最能看出 G-08 規則的是 1414-1514ns：這段 TX 完全閒著 (`state=0`)，但 P 佇列裡那筆 MWr 的 payload 還沒到齊 (`p_pending=1`、`p_valid=0`)，所以 MRd 還是不能送。
- tag 4 的 MRd 從 3822ns 就 `req_valid=1`，卻到 4342ns 才握手，因為 NP FIFO (深度 4) 被 tag 0..3 塞滿了 (`np_full=1`)。tag 0 在 4338ns 被 TX 取走後才空出位置。

RC 回的第一個 CplD (tag 0)，以及它在應用端的樣子:
```
# link_if --when rx_valid,rx_ready
      4566ns rx_sop=1 rx_eop=0 rx_data=4a000004
      4570ns rx_sop=0 rx_eop=0 rx_data=0000015e
      4574ns rx_sop=0 rx_eop=0 rx_data=01000072
      4578ns rx_sop=0 rx_eop=0 rx_data=f70c0000
      4582ns rx_sop=0 rx_eop=0 rx_data=f70d0000
      4586ns rx_sop=0 rx_eop=0 rx_data=f70e0000
      4590ns rx_sop=0 rx_eop=1 rx_data=f70f0000
# req_if --when cpl_valid (前面 4538-4586ns 是 tag 1 的 9 DW CplD 先交付)
      4610ns cpl_ready=1 cpl_tag=00 cpl_sop=1 cpl_eop=0 cpl_last=0 cpl_byte_count=015e cpl_lower_addr=72 cpl_status=0 cpl_data=f70c0000
      4614ns cpl_ready=1 cpl_tag=00 cpl_sop=0 cpl_eop=0 cpl_last=0 cpl_byte_count=015e cpl_lower_addr=72 cpl_status=0 cpl_data=f70d0000
      4618ns cpl_ready=0 cpl_tag=00 cpl_sop=0 cpl_eop=0 cpl_last=0 cpl_byte_count=015e cpl_lower_addr=72 cpl_status=0 cpl_data=f70e0000
      4622ns cpl_ready=1 cpl_tag=00 cpl_sop=0 cpl_eop=0 cpl_last=0 cpl_byte_count=015e cpl_lower_addr=72 cpl_status=0 cpl_data=f70e0000
      4626ns cpl_ready=1 cpl_tag=00 cpl_sop=0 cpl_eop=1 cpl_last=0 cpl_byte_count=015e cpl_lower_addr=72 cpl_status=0 cpl_data=f70f0000
```

| DW | 欄位 | bits | 值 | 意義 |
|---|---|---|---|---|
| `4a000004` | Fmt / Type / Length | | 010 / 01010 / 4 | CplD，4 DW |
| `0000015e` | Completer ID / Status / BCM / BC | 31:16 / 15:13 / 12 / 11:0 | 0x0000 / 000 / 0 / 0x15e | RC 回的、SC、還剩 350 byte |
| `01000072` | Requester ID / Tag / LA | 31:16 / 15:8 / 6:0 | 0x0100 / 0x00 / 0x72 | 和 DUT 的 ID、tag 0 相符，所以是 expected |

log 裡 tag 0 這筆讀取的三個 CplD (`grep "RC -> DUT : CPLD" pcie_tl_app_dma_test_1.log | grep "tag=00"` 的前三行，已省略 `UVM_INFO`、元件路徑和 `d0=`；後面 7458ns 起的是 6010ns 那筆重新拿到 tag 0 的讀取):
```
@ 4590000: RC -> DUT : CPLD cpl_id=0000 sts=0 bc=350 req_id=0100 tag=00 la=72 len=4
@ 5146000: RC -> DUT : CPLD cpl_id=0000 sts=0 bc=336 req_id=0100 tag=00 la=00 len=64
@ 5674000: RC -> DUT : CPLD cpl_id=0000 sts=0 bc=80  req_id=0100 tag=00 la=00 len=20
```

| CplD | 起始 byte 位址 | BC | LA | Length | 這個 CplD 的有效 byte | BC + LA[1:0] ≤ Len×4 ? |
|---|---|---|---|---|---|---|
| 1 | 0x…9df0 + 2 = 0x…9df2 | 88×4−2−0 = 350 | 0x9df2 & 0x7f = 0x72 | 4 (到 64B 邊界 0x9e00) | 16 − 2 = 14 | 352 ≤ 16 不成立，不是最後 |
| 2 | 0x…9e00 | 350−14 = 336 | 0x00 | 64 (= 256B MPS) | 256 | 336 ≤ 256 不成立 |
| 3 | 0x…9f00 | 336−256 = 80 | 0x00 | 20 | 80 | 80 ≤ 80 成立，是最後一個 |

- 第 3 個 CplD 在應用端從 5698ns (`cpl_sop=1`) 交付到 5794ns (`cpl_eop=1 cpl_last=1`)。
- 在 5794ns 這個握手的 edge，`tag_busy[0]` 清 0，`rsv_total` 由 0x228 降為 0x1b4 (減 0x74)。列表在 5798ns 才取樣到新值。
- 6010ns 下一筆 MRd 拿到的又是 tag 0，因為 0 是最小的空 tag。
- 同一段時間 tag 1 的 CplD (4518ns，bc=512 la=5c len=9) 比 tag 0 的更早到 (tag 0 的 MRd 明明比較早送)，可見不同 tag 的 CplD 可以交錯、亂序回來。

### 在波形上觀察

1. 在 `cfg_bus_master_en` 變成 1 (CfgWr 0x004 ← 6；Verdi 上在 1002ns 的 edge 跳起來，列表在 1006ns 取樣到 1) 之前，`req_ready` 一直是 0，之後才會是 1。`cfg_completer_id` 在第一次 [CfgWr0](#g-cfg) 之後變成 0x0100 (Verdi 上 286ns，列表 290ns)，之後每個 MWr/MRd 的 DW1[31:16] 都是這個值。
2. `req_tag` 是組合邏輯，隨時顯示目前最小的空 tag，只有在 `req_wr=0` 的握手當拍才有意義。過了握手那個 edge，`tag_busy` 就多出一個 bit，`free_tag` 跳到下一個空 tag。
3. `tag_outstanding` 不是在握手時更新，而是在該 MRd 的 `tx_eop` 被接受的那個 edge 才更新。Verdi 上在 4354ns 跳成 1，列表要到下一拍 4358ns 才取樣到 1。
4. MWr 的 `req` 握手和 `wd_*` 是兩條獨立的通道。`p_valid` 要等 `wd_last` 收進來才成立；在那之前 `p_pending=1` 就已經擋住所有 MRd (例 2 的 1414-1514ns；`wd_last` 在 1514ns 的 edge 收進來，`p_valid` 隨後成立)。
5. 同一個 MRd 的多個 CplD: `cpl_byte_count` 逐次遞減。從第二個開始，CplD 都從 64B 對齊的位址開始，所以 `cpl_lower_addr` 的 bit[1:0] = 0，值是 0x00 或 0x40 (這個例子剛好都是 0x00)。`cpl_eop` 每個 CplD 都有，`cpl_last` 只在最後一個出現。
6. RX 是 [store-and-forward](#g-saf)。`rx_eop` (4590ns) 之後約 20ns，`cpl_*` 才開始交付；應用端拉低 `cpl_ready` 時 (列表 4618ns 那拍)，`cpl_data` 會保持不變。
7. `fc_ph_cons` / `fc_pd_cons` 只在 MWr 被 TX 選中時跳，`fc_nph_cons` 只在 MRd 被選中時跳。`fc_inf=30` 表示對方的 CPLH / CPLD 是無限 credit。
8. 整個 test 期間 `err_unexp_cpl` 和 `cto_valid` 都應該維持 0。

### 對應 RTL

- `rtl/pcie_tl_requester.sv:149-151`: `req_ready` = (`req_wr && drop_hdr_now`，link down 後丟棄 header 用) 或 `link_up && bus_master_en &&` (MWr: P header FIFO 未滿；MRd: NP FIFO 未滿 `&& tag_avail && rsv_ok`)。
- `rtl/pcie_tl_requester.sv:87-96`: 從 31 往 0 掃 (`:90`)，最後留下的就是最小的空 tag；`:97` 把它接到 `req_tag`；`:110-111` 在 len=1 時把 Last BE 清 0，MWr 的 Tag 填 0。
- `rtl/pcie_tl_requester.sv:117`: `cpl_rsv()` 計算預留量 `len + 4×(ceil(len/16)+1)`；`:128` 是 `rsv_ok` 的比較式。
- `rtl/pcie_tl_tx.sv:86-87`: `is64 = addr[63:32] != 0`，`fmt = {0, wr, is64}`；`:90` 組出 DW1 = {Requester ID, Tag, Last BE, First BE}；`:142-155` 是仲裁: Cpl 只有在沒有比它早排入的 P header 時 (`cpl_p_ahead == 0`，`:147`) 才優先，其次是 P (P 佇列不空時會擋住 NP，`:149-150`)，最後才是 NP。
- `rtl/pcie_tl_rx.sv:327-328`: `h_cpl_expected` 條件為 Requester ID 相符、Tag[7:5]=0、`tag_outstanding[tag]`；`:380-383` 產生 `cpl_sop/eop/last`；`:678` 在最後一拍握手時發出 `tag_free_valid`。
- `rtl/pcie_tl_top.sv:391`: TX 的 `requester_id` 接 `completer_id`。後者由 `rtl/pcie_tl_cfg_space.sv:187` 組成 `{bus_q, dev_q, FUNC_NUM}`，bus/dev 在 `:149-150` 從 CfgWr0 擷取。

### 練習

**1.** 在你的波形上找 tag 1 的 MRd (Verilator 這次剛好是 4DW；你的 run 可能是 3DW)，解碼它，並預測 RC 回的第一個 CplD 的 BC、LA、Length (假設 RC 在下一個 64B 邊界切)。
<details><summary>答案</summary>

方法: 先讀 DW0 的 Length，再讀 DW1 的 BE，算出 BC = Len×4 − FBE 前導 0 − LBE 尾端 0。LA = (位址 + FBE 前導 0)[6:0]。到 64B 邊界的 DW 數 = (0x40 − (LA & 0x3c)) / 4。

Verilator 的例子: `20000080 / 010001ff / 497a316b / dfbf355c` 解出 Length=128、Tag=1、BE=f/f、位址 0x497a316bdfbf355c。所以 BC = 512 (0x200)、LA = 0x5c、Length = (0x40 − 0x1c)/4 = 9。實際收到的是 `4a000009 / 00000200 / 0100015c` (4434ns)，完全相符。
</details>

**2.** 找一筆 3DW、len=1 的 MRd 和它的 CplD，算 BC、LA，並說明 `cpl_sop`、`cpl_eop`、`cpl_last` 會怎麼出現，以及有效資料在 `cpl_data` 的哪幾個 bit。
<details><summary>答案</summary>

Verilator 的例子是 tag 6: tx 為 `00000001 / 01000601 / 39765378` (11458-11466ns)，解出 Fmt=000 (3DW MRd)、Len=1、Tag=6、LBE=0、FBE=0001、位址 0x39765378。

- len=1 時 BC 查 First BE 表，0001 只有 1 個 byte，所以 BC=1。
- LA = 0x78 + 0 = 0x78。
- RC 回 `4a000001 / 00000001 / 01000678` (12422-12434ns)。1 + 0 ≤ 4，所以是最後一個 CplD。
- 應用端在 12494ns 同一拍出現 `cpl_sop=1 cpl_eop=1 cpl_last=1`，有效 byte 是 `cpl_data[7:0]` (LA[1:0]=0，FBE bit0)，值為 0x00。
- 從 MRd 送出到 CplD 回來隔了快 1 us，因為 RC 模型每次從還沒回完的讀取裡隨機挑一筆來回，所以 tag 8、9、5 的 CplD 先回來了。
- CplD 在 12434ns 就收完，卻到 12494ns 才交付 (平常只隔 20ns)，因為 RX 只有一條路徑，前面 tag 8 的 CplD 還在交付 (12318-12474ns)，要等它交付完才輪到 tag 6。
</details>

**3.** 預測第三筆 MRd (Verilator 這次是 len=0x33；請用你波形上的 `req_len`) 握手後，`rsv_total` 會變成多少。
<details><summary>答案</summary>

預留量 = 51 + 4×(ceil(51/16)+1) = 51 + 4×5 = 71 = 0x47。握手前 `rsv_total` 是 0x118，所以握手後是 0x118 + 0x47 = 0x15f。波形上 3330ns 握手 (`req_tag=02`)，Verdi 上 `rsv_total` 在 3330ns 那個 edge 就變成 0x15f (列表在 3334ns 取樣到)。只要 `rsv_total` 加上新的預留量超過 1696，`req_ready` 對 MRd 就會掉成 0。
</details>

**4.** 找一筆 3DW MWr，預測 `fc_ph_cons` / `fc_pd_cons` 會怎麼變，並用 gating 公式確認它可以送出。
<details><summary>答案</summary>

Verilator 的例子: `40000008 / 010000ff / a6278698` (4406ns 起)，Len=8，需要 PH 1、PD ceil(8/4)=2。

- 選中後 `fc_ph_cons` 由 0x0b 變成 0x0c，`fc_pd_cons` 由 0x08a 變成 0x08c。
- 當時 limit 為 PH 0x2b、PD 0x18a。
- PH: (0x2b − (0x0b+1)) mod 256 = 0x1f ≤ 128，可以送。
- PD: (0x18a − (0x08a+2)) mod 4096 = 0x0fe ≤ 2048，可以送。
</details>

**5.** 預測: 如果在有 MRd outstanding 時，RC 用 CfgWr 把 Command.BME 清成 0，會發生什麼事?
<details><summary>答案</summary>

依 RTL 推論 (這是本 IP 的行為，不是 spec 條文):
- `pcie_tl_requester.sv:149-151` 讓 `req_ready` 對新的 MWr / MRd 都變成 0。
- 已經在 P/NP 佇列裡的請求照樣送出，因為 `pcie_tl_tx.sv` 沒有 BME 輸入。這一點和 spec 不一致：spec 規定 BME=0 時 Function 不可以再發 Memory / IO Request，所以佇列裡的請求照樣送出算是本 IP 的偏離。
- outstanding 讀取的 CplD 照樣比對、交付，因為 `pcie_tl_rx.sv:327-328` 的條件不含 BME，tag 也會正常釋放。spec 只禁止發出新的請求，沒有要求丟掉已 outstanding 請求的 Completion。

驗證方法: 自己寫一個 sequence，在 CplD 回來前送 CfgWr 0x004 ← 0x2 (保留 Memory Space Enable、清掉 BME)，觀察 `cfg_bus_master_en`、`req_ready`、`cpl_last`、`tag_busy`。
</details>

---

## L5. Flow Control credits

**目標**:
- 搞懂 6 種 [credit](#g-credit) (PH/PD/NPH/NPD/CplH/CplD) 和它們的單位：1 個 header credit = 1 個 [TLP](#g-tlp)，1 個 data credit = 4 [DW](#g-dw) = 16 bytes。
- 看得懂 `fc_*_limit` / `fc_*_cons` / `fc_*_alloc` 這三組累加計數器，會用 modulo 2^8 / 2^12 的算法判斷「現在能不能送」。
- 能在波形上找到一個真實的時間點：`tx_valid` 因為 credit 不夠卡住，等 `fc_pd_limit` 往前推之後才恢復。
- 了解 RX 端宣告的 credit (`fc_*_alloc`) 要等 RX buffer 真的清空 (資料寫進 [BAR0](#g-bar)) 才會長大。

**跑法**:
```bash
cd sim
make comp WAVES=1 COV=0
make run   TEST=pcie_tl_fc_stress_test SEED=1 VERB=UVM_MEDIUM
make verdi TEST=pcie_tl_fc_stress_test SEED=1
# 找交易的時間點 (log 裡 @ 後面的單位是 ps，除以 1000 就是 ns；印出的時間是該 TLP eop 那一拍)
grep "LINK_MON" pcie_tl_fc_stress_test_1.log | head -80
```

**先開哪些 Verdi 群組**:
- "DUT -> RC (tx TLPs)": `tx_valid`, `tx_ready`, `tx_sop`, `tx_eop`, `tx_data`。
- "Flow control: RC limits (DUT TX)": `fc_ph_limit`, `fc_pd_limit`, `fc_nph_limit`, `fc_cplh_limit`, `fc_cpld_limit`, `fc_inf` (群組裡另有 `fc_npd_limit`，本 IP 不會用到)。
- "Flow control: DUT TX consumed": `fc_ph_cons`, `fc_pd_cons`, `fc_nph_cons`, `fc_npd_cons`, `fc_cplh_cons`, `fc_cpld_cons`。
- "Flow control: DUT RX advertised": `fc_ph_alloc`, `fc_pd_alloc`, `fc_nph_alloc`, `fc_npd_alloc`。
- "RC -> DUT (rx TLPs)" 和 "Target (BAR0) side" (`wr_valid`, `wr_ready`, `wr_addr`)：例子 3 會用到。
- rc 檔裡沒有的內部訊號要自己加：`/tb_top/dut/u_tx/state` (0=T_IDLE, 1=T_HDR, 2=T_DATA)、`p_pending`、`p_valid`、`p_ok`、`sel_p`、`np_valid`、`np_ok`、`sel_np`、`cpl_valid`、`cpl_ok`、`sel_cpl`、`p_dcred9`、`cpl_dcred9`、`cpl_p_ahead`。

### 背景

**為什麼要 credit**：PCIe 的發送端不能讓 TLP 把對方的 buffer 塞爆。對方在 link 初始化時用 InitFC DLLP 告訴你它的 buffer 有多大，之後每清掉一些，就用 UpdateFC DLLP 再通知你。發送端只要算數字就知道能不能送，不需要對方逐筆回 ready。本 IP 沒有 [DLL](#g-dll)，這些 DLLP 的結果直接變成 port 上的計數器 (arch §1、§6)。注意：本 IP 的 `tx_ready` 是本地 Data Link Layer 的 back-pressure (stress test 設成 40% 機率為 1)，跟對方 buffer 夠不夠無關；對方的 buffer 空間只透過 `fc_*_limit` 表達。

**6 種 credit**：TLP 分三類，每類各有 header 和 data 兩個池：

| 類別 | 包含的 TLP (本 IP 會用到的) | Header credit | Data credit |
|---|---|---|---|
| [Posted](#g-posted) (P) | [MWr](#g-mwr)、[Msg](#g-msg) | PH：每個 TLP 1 | PD：`ceil(Length/4)` |
| [Non-Posted](#g-non-posted) (NP) | [MRd](#g-mrd)、[CfgRd0](#g-cfg)、CfgWr0 (DUT TX 只會發 MRd；CfgRd0/CfgWr0 只會從 [RC](#g-rc) 收進來) | NPH：每個 TLP 1 | NPD：有 payload 才算，MRd 為 0 |
| [Completion](#g-cpl) (Cpl) | Cpl、CplD | CplH：每個 TLP 1 | CplD：`ceil(Length/4)`，Cpl 為 0 |

[Length](#g-length) 就是 DW0[9:0] (單位 DW，0 代表 1024)。RTL 的換算是 `data_credits(len) = (len + 3) >> 2` (`rtl/pcie_tl_pkg.sv:120`)。

**三組計數器 (全都是累加值，不會減少)**：
- `fc_X_limit` (input)：CREDIT_LIMIT，對方 (RC) 宣告「到目前為止總共給你多少」。TB 在 DUT 送完一個 TLP 後，隨機等 10~80 cycle (`credit_ret_min/max`) 把那個 TLP 的 credit 加回 limit，模擬 UpdateFC (`tb/uvm/link_agent/pcie_link_driver.sv:157`)。
- `fc_X_cons` (output)：CREDITS_CONSUMED，DUT TX 到目前為止總共用掉多少。仲裁選中某個 TLP 的那一拍就加上去 (不是送完才加)。
- `fc_X_alloc` (output)：DUT RX 宣告給 RC 的 CREDITS_ALLOCATED。RC 端 driver 拿它當 limit。

寬度：header 類 8 bit，data 類 12 bit，超過就自然溢位，所以所有運算都是 modulo 2^8 / 2^12。

**Gating 公式** (這個 IP 實際的做法，`rtl/pcie_tl_pkg.sv:162-174`)：
```
diff = limit - (consumed + need)      // 8-bit 或 12-bit 截斷 = mod 2^N
可以送  <=>  inf  或  diff <= 2^(N-1)  // header: diff <= 128，data: diff <= 2048
```
直覺：如果 consumed + need 沒有超過 limit，diff 是一個小的正數 (0 代表剛好用完)；如果超過了，diff 會變成負數，截斷後是一個接近 2^N 的大數，就會 > 2^(N-1)。把「有沒有超過」放在 modulo 的世界裡判斷，計數器 wrap 也不會算錯。

**一個 TLP 要同時通過 header 和 data 兩個檢查** (`rtl/pcie_tl_tx.sv:122-126`)：
- MWr：PH 要 1，PD 要 `ceil(len/4)`。
- MRd：只檢查 NPH 要 1。DUT 不會送帶 payload 的 NP，所以 `fc_npd_cons` 永遠是 0，`fc_npd_limit` 和 `fc_inf[3]` 在 RTL 裡沒有作用。
- Cpl/CplD：CplH 要 1，CplD 要 `ceil(len/4)`。

**無限 credit (`fc_inf`)**：bit 順序 `{cpld, cplh, npd, nph, pd, ph}`。某 bit = 1 代表對方宣告該類無限 (在 InitFC 裡宣告 0 就是無限)，該項檢查直接通過。TB 預設 `fc_inf = 6'b110000` (RC 宣告無限 Completion credit)，`pcie_tl_fc_stress_test` 刻意設成 `6'b000000`，而且初值很小：PH=2、PD=16 (剛好一個 256B 的 MWr)、NPH=1、NPD=1、CplH=2、CplD=16。

**RX 端 (arch §6.1)**：DUT 宣告 PH=8、PD=64、NPH=8、NPD=8 (參數 `RX_*_CREDITS`)。Completion credit 宣告無限，頂層沒有 CplH/CplD 的 alloc port。所以 requester 要先預留 RX buffer 才能送 MRd (arch §6.3，L4 已經講過)。釋放時機：
- P：parser 消耗完這個 posted TLP 最後一個 DW (MWr 就是最後一筆 `wr_valid && wr_ready`) 的下一拍，PH +1、PD +`ceil(len/4)`。
- NP：completer 取走請求的那一拍 (`np_valid && np_ready`)，NPH +1、NPD +資料 credit。

**跟真實 PCIe 的差異**：
- 沒有 DLL，看不到 InitFC/UpdateFC DLLP，只有它們的結果 (`fc_*_limit`)。
- `link_up = 0` 時 cons 清 0、alloc 回到初值 (arch §6.1、§6.2)。
- 文件裡標的行號 (例如 `pcie_tl_pkg.sv:146-158`) 已經跟現在的 RTL 對不上，以本節 "對應 RTL" 的行號為準。
- [Ordering](#g-ordering) (arch §6.4)：只要 P 佇列裡有東西 (`p_pending=1`)，NP 就不送，即使那筆 NP 比 P 早進佇列。PCIe 的 ordering 規則要求 Posted 必須能越過較早的 Non-Posted (避免 deadlock)，所以這是合法的；反過來，NP 不可以越過較早的 Posted，Completion 在沒有 Relaxed Ordering 的情況下也不可以越過較早的 Posted (IDO 的例外這裡不談)。本 IP 比 spec 更嚴格的地方：P 只要 header 已經排入，就算 payload 還沒到齊，也會擋住後面的 NP 和 Cpl (arch §6.4、G-08)。所以 NP 可能等很久 (例子 1 會看到)。

### 真實例子

以下的時間、位址、資料都來自 Verilator 跑 seed 1 的結果。VCS 的亂數序列不同，所以數值、時間、TLP 長度都會不一樣，哪一筆被擋、被哪個池擋也可能不同；相同的是結構 (計數器怎麼動、gating 怎麼算、ordering 怎麼擋)。在 Verdi 裡找同類型交易的方法：
- 例子 1：找 `tx_valid` 長時間為 0、同時 `/tb_top/dut/u_tx/p_valid = 1`、`p_ok = 0` 的區間。stress test 的初始 credit 很小 (PH 2、PD 16)，一開始幾筆 MWr 很容易遇到。不過 Verilator 這次跑出來的 MWr 長度很偏 64 (65 筆裡有 24 筆 len=64)，VCS 是照 `tb/uvm/common/pcie_app_items.sv` 的 `soft len dist` 在 1~64 之間抽，len=64 並不常見，所以你看到的多半是比較短的 MWr，而且可能是被 PH 而不是 PD 擋住 (用 `p_dcred9` 和兩個池的餘額自己判斷)。
- 例子 2：在 log 找第一個 `DUT -> RC : CPLD ... len=` 很大的那筆，回到 `tx_sop` 上升、`tx_data[31:24] = 0x4a` 的位置。
- 例子 3：找 `fc_pd_alloc` 跳一大格的時間點，往前找 `rx_sop` 且 `rx_data[31:24] = 0x40` ([3DW](#g-header) MWr)。

時脈週期是 4 ns。vcd_beats 的值是 rising edge 前取樣的 (flop 在那個 edge 看到的值)；在 Verdi 上，flop 輸出的轉態會畫在前一個 edge (例如取樣 2854 ns 才看到的新值，在 Verdi 上是在 2850 ns 的 edge 轉態)。

#### 例子 1：MWr 因 PD credit 不足卡住 59 個 cycle

log：
```
@ 2610000  DUT -> RC : MWR  req_id=0100 tag=00 addr=00000000c8a74aec len=64 ...
@ 3586000  DUT -> RC : MWR  req_id=0100 tag=00 addr=8bbeb2819aa75bc0 len=64 ...
```
第一筆 MWr 在 1966 ns 被選中 (`fc_pd_cons` 0x000→0x010)。之後 `dut.u_tx` 的狀態：
```
      2606ns tx_valid=1 tx_eop=0 tx_sop=0 state=2 p_valid=1 p_ok=0 sel_p=0 np_valid=1 fc_ph_limit=02 fc_ph_cons=01 fc_pd_limit=010 fc_pd_cons=010 tx_data=7ada08f3
      2610ns tx_valid=1 tx_eop=1 tx_sop=0 state=2 p_valid=1 p_ok=0 sel_p=0 np_valid=1 fc_ph_limit=02 fc_ph_cons=01 fc_pd_limit=010 fc_pd_cons=010 tx_data=1bd9308f
      2614ns tx_valid=0 tx_eop=0 tx_sop=0 state=0 p_valid=1 p_ok=0 sel_p=0 np_valid=1 fc_ph_limit=02 fc_ph_cons=01 fc_pd_limit=010 fc_pd_cons=010 tx_data=00000000
      2850ns tx_valid=0 tx_eop=0 tx_sop=0 state=0 p_valid=1 p_ok=1 sel_p=1 np_valid=1 fc_ph_limit=03 fc_ph_cons=01 fc_pd_limit=020 fc_pd_cons=010 tx_data=00000000
      2854ns tx_valid=1 tx_eop=0 tx_sop=1 state=1 p_valid=1 p_ok=0 sel_p=0 np_valid=1 fc_ph_limit=03 fc_ph_cons=02 fc_pd_limit=020 fc_pd_cons=020 tx_data=60000040
      2858ns tx_valid=1 tx_eop=0 tx_sop=0 state=1 p_valid=1 p_ok=0 sel_p=0 np_valid=1 fc_ph_limit=03 fc_ph_cons=02 fc_pd_limit=020 fc_pd_cons=020 tx_data=010000ff
      2862ns tx_valid=1 tx_eop=0 tx_sop=0 state=1 p_valid=1 p_ok=0 sel_p=0 np_valid=1 fc_ph_limit=03 fc_ph_cons=02 fc_pd_limit=020 fc_pd_cons=020 tx_data=8bbeb281
```
(`--change` 模式：2614~2850 ns 之間每一拍都跟 2614 ns 那一行一樣，`tx_valid` 一直是 0。)

Credit 計算 (第二筆 MWr，len = 64 DW，need: PH 1、PD (64+3)>>2 = 16 = 0x010)：

| 時間 | 檢查 | 算式 | diff | 結果 |
|---|---|---|---|---|
| 2614 ns | PH | 0x02 − (0x01 + 1) | 0x00 = 0 ≤ 128 | OK |
| 2614 ns | PD | 0x010 − (0x010 + 0x010) = −16 | 0xFF0 = 4080 > 2048 | 不行，`p_ok=0` |
| 2850 ns | PD | 0x020 − (0x010 + 0x010) | 0x000 = 0 ≤ 2048 | OK，`sel_p=1` |
| 2854 ns | PD (下一筆) | 0x020 − (0x020 + 0x010) | 0xFF0 | 又不行 |

卡住的原因只有 PD：PH 還剩 1 個，但第一筆 MWr 已經把 16 個 PD 用完。TB 在 2610 ns 收到第一筆 MWr 的 eop 之後，隨機等了 59 個 cycle，在 2846~2850 ns 之間 (VCD 裡是 2847 ns) 把 limit 加回 PH +1 (0x02→0x03)、PD +16 (0x010→0x020)。`sel_p` 是組合邏輯，limit 一變就跟著拉起；DUT 在 2850 ns 的 edge 選中這筆 MWr，所以下一個取樣 (2854 ns) `tx_sop` 出現，同時 `fc_pd_cons` 變成 0x020。

另外注意 `np_valid=1` 一直都在：[tag](#g-tag) 00 的 MRd 在 1514 ns 的 edge 被選中後，tag 01 的 MRd 從 1518 ns 起排在 NP 佇列最前面。1518~1846 ns 它卡在 NPH credit (`fc_nph_limit = fc_nph_cons = 0x01`，`np_ok=0`)；1846 ns limit 變成 0x02、`np_ok=1`，但 1546 ns 起 P 佇列已經有 MWr 的 header (`p_pending=1`)，所以它被 ordering 擋住。1846~1962 ns 那筆 MWr 的 payload 甚至還沒到齊 (`p_valid=0`)，NP 照樣不能走，這就是前面說的「比 spec 嚴格」的情況。之後每次 TX 回到 T_IDLE，P 佇列裡都還有 MWr (`p_pending` 只在 TX 正在送 MWr 時短暫為 0，例如 1970~2014 ns)，一直等到 8670 ns 的 edge (P 佇列空了) 才被選中，8674 ns `tx_sop` (log `@ 8686000 DUT -> RC : MRD ... tag=01` 是 eop 的時間)。這筆 NP 比那些 MWr 還早進佇列，剛好示範了「P 可以越過較早的 NP」。

第二筆 MWr 的 header：

| DW | 欄位 | bits | 值 | 意義 |
|---|---|---|---|---|
| DW0 0x60000040 | [Fmt](#g-fmt-type) | [31:29] | 011 | 4DW header、有 data |
| | Type | [28:24] | 00000 | Memory request；配上 Fmt 011 → MWr (64-bit 位址) |
| | TC/Attr/[TD](#g-ecrc)/[EP](#g-poisoned) 等 | [23:10] | 0 | 都是 0 |
| | Length | [9:0] | 0x040 | 64 DW = 256 B → PD 16 |
| DW1 0x010000ff | [Requester ID](#g-bdf) | [31:16] | 0x0100 | Bus 1 / Dev 0 / Fn 0 |
| | Tag | [15:8] | 0x00 | |
| | [Last BE](#g-be) / First BE | [7:4] / [3:0] | 1111 / 1111 | |
| DW2 0x8bbeb281 | Address[63:32] | [31:0] | 0x8bbeb281 | |
| DW3 0x9aa75bc0 | Address[31:2] / 保留 | [31:2] / [1:0] | (整個 DW = 0x9aa75bc0) / 00 | 跟 log 的 addr 低 32 bit 一致 |

#### 例子 2：CplD 的 CplH/CplD credit

RC 送來 MRd tag 09 (addr 0xf0000344、len 218，eop 在 1546 ns)，DUT 的 completer 依 [MPS](#g-mps) (256B) 對齊的位址切開。(spec 的規定是：同一個 request 的 Completion 只能在 [RCB](#g-rcb) (64B 或 128B) 對齊的位址切開，而且每個 Completion 不能超過 MPS。本 IP 選擇在 MPS 對齊的位址切，MPS 邊界一定也是 RCB 邊界，所以合法。) 第一個 CplD：
```
      6402ns tx_sop=1 tx_eop=0 tx_data=4a00002f fc_cplh_limit=0b fc_cplh_cons=0a fc_cpld_limit=015 fc_cpld_cons=011
      6410ns tx_sop=0 tx_eop=0 tx_data=01000367 fc_cplh_limit=0b fc_cplh_cons=0a fc_cpld_limit=015 fc_cpld_cons=011
      6418ns tx_sop=0 tx_eop=0 tx_data=00000944 fc_cplh_limit=0b fc_cplh_cons=0a fc_cpld_limit=015 fc_cpld_cons=011
      6430ns tx_sop=0 tx_eop=0 tx_data=5a8b0000 fc_cplh_limit=0b fc_cplh_cons=0a fc_cpld_limit=015 fc_cpld_cons=011
```

| DW | 欄位 | bits | 值 | 意義 |
|---|---|---|---|---|
| DW0 0x4a00002f | Fmt / Type | [31:29] / [28:24] | 010 / 01010 | 3DW、有 data → CplD |
| | Length | [9:0] | 0x02f = 47 | CplD credit = (47+3)>>2 = 12 = 0x00c |
| DW1 0x01000367 | Completer ID | [31:16] | 0x0100 | |
| | [Status](#g-cpl-status) / BCM | [15:13] / [12] | 000 / 0 | SC |
| | [Byte Count](#g-byte-count) | [11:0] | 0x367 = 871 | 218×4 − 0 (First BE 1111) − 1 (Last BE 0111) |
| DW2 0x00000944 | Requester ID / Tag | [31:16] / [15:8] | 0x0000 / 0x09 | |
| | [Lower Address](#g-lower-address) | [6:0] | 0x44 | 0x344 的低 7 bit |

47 DW 的原因：0x344 + 47×4 = 0x400，剛好停在 256B 邊界。

Credit 流程 (從 `dut.u_tx` 的 trace)：
- 3906 ns `cpl_valid=1`、`cpl_ok=1`，但 `cpl_p_ahead=03` (前面有 3 個較早的 MWr)，所以先等 ordering，不是等 credit。
- 6398 ns 選中：CplH 0x0b − (0x09+1) = 1 OK；CplD 0x015 − (0x005+0x00c) = 4 OK。選中後 `fc_cplh_cons` 0x09→0x0a、`fc_cpld_cons` 0x005→0x011。
- 這時剩下的 CplD credit = 0x015 − 0x011 = 4 個 (16 DW)，如果下一個 64 DW 的 chunk (要 16 個) 馬上準備好，就會被 credit 擋住。但 completer 還在從 BAR0 讀資料，7238 ns TB 就先歸還了 limit：`fc_cplh_limit` 0x0b→0x0c、`fc_cpld_limit` 0x015→0x021 (+12)。
- 第二個 chunk (len 64，`cpl_dcred9=0x010`) 到 9686 ns 才 `cpl_valid=1`，此時 `cpl_ok` 已經是 1，它等的是 `cpl_p_ahead` (02→00，9962 ns)，接著再等 TX 把 9958 ns 選中的 MWr 送完 (10234 ns `tx_eop`)，10238 ns 才選中：0x021 − (0x011+0x010) = 0，剛好用完；之後 `fc_cpld_cons = 0x021 = limit`。所以這個 CplD 的兩個 chunk 都是在等 ordering，不是等 credit。
- 真正被 Completion credit 擋住的例子在 sim 一開始：CfgRd0 tag 05 的 CplD (DW0 0x4a000001，len 1) 在 754 ns `cpl_valid=1`、`cpl_p_ahead=00`、`state=0`，但 `fc_cplh_limit = fc_cplh_cons = 0x05`，CplH 0x05 − (0x05+1) = 0xFF > 128 → `cpl_ok=0`；CplD 那邊 0x012 − (0x003+1) = 0x00e 是夠的。一直到 942 ns `fc_cplh_limit` 變成 0x06 才 `sel_cpl=1`，946 ns `tx_sop`。卡住的原因只有 CplH。

#### 例子 3：RX 宣告的 credit 要等 buffer 清空才長大

RC 送一筆 MWr (log `@ 18682000 RC -> DUT : MWR ... tag=0e addr=00000000f000021c len=59`)：
```
     18438ns rx_sop=1 rx_eop=0 rx_data=4000003b
     18442ns rx_sop=0 rx_eop=0 rx_data=00000ef8
     18446ns rx_sop=0 rx_eop=0 rx_data=f000021c
     18450ns rx_sop=0 rx_eop=0 rx_data=a9146ea5
...
     18682ns rx_sop=0 rx_eop=1 rx_data=6b37378b
```
DW0 0x4000003b：Fmt 010 (3DW、有 data)、Type 00000 (MWr)、Length 0x03b = 59。DW1 0x00000ef8：Req ID 0x0000、Tag 0x0e、Last BE 1111、First BE 1000。DW2 0xf000021c：[31:2] 是 Address[31:2]、[1:0] = 00，所以位址是 0xf000021c。需要 PH 1、PD (59+3)>>2 = 15 = 0x00f。

Target 端 (`wr_ready` 只有 40%) 很慢才寫完：
```
     19434ns wr_addr=00000300 wr_data=c99bc6a8 wr_be=f
     19442ns wr_addr=00000304 wr_data=6b37378b wr_be=f     <- 最後一個 DW (= rx 的最後一筆資料)
```
`fc_*_alloc` 的變化：
```
     17902ns fc_ph_alloc=08 fc_pd_alloc=040 fc_nph_alloc=12 fc_npd_alloc=00c
     18586ns fc_ph_alloc=09 fc_pd_alloc=041 ...   (tag 0a, len 3 -> PD 1)
     18606ns fc_ph_alloc=0a fc_pd_alloc=042 ...   (tag 0b, len 1)
     18798ns fc_ph_alloc=0a fc_pd_alloc=042 fc_nph_alloc=13 ...  (MRd tag 0c 被 completer 取走，NPD 不變)
     18822ns fc_ph_alloc=0b fc_pd_alloc=043 ...   (tag 0d, len 1)
     19450ns fc_ph_alloc=0c fc_pd_alloc=052 ...   (tag 0e, len 59 -> PD +0x0f)
```
- 這筆 MWr 在 link 上 18682 ns 就結束了，但 credit 要到 19450 ns 的取樣才看到歸還 (在 Verdi 上是 19446 ns 的 edge 轉態，比最後一筆寫入的 edge 19442 ns 晚 1 拍)，比 `rx_eop` 晚了約 770 ns。也就是說 credit 代表的是 buffer 空間，不是 link 上送完了沒。
- 核對：PH 0x0c = 8 (初值) + 4 筆 MWr；PD 0x052 = 64 + 1 + 1 + 1 + 15 = 82。
- `fc_npd_alloc = 0x00c` = 8 + 4：初始化時的 4 個 CfgWr0 (tag 01/03/07/08) 各帶 1 DW 資料，各還 1 個 NPD。MRd 不帶 data，所以 NPD 不動。

### 在波形上觀察

1. `fc_X_cons` 和 `tx_sop` 是在同一個 edge (仲裁選中的那個 edge) 一起變的，不是等到 `tx_eop` 才跳 (例子 1：2850 ns 的 edge 選中，2854 ns 的取樣同時看到 `tx_sop=1` 和 `fc_pd_cons=0x020`)。
2. 卡住時 `tx_valid=0`、`u_tx/state=0`、`p_valid=1`、`p_ok=0`；把 `(fc_pd_limit − fc_pd_cons) mod 4096` 和 `p_dcred9` 比一下、再看 `fc_ph_limit − fc_ph_cons` 是不是 0，就知道是哪個池不夠。
3. `sel_p`/`sel_cpl` 是組合邏輯：只要 `state=0` 而且沒有更優先的 TLP，`fc_X_limit` 一變它就在同一個 cycle 拉起，下一個 edge FSM 進 T_HDR，`tx_sop` 隨即出現。從 limit 更新到 header 送出只差 1 拍 (例子 1：limit 在 2847 ns 變，2850 ns 的 edge 選中，2854 ns 看到 `tx_sop`)。
4. NP 被 P 擋住：`np_valid=1`、`np_ok=1`，但只要 `p_pending=1` 就不會出現 `sel_np`。
5. Completion 在等 `cpl_p_ahead` (ordering) 還是 `cpl_ok` (credit)？例子 2 那筆 MRd tag 09 的兩個 chunk 都是在等 ordering (`cpl_ok` 一直是 1)；754~942 ns 那筆 CfgRd0 tag 05 的 CplD 則是 `cpl_p_ahead=00`、`cpl_ok=0`，在等 CplH credit。
6. `fc_ph_alloc`/`fc_pd_alloc` 的跳動跟最後一筆 `wr_valid && wr_ready` 對齊 (晚 1 拍)，而不是跟 `rx_eop` 對齊。
7. `fc_nph_alloc` 在 completer 接受請求時跳，MRd 只跳 NPH，CfgWr0 會讓 NPH 和 NPD 同時 +1。
8. `fc_npd_cons` 整個 sim 都是 0 (DUT 不發帶資料的 NP)。

### 對應 RTL

- `rtl/pcie_tl_pkg.sv:120`：`data_credits()`，`(len + 3) >> 2`，1 credit = 4 DW。
- `rtl/pcie_tl_pkg.sv:162-167`：`fc_hdr_ok()`，8-bit `diff = limit - (consumed + need)`，`diff <= 128` 或 inf；`:169-174` 的 `fc_data_ok()` 是 12-bit 版本，門檻 2048。
- `rtl/pcie_tl_tx.sv:122`：`p_ok`/`np_ok`/`cpl_ok` 的組合 (`:124` 的 MRd 只檢查 NPH)。
- `rtl/pcie_tl_tx.sv:150`：`sel_p = p_valid && p_ok;`，P 佇列不空時 NP 和較新的 Cpl 都等 (完整的仲裁在 `:142-155`，`:147` 是 Cpl 的 `cpl_p_ahead == 0` 條件)。
- `rtl/pcie_tl_tx.sv:228`：T_IDLE 選中時累加 `fc_ph_cons`/`fc_pd_cons` (Cpl 在 `:234`、NP 在 `:240`)。
- `rtl/pcie_tl_rx.sv:496`：解析 header 時 (S_DECIDE) 算出這個 TLP 結束時要還的 credit (`pend_ph`/`pend_pd`/`pend_nph`/`pend_npd`，`:500-507`)；`:708` 在 `pkt_end` 時把 P 的 credit 加到 `fc_ph_alloc`/`fc_pd_alloc`；`:700` 是被丟掉的 NP (例如 [Malformed](#g-malformed)) 在 `pkt_end` 歸還。正常 NP 的釋放在 `:704`，訊號來自 `rtl/pcie_tl_completer.sv:95` 的 `np_rel_valid = np_valid && np_ready`。

### 練習

**1.** 在你的波形找 DUT 送出的第一個 MRd (`tx_sop` 且 `tx_data[31:24]` 為 0x00 (3DW、32-bit 位址) 或 0x20 (4DW、64-bit 位址))。寫出它被選中前後的 NPH 檢查算式，預測 `u_tx/np_ok` 在之後是 0 還是 1。
<details><summary>答案</summary>
方法：選中前取 `fc_nph_limit`、`fc_nph_cons`，算 `(limit - (cons + 1)) mod 256`，≤ 128 就是 OK。選中後 cons +1 再算一次。
Verilator 例子：1514 ns 的 edge 選中，1518 ns 出現 `tx_sop` (header 0x20000080：Fmt 001 = 4DW 無 data、Type 00000、Length 0x080 = 128 DW)。選中前 limit 0x01、cons 0x00 → 0x01 − 0x01 = 0 → OK。1518 ns 之後 cons = 0x01 → 0x01 − 0x02 = 0xFF = 255 > 128 → `np_ok = 0`。下一筆 (tag 01) MRd 要等到 1846 ns `fc_nph_limit` 變成 0x02 才有 credit (之後又被 P 擋住)。MRd 不吃 NPD，所以 `fc_npd_cons` 不動。
</details>

**2.** 例子 1 的第三筆 MWr (len 64) 在第二筆 MWr 送完後又卡住。在你的波形上預測：`fc_pd_limit` 要變成多少它才能送？送出後 `fc_pd_cons` 是多少？
<details><summary>答案</summary>
方法：need = (len+3)>>2。可以送的條件是 `limit − (cons + need)` 落在 0~2048，最小的 limit = cons + need。
Verilator 例子：3590 ns 時 cons = 0x020、need = 0x010 → limit 至少要 0x030。波形上 3838 ns `fc_pd_limit` 0x020→0x030 (`fc_ph_limit` 0x03→0x04)，3842 ns `fc_pd_cons` = 0x030，同一拍 `tx_valid` 變 1。卡住的時間是 3590~3838 ns，共 62 cycle。
</details>

**3.** 假設 `fc_ph_limit = 0x03`、`fc_ph_cons = 0xFE`，要送一個 MWr (need 1)。8-bit 的 RTL 會判斷可以送嗎？送了之後 cons 是多少？(這是 modulo 的練習；本 test 不會 wrap，要看真的 wrap 請跑 `pcie_adv_fc_wrap_test`。)
<details><summary>答案</summary>
方法：全部用 8 bit 算。consumed + need = 0xFE + 1 = 0xFF。diff = 0x03 − 0xFF = −252 → mod 256 = 4 ≤ 128 → 可以送。意思是 limit 其實已經 wrap 到 0x103：送之前還有 0x103 − 0xFE = 5 個 header credit，送完這筆還剩 4 個。送出後 cons = 0xFF。再送 4 個之後 cons = 0x03 (wrap)，diff = 0x03 − (0x03 + 1) = 0xFF > 128，就停了 (總共送了 5 個)。
</details>

**4.** 如果把這個 test 改成 `fc_inf = 6'b000010`，例子 1 在 2614 ns 會發生什麼？
<details><summary>答案</summary>
方法：查 bit 順序 `{cpld, cplh, npd, nph, pd, ph}`，bit1 = PD 無限，`fc_data_ok` 直接回傳 1，只剩 PH 檢查。
Verilator 例子：2614 ns PH 0x02 − (0x01 + 1) = 0 → OK，所以第二筆 MWr 會在 2614 ns 的 edge 就被選中，不用等到 2850 ns。但 PH 只剩這一個：下一筆 MWr 會改成被 PH 擋住 (0x02 − (0x02 + 1) = 0xFF)，要等 `fc_ph_limit` 往前推。`fc_pd_cons` 還是會照算累加 (RTL 不管 inf 都加)，只是不再拿來 gating。(實際的 RNG 序列會變，以上是只改這一點的推論。)
</details>

**5.** 在你的波形找一筆 RC→DUT 的 MWr (`rx_sop` 且 `rx_data[31:24] = 0x40`)，預測 `fc_pd_alloc` 會加多少、大約在哪一拍加。
<details><summary>答案</summary>
方法：從 DW0[9:0] 讀 Length，算 (len+3)>>2。時間點不看 `rx_eop`，要看 Target 端最後一筆 `wr_valid && wr_ready` 的下一拍。
Verilator 例子：tag 0e，Length 0x03b = 59 → PD +15 (0x00f)，PH +1。`rx_eop` 在 18682 ns，最後一筆 BAR0 寫入 (wr_addr 0x304) 在 19442 ns，`fc_pd_alloc` 0x043→0x052、`fc_ph_alloc` 0x0b→0x0c 出現在 19450 ns 的取樣 (Verdi 上是 19446 ns 的 edge)。
</details>

---

## L6. 錯誤處理: UR / Malformed / Poisoned

**目標**:
- 分清楚三種「收到不該收的 [TLP](#g-tlp)」的錯誤：[Unsupported Request](#g-ur) (UR)、[Malformed](#g-malformed) TLP、[Poisoned](#g-poisoned) TLP (EP=1)。各自怎麼偵測、要不要回 [Completion](#g-cpl)、會出現哪個 `err_*` pulse。
- 看懂 Completion DW1 的 [Status](#g-cpl-status) 欄位 (bit[15:13]，UR = 001b)，並學會算 UR Completion 的 [Byte Count](#g-byte-count) / [Lower Address](#g-lower-address)。
- 在波形上看到 [store-and-forward](#g-saf) 長度檢查：整包進 buffer 之後 parser 才開始判斷，判成 Malformed 的封包連一個 [DW](#g-dw) 都不會寫進 target。
- 知道錯誤會設哪些 [Configuration Space](#g-config-space) 的 Status / Device Status bit，以及 [RW1C](#g-rw1c) 怎麼清。

**跑法**:
```bash
cd sim
make comp WAVES=1 COV=0
make run   TEST=pcie_tl_ur_test     SEED=1 VERB=UVM_MEDIUM   # UR: non-posted / posted
make run   TEST=pcie_tl_err_test    SEED=1 VERB=UVM_MEDIUM   # Malformed + Unexpected Cpl
make run   TEST=pcie_tl_poison_test SEED=1 VERB=UVM_MEDIUM   # Poisoned MWr / CfgWr0 / CplD (模擬時間比較長，約 260 us)
make verdi TEST=pcie_tl_ur_test     SEED=1                   # 其他兩個 test 也一樣換 TEST=
```

**先開哪些 Verdi 群組**:
- "RC -> DUT (rx TLPs)": `rx_valid` `rx_ready` `rx_sop` `rx_eop` `rx_data`，看出錯的那個 TLP。
- "DUT -> RC (tx TLPs)": `tx_valid` `tx_ready` `tx_sop` `tx_eop` `tx_data`，看 UR Completion。
- "Errors / config": `err_ur` `err_malformed` `err_poisoned` `err_unexp_cpl` `cfg_mem_en`。
- "Target (BAR0) side": `wr_valid` `wr_ready` `wr_addr` `wr_data`，確認被丟掉的寫入沒有出現 `wr_valid`。
- "App requester: completions / timeout": `cpl_valid` `cpl_sop` `cpl_eop` `cpl_last` `cpl_tag` `cpl_byte_count` `cpl_lower_addr` `cpl_poisoned` `cpl_data`。
- "Flow control: DUT RX advertised": `fc_ph_alloc` `fc_pd_alloc` `fc_nph_alloc`，確認錯誤封包的 [credit](#g-credit) 有沒有還回去。
- 另外手動加：`tb_top.dut.u_rx.state`、`tb_top.dut.u_rx.pkt_len_q`，以及 `tb_top.dut.u_rx.hdr[0]` `hdr[1]` `hdr[2]` (parser 正在判斷的 header)。Parser FSM 編碼：0=S_IDLE、1=S_HDR、2=S_DECIDE、3=S_MWR、4=S_NP_DATA、5=S_NP_PUSH、6=S_CPL_DATA、7=S_CPL_NODATA、8=S_DROP。

### 背景

**1. 三種錯誤的差別**

| 錯誤 | 意思 | Non-Posted (MRd/IO/Cfg) | Posted (MWr/Msg) |
|---|---|---|---|
| UR | 格式沒問題，但這個 device 不支援這個請求 (位址沒打中 [BAR](#g-bar)、型別不支援) | 回 **Cpl，Status = UR** | 沒有 Completion 可以回，丟掉並記錄錯誤 |
| Malformed | TLP 本身格式壞了 (長度不符、超過 [MPS](#g-mps)、保留的 Type...) | 丟掉，不回 Completion | 丟掉 |
| Poisoned | 格式正確，但 sender 用 EP bit 標記「payload 已經壞了」 | 見下表 | 見下表 |

[Posted](#g-posted) request 本來就沒有 Completion，所以 requester 沒辦法從 Completion 得知它的 [MWr](#g-mwr) 被丟掉了，只能靠 receiver 回報。真實的 device 會依 [Device Control](#g-devctl) 的 enable bit 送 ERR_COR / ERR_NONFATAL / ERR_FATAL [Message](#g-msg) 給 [RC](#g-rc) (有 [AER](#g-aer) 的話還會記錄更細的資訊)。本 IP 沒有 AER，也不送 ERR_* Message (architecture 9.4、G-05)，只輸出 `err_*` pulse，並設 Configuration Space 的 status bit。

**2. Completion 的 Status 欄位** (DW1，architecture 5.2)

```
DW1: [31:16] Completer ID  [15:13] Status  [12] BCM  [11:0] Byte Count
DW2: [31:16] Requester ID  [15:8]  Tag     [7]  R    [6:0]  Lower Address
Status: 000 SC (成功)  001 UR  010 CRS  100 CA  (其他值保留)
```
UR Completion 是 **Cpl** ([Fmt](#g-fmt-type)=000、Type=01010，DW0[31:24] = 0x0A)，不帶 data，[Length](#g-length) = 0。本 IP 對 [MRd](#g-mrd) 的 UR Cpl 會照正常讀取的算法填 Byte Count 和 Lower Address。其他型別 (IO / Cfg / MRdLk) 則填 BC = 4、LA = 0 (architecture 3.5，`pcie_tl_completer.sv:183-189`)。非 SC 的 Completion 這兩個欄位該怎麼填，請以你們拿到的 spec 版本為準，這裡只描述 IP 的行為。另外，spec 規定 MRdLk 要用 CplLk (Type 01011) 回，本 IP 一律送 Cpl (architecture G-15)。

本 IP 判成 UR 的情況 (architecture 3.5 / 9.2)：
- MRd 沒打中 BAR0、[Command](#g-command).Memory Space Enable (MSE) = 0、或位址高 32 bit 不是 0 (BAR0 是 32-bit)。
- IORd / IOWr、MRdLk、CfgRd1 / CfgWr1。
- [CfgRd0 / CfgWr0](#g-cfg) 的 Function 不是 0。
- MWr 沒打中 BAR0 → **Posted UR**：丟掉、`err_ur`、不回 Completion。
- Msg / MsgD 不算錯誤：直接丟掉 (P credit 照常還)，什麼事件都沒有。注意這是 IP 的簡化：spec 上不支援的 Message Code 有些要當 UR，只有 Vendor_Defined Type 1 等少數可以靜默丟掉 (architecture G-11)。

**3. Malformed 與 store-and-forward (architecture 9.1)**

RX 入口一邊收一邊數每個 TLP 的實際 DW 數，在 [`eop`](#g-sop-eop) 那拍把這個數字寫進長度 FIFO。Parser 要等長度 FIFO 不是空的才會開始處理一個封包，所以開始的時候整包一定已經在 buffer 裡了。在 `S_DECIDE` 檢查：
```
實際 DW 數 (pkt_len_q) == header DW 數 (3 或 4) + (Fmt[1] ? Length : 0) + TD
```
不相等就是 Malformed，整包走 `S_DROP` 丟掉。其他 Malformed 條件：MWr / CplD 的 Length 超過 MPS；CfgRd0 / CfgWr0 的 Length ≠ 1 或 TC ≠ 0 (CfgRd1 / CfgWr1 不做這項檢查，直接判 UR；spec 上 Type 1 的 Cfg 違反這些規則一樣是 Malformed)；保留的 Fmt/Type (包括 [4DW](#g-header) header 的 Cfg/IO/Cpl、帶 data 的 MRdLk)；CplLk / CplDLk (Type 01011) 也判 Malformed，但它在 spec 上不是保留型別，沒有對應的 locked read 時應該算 [Unexpected Completion](#g-unexp-cpl) (architecture G-15)；Fmt[2]=1 (TLP Prefix)；1-DW 封包；header 被截斷；第一拍沒有 SOP。(spec 上不支援的 AtomicOp 應該回 UR，本 IP 歸類成保留 Type 判 Malformed，見 architecture G-16。) 能歸類成 P / [NP](#g-non-posted) 的封包，credit 會照 **header 的 Length** 還回去 (architecture 9.2)。

**4. Poisoned TLP (architecture 9.4)**

EP = DW0 bit 14，只對帶 data 的 TLP 有意義 (RTL：`h_ep = hdr[0][14] && Fmt[1]`)。同一個 TLP 有好幾個錯誤時只回報優先序最高的一個：Malformed > UR / Unexpected Completion > Poisoned。

| TLP (EP=1) | IP 的處理 | 事件 |
|---|---|---|
| MWr 打中 BAR0 | 整包丟掉，不寫 target | `err_poisoned` |
| MWr 沒打中 BAR0 | 當成 UR (UR 優先) | `err_ur` |
| CfgWr0 Function 0 | 不寫暫存器，回 Cpl UR | `err_poisoned` (不另外報 UR) |
| CfgWr0 Function ≠ 0 | 當成 UR (Function UR 優先) | `err_ur` |
| CplD，對應自己 outstanding 的讀取 | 資料照常交給 app，`cpl_poisoned = 1`，[Tag](#g-tag) 照常釋放 | `err_poisoned` |
| CplD，unexpected | 丟掉 (Unexpected 優先) | `err_unexp_cpl` |

Spec 規定：poisoned 的 Configuration Write，以及寫到 control register / control structure 的 IO/Memory Write，都不可以改到目標位置；寫到一般 memory 的 poisoned data 要怎麼處理才是實作自訂的。本 IP 選擇一律整包丟掉。poisoned CfgWr0「回 UR Completion、記成 Poisoned TLP Received」的做法，不同 spec 版本的描述略有差異，請對照你們的版本確認 (architecture 9.4 的註)。

**5. 錯誤 → 暫存器** (`pcie_tl_cfg_space.sv:134-146`，全部是 RW1C：寫 1 才清除)

| 事件 | 設的 bit |
|---|---|
| `err_ur` | Device Status[3] Unsupported Request Detected (CfgRd 0x48 的 bit 19) |
| `err_malformed` | Device Status[2] Fatal Error Detected (bit 18) |
| `err_poisoned` | Status[15] Detected Parity Error (0x04 的 bit 31)、Device Status[1] Non-Fatal Error Detected (bit 17) |
| poisoned CplD 且 Command[6] PER=1 | 另外設 Status[8] Master Data Parity Error (bit 24) |
| DUT 自己收到 UR / [CA](#g-ca) Completion | Status[13] Received Master Abort / Status[12] Received Target Abort (0x04 的 bit 29 / 28) |
| `err_unexp_cpl` | 不設任何 bit |

跟 spec 的差異 (architecture G-05、G-24)：spec 上 UR 屬於 Non-Fatal，除了 bit3 還要設 Device Status 的 Non-Fatal Error Detected (role-based 的 advisory 情況則是 Correctable Error Detected)，本 IP 只設 bit3；Unexpected Completion 在 spec 上也要記錄，本 IP 完全不記錄。另外本 IP 連 unexpected 的 UR / CA Completion 也會設 Received Master / Target Abort。

### 真實例子

以下的時間、位址、資料都是 **Verilator、seed 1** 跑出來的。VCS 的 random stream 不一樣，所以時間、tag、random 的位址 / data / 長度、以及 random 選到哪些交易都會不同，只有結構相同。由 sequence 寫死的欄位才會一樣 (例如例 2 的位址 0xF0100000 與 Length 2、例 3 的 Length 8 / payload 7 DW / offset 0x100、例 4 第一段的 A000000x / B000000x pattern、練習 2 的 Length 0x44)。clk 週期 4 ns，表中的 beat 值是 rising edge 前取樣的，也就是 flop 在那個 edge 看到的值。所以 Verdi 上的跳變會比表中時間早大約一個 clk：DUT 輸出在前一個 edge 變化，TB 驅動的 `rx_*` 在前一個 edge 後 1 ns 變化。例如表中 `err_ur=1 @1582ns`，在 Verdi 上是 1578ns 拉高、1582ns 放掉。

在 Verdi 找對應交易的方法：在 "Errors / config" 對 `err_ur` / `err_malformed` / `err_poisoned` 搜尋 rising edge，在 pulse 為 1 的那一拍看 `u_rx.hdr[0]` / `hdr[1]` / `hdr[2]`，那就是 parser 剛判定的 TLP (`hdr[0][31:24]` 是 Fmt/Type、`hdr[0][14]` 是 EP)。**不要只靠「往回找最近一個 `rx_eop`」**：RX 是 store-and-forward，buffer 裡可能積了好幾個 TLP，parser 比 link 晚好幾包 (例 4 的 poisoned CplD 就是這樣)。找到 header 之後，再用它的 DW0/DW1 去 `rx_data` 上對回原本的 `rx_sop`。UR 的 Cpl 則往後找 `tx_sop`，`tx_data[31:24]` 會是 `0a`。

**例 1：MRd 沒打中 BAR0 → Cpl UR (pcie_tl_ur_test)**。[Enumeration](#g-enumeration) 把 BAR0 設成 0xF0000000，大小 4096 B。

```
RC -> DUT (--when rx_valid,rx_ready)
      1546ns rx_sop=1 rx_eop=0 rx_data=0000000a
      1550ns rx_sop=0 rx_eop=0 rx_data=00000fff
      1554ns rx_sop=0 rx_eop=1 rx_data=70000250
parser / err_ur / credit
      1578ns u_rx.state=5 (S_NP_PUSH) np_valid=1 np_ready=1   completer 接受這個 NP 請求
      1582ns err_ur=1            fc_nph_alloc 16 -> 17 (hex，同一拍)
DUT -> RC (--when tx_valid,tx_ready；1594ns tx_ready=0，DUT 把 DW2 hold 住)
      1586ns tx_sop=1 tx_eop=0 tx_data=0a000000
      1590ns tx_sop=0 tx_eop=0 tx_data=01002028
      1598ns tx_sop=0 tx_eop=1 tx_data=00000f50
```

| DW | 欄位 | bits | 值 | 意義 |
|---|---|---|---|---|
| MRd DW0 `0000000a` | Fmt / Type | 31:29 / 28:24 | 000 / 00000 | 3DW、no data → MRd |
| | Length | 9:0 | 0x00a | 10 DW |
| MRd DW1 `00000fff` | [Requester ID](#g-bdf) / Tag | 31:16 / 15:8 | 0x0000 / 0x0f | RC，tag 0x0f |
| | [Last BE](#g-be) / First BE | 7:4 / 3:0 | F / F | 全部 byte 有效 |
| MRd DW2 `70000250` | Address | 31:2 (+ 2'b00) | 0x70000250 | 0x70000250 & ~0xFFF = 0x70000000 ≠ 0xF0000000 → **沒打中 BAR0 → UR** |
| Cpl DW0 `0a000000` | Fmt / Type / Length | 31:29 / 28:24 / 9:0 | 000 / 01010 / 0 | Cpl (無 data) |
| Cpl DW1 `01002028` | Completer ID | 31:16 | 0x0100 | Bus 1、Dev 0、Fn 0 (DUT) |
| | Status | 15:13 | 001 | **UR** |
| | BCM / Byte Count | 12 / 11:0 | 0 / 0x028 | 40 |
| Cpl DW2 `00000f50` | Requester ID / Tag | 31:16 / 15:8 | 0x0000 / 0x0f | 對應原請求 |
| | Lower Address | 6:0 | 0x50 | 0x250 的低 7 bit |

計算過程：BC = Length×4 − (First BE 前面沒 enable 的 byte 數) − (Last BE 後面沒 enable 的 byte 數) = 10×4 − 0 − 0 = 40 = 0x028。LA = {addr[6:2], First BE offset} = 0x250 的低 7 bit = 0x50。NP header credit 是在 completer 接受請求的那個 edge (1578ns，`np_valid && np_ready`) 還回去的 (0x16→0x17)，跟 `err_ur` 被打起來是同一個 edge，所以兩個都在 1582ns 那拍看到。MRd 沒有 data，所以 NPD 不變。

**例 2：MWr 沒打中 BAR0 → Posted UR (同一個 run)**

```
      2174ns rx_sop=1 rx_eop=0 rx_data=40000002     Fmt=010 Type=00000 → MWr，Length=2
      2178ns rx_sop=0 rx_eop=0 rx_data=000018ff     tag 0x18，BE F/F
      2182ns rx_sop=0 rx_eop=0 rx_data=f0100000     0xF0100000 & ~0xFFF ≠ 0xF0000000 → miss
      2186ns rx_sop=0 rx_eop=0 rx_data=61cd318f
      2190ns rx_sop=0 rx_eop=1 rx_data=d8de4020
      2210ns err_ur=1   wr_valid 一直是 0，tx 也沒有送出 Cpl
      2222ns fc_ph_alloc 0b -> 0c, fc_pd_alloc 042 -> 043
```
Data credit 是以 16 B (4 DW) 為單位：(2+3)>>2 = 1。所以 PH +1、PD +1。

**例 3：Malformed，payload 比 Length 短 (pcie_tl_err_test)**

```
      4766ns rx_sop=1 rx_eop=0 rx_data=40000008     MWr，Length = 8 DW
      4770ns rx_sop=0 rx_eop=0 rx_data=000024ff     tag 0x24
      4774ns rx_sop=0 rx_eop=0 rx_data=f0000100     打中 BAR0 (offset 0x100)
      4778ns ... 4798ns  rx_data=00000000 (6 beat)
      4802ns rx_sop=0 rx_eop=1 rx_data=00000000     payload 只有 7 DW
dut.u_rx (--change state pkt_len_q h_exp_dw hdr_len set_malformed pkt_end)
      4810ns state=1 pkt_len_q=00a h_exp_dw=008 hdr_len=3     eop 之後才離開 S_IDLE
      4818ns state=2 ...                                       S_DECIDE
      4822ns state=8 set_malformed=1                           S_DROP；tgt_if.err_malformed=1
      4850ns state=0 pkt_end=1
      4854ns fc_ph_alloc 14 -> 15, fc_pd_alloc 09f -> 0a1
```
長度檢查：實際 DW 數 = 3 + 7 = 10 (0x00a)；header 預期 = hdr_len 3 + h_exp_dw 8 = 11。10 ≠ 11 → Malformed。整段 `wr_valid` 都是 0。Credit 照 header Length 還：(8+3)>>2 = 2，所以 PD 0x09f→0x0a1。下一個 TLP (4818ns 開始進 link 的 `4a000001`，一個 unexpected CplD) 先在 buffer 裡等，parser 4854ns 開始處理，4866ns 照常報 `err_unexp_cpl`。Malformed 之後 DUT 不會卡住。

**例 4：Poisoned MWr 與 poisoned CplD (pcie_tl_poison_test)**

先送一個正常的 MWr `40000004` (data A0000000..3)，再對同一個位址送 EP=1 的 MWr：
```
      1454ns rx_sop=1 rx_eop=0 rx_data=40004004     bit14 = 1 → EP=1，Length=4
      1458ns rx_sop=0 rx_eop=0 rx_data=00000fff     tag 0x0f
      1462ns rx_sop=0 rx_eop=0 rx_data=f0000100
      1466ns ... 1478ns rx_data=b0000000..b0000003 (rx_eop=1 @1478)
tgt_if (--change)
      1458ns wr_valid=1 wr_addr=00000100 wr_data=a0000000    <- 前一個正常 MWr 的寫入 (1458 wr_ready=0，1462~1474ns 被接受，寫 0x100~0x10c)
      1498ns wr_valid=0 wr_addr=00000100 wr_data=b0000000 err_poisoned=1
      1502~1510ns wr_valid=0 wr_data=b0000001..b0000003      <- data bus 會動，但 wr_valid 是 0
      1518ns fc_ph_alloc 09 -> 0a, fc_pd_alloc 041 -> 042 (credit 照常還)
```
接下來 RC 讀回 0xF0000100，CplD 的 d0 = a0000000 (log 1666000)。這證明 poisoned 的資料沒有寫進去。

Poisoned CplD (回應 DUT 自己的 MRd tag 0x01：addr ...05e09e90，len 88 DW)：
```
      2006ns rx_sop=1 rx_eop=0 rx_data=4a00400c
      2014ns rx_sop=0 rx_eop=0 rx_data=00000160
      2018ns rx_sop=0 rx_eop=0 rx_data=01000110
      2022ns rx_sop=0 rx_eop=0 rx_data=823c0000   ... 2086ns rx_eop=1 (payload 共 12 DW)
req_if (--when cpl_valid,cpl_ready)
      2250ns cpl_sop=1 cpl_last=0 cpl_tag=01 cpl_data=823c0000 cpl_poisoned=1 cpl_byte_count=0160
      2310ns cpl_eop=1 cpl_last=0 ...                          cpl_poisoned=1
      2250ns err_poisoned=1 (1 拍)
```
為什麼 2086ns 就收完，app 到 2250ns 才拿到？因為前一個 TLP 是 56 DW 的 poisoned MWr (`40004038`，tag 0x12，2010ns 那個 `err_poisoned` 就是它)，parser 要先在 `S_DROP` 把它的 payload 清掉。這段時間 link 上又進來了 MWr `40000005` (tag 0x13) 和 CplD `4a00001b`，所以 2250ns 之前最近的 `rx_eop` 根本不是這個 CplD。這就是要看 `u_rx.hdr[*]` 的原因：2250ns 那拍 `hdr[0..2]` = `4a00400c / 00000160 / 01000110`。

| DW | 欄位 | 值 | 意義 |
|---|---|---|---|
| `4a00400c` | Fmt / Type / EP / Length | 010 / 01010 / 1 / 0x00c | CplD、**poisoned**、12 DW |
| `00000160` | Completer ID / Status / BC | 0x0000 / 000 / 0x160 | RC、**SC**、剩下 352 B |
| `01000110` | Requester ID / Tag / LA | 0x0100 / 0x01 / 0x10 | DUT、tag 1、0x...90 的低 7 bit = 0x10 |

這裡 Status = SC，但 EP = 1：「請求成功」和「data 壞掉」是兩件獨立的事。BC = 88×4 = 352 > 本包 48 B，所以 `cpl_last = 0`。

### 在波形上觀察

1. **Store-and-forward**：例 3 的 `u_rx.state` 一直到 `rx_eop` (4802ns) 之後才離開 0。`err_malformed` 一定出現在該 TLP 的 `rx_eop` 之後，不會出現在中間；如果 buffer 有積壓，還可能晚好幾個 TLP。
2. **UR 的順序**：parser 在 `S_NP_PUSH` 把請求交給 completer (例 1：1578ns 那拍 `u_rx.state=5`、`np_valid=np_ready=1`)。`err_ur` 是 register，下一拍 (1582ns) 才是 1；completer 接受請求時 `fc_nph_alloc` +1，也是在 1582ns 那拍看到；再下一拍 `tx_sop` 送出 Cpl (1586ns)。
3. **Posted UR / Malformed / Poisoned MWr 都沒有 TX 回應**：tx 上不會出現對應的 Cpl (`tx_valid` 如果有動，是別的交易)，`wr_valid` 也不動。只會看到 `err_*` pulse，以及 `fc_ph_alloc` / `fc_pd_alloc` 增加。
4. **`wr_data` 不能單獨看**：`tgt_wr_data` 直接接 RX buffer 的輸出，所以 poisoned payload (甚至 header DW) 會出現在 `wr_data` 上，但 `wr_valid` 一直是 0 (例 4 的 1498-1510ns)。判斷有沒有寫入要看 `wr_valid && wr_ready`。
5. **TX backpressure**：例 1 的 1594ns `tx_ready=0`，DUT 讓 `tx_data=00000f50` 和 `tx_eop` 維持不變，到 1598ns 才被接受。
6. **`cpl_poisoned` 和整包一起走**：從 `cpl_sop` 到 `cpl_eop`，每一拍 `cpl_poisoned` 都是 1。`err_poisoned` 只有 1 拍，出現在第一個 beat 那拍。
7. **Status 讀值**：在 poison test 第一階段結尾 (約 131.2 us) 找 CfgRd reg=0x004 / 0x048 的 CplD，`tx_data` 的 payload 是 `80100006` / `000a2830` (見練習 3)。Test 最後 (約 257.5 us) 再讀一次 0x004 會是 `81100046`：第二階段 Command[6] PER=1，poisoned CplD 會另外設 Status[8]。
8. **Data credit 看 header Length**：例 3 雖然只收到 7 DW，`fc_pd_alloc` 還是照 Length=8 加 2。

### 對應 RTL

- `rtl/pcie_tl_rx.sv:271`：`h_ep = hdr[0][14] && h_fmt[1]`，EP 只對帶 data 的 TLP 解碼。
- `rtl/pcie_tl_rx.sv:317`：`h_bar_hit` = MSE && 位址高 32 bit 為 0 && 位址落在 BAR0 範圍內。
- `rtl/pcie_tl_rx.sv:512`：store-and-forward 長度檢查 `pkt_len_q != hdr_len + h_exp_dw` → Malformed。
- `rtl/pcie_tl_rx.sv:549-556`：MWr 沒打中 BAR0 → `set_ur` + `S_DROP` (posted UR)；打中但 EP=1 → `set_poison_req` + `S_DROP`。
- `rtl/pcie_tl_rx.sv:571` 與 `:644-645`：MRd 沒打中 BAR0 → `np_q.ur`；在 `S_NP_PUSH` 被 completer 接受 (`np_ready`) 時才設 `set_ur` (poisoned CfgWr0 改設 `set_poison_req`)。這兩個都是 register，`err_ur` / `err_poisoned` 會在下一拍出現。NPH credit 由 completer 的 `np_rel_valid` (`pcie_tl_completer.sv:95`) 歸還。
- `rtl/pcie_tl_completer.sv:183-189`：UR Cpl 的 Status = `CPL_UR`，MRd 用 `calc_byte_count` 和 `{addr[6:2], first_be_offset}` 填 BC / LA。`rtl/pcie_tl_tx.sv:108` 組出 DW1 `{cpl_id, status, 1'b0, byte_count}`。`rtl/pcie_tl_cfg_space.sv:134-146` 是錯誤事件設 status bit 的地方。

### 練習

**1.** 在你的 `pcie_tl_ur_test` 波形裡找一個 4DW 的 MRd (`rx_sop=1` 那拍 `rx_data[31:24] = 20`)。我的例子是 `20000001 / 00000b06 / 00000001 / f0000000`。它為什麼是 UR？預測 Cpl 的 DW1 / DW2。
<details><summary>答案</summary>
方法：Fmt=001 表示 4DW header，DW2 是 Address[63:32]。本 IP 的 BAR0 是 32-bit，位址高 32 bit 不是 0 就沒打中 (`h_bar_hit` 要求 `h_addr_hi == 0`)。這裡位址是 0x00000001_F0000000，低 32 bit 剛好等於 BAR0，但高 32 bit = 1，所以還是 UR。Length=1、First BE = DW1[3:0] = 0110。依 `calc_byte_count` 的 len=1 規則，0110 → BC = 2。LA = {addr[6:2] = 0, first_be_offset(0110) = 1} = 0x01。所以 DW1 = {0x0100, 001, 0, 0x002} = 0x01002002，DW2 = {0x0000, tag 0x0b, 0, 0x01} = 0x00000b01。實測 1342-1350ns 的 tx 是 `0a000000 / 01002002 / 00000b01`，log 為 `sts=1 bc=2 la=01`。
</details>

**2.** `pcie_tl_err_test` 裡有一個 MWr，DW0 = `40000044`、位址 0xF0000000 (我的 run 是 1282ns sop、1562ns eop)。長度檢查會過嗎？為什麼還是 `err_malformed`？`fc_pd_alloc` 會加多少？
<details><summary>答案</summary>
Length = 0x44 = 68 DW，實際 DW 數 = 3 + 68 = 71 = 0x47 (`u_rx.pkt_len_q = 047`)，長度檢查會過。但 enumeration 把 Device Control 設成 0x2830，bit[7:5] = 001 → MPS = 256 B = 64 DW，68 > 64，所以 `rx.sv:513` 的 MPS 檢查判成 Malformed (1582ns `err_malformed`)。Credit = (68+3)>>2 = 17 = 0x11，實測 `fc_pd_alloc` 0x040 → 0x051 (1858ns)，PH 0x08 → 0x09。因為要先 `S_DROP` 把 68 個 DW 從 buffer 清掉，credit 比 `err_malformed` 晚了約 270 ns 才還。
</details>

**3.** Poison test 第一階段結尾，CfgRd 0x004 讀到 `80100006`，0x048 讀到 `000a2830`。逐 bit 解讀 Status 與 Device Status。接著 RC 先寫 `b1000006` 到 0x004，再寫 `00022830` 到 0x048，再讀回 0x048 會是多少？
<details><summary>答案</summary>
0x004：Status = 0x8010。bit15 = Detected Parity Error (收過 poisoned TLP)，bit4 = Capabilities List (固定 1)；Command = 0x0006 (MSE + BME)，PER (bit6) = 0，所以 bit8 Master Data Parity Error 沒有被設。0x048：Device Status = 0x000a。bit1 = Non-Fatal Error Detected (poisoned)，bit3 = UR Detected。UR 是哪來的？第一階段有兩個 (整個 run 共 4 個 `EV_UR`，第二階段的 132050000 / 132358000 是同樣兩筆 directed 請求再送一次)：log 1370000 的 `EV_UR`，是送到 Function 1 (bdf 01:00.1) 的 EP=1 CfgWr0，Function ≠ 0 的 UR 優先於 poisoned；log 1766000 的 `EV_UR`，是 `poison_dir` 送的打到 0x10000000 (沒打中 BAR0) 的 poisoned MWr，也是 UR 優先。寫 0x004 = b1000006 會清掉 Status 的 RW1C bit (之後讀回 `00100006`)。寫 0x00022830 到 0x048，只對 Device Status bit1 寫 1 (RW1C)，bit3 寫 0 不會清，所以讀回 `00082830` (log 131630000)。
</details>

**4.** 預測：對 Interrupt Line (reg 0x03C) 送一個 EP=1 的 CfgWr0 (Function 0)，會看到哪個 `err_*`？Cpl Status 是多少？Interrupt Line 的值會變嗎？在你的 poison test 波形裡驗證。
<details><summary>答案</summary>
依 architecture 9.4 與 `rx.sv:567-569`：`np_q.ur = 1` 且 `np_poison_q = 1`，所以回 Cpl UR，但 `S_NP_PUSH` 拉的是 `err_poisoned` 而不是 `err_ur`，暫存器不會被寫。我的 run：CfgWr0 tag 0x0b、data 0x5A、ep=1 → 1186000 `EV_POISONED`，1202000 Cpl `sts=1`；接著 CfgRd 0x03C 讀回 `000000a5`，還是之前正常寫進去的 0xA5。
</details>

**5.** 在你的 poison test 裡找一筆 `cpl_poisoned=1` 的 completion，從 RX 的 CplD header 算出 app 端應該看到的 `cpl_byte_count`、`cpl_lower_addr`、`cpl_last`。
<details><summary>答案</summary>
方法：在 `req_if` 找 `cpl_poisoned` 為 1 時的 `cpl_sop`，記下 `cpl_tag`。最快的方法是看那一拍附近的 `u_rx.hdr[0..2]`；也可以在 `rx_data` 往回找 DW0[31:24] = `4a` 且 DW0[14] = 1 (CplD、EP=1)、DW2[15:8] = 該 tag 的 TLP (注意 buffer 積壓，它不一定是最近的那一包)。BC = DW1[11:0]，LA = DW2[6:0]。Status = SC 時，`cpl_last` = (BC + LA[1:0] ≤ Length×4)。我的例子：DW1 = `00000160` → BC = 0x160 = 352，DW2 = `01000110` → LA = 0x10，Length = 12 → 48 B < 352，所以 `cpl_last = 0`。實測 2250ns `cpl_byte_count=0160`、`cpl_lower_addr=10`、`cpl_last=0`、`cpl_poisoned=1`，app 收到的 data `823c0000...` 和 RX payload 一樣 (IP 不會改 data，只標記 poisoned)。
</details>

---

## L7. Completion Timeout

**目標**:
- 了解 requester 為什麼一定要有 [Completion Timeout](#g-cto)：[MRd](#g-mrd) 是 [Non-Posted](#g-non-posted)，對方沒回 [Completion](#g-cpl) 的話，[tag](#g-tag) 跟 RX buffer 預留量會一直佔著不放。
- 會讀 DevCap2/[DevCtl2](#g-devctl) 的 timeout 欄位，知道這個 IP 怎麼從 DevCtl2[3:0] 決定基準值 L（逾時區間的下限），以及為什麼實際逾時會落在 (L, 1.25L]（再加最多 32 cycle 的掃描延遲）。
- 能在波形上追一個 tag 的生命週期 FREE → QUEUED → ACTIVE → QUAR → DRAIN → FREE，找到 `cto_valid` / `err_cpl_timeout` 這個單拍 pulse。
- 看懂逾時之後才到的 CplD 怎麼被當成 [Unexpected Completion](#g-unexp-cpl) 丟掉，以及 quarantine 機制怎麼避免它配對到新的請求。

**跑法**:
```bash
cd sim
make comp WAVES=1 COV=0
make run   TEST=pcie_tl_cpl_timeout_test SEED=1 VERB=UVM_MEDIUM
make verdi TEST=pcie_tl_cpl_timeout_test SEED=1
# 找 phase C (DevCtl2 = 0001b, L = 64 us) 的那一段：
grep -n "CfgWr  0x068 <- 00000001\|dropping read\|answered .* late\|SB_CTO\|EV_UNEXP_CPL" pcie_tl_cpl_timeout_test_1.log
```
（grep 會把 phase A/B/D 的結果一起列出來，phase C 是從 `CfgWr  0x068 <- 00000001` 那行開始、到下一個 `CfgWr  0x068` 為止的那一段。）

**先開哪些 Verdi 群組**:
- "Clock / link"：`clk`、[`link_up`](#g-link-up)。
- "DUT -> RC (tx TLPs)"：`tx_valid/tx_ready/tx_sop/tx_eop/tx_data`，用來看送出去的 MRd。
- "RC -> DUT (rx TLPs)"：`rx_*`，看設定 DevCtl2 的 [CfgWr0](#g-cfg)，還有遲到的 CplD。
- "App requester: request / write data"：`req_valid/req_ready/req_wr/req_addr/req_len/req_tag`。
- "App requester: completions / timeout"：`cto_valid`、`cto_tag`，以及 `cpl_valid`（遲到的 CplD 不會讓它變 1）。
- "Errors / config"：`err_cpl_timeout`、`err_unexp_cpl`。
- "Flow control: DUT TX consumed"：`fc_nph_cons`，看 MRd 消耗 NPH [credit](#g-credit) 的時間點（例 2）。
- 群組裡沒有、要自己從 `tb_top.dut.u_requester` 加進來的：`tstate`、`tage`（unpacked array，展開看 [0]、[1]）、`req_fire_np`、`np_sent_valid`、`epoch`、`scan_idx`、`tag_outstanding`、`rsv_total`、`cto_value`。另外從 `tb_top.dut.u_rx` 加 `arrive_final_valid`、`arrive_final_tag`，從 `tb_top.dut.u_tx` 加 `sel_np`。

### 背景

**為什麼需要 timeout**：[MWr](#g-mwr) 是 [Posted](#g-posted)，送出去就結束了。MRd 是 Non-Posted，requester 送出時配一個 Tag，然後等 [Completer](#g-requester-completer) 回 CplD（Tag 相同）。如果 Completion 一直沒來，例如 Completer 掛了、中間元件把它丟了、或者它是 [Malformed](#g-malformed) 被丟掉，requester 那邊這個 Tag 跟為它預留的 RX buffer 就永遠不會釋放。這個 IP 在修 G-02 之前就是這樣：累積幾次之後 `req_ready` 對讀取永遠是 0，只有 `link_up` 掉下來才會恢復（docs/architecture.md 10.1 G-02）。Completion Timeout 的作用是：等超過時限就宣告這筆讀取失敗，通知應用端，再把資源收回來。

**設定暫存器**（architecture.md 第 7 節）：
| 暫存器 | Offset | Bit | 本 IP 的值/行為 |
|---|---|---|---|
| Device Capabilities 2 | 0x64 | [3:0] Completion Timeout Ranges Supported | RO `0001b` = 只支援 Range A (50 us - 10 ms) |
| | | [4] Completion Timeout Disable Supported | RO 1 |
| Device Control 2 | 0x68 | [3:0] Completion Timeout Value | RW。`0001b`: L = 64 us；`0010b`: L = 4096 us；`0000b` 和其他所有值: L = 16384 us |
| | | [4] Completion Timeout Disable | RW。1 = 不逾時 |

規格對每個編碼定的是一個範圍，實際逾時的時間必須落在這個範圍內。IP 選的 L 讓整個逾時區間 (L, 1.25L] 都落在範圍裡。依 RTL 註解（`pcie_tl_requester.sv:263-265`）：0001b 對應 50-100 us（IP 實際 64-80 us），0010b 對應 1-10 ms（IP 實際約 4.1-5.1 ms），0000b（預設）對應 50 us-50 ms（IP 實際約 16.4-20.5 ms）。DevCap2 只宣告 Range A，所以軟體照理不該寫其他編碼；萬一寫了，IP 一律當成 0000b（這個 test 的 phase D 會寫 0101b 來檢查這件事）。

**時間基準**：參數 `CTO_TICK_CYCLES` 是「1 us 有幾個 clock」。預設值是 250（對應 250 MHz 的 clock），整合到晶片時要依實際的 clock 頻率設定；TB 設 4（`tb/tb_top.sv:44`），讓模擬短一點。所以在這份波形裡「1 us」= 4 cycle = 16 ns，0001b 的 L = 64 × 4 = 256 cycle = 1024 ns。

**計時方式**（architecture.md 9.5）：整個 IP 共用一個 us tick，每 E = L/4 產生一個 `epoch` pulse。每個 Tag 有一個 4-bit `tage`，在 ACTIVE/ARRIVED/QUAR 狀態下每遇到一個 epoch 就加 1，age ≥ 5 就逾時。MRd 送出的時間點落在 epoch 之間的任何位置，所以第一個 epoch 會在 (0, E] 之內來，之後再等 4 個完整 epoch，總共是 (4E, 5E] = (L, 1.25L]。此外有一個 scanner 每個 cycle 只檢查一個 Tag（`scan_idx` 0..31 輪流），所以最多還會再晚 32 cycle。這樣設計的好處是每個 Tag 只需要 4 bit，不需要一個完整的計數器。

**Tag 狀態**（`dut.u_requester.tstate[i]`）：
| 值 | 狀態 | 意義 / 離開條件 |
|---|---|---|
| 0 | FREE | 可配置。應用端 MRd 握手（`req_fire_np`）→ QUEUED |
| 1 | QUEUED | 已配 Tag，MRd 還在 NP 佇列。MRd 的 [EOP](#g-sop-eop) 被 `tx_ready` 接受（`np_sent_valid`）→ ACTIVE，age 清 0 |
| 2 | ACTIVE | 計時中，`tag_outstanding[i]=1`。最後一筆 Completion 交付 → FREE；最後一筆進 RX buffer → ARRIVED；age≥5 → QUAR |
| 3 | ARRIVED | 最後一筆 Completion 已進 RX buffer，等 parser 交付。age 照算，但這段期間不會逾時。交付完成 → FREE；parser 已經處理掉它卻沒有交付（Malformed、framing 錯誤、[Requester ID](#g-bdf) 已改變等）→ 回 ACTIVE，age 保留（已經 ≥5 的話很快就會逾時） |
| 4 | QUAR | 已逾時，隔離中。`tag_outstanding=0`，Tag 不會被配出去，預留量也不釋放。age 重新從 0 數，≥5 → DRAIN |
| 5 | DRAIN | 等 parser 把隔離結束前進入 RX buffer 的 [TLP](#g-tlp) 全部處理完 → FREE，這時才釋放預留量 |

「收到」的判斷以 Completion 進入 RX buffer 為準（ingress snoop，在 DW2 那一拍用 `cpl_is_last()` 判斷是不是最後一筆），不是以交給應用端的時間為準。所以應用端收得慢不會造成誤判。

**逾時之後**：`cto_valid` 拉一拍，同一拍 `cto_tag` 是逾時的 Tag；`err_cpl_timeout` 是同一個 pulse（`pcie_tl_top.sv:185`）；Device Status bit 1（暫存器 bit 17，Non-Fatal Error Detected）設成 1。注意 `cto_tag` 其實就是 `scan_idx`，每個 cycle 都在變，只有 `cto_valid=1` 那一拍才有意義。依規格，Completion Timeout 屬於 Uncorrectable 錯誤，預設嚴重度是 Non-Fatal：即使沒有 [AER](#g-aer)，只要 Device Control 的 Non-Fatal Error Reporting Enable = 1，裝置就要送 ERR_NONFATAL [Message](#g-msg)；有 AER 的裝置還會在 AER 的 Uncorrectable Error [Status](#g-cpl-status) 記下 Completion Timeout。這個 IP 沒有 AER，也不送任何錯誤 Message（architecture.md 9.5、G-05）。

**遲到的 Completion**：Tag 已經不是 outstanding，所以 RX 會把它判成 Unexpected Completion（`err_unexp_cpl`）並丟掉。規格還要求把 Unexpected Completion 當成錯誤記錄（Uncorrectable、預設 Non-Fatal，通常當成 Advisory Non-Fatal 處理）；這個 IP 只輸出 `err_unexp_cpl` 一拍 pulse，沒有任何狀態位元（G-05）。因為 Tag 還在 QUAR，不會被配給新請求，所以這筆遲到的資料不會被誤認成新請求的回應；預留量還沒釋放，所以它也不會把 RX buffer 塞爆。限制是：Tag 回到 FREE 的時間落在送出後 (2L, 2.5L]，再加上掃描和 DRAIN 的延遲（architecture.md 9.5「限制」寫成「約 2.25L」），保證受保護的只到 2L，比這更晚到的 Completion 就可能不在保護範圍內。

### 真實例子

以下時間、位址、資料都來自 Verilator、seed 1 的一次執行。VCS 的亂數序列不同，phase A/B 的隨機流量長度不一樣，所以時間（包括 MRd 落在 epoch 之間的位置，也就是例 2/例 3 裡「第一個 epoch 不足的部分」）、CfgWr 的 Tag（0x85）這類值會不一樣，但結構相同。phase C 本身是 sequence 寫死的（`tb/uvm/seq/pcie_vseqs.sv:319-328`）：先 drop 一筆、再晚回一筆，讀取位址 0xC7100000 / 0xC7200000、長度 2 [DW](#g-dw)，[RC](#g-rc) 收到 MRd 後故意等 `l + 3l/4` = 448 cycle 才回，這些在 VCS 裡也一樣；應該也會看到 tag 0、tag 1。在 Verdi 找對應位置的方法：先在 log 找 `CfgWr  0x068 <- 00000001`，把游標移到那個時間，再往後搜尋 `cto_valid` 的上升緣，第一個是被 drop 的那筆，第二個是會晚到的那筆。注意 log 這一行是 RC 收到這個 CfgWr 的 Completion 之後才印的，CfgWr0 TLP 本身（例 1）在它前面約 60 ns，要往前找。log 裡 `@` 後面的時間單位看模擬器：Verilator 這份是 ps（590958000 = 590958 ns），VCS 的單位依 timescale，可能直接是 ns。也可以從 `tx_sop` 上升、`tx_data[31:24]=00` 的 beat 找 MRd。表中的時間是 clock 上升緣的取樣點，顯示的是該上升緣之前的值。

**例 1：RC 用 CfgWr0 把 DevCtl2 設成 0001b**
```
    590898ns rx_sop=1 rx_eop=0 rx_data=44000001
    590906ns rx_sop=0 rx_eop=0 rx_data=0000850f
    590910ns rx_sop=0 rx_eop=0 rx_data=01000068
    590914ns rx_sop=0 rx_eop=1 rx_data=00000001
```
（590902 那拍 `rx_valid=0`，是 RC 插了一拍空檔，不是一個 beat。）

| DW | 欄位 | bits | 值 | 意義 |
|---|---|---|---|---|
| DW0 44000001 | [Fmt](#g-fmt-type) | 31:29 | 010 | [3DW](#g-header) header、帶 data |
| | Type | 28:24 | 00100 | Cfg Type 0，帶 data 所以是 CfgWr0 |
| | TC/[TD](#g-ecrc)/[EP](#g-poisoned)/Attr | 22:20,15,14,13:12 | 0 | |
| | [Length](#g-length) | 9:0 | 1 | 1 DW |
| DW1 0000850f | Requester ID | 31:16 | 0000 | RC |
| | Tag | 15:8 | 85 | |
| | [Last BE](#g-be) / First BE | 7:4 / 3:0 | 0 / f | Length=1，所以 Last BE 必須是 0 |
| DW2 01000068 | Bus/Dev/Fn | 31:24/23:19/18:16 | 01/0/0 | |
| | Ext Reg / Reg Number | 11:8 / 7:2 | 0 / 0x1A | `cfg_reg`=hdr[2][11:2]=26 → offset 26×4 = 0x68 = DevCtl2 |
| Data 00000001 | DevCtl2[3:0] / [4] | 3:0 / 4 | 0001 / 0 | L = 64 us，timeout 啟用（本 IP 的 payload 採 [little-endian](#g-endian)，bit[7:0] 是 byte 0x68；見 architecture.md 5.3，header 則是 bit[31:24] 為 Byte 0） |

結果：`dut.u_requester.cto_value` 在 590942 ns 從 2 變成 1（前一個 phase 用的是 0010b）。

**例 2：MRd tag 0 被 drop → 逾時**
```
req_if:  591090ns req_wr=0 req_addr=00000000c7100000 req_len=002 req_first_be=f req_last_be=f req_tag=00
link_if (每拍):
    591098ns tx_valid=1 tx_ready=1 tx_sop=1 tx_eop=0 tx_data=00000002 fc_nph_cons=4a
    591102ns tx_valid=1 tx_ready=0 tx_sop=0 tx_eop=0 tx_data=010000ff fc_nph_cons=4a
    591106ns tx_valid=1 tx_ready=0 tx_sop=0 tx_eop=0 tx_data=010000ff fc_nph_cons=4a
    591110ns tx_valid=1 tx_ready=1 tx_sop=0 tx_eop=0 tx_data=010000ff fc_nph_cons=4a
    591114ns tx_valid=1 tx_ready=1 tx_sop=0 tx_eop=1 tx_data=c7100000 fc_nph_cons=4a
```
| DW | 欄位 | bits | 值 | 意義 |
|---|---|---|---|---|
| DW0 00000002 | Fmt / Type | 31:29 / 28:24 | 000 / 00000 | 3DW 不帶 data，Memory → MRd（32-bit 位址，所以是 3DW） |
| | Length | 9:0 | 2 | 讀 2 DW = 8 bytes |
| DW1 010000ff | Requester ID | 31:16 | 0100 | Bus 1/Dev 0/Fn 0（由 CfgWr0 擷取） |
| | Tag | 15:8 | 00 | = `req_tag`。沒有 Extended Tag，Tag[7:5] 固定 0，共 32 個 |
| | Last BE / First BE | 7:4 / 3:0 | f / f | |
| DW2 c7100000 | Address[31:2] | 31:2 | → 0xC7100000 | |

NPH credit 在仲裁選中的那一拍（591094，`dut.u_tx.sel_np=1`）就記帳，新值 0x4a（原本 0x49）跟 SOP 在同一拍（591098）出現，不用等 `tx_ready` 收下。RC 在 591102/591106 把 `tx_ready` 拉低，所以 DW1 在 bus 上維持了三拍（591102、591106、591110），到 591110 才被接受。RC 模型隨後印出 `dropping read tag 00 (no completion)`。

Requester 內部（`dut.u_requester`，只印有變化的拍）：
```
    591090ns req_fire_np=1 np_sent_valid=0 tstate[0]=0 tage[0]=5 cto_valid=0 rsv_total=0000
    591094ns req_fire_np=0 np_sent_valid=0 tstate[0]=1 tage[0]=5 cto_valid=0 rsv_total=000a
    591114ns req_fire_np=0 np_sent_valid=1 tstate[0]=1 tage[0]=5 cto_valid=0 rsv_total=000a
    591118ns req_fire_np=0 np_sent_valid=0 tstate[0]=2 tage[0]=0 cto_valid=0 rsv_total=000a
    591206ns req_fire_np=0 np_sent_valid=0 tstate[0]=2 tage[0]=1 cto_valid=0 rsv_total=000a
    591462ns req_fire_np=0 np_sent_valid=0 tstate[0]=2 tage[0]=2 cto_valid=0 rsv_total=000a
    591718ns req_fire_np=0 np_sent_valid=0 tstate[0]=2 tage[0]=3 cto_valid=0 rsv_total=000a
    591974ns req_fire_np=0 np_sent_valid=0 tstate[0]=2 tage[0]=4 cto_valid=0 rsv_total=000a
    592230ns req_fire_np=0 np_sent_valid=0 tstate[0]=2 tage[0]=5 cto_valid=0 rsv_total=000a
    592246ns req_fire_np=0 np_sent_valid=0 tstate[0]=2 tage[0]=5 cto_valid=1 rsv_total=000a
    592250ns req_fire_np=0 np_sent_valid=0 tstate[0]=4 tage[0]=0 cto_valid=0 rsv_total=000a
```
（FREE 狀態下的 `tage[0]=5` 是上一次使用留下的舊值，進 ACTIVE 時會清成 0。`epoch` pulse 本身出現在 591202、591458、…、592226，`tage` 在下一拍才看得到新值。）

計算（以下以 `tage` 看得到新值的那一拍為準）：
- 預留量：len=2 → `2 + 4×(ceil(2/16)+1) = 2 + 4×2 = 10 = 0x0a`。
- epoch 週期 = E = 16 us × 4 = 64 cycle = 256 ns（591206→591462→...，每次間隔 256 ns）。
- 從 `np_sent_valid`（591114）算起：`tage` 第一次變 1 在 591206，差 92 ns = 23 cycle（這是不足一個 E 的部分；epoch pulse 本身在前一拍 591202）；age 到 5 在 592230 = 23 + 4×64 = 279 cycle；`cto_valid` 在 592246 = 283 cycle（scanner 晚 4 cycle 才輪到 `scan_idx=0`）。
- 283 cycle = 1132 ns = 70.75 「us」= 1.105 L。區間是 (256, 320] cycle 再加最多 32 cycle，283 落在區間內。
- 同一拍 `req_if.cto_tag=00`、`tgt_if.err_cpl_timeout=1`；log 印出 `[SB_CTO] tag 0 timed out (0 DW delivered before)`。

**例 3：RC 收到 MRd tag 1 後故意等 448 cycle 才回 CplD → 先逾時，再被當成 Unexpected 丟掉**
```
req_if:  592254ns req_wr=0 req_addr=00000000c7200000 req_len=002 req_tag=01
tx (只列被 tx_ready 收下的 beat):
         592266ns tx_sop=1 tx_eop=0 tx_data=00000002
         592270ns tx_sop=0 tx_eop=0 tx_data=010001ff
         592274ns tx_sop=0 tx_eop=1 tx_data=c7200000
rx (late CplD):
    594090ns rx_sop=1 rx_eop=0 rx_data=4a000002
    594094ns rx_sop=0 rx_eop=0 rx_data=00000008
    594098ns rx_sop=0 rx_eop=0 rx_data=01000100
    594102ns rx_sop=0 rx_eop=0 rx_data=a5a50000
    594106ns rx_sop=0 rx_eop=1 rx_data=a5a40000
```
（592262 那拍 SOP 已經在 bus 上，但 `tx_ready=0`，到 592266 才被收下。）Tag 0 這時在 QUAR（`tstate[0]=4`），雖然它號碼最小，還是不能配，所以配到的是 tag 1。448 cycle（= 1.75L）是 RC 模型收到 MRd 之後等的時間，之後才把 CplD 排進回應佇列；實際上 CplD 的 SOP 在 MRd EOP 之後 454 cycle 才出現，EOP 在 458 cycle。

| DW | 欄位 | bits | 值 | 意義 |
|---|---|---|---|---|
| DW0 4a000002 | Fmt / Type | 31:29 / 28:24 | 010 / 01010 | 3DW 帶 data，Completion → CplD |
| | Length | 9:0 | 2 | 2 DW payload |
| DW1 00000008 | Completer ID | 31:16 | 0000 | |
| | Status / BCM | 15:13 / 12 | 000 / 0 | SC |
| | [Byte Count](#g-byte-count) | 11:0 | 8 | 還剩 8 bytes（含這一包） |
| DW2 01000100 | Requester ID | 31:16 | 0100 | 是我們 |
| | Tag | 15:8 | 01 | |
| | [Lower Address](#g-lower-address) | 6:0 | 00 | = 0xC7200000[6:0] |

- `cpl_is_last`：Byte Count + LA[1:0] = 8 + 0 = 8 ≤ Length×4 = 8，所以是最後一筆。ingress snoop 在 DW2 那拍（594098）拉起 `arrive_final_valid=1, arrive_final_tag=01`，但 `tstate[1]=4`（QUAR），requester 不理會。
- 比對：Requester ID 相符、Tag[7:5]=0，但 `tag_outstanding[1]=0` → 不是預期中的 Completion → 594126 `err_unexp_cpl=1`，`cpl_valid` 一直是 0。

Tag 1 的生命週期（節錄，配 tag 那兩拍和 `tage` 中間的 +1 省略）：
```
    592274ns req_fire_np=0 np_sent_valid=1 tstate[0]=4 tstate[1]=1 tage[1]=0 cto_valid=0 rsv_total=0014
    592278ns req_fire_np=0 np_sent_valid=0 tstate[0]=4 tstate[1]=2 tage[1]=0 cto_valid=0 rsv_total=0014
    592486ns req_fire_np=0 np_sent_valid=0 tstate[0]=4 tstate[1]=2 tage[1]=1 cto_valid=0 rsv_total=0014
    593510ns req_fire_np=0 np_sent_valid=0 tstate[0]=4 tstate[1]=2 tage[1]=5 cto_valid=0 rsv_total=0014
    593530ns req_fire_np=0 np_sent_valid=0 tstate[0]=5 tstate[1]=2 tage[1]=5 cto_valid=1 rsv_total=0014
    593534ns req_fire_np=0 np_sent_valid=0 tstate[0]=5 tstate[1]=4 tage[1]=0 cto_valid=0 rsv_total=0014
    593658ns req_fire_np=0 np_sent_valid=0 tstate[0]=0 tstate[1]=4 tage[1]=0 cto_valid=0 rsv_total=000a
    594022ns req_fire_np=0 np_sent_valid=0 tstate[0]=0 tstate[1]=4 tage[1]=2 cto_valid=0 rsv_total=000a
    594790ns req_fire_np=0 np_sent_valid=0 tstate[0]=0 tstate[1]=4 tage[1]=5 cto_valid=0 rsv_total=000a
    594814ns req_fire_np=0 np_sent_valid=0 tstate[0]=0 tstate[1]=5 tage[1]=5 cto_valid=0 rsv_total=000a
    594942ns req_fire_np=0 np_sent_valid=0 tstate[0]=0 tstate[1]=0 tage[1]=5 cto_valid=0 rsv_total=0000
```
- 逾時：592274 → 593530 = 1256 ns = 314 cycle（第一個 epoch 不足的部分 53 cycle + 4×64 + scanner 5 cycle）= 78.5 us = 1.227 L，在區間內。
- 遲到的 CplD 的 EOP 在 594106，距 MRd 1832 ns = 458 cycle ≈ 1.79 L，距逾時 576 ns。這時 tag 1 在 QUAR，age 2。
- 預留量：0x0a + 0x0a = 0x14。593658 tag 0 結束 DRAIN → 減 10 → 0x0a；594942 tag 1 結束 DRAIN → 0。tag 0 從逾時到真正釋放預留量經過 592246 → 593658 = 1412 ns。

### 在波形上觀察
1. `req_valid && req_ready` 那一拍，`req_tag` 就是 MRd DW1[15:8] 會用的 Tag；下一拍 `tstate[tag]` 從 0 變 1，`rsv_total` 同時增加。
2. `tx_eop && tx_ready` 那一拍 `np_sent_valid=1`，下一拍才進 ACTIVE（`tstate=2`、`tage=0`、`tag_outstanding` 對應 bit 變 1）。計時是從 MRd 真正送完才開始，`tx_ready` 被拉低的那幾拍不算。
3. `epoch` 是全域的：所有 ACTIVE/ARRIVED/QUAR 的 Tag 在同一拍一起 age+1（例 3 中 tag 0 在 QUAR、tag 1 在 ACTIVE，`epoch` pulse 在 592482、592738...，兩者的 `tage` 同時在下一拍 592486、592742... 加 1）。
4. age 到 5 之後，要等 `scan_idx` 轉到這個 Tag，`cto_valid` 才會起來（例 2 晚 4 cycle）。同一拍 `err_cpl_timeout=1`，下一拍 `tstate=4`、`tag_outstanding` 那一 bit 清 0。
5. `cto_tag` 每個 cycle 都在變（它就是 `scan_idx`），只能在 `cto_valid=1` 那一拍讀。
6. QUAR 期間配 Tag 會跳過這個號碼（例 3 配到 tag 1，不是 tag 0）。
7. 遲到的 CplD：`arrive_final_valid` 在 DW2 拉起但被忽略 → 整包進 buffer 後 parser 一解 header 就判定它是 Unexpected，`err_unexp_cpl` 拉一拍，接著丟掉 payload → `cpl_valid` 完全不動。
8. QUAR 經過超過 L 後進 DRAIN（5），至少再等一輪 scan（32 cycle，scanner 下一次轉回這個 Tag）才回到 FREE（0）；如果 parser 還有隔離結束前收進來的 TLP 沒處理完，就要再等更多輪。`rsv_total` 在回到 FREE 的這一拍才減少。

### 對應 RTL
- `rtl/pcie_tl_cfg_space.sv:129`：CfgWr0 寫 DW 26（0x68）時更新 `devctl2_q`（寫入遮罩 `0x1F`，:77）；:185-186 輸出 `cto_value`/`cto_disable`；:144 逾時時設 Device Status Non-Fatal Error Detected。
- `rtl/pcie_tl_tx.sv:188`：`np_sent_valid` = NP 來源 && `tx_valid && tx_ready && tx_eop`；:189 Tag 從 header DW1[12:8] 取出。
- `rtl/pcie_tl_requester.sv:263`、`:269`：依 DevCtl2 選 `ep_last`（0001b → 15，即 E = 16 us），`epoch = us_tick && cto_ep >= ep_last`。
- `rtl/pcie_tl_requester.sv:290`：`cto_fire` = ACTIVE && age≥5 && 不在 `cpl_hold`/`arrive_final` && 沒有 disable；:299-300 `cto_valid=cto_fire`、`cto_tag=scan_idx`。
- `rtl/pcie_tl_requester.sv:340-366`：每個 Tag 的狀態轉移（QUEUED→ACTIVE、ACTIVE→QUAR、QUAR→DRAIN、DRAIN→FREE）。
- `rtl/pcie_tl_rx.sv:185`：ingress snoop 在 DW2 產生 `arrive_final_valid`；:328 `h_cpl_expected` 要求 `tag_outstanding`，不符時 :592-594 設 `set_unexp` 並進 `S_DROP` 丟棄。

### 練習
1. 在你的波形裡找到 phase C 那筆遲到的 CplD，解出 Byte Count、Lower Address、Length，判斷它算不算「最後一筆」，並說明為什麼 `cpl_valid` 沒有起來。
<details><summary>答案</summary>
方法：在 `rx_sop` 上升、`rx_data[31:24]=4a` 的地方，DW1[11:0] 是 Byte Count，DW2[6:0] 是 Lower Address，DW0[9:0] 是 Length。最後一筆的條件是 BC + LA[1:0] ≤ Length×4（Byte Count 0 代表 4096、Length 0 代表 1024）。Verilator 例子：BC=8、LA=0、Length=2 → 8 ≤ 8，是最後一筆，所以 594098 `arrive_final_valid=1`。但 `tstate[1]=4`（QUAR）、`tag_outstanding[1]=0`，`h_cpl_expected=0` → Unexpected Completion，594126 `err_unexp_cpl=1`，整包丟棄，不會交給應用端。
</details>

2. 量出 phase C 第一筆（被 drop 的）MRd 從 `np_sent_valid` 到 `cto_valid` 的 cycle 數，換算成「us」和 L 的倍數，確認它在 (L, 1.25L] + 32 cycle 之內。
<details><summary>答案</summary>
方法：(t_cto − t_np_sent) / 4 ns = cycle 數；再除以 `CTO_TICK_CYCLES`=4 得到「us」；L=64 us=256 cycle。Verilator：592246 − 591114 = 1132 ns = 283 cycle = 70.75 us = 1.105 L；區間是 (256, 320] cycle，最多再加 32。拆開來看（以 `tage` 變化的拍為準）：第一個 epoch 不足的部分 23 cycle + 4×64 + scanner 4 cycle = 283。
</details>

3. phase A 用的是 DevCtl2=0010b。算出 TB 裡逾時區間的 cycle 數和 ns，再用 log 驗證：tag 5 的 MRd 在 2946 ns，tag 12（0x0c）的 MRd 在 16006 ns，兩者相差 13060 ns（模擬時間），為什麼逾時只差 28 ns（82058 ns 與 82086 ns）？
<details><summary>答案</summary>
L = 4096 us × 4 = 16384 cycle = 65536 ns；1.25L = 20480 cycle = 81920 ns；E = 4096 cycle = 16384 ns。tag 5：82058 − 2946 = 79112 ns = 19778 cycle = 1.207 L。tag 12：82086 − 16006 = 66080 ns = 16520 cycle = 1.008 L。兩者都在區間內。epoch 是全域的，兩筆 MRd 相差 13060 ns < E，而且都在同一個 epoch pulse（16498 ns）之前送出，所以第一個 epoch 是同一個，之後也會在同一個 epoch pulse（82034 ns）同時到 age 5。之後只差 scanner 輪到它們的時間：`scan_idx` 5 → 12 是 7 cycle = 28 ns。log 裡 tag 4/5/6/9/12/14 的逾時時間 82054/82058/82062/82074/82086/82094 ns，正好對應 `scan_idx` 的順序。
</details>

4. 預測：如果把 phase C 的晚回時間從 1.75L 改成 3L（768 cycle），會發生什麼事？用這次波形 tag 1 回到 FREE 的時間來說明。
<details><summary>答案</summary>
方法：找出 `tstate[1]` 回到 0 的時間，跟 CplD 到達的時間比。Verilator：tag 1 在 594942 回 FREE，距 MRd（592274）2668 ns = 667 cycle ≈ 2.6 L。晚 768 cycle 才回的 CplD 會在 Tag 已經 FREE 之後才到，這時預留量也已經釋放了。如果這段期間沒有新的讀取，`tag_outstanding[1]=0`，結果一樣是 Unexpected，丟棄。如果應用端剛好又發了一筆 MRd 並拿到 tag 1（Tag 從最小號碼開始配，所以要 tag 0 剛好正在用才會配到 tag 1），這筆遲到的舊資料就會被當成新請求的回應交出去，資料錯誤。這就是 architecture.md 9.5 寫的限制：Tag 回 FREE 的時間落在 (2L, 2.5L] 再加掃描/DRAIN 延遲（文件寫成「約 2.25L」），比這更晚到的 Completion 不受保護。
</details>

---
