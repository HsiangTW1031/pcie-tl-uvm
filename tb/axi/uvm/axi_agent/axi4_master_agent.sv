// =============================================================================
// axi4_master_agent.sv
// AXI4 master agent for S_AXI (plays the SoC master, docs/stage2_axi_bridge.md 12.3)
//   axi4_sequencer      : sequencer of axi4_item (one item = one burst)
//   axi4_master_driver  : five channel threads; several bursts outstanding;
//                         AW / W relative timing, W beat gaps, BREADY / RREADY
//                         patterns, random AxLOCK / AxCACHE / AxPROT / AxQOS
//                         come from the item. The item handed to the driver is
//                         completed in place (resp / data / timestamps) and
//                         its done_ev is triggered: sequences wait on it.
//   axi4_monitor        : (shared with the slave agent) rebuilds bursts and
//                         checks the protocol rules of 12.5 that need state
//   axi4_master_agent
// =============================================================================

typedef uvm_sequencer #(axi4_item) axi4_sequencer;

// -----------------------------------------------------------------------------
// Monitor (both ports)
//   aw_ap : at the AW handshake (address information, seq_no = AW order)
//   ar_ap : at the AR handshake
//   wr_ap : complete write at the B handshake (data / strb / wlast / resp[0])
//   rd_ap : complete read at the last R handshake (data / resp / rlast per beat)
//   hs_ap : every channel handshake (handshake timing coverage)
// The same item object is published by aw_ap and later by wr_ap (rd likewise).
//
// Checks (12.5, "axi4_if monitor (class)"):
//   * WLAST exactly on beat AWLEN+1, WSTRB inside the legal lanes (master side,
//     switched off with cfg.chk_master = 0 or vif.master_chk_en = 0)
//   * RLAST exactly on beat ARLEN+1
//   * a new BVALID only after the AW and the last W beat of a write with that
//     BID; BID = the oldest outstanding write with that ID; no extra B
//   * RID belongs to an outstanding AR; same-ID R in AR order; no extra R
//   * S_AXI: BRESP / RRESP never EXOKAY
//   * M_AXI: AWLEN = ARLEN = 0, AxSIZE = 2, AxBURST = INCR, WLAST = 1, AxID = 0,
//     address DW aligned. (BAR range and AxPROT / AxCACHE = IB_AXI_ATTR are
//     checked by pcie_axi_ib_scoreboard, which knows when IB_AXI_ATTR was
//     sampled - appendix C, TB-3.)
// -----------------------------------------------------------------------------
class axi4_monitor extends uvm_monitor;
  `uvm_component_utils(axi4_monitor)

  axi4_agent_cfg  cfg;
  virtual axi4_if vif;

  uvm_analysis_port #(axi4_item)    aw_ap;
  uvm_analysis_port #(axi4_item)    ar_ap;
  uvm_analysis_port #(axi4_item)    wr_ap;
  uvm_analysis_port #(axi4_item)    rd_ap;
  uvm_analysis_port #(axi4_hs_item) hs_ap;

  protected axi4_item wr_q[$];            // AW seen, B not yet (AW order)
  protected axi4_item rd_q[$];            // AR seen, last R not yet (AR order)
  // W beats not yet assigned to an AW (W may come before AW)
  protected bit [31:0] wp_data[$];
  protected bit [3:0]  wp_strb[$];
  protected bit        wp_last[$];
  protected time       wp_time[$];
  protected time       wp_vld[$];         // time WVALID of that beat was first seen
  protected int unsigned wr_seq, rd_seq;

  // handshake timing per channel (index = axi4_ch_e)
  protected int unsigned hs_wait[5];
  protected bit          hs_vld_q[5];     // VALID seen at the previous edge (without handshake)
  protected bit          hs_rdy_q[5];
  protected bit          hs_rdy_first[5];
  protected bit          hs_rdy_moved[5];
  protected longint unsigned hs_last[5];
  protected time         vld_start[5];
  protected longint unsigned cyc;
  protected bit          b_new_ok;        // next BVALID is a new response

  int unsigned n_wr, n_rd, n_err;

  function new(string name, uvm_component parent);
    super.new(name, parent);
  endfunction

  function void build_phase(uvm_phase phase);
    super.build_phase(phase);
    aw_ap = new("aw_ap", this);
    ar_ap = new("ar_ap", this);
    wr_ap = new("wr_ap", this);
    rd_ap = new("rd_ap", this);
    hs_ap = new("hs_ap", this);
  endfunction

  protected function string port();
    return cfg.is_s_axi ? "S_AXI" : "M_AXI";
  endfunction

  protected function void err(string msg);
    n_err++;
    `uvm_error(cfg.is_s_axi ? "AXI_MON_S" : "AXI_MON_M", msg)
  endfunction

  protected function bit mchk();
    return cfg.chk_master && (vif.master_chk_en === 1'b1);
  endfunction

  // number of outstanding read / write bursts (for idle detection)
  function int unsigned n_outstanding();
    return wr_q.size() + rd_q.size() + wp_data.size();
  endfunction

  // ---------------------------------------------------------------------------
  task run_phase(uvm_phase phase);
    b_new_ok = 1;
    forever begin
      @(vif.mon_cb);
      cyc++;
      if (vif.rst_n !== 1'b1) begin
        wr_q.delete(); rd_q.delete();
        wp_data.delete(); wp_strb.delete(); wp_last.delete(); wp_time.delete(); wp_vld.delete();
        foreach (hs_vld_q[i]) begin hs_vld_q[i] = 0; hs_wait[i] = 0; end
        b_new_ok = 1;
        continue;
      end
      track_hs(CH_AW, vif.mon_cb.awvalid, vif.mon_cb.awready);
      track_hs(CH_W,  vif.mon_cb.wvalid,  vif.mon_cb.wready);
      track_hs(CH_B,  vif.mon_cb.bvalid,  vif.mon_cb.bready);
      track_hs(CH_AR, vif.mon_cb.arvalid, vif.mon_cb.arready);
      track_hs(CH_R,  vif.mon_cb.rvalid,  vif.mon_cb.rready);
      if (vif.mon_cb.awvalid === 1'b1 && vif.mon_cb.awready === 1'b1) on_aw();
      if (vif.mon_cb.wvalid  === 1'b1 && vif.mon_cb.wready  === 1'b1) on_w();
      assign_w();
      if (vif.mon_cb.bvalid === 1'b1 && b_new_ok) check_new_b();
      if (vif.mon_cb.bvalid  === 1'b1 && vif.mon_cb.bready  === 1'b1) on_b();
      b_new_ok = !(vif.mon_cb.bvalid === 1'b1 && vif.mon_cb.bready !== 1'b1);
      if (vif.mon_cb.arvalid === 1'b1 && vif.mon_cb.arready === 1'b1) on_ar();
      if (vif.mon_cb.rvalid  === 1'b1 && vif.mon_cb.rready  === 1'b1) on_r();
    end
  endtask

  // ---------------------------------------------------------------------------
  // handshake timing
  // ---------------------------------------------------------------------------
  protected function void track_hs(axi4_ch_e ch, logic v, logic r);
    int c = int'(ch);
    bit vv = (v === 1'b1);
    bit rr = (r === 1'b1);
    if (vv && !hs_vld_q[c]) begin               // VALID rises (or new payload after a handshake)
      hs_rdy_first[c] = hs_rdy_q[c] && rr;      // READY was already high in the previous cycle
      hs_wait[c]      = 0;
      vld_start[c]    = $time;
    end
    if (!vv && (rr != hs_rdy_q[c])) hs_rdy_moved[c] = 1;
    if (vv && rr) begin
      axi4_hs_item h = axi4_hs_item::type_id::create("hs");
      h.is_s_axi    = cfg.is_s_axi;
      h.ch          = ch;
      h.wait_cycles = hs_wait[c];
      h.ready_first = hs_rdy_first[c];
      h.ready_moved = hs_rdy_moved[c];
      h.b2b         = (hs_last[c] + 1 == cyc);
      hs_ap.write(h);
      hs_last[c]      = cyc;
      hs_rdy_moved[c] = 0;
      hs_vld_q[c]     = 0;                      // the next VALID cycle starts a new transfer
    end else begin
      if (vv) hs_wait[c]++;
      hs_vld_q[c] = vv;
    end
    hs_rdy_q[c] = rr;
  endfunction

  // ---------------------------------------------------------------------------
  protected function void on_aw();
    axi4_item t = axi4_item::type_id::create("mon_wr");
    t.dir      = AXI_WRITE;
    t.id       = vif.mon_cb.awid;
    t.addr     = vif.mon_cb.awaddr;
    t.len      = vif.mon_cb.awlen;
    t.size     = vif.mon_cb.awsize;
    t.burst    = vif.mon_cb.awburst;
    t.lock     = vif.mon_cb.awlock;
    t.cache    = vif.mon_cb.awcache;
    t.prot     = vif.mon_cb.awprot;
    t.qos      = vif.mon_cb.awqos;
    t.seq_no   = wr_seq++;
    t.t_addr   = $time;
    t.t_aw_vld = vld_start[CH_AW];
    t.data = new[0]; t.strb = new[0]; t.wlast = new[0];
    if (!cfg.is_s_axi) begin
      if (t.len != 0 || t.size != 3'd2 || t.burst != 2'b01 || t.id != 0 || t.addr[1:0] != 2'b00 ||
          t.lock != 1'b0 || t.qos != 4'd0)
        err($sformatf("M_AXI AW must be single-beat, size 2, INCR, ID 0, DW aligned, LOCK 0, QOS 0 (3.5): %s",
                      t.convert2string()));
    end
    wr_q.push_back(t);
    aw_ap.write(t);
  endfunction

  protected function void on_w();
    wp_data.push_back(vif.mon_cb.wdata);
    wp_strb.push_back(vif.mon_cb.wstrb);
    wp_last.push_back(vif.mon_cb.wlast);
    wp_time.push_back($time);
    wp_vld.push_back(vld_start[CH_W]);
  endfunction

  // give pending W beats to the oldest writes that still miss data
  protected function void assign_w();
    axi4_item    t;
    int unsigned k;
    bit [31:0]   d;
    bit [3:0]    s;
    bit          l;
    time         tw, tv;
    foreach (wr_q[i]) begin
      t = wr_q[i];
      while (wp_data.size() != 0 && t.data.size() < t.beats()) begin
        k  = t.data.size();
        d  = wp_data.pop_front();
        s  = wp_strb.pop_front();
        l  = wp_last.pop_front();
        tw = wp_time.pop_front();
        tv = wp_vld.pop_front();
        t.data  = new[k + 1](t.data);   t.data[k]  = d;
        t.strb  = new[k + 1](t.strb);   t.strb[k]  = s;
        t.wlast = new[k + 1](t.wlast);  t.wlast[k] = l;
        if (k == 0) begin
          t.t_wfirst = tw;
          t.t_w_vld  = tv;
        end
        if (k + 1 == t.beats()) t.t_wlast = tw;
        if (cfg.is_s_axi) begin
          if (mchk() && (l != (k + 1 == t.beats())))
            err($sformatf("S_AXI WLAST=%0d on beat %0d of %0d (%s)", l, k, t.beats(), t.convert2string()));
          if (mchk() && t.burst == 2'b01 && t.size <= 3'd2 && ((s & ~t.lanes(k)) != 4'h0))
            err($sformatf("S_AXI WSTRB %b outside the legal lanes %b on beat %0d (%s)",
                          s, t.lanes(k), k, t.convert2string()));
        end else if (l !== 1'b1) begin
          err("M_AXI WLAST must be 1 (single-beat writes)");
        end
      end
      if (wp_data.size() == 0) break;
    end
  endfunction

  // a new response is presented: there must be a complete write with that ID
  protected function void check_new_b();
    bit [15:0] id = vif.mon_cb.bid;
    foreach (wr_q[i]) begin
      if (wr_q[i].id == id) begin
        if (wr_q[i].data.size() != wr_q[i].beats() || wr_q[i].t_wlast >= $time || wr_q[i].t_addr >= $time)
          err($sformatf("%s BVALID (BID %0h) before the AW and the last W beat of %s", port(), id,
                        wr_q[i].convert2string()));
        return;
      end
    end
    err($sformatf("%s BVALID with BID %0h but no outstanding write with that ID", port(), id));
  endfunction

  protected function void on_b();
    bit [15:0] id = vif.mon_cb.bid;
    axi4_item  t;
    int        idx = -1;
    foreach (wr_q[i]) if (wr_q[i].id == id) begin idx = i; break; end
    if (idx < 0) begin
      err($sformatf("%s B handshake with BID %0h but no outstanding write", port(), id));
      return;
    end
    t = wr_q[idx];
    wr_q.delete(idx);
    t.resp    = new[1];
    t.resp[0] = vif.mon_cb.bresp;
    t.t_done  = $time;
    if (cfg.is_s_axi && t.resp[0] == 2'b01) err("S_AXI BRESP = EXOKAY (exclusive access is not supported)");
    n_wr++;
    `uvm_info("AXI_MON", $sformatf("%s %s", port(), t.convert2string()), UVM_HIGH)
    wr_ap.write(t);
  endfunction

  protected function void on_ar();
    axi4_item t = axi4_item::type_id::create("mon_rd");
    t.dir      = AXI_READ;
    t.id       = vif.mon_cb.arid;
    t.addr     = vif.mon_cb.araddr;
    t.len      = vif.mon_cb.arlen;
    t.size     = vif.mon_cb.arsize;
    t.burst    = vif.mon_cb.arburst;
    t.lock     = vif.mon_cb.arlock;
    t.cache    = vif.mon_cb.arcache;
    t.prot     = vif.mon_cb.arprot;
    t.qos      = vif.mon_cb.arqos;
    t.seq_no   = rd_seq++;
    t.t_addr   = $time;
    t.t_aw_vld = vld_start[CH_AR];
    t.data = new[0]; t.resp = new[0]; t.rlast = new[0];
    if (!cfg.is_s_axi) begin
      if (t.len != 0 || t.size != 3'd2 || t.burst != 2'b01 || t.id != 0 || t.addr[1:0] != 2'b00 ||
          t.lock != 1'b0 || t.qos != 4'd0)
        err($sformatf("M_AXI AR must be single-beat, size 2, INCR, ID 0, DW aligned, LOCK 0, QOS 0 (3.5): %s",
                      t.convert2string()));
    end
    rd_q.push_back(t);
    ar_ap.write(t);
  endfunction

  protected function void on_r();
    bit [15:0]   id = vif.mon_cb.rid;
    axi4_item    t;
    int          idx = -1;
    int unsigned k;
    bit          l = vif.mon_cb.rlast;
    foreach (rd_q[i]) if (rd_q[i].id == id) begin idx = i; break; end
    if (idx < 0) begin
      err($sformatf("%s R beat with RID %0h but no outstanding read", port(), id));
      return;
    end
    t = rd_q[idx];
    k = t.data.size();
    t.data  = new[k + 1](t.data);  t.data[k]  = vif.mon_cb.rdata;
    t.resp  = new[k + 1](t.resp);  t.resp[k]  = vif.mon_cb.rresp;
    t.rlast = new[k + 1](t.rlast); t.rlast[k] = l;
    if (k == 0) t.t_first = $time;
    if (cfg.is_s_axi && vif.mon_cb.rresp == 2'b01) err("S_AXI RRESP = EXOKAY (exclusive access is not supported)");
    if (l != (k + 1 == t.beats()))
      err($sformatf("%s RLAST=%0d on beat %0d of %0d (%s)", port(), l, k, t.beats(), t.convert2string()));
    if (k + 1 == t.beats() || l) begin
      rd_q.delete(idx);
      t.t_done = $time;
      n_rd++;
      `uvm_info("AXI_MON", $sformatf("%s %s", port(), t.convert2string()), UVM_HIGH)
      rd_ap.write(t);
    end
  endfunction

  function void check_phase(uvm_phase phase);
    if (wr_q.size() != 0) err($sformatf("%s: %0d writes without B at the end of the test", port(), wr_q.size()));
    if (rd_q.size() != 0) err($sformatf("%s: %0d reads not completed at the end of the test", port(), rd_q.size()));
    if (wp_data.size() != 0) err($sformatf("%s: %0d W beats without AW at the end of the test", port(), wp_data.size()));
  endfunction

  function void report_phase(uvm_phase phase);
    `uvm_info("AXI_MON", $sformatf("%s: writes %0d  reads %0d  protocol errors %0d", port(), n_wr, n_rd, n_err), UVM_LOW)
  endfunction

endclass : axi4_monitor

// -----------------------------------------------------------------------------
// Master driver
// -----------------------------------------------------------------------------
class axi4_master_driver extends uvm_driver #(axi4_item);
  `uvm_component_utils(axi4_master_driver)

  axi4_agent_cfg  cfg;
  virtual axi4_if vif;

  protected axi4_item aw_q[$];       // waiting for / in the AW channel
  protected axi4_item w_q[$];        // waiting for / in the W channel
  protected axi4_item ar_q[$];
  protected axi4_item wr_out[$];     // accepted, B not received (issue order)
  protected axi4_item rd_out[$];     // accepted, last R not received
  protected bit       bready_q, rready_q;   // value driven for the current cycle
  protected axi4_item held;                 // item taken from the sequencer, item_done not yet called

  int unsigned n_wr, n_rd;

  function new(string name, uvm_component parent);
    super.new(name, parent);
  endfunction

  function int unsigned n_outstanding();
    return wr_out.size() + rd_out.size();
  endfunction

  // A reset in the middle of the test (AX-48) kills the channel threads, drops
  // every VALID and completes the outstanding items with aborted = 1, so the
  // sequences waiting for them continue; the threads restart after the reset.
  task run_phase(uvm_phase phase);
    forever begin
      reset_signals();
      bready_q = 0;
      rready_q = 0;
      wait (vif.rst_n === 1'b1);
      repeat (2) @(vif.mst_cb);
      fork
        begin
          fork
            get_items();
            aw_thread();
            w_thread();
            b_thread();
            ar_thread();
            r_thread();
          join
        end
        begin
          wait (vif.rst_n !== 1'b1);
        end
      join_any
      disable fork;
      abort_all();
    end
  endtask

  protected function void abort_item(axi4_item it);
    if (it.done) return;
    it.aborted = 1;
    it.done    = 1;
    it.t_done  = $time;
    ->it.done_ev;
  endfunction

  protected function void abort_all();
    int unsigned n = wr_out.size() + rd_out.size();
    if (held != null) begin
      abort_item(held);
      seq_item_port.item_done();
      held = null;
      n++;
    end
    foreach (wr_out[i]) abort_item(wr_out[i]);
    foreach (rd_out[i]) abort_item(rd_out[i]);
    wr_out.delete(); rd_out.delete(); aw_q.delete(); w_q.delete(); ar_q.delete();
    if (n != 0) `uvm_info("AXI_DRV", $sformatf("reset: %0d outstanding bursts aborted", n), UVM_LOW)
  endfunction

  protected task reset_signals();
    vif.awvalid <= 1'b0; vif.awid <= '0; vif.awaddr <= '0; vif.awlen <= '0; vif.awsize <= '0;
    vif.awburst <= '0; vif.awlock <= 1'b0; vif.awcache <= '0; vif.awprot <= '0; vif.awqos <= '0;
    vif.wvalid  <= 1'b0; vif.wdata <= '0; vif.wstrb <= '0; vif.wlast <= 1'b0;
    vif.bready  <= 1'b0;
    vif.arvalid <= 1'b0; vif.arid <= '0; vif.araddr <= '0; vif.arlen <= '0; vif.arsize <= '0;
    vif.arburst <= '0; vif.arlock <= 1'b0; vif.arcache <= '0; vif.arprot <= '0; vif.arqos <= '0;
    vif.rready  <= 1'b0;
  endtask

  protected task get_items();
    axi4_item it;
    forever begin
      seq_item_port.get_next_item(it);
      held = it;
      if (it.dir == AXI_WRITE) begin
        while (wr_out.size() >= cfg.max_wr_out) @(vif.mst_cb);
        wr_out.push_back(it);
        aw_q.push_back(it);
        w_q.push_back(it);
      end else begin
        while (rd_out.size() >= cfg.max_rd_out) @(vif.mst_cb);
        rd_out.push_back(it);
        ar_q.push_back(it);
      end
      `uvm_info("AXI_DRV", {"issue ", it.convert2string()}, UVM_HIGH)
      held = null;
      seq_item_port.item_done();
    end
  endtask

  protected function bit w_first_mode(axi4_item it);
    return it.aw_w_mode inside {W_FIRST, W_LONG_FIRST};
  endfunction

  // cycles to wait before AWVALID / ARVALID (after the W dependency for W_FIRST modes)
  protected function int unsigned aw_need(axi4_item it);
    if (it.aw_w_mode == W_LONG_FIRST) return it.addr_delay + 20 + 8 * it.aw_w_gap;
    if (it.aw_w_mode == W_FIRST)      return it.addr_delay + it.aw_w_gap;
    return it.addr_delay;
  endfunction

  // ---------------------------------------------------------------------------
  protected task aw_thread();
    axi4_item    cur;
    int unsigned cnt;
    forever begin
      @(vif.mst_cb);
      if (cur != null) begin
        if (vif.mst_cb.awready !== 1'b1) continue;
        cur.aw_hs  = 1;
        cur.t_addr = $time;
        cur = null;
        vif.mst_cb.awvalid <= 1'b0;
      end
      if (aw_q.size() != 0) begin
        if (w_first_mode(aw_q[0]) && !aw_q[0].w_vld) continue;   // WVALID first
        if (cnt < aw_need(aw_q[0])) begin
          cnt++;
          continue;
        end
        cnt = 0;
        cur = aw_q.pop_front();
        vif.mst_cb.awid    <= cur.id;
        vif.mst_cb.awaddr  <= cur.addr;
        vif.mst_cb.awlen   <= cur.len;
        vif.mst_cb.awsize  <= cur.size;
        vif.mst_cb.awburst <= cur.burst;
        vif.mst_cb.awlock  <= cur.lock;
        vif.mst_cb.awcache <= cur.cache;
        vif.mst_cb.awprot  <= cur.prot;
        vif.mst_cb.awqos   <= cur.qos;
        vif.mst_cb.awvalid <= 1'b1;
      end
    end
  endtask

  protected task drive_w_beat(axi4_item it, int unsigned k);
    vif.mst_cb.wdata  <= it.data[k];
    vif.mst_cb.wstrb  <= it.strb[k];
    vif.mst_cb.wlast  <= (it.wlast.size() == it.beats()) ? it.wlast[k] : (k + 1 == it.beats());
    vif.mst_cb.wvalid <= 1'b1;
  endtask

  protected task w_thread();
    axi4_item    cur;
    int unsigned k, gap, cnt, need;
    bit          vld;
    forever begin
      @(vif.mst_cb);
      if (vld) begin
        if (vif.mst_cb.wready !== 1'b1) continue;
        if (k == 0) cur.t_wfirst = $time;
        k++;
        vld = 0;
        if (k == cur.beats()) begin
          cur.t_wlast = $time;
          cur.w_done  = 1;
          cur = null;
          vif.mst_cb.wvalid <= 1'b0;
        end else begin
          gap = (cur.w_gap_max == 0) ? 0 : $urandom_range(0, cur.w_gap_max);
          if (gap != 0) begin
            vif.mst_cb.wvalid <= 1'b0;
            continue;
          end
          drive_w_beat(cur, k);
          vld = 1;
          continue;
        end
      end
      if (cur != null) begin                     // gap between two beats of the burst
        if (gap > 0) gap--;
        if (gap == 0) begin
          drive_w_beat(cur, k);
          vld = 1;
        end
        continue;
      end
      if (w_q.size() != 0) begin                 // start the next burst
        need = (w_q[0].aw_w_mode == AW_FIRST)   ? w_q[0].aw_w_gap :
               (w_q[0].aw_w_mode == SAME_CYCLE) ? w_q[0].addr_delay : 0;
        if (w_q[0].aw_w_mode == AW_FIRST && !w_q[0].aw_hs) continue;
        if (cnt < need) begin
          cnt++;
          continue;
        end
        cnt = 0;
        cur = w_q.pop_front();
        k   = 0;
        gap = 0;
        cur.w_vld = 1;
        drive_w_beat(cur, 0);
        vld = 1;
      end
    end
  endtask

  // next value of a master READY (bready / rready)
  protected function bit next_ready(axi4_ready_e mode, bit valid_now, bit hs_now, bit cur,
                                    ref int unsigned dly);
    case (mode)
      RDY_ALWAYS: return 1'b1;
      RDY_RANDOM: return ($urandom_range(1, 100) <= cfg.ready_pct);
      RDY_TOGGLE: return ($urandom_range(0, 1) == 1) ? !cur : cur;
      RDY_AFTER_VALID: begin
        if (hs_now || !valid_now) begin
          dly = $urandom_range(0, cfg.ready_dly_max);
          return 1'b0;
        end
        if (cur) return 1'b1;
        if (dly == 0) return 1'b1;
        dly--;
        return 1'b0;
      end
      default: return 1'b1;
    endcase
  endfunction

  protected task b_thread();
    int unsigned dly;
    bit          hs;
    bit [15:0]   id;
    int          idx;
    axi4_item    t;
    forever begin
      @(vif.mst_cb);
      hs = (vif.mst_cb.bvalid === 1'b1) && bready_q;
      if (hs) begin
        id  = vif.mst_cb.bid;
        idx = -1;
        foreach (wr_out[i]) if (wr_out[i].id == id && wr_out[i].aw_hs) begin idx = i; break; end
        if (idx < 0) begin
          `uvm_error("AXI_DRV", $sformatf("B with BID %0h does not match an outstanding write", id))
        end else begin
          t = wr_out[idx];
          wr_out.delete(idx);
          t.resp    = new[1];
          t.resp[0] = vif.mst_cb.bresp;
          t.t_done  = $time;
          t.done    = 1;
          n_wr++;
          ->t.done_ev;
        end
      end
      bready_q = next_ready(cfg.bready_mode, vif.mst_cb.bvalid === 1'b1, hs, bready_q, dly);
      vif.mst_cb.bready <= bready_q;
    end
  endtask

  protected task ar_thread();
    axi4_item    cur;
    int unsigned cnt;
    forever begin
      @(vif.mst_cb);
      if (cur != null) begin
        if (vif.mst_cb.arready !== 1'b1) continue;
        cur.t_addr = $time;
        cur = null;
        vif.mst_cb.arvalid <= 1'b0;
      end
      if (ar_q.size() != 0) begin
        if (cnt < ar_q[0].addr_delay) begin
          cnt++;
          continue;
        end
        cnt = 0;
        cur = ar_q.pop_front();
        cur.data = new[0];
        cur.resp = new[0];
        vif.mst_cb.arid    <= cur.id;
        vif.mst_cb.araddr  <= cur.addr;
        vif.mst_cb.arlen   <= cur.len;
        vif.mst_cb.arsize  <= cur.size;
        vif.mst_cb.arburst <= cur.burst;
        vif.mst_cb.arlock  <= cur.lock;
        vif.mst_cb.arcache <= cur.cache;
        vif.mst_cb.arprot  <= cur.prot;
        vif.mst_cb.arqos   <= cur.qos;
        vif.mst_cb.arvalid <= 1'b1;
      end
    end
  endtask

  protected task r_thread();
    int unsigned dly;
    bit          hs;
    bit [15:0]   id;
    int          idx;
    int unsigned k;
    axi4_item    t;
    forever begin
      @(vif.mst_cb);
      hs = (vif.mst_cb.rvalid === 1'b1) && rready_q;
      if (hs) begin
        id  = vif.mst_cb.rid;
        idx = -1;
        foreach (rd_out[i]) if (rd_out[i].id == id && rd_out[i].t_addr != 0) begin idx = i; break; end
        if (idx < 0) begin
          `uvm_error("AXI_DRV", $sformatf("R with RID %0h does not match an outstanding read", id))
        end else begin
          t = rd_out[idx];
          k = t.data.size();
          t.data = new[k + 1](t.data); t.data[k] = vif.mst_cb.rdata;
          t.resp = new[k + 1](t.resp); t.resp[k] = vif.mst_cb.rresp;
          if (k == 0) t.t_first = $time;
          if (k + 1 == t.beats()) begin
            rd_out.delete(idx);
            t.t_done = $time;
            t.done   = 1;
            n_rd++;
            ->t.done_ev;
          end
        end
      end
      rready_q = next_ready(cfg.rready_mode, vif.mst_cb.rvalid === 1'b1, hs, rready_q, dly);
      vif.mst_cb.rready <= rready_q;
    end
  endtask

  function void report_phase(uvm_phase phase);
    `uvm_info("AXI_DRV", $sformatf("S_AXI master: %0d writes and %0d reads completed, %0d outstanding",
                                   n_wr, n_rd, n_outstanding()), UVM_LOW)
  endfunction

endclass : axi4_master_driver

// -----------------------------------------------------------------------------
class axi4_master_agent extends uvm_agent;
  `uvm_component_utils(axi4_master_agent)

  axi4_agent_cfg     cfg;
  axi4_sequencer     seqr;
  axi4_master_driver drv;
  axi4_monitor       mon;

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
      seqr = axi4_sequencer::type_id::create("seqr", this);
      drv  = axi4_master_driver::type_id::create("drv", this);
      drv.cfg = cfg;
    end
  endfunction

  function void connect_phase(uvm_phase phase);
    mon.vif = cfg.vif;
    if (cfg.is_active == UVM_ACTIVE) begin
      drv.vif = cfg.vif;
      drv.seq_item_port.connect(seqr.seq_item_export);
    end
  endfunction

endclass : axi4_master_agent
