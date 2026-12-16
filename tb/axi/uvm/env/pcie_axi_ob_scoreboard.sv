// =============================================================================
// pcie_axi_ob_scoreboard.sv
// Outbound end-to-end scoreboard (docs/stage2_axi_bridge.md 12.4)
//
// Inputs
//   S_AXI monitor : aw_ap / ar_ap (address phase, sampled ATU / OB_EN / MPS /
//                   MRRS), wr_ap (complete write at B), rd_ap (complete read)
//   TLP checker   : every MWr on the link, in link order
//   link_if / tgt_if (cycle thread): link_up and Bus Master Enable history
//
// Writes
//   * expected BRESP: 5.2 items 1-5 at the AW handshake; SLVERR when link_up
//     was 0 in any cycle between AW and B (link_fell); BME = 0 during the
//     burst allows SLVERR (required when BME was 0 for the whole burst and the
//     burst has a segment)
//   * reference segmenter of 5.3 (WSTRB classes, MPS sampled at AW) -> the
//     expected MWr sequence in AW order, compared with the MWr TLPs in link
//     order ("next expected", not an address set). Segments of a burst that
//     ended with SLVERR, or of any burst followed by a link down, may be
//     missing (the TL flushed them): they are skipped and their DWs become
//     EITHER (old or new value accepted).
//   * expected Host memory: per DW a list of versions {AW time, B time,
//     acceptable values}; compared with host_mem at the end of the test
// Reads
//   * order: R bursts complete in AR order and are not interleaved (D-04)
//   * 6.2 items 1-5 -> every beat SLVERR / DECERR with RDATA = 0
//   * segments of min(32 << CTRL.MRRS, 256) DW (MRRS sampled at AR): a segment
//     starting in the host UR window -> DECERR, RDATA = 0
//   * OKAY beats: data compared on the valid byte lanes with the expected
//     memory. A write whose [AW, B] overlaps the read's [AR, last R] may be
//     seen or not; a write whose B came before the AR must be seen (O-3).
//     A read is checked once every write with AW before its last R has its B.
//   * error beats are predicted per segment from the fate of its MRd published
//     by pcie_axi_host_seq (drop / partial / late / status / poisoned DWs);
//     a read that saw a link down or BME = 0 may end each segment early (OKAY
//     prefix, then SLVERR). Manual-mode MRd are checked by the directed test.
//     Error beats carry RDATA = 0 (poisoned beats carry the data).
// INT_STATUS: the events predicted here are added to the register model.
// =============================================================================

`uvm_analysis_imp_decl(_ob_aw)
`uvm_analysis_imp_decl(_ob_wr)
`uvm_analysis_imp_decl(_ob_ar)
`uvm_analysis_imp_decl(_ob_rd)
`uvm_analysis_imp_decl(_ob_mwr)
`uvm_analysis_imp_decl(_ob_mrd)

typedef enum { CR_MPS, CR_ZERO, CR_HEAD, CR_TAIL, CR_SPARSE, CR_LAST } pcie_axi_close_e;

// one expected MWr
class pcie_axi_wseg extends uvm_object;
  `uvm_object_utils(pcie_axi_wseg)
  bit [63:0]       addr;
  int unsigned     len;
  bit [3:0]        fbe;
  bit [3:0]        lbe;
  bit [31:0]       data[$];
  pcie_axi_close_e reason;
  int unsigned     wr_seq;         // S_AXI AW order of its burst
  time             t_aw;
  bit              optional;       // burst ended with SLVERR: may be missing on the link
  function new(string name = "pcie_axi_wseg");
    super.new(name);
  endfunction
  function string convert2string();
    return $sformatf("MWr addr=%016h len=%0d be=%b/%b (burst #%0d)", addr, len, fbe, lbe, wr_seq);
  endfunction
endclass : pcie_axi_wseg

// one version of a Host memory DW
class pcie_axi_mver extends uvm_object;
  `uvm_object_utils(pcie_axi_mver)
  time       t_aw;
  time       t_b;
  bit [31:0] cands[$];             // acceptable values after this write
  bit        either;
  function new(string name = "pcie_axi_mver");
    super.new(name);
  endfunction
endclass : pcie_axi_mver

// one S_AXI burst in flight
class pcie_axi_ob_ctx extends uvm_object;
  `uvm_object_utils(pcie_axi_ob_ctx)
  axi4_item    t;
  int unsigned rej;                // 0 accepted, 1 unsupported (SLVERR), 2 ATU miss (DECERR)
  bit [63:0]   pcie;
  int          atu_idx;
  int unsigned mps_dw;             // writes: 32 << cfg_mps at AW
  int unsigned seg_dw;             // reads : min(32 << CTRL.MRRS, 256) at AR
  bit [2:0]    mrrs;               // reads : CTRL.MRRS at AR
  bit          link_down;          // link_up = 0 in a cycle of the burst
  time         ld_t;               // first such cycle
  bit          bme_off;            // Bus Master Enable = 0 in a cycle of the burst
  bit          bme_on;             // Bus Master Enable = 1 in a cycle of the burst
  bit          done;               // B / last R seen
  pcie_axi_mver vers[$];           // writes: versions created by this burst
  function new(string name = "pcie_axi_ob_ctx");
    super.new(name);
  endfunction
endclass : pcie_axi_ob_ctx

class pcie_axi_ob_scoreboard extends uvm_scoreboard;
  `uvm_component_utils(pcie_axi_ob_scoreboard)

  uvm_analysis_imp_ob_aw  #(axi4_item,     pcie_axi_ob_scoreboard) aw_imp;
  uvm_analysis_imp_ob_wr  #(axi4_item,     pcie_axi_ob_scoreboard) wr_imp;
  uvm_analysis_imp_ob_ar  #(axi4_item,     pcie_axi_ob_scoreboard) ar_imp;
  uvm_analysis_imp_ob_rd  #(axi4_item,     pcie_axi_ob_scoreboard) rd_imp;
  uvm_analysis_imp_ob_mwr #(pcie_tlp_item, pcie_axi_ob_scoreboard) mwr_imp;
  uvm_analysis_imp_ob_mrd #(pcie_tlp_item, pcie_axi_ob_scoreboard) mrd_imp;

  pcie_axi_cfg       cfg;
  pcie_axi_reg_model rm;
  pcie_axi_coverage  cov;                 // optional

  // (obsolete, kept so that older sequences compile: read errors are predicted
  // per segment from the Host fate log, 12.4)
  bit allow_rd_err;
  bit allow_rd_decerr;
  bit allow_wr_err;                       // tests with directed write errors: SLVERR B accepted

  // every MWr matched with an AXI write / every MRd of the bridge, in link
  // order (directed tests compare them with the tables of 5.6 / 6.3)
  pcie_tlp_item mwr_log[$];
  pcie_tlp_item mrd_log[$];

  protected pcie_axi_ob_ctx wr_ctx[$];    // AW seen, B not yet (AW order)
  protected pcie_axi_ob_ctx rd_ctx[$];    // AR seen, last R not yet (AR order)
  protected pcie_axi_ob_ctx rd_chk[$];    // reads waiting for older writes' B
  protected pcie_axi_wseg   exp_seg[$];   // expected MWr (AW order)
  protected pcie_tlp_item   mwr_q[$];     // MWr seen on the link, not matched yet
  protected pcie_axi_mver   mem[bit [63:0]][$];   // DW address -> versions (B order)
  protected bit [31:0]      base0[bit [63:0]];    // DW value before the first write (captured at AW)
  protected time            ld_time[$];   // link-down times
  protected time            last_r_done;

  int unsigned n_wr, n_rd, n_mwr_match, n_seg_skipped, n_either_dw, n_checks, n_err, n_rd_beats;

  function new(string name, uvm_component parent);
    super.new(name, parent);
  endfunction

  function void build_phase(uvm_phase phase);
    super.build_phase(phase);
    aw_imp  = new("aw_imp",  this);
    wr_imp  = new("wr_imp",  this);
    ar_imp  = new("ar_imp",  this);
    rd_imp  = new("rd_imp",  this);
    mwr_imp = new("mwr_imp", this);
    mrd_imp = new("mrd_imp", this);
  endfunction

  function void write_ob_mrd(pcie_tlp_item t);
    mrd_log.push_back(t);
  endfunction

  // reset in the middle of the test (AX-48): nothing in flight survives. Writes
  // that had no B may have reached the Host partly: their DWs become EITHER.
  function void reset();
    foreach (exp_seg[i]) make_either(exp_seg[i]);
    foreach (wr_ctx[i])
      if (wr_ctx[i].rej == 0) add_versions(wr_ctx[i], 1);
    wr_ctx.delete();
    rd_ctx.delete();
    rd_chk.delete();
    exp_seg.delete();
    mwr_q.delete();
    ld_time.push_back($time);
    `uvm_info("OB_SB", "reset: outbound predictions discarded", UVM_LOW)
  endfunction

  protected function void chk(bit ok, string id, string msg);
    n_checks++;
    if (!ok) begin
      n_err++;
      `uvm_error(id, msg)
    end
  endfunction

  // ---------------------------------------------------------------------------
  // link / BME history
  // ---------------------------------------------------------------------------
  task run_phase(uvm_phase phase);
    virtual pcie_link_if lv = cfg.env_cfg.link_cfg.vif;
    virtual pcie_tgt_if  tv = cfg.env_cfg.tgt_cfg.vif;
    bit up_q;
    bit up, bme;
    forever begin
      @(lv.mon_cb);
      #0;   // link_if and tgt_if clocking blocks both updated
      if (lv.rst_n !== 1'b1) continue;
      up  = (lv.mon_cb.link_up === 1'b1);
      bme = (tv.mon_cb.cfg_bus_master_en === 1'b1);
      if (up_q && !up) begin
        ld_time.push_back($time);
        fork
          automatic time t_ld = $time;
          begin
            repeat (4) @(lv.mon_cb);
            flush_dead_segs(t_ld);
          end
        join_none
      end
      up_q = up;
      foreach (wr_ctx[i]) begin
        if (!up && !wr_ctx[i].link_down) wr_ctx[i].ld_t = $time;
        if (!up)  wr_ctx[i].link_down = 1;
        if (!bme) wr_ctx[i].bme_off   = 1;
        else      wr_ctx[i].bme_on    = 1;
      end
      foreach (rd_ctx[i]) begin
        if (!up && !rd_ctx[i].link_down) rd_ctx[i].ld_t = $time;
        if (!up)  rd_ctx[i].link_down = 1;
        if (!bme) rd_ctx[i].bme_off   = 1;
        else      rd_ctx[i].bme_on    = 1;
      end
    end
  endtask

  // A few cycles after a link-down edge: every expected segment of a write
  // accepted before the edge that is not on the link yet never will be (the TL
  // flushed it; the bridge hands all segments of an OKAY write to the TL
  // before its B). Its DWs become EITHER now, so that reads checked from now on
  // accept the old value (9.1: "B already OKAY, MWr flushed by the TL").
  protected function void flush_dead_segs(time t_ld);
    try_match();
    while (exp_seg.size() != 0 && exp_seg[0].t_aw < t_ld) begin
      `uvm_info("OB_SB_WR", {"expected segment flushed by a link down: ", exp_seg[0].convert2string()}, UVM_MEDIUM)
      make_either(exp_seg[0]);
      void'(exp_seg.pop_front());
      n_seg_skipped++;
    end
  endfunction

  protected function bit link_down_since(time t);
    foreach (ld_time[i]) if (ld_time[i] >= t) return 1;
    return 0;
  endfunction

  // 5.2 / 6.2 items 1-4 (unsupported) and 5 (ATU miss) at the address handshake
  protected function void classify(pcie_axi_ob_ctx c);
    axi4_item t = c.t;
    c.rej = 0;
    if (!rm.ob_en() || t.burst != 2'b01 || t.size > 3'd2 || (t.size < 3'd2 && t.len != 0) ||
        (t.size == 3'd2 && (int'(t.addr[11:2]) + int'(t.len)) > 1023))
      c.rej = 1;
    else if (!rm.translate(t.addr, c.pcie, c.atu_idx))
      c.rej = 2;
  endfunction

  // ===========================================================================
  // Writes
  // ===========================================================================
  function void write_ob_aw(axi4_item t);
    bit [63:0]      a;
    pcie_axi_ob_ctx c = pcie_axi_ob_ctx::type_id::create("wr_ctx");
    c.t      = t;
    c.mps_dw = pcie_tl_util::mps_to_dw(cfg.env_cfg.tgt_cfg.vif.mon_cb.cfg_mps);
    classify(c);
    if (c.rej == 1) rm.int_set(pcie_axi_pkg::INT_OB_UNSUP);
    if (c.rej == 2) rm.int_set(pcie_axi_pkg::INT_OB_WR_ATU_MISS);
    // value of every DW the burst may write, before any MWr of it can reach the Host
    if (c.rej == 0)
      for (int unsigned k = 0; k < t.beats(); k++) begin
        a = {c.pcie[63:2], 2'b00} + 64'(4 * k);
        if (!base0.exists(a)) base0[a] = cfg.env_cfg.link_cfg.host_mem.read(a);
      end
    wr_ctx.push_back(c);
  endfunction

  protected function bit [31:0] base_val(bit [63:0] a);
    return base0.exists(a) ? base0[a] : cfg.env_cfg.link_cfg.host_mem.read(a);
  endfunction

  protected function void get_vers(bit [63:0] a, ref pcie_axi_mver vq[$]);
    vq.delete();
    if (mem.exists(a)) vq = mem[a];
  endfunction

  // WSTRB class of 5.3, written independently of pcie_axi_pkg::strb_class (the
  // RTL's classifier) so that a bug there is not shared by the model:
  //   contiguous run touching lane 3 = HEAD, touching lane 0 = TAIL, anything
  //   else that is neither empty nor full = SPARSE
  static function pcie_axi_pkg::strb_class_e ref_class(bit [3:0] s);
    int lo = -1, hi = -1, n = 0;
    for (int i = 0; i < 4; i++)
      if (s[i]) begin
        if (lo < 0) lo = i;
        hi = i;
        n++;
      end
    if (n == 0)               return pcie_axi_pkg::SC_ZERO;
    if (n == 4)               return pcie_axi_pkg::SC_FULL;
    if (hi - lo + 1 != n)     return pcie_axi_pkg::SC_SPARSE;
    if (hi == 3)              return pcie_axi_pkg::SC_HEAD;
    if (lo == 0)              return pcie_axi_pkg::SC_TAIL;
    return pcie_axi_pkg::SC_SPARSE;
  endfunction

  // reference segmenter (5.3)
  function void make_segs(axi4_item t, bit [63:0] pcie, int unsigned mps_dw, ref pcie_axi_wseg q[$]);
    pcie_axi_wseg cur;
    bit           open;
    bit [3:0]     s;
    bit [63:0]    dwa;
    bit           last;
    pcie_axi_pkg::strb_class_e c;
    q.delete();
    for (int unsigned k = 0; k < t.beats(); k++) begin
      s    = t.strb[k] & t.lanes(k);
      c    = ref_class(s);
      dwa  = {pcie[63:2], 2'b00} + 64'(4 * k);
      last = (k + 1 == t.beats());
      if (open && c inside {pcie_axi_pkg::SC_ZERO, pcie_axi_pkg::SC_HEAD, pcie_axi_pkg::SC_SPARSE}) begin
        cur.lbe    = (cur.len == 1) ? 4'h0 : 4'hF;
        cur.reason = (c == pcie_axi_pkg::SC_ZERO) ? CR_ZERO : (c == pcie_axi_pkg::SC_HEAD) ? CR_HEAD : CR_SPARSE;
        q.push_back(cur);
        open = 0;
      end
      case (c)
        pcie_axi_pkg::SC_FULL: begin
          if (open) begin
            cur.len++;
            cur.data.push_back(t.data[k]);
          end else begin
            cur = new_seg(dwa, 4'hF, t.data[k]);
            open = 1;
          end
        end
        pcie_axi_pkg::SC_HEAD: begin
          cur = new_seg(dwa, s, t.data[k]);
          open = 1;
        end
        pcie_axi_pkg::SC_TAIL: begin
          if (open) begin
            cur.len++;
            cur.data.push_back(t.data[k]);
            cur.lbe = s;
          end else begin
            cur = new_seg(dwa, s, t.data[k]);
          end
          if (cur.len == 1) cur.lbe = 4'h0;
          cur.reason = CR_TAIL;
          q.push_back(cur);
          open = 0;
        end
        pcie_axi_pkg::SC_SPARSE: begin
          cur = new_seg(dwa, s, t.data[k]);
          cur.lbe    = 4'h0;
          cur.reason = CR_SPARSE;
          q.push_back(cur);
          open = 0;
        end
        default: ;
      endcase
      if (open && (cur.len == mps_dw || last)) begin
        if (cur.len == 1) cur.lbe = 4'h0;
        else if (cur.lbe == 4'h0) cur.lbe = 4'hF;
        cur.reason = (cur.len == mps_dw) ? CR_MPS : CR_LAST;
        q.push_back(cur);
        open = 0;
      end
    end
  endfunction

  protected function pcie_axi_wseg new_seg(bit [63:0] a, bit [3:0] fbe, bit [31:0] d);
    pcie_axi_wseg g = pcie_axi_wseg::type_id::create("seg");
    g.addr = a;
    g.len  = 1;
    g.fbe  = fbe;
    g.lbe  = 4'hF;
    g.data.push_back(d);
    return g;
  endfunction

  // latest acceptable values of a Host memory DW
  protected function void cur_vals(bit [63:0] a, ref bit [31:0] v[$]);
    pcie_axi_mver vq[$];
    get_vers(a, vq);
    v.delete();
    if (vq.size() != 0) v = vq[vq.size() - 1].cands;
    else                v.push_back(base_val(a));
  endfunction

  protected function void add_uniq(ref bit [31:0] q[$], input bit [31:0] x);
    foreach (q[i]) if (q[i] == x) return;
    q.push_back(x);
  endfunction

  function void write_ob_wr(axi4_item t);
    pcie_axi_ob_ctx c;
    pcie_axi_wseg   segs[$];
    bit [1:0]       exp_resp;
    bit             either_ok;
    bit             proto;
    string          id = "OB_SB_WR";
    n_wr++;
    if (wr_ctx.size() == 0) begin
      chk(0, id, {"B without an AW in the scoreboard: ", t.convert2string()});
      return;
    end
    c = wr_ctx.pop_front();
    chk(c.t.seq_no == t.seq_no, id,
        $sformatf("B order differs from AW order: B of write #%0d, oldest write #%0d (O-6)", t.seq_no, c.t.seq_no));
    c.done = 1;
    // master protocol violations seen on this burst -> OB_AXI_PROTO (5.3, W-7)
    proto = 0;
    foreach (t.wlast[k]) if (t.wlast[k] != (k + 1 == t.beats())) proto = 1;
    if (c.rej == 0) foreach (t.strb[k]) if ((t.strb[k] & ~t.lanes(k)) != 0) proto = 1;
    if (proto) rm.int_set(pcie_axi_pkg::INT_OB_AXI_PROTO);

    if (c.rej == 0) make_segs(t, c.pcie, c.mps_dw, segs);
    // ---- expected BRESP ----
    either_ok = 0;
    exp_resp  = 2'b00;
    if (c.rej == 1)      exp_resp = 2'b10;
    else if (c.rej == 2) exp_resp = 2'b11;
    else if (c.link_down && c.ld_t <= t.t_wlast) exp_resp = 2'b10;  // link_fell before the last W beat
    else if (c.link_down) begin
      // link down after the last W beat: SLVERR when it came before the B was
      // produced inside the bridge (not visible here), OKAY after
      exp_resp  = 2'b00;
      either_ok = 1;
    end
    else if (segs.size() != 0 && c.bme_off && !c.bme_on) exp_resp = 2'b10;
    else if (!c.link_down) begin
      exp_resp  = 2'b00;
      either_ok = (segs.size() != 0 && c.bme_off) || allow_wr_err;
    end
    chk(t.resp[0] == exp_resp || (either_ok && t.resp[0] == 2'b10), id,
        $sformatf("BRESP %0d, expected %0d%s: %s (link down %0d, BME off %0d)", t.resp[0], exp_resp,
                  either_ok ? " or SLVERR" : "", t.convert2string(), c.link_down, c.bme_off));
    if (c.rej == 0 && t.resp[0] == 2'b10) rm.int_set(pcie_axi_pkg::INT_OB_WR_NOT_READY);

    // ---- expected MWr sequence and memory versions ----
    foreach (segs[i]) begin
      segs[i].wr_seq   = t.seq_no;
      segs[i].t_aw     = t.t_addr;
      segs[i].optional = (t.resp[0] != 2'b00);
      exp_seg.push_back(segs[i]);
    end
    if (c.rej == 0) add_versions(c, t.resp[0] != 2'b00);
    if (cov != null) cov.sample_ob_wr(t, segs, c.mps_dw, c.atu_idx, c.pcie);
    try_match();
    try_check_reads();
  endfunction

  protected function void add_versions(pcie_axi_ob_ctx c, bit either);
    axi4_item     t = c.t;
    bit [3:0]     s;
    bit [63:0]    a;
    bit [31:0]    old_v[$];
    bit [31:0]    nv;
    pcie_axi_mver v;
    for (int unsigned k = 0; k < t.beats() && k < t.strb.size() && k < t.data.size(); k++) begin
      s = t.strb[k] & t.lanes(k);
      if (s == 4'h0) continue;
      a = {c.pcie[63:2], 2'b00} + 64'(4 * k);
      cur_vals(a, old_v);
      v = pcie_axi_mver::type_id::create("ver");
      v.t_aw   = t.t_addr;
      v.t_b    = t.t_done;
      v.either = either;
      foreach (old_v[i]) begin
        nv = old_v[i];
        for (int b = 0; b < 4; b++) if (s[b]) nv[b*8 +: 8] = t.data[k][b*8 +: 8];
        add_uniq(v.cands, nv);
        if (either) add_uniq(v.cands, old_v[i]);
      end
      if (either) n_either_dw++;
      mem[a].push_back(v);
      c.vers.push_back(v);
    end
  endfunction

  // a skipped (flushed) segment: its DWs may keep their old value
  protected function void make_either(pcie_axi_wseg g);
    bit [63:0]    a;
    pcie_axi_mver vq[$];
    bit [31:0]    prev[$];
    for (int unsigned k = 0; k < g.len; k++) begin
      a = g.addr + 64'(4 * k);
      get_vers(a, vq);
      // the version made by this burst, then every later version built on top of it
      for (int i = vq.size() - 1; i >= 0; i--) begin
        if (vq[i].t_aw == g.t_aw) begin
          if (!vq[i].either) n_either_dw++;
          prev.delete();
          if (i > 0) prev = vq[i-1].cands;
          else       prev.push_back(base_val(a));
          for (int j = i; j < vq.size(); j++) begin
            vq[j].either = 1;
            foreach (prev[x]) add_uniq(vq[j].cands, prev[x]);
          end
          break;
        end
      end
    end
  endfunction

  function void write_ob_mwr(pcie_tlp_item t);
    mwr_q.push_back(t);
    try_match();
  endfunction

  protected function bit seg_match(pcie_tlp_item m, pcie_axi_wseg e);
    if (m.addr != e.addr || m.len != e.len || m.first_be != e.fbe || m.last_be != e.lbe) return 0;
    if (m.payload.size() != e.data.size()) return 0;
    foreach (e.data[i]) if (m.payload[i] != e.data[i]) return 0;
    return 1;
  endfunction

  protected function void try_match();
    pcie_tlp_item m;
    pcie_axi_wseg e;
    while (mwr_q.size() != 0 && exp_seg.size() != 0) begin
      m = mwr_q[0];
      e = exp_seg[0];
      if (seg_match(m, e)) begin
        mwr_log.push_back(mwr_q.pop_front());
        void'(exp_seg.pop_front());
        n_mwr_match++;
        n_checks++;
      end else if (e.optional || link_down_since(e.t_aw)) begin
        `uvm_info("OB_SB_WR", {"expected segment not on the link (flushed / not sent): ", e.convert2string()}, UVM_MEDIUM)
        make_either(e);
        void'(exp_seg.pop_front());
        n_seg_skipped++;
      end else begin
        chk(0, "OB_SB_MWR", $sformatf("MWr on the link %s does not match the expected %s",
                                      m.convert2string(), e.convert2string()));
        void'(mwr_q.pop_front());
      end
    end
  endfunction

  // ===========================================================================
  // Reads
  // ===========================================================================
  function void write_ob_ar(axi4_item t);
    pcie_axi_ob_ctx c = pcie_axi_ob_ctx::type_id::create("rd_ctx");
    c.t      = t;
    c.mrrs   = rm.mrrs();
    c.seg_dw = pcie_axi_reg_model::mrrs_seg_dw(c.mrrs);
    classify(c);
    if (c.rej == 1) rm.int_set(pcie_axi_pkg::INT_OB_UNSUP);
    if (c.rej == 2) rm.int_set(pcie_axi_pkg::INT_OB_RD_ATU_MISS);
    rd_ctx.push_back(c);
  endfunction

  function void write_ob_rd(axi4_item t);
    pcie_axi_ob_ctx c;
    string          id = "OB_SB_RD";
    n_rd++;
    if (rd_ctx.size() == 0) begin
      chk(0, id, {"R burst without an AR in the scoreboard: ", t.convert2string()});
      return;
    end
    c = rd_ctx.pop_front();
    chk(c.t.seq_no == t.seq_no, id,
        $sformatf("R burst of read #%0d completed before the older read #%0d (R must follow AR order, D-04)",
                  t.seq_no, c.t.seq_no));
    chk(t.t_first > last_r_done || n_rd == 1, id,
        $sformatf("R beats of read #%0d interleaved with the previous burst", t.seq_no));
    last_r_done = t.t_done;
    c.done = 1;
    rd_chk.push_back(c);
    try_check_reads();
  endfunction

  // a read is checked once no write with AW before its last R is still waiting for B
  protected function void try_check_reads();
    time oldest_aw;
    bit  any;
    while (rd_chk.size() != 0) begin
      any = 0;
      foreach (wr_ctx[i]) begin
        if (!any || wr_ctx[i].t.t_addr < oldest_aw) oldest_aw = wr_ctx[i].t.t_addr;
        any = 1;
      end
      if (any && oldest_aw <= rd_chk[0].t.t_done) return;
      check_read(rd_chk.pop_front());
    end
  endfunction

  // acceptable values of DW a for a read window [t0, t1]
  protected function void rd_vals(bit [63:0] a, time t0, time t1, ref bit [31:0] v[$]);
    int           base = -1;
    pcie_axi_mver vq[$];
    v.delete();
    get_vers(a, vq);
    if (vq.size() == 0) begin
      v.push_back(cfg.env_cfg.link_cfg.host_mem.read(a));
      return;
    end
    foreach (vq[i]) if (vq[i].t_b < t0) base = i;
    if (base >= 0) v = vq[base].cands;
    else           v.push_back(base_val(a));     // no write finished before the read
    foreach (vq[i])
      if (i > base && vq[i].t_aw <= t1 && vq[i].t_b >= t0)
        foreach (vq[i].cands[j]) add_uniq(v, vq[i].cands[j]);
  endfunction

  // ---------------------------------------------------------------------------
  // Fate of the MRd of one segment (pcie_axi_host_seq): the oldest unused record
  // with the segment's address and length received in [AR, last R] (before the
  // first link-down cycle of the read when there was one: a later MRd of the
  // same address belongs to a later read)
  // ---------------------------------------------------------------------------
  protected function pcie_axi_mrd_fate find_fate(bit [63:0] a, int unsigned n, pcie_axi_ob_ctx c);
    time t_hi = c.link_down ? c.ld_t : c.t.t_done;
    foreach (cfg.mrd_fates[i]) begin
      pcie_axi_mrd_fate f = cfg.mrd_fates[i];
      if (!f.used && f.addr == a && f.len == n && f.t_rx >= c.t.t_addr && f.t_rx <= t_hi) begin
        f.used = 1;
        return f;
      end
    end
    return null;
  endfunction

  // records that can no longer match a read: used ones, and every record older
  // than the oldest read still in flight
  protected function void gc_fates();
    time t_old;
    bit  any;
    foreach (rd_ctx[i]) begin
      if (!any || rd_ctx[i].t.t_addr < t_old) t_old = rd_ctx[i].t.t_addr;
      any = 1;
    end
    foreach (rd_chk[i]) begin
      if (!any || rd_chk[i].t.t_addr < t_old) t_old = rd_chk[i].t.t_addr;
      any = 1;
    end
    for (int i = cfg.mrd_fates.size() - 1; i >= 0; i--)
      if (cfg.mrd_fates[i].used || !any || cfg.mrd_fates[i].t_rx < t_old) cfg.mrd_fates.delete(i);
  endfunction

  // RRESP of a terminated segment for a completion status (6.7)
  protected static function bit [1:0] sts_resp(bit [2:0] sts);
    return (sts == PCIE_CPL_CA || sts == PCIE_CPL_CRS) ? 2'b10 : 2'b11;
  endfunction

  // OKAY beat: data compared on the valid byte lanes
  protected function void chk_rdata(pcie_axi_ob_ctx c, int unsigned k);
    axi4_item  t = c.t;
    bit [63:0] a = {c.pcie[63:2], 2'b00} + 64'(4 * k);
    bit [3:0]  ln = t.lanes(k);
    bit [31:0] m = pcie_axi_reg_model::bmask(ln);
    bit [31:0] vals[$];
    bit        ok;
    rd_vals(a, t.t_addr, t.t_done, vals);
    ok = 0;
    foreach (vals[i]) if ((vals[i] & m) == (t.data[k] & m)) ok = 1;
    chk(ok, "OB_SB_RD", $sformatf("read %s beat %0d (PCIe %016h): RDATA %08h, expected %08h%s (lanes %b)",
                                  t.convert2string(), k, a, t.data[k], vals[0],
                                  (vals.size() > 1) ? $sformatf(" or %0d other values", vals.size() - 1) : "", ln));
  endfunction

  // Per segment (6.7): the expected RRESP of every beat follows from the fate of
  // its MRd. A read that saw a link down or BME = 0 may instead end each
  // segment early: OKAY (or poisoned SLVERR) beats, then only error beats.
  protected function void check_read(pcie_axi_ob_ctx c);
    axi4_item         t = c.t;
    string            id = "OB_SB_RD";
    bit [1:0]         rej_resp;
    bit               seg_err[$];
    pcie_link_agent_cfg lc = cfg.env_cfg.link_cfg;
    int unsigned      nseg, k0, n;
    bit [63:0]        seg_addr;
    pcie_axi_mrd_fate f;
    bit [1:0]         exp[$];
    bit               pois[$];
    bit               tol, mono, strict_ok, mono_ok, any_err, in_tail, ur_win;
    bit [1:0]         tail_resp;
    string            why;
    n_rd_beats += t.beats();
    if (c.rej != 0) begin
      rej_resp = (c.rej == 1) ? 2'b10 : 2'b11;
      foreach (t.resp[k])
        chk(t.resp[k] == rej_resp && t.data[k] == 32'h0, id,
            $sformatf("rejected read %s beat %0d: RRESP %0d RDATA %08h, expected %0d / 0",
                      t.convert2string(), k, t.resp[k], t.data[k], rej_resp));
      if (cov != null) cov.sample_ob_rd(t, c.rej, c.mrrs, c.atu_idx, c.pcie, seg_err);
      return;
    end
    tol  = c.link_down || c.bme_off;
    nseg = (t.beats() + c.seg_dw - 1) / c.seg_dw;
    for (int unsigned sg = 0; sg < nseg; sg++) begin
      k0       = sg * c.seg_dw;
      n        = (t.beats() - k0 < c.seg_dw) ? t.beats() - k0 : c.seg_dw;
      seg_addr = {c.pcie[63:2], 2'b00} + 64'(4 * k0);
      ur_win   = (seg_addr >= lc.ur_base) && (seg_addr <= lc.ur_limit);
      f        = cfg.fate_log_en ? find_fate(seg_addr, n, c) : null;
      // ---- expected (strict) pattern ----
      exp.delete(); pois.delete();
      mono      = tol;
      tail_resp = 2'b10;
      why       = "";
      for (int unsigned k = 0; k < n; k++) begin
        pois.push_back(f != null && k < f.pois.size() && f.pois[k]);
        exp.push_back(2'b00);
      end
      if (f == null) begin
        if (cfg.fate_log_en && !tol)
          why = "no MRd of this segment reached the Host";
        if (ur_win) foreach (exp[k]) exp[k] = 2'b11;          // pcie_rc_responder_seq UR window
        if (ur_win) tail_resp = 2'b11;
      end else begin
        why = f.convert2string();
        case (f.kind)
          MF_OK:      foreach (exp[k]) exp[k] = pois[k] ? 2'b10 : 2'b00;
          MF_DROP:    foreach (exp[k]) exp[k] = 2'b10;
          MF_PARTIAL: foreach (exp[k]) exp[k] = (k >= f.n_sent) ? 2'b10 : (pois[k] ? 2'b10 : 2'b00);
          MF_LATE: begin                                       // in time: OKAY, after the CTO: SLVERR
            foreach (exp[k]) exp[k] = pois[k] ? 2'b10 : 2'b00;
            mono = 1;
          end
          MF_STATUS: begin
            foreach (exp[k]) exp[k] = sts_resp(f.sts);
            tail_resp = sts_resp(f.sts);
          end
          default: ;                                           // MF_MANUAL: the directed test checks it
        endcase
      end
      // ---- compare ----
      strict_ok = 1;
      for (int unsigned k = 0; k < n; k++) if (t.resp[k0 + k] != exp[k]) strict_ok = 0;
      // early end: OKAY / poisoned prefix, then SLVERR (or the status response)
      mono_ok = 1;
      in_tail = 0;
      for (int unsigned k = 0; k < n; k++) begin
        bit [1:0] r = t.resp[k0 + k];
        if (!in_tail && !(r == 2'b00 || (pois[k] && r == 2'b10))) in_tail = 1;
        if (in_tail && !(r == 2'b10 || r == tail_resp)) mono_ok = 0;
      end
      any_err = 0;
      for (int unsigned k = 0; k < n; k++) if (t.resp[k0 + k] != 2'b00) any_err = 1;
      seg_err.push_back(any_err);
      if (f != null && f.kind == MF_MANUAL)
        ;
      else
        chk(strict_ok || (mono && mono_ok), id,
            $sformatf("read %s segment %0d (beats %0d..%0d): RRESP %s, expected %s%s%s", t.convert2string(), sg,
                      k0, k0 + n - 1, resp_str(t.resp, k0, n), resp_str(exp, 0, n),
                      mono ? " or an early SLVERR end (link down / BME / late completion)" : "",
                      (why != "") ? {"; ", why} : ""));
      for (int unsigned k = 0; k < n; k++) begin
        if (t.resp[k0 + k] == 2'b00) chk_rdata(c, k0 + k);
        else if (!pois[k] && !(f != null && f.kind == MF_MANUAL))   // manual: poisoned DWs unknown here
          chk(t.data[k0 + k] == 32'h0, id, $sformatf("read %s beat %0d: RRESP %0d with RDATA %08h (6.7: 0)",
                                                     t.convert2string(), k0 + k, t.resp[k0 + k], t.data[k0 + k]));
      end
      // ---- INT_STATUS (10.2): the bits of the predicted cause ----
      if (any_err) begin
        if (f == null) begin
          if (ur_win) rm.int_set(pcie_axi_pkg::INT_OB_RD_UR, !tol);
        end else begin
          case (f.kind)
            MF_STATUS:
              if (f.sts == PCIE_CPL_CA)       rm.int_set(pcie_axi_pkg::INT_OB_RD_CA, !tol);
              else if (f.sts == PCIE_CPL_CRS) rm.int_set(pcie_axi_pkg::INT_OB_RD_CPL_ERR, !tol);
              else                            rm.int_set(pcie_axi_pkg::INT_OB_RD_UR, !tol);
            MF_MANUAL: begin
              rm.int_set(pcie_axi_pkg::INT_OB_RD_CPL_ERR, 0);
              rm.int_set(pcie_axi_pkg::INT_OB_RD_CA, 0);
              rm.int_set(pcie_axi_pkg::INT_OB_RD_POISON, 0);
              rm.int_set(pcie_axi_pkg::INT_OB_RD_CTO, 0);
              rm.int_set(pcie_axi_pkg::INT_OB_RD_UR, 0);
            end
            default: ;                     // DROP / PARTIAL / LATE: OB_RD_CTO from the TL event (RD-8)
          endcase
          foreach (pois[k]) if (pois[k] && t.resp[k0 + k] == 2'b10) rm.int_set(pcie_axi_pkg::INT_OB_RD_POISON, !tol);
        end
        if (tol) begin
          rm.int_set(pcie_axi_pkg::INT_OB_RD_NOT_READY, 0);
          rm.int_set(pcie_axi_pkg::INT_OB_RD_LINK_ABORT, 0);
          rm.int_set(pcie_axi_pkg::INT_OB_RD_CTO, 0);
        end
      end
    end
    gc_fates();
    if (cov != null) cov.sample_ob_rd(t, 0, c.mrrs, c.atu_idx, c.pcie, seg_err);
  endfunction

  protected static function string resp_str(bit [1:0] r[$], int unsigned k0, int unsigned n);
    string s = "";
    for (int unsigned k = 0; k < n; k++) s = {s, $sformatf("%0d", r[k0 + k])};
    return s;
  endfunction

  // ===========================================================================
  function bit is_idle();
    if (wr_ctx.size() || rd_ctx.size() || rd_chk.size() || mwr_q.size()) return 0;
    foreach (exp_seg[i]) if (!exp_seg[i].optional && !link_down_since(exp_seg[i].t_aw)) return 0;
    return 1;
  endfunction

  // Host memory vs the expected versions (call when the traffic is quiet)
  function void check_host_mem();
    bit [31:0]    act;
    bit           ok;
    pcie_axi_mver lv;
    // trailing segments flushed by a link down (nothing can follow them now)
    while (exp_seg.size() != 0 && (exp_seg[0].optional || link_down_since(exp_seg[0].t_aw))) begin
      make_either(exp_seg[0]);
      void'(exp_seg.pop_front());
      n_seg_skipped++;
    end
    foreach (mem[a]) begin
      if (mem[a].size() == 0) continue;
      lv  = mem[a][mem[a].size() - 1];
      act = cfg.env_cfg.link_cfg.host_mem.read(a);
      ok  = 0;
      foreach (lv.cands[i]) if (lv.cands[i] == act) ok = 1;
      chk(ok, "OB_SB_MEM", $sformatf("host memory %016h = %08h, expected %08h%s", a, act, lv.cands[0],
                                     lv.either ? " (EITHER)" : ""));
    end
  endfunction

  function int unsigned n_mem_dw();
    return mem.num();
  endfunction

  function void check_phase(uvm_phase phase);
    // flushed segments at the very end (link down after the last B)
    foreach (exp_seg[i])
      if (exp_seg[i].optional || link_down_since(exp_seg[i].t_aw)) make_either(exp_seg[i]);
      else chk(0, "OB_SB_END", {"expected MWr never seen on the link: ", exp_seg[i].convert2string()});
    foreach (mwr_q[i]) chk(0, "OB_SB_END", {"MWr on the link not explained by an AXI write: ", mwr_q[i].convert2string()});
    chk(wr_ctx.size() == 0, "OB_SB_END", $sformatf("%0d AXI writes without B", wr_ctx.size()));
    chk(rd_ctx.size() == 0, "OB_SB_END", $sformatf("%0d AXI reads not completed", rd_ctx.size()));
    while (rd_chk.size() != 0) check_read(rd_chk.pop_front());
    check_host_mem();
  endfunction

  function void report_phase(uvm_phase phase);
    `uvm_info("OB_SB", $sformatf({"\n---------------- outbound scoreboard ----------------",
                                  "\n AXI writes / reads          : %0d / %0d (%0d read beats)",
                                  "\n MWr matched / segments skipped (flushed) : %0d / %0d",
                                  "\n host memory DWs written     : %0d   EITHER DWs: %0d",
                                  "\n checks / errors             : %0d / %0d",
                                  "\n-----------------------------------------------------"},
                                 n_wr, n_rd, n_rd_beats, n_mwr_match, n_seg_skipped, mem.num(), n_either_dw,
                                 n_checks, n_err), UVM_LOW)
  endfunction

endclass : pcie_axi_ob_scoreboard
