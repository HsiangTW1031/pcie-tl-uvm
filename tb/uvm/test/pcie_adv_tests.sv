// =============================================================================
// pcie_adv_tests.sv   (Stage 3 - advanced tests, see docs/review.md section 7)
//
// All tests extend pcie_adv_base_test, which
//   * replaces the scoreboard / link driver by their link-down aware versions
//   * adds the credit conservation checker and the extra covergroups
//   * arms a global time-out so that a DUT dead-lock ends the simulation
// =============================================================================
class pcie_adv_base_test extends pcie_tl_base_test;
  `uvm_component_utils(pcie_adv_base_test)

  pcie_adv_fc_checker fc_chk;
  pcie_adv_coverage   adv_cov;

  function new(string name, uvm_component parent);
    super.new(name, parent);
  endfunction

  // Director sequence run by pcie_adv_vseq
  virtual function string dir_name();
    return "pcie_adv_rc_seq";
  endfunction

  virtual function string vseq_name();
    return "pcie_adv_vseq";
  endfunction

  function void build_phase(uvm_phase phase);
    set_type_override_by_type(pcie_tl_scoreboard::get_type(), pcie_adv_scoreboard::get_type());
    set_type_override_by_type(pcie_link_driver::get_type(),   pcie_adv_link_driver::get_type());
    super.build_phase(phase);
    pcie_adv_vseq::dir_type_name = dir_name();
    fc_chk      = pcie_adv_fc_checker::type_id::create("fc_chk", this);
    fc_chk.cfg  = cfg;
    adv_cov     = pcie_adv_coverage::type_id::create("adv_cov", this);
    adv_cov.cfg = cfg;
    uvm_top.set_timeout(4ms, 1);
  endfunction

  function void connect_phase(uvm_phase phase);
    super.connect_phase(phase);
    env.link_agt.mon.rx_ap.connect(fc_chk.rx_imp);
    env.link_agt.mon.tx_ap.connect(fc_chk.tx_imp);
    env.link_agt.mon.rx_ap.connect(adv_cov.rx_imp);
    env.link_agt.mon.tx_ap.connect(adv_cov.tx_imp);
    env.req_agt.mon.req_ap.connect(adv_cov.req_imp);
    env.req_agt.mon.cpl_ap.connect(adv_cov.cpl_imp);
  endfunction

endclass : pcie_adv_base_test

// -----------------------------------------------------------------------------
// 1. 32 outstanding tags / completion-buffer budget / Bus Master Enable
// -----------------------------------------------------------------------------
class pcie_adv_tag_test extends pcie_adv_base_test;
  `uvm_component_utils(pcie_adv_tag_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  virtual function string dir_name(); return "pcie_adv_tag_dir"; endfunction
endclass

// -----------------------------------------------------------------------------
// 2. Long run: every flow-control counter wraps at least once (finite credits
//    for all six types, small windows)
// -----------------------------------------------------------------------------
class pcie_adv_fc_wrap_test extends pcie_adv_base_test;
  `uvm_component_utils(pcie_adv_fc_wrap_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  virtual function void configure();
    cfg.link_cfg.fc_inf         = 6'b000000;
    cfg.link_cfg.init_ph        = 6;
    cfg.link_cfg.init_pd        = 48;
    cfg.link_cfg.init_nph       = 4;
    cfg.link_cfg.init_npd       = 4;
    cfg.link_cfg.init_cplh      = 6;
    cfg.link_cfg.init_cpld      = 48;
    cfg.link_cfg.credit_ret_min = 1;
    cfg.link_cfg.credit_ret_max = 8;
    cfg.link_cfg.tx_ready_pct   = 95;
    cfg.link_cfg.cpl_delay_min  = 0;
    cfg.link_cfg.cpl_delay_max  = 6;
    cfg.req_cfg.cpl_ready_pct   = 95;
    cfg.tgt_cfg.wr_ready_pct    = 100;
    cfg.tgt_cfg.rd_ready_pct    = 100;
    cfg.tgt_cfg.rd_lat_min      = 1;
    cfg.tgt_cfg.rd_lat_max      = 1;
  endfunction
  virtual function string dir_name(); return "pcie_adv_fc_wrap_dir"; endfunction

  // the purpose of the test is the wrap-around: make sure it really happened
  function void check_phase(uvm_phase phase);
    super.check_phase(phase);
    if (fc_chk.rx_ph < 256 || fc_chk.rx_pd < 4096 || fc_chk.rx_nph < 256 || fc_chk.rx_npd < 4096 ||
        fc_chk.tx_ph < 256 || fc_chk.tx_pd < 4096 || fc_chk.tx_nph < 256 ||
        fc_chk.tx_cplh < 256 || fc_chk.tx_cpld < 4096)
      `uvm_error("ADV_FC", "not every credit counter wrapped around - test did not reach its goal")
  endfunction
endclass

// -----------------------------------------------------------------------------
// 3. Back-to-back TLPs, no back-pressure anywhere, TD=1
// -----------------------------------------------------------------------------
class pcie_adv_b2b_test extends pcie_adv_base_test;
  `uvm_component_utils(pcie_adv_b2b_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  virtual function void configure();
    cfg.link_cfg.tx_ready_pct   = 100;
    cfg.link_cfg.credit_ret_min = 1;
    cfg.link_cfg.credit_ret_max = 2;
    cfg.link_cfg.cpl_delay_min  = 0;
    cfg.link_cfg.cpl_delay_max  = 1;
    cfg.req_cfg.cpl_ready_pct   = 100;
    cfg.tgt_cfg.wr_ready_pct    = 100;
    cfg.tgt_cfg.rd_ready_pct    = 100;
    cfg.tgt_cfg.rd_lat_min      = 1;
    cfg.tgt_cfg.rd_lat_max      = 1;
  endfunction
  virtual function string dir_name(); return "pcie_adv_b2b_dir"; endfunction
endclass

// -----------------------------------------------------------------------------
// 4. BAR0 boundaries and Length = 1024
// -----------------------------------------------------------------------------
class pcie_adv_bar_len_test extends pcie_adv_base_test;
  `uvm_component_utils(pcie_adv_bar_len_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  virtual function string dir_name(); return "pcie_adv_bar_len_dir"; endfunction
endclass

// -----------------------------------------------------------------------------
// 5. CA / CRS / UR completions from the host, RW1C status bits
// -----------------------------------------------------------------------------
class pcie_adv_cpl_status_test extends pcie_adv_base_test;
  `uvm_component_utils(pcie_adv_cpl_status_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  virtual function string dir_name(); return "pcie_adv_cpl_status_dir"; endfunction
endclass

// -----------------------------------------------------------------------------
// 6. Coverage closure
// -----------------------------------------------------------------------------
class pcie_adv_cov_closure_test extends pcie_adv_base_test;
  `uvm_component_utils(pcie_adv_cov_closure_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  virtual function string dir_name(); return "pcie_adv_cov_dir"; endfunction
endclass

// -----------------------------------------------------------------------------
// 7. Link down / recovery in the middle of traffic (infinite partner credits:
//    the test is about state clean-up, not about credit gating)
// -----------------------------------------------------------------------------
class pcie_adv_link_flap_test extends pcie_adv_base_test;
  `uvm_component_utils(pcie_adv_link_flap_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  virtual function void configure();
    // a_wr_stable / a_rd_stable of pcie_tgt_if are not disabled by link_up: a
    // stalled target access that is dropped by the link down would trip them
    cfg.tgt_cfg.wr_ready_pct = 100;
    cfg.tgt_cfg.rd_ready_pct = 100;
  endfunction
  virtual function string dir_name(); return "pcie_adv_link_flap_dir"; endfunction
endclass

// 7b. Same, but the DUT TX may be cut in the middle of a TLP and the target may
//     be stalled. Expected to stop on the interface SVAs (review finding T-01);
//     passes with the assertions disabled (+verilator+noassert / -assert disable).
class pcie_adv_link_raw_test extends pcie_adv_base_test;
  `uvm_component_utils(pcie_adv_link_raw_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  virtual function string dir_name(); return "pcie_adv_link_raw_dir"; endfunction
endclass

// -----------------------------------------------------------------------------
// 8. Link down in the middle of an application MWr payload   (expected to FAIL:
//    review finding R-01)
// -----------------------------------------------------------------------------
class pcie_adv_link_mwr_drop_test extends pcie_adv_base_test;
  `uvm_component_utils(pcie_adv_link_mwr_drop_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  virtual function string dir_name(); return "pcie_adv_link_mwr_dir"; endfunction
endclass

// -----------------------------------------------------------------------------
// 9. Two-cycle link down while the completer reads a slow target (expected to
//    FAIL: architecture.md G-14)
// -----------------------------------------------------------------------------
class pcie_adv_link_fast_flap_test extends pcie_adv_base_test;
  `uvm_component_utils(pcie_adv_link_fast_flap_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  virtual function void configure();
    cfg.tgt_cfg.rd_ready_pct = 100;
    cfg.tgt_cfg.rd_lat_min   = 8;
    cfg.tgt_cfg.rd_lat_max   = 8;
  endfunction
  virtual function string dir_name(); return "pcie_adv_link_fast_dir"; endfunction
endclass

// -----------------------------------------------------------------------------
// 10. 1024-DW application read, application accepts 3% of the cycles (expected
//     to FAIL: architecture.md G-09, rx_ready drops although completion credits
//     are advertised as infinite)
// -----------------------------------------------------------------------------
class pcie_adv_slow_app_test extends pcie_adv_base_test;
  `uvm_component_utils(pcie_adv_slow_app_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  virtual function void configure();
    cfg.req_cfg.cpl_ready_pct  = 3;
    cfg.link_cfg.cpl_delay_min = 0;
    cfg.link_cfg.cpl_delay_max = 2;
    cfg.link_cfg.split_pct     = 0;
  endfunction
  virtual function string dir_name(); return "pcie_adv_slow_app_dir"; endfunction
endclass

// -----------------------------------------------------------------------------
// 12. Completion Timeout corner cases (G-02)
// -----------------------------------------------------------------------------
class pcie_adv_cto_test extends pcie_adv_base_test;
  `uvm_component_utils(pcie_adv_cto_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  virtual function string dir_name(); return "pcie_adv_cto_dir"; endfunction
endclass
