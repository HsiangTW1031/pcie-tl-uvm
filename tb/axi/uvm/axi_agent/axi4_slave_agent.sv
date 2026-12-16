// =============================================================================
// axi4_slave_agent.sv
// Reactive AXI4 slave for M_AXI (the SoC memory behind BAR0, 12.3)
//   * AWREADY / WREADY / ARREADY patterns (cfg.*_ready_mode), including
//     RDY_WAIT_BOTH: no AWREADY / WREADY before both AWVALID and WVALID are
//     present (legal; catches an AW/W inter-lock in pcie_axi_ib)
//   * B / R latency, gaps between R beats
//   * memory = pcie_mem_model indexed by (address - mem_base) & mem_mask, i.e.
//     the BAR0 offset, with the background pattern of the TL scoreboard shadow
//   * error injection: address ranges or the next N writes / reads answer
//     SLVERR / DECERR; an erroneous write does not change the memory
//   * a write is committed to the memory when its AW and last W beat are both
//     accepted; a read samples the memory at the AR handshake. Responses keep
//     the request order (one ID on M_AXI; any order would be legal across IDs).
// The monitor is axi4_monitor (axi4_master_agent.sv).
// =============================================================================

class axi4_slave_driver extends uvm_component;
  `uvm_component_utils(axi4_slave_driver)

  axi4_agent_cfg  cfg;
  virtual axi4_if vif;

  protected axi4_item aw_pend[$];        // AW accepted, W beats still missing
  protected bit [31:0] wb_data[$];       // W beats not yet used
  protected bit [3:0]  wb_strb[$];
  protected axi4_item b_q[$];            // B to send (in order)
  protected longint unsigned b_due[$];
  protected axi4_item r_q[$];            // reads to answer (in order)
  protected longint unsigned r_due[$];
  protected longint unsigned cyc;
  // values driven for the current cycle
  protected bit awready_q, wready_q, arready_q, bvalid_q, rvalid_q;
  protected int unsigned r_beat, r_gap;
  protected int unsigned aw_dly, w_dly, ar_dly;

  int unsigned n_wr, n_rd, n_wr_err, n_rd_err;

  function new(string name, uvm_component parent);
    super.new(name, parent);
  endfunction

  function bit is_idle();
    return aw_pend.size() == 0 && wb_data.size() == 0 && b_q.size() == 0 && r_q.size() == 0;
  endfunction

  task run_phase(uvm_phase phase);
    reset_signals();
    @(posedge vif.rst_n);
    forever begin
      @(vif.slv_cb);
      cyc++;
      if (vif.rst_n !== 1'b1) begin
        flush_state();
        continue;
      end
      sample();
      commit_writes();
      drive_b();
      drive_r();
      drive_ready();
    end
  endtask

  protected task reset_signals();
    vif.awready <= 1'b0; vif.wready <= 1'b0; vif.arready <= 1'b0;
    vif.bvalid  <= 1'b0; vif.bid <= '0; vif.bresp <= '0;
    vif.rvalid  <= 1'b0; vif.rid <= '0; vif.rdata <= '0; vif.rresp <= '0; vif.rlast <= 1'b0;
  endtask

  protected task flush_state();
    aw_pend.delete(); wb_data.delete(); wb_strb.delete();
    b_q.delete(); b_due.delete(); r_q.delete(); r_due.delete();
    awready_q = 0; wready_q = 0; arready_q = 0; bvalid_q = 0; rvalid_q = 0; r_beat = 0;
    vif.slv_cb.awready <= 1'b0; vif.slv_cb.wready <= 1'b0; vif.slv_cb.arready <= 1'b0;
    vif.slv_cb.bvalid  <= 1'b0; vif.slv_cb.rvalid <= 1'b0;
  endtask

  // error response for an access (0 = OKAY)
  protected function bit [1:0] err_resp(bit wr, bit [31:0] a);
    if (wr && cfg.err_next_wr != 0) begin
      cfg.err_next_wr--;
      return cfg.err_next_wr_resp;
    end
    if (!wr && cfg.err_next_rd != 0) begin
      cfg.err_next_rd--;
      return cfg.err_next_rd_resp;
    end
    foreach (cfg.err_ranges[i])
      if (a >= cfg.err_ranges[i].lo && a <= cfg.err_ranges[i].hi &&
          (wr ? cfg.err_ranges[i].on_wr : cfg.err_ranges[i].on_rd))
        return cfg.err_ranges[i].resp;
    return 2'b00;
  endfunction

  // address of beat k (INCR / FIXED / WRAP)
  protected function bit [31:0] beat_addr(axi4_item t, int unsigned k);
    bit [31:0] nb = 32'd1 << t.size;
    bit [31:0] al = t.addr & ~(nb - 1);
    if (t.burst == 2'b00) return t.addr;
    if (t.burst == 2'b10) begin
      bit [31:0] wsz = nb * t.beats();
      bit [31:0] lo  = al & ~(wsz - 1);
      return lo + ((al - lo + k * nb) % wsz);
    end
    return (k == 0) ? t.addr : al + k * nb;
  endfunction

  // ---------------------------------------------------------------------------
  protected function void sample();
    axi4_item t;
    bit [1:0] e;
    if (awready_q && vif.slv_cb.awvalid === 1'b1) begin
      t = axi4_item::type_id::create("slv_wr");
      t.dir   = AXI_WRITE;
      t.id    = vif.slv_cb.awid;
      t.addr  = vif.slv_cb.awaddr;
      t.len   = vif.slv_cb.awlen;
      t.size  = vif.slv_cb.awsize;
      t.burst = vif.slv_cb.awburst;
      aw_pend.push_back(t);
    end
    if (wready_q && vif.slv_cb.wvalid === 1'b1) begin
      wb_data.push_back(vif.slv_cb.wdata);
      wb_strb.push_back(vif.slv_cb.wstrb);
    end
    if (arready_q && vif.slv_cb.arvalid === 1'b1) begin
      t = axi4_item::type_id::create("slv_rd");
      t.dir   = AXI_READ;
      t.id    = vif.slv_cb.arid;
      t.addr  = vif.slv_cb.araddr;
      t.len   = vif.slv_cb.arlen;
      t.size  = vif.slv_cb.arsize;
      t.burst = vif.slv_cb.arburst;
      e = err_resp(0, t.addr);
      t.data = new[t.beats()];
      t.resp = new[t.beats()];
      foreach (t.data[k]) begin
        t.data[k] = (e == 2'b00) ? cfg.mem.read(64'(cfg.mem_off(beat_addr(t, k)))) : 32'h0;
        t.resp[k] = e;
      end
      if (e != 2'b00) n_rd_err++;
      n_rd++;
      r_q.push_back(t);
      r_due.push_back(cyc + $urandom_range(cfg.r_lat_min, cfg.r_lat_max));
    end
    if (bvalid_q && vif.slv_cb.bready === 1'b1) begin
      void'(b_q.pop_front());
      void'(b_due.pop_front());
      bvalid_q = 0;
    end
    if (rvalid_q && vif.slv_cb.rready === 1'b1) begin
      rvalid_q = 0;
      r_beat++;
      if (r_beat == r_q[0].beats()) begin
        void'(r_q.pop_front());
        void'(r_due.pop_front());
        r_beat = 0;
      end else begin
        r_gap = (cfg.r_gap_max == 0) ? 0 : $urandom_range(0, cfg.r_gap_max);
      end
    end
  endfunction

  protected function void commit_writes();
    axi4_item t;
    bit [1:0] e;
    while (aw_pend.size() != 0 && wb_data.size() >= aw_pend[0].beats()) begin
      t = aw_pend.pop_front();
      e = err_resp(1, t.addr);
      t.data = new[t.beats()];
      t.strb = new[t.beats()];
      foreach (t.data[k]) begin
        t.data[k] = wb_data.pop_front();
        t.strb[k] = wb_strb.pop_front();
        if (e == 2'b00) cfg.mem.write(64'(cfg.mem_off(beat_addr(t, k))), t.data[k], t.strb[k]);
      end
      t.resp    = new[1];
      t.resp[0] = e;
      if (e != 2'b00) n_wr_err++;
      n_wr++;
      b_q.push_back(t);
      b_due.push_back(cyc + $urandom_range(cfg.b_lat_min, cfg.b_lat_max) - 1);
    end
  endfunction

  protected task drive_b();
    if (!bvalid_q && b_q.size() != 0 && b_due[0] <= cyc) begin
      vif.slv_cb.bid   <= b_q[0].id;
      vif.slv_cb.bresp <= b_q[0].resp[0];
      bvalid_q = 1;
    end
    vif.slv_cb.bvalid <= bvalid_q;
  endtask

  protected task drive_r();
    if (!rvalid_q && r_q.size() != 0 && r_due[0] <= cyc) begin
      if (r_gap > 0) begin
        r_gap--;
      end else begin
        vif.slv_cb.rid   <= r_q[0].id;
        vif.slv_cb.rdata <= r_q[0].data[r_beat];
        vif.slv_cb.rresp <= r_q[0].resp[r_beat];
        vif.slv_cb.rlast <= (r_beat + 1 == r_q[0].beats());
        rvalid_q = 1;
      end
    end
    vif.slv_cb.rvalid <= rvalid_q;
  endtask

  protected function bit pick(axi4_ready_e mode, int unsigned pct, bit valid_now, bit cur,
                              ref int unsigned dly);
    case (mode)
      RDY_ALWAYS: return 1'b1;
      RDY_RANDOM: return ($urandom_range(1, 100) <= pct);
      RDY_TOGGLE: return ($urandom_range(0, 1) == 1) ? !cur : cur;
      RDY_AFTER_VALID: begin
        if (!valid_now) begin
          dly = $urandom_range(0, 4);
          return 1'b0;
        end
        if (dly == 0) return 1'b1;
        dly--;
        return 1'b0;
      end
      default: return ($urandom_range(1, 100) <= pct);
    endcase
  endfunction

  protected task drive_ready();
    bit awv  = (vif.slv_cb.awvalid === 1'b1) && !awready_q;   // still waiting after this edge
    bit wv   = (vif.slv_cb.wvalid  === 1'b1) && !wready_q;
    bit arv  = (vif.slv_cb.arvalid === 1'b1) && !arready_q;
    bit both;
    // a handshake that happened at this edge removed that VALID from "waiting"
    both = awv && wv;
    if (cfg.aw_ready_mode == RDY_WAIT_BOTH)
      awready_q = both;
    else
      awready_q = pick(cfg.aw_ready_mode, cfg.aw_ready_pct, awv, awready_q, aw_dly);
    if (cfg.w_ready_mode == RDY_WAIT_BOTH)
      wready_q = both || (wv && aw_pend.size() != 0);         // AW of that beat already taken
    else
      wready_q = pick(cfg.w_ready_mode, cfg.w_ready_pct, wv, wready_q, w_dly);
    arready_q = pick(cfg.ar_ready_mode, cfg.ar_ready_pct, arv, arready_q, ar_dly);
    vif.slv_cb.awready <= awready_q;
    vif.slv_cb.wready  <= wready_q;
    vif.slv_cb.arready <= arready_q;
  endtask

  function void report_phase(uvm_phase phase);
    `uvm_info("AXI_SLV", $sformatf("M_AXI slave: %0d writes (%0d error responses), %0d reads (%0d error responses)",
                                   n_wr, n_wr_err, n_rd, n_rd_err), UVM_LOW)
  endfunction

endclass : axi4_slave_driver

// -----------------------------------------------------------------------------
class axi4_slave_agent extends uvm_agent;
  `uvm_component_utils(axi4_slave_agent)

  axi4_agent_cfg    cfg;
  axi4_slave_driver drv;
  axi4_monitor      mon;

  function new(string name, uvm_component parent);
    super.new(name, parent);
  endfunction

  function void build_phase(uvm_phase phase);
    super.build_phase(phase);
    if (!uvm_config_db #(axi4_agent_cfg)::get(this, "", "cfg", cfg))
      `uvm_fatal("CFG", "axi4_agent_cfg not found")
    mon = axi4_monitor::type_id::create("mon", this);
    mon.cfg = cfg;
    if (cfg.is_active == UVM_ACTIVE) begin
      drv = axi4_slave_driver::type_id::create("drv", this);
      drv.cfg = cfg;
    end
  endfunction

  function void connect_phase(uvm_phase phase);
    mon.vif = cfg.vif;
    if (cfg.is_active == UVM_ACTIVE) drv.vif = cfg.vif;
  endfunction

endclass : axi4_slave_agent
