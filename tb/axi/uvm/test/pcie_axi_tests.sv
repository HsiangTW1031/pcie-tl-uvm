// =============================================================================
// pcie_axi_tests.sv
// Tests of the AXI bridge (docs/stage2_axi_bridge.md 12.7)
//
// pcie_axi_base_test: 12.2 factory overrides (TL scoreboard -> bridge
// scoreboard, link driver -> pcie_adv_link_driver), virtual interfaces and the
// bridge parameters from tb_axi_top, "env_cfg" / "axi_cfg" for "*", the
// environment, the existing credit checker, watchdog and result banner (same
// format as pcie_tl_base_test, so the regression scripts work unchanged).
// =============================================================================
class pcie_axi_base_test extends uvm_test;
  `uvm_component_utils(pcie_axi_base_test)

  pcie_axi_env        env;
  pcie_axi_cfg        cfg;
  pcie_adv_fc_checker fc_chk;

  function new(string name, uvm_component parent);
    super.new(name, parent);
  endfunction

  // Override in derived tests to change knobs
  virtual function void configure();
  endfunction

  // Virtual sequence started by run_phase
  virtual function string vseq_name();
    return "pcie_axi_base_vseq";
  endfunction

  protected function void get_param(string name, ref int unsigned v);
    int p;
    if (uvm_config_db #(int)::get(this, "", name, p)) v = p;
  endfunction

  function void build_phase(uvm_phase phase);
    set_type_override_by_type(pcie_tl_scoreboard::get_type(), pcie_axi_tl_scoreboard::get_type());
    set_type_override_by_type(pcie_link_driver::get_type(),   pcie_adv_link_driver::get_type());
    super.build_phase(phase);
    cfg = pcie_axi_cfg::type_id::create("cfg");
    if (!uvm_config_db #(virtual pcie_link_if)::get(this, "", "link_vif", cfg.env_cfg.link_cfg.vif))
      `uvm_fatal("VIF", "link_vif not found")
    if (!uvm_config_db #(virtual pcie_req_if)::get(this, "", "req_vif", cfg.env_cfg.req_cfg.vif))
      `uvm_fatal("VIF", "req_vif not found")
    if (!uvm_config_db #(virtual pcie_tgt_if)::get(this, "", "tgt_vif", cfg.env_cfg.tgt_cfg.vif))
      `uvm_fatal("VIF", "tgt_vif not found")
    if (!uvm_config_db #(virtual axi4_if)::get(this, "", "s_axi_vif", cfg.s_cfg.vif))
      `uvm_fatal("VIF", "s_axi_vif not found")
    if (!uvm_config_db #(virtual axi4_if)::get(this, "", "m_axi_vif", cfg.m_cfg.vif))
      `uvm_fatal("VIF", "m_axi_vif not found")
    if (!uvm_config_db #(virtual apb_if)::get(this, "", "apb_vif", cfg.p_cfg.vif))
      `uvm_fatal("VIF", "apb_vif not found")
    if (!uvm_config_db #(virtual pcie_axi_tb_ctl_if)::get(this, "", "ctl_vif", cfg.ctl_vif))
      `uvm_fatal("VIF", "ctl_vif not found")
    // bridge parameters published by tb_axi_top
    get_param("S_AXI_ID_W",    cfg.s_axi_id_w);
    get_param("M_AXI_ID_W",    cfg.m_axi_id_w);
    get_param("ATU_NUM",       cfg.atu_num);
    get_param("OB_WBUF_DW",    cfg.ob_wbuf_dw);
    get_param("OB_WSEG_DEPTH", cfg.ob_wseg_depth);
    get_param("OB_RBUF_DW",    cfg.ob_rbuf_dw);
    get_param("OB_RSEG_MAX",   cfg.ob_rseg_max);
    get_param("OB_AR_DEPTH",   cfg.ob_ar_depth);
    get_param("IB_RD_MAX",     cfg.ib_rd_max);
    get_param("IB_WR_MAX",     cfg.ib_wr_max);
    configure();
    cfg.apply_params();
    uvm_config_db #(pcie_tl_env_cfg)::set(this, "*", "env_cfg", cfg.env_cfg);
    uvm_config_db #(pcie_axi_cfg)   ::set(this, "*", "axi_cfg", cfg);
    env        = pcie_axi_env::type_id::create("env", this);
    fc_chk     = pcie_adv_fc_checker::type_id::create("fc_chk", this);
    fc_chk.cfg = cfg.env_cfg;
  endfunction

  function void connect_phase(uvm_phase phase);
    super.connect_phase(phase);
    env.link_agt.mon.rx_ap.connect(fc_chk.rx_imp);
    env.link_agt.mon.tx_ap.connect(fc_chk.tx_imp);
  endfunction

  function void end_of_elaboration_phase(uvm_phase phase);
    if (uvm_report_enabled(UVM_HIGH)) uvm_top.print_topology();
  endfunction

  task run_phase(uvm_phase phase);
    uvm_object        obj;
    uvm_sequence_base vseq;
    process           wd;
    uvm_factory       f = uvm_factory::get();
    phase.raise_objection(this);
    phase.phase_done.set_drain_time(this, 1us);
    obj = f.create_object_by_name(vseq_name(), get_full_name(), "vseq");
    if (!$cast(vseq, obj) || vseq == null)
      `uvm_fatal("TEST", {"cannot create virtual sequence ", vseq_name()})
    `uvm_info("TEST", {"starting ", vseq_name()}, UVM_LOW)
    // simulation-time watchdog (+TIMEOUT_US=<n>)
    fork
      begin
        int unsigned to_us = 5000;
        wd = process::self();
        void'($value$plusargs("TIMEOUT_US=%d", to_us));
        #(to_us * 1us);
        `uvm_fatal("WATCHDOG", $sformatf("test did not finish within %0d us (deadlock?)", to_us))
      end
    join_none
    vseq.start(env.vseqr);
    if (wd != null) wd.kill();
    phase.drop_objection(this);
  endtask

  // 12.8 item 1: an assertion failure fails the test on every simulator (on VCS
  // an assertion $error does not stop the run and is not a UVM_ERROR)
  function void check_phase(uvm_phase phase);
    super.check_phase(phase);
    if (pcie_axi_sva_pkg::n_fail != 0)
      `uvm_error("SVA_FAIL", $sformatf("%0d assertion failure(s) in the interfaces / bind checkers",
                                       pcie_axi_sva_pkg::n_fail))
  endfunction

  function void report_phase(uvm_phase phase);
    uvm_report_server rs = uvm_report_server::get_server();
    int n_err = rs.get_severity_count(UVM_ERROR) + rs.get_severity_count(UVM_FATAL) +
                ((phase == null && pcie_axi_sva_pkg::n_fail != 0) ? 1 : 0);
    $display("\n==================================================================");
    $display("  %s : %s  (UVM_ERROR+UVM_FATAL = %0d)", get_type_name(),
             (n_err == 0) ? "TEST PASSED" : "TEST FAILED", n_err);
    $display("==================================================================\n");
  endfunction

  // A UVM_FATAL skips report_phase; still print the result banner
  function void pre_abort();
    report_phase(null);
  endfunction

endclass : pcie_axi_base_test

// -----------------------------------------------------------------------------
// AX-01 register access
class pcie_axi_reg_test extends pcie_axi_base_test;
  `uvm_component_utils(pcie_axi_reg_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  virtual function string vseq_name(); return "pcie_axi_reg_vseq"; endfunction
endclass

// AX-02 single-beat write and read back
class pcie_axi_smoke_test extends pcie_axi_base_test;
  `uvm_component_utils(pcie_axi_smoke_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  virtual function string vseq_name(); return "pcie_axi_smoke_vseq"; endfunction
endclass

// one outbound write burst (5.6 WSTRB pattern) checked in the Host memory
class pcie_axi_wr_smoke_test extends pcie_axi_base_test;
  `uvm_component_utils(pcie_axi_wr_smoke_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  virtual function string vseq_name(); return "pcie_axi_wr_smoke_vseq"; endfunction
endclass

// one outbound read burst checked against the Host memory
class pcie_axi_rd_smoke_test extends pcie_axi_base_test;
  `uvm_component_utils(pcie_axi_rd_smoke_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  virtual function string vseq_name(); return "pcie_axi_rd_smoke_vseq"; endfunction
endclass

// =============================================================================
// Tests of 12.7 (one class per test; the virtual sequence does the work)
// =============================================================================
`define PCIE_AXI_TEST(TNAME, VNAME) \
class TNAME extends pcie_axi_base_test; \
  `uvm_component_utils(TNAME) \
  function new(string name, uvm_component parent); super.new(name, parent); endfunction \
  virtual function string vseq_name(); return `"VNAME`"; endfunction \
endclass

// ---- directed / basic function ----
`PCIE_AXI_TEST(pcie_axi_wr_burst_test,        pcie_axi_wr_burst_vseq)          // AX-03
`PCIE_AXI_TEST(pcie_axi_wr_mps128_test,       pcie_axi_wr_mps128_vseq)         // AX-04
`PCIE_AXI_TEST(pcie_axi_wr_strb_test,         pcie_axi_wr_strb_vseq)           // AX-05
`PCIE_AXI_TEST(pcie_axi_wr_zero_strb_test,    pcie_axi_wr_zero_strb_vseq)      // AX-06
`PCIE_AXI_TEST(pcie_axi_wr_unaligned_test,    pcie_axi_wr_unaligned_vseq)      // AX-07
`PCIE_AXI_TEST(pcie_axi_hs_test,              pcie_axi_hs_vseq)                // AX-08
`PCIE_AXI_TEST(pcie_axi_rd_burst_test,        pcie_axi_rd_burst_vseq)          // AX-09
`PCIE_AXI_TEST(pcie_axi_rd_mrrs_test,         pcie_axi_rd_mrrs_vseq)           // AX-10
`PCIE_AXI_TEST(pcie_axi_rd_split_test,        pcie_axi_rd_split_vseq)          // AX-11
`PCIE_AXI_TEST(pcie_axi_rd_multi_id_test,     pcie_axi_rd_multi_id_vseq)       // AX-12
`PCIE_AXI_TEST(pcie_axi_rd_backpressure_test, pcie_axi_rd_backpressure_vseq)   // AX-13
`PCIE_AXI_TEST(pcie_axi_rd_unaligned_test,    pcie_axi_rd_unaligned_vseq)      // AX-14
`PCIE_AXI_TEST(pcie_axi_atu_test,             pcie_axi_atu_vseq)               // AX-16
`PCIE_AXI_TEST(pcie_axi_4k_test,              pcie_axi_4k_vseq)                // AX-17
`PCIE_AXI_TEST(pcie_axi_ib_wr_test,           pcie_axi_ib_wr_vseq)             // AX-18
`PCIE_AXI_TEST(pcie_axi_ib_rd_test,           pcie_axi_ib_rd_vseq)             // AX-19
`PCIE_AXI_TEST(pcie_axi_ib_order_test,        pcie_axi_ib_order_vseq)          // AX-20
`PCIE_AXI_TEST(pcie_axi_ib_attr_test,         pcie_axi_ib_attr_vseq)           // AX-21

// AX-15: few PH / PD credits and a slow link keep the MWr inside the TL long
// after their early B
class pcie_axi_wr_then_rd_test extends pcie_axi_base_test;
  `uvm_component_utils(pcie_axi_wr_then_rd_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  virtual function string vseq_name(); return "pcie_axi_wr_then_rd_vseq"; endfunction
  virtual function void configure();
    cfg.env_cfg.link_cfg.init_ph        = 2;
    cfg.env_cfg.link_cfg.init_pd        = 16;      // one 256B MWr
    cfg.env_cfg.link_cfg.tx_ready_pct   = 25;
    cfg.env_cfg.link_cfg.credit_ret_min = 20;
    cfg.env_cfg.link_cfg.credit_ret_max = 80;
  endfunction
endclass

// ---- error injection ----
`PCIE_AXI_TEST(pcie_axi_atu_miss_test,        pcie_axi_atu_miss_vseq)          // AX-30
`PCIE_AXI_TEST(pcie_axi_unsup_test,           pcie_axi_unsup_vseq)             // AX-31
`PCIE_AXI_TEST(pcie_axi_4k_cross_test,        pcie_axi_4k_cross_vseq)          // AX-32
`PCIE_AXI_TEST(pcie_axi_bme_test,             pcie_axi_bme_vseq)               // AX-33
`PCIE_AXI_TEST(pcie_axi_rd_ur_test,           pcie_axi_rd_ur_vseq)             // AX-34
`PCIE_AXI_TEST(pcie_axi_rd_ca_crs_test,       pcie_axi_rd_ca_crs_vseq)         // AX-35
`PCIE_AXI_TEST(pcie_axi_rd_poison_test,       pcie_axi_rd_poison_vseq)         // AX-36
`PCIE_AXI_TEST(pcie_axi_rd_cto_test,          pcie_axi_rd_cto_vseq)            // AX-37
`PCIE_AXI_TEST(pcie_axi_link_down_wr_test,    pcie_axi_link_down_wr_vseq)      // AX-38
`PCIE_AXI_TEST(pcie_axi_link_down_rd_test,    pcie_axi_link_down_rd_vseq)      // AX-39
`PCIE_AXI_TEST(pcie_axi_link_down_idle_test,  pcie_axi_link_down_idle_vseq)    // AX-40
`PCIE_AXI_TEST(pcie_axi_cpl_len_test,         pcie_axi_cpl_len_vseq)           // AX-41
`PCIE_AXI_TEST(pcie_axi_ib_err_test,          pcie_axi_ib_err_vseq)            // AX-42
`PCIE_AXI_TEST(pcie_axi_mps_change_test,      pcie_axi_mps_change_vseq)        // AX-43
`PCIE_AXI_TEST(pcie_axi_irq_test,             pcie_axi_irq_vseq)               // AX-44
`PCIE_AXI_TEST(pcie_axi_ib_en_toggle_test,    pcie_axi_ib_en_toggle_vseq)      // AX-45
`PCIE_AXI_TEST(pcie_axi_link_pulse_test,      pcie_axi_link_pulse_vseq)        // AX-46
`PCIE_AXI_TEST(pcie_axi_mrrs_neg_test,        pcie_axi_mrrs_neg_vseq)          // AX-47
`PCIE_AXI_TEST(pcie_axi_reset_test,           pcie_axi_reset_vseq)             // AX-48
`PCIE_AXI_TEST(pcie_axi_proto_viol_test,      pcie_axi_proto_viol_vseq)        // AX-49

// ---- random / stress ----
`PCIE_AXI_TEST(pcie_axi_ob_rand_test,         pcie_axi_ob_rand_vseq)           // AX-50
`PCIE_AXI_TEST(pcie_axi_ib_rand_test,         pcie_axi_ib_rand_vseq)           // AX-51
`PCIE_AXI_TEST(pcie_axi_mixed_rand_test,      pcie_axi_mixed_rand_vseq)        // AX-52
`PCIE_AXI_TEST(pcie_axi_err_rand_test,        pcie_axi_err_rand_vseq)          // AX-54
`PCIE_AXI_TEST(pcie_axi_link_flap_rand_test,  pcie_axi_link_flap_rand_vseq)    // AX-55

// AX-53: few P / NP credits, low tx_ready (completion delays set by the sequence)
class pcie_axi_fc_stress_test extends pcie_axi_base_test;
  `uvm_component_utils(pcie_axi_fc_stress_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  virtual function string vseq_name(); return "pcie_axi_fc_stress_vseq"; endfunction
  virtual function void configure();
    cfg.env_cfg.link_cfg.init_ph        = 4;
    cfg.env_cfg.link_cfg.init_pd        = 32;      // two 256B MWr
    cfg.env_cfg.link_cfg.init_nph       = 2;
    cfg.env_cfg.link_cfg.init_npd       = 2;
    cfg.env_cfg.link_cfg.tx_ready_pct   = 20;
    cfg.env_cfg.link_cfg.credit_ret_min = 20;
    cfg.env_cfg.link_cfg.credit_ret_max = 100;
  endfunction
endclass
