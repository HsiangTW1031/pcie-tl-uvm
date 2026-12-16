// =============================================================================
// pcie_axi_vseqs.sv
// Virtual sequences of the AXI bridge tests (docs/stage2_axi_bridge.md 12.7)
//
//   pcie_axi_base_vseq    : 12.7 base flow: RC enumeration (pcie_rc_enum_seq)
//                           -> Host model (pcie_rc_responder_seq) -> optional
//                           pre_init() -> APB initialisation of 10.4 ->
//                           scenario() -> settle -> end checks of 12.8 item 2
//   pcie_axi_reg_vseq     : AX-01 register access
//   pcie_axi_smoke_vseq   : AX-02 one single-beat write, one single-beat read back
//   pcie_axi_wr_smoke_vseq: one outbound write burst (5.6 WSTRB pattern) plus a
//                           FULL burst, checked in the Host memory
//   pcie_axi_rd_smoke_vseq: one outbound read burst (2 MRd at MRRS = 128B) plus
//                           unaligned / narrow reads, checked against the Host memory
// =============================================================================

class pcie_axi_base_vseq extends uvm_sequence;
  `uvm_object_utils(pcie_axi_base_vseq)
  `uvm_declare_p_sequencer(pcie_axi_vseqr)

  pcie_axi_cfg          acfg;
  pcie_axi_reg_model    rm;
  virtual pcie_link_if  lvif;
  pcie_rc_responder_seq host;
  pcie_axi_host_seq     ahost;
  bit                   use_host  = 1;       // run a Host model for the whole test
  // Host model: 0 = pcie_rc_responder_seq (existing), 1 = pcie_axi_host_seq
  // (automatic, forgets reads at a link down), 2 = pcie_axi_host_seq manual
  int unsigned          host_kind = 0;
  bit                   allow_either = 0;    // EITHER DWs accepted without a link down (12.8 item 2)
  int unsigned          settle_max = 400000; // cycles
  int unsigned          n_chk_err;

  function new(string name = "pcie_axi_base_vseq");
    super.new(name);
  endfunction

  task pre_body();
    acfg = p_sequencer.acfg;
    rm   = p_sequencer.rm;
    lvif = acfg.env_cfg.link_cfg.vif;
  endtask

  task body();
    enumerate();
    if (use_host) start_host();
    pre_init();
    if (acfg.do_init) init_bridge();
    scenario();
    settle();
    end_checks();
  endtask

  // hooks
  virtual task pre_init();
  endtask
  virtual task scenario();
  endtask

  // ---------------------------------------------------------------------------
  // generic helpers
  // ---------------------------------------------------------------------------
  task clocks(int unsigned n);
    repeat (n) @(lvif.mon_cb);
  endtask

  function void chk(bit ok, string id, string msg);
    if (!ok) begin
      n_chk_err++;
      `uvm_error(id, msg)
    end
  endfunction

  task enumerate();
    pcie_rc_enum_seq s = pcie_rc_enum_seq::type_id::create("enum");
    s.start(p_sequencer.link_seqr, this);
  endtask

  task start_host();
    if (host_kind == 0) begin
      host = pcie_rc_responder_seq::type_id::create("host");
      fork
        host.start(p_sequencer.link_seqr, this);
      join_none
    end else begin
      ahost        = pcie_axi_host_seq::type_id::create("ahost");
      ahost.vsqr   = p_sequencer;
      ahost.manual = (host_kind == 2);
      ahost.acfg   = acfg;
      fork
        ahost.start(p_sequencer.link_seqr, this);
      join_none
      while (!ahost.running) clocks(1);
    end
  endtask

  // ---------------------------------------------------------------------------
  // RC requests on the link (configuration / memory), one sequence each
  // ---------------------------------------------------------------------------
  task rc_op(pcie_axi_rc_op_seq s);
    s.start(p_sequencer.link_seqr, this);
  endtask

  task rc_cfg_wr(bit [9:0] regn, bit [31:0] data, bit [3:0] be = 4'hF);
    pcie_axi_rc_op_seq s = pcie_axi_rc_op_seq::type_id::create("rc_cfg_wr");
    s.op   = pcie_axi_rc_op_seq::OP_CFG_WR;
    s.regn = regn;
    s.data = new[1];
    s.data[0] = data;
    s.fbe  = be;
    rc_op(s);
    chk(s.status == PCIE_CPL_SC, "AXI_VSEQ", $sformatf("CfgWr reg %0d: completion status %0d", regn, s.status));
  endtask

  task rc_cfg_rd(bit [9:0] regn, output bit [31:0] data);
    pcie_axi_rc_op_seq s = pcie_axi_rc_op_seq::type_id::create("rc_cfg_rd");
    s.op   = pcie_axi_rc_op_seq::OP_CFG_RD;
    s.regn = regn;
    rc_op(s);
    data = s.rdata[0];
  endtask

  // BAR0 write (off = BAR offset)
  task rc_mem_wr(bit [31:0] off, bit [31:0] d[], bit [3:0] fbe = 4'hF, bit [3:0] lbe = 4'hF, bit ep = 0);
    pcie_axi_rc_op_seq s = pcie_axi_rc_op_seq::type_id::create("rc_mem_wr");
    s.op   = pcie_axi_rc_op_seq::OP_MEM_WR;
    s.addr = {32'h0, acfg.env_cfg.bar0_addr + off};
    s.data = d;
    s.fbe  = fbe;
    s.lbe  = lbe;
    s.ep   = ep;
    rc_op(s);
  endtask

  // BAR0 read; the TL scoreboard checks the data
  task rc_mem_rd(bit [31:0] off, int unsigned len, output bit [31:0] q[$], input bit [3:0] fbe = 4'hF,
                 bit [3:0] lbe = 4'hF, bit wait_done = 1);
    pcie_axi_rc_op_seq s = pcie_axi_rc_op_seq::type_id::create("rc_mem_rd");
    s.op   = pcie_axi_rc_op_seq::OP_MEM_RD;
    s.addr = {32'h0, acfg.env_cfg.bar0_addr + off};
    s.len  = len;
    s.fbe  = fbe;
    s.lbe  = lbe;
    s.wait_done = wait_done;
    rc_op(s);
    q = s.rdata;
  endtask

  // Host Device Control (reg 18): MPS [7:5] / MRRS [14:12]; the current value
  // comes from the TL scoreboard's configuration-space mirror (no CfgRd)
  task set_host_mps(bit [2:0] enc);
    bit [31:0] v = p_sequencer.tl_sb.cfgm.devctl;
    v[7:5] = enc;
    rc_cfg_wr(10'd18, v);
    acfg.env_cfg.mps_program = enc;          // Host completions stay within the MPS
  endtask

  task set_host_mrrs(bit [2:0] enc);
    bit [31:0] v = p_sequencer.tl_sb.cfgm.devctl;
    v[14:12] = enc;
    rc_cfg_wr(10'd18, v);
  endtask

  // Device Control 2 (reg 26) Completion Timeout range ([3:0])
  task set_cto_range(bit [3:0] r);
    rc_cfg_wr(10'd26, {28'h0, r});
  endtask

  // Command register: Memory Space always on, Bus Master as given
  task set_bme(bit on);
    rc_cfg_wr(10'd1, on ? 32'h0000_0006 : 32'h0000_0002);
  endtask

  // completion timeout limit in cycles (Device Control 2 as mirrored)
  function int unsigned cto_cycles();
    return p_sequencer.tl_sb.cfgm.cto_limit_us() * acfg.env_cfg.cto_tick_cycles;
  endfunction

  // ---------------------------------------------------------------------------
  // link down / up (pcie_adv_link_driver). The TL scoreboard flushes by itself
  // (pcie_axi_tl_scoreboard), pcie_axi_host_seq forgets its reads.
  // ---------------------------------------------------------------------------
  int unsigned n_bounce;

  task link_bounce(int unsigned down_cycles, bit tx_clean = 1, bit wait_up = 1);
    pcie_adv_link_driver d = pcie_adv_link_driver::inst;
    int unsigned n0 = d.n_bounce;
    n_bounce++;
    fork
      d.bounce(down_cycles, tx_clean);
    join_none
    while (d.n_bounce == n0) clocks(1);
    if (!wait_up) return;
    while (!d.link_is_up) clocks(1);
    clocks(4);
  endtask

  function bit link_is_up();
    return pcie_adv_link_driver::inst.link_is_up;
  endfunction

  // ---------------------------------------------------------------------------
  // register helpers
  // ---------------------------------------------------------------------------
  task cnt_clear();
    bit [31:0] c = rm.ctrl;
    c[31] = 1'b1;
    apb_wr(pcie_axi_pkg::REG_CTRL, c);
  endtask

  task cnt_rd(bit [11:0] reg_off, output bit [31:0] v);
    apb_rd(reg_off, v);
  endtask

  task cnt_chk(bit [11:0] reg_off, bit [31:0] exp, string what);
    bit [31:0] v;
    apb_rd(reg_off, v);
    chk(v == exp, "AXI_CNT", $sformatf("%s counter (0x%03h) = %0d, expected %0d", what, reg_off, v, exp));
  endtask

  task set_ctrl(bit ob_en, bit ib_en);
    bit [31:0] c = rm.ctrl;
    c[0]  = ob_en;
    c[1]  = ib_en;
    c[31] = 1'b0;
    apb_wr(pcie_axi_pkg::REG_CTRL, c);
  endtask

  // W1C of the whole INT_STATUS
  task int_clear_all();
    apb_wr(pcie_axi_pkg::REG_INT_STATUS, 32'h003F_FFFF);
  endtask

  // the bits of exp must be set (the end check also accepts no other bit)
  task int_expect(bit [21:0] bits, string what);
    bit [31:0] v;
    apb_rd(pcie_axi_pkg::REG_INT_STATUS, v);
    chk((v[21:0] & bits) == bits, "AXI_INT", $sformatf("%s: INT_STATUS = %06h, bits %06h expected set", what, v[21:0], bits));
    for (int b = 0; b < 22; b++) if (bits[b]) rm.int_set(b);
  endtask

  // OB_ERR_INFO / OB_ERR_ADDR of the first recorded error, then unlock (W1C VALID)
  task ob_err_expect(bit [3:0] code, bit is_wr, bit [31:0] addr, bit [15:0] id, string what, bit unlock = 1);
    bit [31:0] info, a;
    apb_rd(pcie_axi_pkg::REG_OB_ERR_INFO, info);
    apb_rd(pcie_axi_pkg::REG_OB_ERR_ADDR, a);
    chk(info[0] && info[7:4] == code && info[1] == is_wr && info[23:8] == id && a == addr, "AXI_ERR_REC",
        $sformatf("%s: OB_ERR_INFO = %08h (VALID %0d CODE %0d IS_WRITE %0d ID %0h), OB_ERR_ADDR = %08h; expected CODE %0d IS_WRITE %0d ID %0h ADDR %08h",
                  what, info, info[0], info[7:4], info[1], info[23:8], a, code, is_wr, id, addr));
    if (unlock) apb_wr(pcie_axi_pkg::REG_OB_ERR_INFO, 32'h1);
  endtask

  task ib_err_expect(bit is_wr, bit [1:0] resp, bit [31:0] addr, string what, bit unlock = 1);
    bit [31:0] info, a;
    apb_rd(pcie_axi_pkg::REG_IB_ERR_INFO, info);
    apb_rd(pcie_axi_pkg::REG_IB_ERR_ADDR, a);
    chk(info[0] && info[1] == is_wr && info[5:4] == resp && a == addr, "AXI_ERR_REC",
        $sformatf("%s: IB_ERR_INFO = %08h (VALID %0d IS_WRITE %0d RESP %0d), IB_ERR_ADDR = %08h; expected IS_WRITE %0d RESP %0d ADDR %08h",
                  what, info, info[0], info[1], info[5:4], a, is_wr, resp, addr));
    if (unlock) apb_wr(pcie_axi_pkg::REG_IB_ERR_INFO, 32'h1);
  endtask

  // ---------------------------------------------------------------------------
  // response checks of a completed burst
  // ---------------------------------------------------------------------------
  function void chk_bresp(axi4_item it, bit [1:0] exp, string what);
    chk(it.done && !it.aborted && it.resp.size() == 1 && it.resp[0] == exp, "AXI_RESP",
        $sformatf("%s: BRESP %0d, expected %0d (%s)", what, (it.resp.size() != 0) ? it.resp[0] : 2'bxx, exp,
                  it.convert2string()));
  endfunction

  // every beat has RRESP exp; RDATA must be 0 for error beats when zero_err
  function void chk_rresp_all(axi4_item it, bit [1:0] exp, string what, bit zero_err = 1);
    chk(it.done && !it.aborted && it.resp.size() == it.beats(), "AXI_RESP",
        $sformatf("%s: %0d of %0d R beats (%s)", what, it.resp.size(), it.beats(), it.convert2string()));
    foreach (it.resp[k])
      chk(it.resp[k] == exp && (!zero_err || exp == 2'b00 || it.data[k] == 32'h0), "AXI_RESP",
          $sformatf("%s: beat %0d RRESP %0d RDATA %08h, expected RRESP %0d%s", what, k, it.resp[k], it.data[k], exp,
                    (zero_err && exp != 2'b00) ? " RDATA 0" : ""));
  endfunction

  // beats [lo, hi] have RRESP exp
  function void chk_rresp_range(axi4_item it, int lo, int hi, bit [1:0] exp, string what);
    for (int k = lo; k <= hi; k++)
      chk(k < it.resp.size() && it.resp[k] == exp, "AXI_RESP",
          $sformatf("%s: beat %0d RRESP %0d, expected %0d", what, k, (k < it.resp.size()) ? it.resp[k] : 2'bxx, exp));
  endfunction

  // OKAY beats of a size-2 read against the Host memory (error beats skipped)
  function void chk_rd_okay_beats(axi4_item it, string what);
    bit [63:0] p = pcie_of({it.addr[31:2], 2'b00});
    bit [31:0] exp, m;
    for (int k = 0; k < it.data.size(); k++) begin
      if (it.resp[k] != 2'b00) continue;
      m   = pcie_axi_reg_model::bmask(it.lanes(k));
      exp = acfg.env_cfg.link_cfg.host_mem.read(p + 64'(4 * k));
      chk((it.data[k] & m) == (exp & m), "AXI_RD_HOST",
          $sformatf("%s: beat %0d RDATA %08h, Host memory %08h", what, k, it.data[k], exp));
    end
  endfunction

  // fill Host memory DWs [p, p + 4n) with a recognisable pattern
  function void host_fill(bit [63:0] p, int unsigned n, bit [31:0] tag);
    for (int unsigned i = 0; i < n; i++)
      acfg.env_cfg.link_cfg.host_mem.write(p + 64'(4 * i), tag ^ (32'(i) << 2) ^ 32'(p[31:0] + 4 * i), 4'hF);
  endfunction

  // wait until a burst is complete (or aborted)
  task wait_done(axi4_item it);
    axi4_base_seq::wait_item(it);
  endtask

  // ---------------------------------------------------------------------------
  // APB
  // ---------------------------------------------------------------------------
  task apb_wr(bit [11:0] addr, bit [31:0] data, bit [3:0] strb = 4'hF);
    apb_rw_seq s = apb_rw_seq::type_id::create("apb_wr");
    s.write = 1;
    s.addr  = addr;
    s.data  = data;
    s.strb  = strb;
    s.start(p_sequencer.apb_seqr, this);
  endtask

  task apb_rd(bit [11:0] addr, output bit [31:0] data);
    apb_rw_seq s = apb_rw_seq::type_id::create("apb_rd");
    s.write = 0;
    s.addr  = addr;
    s.start(p_sequencer.apb_seqr, this);
    data = s.data;
  endtask

  // read and compare the bits of mask (the predictor checks every read as well)
  task apb_chk(bit [11:0] addr, bit [31:0] exp, bit [31:0] mask = 32'hFFFF_FFFF);
    bit [31:0] v;
    apb_rd(addr, v);
    chk((v & mask) == (exp & mask), "AXI_VSEQ",
        $sformatf("APB 0x%03h = %08h, expected %08h (mask %08h)", addr, v, exp, mask));
  endtask

  task init_bridge();
    pcie_axi_init_seq s = pcie_axi_init_seq::type_id::create("init");
    s.cfg = acfg;
    s.rm  = rm;
    s.start(p_sequencer.apb_seqr, this);
  endtask

  // CTRL with the current enables and a new MRRS
  task set_mrrs(bit [2:0] enc);
    bit [31:0] c = rm.ctrl;
    c[10:8] = enc;
    c[31]   = 1'b0;
    apb_wr(pcie_axi_pkg::REG_CTRL, c);
  endtask

  // ---------------------------------------------------------------------------
  // S_AXI
  // ---------------------------------------------------------------------------
  task axi_issue(axi4_item it, bit wait_done = 1);
    axi4_burst_seq s = axi4_burst_seq::type_id::create("burst");
    s.it        = it;
    s.wait_done = wait_done;
    s.start(p_sequencer.s_seqr, this);
  endtask

  // INCR write; data / strb default to random data and the legal lanes
  task axi_write(output axi4_item it, input bit [31:0] addr, int unsigned beats, bit [15:0] id = 0,
                 bit [2:0] size = 3'd2, bit wait_done = 1);
    it = axi4_base_seq::mk(AXI_WRITE, id, addr, beats - 1, size);
    axi_issue(it, wait_done);
  endtask

  task axi_read(output axi4_item it, input bit [31:0] addr, int unsigned beats, bit [15:0] id = 0,
                bit [2:0] size = 3'd2, bit wait_done = 1);
    it = axi4_base_seq::mk(AXI_READ, id, addr, beats - 1, size);
    axi_issue(it, wait_done);
  endtask

  // ---------------------------------------------------------------------------
  // Host memory helpers (AXI address -> PCIe address through the reg model)
  // ---------------------------------------------------------------------------
  function bit [63:0] pcie_of(bit [31:0] axi_addr);
    bit [63:0] p;
    int        idx;
    if (!rm.translate(axi_addr, p, idx)) `uvm_error("AXI_VSEQ", $sformatf("%08h hits no ATU window", axi_addr))
    return p;
  endfunction

  // every written byte of a completed OKAY write burst is in the Host memory
  // (only valid when no later write overlapped it)
  function void check_wr_in_host(axi4_item it);
    bit [63:0] p = pcie_of({it.addr[31:2], 2'b00});
    bit [31:0] act, m;
    chk(it.done && it.is_okay(), "AXI_WR_HOST", {"write did not complete with OKAY: ", it.convert2string()});
    for (int k = 0; k < it.beats(); k++) begin
      m   = pcie_axi_reg_model::bmask(it.strb[k]);
      act = acfg.env_cfg.link_cfg.host_mem.read(p + 64'(4 * k));
      chk((act & m) == (it.data[k] & m), "AXI_WR_HOST",
          $sformatf("beat %0d: Host memory %016h = %08h, written %08h (strb %04b) by %s", k, p + 64'(4 * k), act,
                    it.data[k], it.strb[k], it.convert2string()));
    end
  endfunction

  // read data of a completed INCR read burst (size 2) against the Host memory
  function void check_rd_vs_host(axi4_item it);
    bit [63:0] p = pcie_of({it.addr[31:2], 2'b00});
    bit [31:0] exp, m;
    chk(it.done && it.data.size() == it.beats() && it.is_okay(), "AXI_RD_HOST",
        {"read did not complete with OKAY: ", it.convert2string()});
    for (int k = 0; k < it.beats() && k < it.data.size(); k++) begin
      m   = pcie_axi_reg_model::bmask(it.lanes(k));
      exp = acfg.env_cfg.link_cfg.host_mem.read(p + 64'(4 * k));
      chk((it.data[k] & m) == (exp & m), "AXI_RD_HOST",
          $sformatf("beat %0d: RDATA %08h, Host memory %016h = %08h (lanes %04b) %s", k, it.data[k],
                    p + 64'(4 * k), exp, it.lanes(k), it.convert2string()));
    end
  endfunction

  // ---------------------------------------------------------------------------
  // quiescence and end-of-test checks (12.8 item 2)
  // ---------------------------------------------------------------------------
  function bit all_idle();
    return p_sequencer.tl_sb.is_idle() && p_sequencer.ob_sb.is_idle() && p_sequencer.ib_sb.is_idle() &&
           p_sequencer.s_drv.n_outstanding() == 0 && p_sequencer.m_drv.is_idle() &&
           p_sequencer.s_mon.n_outstanding() == 0 && p_sequencer.m_mon.n_outstanding() == 0;
  endfunction

  task settle(int unsigned quiet = 0);
    int unsigned q = 0;
    int unsigned n;
    if (quiet == 0) quiet = acfg.settle_quiet;
    for (n = 0; n < settle_max && q < quiet; n++) begin
      @(lvif.mon_cb);
      q = all_idle() ? q + 1 : 0;
    end
    if (q < quiet)
      `uvm_error("AXI_SETTLE", $sformatf("traffic not quiet after %0d cycles (tl %0d ob %0d ib %0d s_drv %0d m_drv %0d)",
                                         settle_max, p_sequencer.tl_sb.is_idle(), p_sequencer.ob_sb.is_idle(),
                                         p_sequencer.ib_sb.is_idle(), p_sequencer.s_drv.n_outstanding(),
                                         p_sequencer.m_drv.is_idle()))
  endtask

  task end_checks();
    bit [31:0] v, e;
    string     s;
    virtual pcie_tgt_if tv = acfg.env_cfg.tgt_cfg.vif;
    // STATUS (10.1), every field: the traffic is quiet, so both idle bits are 1
    e = {tv.mon_cb.cfg_completer_id, 6'h0, 1'b1, 1'b1, 1'b0, tv.mon_cb.cfg_mps, 1'b0,
         tv.mon_cb.cfg_bus_master_en, tv.mon_cb.cfg_mem_en, lvif.mon_cb.link_up};
    apb_rd(pcie_axi_pkg::REG_STATUS, v);
    chk(v == e, "AXI_END", $sformatf("STATUS = %08h at the end, expected %08h", v, e));
    // counters (10.1) against the events seen on the ports since the last CNT_CLR / reset
    for (int i = 0; i < 8; i++) begin
      apb_rd(pcie_axi_pkg::REG_CNT_OB_WR_BURST + 12'(4 * i), v);
      chk(v == rm.cnt_exp[i], "AXI_END", $sformatf("counter 0x%03h = %0d at the end, expected %0d",
                                                   pcie_axi_pkg::REG_CNT_OB_WR_BURST + 12'(4 * i), v, rm.cnt_exp[i]));
    end
    apb_rd(pcie_axi_pkg::REG_INT_STATUS, v);
    s = rm.int_check(v[21:0]);
    chk(s == "", "AXI_END", s);
    p_sequencer.ob_sb.check_host_mem();
    p_sequencer.ib_sb.check_mem();
    // 12.8 item 2: EITHER DWs only in tests with a link down (or a reset)
    if (pcie_adv_link_driver::inst.n_bounce == 0 && !allow_either)
      chk(p_sequencer.ob_sb.n_either_dw == 0, "AXI_END",
          $sformatf("%0d EITHER DWs in the outbound scoreboard without any link down", p_sequencer.ob_sb.n_either_dw));
    `uvm_info("AXI_VSEQ", $sformatf("outbound scoreboard: %0d EITHER DWs, %0d link downs", p_sequencer.ob_sb.n_either_dw,
                                    pcie_adv_link_driver::inst.n_bounce), UVM_LOW)
    if (ahost != null) `uvm_info("AXI_VSEQ", ahost.stats(), UVM_LOW)
    `uvm_info("AXI_VSEQ", $sformatf("end checks done (STATUS / INT_STATUS / Host memory / BAR memory), %0d errors",
                                    n_chk_err), UVM_LOW)
  endtask
endclass : pcie_axi_base_vseq

// =============================================================================
// AX-01 register access
// =============================================================================
class pcie_axi_reg_vseq extends pcie_axi_base_vseq;
  `uvm_object_utils(pcie_axi_reg_vseq)

  function new(string name = "pcie_axi_reg_vseq");
    super.new(name);
  endfunction

  // walking 1 / 0 over the writable bits of one register (predictor compares)
  task walk(bit [11:0] addr, bit [31:0] rw_mask, bit [31:0] restore);
    bit [31:0] v;
    for (int b = 0; b < 32; b++) begin
      if (!rw_mask[b]) continue;
      apb_wr(addr, 32'h1 << b);
      apb_rd(addr, v);
      apb_wr(addr, ~(32'h1 << b));
      apb_rd(addr, v);
    end
    apb_wr(addr, restore);
    apb_rd(addr, v);
  endtask

  task pre_init();
    bit [31:0]   v;
    bit [11:0]   undef[$];
    bit [11:0]   b;
    apb_rw_seq   bb[8];
    // ---- reset values (before the software initialisation) ----
    apb_chk(pcie_axi_pkg::REG_ID,           pcie_axi_pkg::BRIDGE_ID);
    apb_chk(pcie_axi_pkg::REG_VERSION,      pcie_axi_pkg::BRIDGE_VERSION);
    apb_chk(pcie_axi_pkg::REG_CTRL,         32'h0);
    apb_chk(pcie_axi_pkg::REG_INT_ENABLE,   32'h0);
    apb_chk(pcie_axi_pkg::REG_IB_BASE,      32'h0);
    apb_chk(pcie_axi_pkg::REG_IB_ERR_RDATA, 32'hFFFF_FFFF);
    apb_chk(pcie_axi_pkg::REG_OB_ERR_INFO,  32'h0);
    apb_chk(pcie_axi_pkg::REG_IB_ERR_INFO,  32'h0);
    apb_chk(pcie_axi_pkg::REG_STATUS,       32'h0000_0307, 32'h0000_FF8F);   // link up, MEM / BM enabled, idle
    for (int r = 0; r < 8; r++) apb_chk(12'(pcie_axi_pkg::REG_CNT_OB_WR_BURST + 4 * r), 32'h0);
    for (int n = 0; n < acfg.atu_num; n++) begin
      b = 12'(pcie_axi_pkg::REG_ATU_BASE + pcie_axi_pkg::REG_ATU_STRIDE * n);
      apb_chk(b + pcie_axi_pkg::ATU_CTRL,      32'h0);
      apb_chk(b + pcie_axi_pkg::ATU_AXI_LIMIT, 32'h0000_0FFF);
    end
    // ---- walking 1 / 0 on the RW registers ----
    walk(pcie_axi_pkg::REG_CTRL,         32'h0000_0703, 32'h0);
    walk(pcie_axi_pkg::REG_INT_ENABLE,   32'h003F_FFFF, 32'h0);
    walk(pcie_axi_pkg::REG_IB_BASE,      32'hFFFF_FFFF, 32'h0);
    walk(pcie_axi_pkg::REG_IB_ERR_RDATA, 32'hFFFF_FFFF, 32'hFFFF_FFFF);
    walk(pcie_axi_pkg::REG_IB_AXI_ATTR,  32'h0000_00FF, 32'h0000_0002);
    b = pcie_axi_pkg::REG_ATU_BASE + pcie_axi_pkg::REG_ATU_STRIDE;   // window 1
    walk(b + pcie_axi_pkg::ATU_CTRL,         32'h0000_0001, 32'h0);
    walk(b + pcie_axi_pkg::ATU_AXI_BASE,     32'hFFFF_FFFF, 32'h0);
    walk(b + pcie_axi_pkg::ATU_AXI_LIMIT,    32'hFFFF_FFFF, 32'h0);
    walk(b + pcie_axi_pkg::ATU_PCIE_BASE_LO, 32'hFFFF_FFFF, 32'h0);
    walk(b + pcie_axi_pkg::ATU_PCIE_BASE_HI, 32'hFFFF_FFFF, 32'h0);
    // ---- pstrb byte by byte ----
    apb_wr(pcie_axi_pkg::REG_IB_ERR_RDATA, 32'h0);
    for (int k = 0; k < 4; k++) begin
      apb_wr(pcie_axi_pkg::REG_IB_ERR_RDATA, 32'hA5C3_96E1 ^ (32'h1111_1111 << k), 4'(1 << k));
      apb_rd(pcie_axi_pkg::REG_IB_ERR_RDATA, v);
    end
    apb_wr(pcie_axi_pkg::REG_IB_BASE, 32'h1234_5678, 4'b1010);
    apb_rd(pcie_axi_pkg::REG_IB_BASE, v);
    apb_wr(pcie_axi_pkg::REG_IB_BASE, 32'h0);
    apb_wr(pcie_axi_pkg::REG_IB_ERR_RDATA, 32'hFFFF_FFFF);
    // ---- PSTRB on every other RW register: one byte lane at a time (the
    //      predictor compares each read with the byte-masked expectation) ----
    begin
      bit [11:0] rw[$];
      rw = '{pcie_axi_pkg::REG_CTRL, pcie_axi_pkg::REG_INT_ENABLE, pcie_axi_pkg::REG_IB_AXI_ATTR,
             b + pcie_axi_pkg::ATU_CTRL, b + pcie_axi_pkg::ATU_AXI_BASE, b + pcie_axi_pkg::ATU_AXI_LIMIT,
             b + pcie_axi_pkg::ATU_PCIE_BASE_LO, b + pcie_axi_pkg::ATU_PCIE_BASE_HI};
      foreach (rw[i]) begin
        for (int k = 0; k < 4; k++) begin
          apb_wr(rw[i], 32'h0);
          apb_wr(rw[i], 32'hFFFF_FFFF, 4'(1 << k));
          apb_rd(rw[i], v);
          apb_wr(rw[i], 32'hFFFF_FFFF);
          apb_wr(rw[i], 32'h0, 4'(1 << k));
          apb_rd(rw[i], v);
        end
        apb_wr(rw[i], (rw[i] == pcie_axi_pkg::REG_IB_AXI_ATTR) ? 32'h0000_0002 : 32'h0);
        apb_rd(rw[i], v);
      end
    end
    // ---- writes to read-only registers have no effect ----
    apb_wr(pcie_axi_pkg::REG_ID,      32'hFFFF_FFFF);
    apb_wr(pcie_axi_pkg::REG_VERSION, 32'h0);
    apb_wr(pcie_axi_pkg::REG_STATUS,  32'hFFFF_FFFF);
    apb_wr(pcie_axi_pkg::REG_CNT_OB_MWR, 32'hFFFF_FFFF);
    apb_chk(pcie_axi_pkg::REG_ID,      pcie_axi_pkg::BRIDGE_ID);
    apb_chk(pcie_axi_pkg::REG_VERSION, pcie_axi_pkg::BRIDGE_VERSION);
    apb_chk(pcie_axi_pkg::REG_CNT_OB_MWR, 32'h0);
    // ---- INT_STATUS: LINK_UP is set after reset (R-5), W1C clears it ----
    apb_rd(pcie_axi_pkg::REG_INT_STATUS, v);
    chk(v[pcie_axi_pkg::INT_LINK_UP], "AXI_REG", $sformatf("INT_STATUS = %08h: LINK_UP not set after link up", v));
    // W1C is byte-masked by PSTRB (R-7): LINK_UP (byte 0) survives a W1C without PSTRB[0]
    apb_wr(pcie_axi_pkg::REG_INT_STATUS, 32'h003F_FFFF, 4'b1110);
    apb_chk(pcie_axi_pkg::REG_INT_STATUS, 32'h1 << pcie_axi_pkg::INT_LINK_UP, 32'h1 << pcie_axi_pkg::INT_LINK_UP);
    apb_wr(pcie_axi_pkg::REG_INT_STATUS, 32'h0000_0001);          // other bit: LINK_UP stays
    apb_chk(pcie_axi_pkg::REG_INT_STATUS, v, 32'h003F_FFFE);
    apb_wr(pcie_axi_pkg::REG_INT_STATUS, 32'h003F_FFFF);
    apb_chk(pcie_axi_pkg::REG_INT_STATUS, 32'h0);
    // ---- undefined offsets read 0 ----
    undef = '{12'h034, 12'h038, 12'h03C, 12'h060, 12'h0FC, 12'h114, 12'h180, 12'h200, 12'hFFC};
    foreach (undef[i]) begin
      apb_wr(undef[i], 32'hFFFF_FFFF);
      apb_chk(undef[i], 32'h0);
    end
    // ---- back-to-back transfers (several sequences queued at once) ----
    foreach (bb[i]) begin
      bb[i] = apb_rw_seq::type_id::create($sformatf("bb%0d", i));
      bb[i].write = (i % 2 == 0);
      bb[i].addr  = (i % 4 < 2) ? pcie_axi_pkg::REG_IB_ERR_RDATA : pcie_axi_pkg::REG_INT_ENABLE;
      bb[i].data  = 32'h0F0F_0000 + 32'(i);
    end
    fork
      bb[0].start(p_sequencer.apb_seqr, this);
      bb[1].start(p_sequencer.apb_seqr, this);
      bb[2].start(p_sequencer.apb_seqr, this);
      bb[3].start(p_sequencer.apb_seqr, this);
      bb[4].start(p_sequencer.apb_seqr, this);
      bb[5].start(p_sequencer.apb_seqr, this);
      bb[6].start(p_sequencer.apb_seqr, this);
      bb[7].start(p_sequencer.apb_seqr, this);
    join
    apb_wr(pcie_axi_pkg::REG_INT_ENABLE, 32'h0);
    apb_wr(pcie_axi_pkg::REG_IB_ERR_RDATA, 32'hFFFF_FFFF);
  endtask

  // after the initialisation: the programmed values read back
  task scenario();
    bit [11:0] b;
    apb_chk(pcie_axi_pkg::REG_CTRL, {21'h0, acfg.mrrs_init, 6'h0, acfg.ib_en_init, acfg.ob_en_init});
    apb_chk(pcie_axi_pkg::REG_IB_BASE, acfg.ib_base_init);
    for (int n = 0; n < acfg.atu_num; n++) begin
      b = 12'(pcie_axi_pkg::REG_ATU_BASE + pcie_axi_pkg::REG_ATU_STRIDE * n);
      apb_chk(b + pcie_axi_pkg::ATU_AXI_BASE,  acfg.atu_init[n].axi_base);
      apb_chk(b + pcie_axi_pkg::ATU_AXI_LIMIT, acfg.atu_init[n].axi_limit);
    end
  endtask
endclass : pcie_axi_reg_vseq

// =============================================================================
// AX-02 one single-beat write, one single-beat read back
// =============================================================================
class pcie_axi_smoke_vseq extends pcie_axi_base_vseq;
  `uvm_object_utils(pcie_axi_smoke_vseq)

  function new(string name = "pcie_axi_smoke_vseq");
    super.new(name);
  endfunction

  task scenario();
    axi4_item w, r;
    axi_write(w, 32'h8000_0100, 1, 16'h3);
    // early B (D-11): the read after B must see the new value (O-3)
    axi_read(r, 32'h8000_0100, 1, 16'h4);
    chk(r.data.size() == 1 && r.data[0] == w.data[0], "AXI_SMOKE",
        $sformatf("read back %08h, written %08h", (r.data.size() != 0) ? r.data[0] : 32'h0, w.data[0]));
    settle();
    check_wr_in_host(w);
    check_rd_vs_host(r);
  endtask
endclass : pcie_axi_smoke_vseq

// =============================================================================
// Outbound write burst checked in the Host memory
//   burst 1: the 5.6 example (AWADDR 0x8001_1E02 -> 0x1_2000_1E02, 60 beats,
//            ID 5, WSTRB HEAD / FULL / ZERO / SPARSE / TAIL); 4DW addresses
//   burst 2: 16 FULL beats in window 0 (3DW addresses)
// =============================================================================
class pcie_axi_wr_smoke_vseq extends pcie_axi_base_vseq;
  `uvm_object_utils(pcie_axi_wr_smoke_vseq)

  function new(string name = "pcie_axi_wr_smoke_vseq");
    super.new(name);
  endfunction

  task scenario();
    axi4_item a, b;
    a = axi4_base_seq::mk(AXI_WRITE, 16'h5, 32'h8001_1E02, 59);
    foreach (a.strb[k]) a.strb[k] = 4'hF;
    a.strb[0]  = 4'b1100;
    a.strb[40] = 4'b0000;
    a.strb[50] = 4'b0101;
    a.strb[59] = 4'b0011;
    b = axi4_base_seq::mk(AXI_WRITE, 16'h9, 32'h8000_0400, 15);
    fork
      axi_issue(a);
      axi_issue(b);
    join
    settle();
    check_wr_in_host(a);
    check_wr_in_host(b);
  endtask
endclass : pcie_axi_wr_smoke_vseq

// =============================================================================
// Outbound read burst checked against the Host memory
//   CTRL.MRRS = 128B; 48 beats at 0x8000_2040 (PCIe 0x1000_2040): 2 MRd
//   (32 + 16 DW); a 4-beat unaligned read and a 1-byte narrow read
// =============================================================================
class pcie_axi_rd_smoke_vseq extends pcie_axi_base_vseq;
  `uvm_object_utils(pcie_axi_rd_smoke_vseq)

  function new(string name = "pcie_axi_rd_smoke_vseq");
    super.new(name);
  endfunction

  task scenario();
    axi4_item  r1, r2, r3;
    bit [63:0] p = pcie_of(32'h8000_2040);
    for (int i = 0; i < 48; i++)
      acfg.env_cfg.link_cfg.host_mem.write(p + 64'(4 * i), 32'hC0DE_0000 + 32'(i), 4'hF);
    set_mrrs(3'd0);
    axi_read(r1, 32'h8000_2040, 48, 16'h7);
    check_rd_vs_host(r1);
    for (int i = 0; i < 48 && i < r1.data.size(); i++)
      chk(r1.data[i] == 32'hC0DE_0000 + 32'(i), "AXI_RD_SMOKE",
          $sformatf("beat %0d: RDATA %08h, preloaded %08h", i, r1.data[i], 32'hC0DE_0000 + 32'(i)));
    fork
      axi_read(r2, 32'h9000_3006, 4, 16'h2);
      axi_read(r3, 32'hA000_0103, 1, 16'h1, 3'd0);
    join
    check_rd_vs_host(r2);
    check_rd_vs_host(r3);
    set_mrrs(acfg.mrrs_init);
  endtask
endclass : pcie_axi_rd_smoke_vseq
