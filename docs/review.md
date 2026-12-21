# PCIe Transaction Layer IP — Stage 3 全專案 Code Review 與進階測試

| 項目 | 內容 |
|---|---|
| 審查範圍 | `rtl/*.sv` (8 檔)、`tb/if/*.sv`、`tb/tb_top.sv`、`tb/uvm/**/*.sv`、`tb/smoke/tb_smoke.sv`，逐檔閱讀 |
| 規格依據 | `docs/architecture.md` (含 G-01..G-28)、`docs/testplan.md` |
| 模擬驗證 | Verilator 5.055 + UVM，獨立 build 目錄 `sim/obj_adv`。VCS 沒有在此環境執行，凡是「只在 VCS 才看得到」的項目都有標明 |
| 本文不重複的內容 | architecture.md 第 10 節已列的 G-xx 只在「模擬後有新證據」或「程式碼與文件不一致」時才再提 |

嚴重度：**Critical** = 合法使用下資料錯誤且無法自行恢復；**High** = 資料錯誤、卡死，或驗證環境會漏掉 / 誤報這類問題；**Med** = 特定條件才觸發，或實作 / 整合風險；**Low** = lint、可讀性、相容性。

編號：`R-` RTL 功能、`L-` 可合成性與 lint、`C-` CDC / RDC、`T-` 驗證環境、`V-` 覆蓋率。

## Stage 3 之後的處置狀態 (本節為 review 後補上；以下各節保留審查當時的原文)

| ID | 處置 | 修改 | 驗證 |
|---|---|---|---|
| R-01 | **已修正** | `pcie_tl_requester.sv`：`wr_bal` (MWr header 數 − `wd_last` 數，不隨 link down 清除)。Link down 時依 `wr_bal` 決定要丟棄幾筆 payload (`drop_pl`) 或幾筆 MWr header (`drop_hdr`)；丟棄期間 `wd_ready` / MWr 的 `req_ready` 為 1，link down 中也一樣 | `pcie_adv_link_mwr_drop_test` 通過 |
| R-02 (G-14) | **已修正** | `pcie_tl_completer.sv`：`rd_out` 計算未回來的 `tgt_rd`，link down 時全部標為 `rd_stale`，回來後丟棄；`tgt_rd_valid` 以 `link_up` gate | `pcie_adv_link_fast_flap_test` 通過 |
| R-03 (G-09) | **已修正** | 移除 requester「第一筆讀取不檢查」的捷徑；`RX_FIFO_DEPTH` 預設 1024 → 2048 DW (budget 1696 DW)；top 在 `CPL_BUDGET < 1284` (1024-DW 讀取的最壞預留) 時 `$fatal` | `pcie_adv_slow_app_test` 通過 (`rx_ready` 不再掉下) |
| R-04 | **文件化** | 不加 port：`link_up` 本來就是 IP 的輸入，應用端以 `link_up` 下降視為所有 outstanding 讀取中止 (architecture.md 9.3) | — |
| R-05 | **已修正** | `pcie_tl_tx.sv`：Completion 第一次 valid 時記下佇列中較早的 P header 數 (`cpl_p_ahead`)，只等這些；之後進來的 MWr 不再能餓死 Completion。NP 仍排在所有 P 之後。Requester 新增 `p_hdr_cnt` 輸出 | 全部回歸通過；**尚無專門的餓死測試** (scoreboard 的 ordering 檢查只涵蓋 App MRd vs MWr，未涵蓋 Cpl vs P) |
| T-01 | **已修正** | `pcie_req_if` / `pcie_tgt_if` 新增 `link_up` (由 `tb_top` 接)，stability SVA 加 `disable iff (!rst_n \|\| !link_up)`；`pcie_link_if.tx_in_pkt` 在 link down 時清除 | `pcie_adv_link_raw_test` 不需 `+verilator+noassert` 即通過 |
| T-05 | **部分修正** | Base test 加模擬時間 watchdog (`+TIMEOUT_US`，預設 5000 us) 與 `pre_abort()`，卡死時印出 TEST FAILED。`wait_cpl` 本身仍無逾時 | 以 G-01 mutant 驗證：原本卡住的測試在 watchdog 時間到時 FAIL |
| G-01 | 已修正 (Stage 2) | `pcie_tl_rx.sv` `S_CPL_NODATA` | Mutation：把修正拿掉後 `pcie_tl_app_ur_test` 失敗 / 卡死，確認測試有打到 |
| G-02 (Completion Timeout) 與 R-08 | **已實作** (review 後新增；設計先經過一輪對抗式設計審查) | Tag 狀態機 FREE/QUEUED/ACTIVE/ARRIVED/QUAR/DRAIN、epoch 計時 (L, 1.25L]、RX ingress snoop 判定收到、snoop 看到但 parser 沒有交付的最後一筆 Completion (Malformed，即 R-08；缺 SOP；Requester ID 改變) 讓計時恢復，以 parser 封包數對照進入時的快照判斷 (兩輪實作審查後取代原本只看 Malformed 的做法：原做法遇到缺 SOP 時 Tag 會永久卡住，前面一筆非最後的 Malformed Completion 也可能造成誤判逾時)、隔離期不重用 Tag 且不釋放預留量、DevCap2/DevCtl2、新 port `cto_valid`/`cto_tag`/`err_cpl_timeout`；見 architecture.md 9.5 | `pcie_tl_cpl_timeout_test` (隨機丟棄 / 部分 / 遲到、關閉位元、四種設定值)、`pcie_adv_cto_test` (32 Tag 用盡恢復、Malformed 最後一筆、4 KB 讀取 BC=0、tx_ready 卡住、隔離中與計時中的 Tag 遇到 link down、應用端停止接收、隔離結束時遲到的 Completion 還在 RX buffer、最後一筆缺 SOP)；並以 20 個 RTL mutant 確認測試會抓到錯誤 (17 個被抓到；3 個存活原因見第 8 節) |
| G-03 (Poisoned TLP) | **已實作** (review 後新增) | RX 解碼 EP；BAR0 命中的 poisoned MWr 丟棄、poisoned CfgWr0 回 UR 不寫入、poisoned CplD 照送並以新 port `cpl_poisoned` 標示；新 port `err_poisoned`；Status[15] / Status[8] (PER=1) / DevSts[1] | 新測試 `pcie_tl_poison_test` (兩階段 PER=0/1，含 RW1C 清除)；`pcie_adv_cov_closure_test` 中的 EP=1 MWr 也改為預期 poisoned |
| T-02/T-03/T-04 | T-02、T-04 已由 Stage 3 的進階元件處理 (`pcie_adv_*`)；T-03 未處理 | | |
| L-04 | **已修正** | `pcie_tl_top.sv`、`pcie_tl_rx.sv`、`axi/pcie_tl_axi_top.sv` 的 `initial` + `$fatal` 參數檢查改成 generate 區塊內的 elaboration-time `$fatal` (IEEE 1800-2009 20.11)。原本合成工具會忽略 `initial`，參數不合法也照樣合成；現在模擬與合成都會在 elaboration 階段停下 | 13 項檢查各給一個不合法參數：Verilator 全部擋下，Yosys 0.72 (slang 前端) 抽測 4 項也擋下；預設參數下 Yosys 合成結果與修改前相同 (cell 數不變)；Verilator 回歸 Stage 1 115 / 115、Stage 2 245 / 245 PASSED |
| 其餘 Med / Low | 未處理，見各節 | | |

進階測試配合修正調整：`pcie_adv_tag_test` 的預留量檢查改由 `pcie_tl_env_cfg::cpl_budget()` 計算 (現在可同時放 10 筆 128-DW 讀取，第 11 筆被擋)；link down 期間的介面檢查允許 `wd_ready` / MWr `req_ready` 為 1 (R-01 的丟棄行為)。

回歸結果 (Verilator 5.055，修正後)：20 個測試 × seed 1..5 = **100 / 100 PASSED**；smoke test seed 1..5 皆 208 checks / 0 errors；slang 完整 elaboration 0 error。VCS 尚未執行。

---

## 0. 摘要

### 0.1 Critical / High

| ID | 嚴重度 | 位置 | 一句話 |
|---|---|---|---|
| R-01 | **Critical** | `rtl/pcie_tl_requester.sv:137`, `:140-145`, `:119-123` | Link down 發生在應用端 MWr payload 中途時，header 被清掉但剩下的 payload 在 link-up 後照收，之後**每一筆** MWr 都配到上一筆的資料。模擬已重現 (`pcie_adv_link_mwr_drop_test`) |
| R-02 | High | `rtl/pcie_tl_completer.sv:113-122`, `:142-143` | (即 G-14，原列 Med) 模擬證實：link 短暫掉下後，舊 MRd 遲到的 `tgt_rdata_valid` 被當成新 MRd 的資料，CplD 內容錯誤。建議升為 High (`pcie_adv_link_fast_flap_test`) |
| R-03 | High | `rtl/pcie_tl_requester.sv:108-109`, `rtl/pcie_tl_rx.sv:102` | (即 G-09) 模擬證實：單筆 1024 DW 讀取加上慢的應用端，`rx_ready` 掉下 400 多個 cycle，而 DUT 宣告的是無限 Completion credit。真實 DLL 無法被 back-pressure，等同 RX overflow (`pcie_adv_slow_app_test`) |
| R-04 | High | `rtl/pcie_tl_rx.sv:303-311`, `:351-358`; `rtl/pcie_tl_requester.sv:161-163` | Link down 時 outstanding 讀取的 Tag 直接清掉，應用端沒有任何「交易已中止」的指示 (沒有帶錯誤的 `cpl_last`、沒有 flush 輸出)。應用端的讀取永遠等不到結果 |
| R-05 | High | `rtl/pcie_tl_tx.sv:134-136` | Posted 絕對優先且沒有公平性：應用端持續送 MWr 時 `p_pending` 幾乎恆為 1，Host 的 CfgRd / MRd Completion 可被無限期餓死 (比 G-08 描述的「payload 未到齊」更一般) |
| T-01 | High | `tb/if/pcie_link_if.sv:89-92`, `tb/if/pcie_tgt_if.sv:49-55`, `tb/if/pcie_req_if.sv:57` | 介面 SVA 沒有處理 link down：`tx_in_pkt` 不隨 `link_up` 清除，`a_wr_stable` / `a_rd_stable` / `a_cpl_stable` 沒有 `disable iff (!link_up)`。任何 link-down 測試都會誤報，Verilator 上直接 `$stop` |
| T-02 | High | `tb/uvm/link_agent/pcie_link_driver.sv:35-46`, `:78-104` | Link driver 只在開機時拉一次 `link_up`，credit 計數器是 protected 且沒有重置路徑，TLP 送到一半也不會中止。原環境完全無法做 link-down 測試 (E-8 的根因) |
| T-03 | High | `tb/uvm/env/pcie_tl_scoreboard.sv:185-204` | `predict_app_cpl` 以「Completion 出現在 link 上的當下」的 `app_rd` 狀態判斷是否 unexpected，但 DUT 是在 RX FIFO 之後才判斷。Host 緊接著最後一包再送一包 (重複 / 遲到的 Completion) 時 scoreboard 會預測錯誤 |
| T-04 | High | `tb/uvm/env/pcie_tl_scoreboard.sv` 全檔 | 沒有任何對 `fc_*_alloc` / `fc_*_cons` 的檢查。DUT 漏還 credit 只有在嚴重到卡死時才會被發現 (`settle` 逾時)。已用 `pcie_adv_fc_checker` 補上 |
| T-05 | High | `tb/uvm/test/pcie_tl_tests.sv:43-55` | 沒有 watchdog / `set_timeout`。Sequence 中的 `wait_cpl` (`pcie_rc_seqs.sv:55`, `:73`, `:107`) 沒有逾時，DUT 一旦不回 Completion 模擬永不結束 |

### 0.2 數量統計

| 類別 | Critical | High | Med | Low |
|---|---|---|---|---|
| RTL 功能 (R) | 1 | 4 | 6 | 3 |
| 可合成性 / lint (L) | 0 | 0 | 4 | 9 |
| CDC / RDC (C) | 0 | 0 | 4 | 2 |
| 驗證環境 (T) | 0 | 5 | 11 | 7 |
| 覆蓋率 (V) | 見第 6 節 | | | |

### 0.3 與 architecture.md 不一致之處

- **G-01 已經被修掉了**：`rtl/pcie_tl_rx.sv:561-563` 目前是 `state <= pkt_ended ? S_IDLE : S_DROP;`，architecture.md 10.1 與 testplan CC-30 仍把它列為未修的 High。`pcie_adv_cpl_status_test` 以 UR / CRS Cpl + TD=1 後緊接正常讀取確認 RX 沒有失去同步。文件需更新。
- G-14 與 G-09 在文件中是 Med，模擬結果顯示合法的時序就能造成錯誤資料 / 違反 FC，建議升級 (R-02、R-03)。

---

## 1. RTL 可合成性與 lint

結論：沒有 latch、沒有多重驅動、沒有組合迴路，所有狀態暫存器都有 reset。以下是工具會報或整合時會踩到的項目。

### 1.1 逐項檢查結果

| 檢查 | 結果 |
|---|---|
| 非預期 latch | **無**。所有 `always_comb` 都有預設值或完整 if/else：`pcie_tl_rx.sv:218-233`, `:264-288`, `:293-297`；`pcie_tl_tx.sv:129-142`；`pcie_tl_completer.sv:113-122`；`pcie_tl_requester.sv:69-78`, `:88-94`；`pcie_tl_cfg_space.sv:135-152` (case 有 default) |
| case 無 default | **無**。`pcie_tl_pkg.sv:162-169`、所有 FSM 都有 default |
| 多重驅動 | **無**。同一 always_ff 內對同一訊號的多次 NBA (見 L-03) 是「後者覆蓋」的寫法，不是多重驅動 |
| Blocking / non-blocking 混用 | 有，但都是 always_ff 內的區域暫存變數 (L-01)，沒有對暫存器使用 blocking |
| 寬度截斷 | 有 3 處有實際風險 (L-05、L-06、R-10)，其餘為顯式 cast |
| Reset 涵蓋 | 所有控制暫存器有 async reset。FIFO 記憶體陣列沒有 reset (L-07，刻意) |
| 組合迴路 | **無**。但有 input → output 的純組合路徑 (L-08) |
| RTL 內的 `initial` | 1 處 (L-04) |

### 1.2 發現

| ID | 嚴重度 | 位置 | 說明 | 建議 |
|---|---|---|---|---|
| L-01 | Med | `rtl/pcie_tl_rx.sv:405-407`, `:595-596`；`rtl/pcie_tl_tx.sv:190-193`；`rtl/pcie_tl_completer.sv:162`, `:205`；`rtl/pcie_tl_cfg_space.sv:104` | 在 `always_ff` 的 begin-end 內宣告變數並用 blocking assignment 當中間值。目前每條路徑都「先寫後讀」，不會推論出暫存器，模擬 / 合成一致。風險：(1) 這些變數是 static lifetime，有人日後加一條沒先賦值的路徑就會多出一個 flop 而且模擬看不出來；(2) SpyGlass (W336 / STARC 2.2.3.x)、部分舊版合成器對「區塊內宣告 + 混用賦值」報 error；(3) `rx.sv:405` 的 `malformed` 與 `:595` 的 `add_nph` 宣告在 `case` 分支 / `else` 的未命名 block 內，Design Compiler 需要 `-sv` 2009 以上 | 把這些計算搬到 `always_comb` (例如 `malformed_c`、`add_nph_c`、`rcv_nxt`)，`always_ff` 只留 NBA。順便讓 `S_DECIDE` 那 100 行變短 |
| L-02 | Med | `rtl/pcie_tl_fifo.sv:26`, `:32` | 所有 FIFO 都是「flop 陣列 + 非同步讀」(`dout = mem[rptr]`)。RX buffer 是 34 x 1024 = 34,816 個 flop 加一個 1024:1 的 mux，FPGA 無法推論成 Block RAM (BRAM 需同步讀)，ASIC 上面積與 `f_dout → parser → f_pop → rptr` 這條路徑的時序都不好 | RX buffer 與 P data FIFO 改成同步讀 RAM + 一級 output register (skid) 維持 FWFT 介面；小 FIFO (深度 4) 可維持現狀 |
| L-03 | Low | `rtl/pcie_tl_rx.sv:439`, `:478`, `:480`；`rtl/pcie_tl_rx.sv:434` 與 `:473-476`；`rtl/pcie_tl_cfg_space.sv:111`, `:114` 與 `:120-123` | 同一 always_ff 內對同一暫存器多次 NBA，靠「最後一個生效」決定結果。`np_q.addr` 有三處賦值，其中 `:439` 與 `:480` 內容相同，`:478` 夾在中間，閱讀時很容易看錯優先順序 | `np_q.addr` 改成一個組合訊號一次算完；cfg_space 的「錯誤設定優先於 W1C」可保留但加上 lint waiver 註解 |
| L-04 | Low | `rtl/pcie_tl_top.sv:123-128` | RTL 內用 `initial` + `$fatal` 檢查參數。合成工具會忽略 (DC 報 warning)，參數錯誤時合成不會擋下來 | 改成 elaboration-time：`if (CPL_BUDGET < 256) $error(...)` 寫在 generate 區 (IEEE 1800-2009 20.11)，或 `localparam` + `$static_assert` |
| L-05 | Med | `rtl/pcie_tl_fifo.sv:24`, `:32`, `:48` | `DEPTH` 必須是 2 的次方且 ≥ 2 (註解有寫) 但沒有檢查。`DEPTH=1` 時 `AW=0`，`wptr[AW-1:0]` 變成 `[-1:0]`；非 2 次方時 `full` 判斷與位址 wrap 都錯。`RX_FIFO_DEPTH` 是頂層使用者參數，很容易被設成 768 之類的值 | 在 fifo 內加 elaboration 檢查 `(1 << AW) == DEPTH && DEPTH >= 2` |
| L-06 | Med | `rtl/pcie_tl_requester.sv:140-145` 與 `rtl/pcie_tl_top.sv:299` | `p_pkt_cnt` 固定 8 bit，但 data FIFO 深度是 `2 * (32 << MPS_SUPPORTED)`。`MPS_SUPPORTED ≥ 2` 時深度 ≥ 256，而 `wd_*` 與 `req_*` 互相獨立、payload 可以早於 header，256 筆 1-DW payload 會讓計數器回繞成 0，`p_valid` 永遠為 0 而 `p_pending` 為 1 → TX 卡死 | 寬度改為 `$clog2(P_DATA_DEPTH)+1`，或在沒有對應 header 時不接受 `wd_*` |
| L-07 | Low | `rtl/pcie_tl_fifo.sv:47-49` | 記憶體沒有 reset，空的時候 `dout` 是 X。X 會出現在 `tgt_wr_data` (`rx.sv:292`)、`cpl_eop` / `cpl_last` (`rx.sv:305-307`)、`tx.sv:115` 的 `p_dcred9`。目前都有被 valid gate 住，`a_cpl_no_x` 等斷言也只在 valid 時檢查。Verilator 是 2-state，這類問題只有在 VCS 上才看得到 | 維持不 reset (面積)，但在 VCS 上加 `+vcs+initreg+random` 或 X-prop (`-xprop=tmerge`) 回歸一次；輸出端若要乾淨可用 `valid ? data : '0` |
| L-08 | Low | `rtl/pcie_tl_rx.sv:102`；`rtl/pcie_tl_requester.sv:108-112`, `:137`；`rtl/pcie_tl_completer.sv:94` | Input → output 純組合路徑：`link_up → rx_ready / req_ready / wd_ready`，`req_wr / req_len → req_ready` (經過 13-bit 加法與 16-bit 比較)，`cpl_ready → tag_free_valid → 內部`。整合時需要對這些路徑下 input/output delay 的組合約束 | `req_ready` 的 `rsv_ok` 改用「上一拍的餘額 ≥ 最大需求」這類預先算好的旗標；`link_up` 進來先打一拍 (配合 C-02) |
| L-09 | Low | `rtl/pcie_tl_tx.sv:78-109` | `void` function 用 `output logic [31:0] h [4]` (unpacked array output) 在 always_ff 內呼叫。DC / Genus 可合成，但部分 lint 與等價性檢查工具對 unpacked array 的 function output 支援不完整 | 改成回傳 `logic [3:0][31:0]` packed struct 的 function |
| L-10 | Low | `rtl/pcie_tl_top.sv:134`, `:196`；`rtl/pcie_tl_tx.sv:30`, `:33` (`fc_inf[3]`)；`rtl/pcie_tl_pkg.sv:25` (`TYPE_CPLLK`)；`rtl/pcie_tl_rx.sv:189` (`h_cpl_id`) | 未使用的訊號 / 參數：`mrrs` (G-06)、`fc_npd_limit` 與 `fc_inf[3]` (MRd 沒有 data credit，OK 但要 waiver)、`h_cpl_id`、所有 FIFO 的 `.count()` 與 completer 的 `.full()` (`completer.sv:77`) | 加 lint waiver 或移除；`u_cpl_buf.full` 至少接一個 SVA `assert (!(buf_wr && full))` |
| L-11 | Low | `rtl/pcie_tl_rx.sv:514-524`, `:527-540`, `:550-559` | 第二層長度檢查是不可達程式碼 (S_DECIDE 已保證長度正確)，code coverage 需要排除，testplan 6.3 已提到 | 改成 SVA (`assert property`) 而不是可合成邏輯 |
| L-12 | Low | `rtl/pcie_tl_tx.sv:150-155` | TX 每個 TLP 之間固定有 1 個 idle cycle (`T_IDLE`)，3-DW 的 Cpl / MRd 最多只有 75% 頻寬。不是錯誤，`cg_tx_adv.cp_gap` 的 `zero` bin 因此永遠打不到 | 效能需求若要 100%，在最後一拍 (`tx_eop && tx_ready`) 就做下一筆仲裁 |
| L-13 | Low | `rtl/pcie_tl_rx.sv:143-146` | `state_e` 是 `logic [3:0]` 但只有 9 個狀態，7 個編碼靠 `default: state <= S_IDLE` 回復。合成工具做 FSM 重新編碼時可能把 default 分支優化掉 | 若有安全需求，加 `// synopsys full_case` 的反面：明確標示 safe FSM (`set_fsm_encoding` / `-safe`) |

---

## 2. CDC / RDC

### 2.1 是否真的單一時脈

**確認**：8 個 RTL 檔中所有 `always_ff` 都是 `@(posedge clk or negedge rst_n)` 或 `@(posedge clk)` (`pcie_tl_fifo.sv:47`)，沒有第二個 clock、沒有 gated clock、沒有 negedge 取樣。IP 內部沒有任何 synchronizer，也不需要 — 前提是下表所有輸入都已經在 `clk` domain。

### 2.2 每一個可能來自其他 domain 的輸入

| ID | 嚴重度 | 訊號 | 在真實系統中的來源 | 目前 RTL 的用法 | 整合時需要 |
|---|---|---|---|---|---|
| C-01 | Med | `rst_n` | 板級 PERST# / PHY reset，非同步 | 所有 flop 的 async reset。Assert 非同步沒問題；**deassert** 若沒有對齊 `clk`，不同 flop 可能在不同 cycle 離開 reset (例如 `u_rx.state` 與 FIFO 指標)，另有 recovery / removal 違規 | 頂層外加 reset synchronizer (async assert、2-FF sync deassert)。IP 內沒有，文件 4.2 的 port 說明也沒寫這個要求。`tb/tb_top.sv:22` 是在 posedge 用 blocking 釋放 reset，剛好與 clock edge 同時，這個條件完全沒被驗到 (T-12) |
| C-02 | Med | `link_up` | DLL 的 DL_Up，通常在 PHY 的 pclk domain；若 user clock 與 pclk 不同源就是非同步 | 當成同步 clear 使用，而且**組合地**進到 `rx_ready` (`rx.sv:102`)、`req_ready` / `wd_ready` (`requester.sv:111`, `:137`)、`np_ready` (`completer.sv:94`)、TX 仲裁 (`tx.sv:133`)，並直接接到 5 個 FIFO 的 `clr`。非同步時會有 metastability，而且各模組可能在不同 cycle 看到變化 → 部分 FIFO 清了、部分沒清 | 若 DLL 不在同一個 clock：2-FF synchronizer 後再進 IP。即使同 domain 也建議在 IP 入口打一拍，消除 L-08 的組合路徑 |
| C-03 | Med | `fc_*_limit[7:0/11:0]`、`fc_inf` | DLL 收到 UpdateFC 後更新，多 bit | 直接進比較器 (`tx.sv:119-123`)。多 bit bus 跨 domain 不能用 2-FF，取樣到一半更新的值會讓 `fc_hdr_ok` 誤判為有 credit → 違反 FC | 必須與 `clk` 同 domain；否則用 valid/ack handshake 或 gray code。`fc_*_cons` / `fc_*_alloc` 輸出回 DLL 也是同樣的要求 |
| C-04 | Med | `rx_*`、`tx_ready` | DLL | 一般同步串流 | 與 `clk` 同 domain，否則需要 async FIFO。目前 `rx_ready` 可以 back-pressure，但真實 DLL 的 TLP 輸出通常不能被擋 (見 R-03) |
| C-05 | Low | `req_*`、`wd_*`、`cpl_ready`、`tgt_*` | 使用者邏輯 | 同步 | 使用者邏輯若在別的 clock，需要自行加 async FIFO；`tgt_rdata_valid` 沒有對應的 ready，bridge 必須保證順序與筆數 |
| C-06 | Low | Configuration 輸出 `cfg_mps`、`cfg_bus_master_en` 等 | — | flop 直出 | 若被其他 domain 使用，屬 quasi-static，可用 2-FF |

### 2.3 Reset domain (RDC)

只有一個 reset (`rst_n`)，沒有跨 reset domain 的路徑。但 `link_up` 實質上是第二個「軟 reset」，以下逐項檢查它掉下時每個狀態元件的行為：

| 元件 | Link down 時 | 判定 |
|---|---|---|
| `u_rx.u_rx_fifo` / `u_len_fifo`、`in_cnt` (`rx.sv:105-135`) | 清空 | 正確。模擬：`pcie_adv_link_flap_test` 4 次 link down 後流量正常 |
| RX parser `state`、錯誤 pulse (`rx.sv:351-358`) | 回 `S_IDLE`，pulse 清 0 | 正確。`pend_*`、`np_will_push`、`cnt`、`hdr[]` 沒清，但都會在 `S_IDLE` / `S_DECIDE` 重新載入，已確認無殘留路徑 |
| `fc_*_alloc` (`rx.sv:589-593`) | 回初值 | 正確。`link_bounce()` 內有檢查 |
| `fc_*_cons`、TX `state` (`tx.sv:179-186`) | 清 0、回 `T_IDLE` | 正確。`src_q` / `hdr_idx` 沒清但只在非 idle 時使用。**`tx_valid` 在封包中途直接掉下** — 介面約定 4.3 有寫，但 `tb/if/pcie_link_if.sv` 的斷言沒有跟上 (T-01) |
| Completer `state`、`u_cpl_buf` (`completer.sv:142-143`, `:71-82`) | 回 `C_IDLE`、清空 | **不完整 (R-02)**：已送出的 `tgt_rd` 沒有辦法取消，遲到的 `tgt_rdata_valid` 在下一次 `C_FETCH` 被收進去。另外 `tgt_rd_valid` 在等待 `tgt_rd_ready` 時直接掉下，違反 valid/ready 慣例 (Verilator 上 `a_rd_stable` 觸發) |
| `tgt_wr_valid` (`rx.sv:276-279`) | parser 回 idle → valid 掉下 | MWr 寫到一半就停，前半已寫入、後半沒寫 (partial write)。規格上 DL_Down 等同 reset 所以可接受，但 `a_wr_stable` 會觸發 |
| Requester 三個 FIFO、`p_pkt_cnt` (`requester.sv:119-145`) | 清空 | **錯誤 (R-01)**：應用端還沒送完的 payload 在 link-up 後繼續進 FIFO |
| `tag_outstanding`、`rsv_total` (`requester.sv:161-163`) | 清 0 | 狀態本身正確 (`rsv_tag[]` 沒清但只在 tag 有效時使用)。**應用端不知道讀取被取消 (R-04)** |
| `cpl_valid` (`rx.sv:281-285`) | 直接掉下，沒有 `cpl_eop` / `cpl_last` | 應用端收到半個 Completion (CC-51)。`a_cpl_stable` 會觸發 |
| Configuration Space | 不變 | G-04，已知 |

---

## 3. RTL 功能問題

### R-01 (Critical) Link down 之後 MWr 的 header 與 payload 永久錯位

- **位置**：`rtl/pcie_tl_requester.sv:137` (`wd_ready = link_up && !pd_full`)、`:140-145` (`p_pkt_cnt`)、`:119-123` (`u_p_hdr` 的 `clr`)。
- **機制**：`req_*` 與 `wd_*` 是兩個獨立通道。Header 握手完成後、payload 還沒送完時 `link_up` 掉下：header FIFO 與已送入的 payload 被清掉，`wd_ready` 變 0，應用端的下一個 beat 停在介面上。Link 恢復後 `wd_ready` 回到 1，剩下的 beat (含 `wd_last`) 被收進 data FIFO，`p_pkt_cnt` 變成 1，但沒有對應的 header。下一筆 MWr 的 header 一進來，`p_valid` 立刻成立，TX 用**新 header + 舊 payload 的尾巴**送出；新 payload 再留給下下一筆。錯位會一直持續到下一次 link down。
- **為什麼是合法情境**：`pcie_tl_top` 的應用端介面沒有任何訊號告訴使用者「你的請求被 flush 了」。使用者邏輯只看到 `wd_ready` 低了一陣子，這與 FIFO 滿的 back-pressure 無法區分。
- **模擬證據**：`pcie_adv_link_mwr_drop_test`，seed 1 / 2 / 3 全部失敗，每次都是恢復後的 3 筆 MWr 共 24 個 DW 全錯：

  ```
  UVM_INFO  @ 1246000: ...link_agt.drv [LINK_DRV] link DOWN (#1) for 40 cycles
  UVM_INFO  @ 1406000: ...link_agt.drv [LINK_DRV] link UP
  UVM_ERROR @ 2086000: ...env.sb [SB_MWR] payload DW0 83ddb68a expected c1000000
  UVM_ERROR @ 2086000: ...env.sb [SB_MWR] payload DW1 0e3f4789 expected c1000001
  ...
  UVM_ERROR @ 2994000: ...vseq.dir [ADV_LINK_MWR] 24 of 24 DW written after the link recovery are wrong:
                   MWr headers are paired with stale payload
  ```
  `83ddb68a ...` 正是 link down 前那筆 64-DW MWr 的後段隨機資料。
- **建議修正** (擇一)：
  1. Requester 記錄「已接受 header 但 payload 未收完」的筆數。Link down 時不清這個計數，link-up 後先把對應數量的 `wd_last` 之前的資料丟掉 (drain) 再恢復正常。
  2. 把 payload 併入請求通道：`wd_*` 只在有 header 等待 payload 時才 ready，link down 時維持 `wd_ready = 1` 並丟棄資料直到 `wd_last`。
  3. 至少提供 `req_flush` / `link_up_o` 狀態輸出並在 4.3 節明訂「看到 flush 必須放棄目前的 burst」。(只改文件不改 RTL 的話，嚴重度仍是 High。)

### R-02 (High，原 G-14) Link 快速恢復後 CplD 帶到上一筆讀取的資料

- **位置**：`rtl/pcie_tl_completer.sv:113-122` (buffer 寫入條件只看 `state == C_FETCH && tgt_rdata_valid`)、`:142-143`。
- **模擬證據**：`pcie_adv_link_fast_flap_test` (target 讀延遲固定 8 cycle，link down 2 cycle)，seed 1 / 2 / 3 全部失敗：

  ```
  UVM_INFO  @ 1258000: [LINK_DRV] link DOWN (#1) for 2 cycles
  UVM_INFO  @ 1266000: [LINK_DRV] link UP
  UVM_ERROR @ 1618000: [SB_CPL] MRd data DW0 (BAR off 00000800): got 39437557 expected 585a0000
  ...
  UVM_ERROR @ 1618000: [SB_CPL] MRd data DW6 (BAR off 00000818): got 585a0000 expected 585c0000
  ```
  DW0..5 是被中止的那筆讀取 (BAR offset 0) 的資料，DW6 才開始出現新讀取的第一筆 (`585a0000` 是 offset 0x800 的值)，位移了 6 個 DW。
- **建議修正**：completer 記錄「已發出、尚未回來」的 target 讀取數 (`issue_cnt - rcv_cnt`)，link down 時保留這個數字並在回到 `C_IDLE` 後先把等量的 `tgt_rdata_valid` 丟掉，期間 `np_ready = 0`。或在 target 介面增加讀取 ID / flush 訊號。

### R-03 (High，原 G-09) 宣告無限 Completion credit 卻會對 Completion back-pressure

- **位置**：`rtl/pcie_tl_requester.sv:108-109` (`rsv_total == 0` 時不檢查)、`rtl/pcie_tl_rx.sv:102`。
- **模擬證據**：`pcie_adv_slow_app_test` (單筆 1024-DW 讀取、`cpl_ready` 3%)，seed 1 / 2 / 3 分別有 441 / 404 / 265 個 cycle `rx_valid && !rx_ready`：

  ```
  UVM_ERROR @ 6178000: ...link_agt.mon [FC_CHK] DUT de-asserted rx_ready although the RC obeys the advertised credits
  ```
- **補充**：`CPL_BUDGET` 的估算 (`top.sv:120-122`) 只在應用端「不比 link 慢」時成立。真正的保證應該是：一筆讀取的預留量 > 可用空間時不得送出，即使沒有其他 outstanding 讀取。
- **建議修正**：移除 `rsv_total == '0` 的例外，改成 elaboration 時檢查 `CPL_BUDGET >= cpl_rsv(MRRS 上限)`，並以 `mrrs` 限制 `req_len` (同時解掉 G-06)；超過的請求由 requester 拒絕 (回錯誤) 或拆成多筆。

### R-04 (High) Link down 時應用端的 outstanding 讀取沒有任何結束指示

- **位置**：`rtl/pcie_tl_requester.sv:161-163`、`rtl/pcie_tl_rx.sv:303-311`, `:351-358`。
- **說明**：`tag_outstanding` 直接清 0。應用端手上還有 N 個 Tag 在等，之後同一個 Tag 值會被重新配給新的讀取 (`pcie_adv_link_flap_test` 確認 link-up 後第一筆讀取拿到 Tag 0)。使用者邏輯若以 Tag 為索引管理 buffer，會把新讀取的資料寫進舊讀取的 buffer。正在傳給應用端的 Completion 也只是 `cpl_valid` 消失。
- **與 G-02 的關係**：G-02 (沒有 Completion Timeout) 修好之後需要一條「合成一個錯誤 Completion 給應用端」的路徑，link down 應該共用它。
- **建議修正**：新增 `cpl_abort` (或以 `cpl_status = 3'b111` + `cpl_last`) 對每個 outstanding Tag 逐一通知，通知完才釋放 Tag；或最低限度輸出 `tag_outstanding` 與一個 `flush` pulse。

### R-05 (High) Completion 可被應用端的 MWr 流量無限期餓死

- **位置**：`rtl/pcie_tl_tx.sv:134-136`。
- **說明**：只要 `p_pending` 為 1 就只考慮 Posted。Header FIFO 深度 4，應用端連續寫入時 `p_pending` 不會掉下來；即使 Posted 被 PD credit 擋住，Completion 與 NP 也不能走。Host 的 CfgRd / MRd 會 Completion Timeout。規格只要求 Posted 不被 NP / Cpl 擋住，並沒有要求 Endpoint 自己的 MWr 擋住回給 Host 的 Completion — 兩者方向相反，沒有順序關係 (Base Spec Table 2-39 的 Completion 列對 Posted 是「Y/N」)。
- **模擬觀察**：`pcie_adv_fc_wrap_test` 中 270 筆應用端 64-DW MWr 與 4200 筆 CfgWr 同時跑時沒有卡死，是因為應用端 driver 每筆之間有空檔。這個測試不能證明沒有餓死。
- **建議修正**：Completion 不受 `p_pending` 限制 (只有 NP 需要等 Posted)，或 P 與 Cpl 之間做 round-robin；Posted 被 credit 擋住時一定要讓 Completion 過。

### 其餘 RTL 功能發現

| ID | 嚴重度 | 位置 | 說明 | 建議 |
|---|---|---|---|---|
| R-06 | Med | `rtl/pcie_tl_rx.sv:391-401`, `:514-569` | Parser 在封包內完全不看 `f_sop`。若 DLL 送出「沒有 EOP 的殘段」後緊接一個正常 TLP (nullified TLP 的常見表現)，兩者被當成同一包：報一次 Malformed，**後面那個正常 TLP 也一起被丟掉**，它的 credit 不會歸還，若是 NP 則 Host 等不到 Completion。RX 介面也沒有 `rx_err` / discard 輸入讓 DLL 宣告 nullify | 增加 `rx_discard` (EDB) 輸入，或在 ingress 端 (`rx.sv:103-109`) 偵測「packet 內又來 SOP」時補一筆長度並標記前一段為壞包 |
| R-07 | Med | `rtl/pcie_tl_requester.sv:137` | `wd_*` 在 `bus_master_en = 0`、甚至沒有任何 header 時都會被接受並累計 `p_pkt_cnt`。應用端的 bug (多送一個 `wd_last`) 會造成之後所有 MWr 錯位，RTL 沒有任何偵測。與 R-01 同一個結構性弱點 | Requester 追蹤每個 header 的 `req_len`，`wd_last` 位置不符時輸出 error；或乾脆用 `req_len` 計數、不依賴 `wd_last` |
| R-08 | Med | `rtl/pcie_tl_rx.sv:484-499`、`rtl/pcie_tl_requester.sv:156-174` | Tag 洩漏：Completion 若被判為 Malformed (長度不符、超過 MPS) 會被丟棄但 Tag 不釋放。32 個 Tag 用完後讀取永久卡住。G-02 (無 timeout) 的另一個入口 | 與 G-02 一起修：timeout 或在 Malformed 且 Tag 可辨識時以錯誤狀態結束該請求 |
| R-09 | Med | `rtl/pcie_tl_completer.sv:94`, `:104` | CfgWr0 在 `np_rel_valid` 當拍就寫入暫存器 (`cfg_wr_en`)，但 Completion 之後才送。若此時 link down，Host 沒收到 Completion 卻已經生效；另外 `cfg_rd_reg = np_req.cfg_reg` 是組合讀，CfgRd 的資料在 pop 當拍取樣，與同拍的錯誤事件 (`ev_*`) 設定有 1 拍差。功能上可接受，但 Status 讀值與事件的先後沒有被任何測試鎖定 | 文件化；`cp_set_clr_race` (testplan) 需要一個 directed test |
| R-10 | Med | `rtl/pcie_tl_rx.sv:410-411` | (G-25 補充) `dcred = dcred9[7:0]` 不只影響 `MPS_SUPPORTED = 5`：預設參數下收到 Length 1021..1024 的 **Malformed** MWr 也會少還 256 個 PD credit。因為 DUT 只宣告 64 個 PD credit，守規矩的對方送不出這種封包，所以只在對方違規時發生 | `pend_pd` / `np_q.npd_credits` 用 9 bit |
| R-11 | Med | `rtl/pcie_tl_tx.sv:119-123` 與 `rtl/pcie_tl_requester.sv:111-112` | Requester 不檢查 `req_len` 與 MPS / MRRS / 4KB (G-06、G-07、G-20 已列)。補充一點：`cfg_mps` 是在請求被接受之後才可能被 Host 改小 (CfgWr Device Control)，已在 FIFO 內的 MWr 會以舊 MPS 送出 → 對 Host 而言是 Malformed。規格要求改 MPS 時系統需 quiesce，但 IP 完全沒有防護 | 在 TX 送出前再檢查一次，超過時丟棄並回報 |
| R-12 | Low | `rtl/pcie_tl_rx.sv:258` | Unexpected Completion 的判斷包含 `h_cpl_req_id == completer_id`，但不檢查 Completion 的 Status 是否為保留值、也不檢查 `h_cpl_id`。CRS 狀態對 Memory Read 是違規的 (G-10)，模擬確認 DUT 原樣交給應用端並釋放 Tag (`pcie_adv_cpl_status_test`) | 保留 Status 與 CRS 轉成 UR 語意或另外輸出 error |
| R-13 | Low | `rtl/pcie_tl_cfg_space.sv:111-123` | `capture_en` 與 `wr_en` 同源 (`completer.sv:100-104`)，所以對 **RO 暫存器**的 CfgWr0 也會更新 Bus / Device Number — 這符合規格 (每一個 Type 0 CfgWr 都要擷取)。但 Function ≠ 0 的 CfgWr0 (`np_req.ur`) 不擷取，也合理。`pcie_adv_cov_closure_test` 已覆蓋「Bus Number 中途改變」 | 無需修改，補進文件 |
| R-14 | Low | `rtl/pcie_tl_requester.sv:69-78` | Tag 一律取最小的 free tag。Completion 回來馬上重用同一個 Tag，對 Host 端 debug (區分新舊請求) 不友善，也讓遲到的重複 Completion 更容易撞到新請求 | 改成 round-robin 配置 |

### 已用模擬確認為正確的行為

| 項目 | 測試 | 結果 |
|---|---|---|
| 32 個 Tag 全部 outstanding 時第 33 筆讀取被擋住，且不會送上 link；Tag[7:5] ≠ 0 或 Requester ID 不符的 Completion 不會釋放 Tag | `pcie_adv_tag_test` | 通過 |
| Completion 預留量：4 筆 128-DW 讀取 (4 x 164 = 656 ≤ 672) 之後第 5 筆被擋，任一筆完成後放行 | `pcie_adv_tag_test` | 通過 |
| `bus_master_en = 0` 擋住新請求，重新致能後繼續 | `pcie_adv_tag_test` | 通過 |
| 10 個 credit 計數器全部回繞 (`fc_ph/pd/nph/npd_alloc`、`fc_ph/pd/nph/cplh/cpld_cons`；`fc_npd_cons` 恆為 0)，回繞前後 credit 守恆 | `pcie_adv_fc_wrap_test` | 通過 (RX P 280/4480、NP 4227/4204；TX P 270/4320、NP 270、CPL 4497/4613，0 個不符) |
| Length = 1024 (欄位值 0)：RC 一次讀完整個 4KB BAR (16 個 CplD，第一包 Byte Count 欄位 = 0)，含 BE = 8/1 (Byte Count 4090)；應用端 1024-DW MRd 以 3DW 與 4DW header 送出 | `pcie_adv_bar_len_test` | 通過 |
| BAR0 第一個 / 最後一個 DW、結束在 BAR 尾端、base − 4、base + size、位址 > 4GB、4DW header + 低位址 | `pcie_adv_bar_len_test` | 通過 (6 次 UR 與預期相符) |
| 零 idle 連續封包：8 個 MWr 用完全部 PH/PD credit、8 個 MRd 用完 NPH、P/NP/Cfg 交錯，全部帶 TD=1 一輪 | `pcie_adv_b2b_test` | 通過 |
| Host 回 CA / UR / CRS (含 TD=1)、前半 SC 後半 CA、帶資料的 CA；Status[13:12] 與 Device Status[3:2] 的設定與 RW1C (含 byte enable 選擇性清除) | `pcie_adv_cpl_status_test` | 通過 |
| Link down x 4 (RC 流量進行中、6..9 個 Tag outstanding)：恢復後 credit 回初值、舊 Tag 的 Completion 判為 unexpected、Tag 從 0 重新配置、32 個 Tag 全部可用、隨機流量正常 | `pcie_adv_link_flap_test` | 通過 |

---

## 4. UVM 環境品質

### 4.1 記憶體成長 / 洩漏

| ID | 嚴重度 | 位置 | 說明 | 建議 |
|---|---|---|---|---|
| T-06 | Med | `tb/uvm/link_agent/pcie_link_sequencer.sv:35`, `:43-47`, `:50-61`, `:64-67` | `cpl_q` 無上限：`mem_rd(..., wait_done = 0)` (`pcie_rc_seqs.sv:99`) 的 Completion 永遠沒人取走，`flush_cpl()` 全專案沒有任何呼叫者。`pcie_adv_fc_wrap_test` 結束時佇列內約有 4,500 個 `pcie_tlp_item` (含 payload)。更嚴重的副作用：`alloc_tag()` 是 8 bit 會回繞，`wait_cpl()` 只比對 Tag，256 筆之後新的請求會**撿到舊請求留下的 Completion**，sequence 以為自己完成了、拿到錯的資料 | (1) `wait_done = 0` 的請求在送出時登記「不需要」，`run_phase` 收到就丟；(2) `wait_cpl` 找到後檢查 `start_time` 晚於請求送出時間；(3) Tag 配置改成「未 outstanding 的才配」 |
| T-07 | Med | `tb/uvm/env/pcie_tl_scoreboard.sv:76-77`, `:327`, `:360` | `ord_np` / `ord_p_done` 每個應用端請求加一筆，只增不減。長時間回歸 (testplan 要求每測試 50 seeds、加大 txn 數) 會線性成長；`check_dut_mrd` 的 while 迴圈 (`:341`) 靠 `ord_wm` 往前推所以不會變慢，但已推過的項目沒有刪除 | `ord_wm` 前進時 `ord_np.delete(ord_wm)` / `ord_p_done.delete(ord_wm)` |
| T-08 | Low | `tb/uvm/link_agent/pcie_link_sequencer.sv:38` | `req_mbx` 是無上限 mailbox，沒有 responder 在跑的測試 (只有應用端流量) 會一直累積 | 有 responder 才收，或設上限並報錯 |
| T-09 | Low | `tb/uvm/env/pcie_tl_coverage.sv:16`, `:102-106` | `cpl_split_idx[tag]` 只在「最後一包」時刪除，Completion 被 link down 截斷或 DUT 少回一包時殘留，之後同一個 Tag 的 `split_idx` 從錯的值開始 → 覆蓋率資料不正確 | Link down 時清空；以 `{req_id, tag}` 為 key |
| T-10 | Low | `tb/uvm/link_agent/pcie_link_driver.sv:157-185` | `return_credits` 每個 DUT TLP fork 一個 process，壽命最多 `credit_ret_max` cycle 所以有界。但 reset / link down 不會 kill，舊 process 之後還會去改 `*_lim` | 用一個 delay queue 取代 fork，或 fork 內檢查 epoch |
| T-11 | Med | `tb/uvm/seq/pcie_vseqs.sv:26-31` | `start_host()` 用 `fork ... join_none` 啟動永不結束的 responder，沒有 handle 也沒有 kill。每個測試結束時都有一個 `UVM_WARNING [SEQPRTZMB] The parent process ... was terminated without killing the sequence`。testplan 6.1 第 5 條要求沒有預期外的 warning | vseq 保留 handle，`post_body` 或 test 的 `post_main` 呼叫 `s.kill()`；或 responder 改成 `uvm_component` |

### 4.2 Objection、phase、結束條件

| ID | 嚴重度 | 位置 | 說明 | 建議 |
|---|---|---|---|---|
| T-05 | High | `tb/uvm/test/pcie_tl_tests.sv:43-55`；`tb/uvm/seq/pcie_rc_seqs.sv:55`, `:73`, `:107`, `:237`；`tb/uvm/link_agent/pcie_link_driver.sv:97`；`tb/uvm/req_agent/pcie_req_agent.sv:50`, `:62` | 見摘要。`settle()` 有逾時，但它只在 sequence 自己結束後才被呼叫。任何 DUT 卡死 (G-07、R-05、Tag 用完) 都會讓 `wait_cpl` 或 driver 的 `do ... while (ready !== 1)` 永遠等下去，regress script 也不會結束 | `pcie_tl_base_test::build_phase` 加 `uvm_top.set_timeout()`；`wait_cpl` 加逾時參數並報 `uvm_error`；driver 加 ready 逾時監看 (testplan CK-4)。進階測試已在 `pcie_adv_base_test` 設 4 ms |
| T-13 | Med | `tb/uvm/test/pcie_tl_tests.sv:49`, `:57-64` | (1) Drain time 1 us 固定值，沒有依 `credit_ret_max` / `cpl_delay_max` 調整；(2) `report_phase` 只數 `UVM_ERROR + UVM_FATAL`，SVA 的 `$error` 不在內：VCS 上斷言失敗仍會印 `TEST PASSED`，regress 的 grep (`sim/Makefile` 的 `regress` target) 也只看這一行；(3) Verilator 上則相反，`$error` 直接 `$stop`，沒有任何 summary，regress 顯示 `NO RESULT` | 斷言失敗改用 `uvm_error` (在 interface 內 `import uvm_pkg`，或用 `$assertoff` + bind 一個 UVM checker)；VCS regress 另外 grep `\[SVA\]` 與 `Offending` |
| T-14 | Med | 全部 component | 只使用 `run_phase`。沒有 `reset_phase` / `pre_reset`，沒有任何 component 處理「模擬中途 reset」：driver 的 `@(posedge vif.rst_n)` 只等一次 (`link_driver.sv:37`、`req_agent.sv:31`、`tgt_agent.sv:24`)，scoreboard 與 `pcie_cfg_model` 不會重置 | Monitor 偵測 `rst_n` 下降後經 analysis port 發 reset 事件；driver 用 `fork ... disable` 包住主迴圈 |
| T-15 | Low | `tb/uvm/env/pcie_tl_scoreboard.sv:430-442` | 結束檢查完整 (6 個佇列 + 3 個事件計數)。缺：(1) 沒檢查 `n_checks > 0` (空測試也會 PASS)；(2) 沒檢查 link monitor 的 `n_fc_violation`；(3) credit 守恆 (T-04) | 加入；(3) 已由 `pcie_adv_fc_checker::check_phase` 補上 |

### 4.3 Clocking block 與 sequence 之間的 race

| ID | 嚴重度 | 位置 | 說明 | 建議 |
|---|---|---|---|---|
| T-12 | Med | `tb/tb_top.sv:18-23` | `rst_n` 在 `@(posedge clk)` 之後用 blocking assignment 釋放，與 DUT 的 clock edge 同一個 time step。Reset 釋放與第一個 active edge 的先後由模擬器排程決定 (VCS 與 Verilator 可能不同)，而且永遠沒有測到「非同步釋放」(C-01) | 用 `#1` 或 negedge 釋放；另加一個在 clock 週期內隨機時間點釋放的測試 |
| T-16 | Med | `tb/uvm/tgt_agent/pcie_tgt_agent.sv:28`, `:31` | Target driver 判斷握手時 `wr_valid` 用 clocking block 取樣值 (`vif.drv_cb.wr_valid`)，`wr_ready` 卻直接讀 interface 訊號 (`vif.wr_ready`)。因為 output skew 是 `#1`，在 clocking event 當下 raw 訊號還是上一拍的值，所以結果剛好正確；但只要有人把 output skew 改成 0 或改用 NBA 直接驅動就會壞掉。monitor 用的是 `mon_cb` 兩邊都取樣，兩者的判斷基準不同 | Driver 內部記住自己上一拍驅動的 ready 值 (本次新增的 `adv_drive_tx_ready` 就是這樣做)，或在 `drv_cb` 加 `input wr_ready` |
| T-17 | Low | `tb/uvm/link_agent/pcie_link_driver.sv:142-152`、`tb/uvm/req_agent/pcie_req_agent.sv:42` | `sync_cb()` / `last_cb` 是為了修「sequence 在 clock edge 上送 item」的 race 而加的補丁，依賴另一條 thread (`drive_tx_ready` / `drive_cpl_ready`) 每拍更新 `last_cb`。兩條 thread 在同一個 time step 的執行順序沒有保證：item 若在 `drive_tx_ready` 更新 `last_cb` 之前到達，會多等一拍 (無害)；邏輯正確但脆弱 | Driver 主迴圈改成每拍 `@(drv_cb)` 後 `try_next_item()`，不需要 `last_cb` |
| T-18 | Low | `tb/uvm/seq/pcie_vseqs.sv:50-58`、`tb/uvm/seq/pcie_rc_seqs.sv:438` | Sequence 內直接 `@(posedge cfg.link_cfg.vif.clk)` 並讀 scoreboard 狀態，與 monitor 的 `@(mon_cb)` 同拍競爭 (`is_idle()` 可能差一拍)。因為 `settle` 要求連續 200 拍，實務上沒有影響 | 改用 `vif.mon_cb` |

### 4.4 config_db、factory、可重用性

| ID | 嚴重度 | 位置 | 說明 | 建議 |
|---|---|---|---|---|
| T-02 | High | `tb/uvm/link_agent/pcie_link_driver.sv:35-46`, `:78-104` | 見摘要。本次以 factory override (`pcie_adv_link_driver`) 重寫 `run_phase` 繞過，但 `drive_tlps` / `wait_for_credits` 是 non-virtual protected task，子類別只能整段重寫 | 把 link 狀態機 (down → InitFC → up) 做進 driver，提供 `link_down(n)` API 或一個 `pcie_link_ctrl_item`；task 改 `virtual` |
| T-19 | Med | `tb/uvm/env/pcie_tl_env.sv:64-65`、`tb/uvm/link_agent/pcie_link_agent.sv:35-37`、`tb/uvm/tgt_agent/pcie_tgt_agent.sv:39-41` | Passive mode 的程式碼路徑存在 (`is_active` 判斷) 但整個環境無法真的以 passive 執行：(1) `pcie_tgt_driver` 同時扮演 BAR0 記憶體模型，passive 時 `cfg.tgt_cfg.mem` 沒人更新，scoreboard 的 MRd 資料比對仍可運作 (用自己的 shadow)，但 `pcie_adv_scoreboard::flush_link_down` 之類需要真實內容的功能會錯；(2) link agent passive 時沒有人驅動 `link_up` 與 credit limit，monitor 的 credit 檢查依賴 driver 寫到 interface 的值 — 這點是對的 (monitor 只看 interface)；(3) `vseqr.link_seqr` 變成 null，所有 vseq 都會 null dereference，沒有保護 | 在 SoC 層級重用前：把記憶體模型從 driver 拆出來變成獨立 component 由 monitor 更新；vseq 檢查 sequencer handle |
| T-20 | Med | `tb/tb_top.sv:29-41`、`tb/uvm/common/pcie_tl_cfg.sv:124-133` | DUT 參數在 `tb_top` 寫死，`pcie_tl_env_cfg` 的對應欄位只靠註解「must match」維持一致，沒有任何檢查。testplan 6.2 要求的 3 組參數組合目前無法執行 | `tb_top` 用 `` `ifdef `` / parameter 帶入並把同一組值 `uvm_config_db::set` 給 env_cfg；或由 test 讀 `$value$plusargs` 後與 DUT 的 `cfg_*` 輸出、CfgRd 結果交叉檢查 |
| T-21 | Low | `tb/uvm/test/pcie_tl_tests.sv:35`、`tb/uvm/seq/pcie_rc_seqs.sv:21`、`tb/tb_top.sv:114-116` | `env_cfg` 用 `"*"` 設給所有子元件 (範圍過大)；sequence 用 `uvm_config_db::get(p_sequencer, ...)` 每次 `pre_body` 查一次 (`mk()` 很頻繁時沒問題，因為只在 pre_body)；virtual interface 設給 `"uvm_test_top"` 而不是用 wildcard，換 test 名稱不受影響，OK | 可接受；`"*"` 改成 `"env*"` |
| T-22 | Low | `tb/uvm/seq/pcie_vseqs.sv:146-147` | `pcie_app_ur_vseq` 在 run time 直接改 `cfg.link_cfg.ur_base / ur_limit` (共用的 config 物件)。同一個 test 內之後的 sequence 都會受影響，且改動沒有紀錄 | 當成 responder sequence 的欄位 |
| T-23 | Low | `tb/uvm/common/pcie_tlp_item.sv:99-127`, `:155-161` | (1) 用 `uvm_field_*` 巨集 (效能差，`payload` 最多 1024 DW 會被 `sprint` / `copy` 整個處理)；(2) `post_randomize` 用 `$urandom()` 產生 payload，不受 `randomize()` 的 seed / constraint 控制 (Verilator 與 VCS 的可重現性行為不同)；(3) `unpack_dw` 在 `ERR_BAD_TYPE` 時 `kind` 保留預設值 `TLP_MRD` (`:249-252`)，下游若沒有先看 `err` 就會誤判 | 手寫 `do_copy` / `do_compare`；payload 改 `rand` + `constraint size`；`kind` 加一個 `TLP_UNKNOWN` |
| T-24 | Low | `tb/uvm/tgt_agent/pcie_tgt_agent.sv:7`、`tb/uvm/env/pcie_tl_coverage.sv:5` | `pcie_tgt_driver` 是 `uvm_component` 而不是 `uvm_driver` (reactive slave，沒有 sequence)，無法用 sequence 注入錯誤 / 特殊延遲；coverage 不是 `uvm_subscriber` (因為有 4 個 imp，合理) | Target 加一個 response sequence (延遲、未來的 CA 輸入) |

### 4.5 Scoreboard 完整性

| ID | 嚴重度 | 位置 | 說明 | 建議 |
|---|---|---|---|---|
| T-03 | High | `tb/uvm/env/pcie_tl_scoreboard.sv:185-204` | 見摘要。本次的 directed test 都先 `settle()` 再送重複 Completion 來避開這個 race | 預測改成兩段：Completion 進 link 時先排入 per-tag queue，等應用端看到 `cpl_last` (或 `err_unexp_cpl`) 時再決定哪一個是 unexpected |
| T-04 | High | — | 見摘要 | 把 `pcie_adv_fc_checker` 併入 env |
| T-25 | Med | `tb/uvm/env/pcie_tl_scoreboard.sv:393-406` | `write_tgt` 對 target **讀取**直接 return。讀取的位址、次數、順序完全沒檢查：completer 多讀 (read-to-clear 暫存器會出事，G-19)、讀錯位址但資料剛好相同、或 UR 的請求仍去讀 target，都不會被發現。資料正確性只靠 CplD 內容間接驗證 | 預測每筆 MRd 的 `tgt_rd` 位址序列並比對；UR / 零長度讀取預期 0 次 (配合 G-19 的決定) |
| T-26 | Med | `tb/uvm/env/pcie_tl_scoreboard.sv:150`, `:176-179` | BAR 內位址以 `& ~bar_wmask()` 繞回，與 RTL (`rx.sv:291`、`completer.sv:110`) 用的是同一個公式 — 參考模型照抄了 RTL 的 G-18 行為，越過 BAR 尾端的請求永遠「通過」 | 依規格預測 (UR 或 Malformed)，讓測試失敗來追蹤 G-18 |
| T-27 | Med | `tb/uvm/env/pcie_cfg_model.sv:67`, `:75`；`tb/uvm/env/pcie_tl_scoreboard.sv:261-264` | (E-1、E-2、E-4 已列) 補充：Status / Device Status 的錯誤位元被 mask 掉，所以 `cfg_space.sv:120-123` 的 4 條事件路徑在原環境中**沒有任何檢查**；本次在 `pcie_adv_cpl_status_dir` 以 sequence 自我檢查補上 | 參考模型加入事件預測 |
| T-28 | Med | `tb/uvm/env/pcie_tl_scoreboard.sv:282-291` | MRd 資料比對接受「快照值」或「之後任何一次寫入的值」。只要資料曾經出現過就算對，DUT 把較舊的寫入值回給較新的讀取 (順序錯誤) 不會被抓到；`later` 也不檢查該筆寫入是否真的在讀取完成前到達 target | 用 target 介面上實際的讀 / 寫握手順序 (monitor 已經有) 來決定唯一正確值 |
| T-29 | Low | `tb/uvm/env/pcie_tl_scoreboard.sv:209-216`, `:330-348` | (E-9 已列) 只檢查 MRd 不越過 MWr。Completion 之間的順序 (同一筆讀取的多個 CplD 必須依位址遞增 — 有檢查，`:275-276`)、不同請求的 Completion 是否依序 — 沒有要求也沒有檢查，OK | — |
| T-30 | Low | `tb/uvm/req_agent/pcie_req_agent.sv:93`, `:108-110`, `:155` | Req monitor 的 `wr_wait_q` / `wd_buf` / `cpl_buf` 不處理 link down：link down 截斷 Completion 後，下一個 Completion 會報 `completion SOP before EOP` (monitor 自己的錯)。R-01 的情境下 monitor 會把 link down 前的 header 與 link-up 後的 payload 尾巴配成一筆「合法」請求 | Monitor 監看 `link_up` (需要從 link interface 拿，或在 req_if 加一個訊號) |

---

## 5. Functional Coverage 缺口

比對 `tb/uvm/env/pcie_tl_coverage.sv` 與 testplan 第 5 節。

### 5.1 現有 covergroup 中沒有意義或打不到的 bin

| 位置 | 問題 |
|---|---|
| `pcie_tl_coverage.sv:22` `cp_kind` | 自動 bin 包含 13 種 kind，`x_mem_len` / `x_mem_fbe` 用 `ignore_bins` 過濾。`TLP_CPL` / `TLP_CPLD` 在沒有應用端流量的測試永遠是洞，沒有依測試類型分 instance |
| `:23-30` `cp_len` 的 `big = {[65:1024]}` | 與 `cp_kind = MWR` cross 時這個 bin 代表「超過 MPS 的 Malformed MWr」，與合法的 MRd 65..1024 混在同一個 bin；沒有獨立的 1024 (欄位值 0) bin |
| `:32-33` `cp_fbe` / `cp_lbe` | 16 個自動 bin，不分 Length。`first_be = 0` 只有在 Length = 1 才合法；`x_mem_fbe` 把合法與不合法的組合 (E-5) 算在同一個 cross |
| `:34` `cp_err` | `rx_t.err` 是 monitor `unpack_dw` 的結果，`ERR_PAYLOAD_SHORT` / `LONG` 只代表長度不符。超過 MPS、Cfg 欄位錯誤、截斷 header、缺少 SOP 這些 Malformed 類型在這裡都是 `ERR_NONE` |
| `:35-38` `cp_cfgreg` | `others = default` 不計入覆蓋率；`cap = {[16:20]}` 把 5 個暫存器併成一個 bin；沒有與讀 / 寫、BE cross |
| `:50` `cp_status` | 只有 SC / UR — 因為 DUT 目前不會送 CA / CRS (G-22)，功能補上後要加 |
| `:51` `cp_split` 的 `later = {[2:$]}` | 預設 MPS 256B 下要 ≥ 129 DW 的讀取才會有第 3 包，OK；但沒有與 MPS 設定 cross，`pcie_tl_mps128_test` 的貢獻看不出來 |
| `:72-74` `cg_app_cpl` | `ca` bin 在原有測試打不到 (E-10)；沒有 CRS；`x_sts_last` 的 `{ur, last=0}`、`{ca, last=0}` 是不可能的組合 (非 SC 一定是 last) 卻算在分母裡 → 這個 covergroup **最高只能到 66.7%** |
| `:16`, `:102-106` | `split_idx` 以 Tag 為 key，見 T-09 |

### 5.2 完全沒有覆蓋的功能 (testplan 5.2 列了但沒實作) 與本次的處理

| testplan 項目 | 原狀態 | 本次 (`pcie_adv_coverage`) |
|---|---|---|
| `cg_rx`：TD、EP、TC、Attr、3DW/4DW、Length 邊界 (32/64/1024)、封包間隔、BAR 位置 | 無 | `cg_rx_adv`：`cp_td`、`cp_ep`、`cp_tc`、`cp_attr`、`cp_hdr4`、`cp_len` (8 bin 含 max)、`cp_gap` (b2b / 1..3 / 4+)、`cp_bar` (7 種位置)、`cp_zero_len`；cross `x_kind_td`、`x_kind_gap`、`x_kind_hdr4`、`x_bar_kind` |
| `cg_cfg`：暫存器範圍、BE、讀寫、Function | 無 | `cg_cfg_adv`：16 個暫存器 bin (含未實作與 Extended)、`cp_be`、`cp_func`；cross `x_reg_wr`、`x_wr_be`、`x_wr_func`。**未做**：`cp_rw1c`、`cp_set_clr_race`、`cp_mps_prog`、`cp_bus_change` (需要看暫存器內容，建議在 `pcie_cfg_model` 內取樣) |
| `cg_fc`：計數器回繞 | 無 | `cg_fc_wrap` (9 個計數器，直接看 interface 訊號)。**未做**：`cp_block_type`、`cp_margin`、`cp_simul_release` (需要 DUT 內部訊號，建議用 bind) |
| `cg_ord`：仲裁 | 無 | `cg_tx_adv.x_order` (前一個 / 目前 TLP 的類別 3 x 3)、`cp_gap`。**未做**：`cp_pending` 等需要內部 `p_pending / cp_valid / rq_np_valid` 的項目 |
| `cg_req`：outstanding 數、Tag 值 | 無 | `cg_tag` (32 個 Tag 值、outstanding 1 / 2..15 / 16..31 / 32)；`cg_app_adv` (Length 含 1024、BE 類型)。**未做**：`cp_rsv_block`、`cp_bme`、`cp_wd_phase` |
| `cg_cpl`：Status x 位置、Byte Count | 無 | `cg_cpl_in` (Status 4 種 x 有無資料 x TD、Byte Count 5 bin)、`cg_app_cpl_adv` |
| `cg_err`：Malformed / UR / Unexpected 的種類 | 無 | **未做**。需要 sequence 在 item 上標註意圖 (例如 `pcie_tlp_item` 加 `err_intent` 欄位)，單靠 monitor 還原不出來 |
| `cg_link`：link down 當下的狀態 | 無 | `cg_link_down`：link down 時 RX / TX 是否在封包中、target 讀 / 寫是否進行中、應用端 Completion / payload 是否進行中、是否有 outstanding Tag。**未做**：以 DUT FSM 狀態為 bin (需要 bind) |
| 介面 stall | 無 | `cg_stall`：8 個 valid/ready 介面各自發生 back-pressure |
| FSM 覆蓋 | 無 | 未做 — Verilator 沒有 FSM coverage，VCS 上用 `-cm fsm` (Makefile 已開) |

### 5.3 目前的數字 (Verilator，seed 1，單一測試的 instance coverage；Verilator 無法跨測試合併)

| 測試 | rx_adv | cfg_adv | cpl_in | app_cpl_adv | tx_adv | tag | app_adv | fc_wrap | stall | link_down |
|---|---|---|---|---|---|---|---|---|---|---|
| `pcie_adv_cov_closure_test` | 79.6 | 94.3 | 48.8 | 58.3 | 84.7 | 68.8 | 92.9 | 0 | 62.5 | 0 |
| `pcie_adv_bar_len_test` | 74.6 | 43.2 | 45.4 | 54.2 | 82.7 | 28.1 | 73.7 | 0 | 50.0 | 0 |
| `pcie_adv_cpl_status_test` | 43.8 | 52.2 | 74.2 | 78.1 | 46.6 | 28.1 | 25.4 | 0 | 25.0 | 0 |
| `pcie_adv_fc_wrap_test` | 53.8 | 48.8 | 42.1 | 30.2 | 82.6 | 100 | 48.2 | 100 | 37.5 | 0 |
| `pcie_adv_tag_test` | 31.1 | 43.2 | 42.1 | 58.3 | 59.4 | 100 | 32.6 | 0 | 37.5 | 0 |
| `pcie_adv_b2b_test` | 55.3 | 50.7 | 42.1 | 34.4 | 80.5 | 48.4 | 44.6 | 11.1 | 12.5 | 0 |
| `pcie_adv_link_flap_test` | 57.6 | 43.2 | 42.1 | 58.3 | 88.7 | 100 | 67.9 | 0 | 37.5 | 71.4 |

仍然是洞、需要在 VCS 合併後確認的項目：`cg_tx_adv.cp_gap.zero` (RTL 做不到，L-12，應列入排除)；`cg_link_down` 的 `cp_app_cpl` / `cp_wd_mid` 為 1 的 bin (只有預期失敗的測試會打到)；`cg_cpl_in.x_status_data` 中 `{ur, CplD}`、`{crs, CplD}`；`cg_rx_adv.x_kind_td` 的 `{cpl, td=1}` 需要 `pcie_adv_cpl_status_test`。

---

## 6. 其他觀察

| ID | 嚴重度 | 位置 | 說明 |
|---|---|---|---|
| T-31 | Med | `sim/Makefile.verilator`、`sim/Makefile` | (1) Verilator 預設會編譯 concurrent assertion，SVA 失敗時 `$error` → `$stop`，沒有 UVM summary；regress 顯示 `NO RESULT`，容易被當成工具問題而不是斷言失敗。(2) VCS 的 `regress` target 所有測試共用同一個 `SEED`，而且 `run` 失敗不會讓 make 回傳非 0。(3) 兩個 Makefile 的 `TESTS` 清單重複維護 | 
| T-32 | Low | `tb/smoke/tb_smoke.sv` | 與 UVM 環境重複的 directed 測試 (497 行)，有自己的一套 TLP 打包函式。兩份打包邏輯沒有交叉驗證，容易不同步 |
| T-33 | Low | `tb/uvm/seq/pcie_rc_seqs.sv:26-36` | `mk()` 對每一種 TLP (含 MWr、Msg、Completion) 都呼叫 `alloc_tag()`，Tag 空間消耗得比 NP 請求數快很多，加速了 T-06 的 Tag 回繞 |

---

## 7. 進階測試

### 7.1 新增 / 修改的檔案

| 檔案 | 內容 |
|---|---|
| `tb/uvm/env/pcie_adv_coverage.sv` (新) | `pcie_adv_scoreboard` (link-down flush)、`pcie_adv_link_driver` (link bounce、FC 重新初始化、TX 邊界對齊)、`pcie_adv_fc_checker` (credit 守恆)、`pcie_adv_coverage` (10 個 covergroup) |
| `tb/uvm/seq/pcie_adv_seqs.sv` (新) | `pcie_adv_rc_seq` (director 基底：RC 端 + 應用端 + directed host completer)、`pcie_adv_vseq`、11 個 director sequence |
| `tb/uvm/test/pcie_adv_tests.sv` (新) | `pcie_adv_base_test` + 11 個測試 |
| `tb/uvm/pcie_tl_uvm_pkg.sv` | 檔尾加 3 行 `` `include `` |
| `sim/Makefile`、`sim/Makefile.verilator` | `TESTS +=` 新測試 (預期失敗的另列一行) |

沒有修改任何既有的 RTL / TB 檔案。新元件都透過 `pcie_adv_base_test` 的 factory override 或額外建立的 component 掛上去，Stage 2 的測試行為不變 (以新 binary 重跑 `pcie_tl_mixed_test`、`pcie_tl_err_test`、`pcie_tl_app_ur_test` seed 1 / 2 皆通過)。

設計上的取捨：
- 每個情境是一個跑在 link sequencer 上的「director」sequence，繼承 `pcie_rc_base_seq` 的 `cfg_rd / cfg_wr / mem_rd / mem_wr`，同時握有應用端 sequencer、scoreboard、driver 的 handle。Host 回應由 director 自己從 `req_mbx` 取請求再手工組 Completion，因此能精確控制 CA / CRS / 分割 / 順序 / 不回應。
- `pcie_adv_scoreboard::flush_link_down()` 除了清空 6 個待比對佇列，還要 (1) 把被 flush 的 MWr 標成已完成，避免之後的 ordering 檢查誤報；(2) 把 BAR0 shadow 中「已預測但實際沒寫入」的 DW 還原成 target 記憶體的實際內容。第 (2) 點是第一次執行時發現的我方 bug (恢復後隨機流量的 MRd 資料比對失敗)，已修正。
- `pcie_adv_link_driver::bounce()` 預設先把 `tx_ready` 停在 TLP 邊界再拉低 `link_up` (TX clean)，純粹是為了避開 T-01；`pcie_adv_link_raw_test` 則不做這個對齊。

### 7.2 執行方式

```
cd sim
verilator ... -Mdir obj_adv -o Vtb_adv            # 指令見任務說明
./obj_adv/Vtb_adv +UVM_TESTNAME=pcie_adv_tag_test +verilator+seed+1
# VCS:  make comp && make run TEST=pcie_adv_tag_test SEED=1
```

### 7.3 結果 (Verilator 5.055，最終版 binary)

| # | 測試 | 目標 | seed 1 | seed 2 | seed 3 | 失敗分類 |
|---|---|---|---|---|---|---|
| 1 | `pcie_adv_tag_test` | 32 Tag 用盡、預留額度、BME、不該釋放 Tag 的 Completion | PASS | PASS | PASS¹ | — |
| 2 | `pcie_adv_fc_wrap_test` | 9 個 credit 計數器回繞、有限 credit、credit 守恆 (約 98k cycle) | PASS | PASS | PASS | — |
| 3 | `pcie_adv_b2b_test` | 零 idle 連續 TLP、全介面無 back-pressure、TD=1 | PASS | PASS | PASS¹ | — |
| 4 | `pcie_adv_bar_len_test` | BAR 邊界、Length=1024 雙向、零長度、4DW 低位址 | PASS | PASS | PASS¹ | — |
| 5 | `pcie_adv_cpl_status_test` | Host 回 CA / CRS / UR (+TD)、RW1C、G-01 回歸 | PASS | PASS | PASS¹ | — |
| 6 | `pcie_adv_cov_closure_test` | Cfg 全暫存器 x BE、Function≠0、Bus 變更、MPS 重設、Malformed Cfg、16 種 FBE、TC/Attr、EP、Msg、長度邊界 | PASS | PASS | PASS¹ | — |
| 7 | `pcie_adv_link_flap_test` | 流量中 link down x 4 + 完整恢復 | PASS | PASS | PASS | — |
| 8 | `pcie_adv_link_mwr_drop_test` | 應用端 MWr payload 中途 link down | **FAIL** (29) | **FAIL** (29) | **FAIL** (29)¹ | **DUT bug R-01** — 預期失敗 |
| 9 | `pcie_adv_link_fast_flap_test` | Completer 讀 target 途中 2-cycle link down | **FAIL** (8) | **FAIL** (8) | **FAIL** (8)¹ | **DUT bug R-02 (G-14)** — 預期失敗 |
| 10 | `pcie_adv_slow_app_test` | 1024-DW 讀取 + 3% `cpl_ready` | **FAIL** (441) | **FAIL** (404) | **FAIL** (265)¹ | **DUT bug R-03 (G-09)** — 預期失敗 |
| 11 | `pcie_adv_link_raw_test` | 同 #7，但允許截斷 DUT TX、target 可被 stall | **ABORT** (SVA) | **ABORT** (SVA) | **ABORT** (SVA)¹ | **既有 TB bug T-01** — 預期失敗；加 `+verilator+noassert` 後 seed 1 / 2 / 3 皆 PASS |

括號內是 `UVM_ERROR` 數。¹ seed 3 是在最後一次修改 (`flush_link_down` 的 shadow 還原，只影響 link 類測試的 scoreboard) 之前的 binary 上執行；#7、#2 與 #11 (noassert) 的三個 seed 都是最終版 binary。

#11 的證據：

```
seed 1: [2398000] %Error: pcie_tgt_if.sv:55: Assertion failed in tb_top.tgt_if.a_rd_stable:
        [SVA] target read changed while stalled
seed 2: [18362000] %Error: pcie_link_if.sv:96: Assertion failed in tb_top.link_if.a_tx_no_bubble:
        [SVA] TX bubble inside a TLP
```
`a_tx_no_bubble` 是斷言自己的 bug (`tx_in_pkt` 沒有隨 link down 清除)。`a_rd_stable` / `a_wr_stable` / `a_cpl_stable` 則需要先決定規格：若接受「link down 時 valid 可以收回」(architecture.md 9.3 目前的寫法) 就在斷言加 `disable iff (!rst_n || !link_up)`，這需要把 `link_up` 接進 `pcie_tgt_if` / `pcie_req_if`；若不接受，就是 RTL 要改成把進行中的握手完成。

### 7.4 預期失敗測試的處置

| 測試 | 修好的判定條件 |
|---|---|
| `pcie_adv_link_mwr_drop_test` | R-01 修正後應 PASS，不需改測試。若選擇「由應用端負責放棄 burst」的修法，需要把 `pcie_req_driver` 改成 link-aware，並在這個測試保留一個不放棄的變體作為負面測試 |
| `pcie_adv_link_fast_flap_test` | R-02 修正後應 PASS |
| `pcie_adv_slow_app_test` | R-03 修正後：若改成拒絕超過預算的讀取，測試要改成預期 `req_ready` 不成立或錯誤回報 |
| `pcie_adv_link_raw_test` | T-01 修正後應 PASS (不需 noassert) |

### 7.5 進階測試沒有涵蓋到的項目 (建議 Stage 4)

- G-02 Completion Timeout、G-03 Poisoned (目前只送了一筆 EP=1 的 MWr 取覆蓋率，沒有檢查)、G-08 / R-05 的餓死與死結 (需要一個能「送 header 不送 payload」的 req driver)。
- R-06 (封包內 SOP)：需要 driver 能送殘段，`pcie_tlp_item` 目前沒有這種錯誤型別。
- 模擬中途 reset、非同步 reset 釋放 (T-12、T-14)。
- 參數組合 (T-20)。
- 以 `bind` 加入 testplan CK-6 的內部斷言：`p_pkt_cnt` 不下溢、`rsv_total == Σ rsv_tag[outstanding]`、FIFO 不 overflow / underflow、`u_cpl_buf` 不滿寫。R-01 可以用 `assert property (p_hdr_empty && no_hdr_pending |-> !(wd_valid && wd_ready))` 之類的斷言直接抓到。

---

## 8. 建議的修正順序

1. **R-01** (Critical) — 改 requester；`pcie_adv_link_mwr_drop_test` 轉綠。
2. **T-01、T-02、T-05** — 把 link down 支援與 watchdog 併入正式環境 (可直接採用 `pcie_adv_link_driver` / `pcie_adv_scoreboard` 的做法)，否則 R-01、R-02、R-04 修完也無法持續回歸。
3. **R-02、R-04** — 定義 link down 時 target 介面與應用端 Completion 介面的收尾規則，一次改完 completer / rx / requester，並同步修正三個 interface 的 SVA。
4. **R-03 + G-06** — 以 MRRS 與 `CPL_BUDGET` 限制讀取長度。
5. **R-05 + G-08** — TX 仲裁重寫 (Completion 不被 Posted 擋)。
6. **T-03、T-04、T-25、T-26** — Scoreboard 補強，把 `pcie_adv_fc_checker` 併入 env。
7. **L-01、L-02、L-05、L-06、C-01、C-02** — 合成 / 整合前處理：區域變數搬出 always_ff、RX FIFO 換成 RAM、參數檢查、reset 與 `link_up` 同步器。
8. 更新 `docs/architecture.md`：G-01 標為已修；G-09、G-14 升級；4.3 節補上 link down 時每個介面的行為。

## 8. G-02 Mutation testing 結果

每個 mutant 只改 RTL 一處，跑 `pcie_adv_cto_test` seed 1、`pcie_tl_cpl_timeout_test` seed 1-3、`pcie_adv_slow_app_test` seed 1，任一測試失敗即算抓到。

| Mutant | 改動 | 結果 |
|---|---|---|
| M01 | 配 Tag 時就開始計時 (不等 MRd 送出) | 抓到 |
| M03 | Ingress snoop 把任何 Completion 都當成最後一筆 | 存活：等價。非最後一筆只會讓計時暫停到 parser 消化它為止，之後 `arr_lost` 讓 Tag 回 ACTIVE、age 保留，逾時時間只差一個掃描週期內 |
| M04 | 逾時後不隔離 | 抓到 |
| M05 | 不等 DRAIN | 抓到 (情境 8) |
| M06 | age ≥ 4 就逾時 | 抓到 |
| M07 | 忽略 Completion Timeout Disable | 抓到 |
| M08 | 隔離中的 Tag 仍算 outstanding | 抓到 |
| M09 | 交付中不擋逾時 (`scan_hold`) | 抓到 (情境 7b) |
| M10 | 進入隔離時不清 age | 抓到 |
| M11 | ARRIVED 也會逾時 | 抓到 |
| M12 | 0001b 的 L 算錯 | 抓到 |
| M13 | DRAIN 結束不釋放 RX 預留量 | 抓到 |
| M14 | Byte Count 0 不當成 4096 | 抓到 (情境 4) |
| M15 | DRAIN 快照不計正在進入的 TLP | 存活：真正的覆蓋缺口，但時間窗很窄。只有在隔離結束那一拍遲到的 Completion 剛好進入一半、且 link 很慢時才有差。測試平台看不到隔離何時結束，無法穩定打中；已在 architecture.md 9.5 列為限制 |
| M16 | 逾時不設 Device Status NFED | 抓到 |
| M17 | 沒有 `arr_lost` | 抓到 (情境 9) |
| M18 | link down 不清 Tag 狀態 | 抓到 (情境 6) |
| M19 | 沒有 ARRIVED (只靠交付停止計時) | 抓到 (情境 7a) |
| M20 | 第二筆最後 Completion 不更新快照 | 抓到 (情境 11) |
| M21 | `arr_lost` 不看 `scan_hold` | 存活：等價。不含此條件時 Cpl (無資料) 交付前 Tag 可能短暫回 ACTIVE，但 `cpl_hold` 仍擋住逾時，交付後正常釋放 |
