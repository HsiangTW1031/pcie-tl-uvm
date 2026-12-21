# pcie-tl-uvm

PCIe **Transaction Layer** IP（Endpoint、單一 Function、VC0、32-bit datapath）以及完整的 **UVM 驗證環境**。
目標模擬器為 Synopsys VCS（UVM 1.2），同時也能在開源 Verilator 5.0xx 上編譯、執行。

> 本專案是學習／研究用途的 IP，不是量產用的 PCIe 控制器：沒有做過 PCI-SIG compliance 測試，也沒有經過矽驗證。規格範圍與已知差異請見 `docs/architecture.md`。

## 從這裡開始讀

這個 repo 除了 RTL 和 UVM 環境，也是一套用波形學 PCIe 的教材，文件以繁體中文撰寫。

1. **Stage 1：PCIe Transaction Layer**：[`docs/learning_guide.md`](docs/learning_guide.md)。L1–L7 從 Configuration / Enumeration、Memory 讀寫、Completion 拆分、Tag、Flow Control 到錯誤處理與 Completion Timeout，每課都有真實 TLP 的逐 bit 解碼、對應的 RTL 行號和附答案的練習。建議先讀 L1–L5。
2. **Stage 2：AXI4 / APB bridge**：[`docs/learning_guide_stage2.md`](docs/learning_guide_stage2.md)。A1–A7 看 SoC 這一側怎麼透過 AXI 發出 MWr / MRd、Host 怎麼存取 BAR0，以及 ordering、錯誤回報和 link down。
3. 兩份指南都有「名詞速查」，課文裡的專有名詞 (RC、EP、TLP、P / NP / Cpl、MPS、BAR、WSTRB、ATU …) 點一下就能查。
4. 想看設計細節：[`docs/architecture.md`](docs/architecture.md) (Stage 1 架構)、[`docs/stage2_axi_bridge.md`](docs/stage2_axi_bridge.md) (Stage 2 規格)。

指南裡的波形數值是用 Verilator 擷取的，VCS / Verdi 上的時間點會不同，但 TLP 內容相同。沒有商用工具也可以只看課文裡的列表，或用 Verilator 加 `--trace +define+DUMP_VCD` 自行產生 VCD，再用 GTKWave 等工具觀察。

## 功能

| 方向 | 功能 |
|---|---|
| Inbound (RC → EP) | MWr → BAR0 寫入、MRd → CplD（依 MPS 切割，Byte Count / Lower Address 正確）、CfgRd0 / CfgWr0、IO / MRdLk / Cfg1 / Function≠0 → Cpl UR、Message 丟棄 |
| Outbound (App → RC) | MWr / MRd（32/64-bit 位址自動選 3DW/4DW header）、32 個 Tag、Completion 依 Tag 回傳給 App |
| Flow Control | 依對端 credit 限制發送（mod 2^N 比較）、RX 宣告 credit 並在消化後歸還、Completion buffer 預留（EP 對 Completion 宣告 infinite credit） |
| Ordering | 較早的 Posted 不被 NP / Cpl 超車；Cpl 只等比它早的 Posted（不會被後續 MWr 餓死）且優先於 NP，任一方受 FC 阻塞時另一方可通行 |
| Link down | 清空所有佇列；被清掉的 MWr header / payload 自動配對丟棄；在途的 target 讀回資料丟棄，不污染新的 Completion |
| Completion Timeout | DevCap2 / DevCtl2（Range A + 預設值、可關閉）；逾時以 `cto_valid` / `cto_tag` 通知 App，Tag 隔離後才重用 |
| 錯誤處理 | Store-and-forward RX，長度與 header 不符即判 Malformed 並整包丟棄，不產生副作用；UR、Unexpected Completion；Poisoned TLP（EP=1 的 MWr 丟棄、CfgWr0 回 UR、CplD 以 `cpl_poisoned` 標示）；Status / Device Status 錯誤位元 |
| Config Space | Type 0 header、BAR0（預設 4KB）、PCI Express Capability（MPS / MRRS） |

## 目錄

```
rtl/                 RTL（pcie_tl_top 為頂層）
tb/if/               SystemVerilog interfaces（含 SVA protocol assertions）
tb/uvm/              UVM 環境（package: pcie_tl_uvm_pkg）
  common/            TLP / App transaction、config objects、memory model
  link_agent/        RC / Data Link Layer 模型（driver 遵守 credit、提供 UpdateFC）
  req_agent/         App requester agent
  tgt_agent/         BAR0 target memory agent（reactive）
  env/               scoreboard、config space reference model、coverage、env
  seq/               RC / App / virtual sequences
  test/              tests
tb/smoke/            不需 UVM 的 directed smoke test
tb/tb_top.sv         UVM testbench top
rtl/axi/             Stage 2 AXI4 / APB bridge（pcie_tl_axi_top 為頂層，內含未修改的 pcie_tl_top）
tb/axi/              Stage 2 bridge 的 UVM 環境、directed smoke、bind SVA
sim/                 Makefile（VCS）、Makefile.verilator、filelists；Stage 2 為 Makefile.axi*、rtl_axi.f、tb_axi.f、pcie_axi.rc
LICENSE              MIT 授權條款
docs/                架構設計書 (architecture.md)、Testplan、Code review (review.md)、學習指南 (learning_guide.md、learning_guide_stage2.md)、Stage 2 AXI bridge 設計 (stage2_axi_bridge.md)
```

## 在 VCS 上執行

```bash
cd sim
make comp                              # 編譯（-ntb_opts uvm-1.2）
make run TEST=pcie_tl_mixed_test       # 跑單一 test，SEED 預設隨機
make run TEST=pcie_tl_err_test SEED=1 VERB=UVM_MEDIUM   # log 中逐筆列出 TLP
make regress                           # 全部 tests，結果寫入 regress.log
make cov                               # URG coverage 報告
```

### 波形 (Verdi)

```bash
make clean && make comp WAVES=1 COV=0              # 編譯時打開 FSDB dump
make run TEST=pcie_tl_rc_mem_test SEED=1           # 產生 pcie_tl_rc_mem_test_1.fsdb
make verdi TEST=pcie_tl_rc_mem_test SEED=1         # 開 Verdi，載入 sim/pcie_tl.rc 的訊號群組
make verdi FSDB=waves.fsdb                         # 開其他 fsdb
```

- `WAVES` / `COV` 只要在 `make comp` 指定；`make comp` 會把設定記在 `sim/simv_opts.mk`，之後的 `make run` 自動照用。
- 每支 test、每個 seed 各自一個 `<test>_<seed>.fsdb`，不會互相覆蓋；`make regress WAVES=1` 每支 test 都會產生 fsdb。
- `sim/pcie_tl.rc` 的群組：link、RC→DUT (rx TLP)、DUT→RC (tx TLP)、flow-control credits、應用端 requester (request / completion / timeout)、target (BAR0)、錯誤與設定。`make verdi` 會把 fsdb 的完整路徑填進範本，產生 `verdi_signals.rc` 再載入；要手動載入時，先在 nWave 開 fsdb，再用 File > Restore Signal 選 `verdi_signals.rc`。
- TLP 在 `sop` 那一拍的 `rx_data` / `tx_data` 是 DW0：`[31:29]` Fmt、`[28:24]` Type、`[9:0]` Length。
- 想從波形學 PCIe protocol：見 [`docs/learning_guide.md`](docs/learning_guide.md)，7 課從 Configuration 到 Completion Timeout，每課都有真實 TLP 的逐 bit 解碼與練習。

## Tests

| Test | 內容 |
|---|---|
| `pcie_tl_enum_test` | Enumeration：讀 ID、BAR sizing / 指派、MPS 設定、全部 config 暫存器讀寫 |
| `pcie_tl_rc_mem_test` | RC 對 BAR0 的隨機 MWr / MRd（部分 BE、split completion、pipelined reads） |
| `pcie_tl_app_dma_test` | App 對 host 的 MWr / MRd（32/64-bit、host 端以 RCB 切割並亂序回 completion） |
| `pcie_tl_mixed_test` | 雙向同時進行 |
| `pcie_tl_mps128_test` | MPS = 128B 下的雙向流量 |
| `pcie_tl_fc_stress_test` | 極少的對端 credit、緩慢 UpdateFC、各介面大量 back-pressure |
| `pcie_tl_ur_test` | 各類 Unsupported Request、Memory Space Disable |
| `pcie_tl_err_test` | Malformed TLP（超過 MPS、payload 長度不符、MRd 帶 data、保留 Type）、Unexpected Completion，之後確認仍正常運作 |
| `pcie_tl_app_ur_test` | Host 回 UR completion 給 App 的讀取 |
| `pcie_tl_poison_test` | Poisoned TLP：EP=1 的 MWr / CfgWr0 / CplD，Parity Error Response 關閉與開啟兩階段，檢查並清除 Status / Device Status 錯誤位元 |
| `pcie_tl_cpl_timeout_test` | Completion Timeout：Host 隨機不回 / 只回部分 / 晚回，Completion Timeout Disable，DevCtl2 四種設定值；檢查逾時時間窗、隔離期、遲到的 Completion |
| `pcie_adv_tag_test` | 32 個 Tag 用盡、Completion buffer 預留量上限、Bus Master Enable |
| `pcie_adv_fc_wrap_test` | 每一個 credit 計數器都至少回繞一次 |
| `pcie_adv_b2b_test` | 零間隔連續 TLP，每種 TLP 都帶 TD=1 |
| `pcie_adv_bar_len_test` | BAR0 邊界、雙向 Length = 1024 |
| `pcie_adv_cpl_status_test` | UR / CA / CRS Completion、RW1C 狀態位元 |
| `pcie_adv_cov_closure_test` | 補齊 coverage 缺口的定向流量 |
| `pcie_adv_link_flap_test` | 流量中多次 link down / up |
| `pcie_adv_link_raw_test` | 同上，且 DUT 送出中的 TLP 可被 link down 截斷 |
| `pcie_adv_link_mwr_drop_test` | App MWr payload 中途 link down（R-01） |
| `pcie_adv_link_fast_flap_test` | Completer 讀 target 時極短的 link down（R-02） |
| `pcie_adv_slow_app_test` | 1024-DW 讀取 + 很慢的 App，`rx_ready` 不得掉下（R-03） |
| `pcie_adv_cto_test` | Completion Timeout 邊界：32 Tag 全部逾時後恢復、Malformed 最後一筆、4 KB 讀取遺失最後一筆、tx_ready 卡住時的起算點、link down、應用端停止接收、DRAIN、最後一筆缺 SOP |

Plusargs：`+NUM_RC_TXN=<n>`、`+NUM_APP_TXN=<n>`、`+TIMEOUT_US=<n>`（模擬時間 watchdog，預設 5000 us；DUT deadlock 時以 UVM_FATAL 結束並印出 TEST FAILED）。

## 在 Verilator 上執行（無商用工具時）

需要 Verilator ≥ 5.03x（含 z3 constraint solver）與 [accellera uvm-core](https://github.com/accellera-official/uvm-core)。

```bash
cd sim
make -f Makefile.verilator smoke                      # directed smoke test
make -f Makefile.verilator uvm UVM_HOME=<uvm-core>/src
make -f Makefile.verilator uvm_run TEST=pcie_tl_mixed_test
```

## Stage 2：AXI bridge

`pcie_tl_axi_top` 在 TL 外面包一層 AXI4 slave（outbound MWr / MRd）、AXI4 master（inbound BAR0）、APB 暫存器與 ATU。
規格、testplan 與實作差異見 [`docs/stage2_axi_bridge.md`](docs/stage2_axi_bridge.md)（附錄 C）。Stage 1 的檔案完全沒有改，上面的 TL tests 不受影響。
想從波形學 bridge 的行為：見 [`docs/learning_guide_stage2.md`](docs/learning_guide_stage2.md)，7 課 (A1–A7) 從暫存器初始化到 link down，建議先讀完 Stage 1 指南的 L1–L5。

```bash
cd sim
make -f Makefile.axi comp                              # 編譯 simv_axi（與 simv 分開）
make -f Makefile.axi run TEST=pcie_axi_smoke_test SEED=1
make -f Makefile.axi regress                           # 49 tests x seeds 1..5，結果寫入 regress_axi.log
make -f Makefile.axi comp WAVES=1 COV=0                # 波形：之後 run 產生 <test>_<seed>.fsdb
make -f Makefile.axi verdi TEST=pcie_axi_smoke_test SEED=1   # 載入 sim/pcie_axi.rc 的訊號群組
```

Verilator：`make -f Makefile.axi.verilator smoke`、`make -f Makefile.axi.verilator uvm UVM_HOME=<uvm-core>/src`、`make -f Makefile.axi.verilator uvm_regress`。

## 驗證架構

```
                +-------------------- pcie_tl_env --------------------+
   vseqr ------>|  link_agt (RC/DLL)      req_agt (App)    tgt_agt     |
                |   drv: TLP + credits     drv: MWr/MRd     drv: BAR0   |
                |   mon: rx_ap / tx_ap     mon: req/cpl     mon: wr/evt |
                |        |                      |               |       |
                |        +------> scoreboard <--+---------------+       |
                |                 (cfg model, BAR shadow, ordering,     |
                |                  byte count / split / data checks)    |
                |        +------> coverage                              |
                +-------------------------------------------------------+
```

## 授權

本專案 (RTL、testbench 與文件) 以 [MIT License](LICENSE) 釋出：可自由使用、修改、散布，包括商業用途，只需保留版權與授權聲明。本專案不提供任何保證。
