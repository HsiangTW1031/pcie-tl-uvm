// =============================================================================
// pcie_tl_tests.sv
// =============================================================================
class pcie_tl_base_test extends uvm_test;
  `uvm_component_utils(pcie_tl_base_test)

  pcie_tl_env     env;
  pcie_tl_env_cfg cfg;

  function new(string name, uvm_component parent);
    super.new(name, parent);
  endfunction

  // Override in derived tests to change knobs
  virtual function void configure();
  endfunction

  // Virtual sequence started by run_phase
  virtual function string vseq_name();
    return "pcie_base_vseq";
  endfunction

  function void build_phase(uvm_phase phase);
    super.build_phase(phase);
    cfg = pcie_tl_env_cfg::type_id::create("cfg");
    if (!uvm_config_db #(virtual pcie_link_if)::get(this, "", "link_vif", cfg.link_cfg.vif))
      `uvm_fatal("VIF", "link_vif not found")
    if (!uvm_config_db #(virtual pcie_req_if)::get(this, "", "req_vif", cfg.req_cfg.vif))
      `uvm_fatal("VIF", "req_vif not found")
    if (!uvm_config_db #(virtual pcie_tgt_if)::get(this, "", "tgt_vif", cfg.tgt_cfg.vif))
      `uvm_fatal("VIF", "tgt_vif not found")
    void'($value$plusargs("NUM_RC_TXN=%d",  cfg.num_rc_txn));
    void'($value$plusargs("NUM_APP_TXN=%d", cfg.num_app_txn));
    configure();
    uvm_config_db #(pcie_tl_env_cfg)::set(this, "*", "env_cfg", cfg);
    env = pcie_tl_env::type_id::create("env", this);
  endfunction

  function void end_of_elaboration_phase(uvm_phase phase);
    if (uvm_report_enabled(UVM_HIGH)) uvm_top.print_topology();
  endfunction

  task run_phase(uvm_phase phase);
    uvm_object    obj;
    uvm_sequence_base vseq;
    process       wd;
    uvm_factory   f = uvm_factory::get();
    phase.raise_objection(this);
    phase.phase_done.set_drain_time(this, 1us);
    obj = f.create_object_by_name(vseq_name(), get_full_name(), "vseq");
    if (!$cast(vseq, obj) || vseq == null)
      `uvm_fatal("TEST", {"cannot create virtual sequence ", vseq_name()})
    `uvm_info("TEST", {"starting ", vseq_name()}, UVM_LOW)
    // Simulation-time watchdog: a DUT deadlock fails the test instead of
    // hanging the regression. Longest passing test is ~0.5 ms; override with
    // +TIMEOUT_US=<n> for long random runs.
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

  function void report_phase(uvm_phase phase);
    uvm_report_server rs = uvm_report_server::get_server();
    int n_err = rs.get_severity_count(UVM_ERROR) + rs.get_severity_count(UVM_FATAL);
    $display("\n==================================================================");
    $display("  %s : %s  (UVM_ERROR+UVM_FATAL = %0d)", get_type_name(),
             (n_err == 0) ? "TEST PASSED" : "TEST FAILED", n_err);
    $display("==================================================================\n");
  endfunction

  // A UVM_FATAL skips report_phase; still print the result banner so
  // regression scripts see TEST FAILED instead of no result.
  function void pre_abort();
    report_phase(null);
  endfunction

endclass : pcie_tl_base_test

// -----------------------------------------------------------------------------
class pcie_tl_enum_test extends pcie_tl_base_test;
  `uvm_component_utils(pcie_tl_enum_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  virtual function string vseq_name(); return "pcie_enum_vseq"; endfunction
endclass

class pcie_tl_rc_mem_test extends pcie_tl_base_test;
  `uvm_component_utils(pcie_tl_rc_mem_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  virtual function string vseq_name(); return "pcie_rc_mem_vseq"; endfunction
endclass

// Max_Payload_Size = 128B: more completion splitting / tighter MWr limit
class pcie_tl_mps128_test extends pcie_tl_base_test;
  `uvm_component_utils(pcie_tl_mps128_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  virtual function void configure(); cfg.mps_program = 3'd0; endfunction
  virtual function string vseq_name(); return "pcie_mixed_vseq"; endfunction
endclass

class pcie_tl_app_dma_test extends pcie_tl_base_test;
  `uvm_component_utils(pcie_tl_app_dma_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  virtual function string vseq_name(); return "pcie_app_dma_vseq"; endfunction
endclass

class pcie_tl_mixed_test extends pcie_tl_base_test;
  `uvm_component_utils(pcie_tl_mixed_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  virtual function string vseq_name(); return "pcie_mixed_vseq"; endfunction
endclass

// Tight partner credits, slow UpdateFC and heavy back-pressure everywhere
class pcie_tl_fc_stress_test extends pcie_tl_base_test;
  `uvm_component_utils(pcie_tl_fc_stress_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  virtual function void configure();
    cfg.link_cfg.init_ph        = 2;
    cfg.link_cfg.init_pd        = 16;     // exactly one 256B MWr
    cfg.link_cfg.init_nph       = 1;
    cfg.link_cfg.init_npd       = 1;
    cfg.link_cfg.init_cplh      = 2;
    cfg.link_cfg.init_cpld      = 16;
    cfg.link_cfg.fc_inf         = 6'b000000;
    cfg.link_cfg.credit_ret_min = 10;
    cfg.link_cfg.credit_ret_max = 80;
    cfg.link_cfg.tx_ready_pct   = 40;
    cfg.req_cfg.cpl_ready_pct   = 30;
    cfg.tgt_cfg.wr_ready_pct    = 40;
    cfg.tgt_cfg.rd_ready_pct    = 40;
    cfg.tgt_cfg.rd_lat_max      = 20;
    cfg.num_rc_txn              = 120;
    cfg.num_app_txn             = 120;
  endfunction
  virtual function string vseq_name(); return "pcie_mixed_vseq"; endfunction
endclass

class pcie_tl_ur_test extends pcie_tl_base_test;
  `uvm_component_utils(pcie_tl_ur_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  virtual function string vseq_name(); return "pcie_ur_vseq"; endfunction
endclass

class pcie_tl_err_test extends pcie_tl_base_test;
  `uvm_component_utils(pcie_tl_err_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  virtual function string vseq_name(); return "pcie_err_vseq"; endfunction
endclass

class pcie_tl_app_ur_test extends pcie_tl_base_test;
  `uvm_component_utils(pcie_tl_app_ur_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  virtual function string vseq_name(); return "pcie_app_ur_vseq"; endfunction
endclass

class pcie_tl_poison_test extends pcie_tl_base_test;
  `uvm_component_utils(pcie_tl_poison_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  virtual function string vseq_name(); return "pcie_poison_vseq"; endfunction
endclass

class pcie_tl_cpl_timeout_test extends pcie_tl_base_test;
  `uvm_component_utils(pcie_tl_cpl_timeout_test)
  function new(string name, uvm_component parent); super.new(name, parent); endfunction
  virtual function string vseq_name(); return "pcie_cpl_timeout_vseq"; endfunction
endclass
