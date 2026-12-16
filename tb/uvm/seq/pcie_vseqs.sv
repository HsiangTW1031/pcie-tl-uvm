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

// -----------------------------------------------------------------------------
// Completion Timeout (G-02)
//   A: DevCtl2 = 0010b (L = 4096 us), random RC + application traffic, the host
//      drops / partially answers / answers late (inside the quarantine) some reads
//   B: Completion Timeout Disable: a dropped read must not time out and must not
//      set Non-Fatal Error Detected; after re-enabling it times out
//   C: 0001b (L = 64 us): one dropped read, one read answered after the timeout
//   D: default 0000b (L = 16384 us) and a reserved value (0101b, treated as default)
//   Each phase ends with the scoreboard idle, no late reply pending and every
//   quarantine expired, so DevCtl2 is never changed with requests in flight.
//   The scoreboard checks each timeout's tag, timing window, quarantine and the
//   Unexpected Completions of late answers.
// -----------------------------------------------------------------------------
class pcie_cpl_timeout_vseq extends pcie_base_vseq;
  `uvm_object_utils(pcie_cpl_timeout_vseq)
  pcie_rc_responder_seq host;
  function new(string name = "pcie_cpl_timeout_vseq"); super.new(name); endfunction

  function int unsigned lim_cyc(bit [3:0] v);
    case (v)
      4'b0001: return 64 * cfg.cto_tick_cycles;
      4'b0010: return 4096 * cfg.cto_tick_cycles;
      default: return 16384 * cfg.cto_tick_cycles;
    endcase
  endfunction

  task clocks(int unsigned n);
    repeat (n) @(posedge cfg.link_cfg.vif.clk);
  endtask

  task cfg_access(bit wr, bit [9:0] regn, inout bit [31:0] data);
    pcie_rc_cfg_access_seq s = pcie_rc_cfg_access_seq::type_id::create("cfg_acc");
    s.wr = wr; s.regn = regn; s.data = data;
    s.start(p_sequencer.link_seqr, this);
    data = s.data;
  endtask

  task set_devctl2(bit [4:0] v);
    bit [31:0] d = {27'h0, v};
    cfg_access(1, 10'd26, d);
    d = 0;
    cfg_access(0, 10'd26, d);
    if (d[4:0] != v) `uvm_error("CTO", $sformatf("DevCtl2 readback %02h, wrote %02h", d[4:0], v))
  endtask

  task app_read(bit [63:0] addr, int unsigned len);
    pcie_app_req_seq s = pcie_app_req_seq::type_id::create("cto_rd");
    s.wr = 0; s.addr = addr; s.len = len;
    s.start(p_sequencer.req_seqr, this);
  endtask

  // wait until n_cto reaches `target` (error after max cycles)
  task wait_cto(int unsigned target, int unsigned max_cycles, string what);
    for (int unsigned n = 0; n < max_cycles; n++) begin
      if (p_sequencer.sb.n_cto >= target) return;
      clocks(1);
    end
    `uvm_error("CTO", $sformatf("%s: no completion timeout within %0d cycles", what, max_cycles))
  endtask

  // all reads answered or timed out, no late reply pending, quarantines over
  task quiesce(int unsigned l);
    settle(200, 400000);
    while (host.late_pending != 0) clocks(1);
    settle(200, 400000);
    clocks(l + l / 4 + 600);
  endtask

  task check_status(bit exp_nfed);
    pcie_rc_poison_status_seq st = pcie_rc_poison_status_seq::type_id::create("cto_sts");
    st.exp_dpe = 0; st.exp_mdpe = 0; st.exp_nfed = exp_nfed;
    st.start(p_sequencer.link_seqr, this);       // checks, then clears (RW1C)
  endtask

  task body();
    int unsigned l, n0, nl0;
    enumerate();
    host = pcie_rc_responder_seq::type_id::create("cto_host");
    fork
      host.start(p_sequencer.link_seqr, this);
    join_none

    // ---------------- A ----------------
    set_devctl2(5'b00010);
    l = lim_cyc(4'b0010);
    host.drop_pct = 8; host.partial_pct = 8; host.late_pct = 8;
    host.late_cycles = l + l / 2;                  // after the timeout, inside the quarantine
    fork
      rc_traffic(cfg.num_rc_txn / 2);
      app_traffic(cfg.num_app_txn / 2, 30);
    join
    quiesce(l);
    host.drop_pct = 0; host.partial_pct = 0; host.late_pct = 0;
    `uvm_info("CTO", $sformatf("phase A: %0d dropped, %0d partial, %0d late reads, %0d timeouts",
                               host.n_dropped, host.n_partial, host.n_late, p_sequencer.sb.n_cto), UVM_LOW)
    if (host.n_dropped + host.n_partial == 0)
      `uvm_warning("CTO", "phase A produced no dropped/partial read")
    check_status(p_sequencer.sb.n_cto != 0);

    // ---------------- B ----------------
    set_devctl2(5'b10010);                         // disabled, value 0010b
    n0 = p_sequencer.sb.n_cto;
    host.drop_next = 1;
    app_read(64'h0000_0000_C700_0000, 4);
    clocks(3 * l);
    if (p_sequencer.sb.n_cto != n0) `uvm_error("CTO", "completion timeout fired while disabled")
    check_status(0);
    set_devctl2(5'b00010);                         // re-enable: the read times out now
    wait_cto(n0 + 1, 2 * l, "after re-enable");
    // a timeout held back by the disable bit must still get a full quarantine:
    // a read well after the scanner revisited the tag (but < L) must not get it
    // (also the scoreboard reuse check)
    clocks(3 * l / 4);
    app_read(64'h0000_0000_C700_1000, 1);
    clocks(5);                                     // request monitor -> scoreboard
    if (p_sequencer.sb.last_rd_tag == p_sequencer.sb.last_cto_tag)
      `uvm_error("CTO", $sformatf("tag %0d reused right after its (held back) timeout",
                                  p_sequencer.sb.last_cto_tag))
    quiesce(l);
    check_status(1);

    // ---------------- C ----------------
    set_devctl2(5'b00001);
    l = lim_cyc(4'b0001);
    n0 = p_sequencer.sb.n_cto;
    host.drop_next   = 1;
    app_read(64'h0000_0000_C710_0000, 2);
    wait_cto(n0 + 1, 4 * l, "0001b dropped read");
    host.late_next   = 1;
    host.late_cycles = l + 3 * l / 4;              // timeout <= 1.25L + 32, quarantine ends > 2L
    nl0 = p_sequencer.sb.n_late_cpl;
    app_read(64'h0000_0000_C720_0000, 2);
    wait_cto(n0 + 2, 4 * l, "0001b late read");
    quiesce(l);
    if (p_sequencer.sb.n_late_cpl != nl0 + 1)
      `uvm_error("CTO", $sformatf("phase C: %0d late completions seen after the timeout, expected 1",
                                  p_sequencer.sb.n_late_cpl - nl0))

    // ---------------- D ----------------
    for (int k = 0; k < 2; k++) begin
      bit [3:0] v = (k == 0) ? 4'b0000 : 4'b0101;
      set_devctl2({1'b0, v});
      l = lim_cyc(v);
      n0 = p_sequencer.sb.n_cto;
      host.drop_next = 1;
      app_read(64'h0000_0000_C730_0000 + k * 64'h1000, 1);
      wait_cto(n0 + 1, 2 * l, $sformatf("DevCtl2 value %04b", v));
      quiesce(l);
    end
    check_status(1);
    set_devctl2(5'b00000);
    settle();
  endtask
endclass
