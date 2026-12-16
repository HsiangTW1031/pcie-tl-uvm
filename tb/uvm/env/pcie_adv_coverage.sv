// =============================================================================
// pcie_adv_coverage.sv   (Stage 3 - review follow-up)
//
// Environment extensions used by the advanced tests (tb/uvm/test/pcie_adv_tests.sv).
// Nothing in here changes the behaviour of the Stage-2 tests: every class is
// either a new component created by pcie_adv_base_test or a factory override
// that only that test installs.
//
//   pcie_adv_scoreboard   : scoreboard with a link-down flush (testplan CK-5)
//   pcie_adv_link_driver  : link driver that can bounce link_up mid-traffic and
//                           restarts its flow-control state (testplan E-8)
//   pcie_adv_fc_checker   : credit conservation check on both directions
//                           (testplan CK-2) - the Stage-2 scoreboard never looks
//                           at fc_*_alloc / fc_*_cons
//   pcie_adv_coverage     : extra covergroups (testplan 5.2)
// =============================================================================

// -----------------------------------------------------------------------------
// Scoreboard: DL_Down discards every transaction in flight
// -----------------------------------------------------------------------------
class pcie_adv_scoreboard extends pcie_tl_scoreboard;
  `uvm_component_utils(pcie_adv_scoreboard)

  int unsigned n_flush;

  function new(string name, uvm_component parent);
    super.new(name, parent);
  endfunction

  // Call two clocks after link_up was driven low: by then the DUT FSMs are idle
  // and every monitor has published what really crossed an interface.
  function void flush_link_down();
    // flushed writes will never be transmitted: do not let them block the
    // "MRd must not pass an earlier MWr" check for the rest of the test
    foreach (app_p_q[i]) ord_p_done[app_p_q[i].seq_no] = 1;
    // predict_mwr() already applied the flushed writes to the BAR0 shadow.
    // Every write that did reach the target was compared one by one, so the
    // target memory is the reference for the DWs whose write was discarded.
    foreach (exp_tgt_wr[i])
      shadow.write(64'(exp_tgt_wr[i].addr), cfg.tgt_cfg.mem.read(64'(exp_tgt_wr[i].addr)), 4'hF);
    exp_tgt_wr.delete();
    rc_np.delete();
    app_p_q.delete();
    app_np.delete();
    app_rd.delete();
    app_cpl_exp.delete();
    cto_time.delete();                  // link down ends every quarantine (tags restart)
    cto_lim.delete();
    n_flush++;
    `uvm_info("SB_ADV", $sformatf("link down #%0d: all pending predictions discarded", n_flush), UVM_LOW)
  endfunction

  function int unsigned n_app_rd_outstanding();
    return app_rd.size() + app_np.size();
  endfunction

endclass : pcie_adv_scoreboard

// -----------------------------------------------------------------------------
// Link driver with DL_Down / DL_Up support
// -----------------------------------------------------------------------------
class pcie_adv_link_driver extends pcie_link_driver;
  `uvm_component_utils(pcie_adv_link_driver)

  static pcie_adv_link_driver inst;      // handle for sequences

  bit          link_is_up;
  int unsigned n_bounce;                 // number of link-down events
  int unsigned n_trunc;                  // TLPs cut by a link-down
  // "TX clean" link down: tx_ready is parked low at a TLP boundary first, so
  // the DUT TX stream is never cut in the middle of a TLP. Needed because the
  // helper flop tx_in_pkt of pcie_link_if is not cleared by link_up and would
  // make a_tx_no_bubble fire after every truncated TLP (review finding T-01).
  protected bit tx_hold_req, tx_held;
  bit          no_sop_next;              // drive the next RC->DUT TLP without SOP (error injection)

  function new(string name, uvm_component parent);
    super.new(name, parent);
    inst = this;
  endfunction

  task run_phase(uvm_phase phase);
    reset_signals();
    @(posedge vif.rst_n);
    repeat (cfg.link_up_delay) @(vif.drv_cb);
    vif.drv_cb.link_up <= 1'b1;
    link_is_up = 1;
    @(vif.drv_cb);
    fork
      adv_drive_tlps();
      adv_drive_tx_ready();
      return_credits();
    join
  endtask

  // Same as pcie_link_driver::drive_tx_ready plus the hold request
  protected task adv_drive_tx_ready();
    bit rdy_q  = 0;      // tx_ready seen by the DUT during the cycle that just ended
    bit in_pkt = 0;
    bit nxt;
    forever begin
      @(vif.drv_cb);
      last_cb = $time;
      if (vif.drv_cb.tx_valid === 1'b1 && rdy_q) in_pkt = (vif.drv_cb.tx_eop !== 1'b1);
      if (!link_is_up) in_pkt = 0;
      if (tx_hold_req && !in_pkt) begin
        nxt     = 0;
        tx_held = 1;
      end else begin
        nxt     = ($urandom_range(1, 100) <= cfg.tx_ready_pct);
        tx_held = 0;
      end
      vif.drv_cb.tx_ready <= nxt;
      rdy_q = nxt;
    end
  endtask

  // InitFC again: both directions restart from the initial values
  protected task restart_fc();
    ph_cons  = 0; pd_cons  = 0; nph_cons = 0; npd_cons = 0;
    ph_lim   = cfg.init_ph   & 8'hFF;
    pd_lim   = cfg.init_pd   & 12'hFFF;
    nph_lim  = cfg.init_nph  & 8'hFF;
    npd_lim  = cfg.init_npd  & 12'hFFF;
    cplh_lim = cfg.init_cplh & 8'hFF;
    cpld_lim = cfg.init_cpld & 12'hFFF;
    vif.drv_cb.fc_ph_limit   <= 8'(ph_lim);
    vif.drv_cb.fc_pd_limit   <= 12'(pd_lim);
    vif.drv_cb.fc_nph_limit  <= 8'(nph_lim);
    vif.drv_cb.fc_npd_limit  <= 12'(npd_lim);
    vif.drv_cb.fc_cplh_limit <= 8'(cplh_lim);
    vif.drv_cb.fc_cpld_limit <= 12'(cpld_lim);
  endtask

  // Take the link down for `down_cycles` clocks. The TLP being driven (if any)
  // is truncated and dropped, like a real DLL would do.
  // Park tx_ready low at the next TLP boundary (and keep it low) / release it.
  // A request already selected by the DUT then waits untransmitted.
  function void hold_tx(bit on);
    tx_hold_req = on;
  endfunction

  task bounce(int unsigned down_cycles = 16, bit tx_clean = 1);
    if (tx_clean) begin
      tx_hold_req = 1;
      while (!tx_held) @(vif.drv_cb);
    end else begin
      @(vif.drv_cb);
    end
    link_is_up = 0;
    n_bounce++;
    vif.drv_cb.link_up <= 1'b0;
    restart_fc();
    `uvm_info("LINK_DRV", $sformatf("link DOWN (#%0d) for %0d cycles%s", n_bounce, down_cycles,
                                    tx_clean ? "" : " (DUT TX may be truncated)"), UVM_LOW)
    repeat (down_cycles) @(vif.drv_cb);
    restart_fc();
    vif.drv_cb.link_up <= 1'b1;
    link_is_up  = 1;
    tx_hold_req = 0;
    `uvm_info("LINK_DRV", "link UP", UVM_LOW)
  endtask

  protected task adv_drive_tlps();
    pcie_tlp_item t;
    bit [31:0]    dw[$];
    int unsigned  epoch;
    bit           aborted, nosop;
    forever begin
      seq_item_port.get_next_item(t);
      sync_cb();
      repeat (t.idle_cycles) @(vif.drv_cb);
      // credits are only meaningful for the current link-up period
      do begin
        while (!link_is_up) @(vif.drv_cb);
        epoch = n_bounce;
        wait_for_credits(t);
      end while (epoch != n_bounce || !link_is_up);
      t.pack_dw(dw);
      aborted = 0;
      nosop   = no_sop_next;
      no_sop_next = 0;
      `uvm_info("LINK_DRV", $sformatf("RC -> DUT : %s", t.convert2string()), UVM_HIGH)
      for (int i = 0; i < dw.size(); i++) begin
        if (t.bubbles && i > 0 && $urandom_range(0, 3) == 0) begin
          vif.drv_cb.rx_valid <= 1'b0;
          repeat ($urandom_range(1, 3)) @(vif.drv_cb);
        end
        if (!link_is_up) begin
          aborted = 1;
          break;
        end
        vif.drv_cb.rx_valid <= 1'b1;
        vif.drv_cb.rx_data  <= dw[i];
        vif.drv_cb.rx_sop   <= (i == 0) && !nosop;
        vif.drv_cb.rx_eop   <= (i == dw.size() - 1);
        do @(vif.drv_cb); while (vif.drv_cb.rx_ready !== 1'b1 && link_is_up);
        if (!link_is_up) begin
          aborted = 1;
          break;
        end
      end
      vif.drv_cb.rx_valid <= 1'b0;
      vif.drv_cb.rx_sop   <= 1'b0;
      vif.drv_cb.rx_eop   <= 1'b0;
      if (aborted) n_trunc++;
      seq_item_port.item_done();
    end
  endtask

endclass : pcie_adv_link_driver

// -----------------------------------------------------------------------------
// Credit conservation checker
//   RX side: every P / NP credit the RC spent must come back in fc_*_alloc
//   TX side: fc_*_cons must equal the credits of the TLPs really transmitted
// Counters restart whenever link_up is low.
// -----------------------------------------------------------------------------
class pcie_adv_fc_checker extends uvm_component;
  `uvm_component_utils(pcie_adv_fc_checker)

  uvm_analysis_imp_rx #(pcie_tlp_item, pcie_adv_fc_checker) rx_imp;
  uvm_analysis_imp_tx #(pcie_tlp_item, pcie_adv_fc_checker) tx_imp;

  pcie_tl_env_cfg      cfg;
  virtual pcie_link_if vif;

  // totals since the last link-up (not wrapped)
  int unsigned rx_ph, rx_pd, rx_nph, rx_npd;
  int unsigned tx_ph, tx_pd, tx_nph, tx_npd, tx_cplh, tx_cpld;
  int unsigned n_err;

  function new(string name, uvm_component parent);
    super.new(name, parent);
  endfunction

  function void build_phase(uvm_phase phase);
    super.build_phase(phase);
    rx_imp = new("rx_imp", this);
    tx_imp = new("tx_imp", this);
  endfunction

  function void clear();
    rx_ph = 0; rx_pd = 0; rx_nph = 0; rx_npd = 0;
    tx_ph = 0; tx_pd = 0; tx_nph = 0; tx_npd = 0; tx_cplh = 0; tx_cpld = 0;
  endfunction

  task run_phase(uvm_phase phase);
    vif = cfg.link_cfg.vif;
    forever begin
      @(vif.mon_cb);
      if (vif.mon_cb.link_up !== 1'b1) clear();
    end
  endtask

  function void write_rx(pcie_tlp_item t);
    int unsigned dc = t.has_data() ? pcie_tl_util::data_credits(t.len) : 0;
    if (t.err == ERR_BAD_TYPE) return;       // cannot be classified (G-28)
    if (pcie_tl_util::is_posted(t.kind)) begin
      rx_ph++;  rx_pd += dc;
    end else if (pcie_tl_util::is_nonposted(t.kind)) begin
      rx_nph++; rx_npd += dc;
    end
  endfunction

  function void write_tx(pcie_tlp_item t);
    int unsigned dc = t.has_data() ? pcie_tl_util::data_credits(t.len) : 0;
    if (pcie_tl_util::is_posted(t.kind)) begin
      tx_ph++;  tx_pd += dc;
    end else if (pcie_tl_util::is_nonposted(t.kind)) begin
      tx_nph++; tx_npd += dc;
    end else begin
      tx_cplh++; tx_cpld += dc;
    end
  endfunction

  protected function void cmp(string name, int unsigned got, int unsigned exp, int unsigned bits);
    int unsigned m = (1 << bits) - 1;
    if ((got & m) != (exp & m)) begin
      n_err++;
      `uvm_error("ADV_FC", $sformatf("%s = %0d, expected %0d (total %0d, %0d-bit counter)",
                                     name, got & m, exp & m, exp, bits))
    end
  endfunction

  // Call when the DUT is quiescent
  function void check_now(string when);
    if (vif.link_up !== 1'b1) return;
    cmp({when, " fc_ph_alloc"},  vif.fc_ph_alloc,  cfg.rx_ph_credits  + rx_ph,  8);
    cmp({when, " fc_pd_alloc"},  vif.fc_pd_alloc,  cfg.rx_pd_credits  + rx_pd,  12);
    cmp({when, " fc_nph_alloc"}, vif.fc_nph_alloc, cfg.rx_nph_credits + rx_nph, 8);
    cmp({when, " fc_npd_alloc"}, vif.fc_npd_alloc, cfg.rx_npd_credits + rx_npd, 12);
    cmp({when, " fc_ph_cons"},   vif.fc_ph_cons,   tx_ph,   8);
    cmp({when, " fc_pd_cons"},   vif.fc_pd_cons,   tx_pd,   12);
    cmp({when, " fc_nph_cons"},  vif.fc_nph_cons,  tx_nph,  8);
    cmp({when, " fc_npd_cons"},  vif.fc_npd_cons,  tx_npd,  12);
    cmp({when, " fc_cplh_cons"}, vif.fc_cplh_cons, tx_cplh, 8);
    cmp({when, " fc_cpld_cons"}, vif.fc_cpld_cons, tx_cpld, 12);
  endfunction

  function void check_phase(uvm_phase phase);
    check_now("end of test:");
  endfunction

  function void report_phase(uvm_phase phase);
    `uvm_info("ADV_FC", $sformatf({"credit totals since last link-up  RX(P %0d/%0d NP %0d/%0d)",
                                   "  TX(P %0d/%0d NP %0d/%0d CPL %0d/%0d)  mismatches: %0d"},
                                  rx_ph, rx_pd, rx_nph, rx_npd,
                                  tx_ph, tx_pd, tx_nph, tx_npd, tx_cplh, tx_cpld, n_err), UVM_LOW)
  endfunction

endclass : pcie_adv_fc_checker

// -----------------------------------------------------------------------------
// Additional functional coverage
// -----------------------------------------------------------------------------
typedef enum {
  WR_PH_ALLOC, WR_PD_ALLOC, WR_NPH_ALLOC, WR_NPD_ALLOC,
  WR_PH_CONS,  WR_PD_CONS,  WR_NPH_CONS,  WR_CPLH_CONS, WR_CPLD_CONS
} pcie_adv_wrap_e;

typedef enum {
  ST_REQ_RD,      // application read waiting for req_ready
  ST_REQ_WR,      // application write waiting for req_ready
  ST_WD,          // write data waiting for wd_ready
  ST_APP_CPL,     // completion waiting for cpl_ready
  ST_TX,          // DUT TX waiting for tx_ready
  ST_RX,          // RC waiting for rx_ready
  ST_TGT_WR,      // target write waiting for wr_ready
  ST_TGT_RD       // target read waiting for rd_ready
} pcie_adv_stall_e;

typedef enum { TXC_P, TXC_NP, TXC_CPL } pcie_adv_txclass_e;

class pcie_adv_coverage extends uvm_component;
  `uvm_component_utils(pcie_adv_coverage)

  uvm_analysis_imp_rx  #(pcie_tlp_item, pcie_adv_coverage) rx_imp;
  uvm_analysis_imp_tx  #(pcie_tlp_item, pcie_adv_coverage) tx_imp;
  uvm_analysis_imp_req #(pcie_req_item, pcie_adv_coverage) req_imp;
  uvm_analysis_imp_cpl #(pcie_cpl_item, pcie_adv_coverage) cpl_imp;

  pcie_tl_env_cfg      cfg;
  virtual pcie_link_if lvif;
  virtual pcie_req_if  rvif;
  virtual pcie_tgt_if  tvif;

  // ---- sampled values ----
  pcie_tlp_item      rx_t, tx_t;
  pcie_req_item      req_t;
  pcie_cpl_item      cpl_t;
  int unsigned       rx_gap, tx_gap;
  int unsigned       rx_bar_pos;        // 0 far miss, 1 first DW, 2 last DW, 3 inside, 4 just below, 5 just above, 6 above 4GB
  bit                rx_hdr4, rx_zero_len, rx_is_mem, rx_is_cfg, rx_is_cpl;
  bit                tx_hdr4;
  pcie_adv_txclass_e tx_class, tx_prev_class;
  bit                tx_prev_valid;
  int unsigned       outstanding;       // application reads outstanding
  int unsigned       req_be_kind;       // 0 full, 1 partial contiguous, 2 zero, 3 other
  pcie_adv_wrap_e    wrap_ev;
  pcie_adv_stall_e   stall_ev;
  bit                ld_rx_mid, ld_tx_mid, ld_tgt_wr, ld_tgt_rd, ld_app_cpl, ld_wd_mid, ld_tags;

  protected time     clk_period = 4ns;
  protected time     rx_prev_end, tx_prev_end;
  protected bit      rx_seen, tx_seen;

  // ---------------------------------------------------------------------------
  covergroup cg_rx_adv;
    option.per_instance = 1;
    cp_kind: coverpoint rx_t.kind {
      bins mrd = {TLP_MRD}; bins mwr = {TLP_MWR}; bins cfgrd = {TLP_CFGRD0}; bins cfgwr = {TLP_CFGWR0};
      bins cpl = {TLP_CPL}; bins cpld = {TLP_CPLD};
    }
    cp_td:   coverpoint rx_t.td;
    cp_ep:   coverpoint rx_t.ep;
    cp_tc:   coverpoint rx_t.tc { bins tc0 = {0}; bins tc_other = {[1:7]}; }
    cp_attr: coverpoint rx_t.attr;
    cp_hdr4: coverpoint rx_hdr4;
    cp_len:  coverpoint rx_t.len iff (rx_is_mem) {
      bins l1 = {1}; bins l2 = {2}; bins small_len = {[3:31]}; bins l32 = {32}; bins mid = {[33:63]};
      bins l64 = {64}; bins big = {[65:1023]}; bins max = {1024};
    }
    cp_gap:  coverpoint rx_gap { bins b2b = {0}; bins short_gap = {[1:3]}; bins long_gap = {[4:$]}; }
    cp_bar:  coverpoint rx_bar_pos iff (rx_is_mem) {
      bins far_miss = {0}; bins first_dw = {1}; bins last_dw = {2}; bins in_bar = {3};
      bins just_below = {4}; bins just_above = {5}; bins above_4g = {6};
    }
    cp_zero_len: coverpoint rx_zero_len iff (rx_is_mem);
    x_kind_td:   cross cp_kind, cp_td;
    x_kind_gap:  cross cp_kind, cp_gap;
    x_kind_hdr4: cross cp_kind, cp_hdr4 {
      ignore_bins not_mem = !binsof(cp_kind) intersect {TLP_MRD, TLP_MWR};
    }
    x_bar_kind:  cross cp_kind, cp_bar {
      ignore_bins not_mem = !binsof(cp_kind) intersect {TLP_MRD, TLP_MWR};
    }
  endgroup

  covergroup cg_cfg_adv;
    option.per_instance = 1;
    cp_reg: coverpoint rx_t.cfg_reg {
      bins id = {0}; bins cmd_sts = {1}; bins cls = {2}; bins hdr = {3}; bins bar0 = {4};
      bins other_bar = {[5:9]}; bins subsys = {11}; bins cap_ptr = {13}; bins int_line = {15};
      bins pcie_cap = {16}; bins dev_cap = {17}; bins dev_ctl = {18}; bins link_cap = {19};
      bins link_sts = {20}; bins unimpl = {[21:63]}; bins ext = {[64:1023]};
    }
    cp_wr:   coverpoint (rx_t.kind == TLP_CFGWR0);
    cp_be:   coverpoint rx_t.first_be {
      bins b0 = {4'b0001}; bins b1 = {4'b0010}; bins b2 = {4'b0100}; bins b3 = {4'b1000};
      bins all = {4'b1111}; bins other = default;
    }
    cp_func: coverpoint rx_t.func { bins f0 = {0}; bins other = {[1:7]}; }
    x_reg_wr:  cross cp_reg, cp_wr;
    x_wr_be:   cross cp_wr, cp_be;
    x_wr_func: cross cp_wr, cp_func;
  endgroup

  // completions sent by the RC to the DUT
  covergroup cg_cpl_in;
    option.per_instance = 1;
    cp_status: coverpoint rx_t.status {
      bins sc = {PCIE_CPL_SC}; bins ur = {PCIE_CPL_UR}; bins crs = {PCIE_CPL_CRS}; bins ca = {PCIE_CPL_CA};
    }
    cp_data: coverpoint (rx_t.kind == TLP_CPLD);
    cp_td:   coverpoint rx_t.td;
    cp_bc:   coverpoint rx_t.byte_count {
      bins b1 = {1}; bins b2_3 = {[2:3]}; bins b4 = {4}; bins mid = {[5:4095]}; bins max = {4096};
    }
    x_status_data: cross cp_status, cp_data;
    x_status_td:   cross cp_status, cp_td;
  endgroup

  covergroup cg_app_cpl_adv;
    option.per_instance = 1;
    cp_status: coverpoint cpl_t.status {
      bins sc = {PCIE_CPL_SC}; bins ur = {PCIE_CPL_UR}; bins crs = {PCIE_CPL_CRS}; bins ca = {PCIE_CPL_CA};
    }
    cp_last:   coverpoint cpl_t.last;
    cp_ndw:    coverpoint cpl_t.data.size() {
      bins none = {0}; bins one = {1}; bins small_len = {[2:15]}; bins rcb = {16}; bins mid = {[17:63]}; bins mps = {64};
    }
    x_status_last: cross cp_status, cp_last;
  endgroup

  covergroup cg_tx_adv;
    option.per_instance = 1;
    cp_class: coverpoint tx_class;
    cp_prev:  coverpoint tx_prev_class iff (tx_prev_valid);
    cp_gap:   coverpoint tx_gap iff (tx_prev_valid) {
      bins zero = {0};                 // never produced by the RTL (T_IDLE between TLPs)
      bins one = {1}; bins few = {[2:3]}; bins many = {[4:$]};
    }
    cp_hdr4:  coverpoint tx_hdr4 iff (tx_class != TXC_CPL);
    cp_len:   coverpoint tx_t.len iff (tx_class != TXC_CPL) {
      bins l1 = {1}; bins small_len = {[2:31]}; bins l32 = {32}; bins mid = {[33:63]}; bins l64 = {64};
      bins big = {[65:1023]}; bins max = {1024};
    }
    cp_bc:    coverpoint tx_t.byte_count iff (tx_class == TXC_CPL) {
      bins b1 = {1}; bins b2_3 = {[2:3]}; bins b4 = {4}; bins mid = {[5:4095]}; bins max = {4096};
    }
    x_order:  cross cp_prev, cp_class;
  endgroup

  covergroup cg_tag;
    option.per_instance = 1;
    cp_tag: coverpoint req_t.tag;
    cp_outstanding: coverpoint outstanding {
      bins one = {1}; bins few = {[2:15]}; bins many = {[16:31]}; bins full = {32};
    }
  endgroup

  covergroup cg_app_adv;
    option.per_instance = 1;
    cp_wr:  coverpoint req_t.wr;
    cp_len: coverpoint req_t.len {
      bins l1 = {1}; bins small_len = {[2:32]}; bins mid = {[33:63]}; bins l64 = {64};
      bins rd_big = {[65:128]}; bins rd_huge = {[129:1023]}; bins max = {1024};
    }
    cp_be:  coverpoint req_be_kind { bins full = {0}; bins partial = {1}; bins zero = {2}; bins other = {3}; }
    x_wr_be: cross cp_wr, cp_be;
  endgroup

  covergroup cg_fc_wrap;
    option.per_instance = 1;
    cp_wrap: coverpoint wrap_ev;
  endgroup

  covergroup cg_stall;
    option.per_instance = 1;
    cp_stall: coverpoint stall_ev;
  endgroup

  covergroup cg_link_down;
    option.per_instance = 1;
    cp_rx_mid:  coverpoint ld_rx_mid;
    cp_tx_mid:  coverpoint ld_tx_mid;
    cp_tgt_wr:  coverpoint ld_tgt_wr;
    cp_tgt_rd:  coverpoint ld_tgt_rd;
    cp_app_cpl: coverpoint ld_app_cpl;
    cp_wd_mid:  coverpoint ld_wd_mid;
    cp_tags:    coverpoint ld_tags;
  endgroup

  // ---------------------------------------------------------------------------
  function new(string name, uvm_component parent);
    super.new(name, parent);
    cg_rx_adv      = new();
    cg_cfg_adv     = new();
    cg_cpl_in      = new();
    cg_app_cpl_adv = new();
    cg_tx_adv      = new();
    cg_tag         = new();
    cg_app_adv     = new();
    cg_fc_wrap     = new();
    cg_stall       = new();
    cg_link_down   = new();
  endfunction

  function void build_phase(uvm_phase phase);
    super.build_phase(phase);
    rx_imp  = new("rx_imp",  this);
    tx_imp  = new("tx_imp",  this);
    req_imp = new("req_imp", this);
    cpl_imp = new("cpl_imp", this);
  endfunction

  protected function int unsigned gap_of(time start, time prev_end);
    time d = start - prev_end;
    return (d <= clk_period) ? 0 : int'(d / clk_period) - 1;
  endfunction

  // ---------------------------------------------------------------------------
  function void write_rx(pcie_tlp_item t);
    rx_t        = t;
    rx_is_mem   = t.kind inside {TLP_MRD, TLP_MWR};
    rx_is_cfg   = t.kind inside {TLP_CFGRD0, TLP_CFGWR0};
    rx_is_cpl   = pcie_tl_util::is_cpl(t.kind);
    rx_hdr4     = t.is_4dw();
    rx_zero_len = (t.len == 1) && (t.first_be == 4'h0);
    rx_gap      = rx_seen ? gap_of(t.start_time, rx_prev_end) : 100;
    rx_prev_end = t.end_time;
    rx_seen     = 1;
    rx_bar_pos  = 0;
    if (rx_is_mem) begin
      bit [63:0] base = {32'h0, cfg.bar0_addr};
      bit [63:0] size = cfg.bar0_size();
      bit [63:0] last = t.addr + 64'(t.len) * 4 - 4;
      if (t.addr[63:32] != 0)                              rx_bar_pos = 6;
      else if (t.addr >= base && t.addr < base + size) begin
        if (last == base + size - 4)                       rx_bar_pos = 2;
        else if (t.addr == base)                           rx_bar_pos = 1;
        else                                               rx_bar_pos = 3;
      end
      else if (t.addr + 64'(t.len) * 4 == base)            rx_bar_pos = 4;
      else if (t.addr == base + size)                      rx_bar_pos = 5;
    end
    if (t.err == ERR_NONE) begin
      cg_rx_adv.sample();
      if (rx_is_cfg) cg_cfg_adv.sample();
      if (rx_is_cpl) cg_cpl_in.sample();
    end
  endfunction

  function void write_tx(pcie_tlp_item t);
    tx_t     = t;
    tx_hdr4  = t.is_4dw();
    tx_class = pcie_tl_util::is_cpl(t.kind) ? TXC_CPL :
               (pcie_tl_util::is_posted(t.kind) ? TXC_P : TXC_NP);
    tx_gap   = tx_seen ? gap_of(t.start_time, tx_prev_end) : 100;
    tx_prev_valid = tx_seen;
    cg_tx_adv.sample();
    tx_prev_class = tx_class;
    tx_prev_end   = t.end_time;
    tx_seen       = 1;
  endfunction

  protected function bit be_contiguous(bit [3:0] be);
    return be inside {4'h1, 4'h3, 4'h7, 4'hE, 4'hC, 4'h8, 4'h2, 4'h4, 4'h6};
  endfunction

  function void write_req(pcie_req_item r);
    req_t = r;
    if (r.len == 1)
      req_be_kind = (r.first_be == 4'hF) ? 0 : ((r.first_be == 4'h0) ? 2 :
                    (be_contiguous(r.first_be) ? 1 : 3));
    else
      req_be_kind = (r.first_be == 4'hF && r.last_be == 4'hF) ? 0 : 1;
    cg_app_adv.sample();
    if (!r.wr) begin
      outstanding++;
      cg_tag.sample();
    end
  endfunction

  function void write_cpl(pcie_cpl_item c);
    cpl_t = c;
    cg_app_cpl_adv.sample();
    if (c.last && outstanding > 0) outstanding--;
  endfunction

  // ---------------------------------------------------------------------------
  // Signal-level coverage: counter wrap-around, stalls, link-down phase
  // ---------------------------------------------------------------------------
  protected function void wrap(pcie_adv_wrap_e e);
    wrap_ev = e;
    cg_fc_wrap.sample();
  endfunction

  protected function void stall(pcie_adv_stall_e e);
    stall_ev = e;
    cg_stall.sample();
  endfunction

  task run_phase(uvm_phase phase);
    bit [7:0]  p_pha, p_npha, p_phc, p_nphc, p_cplhc;
    bit [11:0] p_pda, p_npda, p_pdc, p_cpldc;
    bit        was_up, rx_mid, tx_mid, wd_mid, cpl_mid;
    bit [7:0]  st_prev, st_now;
    time       t_prev;
    lvif = cfg.link_cfg.vif;
    rvif = cfg.req_cfg.vif;
    tvif = cfg.tgt_cfg.vif;
    forever begin
      @(lvif.mon_cb);
      if (t_prev != 0 && ($time - t_prev) > 0) clk_period = $time - t_prev;
      t_prev = $time;
      if (lvif.rst_n !== 1'b1) continue;

      if (lvif.mon_cb.link_up !== 1'b1) begin
        if (was_up) begin
          ld_rx_mid  = rx_mid;
          ld_tx_mid  = tx_mid;
          ld_tgt_wr  = (tvif.mon_cb.wr_valid === 1'b1);
          ld_tgt_rd  = (tvif.mon_cb.rd_valid === 1'b1);
          ld_app_cpl = cpl_mid || (rvif.mon_cb.cpl_valid === 1'b1);
          ld_wd_mid  = wd_mid;
          ld_tags    = (outstanding != 0);
          cg_link_down.sample();
        end
        was_up = 0; rx_mid = 0; tx_mid = 0; wd_mid = 0; cpl_mid = 0;
        outstanding = 0;
        rx_seen = 0; tx_seen = 0;
        st_prev = 0;
        continue;
      end

      // ---- counter wrap-around (only meaningful while the link stays up) ----
      if (was_up) begin
        if (lvif.mon_cb.fc_ph_alloc   < p_pha)   wrap(WR_PH_ALLOC);
        if (lvif.mon_cb.fc_pd_alloc   < p_pda)   wrap(WR_PD_ALLOC);
        if (lvif.mon_cb.fc_nph_alloc  < p_npha)  wrap(WR_NPH_ALLOC);
        if (lvif.mon_cb.fc_npd_alloc  < p_npda)  wrap(WR_NPD_ALLOC);
        if (lvif.mon_cb.fc_ph_cons    < p_phc)   wrap(WR_PH_CONS);
        if (lvif.mon_cb.fc_pd_cons    < p_pdc)   wrap(WR_PD_CONS);
        if (lvif.mon_cb.fc_nph_cons   < p_nphc)  wrap(WR_NPH_CONS);
        if (lvif.mon_cb.fc_cplh_cons  < p_cplhc) wrap(WR_CPLH_CONS);
        if (lvif.mon_cb.fc_cpld_cons  < p_cpldc) wrap(WR_CPLD_CONS);
      end
      p_pha   = lvif.mon_cb.fc_ph_alloc;   p_pda   = lvif.mon_cb.fc_pd_alloc;
      p_npha  = lvif.mon_cb.fc_nph_alloc;  p_npda  = lvif.mon_cb.fc_npd_alloc;
      p_phc   = lvif.mon_cb.fc_ph_cons;    p_pdc   = lvif.mon_cb.fc_pd_cons;
      p_nphc  = lvif.mon_cb.fc_nph_cons;
      p_cplhc = lvif.mon_cb.fc_cplh_cons;  p_cpldc = lvif.mon_cb.fc_cpld_cons;
      was_up  = 1;

      // ---- packet phase trackers ----
      if (lvif.mon_cb.rx_valid === 1'b1 && lvif.mon_cb.rx_ready === 1'b1) rx_mid = !lvif.mon_cb.rx_eop;
      if (lvif.mon_cb.tx_valid === 1'b1 && lvif.mon_cb.tx_ready === 1'b1) tx_mid = !lvif.mon_cb.tx_eop;
      if (rvif.mon_cb.wd_valid === 1'b1 && rvif.mon_cb.wd_ready === 1'b1) wd_mid = !rvif.mon_cb.wd_last;
      if (rvif.mon_cb.cpl_valid === 1'b1 && rvif.mon_cb.cpl_ready === 1'b1) cpl_mid = !rvif.mon_cb.cpl_eop;

      // ---- stalls (sampled on the first cycle of each stall) ----
      st_now[ST_REQ_RD]  = (rvif.mon_cb.req_valid === 1'b1) && (rvif.mon_cb.req_ready !== 1'b1) && (rvif.mon_cb.req_wr === 1'b0);
      st_now[ST_REQ_WR]  = (rvif.mon_cb.req_valid === 1'b1) && (rvif.mon_cb.req_ready !== 1'b1) && (rvif.mon_cb.req_wr === 1'b1);
      st_now[ST_WD]      = (rvif.mon_cb.wd_valid  === 1'b1) && (rvif.mon_cb.wd_ready  !== 1'b1);
      st_now[ST_APP_CPL] = (rvif.mon_cb.cpl_valid === 1'b1) && (rvif.mon_cb.cpl_ready !== 1'b1);
      st_now[ST_TX]      = (lvif.mon_cb.tx_valid  === 1'b1) && (lvif.mon_cb.tx_ready  !== 1'b1);
      st_now[ST_RX]      = (lvif.mon_cb.rx_valid  === 1'b1) && (lvif.mon_cb.rx_ready  !== 1'b1);
      st_now[ST_TGT_WR]  = (tvif.mon_cb.wr_valid  === 1'b1) && (tvif.mon_cb.wr_ready  !== 1'b1);
      st_now[ST_TGT_RD]  = (tvif.mon_cb.rd_valid  === 1'b1) && (tvif.mon_cb.rd_ready  !== 1'b1);
      if (st_now[ST_REQ_RD]  && !st_prev[ST_REQ_RD])  stall(ST_REQ_RD);
      if (st_now[ST_REQ_WR]  && !st_prev[ST_REQ_WR])  stall(ST_REQ_WR);
      if (st_now[ST_WD]      && !st_prev[ST_WD])      stall(ST_WD);
      if (st_now[ST_APP_CPL] && !st_prev[ST_APP_CPL]) stall(ST_APP_CPL);
      if (st_now[ST_TX]      && !st_prev[ST_TX])      stall(ST_TX);
      if (st_now[ST_RX]      && !st_prev[ST_RX])      stall(ST_RX);
      if (st_now[ST_TGT_WR]  && !st_prev[ST_TGT_WR])  stall(ST_TGT_WR);
      if (st_now[ST_TGT_RD]  && !st_prev[ST_TGT_RD])  stall(ST_TGT_RD);
      st_prev = st_now;
    end
  endtask

  function void report_phase(uvm_phase phase);
    `uvm_info("ADV_COV", $sformatf({"coverage: rx_adv=%0.1f%% cfg_adv=%0.1f%% cpl_in=%0.1f%% app_cpl_adv=%0.1f%% ",
                                    "tx_adv=%0.1f%% tag=%0.1f%% app_adv=%0.1f%% fc_wrap=%0.1f%% stall=%0.1f%% link_down=%0.1f%%"},
                                   cg_rx_adv.get_inst_coverage(), cg_cfg_adv.get_inst_coverage(),
                                   cg_cpl_in.get_inst_coverage(), cg_app_cpl_adv.get_inst_coverage(),
                                   cg_tx_adv.get_inst_coverage(), cg_tag.get_inst_coverage(),
                                   cg_app_adv.get_inst_coverage(), cg_fc_wrap.get_inst_coverage(),
                                   cg_stall.get_inst_coverage(), cg_link_down.get_inst_coverage()), UVM_LOW)
  endfunction

endclass : pcie_adv_coverage
