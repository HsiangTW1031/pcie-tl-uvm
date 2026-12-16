// =============================================================================
// pcie_axi_dir_vseqs.sv
// Virtual sequences of the directed / basic-function tests AX-03 .. AX-21
// (docs/stage2_axi_bridge.md 12.7). Every sequence runs on top of
// pcie_axi_base_vseq (enumeration, Host model, 10.4 initialisation, settle,
// end checks of 12.8 item 2); the scoreboards check every transaction, the
// sequences add the test-specific checks (counters, TLP tables, exact RRESP).
//
// ATU windows of the default initialisation (pcie_axi_cfg):
//   w0 0x8000_0000..0x8000_FFFF -> 0x0_1000_0000 (3DW)
//   w1 0x8001_0000..0x8001_FFFF -> 0x1_2000_0000 (4DW)
//   w2 0x9000_0000..0x9000_3FFF -> 0x0_4000_0000 (3DW)
//   w3 0xA000_0000..0xA0FF_FFFF -> 0x2_0000_0000 (4DW, 16MB)
// =============================================================================

// -----------------------------------------------------------------------------
// helpers shared by the directed sequences
// -----------------------------------------------------------------------------
class pcie_axi_dir_base_vseq extends pcie_axi_base_vseq;
  `uvm_object_utils(pcie_axi_dir_base_vseq)

  function new(string name = "pcie_axi_dir_base_vseq");
    super.new(name);
  endfunction

  // write burst with the given strobes (strb.size() == beats), random data
  function axi4_item mk_wr(bit [31:0] addr, int unsigned beats, bit [15:0] id = 0, bit [2:0] size = 3'd2);
    return axi4_base_seq::mk(AXI_WRITE, id, addr, beats - 1, size);
  endfunction

  function axi4_item mk_rd(bit [31:0] addr, int unsigned beats, bit [15:0] id = 0, bit [2:0] size = 3'd2);
    return axi4_base_seq::mk(AXI_READ, id, addr, beats - 1, size);
  endfunction

  // number of MWr of an all-FULL burst of n beats (segments counted from the start)
  static function int unsigned n_full_segs(int unsigned n, int unsigned mps_dw);
    return (n + mps_dw - 1) / mps_dw;
  endfunction

  // number of MWr of a burst (reference segmenter of the outbound scoreboard)
  function int unsigned n_segs(axi4_item it, int unsigned mps_dw);
    pcie_axi_wseg q[$];
    bit [63:0]    p;
    int           idx;
    if (!rm.translate(it.addr, p, idx)) return 0;
    p_sequencer.ob_sb.make_segs(it, p, mps_dw, q);
    return q.size();
  endfunction

  function int unsigned mps_dw_now();
    return pcie_tl_util::mps_to_dw(acfg.env_cfg.tgt_cfg.vif.mon_cb.cfg_mps);
  endfunction

  // issue every item without waiting, then wait for all of them
  task issue_all(axi4_item q[$]);
    foreach (q[i]) axi_issue(q[i], 0);
    foreach (q[i]) wait_done(q[i]);
  endtask
endclass : pcie_axi_dir_base_vseq

// =============================================================================
// AX-03 / AX-04 write burst sweep: awlen 0..255, all FULL strobes. Every
// burst is in its own 4KB page of w3 at a random DW offset that keeps it in
// the page. MPS = 256B (AX-03) or 128B set by the Host (AX-04).
// Checks: scoreboard (MWr sequence, B, Host memory), every byte in the Host
// memory, CNT_OB_WR_BURST = 256, CNT_OB_MWR = sum of ceil(n / mps_dw).
// =============================================================================
class pcie_axi_wr_burst_vseq extends pcie_axi_dir_base_vseq;
  `uvm_object_utils(pcie_axi_wr_burst_vseq)

  bit [2:0] host_mps = 3'd1;

  function new(string name = "pcie_axi_wr_burst_vseq");
    super.new(name);
  endfunction

  task scenario();
    axi4_item    q[$];
    axi4_item    it;
    int unsigned n_mwr = 0;
    int unsigned mps_dw, off;
    if (host_mps != acfg.env_cfg.mps_program) set_host_mps(host_mps);
    clocks(4);
    mps_dw = mps_dw_now();
    chk(mps_dw == pcie_tl_util::mps_to_dw(host_mps), "AXI_WR_BURST",
        $sformatf("effective MPS %0d DW after the Host programmed %0d", mps_dw, host_mps));
    cnt_clear();
    for (int unsigned n = 1; n <= 256; n++) begin
      off = $urandom_range(0, 1024 - n);
      it  = mk_wr(32'hA000_0000 + 32'(n) * 32'h1000 + 32'(off) * 4, n, 16'(n % 16));
      q.push_back(it);
      n_mwr += n_full_segs(n, mps_dw);
    end
    issue_all(q);
    settle();
    foreach (q[i]) check_wr_in_host(q[i]);
    cnt_chk(pcie_axi_pkg::REG_CNT_OB_WR_BURST, 256, "CNT_OB_WR_BURST");
    cnt_chk(pcie_axi_pkg::REG_CNT_OB_MWR, n_mwr, "CNT_OB_MWR");
    cnt_chk(pcie_axi_pkg::REG_CNT_ERR, 0, "CNT_ERR");
    `uvm_info("AXI_WR_BURST", $sformatf("256 bursts at MPS %0dB: %0d MWr", 4 * mps_dw, n_mwr), UVM_LOW)
  endtask
endclass : pcie_axi_wr_burst_vseq

// =============================================================================
// AX-05 WSTRB classes
//   1. the 5.6 example as written (MPS 128B, AWADDR -> 0x1_2000_1E02, 60
//      beats, ID 5): the 5 MWr on the link match the table of 5.6 exactly
//   2. every strobe value (16) x position: first beat, middle with an open
//      segment, middle without one (after a ZERO beat), last beat with / without
//      an open segment, single beat
//   3. MPS closing with HEAD / TAIL around it
// =============================================================================
class pcie_axi_wr_strb_vseq extends pcie_axi_dir_base_vseq;
  `uvm_object_utils(pcie_axi_wr_strb_vseq)

  function new(string name = "pcie_axi_wr_strb_vseq");
    super.new(name);
  endfunction

  task check_5_6(int unsigned first);
    bit [63:0]   ea[5] = '{64'h1_2000_1E00, 64'h1_2000_1E80, 64'h1_2000_1EA4, 64'h1_2000_1EC8, 64'h1_2000_1ECC};
    int unsigned el[5] = '{32, 8, 9, 1, 9};
    bit [3:0]    ef[5] = '{4'b1100, 4'b1111, 4'b1111, 4'b0101, 4'b1111};
    bit [3:0]    eb[5] = '{4'b1111, 4'b1111, 4'b1111, 4'b0000, 4'b0011};
    pcie_tlp_item m;
    chk(p_sequencer.ob_sb.mwr_log.size() == first + 5, "AXI_5_6",
        $sformatf("%0d MWr for the 5.6 burst, expected 5", p_sequencer.ob_sb.mwr_log.size() - first));
    for (int i = 0; i < 5 && first + i < p_sequencer.ob_sb.mwr_log.size(); i++) begin
      m = p_sequencer.ob_sb.mwr_log[first + i];
      chk(m.addr == ea[i] && m.len == el[i] && m.first_be == ef[i] && m.last_be == eb[i] && m.tag == 0,
          "AXI_5_6", $sformatf("MWr %s: %s, expected addr %h len %0d BE %b/%b tag 0", (i == 0) ? "A" : (i == 1) ? "B" :
                               (i == 2) ? "C" : (i == 3) ? "D" : "E", m.convert2string(), ea[i], el[i], ef[i], eb[i]));
      chk(m.force_4dw || m.addr[63:32] != 0, "AXI_5_6", "5.6 MWr below 4GB");
    end
  endtask

  task scenario();
    axi4_item    a, it;
    axi4_item    q[$];
    int unsigned first;
    bit [31:0]   addr = 32'h8000_4000;
    bit [3:0]    F = 4'hF;
    bit [3:0]    Z = 4'h0;
    bit [3:0]    pats[6][$];
    set_host_mps(3'd0);
    clocks(4);
    // ---- 1. the example of 5.6 ----
    first = p_sequencer.ob_sb.mwr_log.size();
    cnt_clear();
    a = mk_wr(32'h8001_1E02, 60, 16'h5);
    foreach (a.strb[k]) a.strb[k] = 4'hF;
    a.strb[0]  = 4'b1100;
    a.strb[40] = 4'b0000;
    a.strb[50] = 4'b0101;
    a.strb[59] = 4'b0011;
    axi_issue(a);
    chk_bresp(a, 2'b00, "5.6 example");
    settle();
    check_5_6(first);
    check_wr_in_host(a);
    cnt_chk(pcie_axi_pkg::REG_CNT_OB_MWR, 5, "CNT_OB_MWR (5.6)");
    // ---- 2. every strobe x position ----
    for (int x = 0; x < 16; x++) begin
      bit [3:0] X = 4'(x);
      pats[0] = '{X, F, F, F};          // first beat, no open segment
      pats[1] = '{F, X, F, F};          // middle, open segment
      pats[2] = '{F, Z, X, F};          // middle, no open segment
      pats[3] = '{F, F, F, X};          // last, open segment
      pats[4] = '{F, Z, Z, X};          // last, no open segment
      pats[5] = '{X};                   // single beat
      for (int p = 0; p < 6; p++) begin
        it = mk_wr(addr, pats[p].size(), 16'(p));
        foreach (it.strb[k]) it.strb[k] = pats[p][k];
        q.push_back(it);
        addr += 32'h20;
      end
    end
    // ---- 3. MPS closing next to HEAD / TAIL / SPARSE (MPS = 32 DW) ----
    for (int v = 0; v < 6; v++) begin
      it = mk_wr(addr, 70, 16'h7);
      foreach (it.strb[k]) it.strb[k] = 4'hF;
      case (v)
        0: begin it.strb[0] = 4'b1000; it.strb[69] = 4'b0001; end
        1: begin it.strb[31] = 4'b0111; end                    // TAIL exactly at the MPS DW
        2: begin it.strb[32] = 4'b1110; end                    // HEAD right after an MPS close
        3: begin it.strb[31] = 4'b0110; it.strb[32] = 4'b1001; end
        4: begin it.strb[30] = 4'b0000; it.strb[63] = 4'b1100; end
        5: begin foreach (it.strb[k]) it.strb[k] = (k % 3 == 0) ? 4'b1010 : 4'hF; end
      endcase
      q.push_back(it);
      addr += 32'h200;
    end
    issue_all(q);
    settle();
    foreach (q[i]) check_wr_in_host(q[i]);
  endtask
endclass : pcie_axi_wr_strb_vseq

// =============================================================================
// AX-06 all-ZERO strobes: no TLP, OKAY; a burst with a single non-zero beat
// =============================================================================
class pcie_axi_wr_zero_strb_vseq extends pcie_axi_dir_base_vseq;
  `uvm_object_utils(pcie_axi_wr_zero_strb_vseq)

  function new(string name = "pcie_axi_wr_zero_strb_vseq");
    super.new(name);
  endfunction

  task scenario();
    int unsigned lens[6] = '{1, 2, 4, 64, 65, 256};
    axi4_item    it;
    axi4_item    q[$];
    int unsigned n_exp = 0;
    cnt_clear();
    foreach (lens[i]) begin
      it = mk_wr(32'hA010_0000 + 32'(i) * 32'h1000, lens[i], 16'(i));
      foreach (it.strb[k]) it.strb[k] = 4'h0;
      q.push_back(it);
    end
    issue_all(q);
    settle();
    foreach (q[i]) chk_bresp(q[i], 2'b00, "all-ZERO burst");
    cnt_chk(pcie_axi_pkg::REG_CNT_OB_MWR, 0, "CNT_OB_MWR (all-ZERO bursts)");
    cnt_chk(pcie_axi_pkg::REG_CNT_OB_WR_BURST, $size(lens), "CNT_OB_WR_BURST");
    // one non-zero beat at the first / a middle / the last position, every class
    q.delete();
    cnt_clear();
    for (int pos = 0; pos < 3; pos++) begin
      bit [3:0] vals[4] = '{4'hF, 4'b1100, 4'b0011, 4'b0110};
      foreach (vals[v]) begin
        it = mk_wr(32'hA011_0000 + 32'(pos * 4 + v) * 32'h100, 16, 16'h3);
        foreach (it.strb[k]) it.strb[k] = 4'h0;
        it.strb[(pos == 0) ? 0 : (pos == 1) ? 7 : 15] = vals[v];
        q.push_back(it);
        n_exp++;
      end
    end
    issue_all(q);
    settle();
    foreach (q[i]) check_wr_in_host(q[i]);
    cnt_chk(pcie_axi_pkg::REG_CNT_OB_MWR, n_exp, "CNT_OB_MWR (single non-zero beat)");
  endtask
endclass : pcie_axi_wr_zero_strb_vseq

// =============================================================================
// AX-07 unaligned start / single-beat narrow writes
//   * awaddr[1:0] = 1..3, size 2, 1..3 beats: the first beat strobe runs over
//     every subset of the legal lanes (including SPARSE ones such as 0010)
//   * single beat, size 0 and 1, every address offset, every subset of the lanes
// =============================================================================
class pcie_axi_wr_unaligned_vseq extends pcie_axi_dir_base_vseq;
  `uvm_object_utils(pcie_axi_wr_unaligned_vseq)

  function new(string name = "pcie_axi_wr_unaligned_vseq");
    super.new(name);
  endfunction

  task scenario();
    axi4_item  it;
    axi4_item  q[$];
    bit [31:0] addr = 32'h9000_0100;
    bit [3:0]  lanes;
    for (int lo = 1; lo < 4; lo++) begin
      lanes = axi4_item::first_lanes(32'(lo), 3'd2);
      for (int s = 0; s < 16; s++) begin
        if ((4'(s) & ~lanes) != 0) continue;
        for (int n = 1; n <= 3; n++) begin
          it = mk_wr(addr + 32'(lo), n, 16'(lo));
          it.strb[0] = 4'(s);
          q.push_back(it);
          addr += 32'h10;
        end
      end
    end
    for (int sz = 0; sz < 2; sz++)
      for (int lo = 0; lo < 4; lo++) begin
        lanes = axi4_item::first_lanes(32'(lo), 3'(sz));
        for (int s = 0; s < 16; s++) begin
          if ((4'(s) & ~lanes) != 0) continue;
          it = mk_wr(addr + 32'(lo), 1, 16'h9, 3'(sz));
          it.strb[0] = 4'(s);
          q.push_back(it);
          addr += 32'h8;
        end
      end
    issue_all(q);
    settle();
    foreach (q[i]) check_wr_in_host(q[i]);
    `uvm_info("AXI_UNALIGNED", $sformatf("%0d unaligned / narrow writes", q.size()), UVM_LOW)
  endtask
endclass : pcie_axi_wr_unaligned_vseq

// =============================================================================
// AX-08 handshake rules
//   S_AXI: every AW / W relation (AW first, W first, same cycle, W long before
//   AW), long gaps between W beats, every BREADY / RREADY pattern;
//   M_AXI: slave that raises AWREADY / WREADY only when both VALIDs are there
//   (RDY_WAIT_BOTH) while the RC writes BAR0 (catches an AW/W inter-lock)
// =============================================================================
class pcie_axi_hs_vseq extends pcie_axi_dir_base_vseq;
  `uvm_object_utils(pcie_axi_hs_vseq)

  function new(string name = "pcie_axi_hs_vseq");
    super.new(name);
  endfunction

  task scenario();
    axi4_ready_e modes[4] = '{RDY_ALWAYS, RDY_RANDOM, RDY_AFTER_VALID, RDY_TOGGLE};
    axi4_aw_w_e  aww[4]   = '{AW_FIRST, W_FIRST, SAME_CYCLE, W_LONG_FIRST};
    axi4_item    it;
    axi4_item    q[$];
    bit [31:0]   d[];
    bit [31:0]   rq[$];
    pcie_rc_mem_rand_seq rs;
    for (int m = 0; m < 4; m++) begin
      acfg.s_cfg.bready_mode   = modes[m];
      acfg.s_cfg.rready_mode   = modes[(m + 1) % 4];
      acfg.s_cfg.ready_pct     = 30;
      acfg.s_cfg.ready_dly_max = 8;
      q.delete();
      for (int a = 0; a < 4; a++)
        for (int g = 0; g < 2; g++) begin
          it = mk_wr(32'h8000_6000 + 32'(m * 8 + a * 2 + g) * 32'h80, $urandom_range(1, 24), 16'(a));
          it.aw_w_mode  = aww[a];
          it.aw_w_gap   = $urandom_range(0, 8);
          it.w_gap_max  = g ? 12 : 0;
          it.addr_delay = $urandom_range(0, 3);
          q.push_back(it);
          it = mk_rd(32'h8000_6000 + 32'(m * 8 + a * 2 + g) * 32'h80, $urandom_range(1, 24), 16'(a + 4));
          q.push_back(it);
        end
      issue_all(q);
    end
    acfg.s_cfg.bready_mode = RDY_RANDOM;
    acfg.s_cfg.rready_mode = RDY_RANDOM;
    acfg.s_cfg.ready_pct   = 80;
    // ---- M_AXI slave waits for both AWVALID and WVALID ----
    acfg.m_cfg.aw_ready_mode = RDY_WAIT_BOTH;
    acfg.m_cfg.w_ready_mode  = RDY_WAIT_BOTH;
    for (int i = 0; i < 20; i++) begin
      d = new[$urandom_range(1, 16)];
      foreach (d[k]) d[k] = $urandom();
      rc_mem_wr(32'($urandom_range(0, 1024 - d.size())) * 4, d);
    end
    rc_mem_rd(32'h100, 16, rq);
    rs = pcie_rc_mem_rand_seq::type_id::create("rc_rand");
    rs.num_txn  = 40;
    rs.wait_pct = 100;
    fork
      rs.start(p_sequencer.link_seqr, this);
      begin
        q.delete();
        for (int i = 0; i < 16; i++) q.push_back(mk_wr(32'h8000_7000 + 32'(i) * 32'h40, $urandom_range(1, 16), 16'(i)));
        issue_all(q);
      end
    join
    settle();
    acfg.m_cfg.aw_ready_mode = RDY_RANDOM;
    acfg.m_cfg.w_ready_mode  = RDY_RANDOM;
  endtask
endclass : pcie_axi_hs_vseq

// =============================================================================
// AX-09 read burst sweep: arlen 0..255, CTRL.MRRS = 512B (128 DW segments)
// Checks: scoreboard, data vs Host memory, CNT_OB_RD_BURST = 256,
// CNT_OB_MRD = sum of ceil(n / 128), every MRd length from the MRd log
// =============================================================================
class pcie_axi_rd_burst_vseq extends pcie_axi_dir_base_vseq;
  `uvm_object_utils(pcie_axi_rd_burst_vseq)

  function new(string name = "pcie_axi_rd_burst_vseq");
    super.new(name);
  endfunction

  task scenario();
    axi4_item    q[$];
    int unsigned exp_len[$];
    int unsigned n_mrd = 0, first, off, rem;
    set_mrrs(3'd2);
    cnt_clear();
    first = p_sequencer.ob_sb.mrd_log.size();
    for (int unsigned n = 1; n <= 256; n++) begin
      off = $urandom_range(0, 1024 - n);
      q.push_back(mk_rd(32'hA020_0000 + 32'(n) * 32'h1000 + 32'(off) * 4, n, 16'(n % 8)));
      rem = n;
      while (rem != 0) begin
        exp_len.push_back((rem > 128) ? 128 : rem);
        rem -= exp_len[exp_len.size() - 1];
        n_mrd++;
      end
    end
    issue_all(q);
    settle();
    foreach (q[i]) check_rd_vs_host(q[i]);
    cnt_chk(pcie_axi_pkg::REG_CNT_OB_RD_BURST, 256, "CNT_OB_RD_BURST");
    cnt_chk(pcie_axi_pkg::REG_CNT_OB_MRD, n_mrd, "CNT_OB_MRD");
    chk(p_sequencer.ob_sb.mrd_log.size() - first == exp_len.size(), "AXI_RD_BURST",
        $sformatf("%0d MRd on the link, expected %0d", p_sequencer.ob_sb.mrd_log.size() - first, exp_len.size()));
    foreach (exp_len[i])
      if (first + i < p_sequencer.ob_sb.mrd_log.size())
        chk(p_sequencer.ob_sb.mrd_log[first + i].len == exp_len[i], "AXI_RD_BURST",
            $sformatf("MRd %0d length %0d, expected %0d", i, p_sequencer.ob_sb.mrd_log[first + i].len, exp_len[i]));
  endtask
endclass : pcie_axi_rd_burst_vseq

// =============================================================================
// AX-10 CTRL.MRRS: the Host first programs its Device Control MRRS to 1024B
// (CfgWr, reg 18 [14:12]); then CTRL.MRRS = 128B, 256B, 512B, 1024B. The MRd
// lengths of each read follow the value sampled at its AR; a change while a
// read is outstanding applies from the next AR (6.3). The bind SVA checks
// against the Host's value.
// =============================================================================
class pcie_axi_rd_mrrs_vseq extends pcie_axi_dir_base_vseq;
  `uvm_object_utils(pcie_axi_rd_mrrs_vseq)

  function new(string name = "pcie_axi_rd_mrrs_vseq");
    super.new(name);
  endfunction

  function void exp_segs(int unsigned n, int unsigned seg, ref int unsigned q[$]);
    while (n != 0) begin
      q.push_back((n > seg) ? seg : n);
      n -= q[q.size() - 1];
    end
  endfunction

  task check_log(int unsigned first, int unsigned exp[$], string what);
    int unsigned got = p_sequencer.ob_sb.mrd_log.size() - first;
    chk(got == exp.size(), "AXI_RD_MRRS", $sformatf("%s: %0d MRd, expected %0d", what, got, exp.size()));
    foreach (exp[i])
      if (first + i < p_sequencer.ob_sb.mrd_log.size())
        chk(p_sequencer.ob_sb.mrd_log[first + i].len == exp[i], "AXI_RD_MRRS",
            $sformatf("%s: MRd %0d length %0d, expected %0d", what, i, p_sequencer.ob_sb.mrd_log[first + i].len, exp[i]));
  endtask

  task scenario();
    axi4_item    r1, r2, r3;
    int unsigned exp[$];
    int unsigned first;
    int unsigned lens[3] = '{256, 100, 33};
    // every CTRL.MRRS encoding (4..7: 256 DW segments, 6.3 / R-6); the Host's
    // Device Control MRRS allows 4096B so that D-01 holds
    set_host_mrrs(3'd5);
    for (int m = 0; m < 8; m++) begin
      set_mrrs(3'(m));
      foreach (lens[l]) begin
        first = p_sequencer.ob_sb.mrd_log.size();
        exp.delete();
        exp_segs(lens[l], pcie_axi_reg_model::mrrs_seg_dw(3'(m)), exp);
        axi_read(r1, 32'hA030_0000 + 32'(m * 4 + l) * 32'h1000, lens[l], 16'(m));
        check_rd_vs_host(r1);
        check_log(first, exp, $sformatf("MRRS %0dB, %0d beats", 128 << m, lens[l]));
      end
    end
    // a change while a read is outstanding: the next AR uses the new value
    acfg.env_cfg.link_cfg.cpl_delay_min = 200;
    acfg.env_cfg.link_cfg.cpl_delay_max = 300;
    set_mrrs(3'd0);
    first = p_sequencer.ob_sb.mrd_log.size();
    axi_read(r1, 32'hA031_0000, 128, 16'h1, 3'd2, 0);
    clocks(30);
    set_mrrs(3'd2);
    axi_read(r2, 32'hA031_1000, 128, 16'h2, 3'd2, 0);
    clocks(30);
    set_mrrs(3'd1);
    axi_read(r3, 32'hA031_2000, 128, 16'h3, 3'd2, 0);
    wait_done(r1);
    wait_done(r2);
    wait_done(r3);
    acfg.env_cfg.link_cfg.cpl_delay_min = 2;
    acfg.env_cfg.link_cfg.cpl_delay_max = 40;
    exp.delete();
    exp_segs(128, 32, exp);
    exp_segs(128, 128, exp);
    exp_segs(128, 64, exp);
    check_log(first, exp, "CTRL.MRRS changed while reads are outstanding");
    check_rd_vs_host(r1);
    check_rd_vs_host(r2);
    check_rd_vs_host(r3);
    set_mrrs(acfg.mrrs_init);
  endtask
endclass : pcie_axi_rd_mrrs_vseq

// =============================================================================
// AX-11 the example of 6.8 with the directed Host (manual mode)
//   CTRL.MRRS = 128B, ARADDR 0x8001_2040 -> 0x1_2000_2040, 48 beats, ARID 3:
//   S0 = 32 DW (Tag 0), S1 = 16 DW (Tag 1); completions in the order
//   #1 Tag 0 16 DW (BC 128, LA 0x40), #2 Tag 1 16 DW (BC 64, LA 0x40),
//   #3 Tag 0 16 DW (BC 64, LA 0x00). After #2 the R channel stops at beat 16;
//   after #3 the burst completes. The test repeats the example, then a variant
//   where the later segment is completed entirely first.
// =============================================================================
class pcie_axi_rd_split_vseq extends pcie_axi_dir_base_vseq;
  `uvm_object_utils(pcie_axi_rd_split_vseq)

  function new(string name = "pcie_axi_rd_split_vseq");
    super.new(name);
    host_kind = 2;
  endfunction

  task one_round(int unsigned round);
    axi4_item     r;
    pcie_tlp_item s0, s1;
    bit [63:0]    p = 64'h1_2000_2040 + 64'(round) * 64'h1000;
    host_fill(p, 48, 32'h6800_0000 + 32'(round));
    axi_read(r, 32'h8001_2040 + 32'(round) * 32'h1000, 48, 16'h3, 3'd2, 0);
    ahost.get_mrd(s0);
    ahost.get_mrd(s1);
    if (s0 == null || s1 == null) return;
    chk(s0.addr == p && s0.len == 32 && s0.first_be == 4'hF && s0.last_be == 4'hF, "AXI_6_8",
        {"S0: ", s0.convert2string()});
    chk(s1.addr == p + 64'h80 && s1.len == 16 && s1.first_be == 4'hF && s1.last_be == 4'hF, "AXI_6_8",
        {"S1: ", s1.convert2string()});
    chk(s0.tag == 0 && s1.tag == 1, "AXI_6_8", $sformatf("tags %0d / %0d, expected 0 / 1", s0.tag, s1.tag));
    if (round == 0) begin
      ahost.cpl_chunks(s0, '{16});                // #1
      clocks(60);
      chk(r.data.size() == 16, "AXI_6_8", $sformatf("%0d R beats after completion #1, expected 16", r.data.size()));
      ahost.cpl_chunks(s1, '{16});                // #2: S1 complete, still waiting for S0
      clocks(80);
      chk(r.data.size() == 16, "AXI_6_8",
          $sformatf("%0d R beats after completion #2, expected 16 (R must wait for S0)", r.data.size()));
      ahost.cpl_chunks(s0, '{16}, 16);            // #3
    end else begin
      ahost.cpl_chunks(s1, '{8, 8});              // the later segment first, in two pieces
      clocks(60);
      chk(r.data.size() == 0, "AXI_6_8", $sformatf("%0d R beats before S0 arrived", r.data.size()));
      ahost.cpl_chunks(s0, '{16, 16});
    end
    wait_done(r);
    chk_rresp_all(r, 2'b00, "6.8 read");
    check_rd_vs_host(r);
  endtask

  task scenario();
    set_mrrs(3'd0);
    one_round(0);
    one_round(1);
    set_mrrs(acfg.mrrs_init);
  endtask
endclass : pcie_axi_rd_split_vseq

// =============================================================================
// AX-12 many reads outstanding: different and equal ARIDs, the segment table
// fills (OB_RSEG_MAX); AR back-pressure must be seen
// =============================================================================
class pcie_axi_rd_multi_id_vseq extends pcie_axi_dir_base_vseq;
  `uvm_object_utils(pcie_axi_rd_multi_id_vseq)

  function new(string name = "pcie_axi_rd_multi_id_vseq");
    super.new(name);
  endfunction

  task scenario();
    axi4_item    q[$];
    int unsigned bp = 0;
    bit          stop;
    virtual axi4_if sv = acfg.s_cfg.vif;
    acfg.s_cfg.max_rd_out = 32;
    acfg.env_cfg.link_cfg.cpl_delay_min = 60;
    acfg.env_cfg.link_cfg.cpl_delay_max = 250;
    set_mrrs(3'd0);
    fork
      begin
        while (!stop) begin
          @(sv.mon_cb);
          if (sv.mon_cb.arvalid === 1'b1 && sv.mon_cb.arready !== 1'b1) bp++;
        end
      end
    join_none
    for (int i = 0; i < 40; i++)
      q.push_back(mk_rd(32'h8000_8000 + 32'(i) * 32'h100, $urandom_range(1, 64),
                        16'((i % 3 == 0) ? 7 : $urandom_range(0, 5))));
    issue_all(q);
    stop = 1;
    foreach (q[i]) check_rd_vs_host(q[i]);
    chk(bp > 0, "AXI_MULTI_ID", "no AR back-pressure seen (segment table never full)");
    `uvm_info("AXI_MULTI_ID", $sformatf("40 reads, %0d cycles of AR back-pressure", bp), UVM_LOW)
    acfg.env_cfg.link_cfg.cpl_delay_min = 2;
    acfg.env_cfg.link_cfg.cpl_delay_max = 40;
    set_mrrs(acfg.mrrs_init);
  endtask
endclass : pcie_axi_rd_multi_id_vseq

// =============================================================================
// AX-13 RREADY low for a long time while reads and inbound traffic continue:
// the bridge stops issuing MRd when the reorder buffer is full (the MRd DWs
// issued while no R beat is accepted stay <= OB_RBUF_DW), cpl_ready stays 1
// (bind SVA), rx_ready stays 1 (link monitor check), inbound traffic flows
// =============================================================================
class pcie_axi_rd_backpressure_vseq extends pcie_axi_dir_base_vseq;
  `uvm_object_utils(pcie_axi_rd_backpressure_vseq)

  function new(string name = "pcie_axi_rd_backpressure_vseq");
    super.new(name);
  endfunction

  task scenario();
    axi4_item    q[$];
    int unsigned mrd_dw = 0, n_tgt = 0;
    bit          stop, rs_done;
    virtual pcie_req_if rv = acfg.env_cfg.req_cfg.vif;
    virtual pcie_tgt_if tv = acfg.env_cfg.tgt_cfg.vif;
    pcie_rc_mem_rand_seq rs;
    acfg.s_cfg.max_rd_out = 16;
    acfg.s_cfg.rready_mode = RDY_RANDOM;
    acfg.s_cfg.ready_pct   = 0;            // RREADY (and BREADY) stay 0
    for (int i = 0; i < 12; i++) q.push_back(mk_rd(32'hA040_0000 + 32'(i) * 32'h1000, 128, 16'(i % 4)));
    foreach (q[i]) axi_issue(q[i], 0);
    rs = pcie_rc_mem_rand_seq::type_id::create("rc_rand");
    rs.num_txn  = 60;
    rs.wait_pct = 100;
    fork
      begin
        // count MRd DWs issued and inbound target accesses while R is blocked
        while (!stop) begin
          @(rv.mon_cb);
          if (rv.mon_cb.req_valid === 1'b1 && rv.mon_cb.req_ready === 1'b1 && rv.mon_cb.req_wr !== 1'b1)
            mrd_dw += rv.mon_cb.req_len;
          if (tv.mon_cb.wr_valid === 1'b1 && tv.mon_cb.wr_ready === 1'b1) n_tgt++;
          if (tv.mon_cb.rd_valid === 1'b1 && tv.mon_cb.rd_ready === 1'b1) n_tgt++;
        end
      end
      begin
        rs.start(p_sequencer.link_seqr, this);
        rs_done = 1;
      end
    join_none
    clocks(3000);
    stop = 1;
    chk(mrd_dw <= acfg.ob_rbuf_dw, "AXI_RD_BP",
        $sformatf("%0d MRd DWs issued while RREADY was 0, reorder buffer is %0d DW", mrd_dw, acfg.ob_rbuf_dw));
    chk(mrd_dw >= acfg.ob_rbuf_dw / 2, "AXI_RD_BP", $sformatf("only %0d MRd DWs issued while RREADY was 0", mrd_dw));
    chk(n_tgt > 0, "AXI_RD_BP", "no inbound target access while the S_AXI reads were blocked");
    foreach (q[i]) chk(!q[i].done, "AXI_RD_BP", "a read completed while RREADY was 0");
    `uvm_info("AXI_RD_BP", $sformatf("RREADY = 0: %0d MRd DWs issued, %0d inbound target accesses", mrd_dw, n_tgt), UVM_LOW)
    acfg.s_cfg.ready_pct = 80;
    foreach (q[i]) wait_done(q[i]);
    while (!rs_done) clocks(1);     // (wait fork would also wait for the Host model)
    foreach (q[i]) check_rd_vs_host(q[i]);
  endtask
endclass : pcie_axi_rd_backpressure_vseq

// =============================================================================
// AX-14 unaligned / narrow reads: araddr[1:0] = 1..3 with 1..4 beats, single
// beat size 0 / 1 at every offset; RDATA compared on the valid lanes only
// =============================================================================
class pcie_axi_rd_unaligned_vseq extends pcie_axi_dir_base_vseq;
  `uvm_object_utils(pcie_axi_rd_unaligned_vseq)

  function new(string name = "pcie_axi_rd_unaligned_vseq");
    super.new(name);
  endfunction

  task scenario();
    axi4_item  q[$];
    bit [31:0] addr = 32'h9000_1000;
    for (int lo = 0; lo < 4; lo++)
      for (int n = 1; n <= 4; n++) begin
        q.push_back(mk_rd(addr + 32'(lo), n, 16'(lo)));
        addr += 32'h20;
      end
    for (int sz = 0; sz < 2; sz++)
      for (int lo = 0; lo < 4; lo++) begin
        q.push_back(mk_rd(addr + 32'(lo), 1, 16'h8, 3'(sz)));
        addr += 32'h8;
      end
    // narrow reads at the last byte of a page (Lower Address 0x7F)
    q.push_back(mk_rd(32'h9000_1FFF, 1, 16'h9, 3'd0));
    q.push_back(mk_rd(32'h9000_1FFE, 1, 16'h9, 3'd1));
    issue_all(q);
    foreach (q[i]) check_rd_vs_host(q[i]);
  endtask
endclass : pcie_axi_rd_unaligned_vseq

// =============================================================================
// AX-15 early B ordering (O-3): a read of the same address 0, 1, N cycles after
// the B always returns the new data, while the MWr wait long inside the TL
// (few PH / PD credits, low tx_ready probability - set by the test)
// =============================================================================
class pcie_axi_wr_then_rd_vseq extends pcie_axi_dir_base_vseq;
  `uvm_object_utils(pcie_axi_wr_then_rd_vseq)

  function new(string name = "pcie_axi_wr_then_rd_vseq");
    super.new(name);
  endfunction

  task scenario();
    axi4_item    w, r;
    int unsigned gaps[6] = '{0, 1, 2, 5, 10, 40};
    bit [31:0]   m;
    bit [31:0]   a;
    for (int it = 0; it < 48; it++) begin
      a = 32'h8000_A000 + 32'(it % 6) * 32'h40;
      w = mk_wr(a, $urandom_range(1, 16), 16'(it % 4));
      w.addr_delay = 0;
      axi_issue(w);
      clocks(gaps[it % 6]);
      r = mk_rd(a, w.beats(), 16'(it % 4 + 4));
      r.addr_delay = 0;
      axi_issue(r);
      chk_bresp(w, 2'b00, "write before the read");
      for (int k = 0; k < w.beats() && k < r.data.size(); k++) begin
        m = pcie_axi_reg_model::bmask(w.strb[k] & w.lanes(k));
        chk((r.data[k] & m) == (w.data[k] & m), "AXI_O3",
            $sformatf("read %0d cycles after B, beat %0d: %08h, written %08h (strb %b) - early B ordering (O-3)",
                      gaps[it % 6], k, r.data[k], w.data[k], w.strb[k]));
      end
    end
    // D-11(a) early B: with the link TX held the MWr cannot leave the device,
    // the B must still arrive (5.5: B once the last segment is handed to the TL)
    begin
      pcie_adv_link_driver d = pcie_adv_link_driver::inst;
      int unsigned         n0;
      settle();
      n0 = p_sequencer.ob_sb.mwr_log.size();
      d.hold_tx(1);
      w = mk_wr(32'h8000_A400, 16, 16'h9);
      axi_issue(w);
      chk_bresp(w, 2'b00, "write with the link TX held");
      chk(p_sequencer.ob_sb.mwr_log.size() == n0, "AXI_O3",
          "the MWr reached the link before the B although the link TX was held (early B, D-11a)");
      d.hold_tx(0);
      settle();
      chk(p_sequencer.ob_sb.mwr_log.size() == n0 + 1, "AXI_O3",
          $sformatf("%0d MWr after releasing the link TX, expected 1", p_sequencer.ob_sb.mwr_log.size() - n0));
      check_wr_in_host(w);
    end
  endtask
endclass : pcie_axi_wr_then_rd_vseq

// =============================================================================
// AX-16 ATU: first / last page of every window (3DW and 4DW addresses);
// overlapping windows (lowest number wins); disabled window and a window with
// AXI_LIMIT < AXI_BASE (miss, DECERR); a window updated with
// "clear EN -> change -> set EN" while traffic runs through the others
// =============================================================================
class pcie_axi_atu_vseq extends pcie_axi_dir_base_vseq;
  `uvm_object_utils(pcie_axi_atu_vseq)

  function new(string name = "pcie_axi_atu_vseq");
    super.new(name);
  endfunction

  task program_win(int unsigned n, bit en, bit [31:0] b, bit [31:0] l, bit [63:0] pb);
    pcie_axi_atu_seq s = pcie_axi_atu_seq::type_id::create("atu");
    s.n   = n;
    s.win = pcie_axi_atu_win::type_id::create("win");
    s.win.set(en, b, l, pb);
    s.start(p_sequencer.apb_seqr, this);
  endtask

  // write + read; expected response from the register model's translation
  task wr_rd_auto(bit [31:0] a, int unsigned n);
    bit [63:0] p;
    int        idx;
    wr_rd(a, n, rm.translate(a, p, idx) ? 2'b00 : 2'b11);
  endtask

  task wr_rd(bit [31:0] a, int unsigned n, bit [1:0] exp);
    axi4_item w, r;
    axi_write(w, a, n, 16'h1);
    axi_read(r, a, n, 16'h2);
    chk_bresp(w, exp, $sformatf("write %08h", a));
    chk_rresp_all(r, exp, $sformatf("read %08h", a));
  endtask

  task scenario();
    axi4_item  q[$];
    bit [31:0] lo, hi;
    // ---- first / last page of every window ----
    for (int n = 0; n < acfg.atu_num; n++) begin
      lo = acfg.atu_init[n].axi_base;
      hi = acfg.atu_init[n].axi_limit;
      wr_rd(lo, 16, 2'b00);
      wr_rd({hi[31:12], 12'hFC0}, 16, 2'b00);
      wr_rd({hi[31:12], 12'hFFC}, 1, 2'b00);
      wr_rd_auto({lo[31:12], 12'h000} - 32'h4, 1);         // the DW just below the window
      wr_rd_auto({hi[31:12], 12'hFFC} + 32'h4, 1);         // the DW just above it
    end
    // ---- overlapping windows: w2 over the upper half of w0, w0 wins ----
    program_win(2, 1, 32'h8000_8000, 32'h8000_FFFF, 64'h0000_0000_5000_0000);
    wr_rd(32'h8000_8100, 8, 2'b00);
    wr_rd(32'h8000_FF00, 8, 2'b00);
    // ---- disabled window ----
    program_win(2, 0, 32'h9000_0000, 32'h9000_3FFF, 64'h0000_0000_4000_0000);
    wr_rd(32'h9000_0000, 4, 2'b11);
    // ---- AXI_LIMIT < AXI_BASE never hits ----
    program_win(2, 1, 32'h9000_3000, 32'h9000_0000, 64'h0000_0000_4000_0000);
    wr_rd(32'h9000_3000, 4, 2'b11);
    wr_rd(32'h9000_0000, 4, 2'b11);
    program_win(2, 1, 32'h9000_0000, 32'h9000_3FFF, 64'h0000_0000_4000_0000);
    wr_rd(32'h9000_0000, 4, 2'b00);
    // ---- update w3 while traffic runs through w0 / w1 ----
    fork
      begin
        for (int i = 0; i < 40; i++) begin
          q.push_back(mk_wr(32'h8000_C000 + 32'(i) * 32'h40, $urandom_range(1, 16), 16'(i % 4)));
          q.push_back(mk_rd(32'h8001_C000 + 32'(i) * 32'h40, $urandom_range(1, 16), 16'(i % 4)));
        end
        issue_all(q);
      end
      begin
        clocks(50);
        program_win(3, 1, 32'hB000_0000, 32'hB000_FFFF, 64'hFEDC_BA98_7654_0000);
        clocks(50);
        program_win(3, 1, 32'hA000_0000, 32'hA0FF_FFFF, 64'h0000_0002_0000_0000);
      end
    join
    wr_rd(32'hA000_0040, 8, 2'b00);
    // a PCIe base with every high address bit range in use ([63:36] included)
    program_win(3, 1, 32'hB000_0000, 32'hB000_FFFF, 64'hFEDC_BA98_7654_0000);
    wr_rd(32'hB000_0040, 8, 2'b00);
    wr_rd(32'hB000_FFC0, 16, 2'b00);
    wr_rd(32'hA000_0040, 8, 2'b11);
    settle();
    foreach (q[i]) if (q[i].dir == AXI_WRITE) check_wr_in_host(q[i]);
  endtask
endclass : pcie_axi_atu_vseq

// =============================================================================
// AX-17 4KB boundary: bursts ending exactly at 4KB and starting at a page;
// 0xFFE / len 0 and 0xFF2 / len 3 (4.2, read and write); single narrow beat on
// the last byte of a page; translated page differs from the AXI page (w1, w3)
// =============================================================================
class pcie_axi_4k_vseq extends pcie_axi_dir_base_vseq;
  `uvm_object_utils(pcie_axi_4k_vseq)

  function new(string name = "pcie_axi_4k_vseq");
    super.new(name);
  endfunction

  task scenario();
    axi4_item  q[$];
    bit [31:0] pages[3] = '{32'h8000_3000, 32'h8001_5000, 32'hA012_3000};
    foreach (pages[i]) begin
      q.push_back(mk_wr(pages[i] + 32'hC00, 256, 16'h1));      // ends at the 4KB boundary
      q.push_back(mk_wr(pages[i] + 32'h1000, 256, 16'h2));     // starts at a page
      q.push_back(mk_wr(pages[i] + 32'h2FFE, 1, 16'h3));       // 0xFFE, len 0
      q.push_back(mk_wr(pages[i] + 32'h3FF2, 4, 16'h4));       // 0xFF2, len 3
      q.push_back(mk_wr(pages[i] + 32'h4FFF, 1, 16'h5, 3'd0)); // last byte, narrow
      q.push_back(mk_wr(pages[i] + 32'h5FFE, 1, 16'h5, 3'd1)); // last halfword, narrow
      q.push_back(mk_wr(pages[i] + 32'h6FFC, 1, 16'h6));       // last DW
    end
    issue_all(q);
    settle();
    foreach (q[i]) check_wr_in_host(q[i]);
    q.delete();
    foreach (pages[i]) begin
      q.push_back(mk_rd(pages[i] + 32'hC00, 256, 16'h1));
      q.push_back(mk_rd(pages[i] + 32'h1000, 256, 16'h2));
      q.push_back(mk_rd(pages[i] + 32'h2FFE, 1, 16'h3));
      q.push_back(mk_rd(pages[i] + 32'h3FF2, 4, 16'h4));
      q.push_back(mk_rd(pages[i] + 32'h4FFF, 1, 16'h5, 3'd0));
      q.push_back(mk_rd(pages[i] + 32'h5FFE, 1, 16'h5, 3'd1));
      q.push_back(mk_rd(pages[i] + 32'h6FFC, 1, 16'h6));
    end
    issue_all(q);
    foreach (q[i]) check_rd_vs_host(q[i]);
  endtask
endclass : pcie_axi_4k_vseq

// =============================================================================
// AX-18 inbound writes: RC writes BAR0 with many Lengths / byte enables
// (zero-length write = BE 0000, sparse 1-DW BE, contiguous multi-DW BE), the
// M_AXI slave's AWREADY is slow. BE 0000 DWs never reach M_AXI; the TL and
// inbound scoreboards check address / data / strobes / IB_WR_MAX; the RC reads
// everything back. CNT_IB_WR = number of DWs with BE != 0.
// =============================================================================
class pcie_axi_ib_wr_vseq extends pcie_axi_dir_base_vseq;
  `uvm_object_utils(pcie_axi_ib_wr_vseq)

  function new(string name = "pcie_axi_ib_wr_vseq");
    super.new(name);
  endfunction

  task scenario();
    bit [31:0]   d[];
    bit [31:0]   rq[$];
    bit [3:0]    f_ok[4] = '{4'hF, 4'hE, 4'hC, 4'h8};
    bit [3:0]    l_ok[4] = '{4'hF, 4'h7, 4'h3, 4'h1};
    int unsigned n_dw = 0, len;
    bit [3:0]    fbe, lbe;
    bit [31:0]   off;
    acfg.m_cfg.aw_ready_pct = 10;
    acfg.m_cfg.b_lat_max    = 20;
    cnt_clear();
    // 1-DW writes with every BE (0000 = zero-length write, dropped by the bridge)
    for (int b = 0; b < 16; b++) begin
      d = new[1];
      d[0] = $urandom();
      rc_mem_wr(32'h200 + 32'(b) * 4, d, 4'(b));
      if (b != 0) n_dw++;
    end
    // multi-DW writes, contiguous BE
    for (int i = 0; i < 24; i++) begin
      len = (i < 4) ? i + 2 : $urandom_range(2, 64);
      fbe = f_ok[$urandom_range(0, 3)];
      lbe = l_ok[$urandom_range(0, 3)];
      off = 32'($urandom_range(0, 1024 - len)) * 4;
      d = new[len];
      foreach (d[k]) d[k] = $urandom();
      rc_mem_wr(off, d, fbe, lbe);
      n_dw += len;
    end
    // read everything back (TL scoreboard compares with its shadow)
    rc_mem_rd(32'h0, 256, rq);
    rc_mem_rd(32'h400, 256, rq);
    rc_mem_rd(32'h800, 256, rq);
    rc_mem_rd(32'hC00, 256, rq);
    settle();
    cnt_chk(pcie_axi_pkg::REG_CNT_IB_WR, n_dw, "CNT_IB_WR");
    acfg.m_cfg.aw_ready_pct = 80;
    acfg.m_cfg.b_lat_max    = 8;
  endtask
endclass : pcie_axi_ib_wr_vseq

// =============================================================================
// AX-19 inbound reads: long reads across MPS boundaries, byte reads, a
// zero-length read, random R latency of the slave. Every tgt_rd is one full-DW
// M_AXI read: CNT_IB_RD = number of DWs read (a zero-length read counts 1).
// =============================================================================
class pcie_axi_ib_rd_vseq extends pcie_axi_dir_base_vseq;
  `uvm_object_utils(pcie_axi_ib_rd_vseq)

  function new(string name = "pcie_axi_ib_rd_vseq");
    super.new(name);
  endfunction

  task scenario();
    bit [31:0]   rq[$];
    int unsigned n_dw = 0;
    acfg.m_cfg.r_lat_min = 1;
    acfg.m_cfg.r_lat_max = 40;
    cnt_clear();
    rc_mem_rd(32'h104, 128, rq);   n_dw += 128;     // crosses the 256B MPS boundaries
    rc_mem_rd(32'h0,   256, rq);   n_dw += 256;
    rc_mem_rd(32'h3C0, 100, rq);   n_dw += 100;
    for (int b = 0; b < 4; b++) begin               // byte reads
      rc_mem_rd(32'h500 + 32'(b) * 4, 1, rq, 4'(1 << b), 4'h0);
      n_dw++;
    end
    rc_mem_rd(32'h600, 1, rq, 4'h0, 4'h0);  n_dw++; // zero-length read
    rc_mem_rd(32'h604, 2, rq, 4'h8, 4'h1);  n_dw += 2;
    for (int i = 0; i < 20; i++) begin              // several reads in flight
      rc_mem_rd(32'($urandom_range(0, 1000)) * 4, $urandom_range(1, 24), rq, 4'hF, 4'hF, 0);
    end
    settle();
    // 10.1 STATUS.IB_IDLE = 0 while an M_AXI read waits for R (slow slave)
    begin
      bit [31:0] st;
      acfg.m_cfg.r_lat_min = 300;
      acfg.m_cfg.r_lat_max = 300;
      rc_mem_rd(32'h700, 1, rq, 4'hF, 4'h0, 0);
      clocks(150);
      apb_rd(pcie_axi_pkg::REG_STATUS, st);
      chk(!st[9], "AXI_IB_RD", $sformatf("STATUS = %08h: IB_IDLE = 1 with an M_AXI read outstanding", st));
      acfg.m_cfg.r_lat_min = 1;
      settle();
    end
    `uvm_info("AXI_IB_RD", $sformatf("%0d DWs read by the directed part", n_dw), UVM_LOW)
    acfg.m_cfg.r_lat_max = 8;
  endtask
endclass : pcie_axi_ib_rd_vseq

// =============================================================================
// AX-20 inbound ordering (O-11 / O-12)
//   group 1: MWr immediately followed by an MRd of the same DWs; the slave's
//            AWREADY is very slow and its B late: the read must return the new
//            data (rule IB-1, checked by the inbound scoreboard and by the TL
//            scoreboard's data check)
//   group 2: long MRd outstanding while the RC keeps writing: writes are not
//            blocked by reads, reads are not starved
// =============================================================================
class pcie_axi_ib_order_vseq extends pcie_axi_dir_base_vseq;
  `uvm_object_utils(pcie_axi_ib_order_vseq)

  function new(string name = "pcie_axi_ib_order_vseq");
    super.new(name);
  endfunction

  task scenario();
    bit [31:0]   d[];
    bit [31:0]   rq[$];
    bit [31:0]   off;
    acfg.m_cfg.aw_ready_pct = 5;
    acfg.m_cfg.b_lat_min    = 30;
    acfg.m_cfg.b_lat_max    = 60;
    for (int i = 0; i < 16; i++) begin
      off = 32'($urandom_range(0, 1000)) * 4;
      d = new[$urandom_range(1, 4)];
      foreach (d[k]) d[k] = $urandom();
      rc_mem_wr(off, d);
      rc_mem_rd(off, d.size(), rq);
      foreach (d[k])
        chk(k < rq.size() && rq[k] == d[k], "AXI_IB_ORDER",
            $sformatf("read after write, DW %0d at BAR offset %h: %08h, written %08h (rule IB-1)", k, off + 4 * k,
                      (k < rq.size()) ? rq[k] : 32'h0, d[k]));
    end
    // group 2: reads in flight while the RC keeps writing
    acfg.m_cfg.aw_ready_pct = 60;
    acfg.m_cfg.b_lat_min    = 1;
    acfg.m_cfg.b_lat_max    = 10;
    acfg.m_cfg.r_lat_min    = 20;
    acfg.m_cfg.r_lat_max    = 60;
    for (int i = 0; i < 12; i++) begin
      rc_mem_rd(32'($urandom_range(0, 768)) * 4, 256, rq, 4'hF, 4'hF, 0);
      for (int k = 0; k < 4; k++) begin
        d = new[$urandom_range(1, 8)];
        foreach (d[j]) d[j] = $urandom();
        rc_mem_wr(32'($urandom_range(0, 1000)) * 4, d);
      end
    end
    settle();
    acfg.m_cfg.aw_ready_pct = 80;
    acfg.m_cfg.r_lat_min    = 1;
    acfg.m_cfg.r_lat_max    = 8;
  endtask
endclass : pcie_axi_ib_order_vseq

// =============================================================================
// AX-21 IB_AXI_ATTR: M_AXI AxPROT / AxCACHE follow IB_AXI_ATTR (reset value
// non-secure 010 / 0000, then several programmed values); the inbound
// scoreboard compares every AW / AR
// =============================================================================
class pcie_axi_ib_attr_vseq extends pcie_axi_dir_base_vseq;
  `uvm_object_utils(pcie_axi_ib_attr_vseq)

  function new(string name = "pcie_axi_ib_attr_vseq");
    super.new(name);
  endfunction

  task scenario();
    bit [7:0]  vals[8] = '{8'h02, 8'h00, 8'h07, 8'hF5, 8'h32, 8'hA1, 8'h06, 8'h02};
    bit [31:0] d[];
    bit [31:0] rq[$];
    foreach (vals[i]) begin
      apb_wr(pcie_axi_pkg::REG_IB_AXI_ATTR, {24'h0, vals[i]});
      apb_chk(pcie_axi_pkg::REG_IB_AXI_ATTR, {24'h0, vals[i] & 8'hF7});
      d = new[4];
      foreach (d[k]) d[k] = $urandom();
      rc_mem_wr(32'h40 * i, d);
      rc_mem_rd(32'h40 * i, 4, rq);
      settle(20);
    end
  endtask
endclass : pcie_axi_ib_attr_vseq

// AX-04: the sweep of AX-03 after the Host set MPS to 128B
class pcie_axi_wr_mps128_vseq extends pcie_axi_wr_burst_vseq;
  `uvm_object_utils(pcie_axi_wr_mps128_vseq)
  function new(string name = "pcie_axi_wr_mps128_vseq");
    super.new(name);
    host_mps = 3'd0;
  endfunction
endclass : pcie_axi_wr_mps128_vseq
