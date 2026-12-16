// =============================================================================
// pcie_axi_host_seq.sv
// Host (Root Complex completer) of the bridge tests (12.2, 12.7): extends
// pcie_adv_rc_seq to reuse mk_cpl / send / clocks. Used instead of
// pcie_rc_responder_seq when a test needs what the responder cannot do:
//
//   automatic mode (manual = 0): a responder like pcie_rc_responder_seq
//     * MWr applied to host_mem on arrival, MRd completions split at the RCB
//       (link_cfg.split_pct / rcb_bytes, never above MPS), random delay
//       (cpl_delay_min..max), random interleaving between tags
//     * per read: drop / partial (last completion withheld) / late, random
//       (drop_pct ...) or for the next N reads (drop_next ...)
//     * completions poisoned: ep_pct (random) or poison_next (next N TLPs)
//     * status windows: an MRd whose address is inside [sts_lo, sts_hi] gets
//       one Cpl without data with that status (UR / CA / CRS / reserved)
//     * link down: every read received before the link went down is
//       forgotten (no stale completion after the link is up again, where the
//       TL restarts its tags at 0 and the stale one could match a new read)
//   fate log: every MRd received is published in acfg.mrd_fates (kind, status,
//     DWs sent, poisoned DWs) so that the outbound scoreboard predicts which
//     R beats must be errors (12.4) instead of accepting any error beat
//   manual mode (manual = 1): MRd are queued for the virtual sequence, which
//     builds the completions itself with cpl_chunks / cpl_status / cpl_raw
//     (6.8 split and reordering, CA / CRS / reserved status, missing / extra
//     data, wrong Byte Count / Lower Address, poisoned)
//
// pre_body of pcie_adv_rc_seq needs vsqr (pcie_axi_vseqr is a pcie_tl_vseqr),
// a scoreboard that is a pcie_adv_scoreboard (pcie_axi_tl_scoreboard) and
// pcie_adv_link_driver (factory override of pcie_axi_base_test).
// The application-side helpers of pcie_adv_rc_seq (app_req ...) are not usable
// here: the requester port is driven by the bridge (use AXI sequences).
// =============================================================================
class pcie_axi_host_seq extends pcie_adv_rc_seq;
  `uvm_object_utils(pcie_axi_host_seq)

  typedef struct {
    pcie_tlp_item req;
    bit [63:0]    addr;
    int unsigned  remain_dw;
    int unsigned  remain_bc;
    bit           first;
    bit           partial;
    int unsigned  epoch;
    pcie_axi_mrd_fate fate;
  } rd_ctx_t;

  pcie_axi_cfg acfg;                         // set by the virtual sequence (fate log)

  bit          manual;
  int unsigned drop_pct, partial_pct, late_pct;
  int unsigned late_cycles = 0;
  int unsigned drop_next, partial_next, late_next, poison_next;
  bit [63:0]   sts_lo[$];
  bit [63:0]   sts_hi[$];
  bit [2:0]    sts_val[$];

  int unsigned n_mrd, n_mwr, n_cpl, n_dropped, n_partial, n_late, n_poison, n_status, n_forgot, n_stale;

  protected pcie_tlp_item mrd_q[$];          // manual mode: MRd not yet taken
  protected rd_ctx_t      pending[$];
  protected pcie_tlp_item cpl_out[$];        // handed to the link driver, not transmitted yet
  protected event         pending_ev;
  protected int unsigned  epoch;             // link-down count when the read arrived
  bit                     running;

  function new(string name = "pcie_axi_host_seq");
    super.new(name);
  endfunction

  task body();
    if (acfg != null) acfg.fate_log_en = 1;
    running = 1;
    epoch   = drv.n_bounce;
    fork
      collect();
      respond();
      watch_link();
    join
  endtask

  // ---------------------------------------------------------------------------
  function void add_status_window(bit [63:0] lo, bit [63:0] hi, bit [2:0] sts);
    sts_lo.push_back(lo);
    sts_hi.push_back(hi);
    sts_val.push_back(sts);
  endfunction

  function void clear_status_windows();
    sts_lo.delete(); sts_hi.delete(); sts_val.delete();
  endfunction

  protected function bit status_of(bit [63:0] a, output bit [2:0] sts);
    pcie_link_agent_cfg lc = ecfg.link_cfg;
    sts = PCIE_CPL_SC;
    if (a >= lc.ur_base && a <= lc.ur_limit) begin
      sts = PCIE_CPL_UR;
      return 1;
    end
    foreach (sts_lo[i])
      if (a >= sts_lo[i] && a <= sts_hi[i]) begin
        sts = sts_val[i];
        return 1;
      end
    return 0;
  endfunction

  function void apply_mwr(pcie_tlp_item t);
    bit [3:0] be;
    for (int i = 0; i < t.len && i < t.payload.size(); i++) begin
      be = (i == 0) ? t.first_be : ((i == t.len - 1) ? t.last_be : 4'hF);
      ecfg.link_cfg.host_mem.write(t.addr + i * 4, t.payload[i], be);
    end
  endfunction

  // ---------------------------------------------------------------------------
  // link down: forget every read received before it
  // ---------------------------------------------------------------------------
  protected task watch_link();
    forever begin
      @(lvif.mon_cb);
      if (drv.n_bounce != epoch) begin
        epoch = drv.n_bounce;
        n_forgot += pending.size() + mrd_q.size();
        if (pending.size() + mrd_q.size() != 0)
          `uvm_info("AXI_HOST", $sformatf("link down: %0d reads forgotten", pending.size() + mrd_q.size()), UVM_MEDIUM)
        pending.delete();
        mrd_q.delete();
        // A completion waiting in the link driver (for the link or for credits)
        // would be transmitted after the link is up again, where the TL has
        // restarted its tags and could match it with a new read. A real link
        // would have lost it; here its tag is moved out of the TL's 32-tag
        // range, so that the TL drops it as Unexpected (the TL scoreboard
        // predicts that from the link TLP).
        foreach (cpl_out[i]) begin
          cpl_out[i].tag[7:5] = 3'b111;
          n_stale++;
          `uvm_info("AXI_HOST", {"completion caught by the link down, made unexpected: ", cpl_out[i].convert2string()},
                    UVM_MEDIUM)
        end
      end
    end
  endtask

  // ---------------------------------------------------------------------------
  // send one completion, tracked while it waits in the link driver
  protected task send_cpl(pcie_tlp_item c);
    cpl_out.push_back(c);
    send(c);
    foreach (cpl_out[i])
      if (cpl_out[i] == c) begin
        cpl_out.delete(i);
        break;
      end
  endtask

  protected task collect();
    pcie_tlp_item t;
    forever begin
      p_sequencer.req_mbx.get(t);
      if (t.kind == TLP_MWR) begin
        n_mwr++;
        apply_mwr(t);
      end else if (t.kind == TLP_MRD) begin
        n_mrd++;
        if (manual) begin
          void'(new_fate(t, MF_MANUAL));
          mrd_q.push_back(t);
        end else begin
          new_read(t);
        end
      end
    end
  endtask

  protected function pcie_axi_mrd_fate new_fate(pcie_tlp_item t, pcie_axi_mrd_fate_e k);
    pcie_axi_mrd_fate f = pcie_axi_mrd_fate::type_id::create("fate");
    f.addr = {t.addr[63:2], 2'b00};
    f.len  = t.len;
    f.tag  = t.tag;
    f.t_rx = $time;
    f.kind = k;
    f.pois = new[t.len];
    if (acfg != null) acfg.mrd_fates.push_back(f);
    return f;
  endfunction

  protected task new_read(pcie_tlp_item t);
    rd_ctx_t     c;
    bit [2:0]    sts;
    int          fate = 0;                // 0 normal 1 drop 2 partial 3 late
    int unsigned r;
    c.req       = t;
    c.addr      = t.addr;
    c.remain_dw = t.len;
    c.remain_bc = pcie_tl_util::calc_byte_count(t.len, t.first_be, t.last_be);
    c.first     = 1;
    c.partial   = 0;
    c.epoch     = epoch;
    if (!status_of(t.addr, sts)) begin
      if      (drop_next    != 0) begin drop_next--;    fate = 1; end
      else if (partial_next != 0) begin partial_next--; fate = 2; end
      else if (late_next    != 0) begin late_next--;    fate = 3; end
      else begin
        r = $urandom_range(1, 100);
        if      (r <= drop_pct)                          fate = 1;
        else if (r <= drop_pct + partial_pct)            fate = 2;
        else if (r <= drop_pct + partial_pct + late_pct) fate = 3;
      end
    end
    c.fate = new_fate(t, (fate == 1) ? MF_DROP : (fate == 2) ? MF_PARTIAL : (fate == 3) ? MF_LATE : MF_OK);
    if (status_of(t.addr, sts)) begin
      c.fate.kind = MF_STATUS;
      c.fate.sts  = sts;
    end
    case (fate)
      1: begin
        n_dropped++;
        `uvm_info("AXI_HOST", $sformatf("dropping read tag %02h (no completion)", t.tag), UVM_MEDIUM)
      end
      3: begin
        n_late++;
        `uvm_info("AXI_HOST", $sformatf("read tag %02h answered %0d cycles late", t.tag, late_cycles), UVM_MEDIUM)
        fork
          automatic rd_ctx_t lcx = c;
          begin
            repeat (late_cycles) @(lvif.mon_cb);
            if (lcx.epoch == epoch) begin
              pending.push_back(lcx);
              ->pending_ev;
            end
          end
        join_none
      end
      default: begin
        if (fate == 2) begin
          c.partial = 1;
          n_partial++;
          `uvm_info("AXI_HOST", $sformatf("read tag %02h: last completion withheld", t.tag), UVM_MEDIUM)
        end
        pending.push_back(c);
        ->pending_ev;
      end
    endcase
  endtask

  protected task respond();
    pcie_link_agent_cfg lc = ecfg.link_cfg;
    int unsigned  idx, chunk, mps_dw, to_mps, to_rcb;
    int unsigned  rcb_dw;
    pcie_tlp_item c;
    rd_ctx_t      x;
    bit [2:0]     sts;
    forever begin
      while (pending.size() == 0) @(lvif.mon_cb);
      repeat ($urandom_range(lc.cpl_delay_min, lc.cpl_delay_max)) @(lvif.mon_cb);
      while (!drv.link_is_up) @(lvif.mon_cb);
      if (pending.size() == 0) continue;            // forgotten by a link down meanwhile
      idx = $urandom_range(0, pending.size() - 1);
      x   = pending[idx];
      if (status_of(x.req.addr, sts)) begin
        c = mk_cpl(x.req, sts, 0, x.remain_bc,
                   {x.addr[6:2], 2'(pcie_tl_util::first_be_offset(x.req.first_be))});
        pending.delete(idx);
        n_status++;
      end else begin
        rcb_dw = lc.rcb_bytes / 4;
        mps_dw = ecfg.mps_dw();
        to_mps = mps_dw - ((x.addr >> 2) % mps_dw);
        chunk  = x.remain_dw;
        if ($urandom_range(1, 100) <= lc.split_pct) begin
          to_rcb = rcb_dw - ((x.addr >> 2) % rcb_dw);
          chunk  = to_rcb + rcb_dw * $urandom_range(0, 2);
        end
        if (chunk > to_mps)      chunk = to_mps;
        if (chunk > x.remain_dw) chunk = x.remain_dw;
        if (x.partial && chunk == x.remain_dw) begin  // the last one: withheld
          pending.delete(idx);
          continue;
        end
        c = mk_cpl(x.req, PCIE_CPL_SC, chunk, x.remain_bc,
                   {x.addr[6:2], x.first ? 2'(pcie_tl_util::first_be_offset(x.req.first_be)) : 2'b00}, 0, x.addr);
        if (poison_next != 0) begin
          poison_next--;
          c.ep = 1;
        end else begin
          c.ep = ($urandom_range(1, 100) <= ep_pct);
        end
        if (c.ep) n_poison++;
        if (x.fate != null) begin
          for (int unsigned k = 0; k < chunk; k++)
            if (x.req.len - x.remain_dw + k < x.fate.pois.size()) x.fate.pois[x.req.len - x.remain_dw + k] = c.ep;
          x.fate.n_sent += chunk;
        end
        x.remain_bc -= chunk * 4 - (x.first ? pcie_tl_util::first_be_offset(x.req.first_be) : 0);
        x.remain_dw -= chunk;
        x.addr      += chunk * 4;
        x.first      = 0;
        if (x.remain_dw == 0) pending.delete(idx);
        else                  pending[idx] = x;
      end
      n_cpl++;
      `uvm_info("AXI_HOST", {"completion: ", c.convert2string()}, UVM_HIGH)
      send_cpl(c);
    end
  endtask

  // ---------------------------------------------------------------------------
  // manual mode helpers (called by the virtual sequence while body() runs)
  // ---------------------------------------------------------------------------
  // next MRd of the DUT (null after max_cycles)
  task get_mrd(output pcie_tlp_item r, input int unsigned max_cycles = 20000);
    r = null;
    for (int unsigned n = 0; n < max_cycles; n++) begin
      if (mrd_q.size() != 0) begin
        r = mrd_q.pop_front();
        return;
      end
      @(lvif.mon_cb);
    end
    `uvm_error("AXI_HOST", "timeout waiting for an MRd of the bridge")
  endtask

  function int unsigned n_mrd_waiting();
    return mrd_q.size();
  endfunction

  // Successful completions of MRd r with the given chunk sizes (DW), in order.
  // The Byte Count / Lower Address of each one follow 6.6 (remaining bytes,
  // address of its first byte). first_dw: DWs of r already completed before.
  // poison_n: index of the chunk sent poisoned (-1 = none).
  task cpl_chunks(pcie_tlp_item r, int unsigned chunks[$], int unsigned first_dw = 0,
                  int poison_n = -1);
    bit [63:0]    addr = r.addr + 64'(4 * first_dw);
    int unsigned  off  = (first_dw == 0) ? pcie_tl_util::first_be_offset(r.first_be) : 0;
    int unsigned  bc   = pcie_tl_util::calc_byte_count(r.len, r.first_be, r.last_be) -
                         ((first_dw == 0) ? 0 : (4 * first_dw - pcie_tl_util::first_be_offset(r.first_be)));
    pcie_tlp_item c;
    foreach (chunks[i]) begin
      c = mk_cpl(r, PCIE_CPL_SC, chunks[i], bc, {addr[6:2], 2'(off)}, 0, addr);
      if (poison_n == i) c.ep = 1;
      send_cpl(c);
      n_cpl++;
      bc   -= chunks[i] * 4 - off;
      addr += chunks[i] * 4;
      off   = 0;
    end
  endtask

  // Completion without data and with a non-SC status (UR / CRS / CA / reserved)
  task cpl_status(pcie_tlp_item r, bit [2:0] sts);
    send_cpl(mk_cpl(r, sts, 0, pcie_tl_util::calc_byte_count(r.len, r.first_be, r.last_be),
                    {r.addr[6:2], 2'(pcie_tl_util::first_be_offset(r.first_be))}));
    n_cpl++;
  endtask

  // Any completion: ndw DW of data from data_addr, Byte Count / Lower Address as given
  task cpl_raw(pcie_tlp_item r, bit [2:0] sts, int unsigned ndw, int unsigned bc, bit [6:0] la,
               bit [63:0] data_addr, bit ep = 0);
    pcie_tlp_item c = mk_cpl(r, sts, ndw, bc, la, 0, data_addr);
    c.ep = ep;
    send_cpl(c);
    n_cpl++;
  endtask

  function string stats();
    return $sformatf("host: MRd %0d MWr %0d completions %0d (dropped %0d partial %0d late %0d poisoned %0d status %0d, forgotten at link down %0d, caught in the driver %0d)",
                     n_mrd, n_mwr, n_cpl, n_dropped, n_partial, n_late, n_poison, n_status, n_forgot, n_stale);
  endfunction
endclass : pcie_axi_host_seq

// -----------------------------------------------------------------------------
// One RC request on the link sequencer (virtual sequences): configuration
// read / write, memory write, memory read (optionally waiting for the data)
// -----------------------------------------------------------------------------
class pcie_axi_rc_op_seq extends pcie_rc_base_seq;
  `uvm_object_utils(pcie_axi_rc_op_seq)

  typedef enum { OP_CFG_RD, OP_CFG_WR, OP_MEM_WR, OP_MEM_RD } op_e;
  op_e        op;
  bit [9:0]   regn;
  bit [63:0]  addr;
  bit [31:0]  data[];             // MWr payload / CfgWr data[0]
  bit [31:0]  rdata[$];           // MRd / CfgRd result
  int unsigned len = 1;
  bit [3:0]   fbe = 4'hF;
  bit [3:0]   lbe = 4'hF;
  bit         ep;
  bit         wait_done = 1;
  bit [2:0]   status;

  function new(string name = "pcie_axi_rc_op_seq");
    super.new(name);
  endfunction

  task body();
    bit [31:0] v;
    case (op)
      OP_CFG_RD: begin
        cfg_rd(regn, v, status);
        rdata.delete();
        rdata.push_back(v);
      end
      OP_CFG_WR: cfg_wr(regn, data[0], status, fbe);
      OP_MEM_WR: mem_wr(addr, data, fbe, lbe, 0, ep);
      OP_MEM_RD: mem_rd(addr, len, rdata, status, fbe, lbe, wait_done);
    endcase
  endtask
endclass : pcie_axi_rc_op_seq

// -----------------------------------------------------------------------------
// Background RC traffic into BAR0 that never waits for a completion (safe
// across a link down or a reset): random MWr / MRd until stop is set
// -----------------------------------------------------------------------------
class pcie_axi_rc_bg_seq extends pcie_rc_base_seq;
  `uvm_object_utils(pcie_axi_rc_bg_seq)

  bit          stop;
  bit          done;
  int unsigned wr_pct  = 50;
  int unsigned max_len = 16;
  int unsigned gap_max = 20;      // idle cycles between requests
  int unsigned n_sent;

  function new(string name = "pcie_axi_rc_bg_seq");
    super.new(name);
  endfunction

  task body();
    int unsigned bar_dw = ecfg.bar0_size() / 4;
    int unsigned len, off;
    bit [31:0]   d[];
    bit [31:0]   q[$];
    bit [2:0]    sts;
    done = 0;
    while (!stop) begin
      len = $urandom_range(1, (max_len > ecfg.mps_dw()) ? ecfg.mps_dw() : max_len);
      off = $urandom_range(0, bar_dw - len);
      repeat ($urandom_range(0, gap_max)) @(posedge ecfg.link_cfg.vif.clk);
      if ($urandom_range(1, 100) <= wr_pct) begin
        d = new[len];
        foreach (d[i]) d[i] = $urandom();
        mem_wr({32'h0, ecfg.bar0_addr + off * 4}, d, 4'hF, 4'hF, 0, 0);
      end else begin
        mem_rd({32'h0, ecfg.bar0_addr + off * 4}, len, q, sts, 4'hF, 4'hF, 0);
      end
      n_sent++;
    end
    done = 1;
  endtask
endclass : pcie_axi_rc_bg_seq
