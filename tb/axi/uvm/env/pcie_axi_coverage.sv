// =============================================================================
// pcie_axi_coverage.sv
// Functional coverage of the AXI bridge (docs/stage2_axi_bridge.md 12.6)
//
// Sources
//   * monitors          : every channel handshake (hs_imp), S_AXI / M_AXI bursts
//   * outbound sb       : sample_ob_wr / sample_ob_rd (segments, ATU, MRRS ...)
//   * inbound sb        : sample_ib_wr / sample_ib_rd_rise / sample_ib_resp
//   * passive req agent : completions per tag (cpl_imp), MRd (req_imp)
//   * APB monitor       : INT_STATUS reads / W1C writes, IB_AXI_ATTR
//   * interfaces        : link_up edges (cg_link), irq edges (cg_reg)
// =============================================================================

`uvm_analysis_imp_decl(_cv_hs)
`uvm_analysis_imp_decl(_cv_saw)
`uvm_analysis_imp_decl(_cv_sar)
`uvm_analysis_imp_decl(_cv_swr)
`uvm_analysis_imp_decl(_cv_srd)
`uvm_analysis_imp_decl(_cv_maw)
`uvm_analysis_imp_decl(_cv_mwr)
`uvm_analysis_imp_decl(_cv_apb)
`uvm_analysis_imp_decl(_cv_cpl)
`uvm_analysis_imp_decl(_cv_req)

class pcie_axi_coverage extends uvm_component;
  `uvm_component_utils(pcie_axi_coverage)

  uvm_analysis_imp_cv_hs  #(axi4_hs_item,  pcie_axi_coverage) hs_imp;
  uvm_analysis_imp_cv_saw #(axi4_item,     pcie_axi_coverage) s_aw_imp;
  uvm_analysis_imp_cv_sar #(axi4_item,     pcie_axi_coverage) s_ar_imp;
  uvm_analysis_imp_cv_swr #(axi4_item,     pcie_axi_coverage) s_wr_imp;
  uvm_analysis_imp_cv_srd #(axi4_item,     pcie_axi_coverage) s_rd_imp;
  uvm_analysis_imp_cv_maw #(axi4_item,     pcie_axi_coverage) m_aw_imp;
  uvm_analysis_imp_cv_mwr #(axi4_item,     pcie_axi_coverage) m_wr_imp;
  uvm_analysis_imp_cv_apb #(apb_item,      pcie_axi_coverage) apb_imp;
  uvm_analysis_imp_cv_cpl #(pcie_cpl_item, pcie_axi_coverage) cpl_imp;
  uvm_analysis_imp_cv_req #(pcie_req_item, pcie_axi_coverage) req_imp;

  pcie_axi_cfg       cfg;
  pcie_axi_reg_model rm;

  // ---- state used by the sample functions ----
  protected axi4_item  s_wr_out[$];          // S_AXI writes: AW seen, B not yet
  protected axi4_item  s_rd_out[$];          // S_AXI reads : AR seen, last R not yet
  protected time       last_b_time[bit [31:0]];   // S_AXI DW address -> time of its last B
  protected int unsigned cpl_cnt[bit [4:0]];      // completions received per outstanding tag
  protected bit [4:0]  part_tag[$];               // tags with a partially received read
  protected bit        ib_en_q;
  protected int unsigned ib_rd_out;               // M_AXI reads outstanding (AR handshake .. R)
  protected time         ld_start;                // link-down start (cg_link_len)

  // ---------------------------------------------------------------------------
  covergroup cg_axi_hs with function sample(bit s_axi, axi4_ch_e ch, int unsigned wt,
                                            bit rdy_first, bit rdy_moved, bit b2b);
    option.per_instance = 1;
    cp_port: coverpoint s_axi { bins m_axi = {0}; bins s_axi = {1}; }
    cp_ch:   coverpoint ch;
    cp_rel:  coverpoint {rdy_first, (wt == 0)} {
      bins valid_first = {2'b00};                // VALID waited for READY
      bins same_cycle  = {2'b01};                // READY rose with VALID
      bins ready_first = {2'b11, 2'b10};
    }
    cp_wait: coverpoint wt { bins w0 = {0}; bins w1 = {1}; bins w2_7 = {[2:7]}; bins w8p = {[8:$]}; }
    cp_moved: coverpoint rdy_moved { bins moved = {1}; }
    cp_b2b:  coverpoint b2b { bins b2b = {1}; }
    x_port_ch_rel: cross cp_port, cp_ch, cp_rel;
    x_port_ch_wait: cross cp_port, cp_ch, cp_wait;
  endgroup

  // AW / W relative timing of a write (VALID times)
  covergroup cg_aw_w with function sample(bit s_axi, int unsigned rel, bit wait_both);
    option.per_instance = 1;
    cp_port: coverpoint s_axi { bins m_axi = {0}; bins s_axi = {1}; }
    cp_rel:  coverpoint rel { bins aw_first = {0}; bins w_first = {1}; bins w_all_first = {2}; bins same = {3}; }
    cp_both: coverpoint wait_both iff (!s_axi) { bins slave_waited_both = {1}; }
    x_port_rel: cross cp_port, cp_rel;
  endgroup

  covergroup cg_axi_attr with function sample(bit s_axi, bit lock, bit [3:0] cache, bit [2:0] prot, bit [3:0] qos);
    option.per_instance = 1;
    cp_lock:  coverpoint lock iff (s_axi);
    cp_cache: coverpoint cache;
    cp_prot:  coverpoint prot;
    cp_qos:   coverpoint qos iff (s_axi) { bins zero = {0}; bins mid = {[1:14]}; bins max = {15}; }
  endgroup

  covergroup cg_axi_id with function sample(bit is_wr, int unsigned same_id, int unsigned other_id);
    option.per_instance = 1;
    cp_dir:   coverpoint is_wr;
    cp_same:  coverpoint same_id  { bins none = {0}; bins some = {[1:$]}; }
    cp_other: coverpoint other_id { bins none = {0}; bins some = {[1:$]}; }
    x_all: cross cp_dir, cp_same, cp_other;
  endgroup

  covergroup cg_ob_wr with function sample(bit [7:0] len, bit [2:0] size, bit [1:0] a10, int unsigned pg_pos, bit [1:0] resp);
    option.per_instance = 1;
    cp_len:  coverpoint len { bins b1 = {0}; bins b2 = {1}; bins b3_15 = {[2:14]}; bins b16_63 = {[15:62]};
                              bins b64_255 = {[63:254]}; bins b256 = {255}; }
    cp_size: coverpoint size { bins s0 = {0}; bins s1 = {1}; bins s2 = {2}; }
    cp_a10:  coverpoint a10;
    cp_pos:  coverpoint pg_pos { bins page_start = {0}; bins middle = {1}; bins ends_at_4k = {2}; bins unaligned_last_dw = {3}; }
    cp_resp: coverpoint resp { bins okay = {0}; bins slverr = {2}; bins decerr = {3}; }
  endgroup

  covergroup cg_ob_strb with function sample(int unsigned cls, int unsigned pos);
    option.per_instance = 1;
    cp_cls: coverpoint cls { bins zero = {0}; bins full = {1}; bins head = {2}; bins tail = {3}; bins sparse = {4}; }
    cp_pos: coverpoint pos { bins first = {0}; bins middle = {1}; bins last = {2}; bins single = {3}; }
    x_cls_pos: cross cp_cls, cp_pos;
  endgroup

  covergroup cg_ob_strb_first with function sample(bit [3:0] strb, bit [1:0] a10, bit [2:0] size, bit all_zero);
    option.per_instance = 1;
    cp_strb: coverpoint strb;
    cp_a10:  coverpoint a10;
    cp_size: coverpoint size { bins s0 = {0}; bins s1 = {1}; bins s2 = {2}; }
    cp_zero: coverpoint all_zero { bins all_zero_burst = {1}; }
    x_first: cross cp_strb, cp_a10, cp_size;
  endgroup

  covergroup cg_ob_split with function sample(int unsigned n_mwr, pcie_axi_close_e reason, bit [2:0] mps, bit mps_cut);
    option.per_instance = 1;
    cp_n:      coverpoint n_mwr { bins n0 = {0}; bins n1 = {1}; bins n2 = {2}; bins n3_4 = {[3:4]}; bins n5p = {[5:$]}; }
    cp_reason: coverpoint reason;
    cp_mps:    coverpoint mps { bins mps128 = {0}; bins mps256 = {1}; }
    cp_cut:    coverpoint mps_cut;
    x_mps_cut: cross cp_mps, cp_cut;
  endgroup

  covergroup cg_ob_rd with function sample(bit [7:0] len, bit [2:0] size, bit [1:0] a10, int unsigned n_mrd,
                                           bit [2:0] mrrs, int unsigned out_rd);
    option.per_instance = 1;
    cp_len:  coverpoint len { bins b1 = {0}; bins b2 = {1}; bins b3_15 = {[2:14]}; bins b16_63 = {[15:62]};
                              bins b64_255 = {[63:254]}; bins b256 = {255}; }
    cp_size: coverpoint size { bins s0 = {0}; bins s1 = {1}; bins s2 = {2}; }
    cp_a10:  coverpoint a10;
    cp_nmrd: coverpoint n_mrd { bins n1 = {1}; bins n2 = {2}; bins n3_4 = {[3:4]}; bins n5p = {[5:$]}; }
    cp_mrrs: coverpoint mrrs { bins m128 = {0}; bins m256 = {1}; bins m512 = {2}; bins m1k = {3}; bins m_big = {[4:7]}; }
    cp_out:  coverpoint out_rd { bins o1 = {1}; bins o2_4 = {[2:4]}; bins o5_7 = {[5:7]}; bins o8p = {[8:$]}; }
  endgroup

  covergroup cg_ob_cpl with function sample(int unsigned n_cpl, bit interleaved, bit poisoned, bit [2:0] status);
    option.per_instance = 1;
    cp_n:      coverpoint n_cpl { bins c1 = {1}; bins c2 = {2}; bins c3p = {[3:$]}; }
    cp_ilv:    coverpoint interleaved;
    cp_poison: coverpoint poisoned;
    cp_status: coverpoint status { bins sc = {0}; bins ur = {1}; bins crs = {2}; bins ca = {4}; bins rsvd = {3, 5, 6, 7}; }
  endgroup

  covergroup cg_ob_err with function sample(int unsigned pattern, bit is_wr, bit [1:0] resp);
    option.per_instance = 1;
    cp_pat:  coverpoint pattern iff (!is_wr) { bins all_ok = {0}; bins all_err = {1}; bins ok_then_err = {2}; bins seg_change = {3}; }
    cp_dir:  coverpoint is_wr;
    cp_resp: coverpoint resp { bins okay = {0}; bins slverr = {2}; bins decerr = {3}; }
    x_dir_resp: cross cp_dir, cp_resp;
  endgroup

  covergroup cg_atu with function sample(int idx, int unsigned pg, bit hdr4);
    option.per_instance = 1;
    cp_idx:  coverpoint idx { bins miss = {-1}; bins win[] = {[0:7]}; }
    cp_pg:   coverpoint pg iff (idx >= 0) { bins first_page = {0}; bins last_page = {1}; bins other = {2}; bins single_page = {3}; }
    cp_hdr4: coverpoint hdr4 iff (idx >= 0) { bins dw3 = {0}; bins dw4 = {1}; }
  endgroup

  covergroup cg_ib with function sample(int unsigned kind, bit [3:0] be, bit dropped, bit rd_out_nz, int unsigned v);
    option.per_instance = 1;
    // kind 0: write accepted / dropped, 1: tgt_rd_valid rise, 2: B / R response, 3: IB_EN toggle
    cp_be:      coverpoint be iff (kind == 0);
    cp_drop:    coverpoint dropped iff (kind == 0);
    cp_wr_over_rd: coverpoint rd_out_nz iff (kind == 0 && !dropped) { bins write_passes_read = {1}; }
    cp_wr_out:  coverpoint v iff (kind == 1) { bins w0 = {0}; bins w1 = {1}; bins w2p = {[2:$]}; }
    cp_bresp:   coverpoint v iff (kind == 2 && be == 1) { bins okay = {0}; bins slverr = {2}; bins decerr = {3}; }
    cp_rresp:   coverpoint v iff (kind == 2 && be == 0) { bins okay = {0}; bins slverr = {2}; bins decerr = {3}; }
    cp_toggle:  coverpoint v iff (kind == 3) { bins off_with_rd = {0}; bins on_with_rd = {1}; }
  endgroup

  covergroup cg_order with function sample(int unsigned gap, bit both_dirs);
    option.per_instance = 1;
    cp_gap:  coverpoint gap { bins g0 = {0}; bins g1 = {1}; bins g2_10 = {[2:10]}; bins g11p = {[11:$]}; }
    cp_both: coverpoint both_dirs { bins ob_and_ib = {1}; }
  endgroup

  covergroup cg_link with function sample(int unsigned wr_st, int unsigned rd_st);
    option.per_instance = 1;
    // wr: 0 idle, 1 receiving W, 2 MWr header waiting, 3 payload in progress
    cp_wr: coverpoint wr_st { bins idle = {0}; bins recv_w = {1}; bins hdr_wait = {2}; bins payload = {3}; }
    // rd: 0 none, 1 read outstanding without data, 2 data partly returned
    cp_rd: coverpoint rd_st { bins none = {0}; bins issued = {1}; bins partial = {2}; }
    x_wr_rd: cross cp_wr, cp_rd;
  endgroup

  // length of a link-down period in cycles (12.6: link down length)
  covergroup cg_link_len with function sample(int unsigned n);
    option.per_instance = 1;
    cp_len: coverpoint n { bins c1_3 = {[1:3]}; bins c4_40 = {[4:40]}; bins c41_1000 = {[41:1000]}; bins c1001p = {[1001:$]}; }
  endgroup

  covergroup cg_reg with function sample(int unsigned bitn, int unsigned what);
    option.per_instance = 1;
    // what 0: seen set in INT_STATUS, 1: cleared by W1C
    cp_bit:  coverpoint bitn { bins b[] = {[0:21]}; }
    cp_what: coverpoint what { bins set = {0}; bins cleared = {1}; }
    x_bit_what: cross cp_bit, cp_what;
  endgroup

  covergroup cg_irq with function sample(bit rise);
    option.per_instance = 1;
    cp_edge: coverpoint rise { bins rise = {1}; bins fall = {0}; }
  endgroup

  function new(string name, uvm_component parent);
    super.new(name, parent);
    cg_axi_hs        = new();
    cg_aw_w          = new();
    cg_axi_attr      = new();
    cg_axi_id        = new();
    cg_ob_wr         = new();
    cg_ob_strb       = new();
    cg_ob_strb_first = new();
    cg_ob_split      = new();
    cg_ob_rd         = new();
    cg_ob_cpl        = new();
    cg_ob_err        = new();
    cg_atu           = new();
    cg_ib            = new();
    cg_order         = new();
    cg_link          = new();
    cg_link_len      = new();
    cg_reg           = new();
    cg_irq           = new();
  endfunction

  function void build_phase(uvm_phase phase);
    super.build_phase(phase);
    hs_imp   = new("hs_imp",   this);
    s_aw_imp = new("s_aw_imp", this);
    s_ar_imp = new("s_ar_imp", this);
    s_wr_imp = new("s_wr_imp", this);
    s_rd_imp = new("s_rd_imp", this);
    m_aw_imp = new("m_aw_imp", this);
    m_wr_imp = new("m_wr_imp", this);
    apb_imp  = new("apb_imp",  this);
    cpl_imp  = new("cpl_imp",  this);
    req_imp  = new("req_imp",  this);
  endfunction

  // ---------------------------------------------------------------------------
  function void write_cv_hs(axi4_hs_item h);
    cg_axi_hs.sample(h.is_s_axi, h.ch, h.wait_cycles, h.ready_first, h.ready_moved, h.b2b);
  endfunction

  protected function void id_count(axi4_item t, ref axi4_item q[$], output int unsigned same, output int unsigned other);
    same = 0;
    other = 0;
    foreach (q[i]) if (q[i].id == t.id) same++; else other++;
  endfunction

  function void write_cv_saw(axi4_item t);
    int unsigned same, other;
    id_count(t, s_wr_out, same, other);
    cg_axi_id.sample(1, same, other);
    cg_axi_attr.sample(1, t.lock, t.cache, t.prot, t.qos);
    s_wr_out.push_back(t);
  endfunction

  function void write_cv_sar(axi4_item t);
    int unsigned same, other;
    id_count(t, s_rd_out, same, other);
    cg_axi_id.sample(0, same, other);
    cg_axi_attr.sample(1, t.lock, t.cache, t.prot, t.qos);
    s_rd_out.push_back(t);
    // B -> AR to the same address (O-3 window)
    if (last_b_time.exists({t.addr[31:2], 2'b00}))
      cg_order.sample(($time - last_b_time[{t.addr[31:2], 2'b00}]) / cfg.env_cfg.clk_ns, ib_rd_out != 0);
  endfunction

  protected function int unsigned aw_w_rel(axi4_item t);
    if (t.t_aw_vld == t.t_w_vld) return 3;
    if (t.t_aw_vld < t.t_w_vld)  return 0;
    if (t.t_aw_vld > t.t_wlast)  return 2;
    return 1;
  endfunction

  function void write_cv_swr(axi4_item t);
    foreach (s_wr_out[i]) if (s_wr_out[i] == t) begin s_wr_out.delete(i); break; end
    cg_aw_w.sample(1, aw_w_rel(t), 0);
    for (int unsigned k = 0; k < t.beats(); k++) last_b_time[{t.addr[31:2], 2'b00} + 4 * k] = $time;
    cg_ob_err.sample(0, 1, t.resp[0]);
  endfunction

  function void write_cv_srd(axi4_item t);
    foreach (s_rd_out[i]) if (s_rd_out[i] == t) begin s_rd_out.delete(i); break; end
  endfunction

  function void write_cv_maw(axi4_item t);
    cg_axi_attr.sample(0, t.lock, t.cache, t.prot, t.qos);
  endfunction

  // M_AXI write complete: AW / W timing of the bridge as a master
  function void write_cv_mwr(axi4_item t);
    cg_aw_w.sample(0, aw_w_rel(t), cfg.m_cfg.aw_ready_mode == RDY_WAIT_BOTH);
  endfunction

  // INT_STATUS bits seen set (APB read) / cleared (W1C write)
  function void write_cv_apb(apb_item t);
    if (t.addr == pcie_axi_pkg::REG_INT_STATUS) begin
      for (int b = 0; b < pcie_axi_pkg::INT_W; b++)
        if (t.data[b]) cg_reg.sample(b, t.write ? 1 : 0);
    end
  endfunction

  function void write_cv_req(pcie_req_item r);
    if (!r.wr) cpl_cnt[r.tag] = 0;
  endfunction

  function void write_cv_cpl(pcie_cpl_item c);
    bit ilv = 0;
    if (!cpl_cnt.exists(c.tag)) cpl_cnt[c.tag] = 0;
    cpl_cnt[c.tag]++;
    foreach (part_tag[i]) if (part_tag[i] != c.tag) ilv = 1;
    if (c.last) begin
      cg_ob_cpl.sample(cpl_cnt[c.tag], ilv, c.poisoned, c.status);
      cpl_cnt.delete(c.tag);
      foreach (part_tag[i]) if (part_tag[i] == c.tag) begin part_tag.delete(i); break; end
    end else begin
      bit found = 0;
      foreach (part_tag[i]) if (part_tag[i] == c.tag) found = 1;
      if (!found) part_tag.push_back(c.tag);
    end
  endfunction

  // ---------------------------------------------------------------------------
  // called by the outbound scoreboard
  // ---------------------------------------------------------------------------
  protected function int unsigned page_pos(bit [31:0] a, int unsigned nbytes);
    bit [12:0] end_off = {1'b0, a[11:0]} + 13'(nbytes);
    if (a[11:2] == 10'h3FF && a[1:0] != 2'b00) return 3;
    if (end_off == 13'h1000) return 2;
    if (a[11:0] == 12'h000) return 0;
    return 1;
  endfunction

  protected function void sample_atu(int idx, bit [31:0] a, bit [63:0] pcie);
    int unsigned pg = 2;
    if (idx >= 0 && rm != null && idx < rm.atu.size()) begin
      if (rm.atu[idx].axi_base[31:12] == rm.atu[idx].axi_limit[31:12]) pg = 3;
      else if (a[31:12] == rm.atu[idx].axi_base[31:12])  pg = 0;
      else if (a[31:12] == rm.atu[idx].axi_limit[31:12]) pg = 1;
    end
    cg_atu.sample(idx, pg, pcie[63:32] != 0);
  endfunction

  function void sample_ob_wr(axi4_item t, ref pcie_axi_wseg segs[$], input int unsigned mps_dw, input int idx,
                             input bit [63:0] pcie);
    bit          all_zero = 1;
    int unsigned pos;
    bit [3:0]    s;
    bit          mps_cut = 0;
    cg_ob_wr.sample(t.len, t.size, t.addr[1:0], page_pos(t.addr, (t.size == 3'd2) ? 4 * t.beats() : 1), t.resp[0]);
    for (int unsigned k = 0; k < t.beats() && k < t.strb.size(); k++) begin
      s   = t.strb[k] & t.lanes(k);
      pos = (t.beats() == 1) ? 3 : (k == 0) ? 0 : (k + 1 == t.beats()) ? 2 : 1;
      if (s != 0) all_zero = 0;
      cg_ob_strb.sample(int'(pcie_axi_pkg::strb_class(s)), pos);
    end
    if (t.strb.size() != 0) cg_ob_strb_first.sample(t.strb[0], t.addr[1:0], t.size, all_zero);
    foreach (segs[i]) begin
      if (segs[i].reason == CR_MPS) mps_cut = 1;
      cg_ob_split.sample(segs.size(), segs[i].reason, (mps_dw == 32) ? 3'd0 : 3'd1, mps_cut);
    end
    if (segs.size() == 0) cg_ob_split.sample(0, CR_LAST, (mps_dw == 32) ? 3'd0 : 3'd1, 0);
    sample_atu(idx, t.addr, pcie);
  endfunction

  function void sample_ob_rd(axi4_item t, int unsigned rej, bit [2:0] mrrs, int idx, bit [63:0] pcie,
                             ref bit seg_err[$]);
    int unsigned seg_dw = pcie_axi_reg_model::mrrs_seg_dw(mrrs);
    int unsigned n_mrd = (t.beats() + seg_dw - 1) / seg_dw;
    int unsigned pat;
    bit          any_ok = 0, any_err = 0, change = 0;
    foreach (t.resp[k]) begin
      if (t.resp[k] == 2'b00) any_ok = 1; else any_err = 1;
      if (k > 0 && t.resp[k] != t.resp[k-1] && (k % seg_dw) == 0) change = 1;
    end
    pat = !any_err ? 0 : !any_ok ? 1 : change ? 3 : 2;
    cg_ob_err.sample(pat, 0, any_err ? t.resp[t.resp.size() - 1] : 2'b00);
    if (rej == 0) begin
      cg_ob_rd.sample(t.len, t.size, t.addr[1:0], n_mrd, mrrs, s_rd_out.size() + 1);
    end
    sample_atu((rej == 2) ? -1 : idx, t.addr, pcie);
  endfunction

  // ---------------------------------------------------------------------------
  // called by the inbound scoreboard
  // ---------------------------------------------------------------------------
  function void sample_ib_wr(bit [3:0] be, bit dropped, bit rd_out_nz);
    cg_ib.sample(0, be, dropped, rd_out_nz, 0);
  endfunction
  function void sample_ib_rd_rise(int unsigned wr_out);
    cg_ib.sample(1, 0, 0, 0, wr_out);
  endfunction
  function void sample_ib_resp(bit is_b, bit [1:0] resp);
    cg_ib.sample(2, is_b ? 4'd1 : 4'd0, 0, 0, resp);
  endfunction

  // ---------------------------------------------------------------------------
  // link down state / irq edges / IB_EN toggles with reads outstanding
  // ---------------------------------------------------------------------------
  task run_phase(uvm_phase phase);
    virtual pcie_link_if lv = cfg.env_cfg.link_cfg.vif;
    virtual pcie_req_if  rv = cfg.env_cfg.req_cfg.vif;
    virtual apb_if       pv = cfg.p_cfg.vif;
    virtual axi4_if      sv = cfg.s_cfg.vif;
    virtual axi4_if      mv = cfg.m_cfg.vif;
    bit up_q, irq_q;
    int unsigned wr_st, rd_st;
    forever begin
      @(lv.mon_cb);
      #0;
      if (lv.rst_n !== 1'b1) continue;
      if (up_q && lv.mon_cb.link_up !== 1'b1) begin
        wr_st = (rv.mon_cb.wd_valid === 1'b1) ? 3 :
                (rv.mon_cb.req_valid === 1'b1 && rv.mon_cb.req_wr === 1'b1) ? 2 :
                (sv.mon_cb.wvalid === 1'b1 || s_wr_out.size() != 0) ? 1 : 0;
        rd_st = 0;
        foreach (s_rd_out[i]) rd_st = (s_rd_out[i].data.size() != 0) ? 2 : (rd_st == 0) ? 1 : rd_st;
        cg_link.sample(wr_st, rd_st);
        ld_start = $time;
      end
      if (!up_q && lv.mon_cb.link_up === 1'b1 && ld_start != 0)
        cg_link_len.sample(($time - ld_start) / cfg.env_cfg.clk_ns);
      // M_AXI reads outstanding (cg_order: outbound and inbound traffic at once)
      if (mv.mon_cb.arvalid === 1'b1 && mv.mon_cb.arready === 1'b1) ib_rd_out++;
      if (mv.mon_cb.rvalid === 1'b1 && mv.mon_cb.rready === 1'b1 && ib_rd_out != 0) ib_rd_out--;
      up_q = (lv.mon_cb.link_up === 1'b1);
      if (pv.mon_cb.irq !== irq_q) cg_irq.sample(pv.mon_cb.irq === 1'b1);
      irq_q = (pv.mon_cb.irq === 1'b1);
      // IB_EN toggled while inbound reads are outstanding (M_AXI AR / R pending)
      if (rm != null && rm.ib_en() != ib_en_q && (mv.mon_cb.arvalid === 1'b1 || mv.mon_cb.rready === 1'b0))
        cg_ib.sample(3, 0, 0, 0, rm.ib_en());
      if (rm != null) ib_en_q = rm.ib_en();
    end
  endtask

  // 12.8 item 3: functional coverage in the log of every test
  function void report_phase(uvm_phase phase);
    string s;
    s = {s, $sformatf("\n cg_axi_hs        %6.2f %%", cg_axi_hs.get_inst_coverage())};
    s = {s, $sformatf("\n cg_aw_w          %6.2f %%", cg_aw_w.get_inst_coverage())};
    s = {s, $sformatf("\n cg_axi_attr      %6.2f %%", cg_axi_attr.get_inst_coverage())};
    s = {s, $sformatf("\n cg_axi_id        %6.2f %%", cg_axi_id.get_inst_coverage())};
    s = {s, $sformatf("\n cg_ob_wr         %6.2f %%", cg_ob_wr.get_inst_coverage())};
    s = {s, $sformatf("\n cg_ob_strb       %6.2f %%", cg_ob_strb.get_inst_coverage())};
    s = {s, $sformatf("\n cg_ob_strb_first %6.2f %%", cg_ob_strb_first.get_inst_coverage())};
    s = {s, $sformatf("\n cg_ob_split      %6.2f %%", cg_ob_split.get_inst_coverage())};
    s = {s, $sformatf("\n cg_ob_rd         %6.2f %%", cg_ob_rd.get_inst_coverage())};
    s = {s, $sformatf("\n cg_ob_cpl        %6.2f %%", cg_ob_cpl.get_inst_coverage())};
    s = {s, $sformatf("\n cg_ob_err        %6.2f %%", cg_ob_err.get_inst_coverage())};
    s = {s, $sformatf("\n cg_atu           %6.2f %%", cg_atu.get_inst_coverage())};
    s = {s, $sformatf("\n cg_ib            %6.2f %%", cg_ib.get_inst_coverage())};
    s = {s, $sformatf("\n cg_order         %6.2f %%", cg_order.get_inst_coverage())};
    s = {s, $sformatf("\n cg_link          %6.2f %%", cg_link.get_inst_coverage())};
    s = {s, $sformatf("\n cg_link_len      %6.2f %%", cg_link_len.get_inst_coverage())};
    s = {s, $sformatf("\n cg_reg           %6.2f %%", cg_reg.get_inst_coverage())};
    s = {s, $sformatf("\n cg_irq           %6.2f %%", cg_irq.get_inst_coverage())};
    `uvm_info("AXI_COV", {"\n---------------- AXI bridge functional coverage (this test) ----------------", s,
                          "\n----------------------------------------------------------------------------"}, UVM_LOW)
  endfunction

endclass : pcie_axi_coverage
