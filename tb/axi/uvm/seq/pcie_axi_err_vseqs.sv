// =============================================================================
// pcie_axi_err_vseqs.sv
// Virtual sequences of the error-injection tests AX-30 .. AX-49
// (docs/stage2_axi_bridge.md 12.7, 9.1, 9.2). The scoreboards check every
// transaction (they accept the error responses whose source they can see);
// the sequences add the exact checks of each test: RRESP / BRESP per beat,
// INT_STATUS bits, OB_ERR_* / IB_ERR_* records, counters (no TLP generated).
// =============================================================================

// -----------------------------------------------------------------------------
// helpers shared by the error tests
// -----------------------------------------------------------------------------
class pcie_axi_err_base_vseq extends pcie_axi_dir_base_vseq;
  `uvm_object_utils(pcie_axi_err_base_vseq)

  function new(string name = "pcie_axi_err_base_vseq");
    super.new(name);
    allow_either = 1;          // writes ending with an error leave EITHER DWs (12.8 item 2)
  endfunction

  task ob_err_unlock();
    apb_wr(pcie_axi_pkg::REG_OB_ERR_INFO, 32'h1);
  endtask

  task ib_err_unlock();
    apb_wr(pcie_axi_pkg::REG_IB_ERR_INFO, 32'h1);
  endtask

  // CNT_OB_MWR / CNT_OB_MRD now (MWr / MRd headers accepted by the TL)
  task tlp_cnt(output bit [31:0] n_mwr, output bit [31:0] n_mrd);
    cnt_rd(pcie_axi_pkg::REG_CNT_OB_MWR, n_mwr);
    cnt_rd(pcie_axi_pkg::REG_CNT_OB_MRD, n_mrd);
  endtask

  task no_tlp_since(bit [31:0] mwr0, bit [31:0] mrd0, string what);
    bit [31:0] w, r;
    tlp_cnt(w, r);
    chk(w == mwr0 && r == mrd0, "AXI_NO_TLP",
        $sformatf("%s: CNT_OB_MWR %0d -> %0d, CNT_OB_MRD %0d -> %0d (no request expected)", what, mwr0, w, mrd0, r));
  endtask

  // every beat's RDATA against the Host memory, whatever its RRESP (poisoned data is delivered)
  function void chk_rd_data_all(axi4_item it, string what);
    bit [63:0] p = pcie_of({it.addr[31:2], 2'b00});
    bit [31:0] exp, m;
    for (int k = 0; k < it.data.size(); k++) begin
      m   = pcie_axi_reg_model::bmask(it.lanes(k));
      exp = acfg.env_cfg.link_cfg.host_mem.read(p + 64'(4 * k));
      chk((it.data[k] & m) == (exp & m), "AXI_RD_HOST",
          $sformatf("%s: beat %0d RDATA %08h (RRESP %0d), Host memory %08h", what, k, it.data[k], it.resp[k], exp));
    end
  endfunction

  // beats [n_ok, err_hi] exp_err with RDATA 0 (err_hi < 0: up to the last beat),
  // every other beat OKAY with the Host data
  function void chk_rd_split(axi4_item it, int n_ok, bit [1:0] exp_err, string what, int err_hi = -1);
    int hi = (err_hi < 0) ? int'(it.beats()) - 1 : err_hi;
    chk(it.done && !it.aborted && it.resp.size() == it.beats(), "AXI_RESP",
        $sformatf("%s: %0d of %0d R beats", what, it.resp.size(), it.beats()));
    if (n_ok > 0) chk_rresp_range(it, 0, n_ok - 1, 2'b00, what);
    chk_rresp_range(it, n_ok, hi, exp_err, what);
    if (hi + 1 < int'(it.beats())) chk_rresp_range(it, hi + 1, it.beats() - 1, 2'b00, what);
    for (int k = n_ok; k <= hi && k < it.data.size(); k++)
      chk(it.data[k] == 32'h0, "AXI_RESP", $sformatf("%s: error beat %0d RDATA %08h, expected 0", what, k, it.data[k]));
    chk_rd_okay_beats(it, what);
  endfunction

  // the OKAY beats form a prefix, every later beat is SLVERR; returns the prefix length
  function int okay_prefix(axi4_item it, string what);
    int n = 0;
    while (n < it.resp.size() && it.resp[n] == 2'b00) n++;
    for (int k = n; k < it.resp.size(); k++)
      chk(it.resp[k] == 2'b10, "AXI_RESP",
          $sformatf("%s: beat %0d RRESP %0d after the first error beat %0d, expected SLVERR", what, k, it.resp[k], n));
    return n;
  endfunction

  function bit irq_now();
    return acfg.p_cfg.vif.irq === 1'b1;
  endfunction

  // wait until the bridge is in the middle of an MWr payload of at least 8 DW
  // (a header was accepted and between 1/4 and 3/4 of its DWs were handed over)
  task wait_mid_payload(output bit found, input int unsigned max_cycles = 20000);
    virtual pcie_req_if rv = acfg.env_cfg.req_cfg.vif;
    int unsigned len = 0, rem = 0;
    found = 0;
    for (int unsigned n = 0; n < max_cycles; n++) begin
      @(rv.mon_cb);
      if (rv.mon_cb.req_valid === 1'b1 && rv.mon_cb.req_ready === 1'b1 && rv.mon_cb.req_wr === 1'b1) begin
        len = rv.mon_cb.req_len;
        rem = len;
      end
      if (rv.mon_cb.wd_valid === 1'b1 && rv.mon_cb.wd_ready === 1'b1 && rem != 0) rem--;
      if (len >= 8 && rem != 0 && rem <= len - len / 4 && rem >= len / 4) begin
        found = 1;
        return;
      end
    end
  endtask
endclass : pcie_axi_err_base_vseq

// =============================================================================
// AX-30 ATU miss: DECERR, no TLP, the W beats are all taken, the read returns
// every beat, OB_WR_ATU_MISS / OB_RD_ATU_MISS and OB_ERR_* (CODE 2)
// =============================================================================
class pcie_axi_atu_miss_vseq extends pcie_axi_err_base_vseq;
  `uvm_object_utils(pcie_axi_atu_miss_vseq)

  function new(string name = "pcie_axi_atu_miss_vseq");
    super.new(name);
  endfunction

  task scenario();
    axi4_item  w, r, g;
    axi4_item  q[$];
    bit [31:0] mwr0, mrd0, v;
    bit [31:0] miss[4] = '{32'h7000_0100, 32'h8002_0000, 32'h9000_4000, 32'hB000_0FF0};
    int unsigned n_err = 0;
    cnt_clear();
    ob_err_unlock();
    tlp_cnt(mwr0, mrd0);
    // write miss: 8 beats, W with gaps
    w = mk_wr(32'h7000_0100, 8, 16'h21);
    w.w_gap_max = 6;
    axi_issue(w);
    chk_bresp(w, 2'b11, "write ATU miss");
    n_err++;
    int_expect(1 << pcie_axi_pkg::INT_OB_WR_ATU_MISS, "write ATU miss");
    ob_err_expect(pcie_axi_pkg::OB_ERR_ATU_MISS, 1, 32'h7000_0100, 16'h21, "write ATU miss");
    // read miss: 16 beats
    r = mk_rd(32'hB000_0000, 16, 16'h5);
    axi_issue(r);
    chk_rresp_all(r, 2'b11, "read ATU miss");
    n_err++;
    int_expect(1 << pcie_axi_pkg::INT_OB_RD_ATU_MISS, "read ATU miss");
    ob_err_expect(pcie_axi_pkg::OB_ERR_ATU_MISS, 0, 32'hB000_0000, 16'h5, "read ATU miss");
    no_tlp_since(mwr0, mrd0, "ATU miss");
    // long misses (256 beats, W_LONG_FIRST) and misses at window edges, mixed with
    // good traffic issued at the same time
    foreach (miss[i]) begin
      g = mk_wr(miss[i] & 32'hFFFF_F000, (i == 0) ? 256 : $urandom_range(1, 32), 16'(i));
      if (i == 0) g.aw_w_mode = W_LONG_FIRST;
      q.push_back(g);
      q.push_back(mk_rd(miss[i] & 32'hFFFF_F000, (i == 0) ? 256 : $urandom_range(1, 32), 16'(8 + i)));
      q.push_back(mk_wr(32'h8000_1000 + 32'(i) * 32'h100, 16, 16'(4 + i)));
      q.push_back(mk_rd(32'h8000_1000 + 32'(i) * 32'h100, 16, 16'(12 + i)));
    end
    issue_all(q);
    foreach (q[i]) begin
      if (i % 4 == 0) begin chk_bresp(q[i], 2'b11, "write ATU miss (mixed)"); n_err++; end
      if (i % 4 == 1) begin chk_rresp_all(q[i], 2'b11, "read ATU miss (mixed)"); n_err++; end
      if (i % 4 == 2) chk_bresp(q[i], 2'b00, "write in window 0 (mixed)");
      if (i % 4 == 3) chk_rresp_all(q[i], 2'b00, "read in window 0 (mixed)");
    end
    settle();
    cnt_chk(pcie_axi_pkg::REG_CNT_ERR, n_err, "CNT_ERR");
    cnt_chk(pcie_axi_pkg::REG_CNT_OB_WR_BURST, 9, "CNT_OB_WR_BURST");
    cnt_chk(pcie_axi_pkg::REG_CNT_OB_RD_BURST, 9, "CNT_OB_RD_BURST");
    apb_rd(pcie_axi_pkg::REG_OB_ERR_INFO, v);
    chk(v[0], "AXI_ERR_REC", "OB_ERR_INFO.VALID not set by the mixed ATU misses");
    ob_err_unlock();
  endtask
endclass : pcie_axi_atu_miss_vseq

// =============================================================================
// AX-31 unsupported bursts: FIXED, WRAP, multi-beat narrow and OB_EN = 0 ->
// SLVERR, OB_UNSUP, OB_ERR CODE 1, no TLP; AxLOCK = 1 is executed normally (OKAY)
// =============================================================================
class pcie_axi_unsup_vseq extends pcie_axi_err_base_vseq;
  `uvm_object_utils(pcie_axi_unsup_vseq)

  function new(string name = "pcie_axi_unsup_vseq");
    super.new(name);
  endfunction

  task one(axi4_dir_e dir, bit [31:0] addr, int unsigned beats, bit [2:0] size, bit [1:0] burst, bit [15:0] id,
           string what);
    axi4_item  it = axi4_base_seq::mk(dir, id, addr, beats - 1, size, burst);
    bit [31:0] mwr0, mrd0;
    bit [31:0] nb = 32'd1 << size;
    if (dir == AXI_WRITE && size < 3'd2)       // narrow: the lanes of each beat's own address
      foreach (it.strb[k]) it.strb[k] = axi4_item::first_lanes(addr + 32'(k) * nb, size);
    tlp_cnt(mwr0, mrd0);
    ob_err_unlock();
    axi_issue(it);
    if (dir == AXI_WRITE) chk_bresp(it, 2'b10, what);
    else                  chk_rresp_all(it, 2'b10, what);
    int_expect(1 << pcie_axi_pkg::INT_OB_UNSUP, what);
    ob_err_expect(pcie_axi_pkg::OB_ERR_UNSUP, dir == AXI_WRITE, addr, id, what);
    no_tlp_since(mwr0, mrd0, what);
  endtask

  task scenario();
    axi4_item w, r;
    one(AXI_WRITE, 32'h8000_0300, 4, 3'd2, 2'b00, 16'h11, "FIXED write");
    one(AXI_READ,  32'h8000_0300, 4, 3'd2, 2'b00, 16'h12, "FIXED read");
    one(AXI_WRITE, 32'h8000_0340, 4, 3'd2, 2'b10, 16'h13, "WRAP write");
    one(AXI_READ,  32'h8000_0388, 4, 3'd2, 2'b10, 16'h14, "WRAP read");
    one(AXI_WRITE, 32'h8000_0400, 8, 3'd1, 2'b01, 16'h15, "multi-beat narrow (size 1) write");
    one(AXI_READ,  32'h8000_0401, 4, 3'd0, 2'b01, 16'h16, "multi-beat narrow (size 0) read");
    one(AXI_WRITE, 32'h8000_0500, 1, 3'd2, 2'b00, 16'h17, "single-beat FIXED write");
    // unsupported AND outside every ATU window: 5.2 checks item 1-4 before the
    // ATU lookup (item 5), so SLVERR / OB_UNSUP, not DECERR (highest IDs too)
    one(AXI_WRITE, 32'h7000_0300, 4, 3'd2, 2'b00, 16'hFF, "FIXED write outside every window");
    one(AXI_READ,  32'h7000_0340, 4, 3'd2, 2'b10, 16'hFE, "WRAP read outside every window");
    // exclusive access: executed as a normal access, OKAY (never EXOKAY)
    w = mk_wr(32'h8000_0600, 4, 16'h18);
    w.lock = 1'b1;
    axi_issue(w);
    chk_bresp(w, 2'b00, "AxLOCK = 1 write");
    r = mk_rd(32'h8000_0600, 4, 16'h19);
    r.lock = 1'b1;
    axi_issue(r);
    chk_rresp_all(r, 2'b00, "AxLOCK = 1 read");
    settle();
    check_wr_in_host(w);
    check_rd_vs_host(r);
    // OB_EN = 0
    set_ctrl(0, 1);
    one(AXI_WRITE, 32'h8000_0700, 16, 3'd2, 2'b01, 16'h1A, "write with OB_EN = 0");
    one(AXI_READ,  32'h8000_0700, 16, 3'd2, 2'b01, 16'h1B, "read with OB_EN = 0");
    set_ctrl(1, 1);
    w = mk_wr(32'h8000_0700, 16, 16'h1C);
    axi_issue(w);
    chk_bresp(w, 2'b00, "write after OB_EN = 1");
    settle();
    check_wr_in_host(w);
  endtask
endclass : pcie_axi_unsup_vseq

// =============================================================================
// AX-32 illegal INCR bursts across a 4KB boundary -> SLVERR, no TLP. The
// master legality checks are switched off at run time (axi4_if.master_chk_en,
// cfg.chk_master) instead of a separate AXI_ALLOW_ILLEGAL build (appendix C)
// =============================================================================
class pcie_axi_4k_cross_vseq extends pcie_axi_err_base_vseq;
  `uvm_object_utils(pcie_axi_4k_cross_vseq)

  function new(string name = "pcie_axi_4k_cross_vseq");
    super.new(name);
  endfunction

  task scenario();
    axi4_item    it;
    bit [31:0]   mwr0, mrd0;
    bit [31:0]   a[4]  = '{32'h8000_0FF0, 32'h8000_1FFC, 32'h8001_0E00, 32'hA000_2F00};
    int unsigned n[4]  = '{8, 2, 256, 65};
    acfg.s_cfg.vif.master_chk_en = 1'b0;
    acfg.s_cfg.chk_master        = 0;
    foreach (a[i]) begin
      for (int d = 0; d < 2; d++) begin
        tlp_cnt(mwr0, mrd0);
        ob_err_unlock();
        it = (d == 0) ? mk_wr(a[i], n[i], 16'(i)) : mk_rd(a[i], n[i], 16'(i + 4));
        axi_issue(it);
        if (d == 0) chk_bresp(it, 2'b10, "4KB crossing write");
        else        chk_rresp_all(it, 2'b10, "4KB crossing read");
        int_expect(1 << pcie_axi_pkg::INT_OB_UNSUP, "4KB crossing");
        ob_err_expect(pcie_axi_pkg::OB_ERR_UNSUP, d == 0, a[i], 16'((d == 0) ? i : i + 4), "4KB crossing");
        no_tlp_since(mwr0, mrd0, "4KB crossing");
      end
    end
    // the legal neighbours still work
    it = mk_wr(32'h8000_0FF0, 4, 16'h9);
    axi_issue(it);
    chk_bresp(it, 2'b00, "write ending at the 4KB boundary");
    acfg.s_cfg.vif.master_chk_en = 1'b1;
    acfg.s_cfg.chk_master        = 1;
    settle();
    check_wr_in_host(it);
  endtask
endclass : pcie_axi_4k_cross_vseq

// =============================================================================
// AX-33 Bus Master Enable = 0: writes and reads SLVERR (OB_WR / OB_RD_NOT_READY,
// CODE 3) without hanging; BME cleared and set again while traffic runs; normal
// operation afterwards
// =============================================================================
class pcie_axi_bme_vseq extends pcie_axi_err_base_vseq;
  `uvm_object_utils(pcie_axi_bme_vseq)

  function new(string name = "pcie_axi_bme_vseq");
    super.new(name);
  endfunction

  task scenario();
    axi4_item    w, r;
    axi4_item    q[$];
    bit [31:0]   v;
    bit          done_tr;
    p_sequencer.ob_sb.allow_rd_err = 1;
    set_bme(0);
    clocks(8);
    apb_rd(pcie_axi_pkg::REG_STATUS, v);
    chk(!v[2], "AXI_BME", $sformatf("STATUS = %08h: BUS_MASTER_EN still 1", v));
    ob_err_unlock();
    w = mk_wr(32'h8000_2000, 80, 16'h31);
    axi_issue(w);
    chk_bresp(w, 2'b10, "write with BME = 0");
    int_expect(1 << pcie_axi_pkg::INT_OB_WR_NOT_READY, "write with BME = 0");
    ob_err_expect(pcie_axi_pkg::OB_ERR_NOT_READY, 1, 32'h8000_2000, 16'h31, "write with BME = 0");
    r = mk_rd(32'h8000_2000, 100, 16'h32);
    axi_issue(r);
    chk_rresp_all(r, 2'b10, "read with BME = 0");
    int_expect(1 << pcie_axi_pkg::INT_OB_RD_NOT_READY, "read with BME = 0");
    ob_err_expect(pcie_axi_pkg::OB_ERR_NOT_READY, 0, 32'h8000_2000, 16'h32, "read with BME = 0");
    // zero-strobe write: no segment, OKAY even with BME = 0 (no MWr to send)
    w = mk_wr(32'h8000_2400, 4, 16'h33);
    foreach (w.strb[k]) w.strb[k] = 4'h0;
    axi_issue(w);
    chk_bresp(w, 2'b00, "all-zero WSTRB write with BME = 0");
    set_bme(1);
    // BME cleared and restored while traffic runs (the scoreboard accepts OKAY or
    // SLVERR for the bursts that saw BME = 0)
    for (int i = 0; i < 30; i++) begin
      q.push_back(mk_wr(32'h8000_3000 + 32'(i % 8) * 32'h200, $urandom_range(1, 128), 16'(i % 6)));
      q.push_back(mk_rd(32'h8000_3000 + 32'(i % 8) * 32'h200, $urandom_range(1, 128), 16'(i % 6)));
    end
    fork
      issue_all(q);
      begin
        for (int k = 0; k < 3; k++) begin
          clocks($urandom_range(50, 600));
          set_bme(0);
          clocks($urandom_range(20, 300));
          set_bme(1);
        end
      end
    join
    foreach (q[i]) chk(q[i].done, "AXI_BME", "burst not completed after the BME toggling");
    // normal again
    w = mk_wr(32'h8000_6000, 64, 16'h3);
    r = mk_rd(32'h8000_6000, 64, 16'h4);
    axi_issue(w);
    axi_issue(r);
    chk_bresp(w, 2'b00, "write after BME = 1");
    chk_rresp_all(r, 2'b00, "read after BME = 1");
    settle();
    check_wr_in_host(w);
    check_rd_vs_host(r);
  endtask
endclass : pcie_axi_bme_vseq

// =============================================================================
// AX-34 UR completions: a read inside the Host UR window -> DECERR; a burst of
// three segments (CTRL.MRRS = 128B) with only the middle one in the window:
// RRESP changes at the segment boundaries; OB_RD_UR, OB_ERR CODE 4 with the
// AXI address of the segment
// =============================================================================
class pcie_axi_rd_ur_vseq extends pcie_axi_err_base_vseq;
  `uvm_object_utils(pcie_axi_rd_ur_vseq)

  function new(string name = "pcie_axi_rd_ur_vseq");
    super.new(name);
  endfunction

  task scenario();
    axi4_item  r;
    bit [63:0] ub = acfg.env_cfg.link_cfg.ur_base;
    bit [63:0] ul = acfg.env_cfg.link_cfg.ur_limit;
    acfg.env_cfg.link_cfg.ur_base  = 64'h1000_4080;
    acfg.env_cfg.link_cfg.ur_limit = 64'h1000_40FF;
    set_mrrs(3'd0);
    // the whole read in the window
    ob_err_unlock();
    axi_read(r, 32'h8000_4080, 32, 16'h41);
    chk_rresp_all(r, 2'b11, "read in the UR window");
    int_expect(1 << pcie_axi_pkg::INT_OB_RD_UR, "UR completion");
    ob_err_expect(pcie_axi_pkg::OB_ERR_UR, 0, 32'h8000_4080, 16'h41, "UR completion");
    // segments 0 / 2 OKAY, segment 1 UR
    host_fill(64'h1000_4000, 96, 32'h0A0B_0000);
    axi_read(r, 32'h8000_4000, 96, 16'h42);
    chk_rd_split(r, 32, 2'b11, "3 segments, middle one UR", 63);
    ob_err_expect(pcie_axi_pkg::OB_ERR_UR, 0, 32'h8000_4080, 16'h42, "UR in the middle segment");
    // single-beat narrow read in the window
    axi_read(r, 32'h8000_40A1, 1, 16'h43, 3'd0);
    chk_rresp_all(r, 2'b11, "narrow read in the UR window");
    // 512B segments: the second one starts in the window
    set_mrrs(3'd2);
    acfg.env_cfg.link_cfg.ur_base  = 64'h1000_4200;
    acfg.env_cfg.link_cfg.ur_limit = 64'h1000_43FF;
    host_fill(64'h1000_4000, 256, 32'h0C0D_0000);
    axi_read(r, 32'h8000_4000, 256, 16'h44);
    chk_rd_split(r, 128, 2'b11, "2 segments of 512B, second UR");
    settle();
    ob_err_unlock();
    acfg.env_cfg.link_cfg.ur_base  = ub;
    acfg.env_cfg.link_cfg.ur_limit = ul;
    set_mrrs(acfg.mrrs_init);
  endtask
endclass : pcie_axi_rd_ur_vseq

// =============================================================================
// AX-35 CA / CRS / reserved completion status (pcie_axi_host_seq status
// windows): CA -> SLVERR + OB_RD_CA (CODE 5), CRS -> SLVERR + OB_RD_CPL_ERR
// (CODE 9), reserved 011 / 101 / 110 / 111 -> DECERR + OB_RD_UR (CODE 4)
// =============================================================================
class pcie_axi_rd_ca_crs_vseq extends pcie_axi_err_base_vseq;
  `uvm_object_utils(pcie_axi_rd_ca_crs_vseq)

  function new(string name = "pcie_axi_rd_ca_crs_vseq");
    super.new(name);
    host_kind = 1;
  endfunction

  task one(bit [2:0] sts, int unsigned k);
    axi4_item  r;
    bit [31:0] a    = 32'h8000_5000 + 32'(k) * 32'h200;     // window k: PCIe 0x1000_5000 + 0x200 k
    bit [1:0]  resp = (sts == PCIE_CPL_CA || sts == PCIE_CPL_CRS) ? 2'b10 : 2'b11;
    bit [3:0]  code = (sts == PCIE_CPL_CA) ? pcie_axi_pkg::OB_ERR_CA :
                      (sts == PCIE_CPL_CRS) ? pcie_axi_pkg::OB_ERR_CPL_ERR : pcie_axi_pkg::OB_ERR_UR;
    int        ib   = (sts == PCIE_CPL_CA) ? pcie_axi_pkg::INT_OB_RD_CA :
                      (sts == PCIE_CPL_CRS) ? pcie_axi_pkg::INT_OB_RD_CPL_ERR : pcie_axi_pkg::INT_OB_RD_UR;
    string     what = $sformatf("completion status %03b", sts);
    ahost.add_status_window(64'h1000_5000 + 64'(k) * 64'h200 + 64'h80, 64'h1000_5000 + 64'(k) * 64'h200 + 64'hFF, sts);
    ob_err_unlock();
    // one segment, entirely in the window
    axi_read(r, a + 32'h80, 16, 16'(k));
    chk_rresp_all(r, resp, what);
    int_expect(1 << ib, what);
    ob_err_expect(code, 0, a + 32'h80, 16'(k), what);
    // 3 segments of 128B, the middle one in the window
    host_fill(pcie_of(a), 96, 32'h5500_0000 + 32'(k));
    axi_read(r, a, 96, 16'(8 + k));
    chk_rd_split(r, 32, resp, {what, " (middle segment)"}, 63);
    ob_err_unlock();
  endtask

  task scenario();
    bit [2:0] st[6] = '{PCIE_CPL_CA, PCIE_CPL_CRS, 3'b011, 3'b101, 3'b110, 3'b111};
    p_sequencer.ob_sb.allow_rd_err    = 1;
    p_sequencer.ob_sb.allow_rd_decerr = 1;
    set_mrrs(3'd0);
    foreach (st[i]) one(st[i], i);
    settle();
    ahost.clear_status_windows();
    set_mrrs(acfg.mrrs_init);
  endtask
endclass : pcie_axi_rd_ca_crs_vseq

// =============================================================================
// AX-36 poisoned completions: directed (a read completed in three CplD, only
// the middle one poisoned: exactly its DWs are SLVERR, with their data), then
// random poisoning (ep_pct) of split completions
// =============================================================================
class pcie_axi_rd_poison_vseq extends pcie_axi_err_base_vseq;
  `uvm_object_utils(pcie_axi_rd_poison_vseq)

  function new(string name = "pcie_axi_rd_poison_vseq");
    super.new(name);
    host_kind = 2;
  endfunction

  task scenario();
    axi4_item     r;
    axi4_item     q[$];
    pcie_tlp_item m;
    int unsigned  n_bad = 0;
    p_sequencer.ob_sb.allow_rd_err = 1;
    // ---- directed (manual Host) ----
    host_fill(64'h1000_6000, 48, 32'h7700_0000);
    ob_err_unlock();
    axi_read(r, 32'h8000_6000, 48, 16'h61, 3'd2, 0);
    ahost.get_mrd(m);
    if (m != null) ahost.cpl_chunks(m, '{16, 16, 16}, 0, 1);
    wait_done(r);
    chk(r.resp.size() == 48, "AXI_POISON", $sformatf("%0d R beats", r.resp.size()));
    if (r.resp.size() == 48) begin
      chk_rresp_range(r, 0, 15, 2'b00, "before the poisoned CplD");
      chk_rresp_range(r, 16, 31, 2'b10, "poisoned CplD");
      chk_rresp_range(r, 32, 47, 2'b00, "after the poisoned CplD");
    end
    chk_rd_data_all(r, "poisoned data delivered");
    int_expect((1 << pcie_axi_pkg::INT_OB_RD_POISON) | (1 << pcie_axi_pkg::INT_TL_POISONED), "poisoned CplD");
    ob_err_expect(pcie_axi_pkg::OB_ERR_POISON, 0, 32'h8000_6000, 16'h61, "poisoned CplD");
    // the first CplD poisoned, single beat
    axi_read(r, 32'h8000_6100, 1, 16'h62, 3'd2, 0);
    ahost.get_mrd(m);
    if (m != null) ahost.cpl_chunks(m, '{1}, 0, 0);
    wait_done(r);
    chk_rresp_all(r, 2'b10, "single poisoned DW", 0);
    chk_rd_data_all(r, "single poisoned DW");
    // ---- random (automatic Host, ep_pct) ----
    ahost.manual = 0;
    ahost.ep_pct = 25;
    acfg.env_cfg.link_cfg.split_pct = 80;
    for (int i = 0; i < 30; i++)
      q.push_back(mk_rd(32'h8000_8000 + 32'(i) * 32'h200, $urandom_range(1, 128), 16'(i % 5)));
    issue_all(q);
    foreach (q[i]) begin
      chk_rd_data_all(q[i], "random poisoning");
      foreach (q[i].resp[k]) begin
        chk(q[i].resp[k] inside {2'b00, 2'b10}, "AXI_POISON", $sformatf("RRESP %0d with poisoned completions", q[i].resp[k]));
        if (q[i].resp[k] != 2'b00) n_bad++;
      end
    end
    `uvm_info("AXI_POISON", $sformatf("random part: %0d poisoned CplD, %0d SLVERR beats", ahost.n_poison, n_bad), UVM_LOW)
    chk(n_bad > 0, "AXI_POISON", "no SLVERR beat in the random part");
    ahost.ep_pct = 0;
    acfg.env_cfg.link_cfg.split_pct = 50;
    settle();
    ob_err_unlock();
  endtask
endclass : pcie_axi_rd_poison_vseq

// =============================================================================
// AX-37 Completion Timeout (Device Control 2 range 0001: 64 "us")
//   drop    : no completion -> every beat SLVERR, OB_RD_CTO + TL_CPL_TIMEOUT, CODE 7
//   partial : the last completion withheld -> OKAY prefix, then SLVERR
//   late    : the completion after the timeout, inside the quarantine: dropped
//             by the TL as Unexpected (TL_UNEXP_CPL), later reads unaffected
//   reads queued behind a timed-out one continue after the timeout
// =============================================================================
class pcie_axi_rd_cto_vseq extends pcie_axi_err_base_vseq;
  `uvm_object_utils(pcie_axi_rd_cto_vseq)

  function new(string name = "pcie_axi_rd_cto_vseq");
    super.new(name);
    host_kind = 1;
  endfunction

  task scenario();
    axi4_item    r, r2, r3;
    int unsigned n0, lim, np;
    p_sequencer.ob_sb.allow_rd_err = 1;
    set_cto_range(4'b0001);
    lim = cto_cycles();
    `uvm_info("AXI_CTO", $sformatf("completion timeout limit %0d cycles", lim), UVM_LOW)
    // ---- drop, with two reads queued behind it ----
    ob_err_unlock();
    ahost.drop_next = 1;
    n0 = ahost.n_dropped;
    axi_read(r, 32'h8000_7000, 16, 16'h71, 3'd2, 0);
    while (ahost.n_dropped == n0) clocks(1);
    // 10.1 STATUS.OB_IDLE = 0 while the dropped read waits for its completion
    begin
      bit [31:0] st;
      apb_rd(pcie_axi_pkg::REG_STATUS, st);
      chk(!st[8], "AXI_CTO", $sformatf("STATUS = %08h: OB_IDLE = 1 with a read outstanding", st));
    end
    axi_read(r2, 32'h8000_7100, 32, 16'h72, 3'd2, 0);
    axi_read(r3, 32'h8000_7200, 8, 16'h71, 3'd2, 0);
    wait_done(r);
    wait_done(r2);
    wait_done(r3);
    chk_rresp_all(r, 2'b10, "dropped read");
    chk_rresp_all(r2, 2'b00, "read queued behind a timed-out read");
    chk_rresp_all(r3, 2'b00, "same-ID read queued behind a timed-out read");
    int_expect((1 << pcie_axi_pkg::INT_OB_RD_CTO) | (1 << pcie_axi_pkg::INT_TL_CPL_TIMEOUT), "completion timeout");
    ob_err_expect(pcie_axi_pkg::OB_ERR_CTO, 0, 32'h8000_7000, 16'h71, "completion timeout");
    // ---- partial: split at the RCB, the last completion withheld ----
    acfg.env_cfg.link_cfg.split_pct = 100;
    for (int i = 0; i < 3; i++) begin
      ahost.partial_next = 1;
      axi_read(r, 32'h8000_7400 + 32'(i) * 32'h400, 128, 16'(i));
      np = okay_prefix(r, "partial completion");
      chk(np < 128, "AXI_CTO", "partial completion: no SLVERR beat");
      chk_rd_okay_beats(r, "partial completion");
      `uvm_info("AXI_CTO", $sformatf("partial completion: %0d OKAY beats, %0d SLVERR", np, 128 - np), UVM_LOW)
    end
    acfg.env_cfg.link_cfg.split_pct = 50;
    // ---- late: the completion arrives after the timeout, inside the quarantine ----
    int_clear_all();
    ahost.late_cycles = lim + lim / 2;
    ahost.late_next   = 1;
    axi_read(r, 32'h8000_7800, 16, 16'h73);
    chk_rresp_all(r, 2'b10, "late completion (timed out)");
    clocks(lim);                        // the late completion has arrived
    int_expect(1 << pcie_axi_pkg::INT_TL_UNEXP_CPL, "completion inside the quarantine");
    axi_read(r, 32'h8000_7800, 16, 16'h73);
    chk_rresp_all(r, 2'b00, "read after the late completion");
    check_rd_vs_host(r);
    settle();
    ob_err_unlock();
    set_cto_range(4'b0000);
  endtask
endclass : pcie_axi_rd_cto_vseq

// =============================================================================
// AX-38 link down / up during writes, in each state of 9.2:
//   0 W still being received        1 segments waiting for the header handshake
//   2 payload half transferred      3 right after the B (MWr possibly still in the TL)
// every write completes with a B; after the link is up again a new write is
// mapped correctly (scoreboards: header / payload of every MWr)
// =============================================================================
class pcie_axi_link_down_wr_vseq extends pcie_axi_err_base_vseq;
  `uvm_object_utils(pcie_axi_link_down_wr_vseq)

  function new(string name = "pcie_axi_link_down_wr_vseq");
    super.new(name);
    host_kind = 1;
  endfunction

  task scenario();
    axi4_item    q[$];
    axi4_item    w, r;
    bit          found;
    int unsigned n_slverr = 0;
    pcie_adv_link_driver d = pcie_adv_link_driver::inst;
    for (int it = 0; it < 24; it++) begin
      int st = it % 4;
      bit [31:0] base = 32'hA010_0000 + 32'(it) * 32'h4000;
      q.delete();
      case (st)
        0: begin                                     // W still arriving
          w = mk_wr(base, 200, 16'(it % 8));
          w.w_gap_max = 4;
          w.aw_w_mode = AW_FIRST;
          q.push_back(w);
          axi_issue(w, 0);
          clocks($urandom_range(20, 150));
          link_bounce($urandom_range(2, 80));
        end
        1: begin                                     // segments waiting in the bridge
          d.hold_tx(1);
          for (int k = 0; k < 3; k++) begin
            w = mk_wr(base + 32'(k) * 32'h1000, $urandom_range(64, 256), 16'(k));
            q.push_back(w);
            axi_issue(w, 0);
          end
          clocks($urandom_range(100, 400));
          link_bounce($urandom_range(2, 80));
        end
        2: begin                                     // payload half transferred
          d.hold_tx(1);
          w = mk_wr(base, 256, 16'h2);
          q.push_back(w);
          axi_issue(w, 0);
          wait_mid_payload(found);
          chk(found, "AXI_LD_WR", "no MWr payload in progress found");
          link_bounce($urandom_range(2, 40));
        end
        default: begin                               // after the B
          w = mk_wr(base, $urandom_range(1, 256), 16'h3);
          q.push_back(w);
          axi_issue(w);
          clocks($urandom_range(0, 6));
          link_bounce($urandom_range(2, 80));
        end
      endcase
      foreach (q[i]) wait_done(q[i]);
      foreach (q[i]) begin
        chk(q[i].done && q[i].resp.size() == 1 && q[i].resp[0] inside {2'b00, 2'b10}, "AXI_LD_WR",
            {"write without a proper B after a link down: ", q[i].convert2string()});
        if (q[i].resp.size() == 1 && q[i].resp[0] == 2'b10) n_slverr++;
      end
      // a new write after the link is up again lands correctly
      w = mk_wr(base + 32'h3000, $urandom_range(1, 128), 16'h5);
      axi_issue(w);
      chk_bresp(w, 2'b00, "write after the link came back");
      r = mk_rd(base + 32'h3000, w.beats(), 16'h6);
      axi_issue(r);
      chk(r.data.size() == w.beats() && r.is_okay(), "AXI_LD_WR", "read after the link came back");
      foreach (w.data[k]) if (k < r.data.size())
        chk(r.data[k] == w.data[k], "AXI_LD_WR", $sformatf("beat %0d read back %08h, written %08h", k, r.data[k], w.data[k]));
    end
    `uvm_info("AXI_LD_WR", $sformatf("24 link downs during writes: %0d writes ended with SLVERR", n_slverr), UVM_LOW)
    chk(n_slverr > 0, "AXI_LD_WR", "no write ended with SLVERR");
    settle();
  endtask
endclass : pcie_axi_link_down_wr_vseq

// =============================================================================
// AX-39 link down / up during reads: every AR returns all its beats (segments
// not completed: SLVERR, OB_RD_LINK_ABORT). Directed: an MRd sent before the
// link went down is completed by the Host after it is up again -> dropped by
// the TL as Unexpected (the tag table was cleared)
// =============================================================================
class pcie_axi_link_down_rd_vseq extends pcie_axi_err_base_vseq;
  `uvm_object_utils(pcie_axi_link_down_rd_vseq)

  function new(string name = "pcie_axi_link_down_rd_vseq");
    super.new(name);
    host_kind = 1;
  endfunction

  task scenario();
    axi4_item     q[$];
    axi4_item     r;
    pcie_tlp_item m;
    int unsigned  n_err_beats = 0;
    acfg.env_cfg.link_cfg.cpl_delay_min = 20;
    acfg.env_cfg.link_cfg.cpl_delay_max = 200;
    set_mrrs(3'd0);
    for (int it = 0; it < 16; it++) begin
      q.delete();
      for (int k = 0; k < 4; k++) q.push_back(mk_rd(32'h8000_8000 + 32'(it * 4 + k) * 32'h200, $urandom_range(1, 128), 16'(k)));
      foreach (q[i]) axi_issue(q[i], 0);
      clocks($urandom_range(0, 400));
      link_bounce($urandom_range(2, 100));
      foreach (q[i]) wait_done(q[i]);
      foreach (q[i]) begin
        chk(q[i].resp.size() == q[i].beats() && q[i].data.size() == q[i].beats(), "AXI_LD_RD",
            {"read without all its beats: ", q[i].convert2string()});
        foreach (q[i].resp[k]) if (q[i].resp[k] != 2'b00) n_err_beats++;
      end
    end
    `uvm_info("AXI_LD_RD", $sformatf("16 link downs during reads: %0d SLVERR beats", n_err_beats), UVM_LOW)
    chk(n_err_beats > 0, "AXI_LD_RD", "no read beat terminated by a link down");
    // ---- stale completion after the link is up again ----
    settle();
    ob_err_unlock();
    ahost.manual = 1;
    axi_read(r, 32'h8000_F000, 16, 16'h9, 3'd2, 0);
    ahost.get_mrd(m);
    link_bounce(20);
    wait_done(r);
    chk_rresp_all(r, 2'b10, "read aborted by a link down");
    int_expect(1 << pcie_axi_pkg::INT_OB_RD_LINK_ABORT, "read aborted by a link down");
    ob_err_expect(pcie_axi_pkg::OB_ERR_LINK_ABORT, 0, 32'h8000_F000, 16'h9, "read aborted by a link down");
    settle();
    if (m != null) ahost.cpl_chunks(m, '{16});
    clocks(100);
    int_expect(1 << pcie_axi_pkg::INT_TL_UNEXP_CPL, "completion of a read sent before the link down");
    ahost.manual = 0;
    axi_read(r, 32'h8000_F000, 16, 16'hA);
    chk_rresp_all(r, 2'b00, "read after the stale completion");
    check_rd_vs_host(r);
    acfg.env_cfg.link_cfg.cpl_delay_min = 2;
    acfg.env_cfg.link_cfg.cpl_delay_max = 40;
    set_mrrs(acfg.mrrs_init);
  endtask
endclass : pcie_axi_link_down_rd_vseq

// =============================================================================
// AX-40 new writes / reads while the link is down: SLVERR at once (no hang),
// OB_WR / OB_RD_NOT_READY, CODE 3
// =============================================================================
class pcie_axi_link_down_idle_vseq extends pcie_axi_err_base_vseq;
  `uvm_object_utils(pcie_axi_link_down_idle_vseq)

  function new(string name = "pcie_axi_link_down_idle_vseq");
    super.new(name);
    host_kind = 1;
  endfunction

  task scenario();
    axi4_item  w, r;
    bit [31:0] v;
    link_bounce(4000, 1, 0);
    while (link_is_up()) clocks(1);
    clocks(4);
    apb_rd(pcie_axi_pkg::REG_STATUS, v);
    chk(!v[0], "AXI_LD_IDLE", $sformatf("STATUS = %08h: LINK_UP still 1", v));
    ob_err_unlock();
    w = mk_wr(32'h8000_9000, 64, 16'h1);
    axi_issue(w);
    chk_bresp(w, 2'b10, "write while the link is down");
    ob_err_expect(pcie_axi_pkg::OB_ERR_NOT_READY, 1, 32'h8000_9000, 16'h1, "write while the link is down");
    r = mk_rd(32'h8000_9000, 200, 16'h2);
    axi_issue(r);
    chk_rresp_all(r, 2'b10, "read while the link is down");
    ob_err_expect(pcie_axi_pkg::OB_ERR_NOT_READY, 0, 32'h8000_9000, 16'h2, "read while the link is down");
    chk(!link_is_up(), "AXI_LD_IDLE", "the link came up before the error responses (link-down period too short)");
    int_expect((1 << pcie_axi_pkg::INT_OB_WR_NOT_READY) | (1 << pcie_axi_pkg::INT_OB_RD_NOT_READY) |
               (1 << pcie_axi_pkg::INT_LINK_DOWN), "accesses while the link is down");
    while (!link_is_up()) clocks(1);
    clocks(8);
    w = mk_wr(32'h8000_9000, 64, 16'h4);
    axi_issue(w);
    chk_bresp(w, 2'b00, "write after the link came up");
    r = mk_rd(32'h8000_9000, 64, 16'h5);
    axi_issue(r);
    settle();
    check_wr_in_host(w);
    check_rd_vs_host(r);
    ob_err_unlock();
  endtask
endclass : pcie_axi_link_down_idle_vseq

// =============================================================================
// AX-41 wrong completion lengths (manual Host): the bridge never delivers
// misplaced data with OKAY (TL G-10 does not check them; the TL scoreboard's
// length check is demoted for these reads, 12.2 (b))
//   a too little data (Byte Count says last)     -> all beats SLVERR
//   b too much data                              -> data OK, extra dropped
//   c middle completion lost, last one arrives   -> beats after the first CplD SLVERR
//   d wrong Byte Count                           -> SLVERR
//   e wrong Lower Address                        -> SLVERR
// OB_RD_CPL_ERR, CODE 9
// =============================================================================
class pcie_axi_cpl_len_vseq extends pcie_axi_err_base_vseq;
  `uvm_object_utils(pcie_axi_cpl_len_vseq)

  function new(string name = "pcie_axi_cpl_len_vseq");
    super.new(name);
    host_kind = 2;
  endfunction

  task rd(output axi4_item r, output pcie_tlp_item m, input bit [31:0] a, int unsigned beats, bit [15:0] id);
    host_fill(pcie_of(a), beats + 16, 32'h4100_0000 ^ a);
    axi_read(r, a, beats, id, 3'd2, 0);
    ahost.get_mrd(m);
  endtask

  task scenario();
    axi4_item     r;
    pcie_tlp_item m;
    p_sequencer.ob_sb.allow_rd_err = 1;
    p_sequencer.tl_sb.demote_cpl_len(1);
    // a: 8 DW of 16, Byte Count 32 (says last)
    ob_err_unlock();
    rd(r, m, 32'h8000_A000, 16, 16'h1);
    if (m != null) ahost.cpl_raw(m, PCIE_CPL_SC, 8, 32, m.addr[6:0], m.addr);
    wait_done(r);
    chk_rresp_all(r, 2'b10, "too little data");
    int_expect(1 << pcie_axi_pkg::INT_OB_RD_CPL_ERR, "too little data");
    ob_err_expect(pcie_axi_pkg::OB_ERR_CPL_ERR, 0, 32'h8000_A000, 16'h1, "too little data");
    // b: 12 DW for an 8-DW read, Byte Count 32
    int_clear_all();
    rd(r, m, 32'h8000_A100, 8, 16'h2);
    if (m != null) ahost.cpl_raw(m, PCIE_CPL_SC, 12, 32, m.addr[6:0], m.addr);
    wait_done(r);
    chk_rresp_all(r, 2'b00, "too much data");
    check_rd_vs_host(r);
    int_expect(1 << pcie_axi_pkg::INT_OB_RD_CPL_ERR, "too much data");
    // c: 48 DW in 3 CplD, the middle one lost
    rd(r, m, 32'h8000_A200, 48, 16'h3);
    if (m != null) begin
      ahost.cpl_raw(m, PCIE_CPL_SC, 16, 192, m.addr[6:0], m.addr);
      ahost.cpl_raw(m, PCIE_CPL_SC, 16, 64, m.addr[6:0], m.addr + 64'd128);
    end
    wait_done(r);
    chk_rd_split(r, 16, 2'b10, "middle completion lost");
    // d: wrong Byte Count
    rd(r, m, 32'h8000_A400, 16, 16'h4);
    if (m != null) ahost.cpl_raw(m, PCIE_CPL_SC, 16, 60, m.addr[6:0], m.addr);
    wait_done(r);
    chk_rresp_all(r, 2'b10, "wrong Byte Count");
    // e: wrong Lower Address
    rd(r, m, 32'h8000_A500, 16, 16'h5);
    if (m != null) ahost.cpl_raw(m, PCIE_CPL_SC, 16, 64, 7'(m.addr[6:0] + 7'd4), m.addr);
    wait_done(r);
    chk_rresp_all(r, 2'b10, "wrong Lower Address");
    // f: correct completions afterwards
    rd(r, m, 32'h8000_A600, 40, 16'h6);
    if (m != null) ahost.cpl_chunks(m, '{8, 16, 16});
    wait_done(r);
    chk_rresp_all(r, 2'b00, "correct split completions");
    check_rd_vs_host(r);
    settle();
    // exactly the three reads a, b, c have a completion length the existing TL
    // scoreboard reports (d / e never reach the requester port with data)
    chk(p_sequencer.tl_sb.n_cpl_len_demoted() == 3, "AXI_CPL_LEN",
        $sformatf("%0d completion-length reports demoted, expected 3", p_sequencer.tl_sb.n_cpl_len_demoted()));
    p_sequencer.tl_sb.demote_cpl_len(0);
    ob_err_unlock();
  endtask
endclass : pcie_axi_cpl_len_vseq

// =============================================================================
// AX-42 inbound errors: M_AXI B = SLVERR (IB_WR_ERR, IB_ERR_*), M_AXI R =
// DECERR (the Host reads IB_ERR_RDATA with an SC completion, IB_RD_ERR),
// IB_EN = 0 (writes dropped, reads IB_ERR_RDATA, IB_DISABLED, no IB_ERR record)
// =============================================================================
class pcie_axi_ib_err_vseq extends pcie_axi_err_base_vseq;
  `uvm_object_utils(pcie_axi_ib_err_vseq)

  function new(string name = "pcie_axi_ib_err_vseq");
    super.new(name);
  endfunction

  task rd_err_data(bit [31:0] off, int unsigned len, bit [31:0] exp, string what);
    pcie_axi_rc_op_seq s = pcie_axi_rc_op_seq::type_id::create("rc_rd");
    s.op   = pcie_axi_rc_op_seq::OP_MEM_RD;
    s.addr = {32'h0, acfg.env_cfg.bar0_addr + off};
    s.len  = len;
    rc_op(s);
    chk(s.status == PCIE_CPL_SC, "AXI_IB_ERR", $sformatf("%s: completion status %0d, expected SC", what, s.status));
    chk(s.rdata.size() == len, "AXI_IB_ERR", $sformatf("%s: %0d DW returned", what, s.rdata.size()));
    foreach (s.rdata[i])
      chk(s.rdata[i] == exp, "AXI_IB_ERR", $sformatf("%s: DW %0d = %08h, expected IB_ERR_RDATA %08h", what, i, s.rdata[i], exp));
  endtask

  task scenario();
    axi4_err_range e;
    bit [31:0]     d[];
    bit [31:0]     q[$];
    bit [31:0]     v;
    bit [31:0]     ib = acfg.ib_base_init;
    e = axi4_err_range::type_id::create("wr_err");
    e.lo = ib + 32'h100; e.hi = ib + 32'h1FF; e.resp = 2'b10; e.on_wr = 1; e.on_rd = 0;
    acfg.m_cfg.err_ranges.push_back(e);
    e = axi4_err_range::type_id::create("rd_err");
    e.lo = ib + 32'h200; e.hi = ib + 32'h2FF; e.resp = 2'b11; e.on_wr = 0; e.on_rd = 1;
    acfg.m_cfg.err_ranges.push_back(e);
    apb_wr(pcie_axi_pkg::REG_IB_ERR_RDATA, 32'hDEAD_BEEF);
    ib_err_unlock();
    // write error
    d = new[1];
    d[0] = 32'h1234_5678;
    rc_mem_wr(32'h104, d);
    settle();
    int_expect(1 << pcie_axi_pkg::INT_IB_WR_ERR, "M_AXI write error");
    ib_err_expect(1, 2'b10, ib + 32'h104, "M_AXI write error");
    d = new[8];
    foreach (d[i]) d[i] = $urandom();
    rc_mem_wr(32'h1E0, d);                         // half in the error range
    rc_mem_rd(32'h100, 64, q);                     // content partly unknown (TL scoreboard relaxed)
    settle();
    ib_err_unlock();
    // read error
    rd_err_data(32'h200, 4, 32'hDEAD_BEEF, "M_AXI read error");
    int_expect(1 << pcie_axi_pkg::INT_IB_RD_ERR, "M_AXI read error");
    ib_err_expect(0, 2'b11, ib + 32'h200, "M_AXI read error");
    rc_mem_rd(32'h1F0, 8, q);                      // 4 DW good, 4 DW IB_ERR_RDATA
    settle();
    ib_err_unlock();
    // IB_EN = 0
    set_ctrl(1, 0);
    d = new[4];
    foreach (d[i]) d[i] = $urandom();
    rc_mem_wr(32'h300, d);
    rd_err_data(32'h300, 4, 32'hDEAD_BEEF, "read with IB_EN = 0");
    settle();
    int_expect(1 << pcie_axi_pkg::INT_IB_DISABLED, "IB_EN = 0");
    apb_rd(pcie_axi_pkg::REG_IB_ERR_INFO, v);
    chk(!v[0], "AXI_IB_ERR", $sformatf("IB_ERR_INFO = %08h: IB_EN = 0 must not make an IB_ERR record", v));
    set_ctrl(1, 1);
    rc_mem_rd(32'h300, 4, q);                       // the dropped write did not land
    settle();
    acfg.m_cfg.err_ranges.delete();
    apb_wr(pcie_axi_pkg::REG_IB_ERR_RDATA, acfg.ib_err_rdata_init);
    rc_mem_rd(32'h100, 512, q);
    settle();
  endtask
endclass : pcie_axi_ib_err_vseq

// =============================================================================
// AX-43 MPS / CTRL.MRRS changed while the traffic is quiet: the new values are
// used from the next burst on (MWr / MRd lengths of the log)
// =============================================================================
class pcie_axi_mps_change_vseq extends pcie_axi_err_base_vseq;
  `uvm_object_utils(pcie_axi_mps_change_vseq)

  function new(string name = "pcie_axi_mps_change_vseq");
    super.new(name);
    allow_either = 0;
  endfunction

  task scenario();
    bit [2:0]    mps[5]  = '{3'd0, 3'd1, 3'd0, 3'd1, 3'd0};
    bit [2:0]    mrrs[5] = '{3'd0, 3'd1, 3'd2, 3'd0, 3'd1};
    axi4_item    q[$];
    int unsigned w0, r0, mps_dw, seg_dw, n_max;
    bit [31:0]   v;
    foreach (mps[i]) begin
      settle();
      set_host_mps(mps[i]);
      set_mrrs(mrrs[i]);
      clocks(4);
      apb_rd(pcie_axi_pkg::REG_STATUS, v);
      chk(v[6:4] == mps[i], "AXI_MPS_CHG", $sformatf("STATUS.MPS = %0d, Host programmed %0d", v[6:4], mps[i]));
      mps_dw = pcie_tl_util::mps_to_dw(mps[i]);
      seg_dw = pcie_axi_reg_model::mrrs_seg_dw(mrrs[i]);
      w0 = p_sequencer.ob_sb.mwr_log.size();
      r0 = p_sequencer.ob_sb.mrd_log.size();
      q.delete();
      for (int k = 0; k < 8; k++) begin
        q.push_back(mk_wr(32'hA080_0000 + 32'(i * 8 + k) * 32'h1000, $urandom_range(130, 256), 16'(k)));
        q.push_back(mk_rd(32'hA080_0000 + 32'(i * 8 + k) * 32'h1000, $urandom_range(130, 256), 16'(k)));
      end
      issue_all(q);
      settle();
      n_max = 0;
      for (int j = w0; j < p_sequencer.ob_sb.mwr_log.size(); j++) begin
        chk(p_sequencer.ob_sb.mwr_log[j].len <= mps_dw, "AXI_MPS_CHG",
            $sformatf("MWr of %0d DW with MPS %0d DW", p_sequencer.ob_sb.mwr_log[j].len, mps_dw));
        if (p_sequencer.ob_sb.mwr_log[j].len == mps_dw) n_max++;
      end
      chk(n_max > 0, "AXI_MPS_CHG", $sformatf("no MWr of the full MPS (%0d DW)", mps_dw));
      n_max = 0;
      for (int j = r0; j < p_sequencer.ob_sb.mrd_log.size(); j++) begin
        chk(p_sequencer.ob_sb.mrd_log[j].len <= seg_dw, "AXI_MPS_CHG",
            $sformatf("MRd of %0d DW with CTRL.MRRS %0d DW", p_sequencer.ob_sb.mrd_log[j].len, seg_dw));
        if (p_sequencer.ob_sb.mrd_log[j].len == seg_dw) n_max++;
      end
      chk(n_max > 0, "AXI_MPS_CHG", $sformatf("no MRd of the full CTRL.MRRS (%0d DW)", seg_dw));
      foreach (q[k]) if (q[k].dir == AXI_WRITE) check_wr_in_host(q[k]);
      `uvm_info("AXI_MPS_CHG", $sformatf("round %0d: MPS %0dB, CTRL.MRRS %0dB: %0d MWr, %0d MRd", i, 4 * mps_dw,
                                         4 * seg_dw, p_sequencer.ob_sb.mwr_log.size() - w0,
                                         p_sequencer.ob_sb.mrd_log.size() - r0), UVM_LOW)
    end
    set_host_mps(3'd1);
    set_mrrs(acfg.mrrs_init);
  endtask
endclass : pcie_axi_mps_change_vseq

// =============================================================================
// AX-44 interrupts: every INT_STATUS event alone; INT_ENABLE masks, irq follows
// (INT_STATUS & INT_ENABLE) (also checked every cycle by a_irq), W1C; W1C
// attempts in the same cycles as a repeating event (set has priority: the
// a_irq assertion and the final state)
// =============================================================================
class pcie_axi_irq_vseq extends pcie_axi_err_base_vseq;
  `uvm_object_utils(pcie_axi_irq_vseq)

  function new(string name = "pcie_axi_irq_vseq");
    super.new(name);
    host_kind = 1;
  endfunction

  // irq pin against INT_STATUS & INT_ENABLE (quiet bridge)
  task irq_chk(string what);
    bit [31:0] s, en;
    clocks(3);
    apb_rd(pcie_axi_pkg::REG_INT_STATUS, s);
    apb_rd(pcie_axi_pkg::REG_INT_ENABLE, en);
    clocks(1);
    chk(irq_now() == ((s[21:0] & en[21:0]) != 0), "AXI_IRQ",
        $sformatf("%s: irq = %0d with INT_STATUS %06h INT_ENABLE %06h", what, irq_now(), s[21:0], en[21:0]));
  endtask

  task trigger(int b);
    axi4_item     it;
    bit [31:0]    d[];
    bit [31:0]    q[$];
    pcie_axi_rc_op_seq s;
    pcie_tlp_item m;
    int unsigned  n0;
    case (b)
      pcie_axi_pkg::INT_LINK_DOWN, pcie_axi_pkg::INT_LINK_UP: link_bounce(20);
      pcie_axi_pkg::INT_OB_UNSUP: begin
        it = axi4_base_seq::mk(AXI_WRITE, 0, 32'h8000_0100, 1, 3'd2, 2'b00);
        axi_issue(it);
      end
      pcie_axi_pkg::INT_OB_WR_ATU_MISS: axi_write(it, 32'h7000_0000, 2);
      pcie_axi_pkg::INT_OB_RD_ATU_MISS: axi_read(it, 32'h7000_0000, 2);
      pcie_axi_pkg::INT_OB_WR_NOT_READY: begin set_bme(0); axi_write(it, 32'h8000_0200, 2); set_bme(1); end
      pcie_axi_pkg::INT_OB_RD_NOT_READY: begin set_bme(0); axi_read(it, 32'h8000_0200, 2);  set_bme(1); end
      pcie_axi_pkg::INT_OB_RD_UR:        axi_read(it, 32'h8000_C000, 4);
      pcie_axi_pkg::INT_OB_RD_CA:        axi_read(it, 32'h8000_C100, 4);
      pcie_axi_pkg::INT_OB_RD_CPL_ERR:   axi_read(it, 32'h8000_C200, 4);       // CRS
      pcie_axi_pkg::INT_OB_RD_POISON, pcie_axi_pkg::INT_TL_POISONED: begin
        if (b == pcie_axi_pkg::INT_OB_RD_POISON) begin
          ahost.poison_next = 1;
          axi_read(it, 32'h8000_0300, 4);
        end else begin
          d = new[2];
          d[0] = 32'h1; d[1] = 32'h2;
          rc_mem_wr(32'h40, d, 4'hF, 4'hF, 1);                                 // poisoned MWr
        end
      end
      pcie_axi_pkg::INT_OB_RD_CTO, pcie_axi_pkg::INT_TL_CPL_TIMEOUT: begin
        set_cto_range(4'b0001);
        ahost.drop_next = 1;
        axi_read(it, 32'h8000_0400, 4);
        set_cto_range(4'b0000);
      end
      pcie_axi_pkg::INT_OB_RD_LINK_ABORT: begin
        ahost.drop_next = 1;
        n0 = ahost.n_dropped;
        axi_read(it, 32'h8000_0500, 4, 0, 3'd2, 0);
        while (ahost.n_dropped == n0) clocks(1);
        clocks(10);
        link_bounce(10);
        wait_done(it);
      end
      pcie_axi_pkg::INT_IB_WR_ERR: begin
        acfg.m_cfg.err_next_wr = 1;
        d = new[1];
        d[0] = 32'h5;
        rc_mem_wr(32'h80, d);
      end
      pcie_axi_pkg::INT_IB_RD_ERR: begin
        acfg.m_cfg.err_next_rd = 1;
        rc_mem_rd(32'h84, 1, q);
      end
      pcie_axi_pkg::INT_IB_DISABLED: begin
        set_ctrl(1, 0);
        rc_mem_rd(32'h88, 1, q);
        set_ctrl(1, 1);
      end
      pcie_axi_pkg::INT_TL_MALFORMED: begin                                     // MWr above the MPS
        d = new[mps_dw_now() + 16];
        foreach (d[i]) d[i] = $urandom();
        rc_mem_wr(32'h0, d);
      end
      pcie_axi_pkg::INT_TL_UR: begin                                            // MRd outside BAR0
        s = pcie_axi_rc_op_seq::type_id::create("ur_rd");
        s.op   = pcie_axi_rc_op_seq::OP_MEM_RD;
        s.addr = {32'h0, acfg.env_cfg.bar0_addr + 32'h0010_0000};
        rc_op(s);
        chk(s.status == PCIE_CPL_UR, "AXI_IRQ", $sformatf("MRd outside BAR0: completion status %0d", s.status));
      end
      pcie_axi_pkg::INT_TL_UNEXP_CPL: begin                                     // CplD for no outstanding read
        m = p_sequencer.ob_sb.mrd_log[p_sequencer.ob_sb.mrd_log.size() - 1];
        ahost.cpl_raw(m, PCIE_CPL_SC, 1, 4, {m.addr[6:2], 2'b00}, m.addr);
      end
      pcie_axi_pkg::INT_OB_AXI_PROTO: begin
        acfg.s_cfg.vif.master_chk_en = 1'b0;
        acfg.s_cfg.chk_master        = 0;
        it = mk_wr(32'h8000_0600, 4, 16'h1);
        it.wlast = new[4];
        it.wlast[1] = 1'b1;
        axi_issue(it);
        acfg.s_cfg.vif.master_chk_en = 1'b1;
        acfg.s_cfg.chk_master        = 1;
      end
      default: ;
    endcase
    settle();
  endtask

  task scenario();
    bit [31:0]   s;
    int unsigned n_same = 0;
    int unsigned n_sc0;
    bit          stop;
    axi4_item    q[$];
    virtual apb_if  pv = acfg.p_cfg.vif;
    virtual axi4_if sv = acfg.s_cfg.vif;
    p_sequencer.ob_sb.allow_rd_err    = 1;
    p_sequencer.ob_sb.allow_rd_decerr = 1;
    ahost.add_status_window(64'h1000_C000, 64'h1000_C0FF, PCIE_CPL_UR);
    ahost.add_status_window(64'h1000_C100, 64'h1000_C1FF, PCIE_CPL_CA);
    ahost.add_status_window(64'h1000_C200, 64'h1000_C2FF, PCIE_CPL_CRS);
    settle();
    for (int b = 0; b < 22; b++) begin
      apb_wr(pcie_axi_pkg::REG_INT_ENABLE, 32'h0);
      int_clear_all();
      irq_chk("all disabled, all clear");
      trigger(b);
      apb_rd(pcie_axi_pkg::REG_INT_STATUS, s);
      chk(s[b], "AXI_IRQ", $sformatf("event %0d: INT_STATUS = %06h, bit not set", b, s[21:0]));
      for (int k = 0; k < 22; k++) if (s[k]) rm.int_set(k, 0);
      irq_chk($sformatf("event %0d, INT_ENABLE = 0", b));
      apb_wr(pcie_axi_pkg::REG_INT_ENABLE, 32'h1 << b);
      clocks(2);
      chk(irq_now(), "AXI_IRQ", $sformatf("event %0d enabled alone: irq = 0", b));
      apb_wr(pcie_axi_pkg::REG_INT_ENABLE, 32'h003F_FFFF & ~(32'h1 << b));
      irq_chk($sformatf("event %0d masked, others enabled", b));
      apb_wr(pcie_axi_pkg::REG_INT_ENABLE, 32'h1 << b);
      apb_wr(pcie_axi_pkg::REG_INT_STATUS, 32'h1 << b);                         // W1C
      clocks(2);
      apb_rd(pcie_axi_pkg::REG_INT_STATUS, s);
      chk(!s[b], "AXI_IRQ", $sformatf("event %0d: bit still set after W1C (INT_STATUS %06h)", b, s[21:0]));
      chk(!irq_now(), "AXI_IRQ", $sformatf("event %0d: irq = 1 after W1C", b));
    end
    // W1C of OB_UNSUP in the same cycles as a stream of unsupported reads; the
    // bind checker (a_int_set_wins) checks every such cycle: the event wins
    n_sc0 = acfg.ctl_vif.n_set_clr;
    apb_wr(pcie_axi_pkg::REG_INT_ENABLE, 32'h1 << pcie_axi_pkg::INT_OB_UNSUP);
    for (int i = 0; i < 60; i++) q.push_back(axi4_base_seq::mk(AXI_READ, 16'(i % 4), 32'h8000_0800, 0, 3'd2, 2'b00));
    foreach (q[i]) q[i].addr_delay = 0;
    fork
      begin
        issue_all(q);
        stop = 1;
      end
      begin
        for (int i = 0; i < 40; i++) apb_wr(pcie_axi_pkg::REG_INT_STATUS, 32'h1 << pcie_axi_pkg::INT_OB_UNSUP);
      end
      begin
        while (!stop) begin
          @(sv.mon_cb);
          if (sv.mon_cb.arvalid === 1'b1 && sv.mon_cb.arready === 1'b1 && pv.psel === 1'b1 && pv.penable === 1'b1 &&
              pv.pwrite === 1'b1 && pv.paddr == pcie_axi_pkg::REG_INT_STATUS)
            n_same++;
        end
      end
    join
    rm.int_set(pcie_axi_pkg::INT_OB_UNSUP, 0);
    settle();
    irq_chk("after the W1C stream");
    apb_wr(pcie_axi_pkg::REG_INT_STATUS, 32'h1 << pcie_axi_pkg::INT_OB_UNSUP);
    apb_rd(pcie_axi_pkg::REG_INT_STATUS, s);
    chk(!s[pcie_axi_pkg::INT_OB_UNSUP], "AXI_IRQ", "OB_UNSUP still set after the stream ended and a W1C");
    irq_chk("final W1C");
    `uvm_info("AXI_IRQ", $sformatf("W1C of INT_STATUS in the AR handshake cycle of an unsupported read: %0d times", n_same), UVM_LOW)
`ifndef PCIE_NO_SVA
    chk(acfg.ctl_vif.n_set_clr != n_sc0, "AXI_IRQ", "no cycle with an INT_STATUS event and a W1C of the same bit");
`endif
    ahost.clear_status_windows();
    apb_wr(pcie_axi_pkg::REG_INT_ENABLE, 32'(acfg.int_enable_init));
  endtask
endclass : pcie_axi_irq_vseq

// =============================================================================
// AX-45 IB_EN toggled while long inbound reads are outstanding (long M_AXI R
// latency, many reads in flight): synthesized and AXI responses keep their
// order (inbound / TL scoreboards, bind SVA), one response per cycle (O-13)
// =============================================================================
class pcie_axi_ib_en_toggle_vseq extends pcie_axi_err_base_vseq;
  `uvm_object_utils(pcie_axi_ib_en_toggle_vseq)

  function new(string name = "pcie_axi_ib_en_toggle_vseq");
    super.new(name);
  endfunction

  task scenario();
    pcie_axi_rc_bg_seq bg = pcie_axi_rc_bg_seq::type_id::create("rc_bg");
    acfg.m_cfg.r_lat_min = 30;
    acfg.m_cfg.r_lat_max = 150;
    bg.wr_pct  = 35;
    bg.max_len = 64;
    bg.gap_max = 8;
    fork
      bg.start(p_sequencer.link_seqr, this);
    join_none
    for (int i = 0; i < 40; i++) begin
      clocks($urandom_range(20, 300));
      set_ctrl(1, 1'(i % 2));
    end
    set_ctrl(1, 1);
    bg.stop = 1;
    while (!bg.done) clocks(1);
    settle();
    `uvm_info("AXI_IB_EN", $sformatf("%0d RC requests while IB_EN toggled 40 times", bg.n_sent), UVM_LOW)
    acfg.m_cfg.r_lat_min = 1;
    acfg.m_cfg.r_lat_max = 8;
  endtask
endclass : pcie_axi_ib_en_toggle_vseq

// =============================================================================
// AX-46 link pulse inside a multi-segment write: the link goes down while an
// MWr payload is half transferred and is up again before the next header
// would be presented: SLVERR (link_fell), the remaining segments are not sent
// =============================================================================
class pcie_axi_link_pulse_vseq extends pcie_axi_err_base_vseq;
  `uvm_object_utils(pcie_axi_link_pulse_vseq)

  function new(string name = "pcie_axi_link_pulse_vseq");
    super.new(name);
    host_kind = 1;
  endfunction

  task scenario();
    axi4_item  w;
    bit        found;
    bit [31:0] n_mwr;
    virtual pcie_req_if rv = acfg.env_cfg.req_cfg.vif;
    pcie_adv_link_driver d = pcie_adv_link_driver::inst;
    for (int i = 0; i < 8; i++) begin
      int unsigned nseg = 0;
      settle();
      cnt_clear();
      ob_err_unlock();
      d.hold_tx(1);
      w = mk_wr(32'hA020_0000 + 32'(i) * 32'h1000, 256, 16'(i));     // 4 segments of 64 DW
      w.aw_w_mode = AW_FIRST;
      axi_issue(w, 0);
      // skip i % 2 complete segments, then take the link down in the next payload
      // (with the link TX held the TL buffers two MPS payloads, 11.4)
      for (int k = 0; k <= i % 2; k++) begin
        wait_mid_payload(found);
        if (k < i % 2) while (!(rv.mon_cb.wd_valid === 1'b1 && rv.mon_cb.wd_ready === 1'b1 && rv.mon_cb.wd_last === 1'b1))
          @(rv.mon_cb);
      end
      chk(found, "AXI_LINK_PULSE", "no MWr payload in progress found");
      link_bounce($urandom_range(2, 6));
      wait_done(w);
      chk_bresp(w, 2'b10, "link pulse in the middle of a payload");
      cnt_rd(pcie_axi_pkg::REG_CNT_OB_MWR, n_mwr);
      chk(n_mwr == 32'(i % 2 + 1), "AXI_LINK_PULSE",
          $sformatf("%0d MWr headers accepted, expected %0d (no segment after the link pulse)", n_mwr, i % 2 + 1));
      int_expect((1 << pcie_axi_pkg::INT_OB_WR_NOT_READY) | (1 << pcie_axi_pkg::INT_LINK_DOWN), "link pulse");
      ob_err_expect(pcie_axi_pkg::OB_ERR_NOT_READY, 1, w.addr, 16'(i), "link pulse");
    end
    w = mk_wr(32'hA020_8000, 256, 16'h9);
    axi_issue(w);
    chk_bresp(w, 2'b00, "write after the link pulses");
    settle();
    check_wr_in_host(w);
  endtask
endclass : pcie_axi_link_pulse_vseq

// =============================================================================
// AX-47 negative test: CTRL.MRRS (1024B) larger than the Host's Device Control
// MRRS (512B). The bind MRRS assertion (counted through pcie_axi_tb_ctl_if) and
// the TLP checker (report catcher) must both flag every MRd above 512B
// =============================================================================
class pcie_axi_mrrs_catcher extends uvm_report_catcher;
  int unsigned n_caught;
  function new(string name = "pcie_axi_mrrs_catcher");
    super.new(name);
  endfunction
  function action_e catch();
    string m;
    string key = "Max_Read_Request_Size";
    if (get_severity() == UVM_ERROR && get_id() == "TLP_CHK") begin
      m = get_message();
      for (int i = 0; i + key.len() <= m.len(); i++)
        if (m.substr(i, i + key.len() - 1) == key) begin
          set_severity(UVM_INFO);
          set_verbosity(UVM_LOW);
          set_id("TLP_CHK_EXPECTED");
          n_caught++;
          break;
        end
    end
    return THROW;
  endfunction
endclass : pcie_axi_mrrs_catcher

class pcie_axi_mrrs_neg_vseq extends pcie_axi_err_base_vseq;
  `uvm_object_utils(pcie_axi_mrrs_neg_vseq)

  function new(string name = "pcie_axi_mrrs_neg_vseq");
    super.new(name);
    allow_either = 0;
  endfunction

  task scenario();
    pcie_axi_mrrs_catcher c = new("mrrs_catcher");
    axi4_item    q[$];
    int unsigned r0, n_big = 0, host_dw, n0, n_cyc = 0;
    bit          stop;
    virtual pcie_req_if rv = acfg.env_cfg.req_cfg.vif;
    host_dw = 32 << p_sequencer.tl_sb.cfgm.devctl[14:12];
    uvm_report_cb::add(null, c);
    acfg.ctl_vif.mrrs_expect = 1'b1;
    n0 = acfg.ctl_vif.n_mrrs_viol;
    set_mrrs(3'd3);
    r0 = p_sequencer.ob_sb.mrd_log.size();
    // the assertion is evaluated every cycle: count the cycles with an MRd above the Host MRRS
    fork
      begin
        while (!stop) begin
          @(rv.mon_cb);
          if (rv.mon_cb.req_valid === 1'b1 && rv.mon_cb.req_wr !== 1'b1 && rv.mon_cb.req_len > host_dw) n_cyc++;
        end
      end
    join_none
    for (int i = 0; i < 6; i++) q.push_back(mk_rd(32'hA0C0_0000 + 32'(i) * 32'h1000, 64 + 38 * i, 16'(i)));
    issue_all(q);
    stop = 1;
    foreach (q[i]) check_rd_vs_host(q[i]);
    settle();
    set_mrrs(acfg.mrrs_init);
    clocks(4);
    acfg.ctl_vif.mrrs_expect = 1'b0;
    for (int j = r0; j < p_sequencer.ob_sb.mrd_log.size(); j++)
      if (p_sequencer.ob_sb.mrd_log[j].len > host_dw) n_big++;
    `uvm_info("AXI_MRRS_NEG", $sformatf("%0d MRd above the Host MRRS (%0d DW): SVA failures %0d (%0d cycles), TLP checker errors %0d",
                                        n_big, host_dw, acfg.ctl_vif.n_mrrs_viol - n0, n_cyc, c.n_caught), UVM_LOW)
    chk(n_big > 0, "AXI_MRRS_NEG", "no MRd above the Host MRRS was generated");
`ifdef PCIE_NO_SVA
`else
    chk(acfg.ctl_vif.n_mrrs_viol - n0 == n_cyc && n_cyc >= n_big, "AXI_MRRS_NEG",
        $sformatf("MRRS assertion failed %0d times, expected %0d (cycles with req_valid of %0d MRd above the Host MRRS)",
                  acfg.ctl_vif.n_mrrs_viol - n0, n_cyc, n_big));
`endif
    chk(c.n_caught == n_big, "AXI_MRRS_NEG",
        $sformatf("TLP checker flagged %0d MRd, expected %0d", c.n_caught, n_big));
    uvm_report_cb::delete(null, c);
  endtask
endclass : pcie_axi_mrrs_neg_vseq

// =============================================================================
// AX-48 reset in the middle of two-way traffic, then enumeration and
// initialisation again and another round of traffic. rst_n is pulsed (through
// pcie_axi_tb_ctl_if) while the link is down, so the link / RC models see an
// ordinary link-down period (they do not model a reset); the scoreboards are
// cleared at the reset. After the reset every VALID is 0 (a_rst_valid), the
// registers are at their reset values and the bridge is idle.
// =============================================================================
class pcie_axi_reset_vseq extends pcie_axi_err_base_vseq;
  `uvm_object_utils(pcie_axi_reset_vseq)

  function new(string name = "pcie_axi_reset_vseq");
    super.new(name);
    host_kind = 1;
  endfunction

  task traffic(int unsigned n, output axi4_item q[$]);
    q.delete();
    for (int i = 0; i < n; i++) begin
      bit [31:0] a = 32'hA040_0000 + 32'($urandom_range(0, 63)) * 32'h1000 + 32'($urandom_range(0, 255)) * 4;
      if ($urandom_range(0, 1)) q.push_back(mk_wr(a, $urandom_range(1, 256 - a[9:2] % 256), 16'(i % 8)));
      else                      q.push_back(mk_rd(a, $urandom_range(1, 256 - a[9:2] % 256), 16'(i % 8)));
    end
    foreach (q[i]) axi_issue(q[i], 0);
  endtask

  task scenario();
    axi4_item          q[$];
    pcie_axi_rc_bg_seq bg = pcie_axi_rc_bg_seq::type_id::create("rc_bg");
    bit [31:0]         v;
    int unsigned       n_ab = 0;
    virtual pcie_req_if rv = acfg.env_cfg.req_cfg.vif;
    for (int round = 0; round < 2; round++) begin
      bg = pcie_axi_rc_bg_seq::type_id::create("rc_bg");
      bg.gap_max = 10;
      fork
        bg.start(p_sequencer.link_seqr, this);
      join_none
      traffic(40, q);
      clocks($urandom_range(300, 1500));
      bg.stop = 1;
      // link down, reset pulse inside the link-down period, link up
      link_bounce(300, 1, 0);
      while (link_is_up()) clocks(1);
      // the requester monitor of the existing agent keeps a half-received MWr
      // payload across a reset: assert rst_n when the requester port is idle
      // (with the link down the bridge drains a payload in progress, 9.2)
      for (int nq = 0; nq < 16; ) begin
        @(rv.mon_cb);
        if (rv.mon_cb.req_valid === 1'b1 || rv.mon_cb.wd_valid === 1'b1 || rv.mon_cb.cpl_valid === 1'b1) nq = 0;
        else nq++;
      end
      acfg.ctl_vif.drv_cb.rst_req_n <= 1'b0;
      @(acfg.ctl_vif.drv_cb);
      @(lvif.mon_cb);
      p_sequencer.ob_sb.reset();
      p_sequencer.ib_sb.reset();
      p_sequencer.tl_sb.axi_reset();
      rm.reset();
      clocks(20);
      acfg.ctl_vif.drv_cb.rst_req_n <= 1'b1;
      @(acfg.ctl_vif.drv_cb);
      foreach (q[i]) begin
        wait_done(q[i]);
        if (q[i].aborted) n_ab++;
      end
      while (!bg.done) clocks(1);
      while (!link_is_up()) clocks(1);
      clocks(10);
      // registers back at their reset values, bridge idle
      apb_chk(pcie_axi_pkg::REG_CTRL, 32'h0);
      apb_chk(pcie_axi_pkg::REG_INT_ENABLE, 32'h0);
      apb_chk(pcie_axi_pkg::REG_OB_ERR_INFO, 32'h0);
      apb_chk(pcie_axi_pkg::REG_CNT_OB_WR_BURST, 32'h0);
      apb_chk(pcie_axi_pkg::REG_CNT_OB_RD_BURST, 32'h0);
      apb_rd(pcie_axi_pkg::REG_STATUS, v);
      chk(v[8] && v[9], "AXI_RESET", $sformatf("STATUS = %08h after reset: not idle", v));
      // completions of the RC's no-wait reads collected before the reset would
      // match the tags of the enumeration's requests: discard them
      for (int t = 0; t < 256; t++) p_sequencer.link_seqr.flush_cpl(8'(t));
      // enumeration and initialisation again (the TL configuration space was reset)
      enumerate();
      init_bridge();
      `uvm_info("AXI_RESET", $sformatf("round %0d: reset done, %0d AXI bursts aborted, %0d RC requests sent before",
                                       round, n_ab, bg.n_sent), UVM_LOW)
    end
    // traffic after the reset
    traffic(60, q);
    foreach (q[i]) wait_done(q[i]);
    foreach (q[i]) chk(!q[i].aborted && q[i].is_okay(), "AXI_RESET", {"burst after the reset: ", q[i].convert2string()});
    begin
      pcie_rc_mem_rand_seq rs = pcie_rc_mem_rand_seq::type_id::create("rc_rand");
      rs.num_txn  = 60;
      rs.wait_pct = 50;
      rs.start(p_sequencer.link_seqr, this);
    end
  endtask
endclass : pcie_axi_reset_vseq

// =============================================================================
// AX-49 S_AXI master protocol violations (master legality checks switched off
// at run time, appendix C): WSTRB outside the legal lanes (masked), WLAST too
// early / never given (end follows AWLEN), AWSIZE = 3 (SLVERR, 5.2 defensive
// branch); OB_AXI_PROTO
// =============================================================================
class pcie_axi_proto_viol_vseq extends pcie_axi_err_base_vseq;
  `uvm_object_utils(pcie_axi_proto_viol_vseq)

  function new(string name = "pcie_axi_proto_viol_vseq");
    super.new(name);
  endfunction

  task scenario();
    axi4_item w, r;
    acfg.s_cfg.vif.master_chk_en = 1'b0;
    acfg.s_cfg.chk_master        = 0;
    // WSTRB outside the lanes of an unaligned first beat, and of a narrow single beat
    int_clear_all();
    w = mk_wr(32'h8000_B002, 6, 16'h1);
    w.strb[0] = 4'hF;
    axi_issue(w);
    chk_bresp(w, 2'b00, "WSTRB outside the legal lanes");
    int_expect(1 << pcie_axi_pkg::INT_OB_AXI_PROTO, "WSTRB outside the legal lanes");
    w = mk_wr(32'h8000_B101, 1, 16'h2, 3'd0);
    w.strb[0] = 4'b0110;
    axi_issue(w);
    chk_bresp(w, 2'b00, "narrow WSTRB outside the lane");
    // WLAST too early (beat 2 of 8), never given, on every beat
    int_clear_all();
    w = mk_wr(32'h8000_B200, 8, 16'h3);
    w.wlast = new[8];
    w.wlast[2] = 1'b1;
    axi_issue(w);
    chk_bresp(w, 2'b00, "WLAST too early");
    int_expect(1 << pcie_axi_pkg::INT_OB_AXI_PROTO, "WLAST too early");
    int_clear_all();
    w = mk_wr(32'h8000_B300, 8, 16'h4);
    w.wlast = new[8];
    axi_issue(w);
    chk_bresp(w, 2'b00, "WLAST never given");
    int_expect(1 << pcie_axi_pkg::INT_OB_AXI_PROTO, "WLAST never given");
    w = mk_wr(32'h8000_B400, 5, 16'h5);
    w.wlast = new[5];
    foreach (w.wlast[k]) w.wlast[k] = 1'b1;
    axi_issue(w);
    chk_bresp(w, 2'b00, "WLAST on every beat");
    // AWSIZE / ARSIZE = 3
    ob_err_unlock();
    w = mk_wr(32'h8000_B500, 4, 16'h6, 3'd3);
    axi_issue(w);
    chk_bresp(w, 2'b10, "AWSIZE = 3");
    int_expect(1 << pcie_axi_pkg::INT_OB_UNSUP, "AWSIZE = 3");
    ob_err_expect(pcie_axi_pkg::OB_ERR_UNSUP, 1, 32'h8000_B500, 16'h6, "AWSIZE = 3");
    r = mk_rd(32'h8000_B500, 4, 16'h7, 3'd3);
    axi_issue(r);
    chk_rresp_all(r, 2'b10, "ARSIZE = 3");
    // a normal burst afterwards
    acfg.s_cfg.vif.master_chk_en = 1'b1;
    acfg.s_cfg.chk_master        = 1;
    w = mk_wr(32'h8000_B600, 16, 16'h8);
    axi_issue(w);
    chk_bresp(w, 2'b00, "write after the violations");
    settle();
    check_wr_in_host(w);
    ob_err_unlock();
  endtask
endclass : pcie_axi_proto_viol_vseq
