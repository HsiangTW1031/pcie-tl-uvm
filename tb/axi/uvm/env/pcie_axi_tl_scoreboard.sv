// =============================================================================
// pcie_axi_tl_scoreboard.sv
// The existing TL scoreboard (pcie_adv_scoreboard) inside the bridge
// environment, with the deviations of docs/stage2_axi_bridge.md 12.2 (b)-(e).
// Installed by pcie_axi_base_test with a factory override of
// pcie_tl_scoreboard, so it keeps checking the TL: req_* -> link TLPs,
// RX TLPs -> tgt_*, CplD contents, events, ordering ("the bridge does not
// violate the TL interface contract" for free).
//
// The check functions of pcie_tl_scoreboard are not virtual, so the hooks are
// placed in front of them (appendix B item 3):
//   * the link TX stream is connected to axi_tx_imp (not tx_imp). Before a
//     DUT CplD of a BAR0 read is handed to the base check, the DWs that the
//     inbound scoreboard marked get their extra acceptable values pushed into
//     the "later" list of the pending read (which the base check accepts):
//       (d) IB_ERR_RDATA for an M_AXI read error / IB_EN = 0 read
//       (c)/(e) any value for a DW whose inbound write was dropped by the
//           bridge (IB_EN = 0) or not written by the slave (B error), until
//           the next full write of that DW lands
//   * (b) "returned N DW, requested M" of write_cpl can be demoted to a
//     warning with demote_cpl_len (report catcher, test AX-41)
//   * (a) link down: this class watches link_up itself. Two clocks after a
//     falling edge it calls flush_link_down() of pcie_adv_scoreboard. The
//     requester monitor publishes an MWr only at its wd_last, which the bridge
//     may hand over after the link went down (it always completes a payload,
//     5.4 step 3, and the TL drains it with wr_bal): the request stream goes
//     through axi_req_imp, which discards an MWr whose header was accepted
//     before the latest link-down edge (the TL flushed it; it can only have
//     reached the link before that edge, i.e. it was published before it).
//   * axi_reset(): reset in the middle of the test (AX-48): flush and reset
//     the configuration-space mirror.
// =============================================================================

`uvm_analysis_imp_decl(_axi_tx)
`uvm_analysis_imp_decl(_axi_req)

class pcie_axi_cpl_len_catcher extends uvm_report_catcher;
  int unsigned n_caught;
  function new(string name = "pcie_axi_cpl_len_catcher");
    super.new(name);
  endfunction
  function action_e catch();
    string m;
    if (get_severity() == UVM_ERROR && get_id() == "SB_APPCPL") begin
      m = get_message();
      // "read tag N returned X DW (+Y dropped as Malformed), requested Z"
      for (int i = 0; i + 8 <= m.len(); i++)
        if (m.substr(i, i + 7) == "returned") begin
          set_severity(UVM_WARNING);
          n_caught++;
          break;
        end
    end
    return THROW;
  endfunction
endclass : pcie_axi_cpl_len_catcher

// A completion that the link down cut in the middle (no cpl_eop, architecture
// 9.3) stays in the buffer of the existing requester monitor (pcie_req_agent),
// which reports "completion SOP before EOP" at the next completion. The TL
// scoreboard below arms this catcher exactly once for every completion that
// was open at a link-down edge; the message is then expected and demoted.
class pcie_axi_cpl_cut_catcher extends uvm_report_catcher;
  bit          armed;
  int unsigned n_caught;
  function new(string name = "pcie_axi_cpl_cut_catcher");
    super.new(name);
  endfunction
  function action_e catch();
    if (armed && get_severity() == UVM_ERROR && get_id() == "REQ_MON" &&
        get_message() == "completion SOP before EOP") begin
      armed = 0;
      n_caught++;
      set_severity(UVM_INFO);
      set_verbosity(UVM_MEDIUM);
      set_id("REQ_MON_CUT_CPL");
    end
    return THROW;
  endfunction
endclass : pcie_axi_cpl_cut_catcher

class pcie_axi_tl_scoreboard extends pcie_adv_scoreboard;
  `uvm_component_utils(pcie_axi_tl_scoreboard)

  uvm_analysis_imp_axi_tx  #(pcie_tlp_item, pcie_axi_tl_scoreboard) axi_tx_imp;
  uvm_analysis_imp_axi_req #(pcie_req_item, pcie_axi_tl_scoreboard) axi_req_imp;

  protected bit  have_ld;                      // a link-down edge was seen
  protected time t_ld;                         // time of the latest link-down edge
  int unsigned   n_ld, n_req_flushed;

  bit [31:0]   ib_err_rdata = 32'hFFFF_FFFF;   // kept up to date by the inbound scoreboard
  // BAR0 offset -> number of upcoming reads of that DW that return IB_ERR_RDATA
  protected int unsigned err_rd[bit [31:0]];
  // BAR0 offsets whose content is unknown to the shadow (dropped / failed writes)
  protected bit          relaxed[bit [31:0]];
  pcie_mem_model         slave_mem;            // M_AXI slave memory (BAR offset index)
  int unsigned           n_relaxed_dw, n_err_rd_dw;

  protected pcie_axi_cpl_len_catcher catcher;
  protected pcie_axi_cpl_cut_catcher cut_catcher;
  int unsigned                       n_cpl_cut;   // completions cut by a link down

  function new(string name, uvm_component parent);
    super.new(name, parent);
  endfunction

  function void build_phase(uvm_phase phase);
    super.build_phase(phase);
    axi_tx_imp  = new("axi_tx_imp", this);
    axi_req_imp = new("axi_req_imp", this);
    cut_catcher = new("cpl_cut_catcher");
    uvm_report_cb::add(null, cut_catcher);
  endfunction

  // (a) link down: flush two clocks after the edge (every monitor has published
  // what crossed an interface before it)
  task run_phase(uvm_phase phase);
    virtual pcie_link_if lv = cfg.link_cfg.vif;
    virtual pcie_req_if  rv = cfg.req_cfg.vif;
    bit up_q;
    bit cpl_open;                                   // cpl_sop seen, cpl_eop not yet
    forever begin
      @(lv.mon_cb);
      #0;   // link_if and req_if clocking blocks both updated
      if (lv.rst_n !== 1'b1) begin
        up_q = 0;
        if (cpl_open) begin                         // cut by the reset (AX-48)
          n_cpl_cut++;
          cut_catcher.armed = 1;
          cpl_open = 0;
        end
        continue;
      end
      if (rv.mon_cb.cpl_valid === 1'b1 && rv.mon_cb.cpl_ready === 1'b1) begin
        if (rv.mon_cb.cpl_eop === 1'b1 && rv.mon_cb.cpl_sop !== 1'b1) cut_catcher.armed = 0;
        if (rv.mon_cb.cpl_sop === 1'b1) cpl_open = 1;
        if (rv.mon_cb.cpl_eop === 1'b1) cpl_open = 0;
      end
      if (up_q && lv.mon_cb.link_up !== 1'b1) begin
        if (cpl_open) begin
          n_cpl_cut++;
          cut_catcher.armed = 1;
          cpl_open = 0;
        end
        have_ld = 1;
        t_ld    = $time;
        n_ld++;
        fork
          begin
            repeat (2) @(lv.mon_cb);
            flush_link_down();
          end
        join_none
      end
      up_q = (lv.mon_cb.link_up === 1'b1);
    end
  endtask

  // requester stream: MWr flushed by a link down are dropped here
  function void write_axi_req(pcie_req_item r);
    if (r.wr && have_ld && r.accept_time < t_ld) begin
      ord_p_done[r.seq_no] = 1;
      n_req_flushed++;
      `uvm_info("SB_AXI_TL", $sformatf("MWr accepted before the link went down, flushed by the TL: addr %h len %0d",
                                       r.addr, r.len), UVM_MEDIUM)
      return;
    end
    write_req(r);
  endfunction

  // reset in the middle of the test (AX-48)
  function void axi_reset();
    flush_link_down();
    err_rd.delete();
    cfgm.reset();
    have_ld = 1;
    t_ld    = $time;
  endfunction

  int unsigned n_cpl_len_total;            // demoted while demote_cpl_len was on (all periods)
  function int unsigned n_cpl_len_demoted();
    return n_cpl_len_total + ((catcher != null) ? catcher.n_caught : 0);
  endfunction

  // (b): demote the completion-length check of write_cpl (Host gives too little / too much data)
  function void demote_cpl_len(bit on);
    if (on && catcher == null) begin
      catcher = new("cpl_len_catcher");
      uvm_report_cb::add(this, catcher);
    end else if (!on && catcher != null) begin
      n_cpl_len_total += catcher.n_caught;
      uvm_report_cb::delete(this, catcher);
      catcher = null;
    end
  endfunction

  // ---- hooks called by pcie_axi_ib_scoreboard ----
  // the next read of BAR offset off returns IB_ERR_RDATA (M_AXI read error or IB_EN = 0)
  function void ib_read_err(bit [31:0] off);
    off = off & ~cfgm.bar_wmask() & ~32'h3;
    if (err_rd.exists(off)) err_rd[off]++;
    else                    err_rd[off] = 1;
    n_err_rd_dw++;
  endfunction

  // an inbound write to off did not reach the slave memory
  function void ib_write_lost(bit [31:0] off);
    off = off & ~cfgm.bar_wmask() & ~32'h3;
    if (!relaxed.exists(off)) n_relaxed_dw++;
    relaxed[off] = 1;
    // the slave memory is the reference for that DW from now on
    shadow.write(64'(off), slave_mem.read(64'(off)), 4'hF);
  endfunction

  // a full (BE = 1111) inbound write of off landed: the shadow is exact again,
  // unless it holds another value (an older write landing after a later one
  // was dropped, or a newer write predicted but not landed yet): then the DW
  // stays relaxed until the write whose value the shadow holds lands
  function void ib_write_landed(bit [31:0] off, bit full, bit [31:0] data);
    off = off & ~cfgm.bar_wmask() & ~32'h3;
    if (full && relaxed.exists(off) && shadow.read(64'(off)) == data) relaxed.delete(off);
  endfunction

  function bit is_relaxed(bit [31:0] off);
    return relaxed.exists(off & ~cfgm.bar_wmask() & ~32'h3);
  endfunction

  // ---- DUT -> RC stream with the (c)-(e) hooks in front of the base check ----
  function void write_axi_tx(pcie_tlp_item t);
    pcie_np_exp  e;
    int unsigned k;
    bit [31:0]   off;
    if (t.kind == TLP_CPLD && rc_np.exists(t.tag)) begin
      e = rc_np[t.tag];
      if (e.req.kind == TLP_MRD && !e.ur) begin
        for (int i = 0; i < t.len; i++) begin
          k   = e.got_dw + i;
          off = (e.cur_off + i * 4) & ~cfgm.bar_wmask();
          if (k >= e.req.len) break;
          if (err_rd.exists(off) && err_rd[off] != 0) begin
            e.later[k].push_back(ib_err_rdata);
            err_rd[off]--;
            if (err_rd[off] == 0) err_rd.delete(off);
          end
          if (relaxed.exists(off) && i < t.payload.size())
            e.later[k].push_back(t.payload[i]);     // unknown content: accept what came back
        end
      end
    end
    write_tx(t);
  endfunction

  function void report_phase(uvm_phase phase);
    super.report_phase(phase);
    `uvm_info("SB_AXI_TL", $sformatf("BAR0 DWs with unknown content (dropped writes): %0d, reads expected to return IB_ERR_RDATA: %0d, link downs %0d (MWr flushed %0d, completions cut %0d, monitor messages demoted %0d)%s",
                                     n_relaxed_dw, n_err_rd_dw, n_ld, n_req_flushed, n_cpl_cut, cut_catcher.n_caught,
                                     (catcher != null) ? $sformatf(", completion-length errors demoted: %0d", catcher.n_caught) : ""),
              UVM_LOW)
  endfunction

endclass : pcie_axi_tl_scoreboard
