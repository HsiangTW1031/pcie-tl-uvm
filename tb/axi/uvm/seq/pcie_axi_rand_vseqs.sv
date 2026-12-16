// =============================================================================
// pcie_axi_rand_vseqs.sv
// Virtual sequences of the random / stress tests AX-50 .. AX-55
// (docs/stage2_axi_bridge.md 12.7). The scoreboards do all the checking; the
// sequences generate the traffic, vary the back-pressure of every channel and
// inject the errors / link downs.
// =============================================================================

class pcie_axi_rand_base_vseq extends pcie_axi_err_base_vseq;
  `uvm_object_utils(pcie_axi_rand_base_vseq)

  // AXI windows used by the random outbound traffic (inside the ATU windows)
  bit [31:0]   win_lo[$];
  bit [31:0]   win_hi[$];
  int unsigned ob_txn    = 300;
  int unsigned ob_batch  = 24;
  int unsigned ob_maxlen = 128;
  int unsigned wr_pct    = 50;
  int unsigned lock_pct  = 10;
  int unsigned miss_pct  = 0;      // AX-54: address without a window
  int unsigned unsup_pct = 0;      // AX-54: FIXED / WRAP / multi-beat narrow
  int unsigned hot_pct   = 15;     // bursts into a 512B hot region (same DWs read / written)
  int unsigned n_ob_wr, n_ob_rd, n_ob_err_bursts;
  bit          ob_done;

  function new(string name = "pcie_axi_rand_base_vseq");
    super.new(name);
    allow_either = 0;
    win_lo = '{32'h8000_0000, 32'h8001_0000, 32'h9000_0000, 32'hA000_0000};
    win_hi = '{32'h8000_FFFF, 32'h8001_FFFF, 32'h9000_3FFF, 32'hA003_FFFF};
  endfunction

  // one random burst (legal unless miss_pct / unsup_pct say otherwise)
  function axi4_item rand_item(int unsigned n);
    axi4_item    it;
    int unsigned w, len, sz, nbytes, r;
    bit [31:0]   a, page_end;
    bit [1:0]    burst = 2'b01;
    bit [31:0]   nb;
    axi4_dir_e   dir = ($urandom_range(1, 100) <= wr_pct) ? AXI_WRITE : AXI_READ;
    w   = $urandom_range(0, win_lo.size() - 1);
    sz  = ($urandom_range(1, 100) <= 10) ? $urandom_range(0, 1) : 2;
    len = (sz < 2) ? 1 : (($urandom_range(1, 100) <= 30) ? $urandom_range(1, 4) : $urandom_range(1, ob_maxlen));
    a   = win_lo[w] + ($urandom() % (win_hi[w] - win_lo[w] + 1));
    if ($urandom_range(1, 100) <= hot_pct) begin
      a = 32'h8001_0F00 + ($urandom() % 32'h200);                 // crosses the w1 page at 0x8001_1000
      if (sz == 2 && len > 64) len = $urandom_range(1, 64);
    end
    r   = $urandom_range(1, 100);
    if (r <= miss_pct) begin
      a = 32'h7000_0000 + ($urandom() % 32'h0010_0000);
    end else if (r <= miss_pct + unsup_pct) begin
      case ($urandom_range(0, 2))
        0: burst = 2'b00;                                         // FIXED
        1: begin burst = 2'b10; len = 4; a[3:0] = 4'h0; sz = 2; end // WRAP 4 x 4B
        default: begin sz = $urandom_range(0, 1); len = $urandom_range(2, 4); end   // multi-beat narrow
      endcase
    end
    if (sz == 2) begin
      page_end = {a[31:12], 12'hFFF};
      nbytes   = len * 4;
      if (({a[31:2], 2'b00} + nbytes - 1) > page_end) a = page_end - nbytes + 1;
    end else begin
      a[1:0] = 2'($urandom_range(0, 3)) & ((sz == 1) ? 2'b10 : 2'b11);
      if (len > 1) a[4:2] = 3'b000;                               // keep a narrow burst in its page
    end
    // IDs over the whole S_AXI_ID_W range (the ID MSBs must be returned too)
    it = axi4_base_seq::mk(dir, 16'($urandom_range(0, (1 << acfg.s_axi_id_w) - 1)), a, len - 1, 3'(sz), burst);
    nb = 32'd1 << sz;
    if (dir == AXI_WRITE) begin
      foreach (it.strb[k]) begin
        bit [3:0] ln = (sz < 2) ? axi4_item::first_lanes(a + 32'(k) * nb, 3'(sz)) : it.lanes(k);
        it.strb[k] = ($urandom_range(1, 100) <= 30) ? (4'($urandom_range(0, 15)) & ln) : ln;
      end
    end
    it.lock = ($urandom_range(1, 100) <= lock_pct);
    return it;
  endfunction

  // random ready patterns of the S_AXI master (B / R) and the M_AXI slave
  function void rand_ready();
    axi4_ready_e m[4] = '{RDY_ALWAYS, RDY_RANDOM, RDY_AFTER_VALID, RDY_TOGGLE};
    acfg.s_cfg.bready_mode   = m[$urandom_range(0, 3)];
    acfg.s_cfg.rready_mode   = m[$urandom_range(0, 3)];
    acfg.s_cfg.ready_pct     = $urandom_range(30, 100);
    acfg.s_cfg.ready_dly_max = $urandom_range(0, 8);
    acfg.m_cfg.aw_ready_pct  = $urandom_range(20, 100);
    acfg.m_cfg.w_ready_pct   = $urandom_range(20, 100);
    acfg.m_cfg.ar_ready_pct  = $urandom_range(20, 100);
    acfg.m_cfg.b_lat_max     = $urandom_range(1, 30);
    acfg.m_cfg.r_lat_max     = $urandom_range(1, 40);
    acfg.m_cfg.r_gap_max     = $urandom_range(0, 3);
  endfunction

  function void ready_default();
    acfg.s_cfg.bready_mode   = RDY_RANDOM;
    acfg.s_cfg.rready_mode   = RDY_RANDOM;
    acfg.s_cfg.ready_pct     = 80;
    acfg.s_cfg.ready_dly_max = 4;
    acfg.m_cfg.aw_ready_pct  = 80;
    acfg.m_cfg.w_ready_pct   = 80;
    acfg.m_cfg.ar_ready_pct  = 80;
    acfg.m_cfg.b_lat_max     = 8;
    acfg.m_cfg.r_lat_max     = 8;
    acfg.m_cfg.r_gap_max     = 0;
  endfunction

  // AX-50 traffic: ob_txn bursts in batches, new back-pressure per batch
  task ob_traffic();
    axi4_item q[$];
    int unsigned n = 0;
    ob_done = 0;
    while (n < ob_txn) begin
      q.delete();
      rand_ready();
      for (int i = 0; i < ob_batch && n < ob_txn; i++, n++) q.push_back(rand_item(n));
      issue_all(q);
      foreach (q[i]) begin
        if (q[i].dir == AXI_WRITE) n_ob_wr++;
        else                       n_ob_rd++;
        if (!q[i].is_okay()) n_ob_err_bursts++;
      end
    end
    ready_default();
    ob_done = 1;
  endtask

  task ib_traffic(int unsigned n, int unsigned wait_pct = 30);
    pcie_rc_mem_rand_seq rs = pcie_rc_mem_rand_seq::type_id::create("rc_rand");
    rs.num_txn  = n;
    rs.wait_pct = wait_pct;
    rs.start(p_sequencer.link_seqr, this);
  endtask

  // RC configuration reads (the TL scoreboard checks the values)
  task cfg_reads(int unsigned n);
    bit [9:0]  regs[6] = '{10'd0, 10'd1, 10'd2, 10'd4, 10'd18, 10'd26};
    bit [31:0] v;
    for (int i = 0; i < n; i++) begin
      clocks($urandom_range(20, 400));
      rc_cfg_rd(regs[$urandom_range(0, 5)], v);
    end
  endtask

  task report_ob();
    `uvm_info("AXI_RAND", $sformatf("outbound: %0d writes, %0d reads, %0d bursts with an error response",
                                    n_ob_wr, n_ob_rd, n_ob_err_bursts), UVM_LOW)
  endtask
endclass : pcie_axi_rand_base_vseq

// =============================================================================
// AX-50 random legal outbound bursts with random back-pressure
// =============================================================================
class pcie_axi_ob_rand_vseq extends pcie_axi_rand_base_vseq;
  `uvm_object_utils(pcie_axi_ob_rand_vseq)

  function new(string name = "pcie_axi_ob_rand_vseq");
    super.new(name);
  endfunction

  task scenario();
    cnt_clear();
    ob_traffic();
    settle();
    cnt_chk(pcie_axi_pkg::REG_CNT_OB_WR_BURST, n_ob_wr, "CNT_OB_WR_BURST");
    cnt_chk(pcie_axi_pkg::REG_CNT_OB_RD_BURST, n_ob_rd, "CNT_OB_RD_BURST");
    cnt_chk(pcie_axi_pkg::REG_CNT_ERR, 0, "CNT_ERR");
    chk(n_ob_err_bursts == 0, "AXI_RAND", $sformatf("%0d legal bursts with an error response", n_ob_err_bursts));
    report_ob();
  endtask
endclass : pcie_axi_ob_rand_vseq

// =============================================================================
// AX-51 random inbound traffic (pcie_rc_mem_rand_seq), random M_AXI slave delays
// =============================================================================
class pcie_axi_ib_rand_vseq extends pcie_axi_rand_base_vseq;
  `uvm_object_utils(pcie_axi_ib_rand_vseq)

  function new(string name = "pcie_axi_ib_rand_vseq");
    super.new(name);
  endfunction

  task scenario();
    for (int i = 0; i < 4; i++) begin
      rand_ready();
      ib_traffic(100, (i % 2 == 0) ? 20 : 80);
    end
    ready_default();
    settle();
  endtask
endclass : pcie_axi_ib_rand_vseq

// =============================================================================
// AX-52 AX-50 and AX-51 at the same time, plus RC configuration reads
// =============================================================================
class pcie_axi_mixed_rand_vseq extends pcie_axi_rand_base_vseq;
  `uvm_object_utils(pcie_axi_mixed_rand_vseq)

  function new(string name = "pcie_axi_mixed_rand_vseq");
    super.new(name);
  endfunction

  task scenario();
    cnt_clear();
    fork
      ob_traffic();
      ib_traffic(300);
      cfg_reads(25);
    join
    settle();
    cnt_chk(pcie_axi_pkg::REG_CNT_ERR, 0, "CNT_ERR");
    report_ob();
  endtask
endclass : pcie_axi_mixed_rand_vseq

// =============================================================================
// AX-53 few P / NP credits from the RC, low tx_ready, long completion delays
// (test configure()): back-pressure all the way to AXI, no deadlock
// =============================================================================
class pcie_axi_fc_stress_vseq extends pcie_axi_rand_base_vseq;
  `uvm_object_utils(pcie_axi_fc_stress_vseq)

  function new(string name = "pcie_axi_fc_stress_vseq");
    super.new(name);
    ob_txn = 120;
  endfunction

  task scenario();
    int unsigned n_req_bp = 0, n_aw_bp = 0, n_ar_bp = 0;
    bit          stop;
    virtual pcie_req_if rv = acfg.env_cfg.req_cfg.vif;
    virtual axi4_if     sv = acfg.s_cfg.vif;
    acfg.env_cfg.link_cfg.cpl_delay_min = 50;
    acfg.env_cfg.link_cfg.cpl_delay_max = 300;
    fork
      begin
        while (!stop) begin
          @(rv.mon_cb);
          if (rv.mon_cb.req_valid === 1'b1 && rv.mon_cb.req_ready !== 1'b1) n_req_bp++;
          if (sv.mon_cb.awvalid === 1'b1 && sv.mon_cb.awready !== 1'b1) n_aw_bp++;
          if (sv.mon_cb.arvalid === 1'b1 && sv.mon_cb.arready !== 1'b1) n_ar_bp++;
        end
      end
    join_none
    fork
      ob_traffic();
      ib_traffic(80, 20);
    join
    stop = 1;
    settle();
    `uvm_info("AXI_FC_STRESS", $sformatf("back-pressure cycles: req_ready %0d, AWREADY %0d, ARREADY %0d",
                                         n_req_bp, n_aw_bp, n_ar_bp), UVM_LOW)
    chk(n_req_bp > 0, "AXI_FC_STRESS", "the TL never back-pressured a request");
    chk(n_aw_bp + n_ar_bp > 0, "AXI_FC_STRESS", "no back-pressure reached S_AXI");
    report_ob();
    acfg.env_cfg.link_cfg.cpl_delay_min = 2;
    acfg.env_cfg.link_cfg.cpl_delay_max = 40;
  endtask
endclass : pcie_axi_fc_stress_vseq

// =============================================================================
// AX-54 AX-50 with errors mixed in: Host UR window, poisoned and dropped
// completions (completion timeout range 0010), ATU misses, unsupported bursts
// =============================================================================
class pcie_axi_err_rand_vseq extends pcie_axi_rand_base_vseq;
  `uvm_object_utils(pcie_axi_err_rand_vseq)

  function new(string name = "pcie_axi_err_rand_vseq");
    super.new(name);
    host_kind    = 1;
    allow_either = 1;
    miss_pct     = 5;
    unsup_pct    = 5;
  endfunction

  task scenario();
    bit [63:0] ub = acfg.env_cfg.link_cfg.ur_base;
    bit [63:0] ul = acfg.env_cfg.link_cfg.ur_limit;
    p_sequencer.ob_sb.allow_rd_err = 1;
    acfg.env_cfg.link_cfg.ur_base  = 64'h4000_1000;          // w2 0x9000_1000 .. 0x9000_1FFF
    acfg.env_cfg.link_cfg.ur_limit = 64'h4000_1FFF;
    set_cto_range(4'b0010);
    acfg.s_cfg.max_rd_out = 4;
    ahost.ep_pct   = 3;
    ahost.drop_pct = 2;
    ob_traffic();
    ahost.ep_pct   = 0;
    ahost.drop_pct = 0;
    settle();
    acfg.env_cfg.link_cfg.ur_base  = ub;
    acfg.env_cfg.link_cfg.ur_limit = ul;
    acfg.s_cfg.max_rd_out = 8;
    set_cto_range(4'b0000);
    `uvm_info("AXI_ERR_RAND", ahost.stats(), UVM_LOW)
    report_ob();
    chk(n_ob_err_bursts > 0, "AXI_ERR_RAND", "no burst ended with an error response");
  endtask
endclass : pcie_axi_err_rand_vseq

// =============================================================================
// AX-55 AX-52 with random link downs (short and long): never stuck, never misaligned
// =============================================================================
class pcie_axi_link_flap_rand_vseq extends pcie_axi_rand_base_vseq;
  `uvm_object_utils(pcie_axi_link_flap_rand_vseq)

  function new(string name = "pcie_axi_link_flap_rand_vseq");
    super.new(name);
    host_kind = 1;
    ob_txn    = 240;
  endfunction

  task scenario();
    pcie_axi_rc_bg_seq bg = pcie_axi_rc_bg_seq::type_id::create("rc_bg");
    int unsigned n_ld = 0;
    p_sequencer.ob_sb.allow_rd_err = 1;
    bg.gap_max = 30;
    fork
      bg.start(p_sequencer.link_seqr, this);
    join_none
    fork
      ob_traffic();
      begin
        while (!ob_done) begin
          clocks($urandom_range(300, 3000));
          if (ob_done) break;
          link_bounce(($urandom_range(0, 3) == 0) ? $urandom_range(200, 2000) : $urandom_range(2, 40));
          n_ld++;
        end
      end
    join
    bg.stop = 1;
    while (!bg.done) clocks(1);
    settle();
    report_ob();
    `uvm_info("AXI_LINK_FLAP", $sformatf("%0d link downs, %0d RC requests", n_ld, bg.n_sent), UVM_LOW)
    chk(n_ld > 0, "AXI_LINK_FLAP", "no link down happened");
  endtask
endclass : pcie_axi_link_flap_rand_vseq
