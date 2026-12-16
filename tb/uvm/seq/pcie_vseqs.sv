// =============================================================================
// pcie_vseqs.sv
// Virtual sequences (one per test scenario)
// =============================================================================
class pcie_base_vseq extends uvm_sequence;
  `uvm_object_utils(pcie_base_vseq)
  `uvm_declare_p_sequencer(pcie_tl_vseqr)

  pcie_tl_env_cfg cfg;

  function new(string name = "pcie_base_vseq");
    super.new(name);
  endfunction

  task pre_body();
    cfg = p_sequencer.cfg;
  endtask

  task enumerate(bit full_dump = 0);
    pcie_rc_enum_seq s = pcie_rc_enum_seq::type_id::create("enum");
    s.full_dump = full_dump;
    s.start(p_sequencer.link_seqr, this);
  endtask

  // Host completer, runs for the rest of the test
  task start_host(int unsigned ep_pct = 0);
    pcie_rc_responder_seq s = pcie_rc_responder_seq::type_id::create("host");
    s.ep_pct = ep_pct;
    fork
      s.start(p_sequencer.link_seqr, this);
    join_none
  endtask

  task rc_traffic(int unsigned n, int unsigned wr_pct = 50, int unsigned ep_pct = 0);
    pcie_rc_mem_rand_seq s = pcie_rc_mem_rand_seq::type_id::create("rc_mem");
    s.num_txn = n;
    s.wr_pct  = wr_pct;
    s.ep_pct  = ep_pct;
    s.start(p_sequencer.link_seqr, this);
  endtask

  task app_traffic(int unsigned n, int unsigned wr_pct = 50);
    pcie_app_rand_seq s = pcie_app_rand_seq::type_id::create("app");
    s.num_txn    = n;
    s.wr_pct     = wr_pct;
    s.max_wr_len = cfg.mps_dw();
    s.start(p_sequencer.req_seqr, this);
  endtask

  // Wait until the scoreboard has nothing outstanding for `quiet` consecutive
  // cycles (all requests answered, all writes landed). Error after `max_cycles`.
  task settle(int unsigned quiet = 200, int unsigned max_cycles = 200000);
    int unsigned q = 0;
    for (int unsigned n = 0; n < max_cycles; n++) begin
      @(posedge cfg.link_cfg.vif.clk);
      q = p_sequencer.sb.is_idle() ? q + 1 : 0;
      if (q >= quiet) return;
    end
    `uvm_error("SETTLE", $sformatf("DUT not idle after %0d cycles", max_cycles))
  endtask

  task body();
    enumerate();
  endtask
endclass : pcie_base_vseq

// -----------------------------------------------------------------------------
class pcie_enum_vseq extends pcie_base_vseq;
  `uvm_object_utils(pcie_enum_vseq)
  function new(string name = "pcie_enum_vseq"); super.new(name); endfunction
  task body();
    enumerate(1);
    settle(200);
  endtask
endclass

class pcie_rc_mem_vseq extends pcie_base_vseq;
  `uvm_object_utils(pcie_rc_mem_vseq)
  function new(string name = "pcie_rc_mem_vseq"); super.new(name); endfunction
  task body();
    enumerate();
    rc_traffic(cfg.num_rc_txn);
    settle();
  endtask
endclass

class pcie_app_dma_vseq extends pcie_base_vseq;
  `uvm_object_utils(pcie_app_dma_vseq)
  function new(string name = "pcie_app_dma_vseq"); super.new(name); endfunction
  task body();
    enumerate();
    start_host();
    app_traffic(cfg.num_app_txn);
    settle();
  endtask
endclass

class pcie_mixed_vseq extends pcie_base_vseq;
  `uvm_object_utils(pcie_mixed_vseq)
  function new(string name = "pcie_mixed_vseq"); super.new(name); endfunction
  task body();
    enumerate();
    start_host();
    fork
      rc_traffic(cfg.num_rc_txn);
      app_traffic(cfg.num_app_txn);
    join
    settle();
  endtask
endclass

class pcie_ur_vseq extends pcie_base_vseq;
  `uvm_object_utils(pcie_ur_vseq)
  function new(string name = "pcie_ur_vseq"); super.new(name); endfunction
  task body();
    pcie_rc_ur_seq s = pcie_rc_ur_seq::type_id::create("ur");
    enumerate();
    s.num_txn = 60;
    s.start(p_sequencer.link_seqr, this);
    // Memory Space disabled: BAR0 accesses become UR too
    begin
      pcie_rc_mem_disable_seq m = pcie_rc_mem_disable_seq::type_id::create("mse_off");
      m.start(p_sequencer.link_seqr, this);
    end
    settle();
  endtask
endclass

class pcie_err_vseq extends pcie_base_vseq;
  `uvm_object_utils(pcie_err_vseq)
  function new(string name = "pcie_err_vseq"); super.new(name); endfunction
  task body();
    pcie_rc_err_seq s = pcie_rc_err_seq::type_id::create("err");
    enumerate();
    s.num_txn = 60;
    s.start(p_sequencer.link_seqr, this);
    rc_traffic(50);                               // the DUT keeps working afterwards
    settle();
  endtask
endclass

// Application reads hitting a host region that answers with UR
class pcie_app_ur_vseq extends pcie_base_vseq;
  `uvm_object_utils(pcie_app_ur_vseq)
  function new(string name = "pcie_app_ur_vseq"); super.new(name); endfunction
  task body();
    pcie_app_rand_seq s = pcie_app_rand_seq::type_id::create("app_ur");
    cfg.link_cfg.ur_base  = 64'h0000_0000_DEAD_0000;
    cfg.link_cfg.ur_limit = 64'h0000_0000_DEAD_FFFF;
    enumerate();
    start_host();
    s.num_txn    = 40;
    s.wr_pct     = 20;
    s.max_wr_len = cfg.mps_dw();
    s.addr_base  = 64'h0000_0000_DEAD_0000;
    s.addr_mask  = 64'h0000_0000_0000_F000;
    s.start(p_sequencer.req_seqr, this);
    app_traffic(40);                              // normal traffic afterwards
    settle();
  endtask
endclass

// -----------------------------------------------------------------------------
// Poisoned TLPs (G-03). Two phases: Parity Error Response off, then on.
// Each phase: directed poisoned CfgWr0 / MWr, random RC traffic with 20%
// poisoned MWr, application DMA with 25% poisoned host CplD; then the error
// status bits are checked against what the scoreboard predicted and cleared.
// -----------------------------------------------------------------------------
class pcie_poison_vseq extends pcie_base_vseq;
  `uvm_object_utils(pcie_poison_vseq)
  function new(string name = "pcie_poison_vseq"); super.new(name); endfunction
  task body();
    enumerate();
    start_host(25);
    for (int ph = 0; ph < 2; ph++) begin
      int unsigned p0 = p_sequencer.sb.exp_poisoned;
      int unsigned c0 = p_sequencer.sb.exp_poison_cpl;
      pcie_rc_poison_dir_seq    d  = pcie_rc_poison_dir_seq::type_id::create("poison_dir");
      pcie_rc_poison_status_seq st = pcie_rc_poison_status_seq::type_id::create("poison_sts");
      d.per = ph[0];
      d.start(p_sequencer.link_seqr, this);
      fork
        rc_traffic(cfg.num_rc_txn / 2, 50, 20);
        app_traffic(cfg.num_app_txn / 2, 30);
      join
      settle();
      st.exp_dpe  = (p_sequencer.sb.exp_poisoned > p0);
      st.exp_nfed = st.exp_dpe;
      st.exp_mdpe = ph[0] && (p_sequencer.sb.exp_poison_cpl > c0);
      if (ph == 1 && !st.exp_mdpe)
        `uvm_warning("POISON", "no poisoned completion in the PER=1 phase: MDPE set path not exercised")
      st.start(p_sequencer.link_seqr, this);
    end
    settle();
  endtask
endclass
