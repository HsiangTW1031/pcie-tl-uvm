// =============================================================================
// pcie_axi_ib_scoreboard.sv
// Inbound scoreboard: tgt_* (pcie_tl_top target port, observed through the
// passive pcie_tgt_if) <-> M_AXI (docs/stage2_axi_bridge.md 12.4). The TL
// part (RX MWr -> tgt_wr, tgt_rdata -> CplD) stays with pcie_tl_scoreboard.
//
// Cycle based (both interfaces sampled at the same clocking event, so the
// relative order of events inside a cycle is exact):
//   * every tgt_wr handshake with BE != 0 and IB_EN = 1 (value at the
//     handshake) -> one M_AXI write, same order: address IB_BASE | offset,
//     WDATA, WSTRB = BE, AxPROT / AxCACHE = IB_AXI_ATTR at the handshake.
//     Others must not reach M_AXI; IB_EN = 0 -> IB_DISABLED, and the TL
//     scoreboard is told the write was lost (12.2 (c))
//   * B: BRESP != OKAY -> IB_WR_ERR, write lost (12.2 (e)); at most
//     IB_WR_MAX writes without B (counted from the tgt_wr handshake, 7.3)
//   * every tgt_rd handshake -> return-source queue entry (SYN when IB_EN = 0,
//     else one M_AXI read with the expected address / attributes)
//   * tgt_rdata n = result of tgt_rd n: R data, or IB_ERR_RDATA for an RRESP
//     error / SYN entry (12.2 (d) -> TL scoreboard); at most one per cycle
//   * rule IB-1: an AR is accepted only after the B of every write whose
//     tgt_wr handshake was not later than the rise of tgt_rd_valid of its chunk
//   * end of test: M_AXI slave memory = TL scoreboard shadow on all of BAR0
// =============================================================================
class pcie_axi_ib_exp extends uvm_object;
  `uvm_object_utils(pcie_axi_ib_exp)
  bit [31:0]   off;              // BAR0 offset
  bit [31:0]   addr;             // expected M_AXI address
  bit [31:0]   data;
  bit [3:0]    be;
  bit [2:0]    prot;
  bit [3:0]    cache;
  bit          syn;              // reads: synthetic response (IB_EN = 0), no M_AXI read
  int unsigned wr_need;          // reads: number of accepted writes that must have their B first
  bit          r_done;           // reads: R received
  bit [31:0]   r_data;           // reads: expected tgt_rdata
  bit          aw_done, w_done;  // writes
  function new(string name = "pcie_axi_ib_exp");
    super.new(name);
  endfunction
endclass : pcie_axi_ib_exp

class pcie_axi_ib_scoreboard extends uvm_scoreboard;
  `uvm_component_utils(pcie_axi_ib_scoreboard)

  pcie_axi_cfg           cfg;
  pcie_axi_reg_model     rm;
  pcie_axi_tl_scoreboard tl_sb;
  pcie_axi_coverage      cov;            // optional

  protected pcie_axi_ib_exp exp_aw[$];   // accepted writes waiting for AW
  protected pcie_axi_ib_exp exp_w[$];    // accepted writes waiting for W
  protected pcie_axi_ib_exp exp_b[$];    // accepted writes waiting for B (tgt_wr order)
  protected pcie_axi_ib_exp exp_ar[$];   // non-SYN reads waiting for AR
  protected pcie_axi_ib_exp exp_r[$];    // non-SYN reads waiting for R
  protected pcie_axi_ib_exp src_q[$];    // return-source queue (tgt_rd order)
  protected int unsigned    n_wr_acc;    // accepted (non-dropped) tgt_wr handshakes
  protected int unsigned    n_b;         // M_AXI B handshakes
  protected int unsigned    chunk_need;  // n_wr_acc at the rise of tgt_rd_valid

  int unsigned n_wr, n_wr_drop, n_rd, n_syn, n_wr_err, n_rd_err, n_checks, n_err;
  int unsigned max_wr_out, max_rd_out;

  function new(string name, uvm_component parent);
    super.new(name, parent);
  endfunction

  protected function void chk(bit ok, string id, string msg);
    n_checks++;
    if (!ok) begin
      n_err++;
      `uvm_error(id, msg)
    end
  endfunction

  // reset in the middle of the test (AX-48): the bridge forgets everything,
  // and so does the slave (its outstanding transactions are dropped)
  function void reset();
    foreach (exp_b[i]) tl_sb.ib_write_lost(exp_b[i].off);
    exp_aw.delete(); exp_w.delete(); exp_b.delete(); exp_ar.delete(); exp_r.delete(); src_q.delete();
    n_wr_acc   = 0;
    n_b        = 0;
    chunk_need = 0;
    `uvm_info("IB_SB", "reset: inbound predictions discarded", UVM_LOW)
  endfunction

  function bit is_idle();
    return exp_aw.size() == 0 && exp_w.size() == 0 && exp_b.size() == 0 && exp_ar.size() == 0 &&
           exp_r.size() == 0 && src_q.size() == 0;
  endfunction

  task run_phase(uvm_phase phase);
    virtual pcie_tgt_if tv = cfg.env_cfg.tgt_cfg.vif;
    virtual axi4_if     mv = cfg.m_cfg.vif;
    pcie_axi_ib_exp     e;
    bit                 rdv_q;
    bit [31:0]          off;
    string              id = "IB_SB";
    forever begin
      @(tv.mon_cb);
      #0;   // let every clocking block of this edge (tgt_if and m_if) update first
      if (tv.rst_n !== 1'b1) begin
        rdv_q = 0;
        continue;
      end
      tl_sb.ib_err_rdata = rm.ib_err_rdata;

      // ---- rise of tgt_rd_valid: snapshot of the accepted writes (IB-1) ----
      // (includes a tgt_wr handshake in this very cycle: wr_out_nxt of 7.4)
      if (tv.mon_cb.wr_valid === 1'b1 && tv.mon_cb.wr_ready === 1'b1 &&
          tv.mon_cb.wr_be != 4'h0 && rm.ib_en()) begin
        if (tv.mon_cb.rd_valid === 1'b1 && !rdv_q) chunk_need = n_wr_acc + 1;
      end else if (tv.mon_cb.rd_valid === 1'b1 && !rdv_q) begin
        chunk_need = n_wr_acc;
      end
      if (cov != null && tv.mon_cb.rd_valid === 1'b1 && !rdv_q)
        cov.sample_ib_rd_rise(exp_b.size());
      rdv_q = (tv.mon_cb.rd_valid === 1'b1);

      // ---- tgt_wr handshake ----
      if (tv.mon_cb.wr_valid === 1'b1 && tv.mon_cb.wr_ready === 1'b1) begin
        off = tv.mon_cb.wr_addr;
        n_wr++;
        if (!rm.ib_en()) rm.int_set(pcie_axi_pkg::INT_IB_DISABLED);
        if (tv.mon_cb.wr_be == 4'h0 || !rm.ib_en()) begin
          n_wr_drop++;
          if (tv.mon_cb.wr_be != 4'h0) tl_sb.ib_write_lost(off);
          if (cov != null) cov.sample_ib_wr(tv.mon_cb.wr_be, 1, exp_r.size() != 0);
        end else begin
          e = pcie_axi_ib_exp::type_id::create("ib_wr");
          e.off   = off;
          e.addr  = rm.ib_addr(off);
          e.data  = tv.mon_cb.wr_data;
          e.be    = tv.mon_cb.wr_be;
          e.prot  = rm.ib_prot();
          e.cache = rm.ib_cache();
          exp_aw.push_back(e);
          exp_w.push_back(e);
          exp_b.push_back(e);
          n_wr_acc++;
          if (exp_b.size() > max_wr_out) max_wr_out = exp_b.size();
          chk(exp_b.size() <= cfg.ib_wr_max, id,
              $sformatf("%0d inbound writes outstanding, IB_WR_MAX = %0d", exp_b.size(), cfg.ib_wr_max));
          if (cov != null) cov.sample_ib_wr(e.be, 0, exp_r.size() != 0);
        end
      end

      // ---- tgt_rd handshake ----
      if (tv.mon_cb.rd_valid === 1'b1 && tv.mon_cb.rd_ready === 1'b1) begin
        e = pcie_axi_ib_exp::type_id::create("ib_rd");
        e.off     = tv.mon_cb.rd_addr;
        e.addr    = rm.ib_addr(e.off);
        e.prot    = rm.ib_prot();
        e.cache   = rm.ib_cache();
        e.syn     = !rm.ib_en();
        e.wr_need = chunk_need;
        n_rd++;
        if (e.syn) begin
          n_syn++;
          e.r_done = 1;
          e.r_data = rm.ib_err_rdata;
          rm.int_set(pcie_axi_pkg::INT_IB_DISABLED);
          tl_sb.ib_read_err(e.off);
        end else begin
          exp_ar.push_back(e);
          exp_r.push_back(e);
        end
        src_q.push_back(e);
        if (src_q.size() > max_rd_out) max_rd_out = src_q.size();
        chk(src_q.size() <= cfg.ib_rd_max, id,
            $sformatf("%0d inbound reads outstanding, IB_RD_MAX = %0d", src_q.size(), cfg.ib_rd_max));
      end

      // ---- M_AXI AW ----
      if (mv.mon_cb.awvalid === 1'b1 && mv.mon_cb.awready === 1'b1) begin
        if (exp_aw.size() == 0) begin
          chk(0, id, $sformatf("M_AXI AW %08h without an accepted tgt_wr", mv.mon_cb.awaddr));
        end else begin
          e = exp_aw.pop_front();
          e.aw_done = 1;
          chk(mv.mon_cb.awaddr == e.addr, id,
              $sformatf("M_AXI AWADDR %08h, expected %08h (BAR offset %08h)", mv.mon_cb.awaddr, e.addr, e.off));
          chk(mv.mon_cb.awprot == e.prot && mv.mon_cb.awcache == e.cache, id,
              $sformatf("M_AXI AWPROT/AWCACHE %0d/%0h, expected IB_AXI_ATTR %0d/%0h",
                        mv.mon_cb.awprot, mv.mon_cb.awcache, e.prot, e.cache));
        end
      end
      // ---- M_AXI W ----
      if (mv.mon_cb.wvalid === 1'b1 && mv.mon_cb.wready === 1'b1) begin
        if (exp_w.size() == 0) begin
          chk(0, id, "M_AXI W beat without an accepted tgt_wr");
        end else begin
          e = exp_w.pop_front();
          e.w_done = 1;
          chk(mv.mon_cb.wdata == e.data && mv.mon_cb.wstrb == e.be, id,
              $sformatf("M_AXI W %08h/%b, expected %08h/%b (BAR offset %08h)",
                        mv.mon_cb.wdata, mv.mon_cb.wstrb, e.data, e.be, e.off));
        end
      end
      // ---- M_AXI B ----
      if (mv.mon_cb.bvalid === 1'b1 && mv.mon_cb.bready === 1'b1) begin
        if (exp_b.size() == 0) begin
          chk(0, id, "M_AXI B without an outstanding write");
        end else begin
          e = exp_b.pop_front();
          n_b++;
          if (mv.mon_cb.bresp != 2'b00) begin
            n_wr_err++;
            rm.int_set(pcie_axi_pkg::INT_IB_WR_ERR);
            tl_sb.ib_write_lost(e.off);
          end else begin
            tl_sb.ib_write_landed(e.off, e.be == 4'hF, e.data);
          end
          if (cov != null) cov.sample_ib_resp(1, mv.mon_cb.bresp);
        end
      end
      // ---- M_AXI AR ----
      if (mv.mon_cb.arvalid === 1'b1 && mv.mon_cb.arready === 1'b1) begin
        if (exp_ar.size() == 0) begin
          chk(0, id, $sformatf("M_AXI AR %08h without an accepted tgt_rd", mv.mon_cb.araddr));
        end else begin
          e = exp_ar.pop_front();
          chk(mv.mon_cb.araddr == e.addr, id,
              $sformatf("M_AXI ARADDR %08h, expected %08h (BAR offset %08h)", mv.mon_cb.araddr, e.addr, e.off));
          chk(mv.mon_cb.arprot == e.prot && mv.mon_cb.arcache == e.cache, id,
              $sformatf("M_AXI ARPROT/ARCACHE %0d/%0h, expected IB_AXI_ATTR %0d/%0h",
                        mv.mon_cb.arprot, mv.mon_cb.arcache, e.prot, e.cache));
          chk(n_b >= e.wr_need, "IB_SB_IB1",
              $sformatf("M_AXI AR %08h before the B of an earlier write (B %0d of %0d) - rule IB-1",
                        mv.mon_cb.araddr, n_b, e.wr_need));
        end
      end
      // ---- M_AXI R ----
      if (mv.mon_cb.rvalid === 1'b1 && mv.mon_cb.rready === 1'b1) begin
        if (exp_r.size() == 0) begin
          chk(0, id, "M_AXI R beat without an outstanding read");
        end else begin
          e = exp_r.pop_front();
          e.r_done = 1;
          if (mv.mon_cb.rresp != 2'b00) begin
            e.r_data = rm.ib_err_rdata;
            n_rd_err++;
            rm.int_set(pcie_axi_pkg::INT_IB_RD_ERR);
            tl_sb.ib_read_err(e.off);
          end else begin
            e.r_data = mv.mon_cb.rdata;
          end
          if (cov != null) cov.sample_ib_resp(0, mv.mon_cb.rresp);
        end
      end
      // ---- tgt_rdata ----
      if (tv.mon_cb.rdata_valid === 1'b1) begin
        if (src_q.size() == 0) begin
          chk(0, id, "tgt_rdata_valid without an outstanding tgt_rd");
        end else begin
          e = src_q.pop_front();
          chk(e.r_done, id, $sformatf("tgt_rdata_valid for BAR offset %08h before its M_AXI R", e.off));
          chk(tv.mon_cb.rdata == e.r_data, id,
              $sformatf("tgt_rdata %08h for BAR offset %08h, expected %08h%s", tv.mon_cb.rdata, e.off, e.r_data,
                        e.syn ? " (IB_EN = 0)" : ""));
        end
      end
    end
  endtask

  // M_AXI slave memory vs the TL scoreboard shadow (call when quiet)
  function void check_mem();
    bit [31:0] s, m;
    for (int unsigned off = 0; off < cfg.bar0_size(); off += 4) begin
      s = tl_sb.shadow.read(64'(off));
      m = cfg.m_cfg.mem.read(64'(off));
      if (s != m)
        chk(tl_sb.is_relaxed(off), "IB_SB_MEM",
            $sformatf("BAR0 offset %08h: slave memory %08h, TL scoreboard shadow %08h", off, m, s));
    end
  endfunction

  function void check_phase(uvm_phase phase);
    chk(is_idle(), "IB_SB_END",
        $sformatf("inbound transactions outstanding at the end: AW %0d W %0d B %0d AR %0d R %0d rdata %0d",
                  exp_aw.size(), exp_w.size(), exp_b.size(), exp_ar.size(), exp_r.size(), src_q.size()));
    check_mem();
  endfunction

  function void report_phase(uvm_phase phase);
    `uvm_info("IB_SB", $sformatf({"inbound: tgt_wr %0d (dropped %0d), tgt_rd %0d (synthetic %0d), M_AXI B errors %0d, R errors %0d,",
                                  " max writes / reads outstanding %0d / %0d, checks %0d, errors %0d"},
                                 n_wr, n_wr_drop, n_rd, n_syn, n_wr_err, n_rd_err, max_wr_out, max_rd_out,
                                 n_checks, n_err), UVM_LOW)
  endfunction

endclass : pcie_axi_ib_scoreboard
