// =============================================================================
// pcie_tl_scoreboard.sv
// Predicts the DUT behaviour from the traffic observed at its boundaries and
// checks it end-to-end.
//
//  Inbound  (RC -> DUT)
//    MWr  -> target writes (address/data/BE), UR when outside BAR0, malformed > MPS
//    MRd  -> CplD(s): header fields, byte count / lower address sequence,
//            MPS-limited and RCB-aligned splitting, data (BAR0 shadow memory)
//    Cfg  -> Cpl/CplD with the value of the configuration-space reference model
//    other NP -> Cpl UR
//  Outbound (application -> DUT -> RC)
//    MWr/MRd TLP header + payload, Requester ID, 3DW/4DW format, ordering
//    (a Non-Posted request never passes an earlier Posted request)
//  Completions back to the application
//    data / status / byte count / last flag vs the RC completions
//  Error pulses (malformed / UR / unexpected completion) counted vs prediction
// =============================================================================

`uvm_analysis_imp_decl(_rx)
`uvm_analysis_imp_decl(_tx)
`uvm_analysis_imp_decl(_req)
`uvm_analysis_imp_decl(_cpl)
`uvm_analysis_imp_decl(_tgt)
`uvm_analysis_imp_decl(_evt)
`uvm_analysis_imp_decl(_cto)

// Pending inbound non-posted request
class pcie_np_exp extends uvm_object;
  `uvm_object_utils(pcie_np_exp)
  pcie_tlp_item req;
  bit           ur;
  bit [31:0]    cur_off;        // BAR offset of the next completion
  int unsigned  remaining;      // byte count still expected
  int unsigned  got_dw;
  bit [31:0]    snap[];         // BAR data at the time the MRd was received
  // Values written to each DW by MWr received while this MRd is pending.
  // Posted writes may pass a read, so the completer may return any of them.
  bit [31:0]    later[int unsigned][$];
  function new(string name = "pcie_np_exp");
    super.new(name);
  endfunction
endclass

// Outstanding application read
class pcie_app_rd extends uvm_object;
  `uvm_object_utils(pcie_app_rd)
  pcie_req_item req;
  int unsigned  got_dw;
  int unsigned  lost_dw;        // data of its completions dropped as Malformed (not delivered)
  // completion timeout bookkeeping
  time          tx_time;        // MRd left the DUT (link monitor, EOP)
  int unsigned  lim_cyc;        // timeout limit L in cycles when it was sent
  bit           skip_bounds;    // DevCtl2 changed / disabled while outstanding
  time          last_dlv;       // last completion delivered to the application
  function new(string name = "pcie_app_rd");
    super.new(name);
  endfunction
endclass

class pcie_tl_scoreboard extends uvm_scoreboard;
  `uvm_component_utils(pcie_tl_scoreboard)

  uvm_analysis_imp_rx  #(pcie_tlp_item, pcie_tl_scoreboard) rx_imp;
  uvm_analysis_imp_tx  #(pcie_tlp_item, pcie_tl_scoreboard) tx_imp;
  uvm_analysis_imp_req #(pcie_req_item, pcie_tl_scoreboard) req_imp;
  uvm_analysis_imp_cpl #(pcie_cpl_item, pcie_tl_scoreboard) cpl_imp;
  uvm_analysis_imp_tgt #(pcie_tgt_item, pcie_tl_scoreboard) tgt_imp;
  uvm_analysis_imp_evt #(pcie_evt_item, pcie_tl_scoreboard) evt_imp;
  uvm_analysis_imp_cto #(pcie_cpl_item, pcie_tl_scoreboard) cto_imp;

  // Completion timeout (G-02)
  int unsigned n_cto, obs_cto_evt, n_late_cpl, n_tag_reuse;
  protected time         cto_time[bit [4:0]];   // timed-out tags still in quarantine (TB view)
  protected int unsigned cto_lim[bit [4:0]];    // their L in cycles (0 = unknown, no check)

  covergroup cg_cto with function sample(bit partial, bit [1:0] range, bit skipped);
    option.per_instance = 1;
    cp_partial: coverpoint partial { bins none = {0}; bins some = {1}; }
    cp_range:   coverpoint range   { bins v0000 = {0}; bins v0001 = {1}; bins v0010 = {2}; bins other = {3}; }
    cp_skip:    coverpoint skipped { bins timed = {0}; bins changed = {1}; }
    x_part_rng: cross cp_partial, cp_range;
  endgroup
  covergroup cg_cto_after with function sample(bit late_cpl, bit reuse);
    option.per_instance = 1;
    cp_late:  coverpoint late_cpl { bins late = {1}; }
    cp_reuse: coverpoint reuse    { bins reused = {1}; }
  endgroup

  pcie_tl_env_cfg cfg;
  pcie_cfg_model  cfgm;
  pcie_mem_model  shadow;        // expected content of BAR0

  // inbound
  protected pcie_tgt_item exp_tgt_wr[$];
  protected pcie_np_exp   rc_np[bit [7:0]];
  // outbound
  protected pcie_req_item app_p_q[$];
  protected pcie_req_item app_np[bit [4:0]];
  protected pcie_app_rd   app_rd[bit [4:0]];
  protected pcie_cpl_item app_cpl_exp[bit [4:0]][$];
  protected bit           ord_np[int unsigned];
  protected bit           ord_p_done[int unsigned];
  protected int unsigned  ord_wm;
  // events
  int unsigned exp_malformed, exp_ur, exp_unexp, exp_poisoned;
  // directed tests: the next N RC->DUT TLPs are corrupted on the wire in a way the
  // link monitor cannot see (e.g. missing SOP); the DUT must drop them as Malformed
  int unsigned rx_force_malformed;
  bit [4:0]    last_cto_tag;      // tag of the latest completion timeout
  bit [4:0]    last_rd_tag;       // tag of the latest application read
  int unsigned obs_malformed, obs_ur, obs_unexp, obs_poisoned;
  int unsigned exp_poison_cpl;   // poisoned completions accepted for our own reads
  // statistics
  int unsigned n_checks, n_tgt_wr, n_rc_cpl, n_app_p, n_app_np, n_app_cpl;

  function new(string name, uvm_component parent);
    super.new(name, parent);
    cg_cto       = new();
    cg_cto_after = new();
  endfunction

  function void build_phase(uvm_phase phase);
    super.build_phase(phase);
    rx_imp  = new("rx_imp",  this);
    tx_imp  = new("tx_imp",  this);
    req_imp = new("req_imp", this);
    cpl_imp = new("cpl_imp", this);
    tgt_imp = new("tgt_imp", this);
    evt_imp = new("evt_imp", this);
    cto_imp = new("cto_imp", this);
    if (!uvm_config_db #(pcie_tl_env_cfg)::get(this, "", "env_cfg", cfg))
      `uvm_fatal("CFG", "pcie_tl_env_cfg not found")
    cfgm     = pcie_cfg_model::type_id::create("cfgm");
    cfgm.cfg = cfg;
    cfgm.reset();
    shadow   = pcie_mem_model::type_id::create("shadow");
    shadow.seed_pattern = cfg.tgt_cfg.mem.seed_pattern;
  endfunction

  // ---------------------------------------------------------------------------
  // Small check helper
  // ---------------------------------------------------------------------------
  protected function void chk(bit ok, string id, string msg);
    n_checks++;
    if (!ok) `uvm_error(id, msg)
  endfunction

  // ===========================================================================
  // RC -> DUT
  // ===========================================================================
  function void write_rx(pcie_tlp_item t);
    if (rx_force_malformed != 0) begin
      rx_force_malformed--;
      exp_malformed++;
      return;
    end
    if (t.err != ERR_NONE) begin
      exp_malformed++;
      return;
    end
    case (t.kind)
      TLP_MWR:    predict_mwr(t);
      TLP_MRD:    predict_np(t, !cfgm.bar_hit(t.addr));
      TLP_CFGRD0,
      TLP_CFGWR0: begin
        if (t.len != 1 || t.tc != 0) exp_malformed++;
        // Poisoned CfgWr0 to our function: discarded, UR completion, logged as
        // Poisoned TLP Received. Function-number UR takes precedence.
        else if (t.kind == TLP_CFGWR0 && t.ep && t.func == 3'd0) predict_np(t, 1, 1);
        else predict_np(t, t.func != 3'd0);
      end
      TLP_MRDLK, TLP_IORD, TLP_IOWR, TLP_CFGRD1, TLP_CFGWR1:
                  predict_np(t, 1);
      TLP_MSG, TLP_MSGD: ;                                // silently discarded
      TLP_CPL, TLP_CPLD:
        if (t.kind == TLP_CPLD && t.len > cfgm.mps_dw()) begin             // CplD above MPS
          exp_malformed++;
          if (t.tag[7:5] == 0 && app_rd.exists(t.tag[4:0]) && t.req_id == cfgm.completer_id())
            app_rd[t.tag[4:0]].lost_dw += t.len;     // a missing middle completion is not detected (G-10)
        end
        else predict_app_cpl(t);
      default: ;
    endcase
  endfunction

  protected function void predict_mwr(pcie_tlp_item t);
    if (t.len > cfgm.mps_dw()) begin
      exp_malformed++;
      return;
    end
    if (!cfgm.bar_hit(t.addr)) begin
      exp_ur++;
      return;
    end
    if (t.ep) begin                       // poisoned write: data discarded (UR has precedence)
      exp_poisoned++;
      return;
    end
    for (int i = 0; i < t.len; i++) begin
      pcie_tgt_item w = pcie_tgt_item::type_id::create("exp_wr");
      w.wr   = 1;
      w.addr = (cfgm.bar_off(t.addr) + i * 4) & ~cfgm.bar_wmask();
      w.data = t.payload[i];
      w.be   = (i == 0) ? t.first_be : ((i == t.len - 1) ? t.last_be : 4'hF);
      exp_tgt_wr.push_back(w);
      shadow.write(64'(w.addr), w.data, w.be);
      // remember the new value for every pending read that covers this DW
      foreach (rc_np[tg]) begin
        pcie_np_exp e = rc_np[tg];
        if (e.req.kind == TLP_MRD && !e.ur) begin
          bit [31:0] start = cfgm.bar_off(e.req.addr);
          for (int k = 0; k < e.req.len; k++)
            if (((start + k * 4) & ~cfgm.bar_wmask()) == w.addr)
              e.later[k].push_back(shadow.read(64'(w.addr)));
        end
      end
    end
  endfunction

  protected function void predict_np(pcie_tlp_item t, bit ur, bit poison = 0);
    pcie_np_exp e = pcie_np_exp::type_id::create("np_exp");
    if (rc_np.exists(t.tag))
      `uvm_error("SB_RX", $sformatf("RC reused tag %02h while still outstanding", t.tag))
    e.req = t;
    e.ur  = ur;
    if (poison)  exp_poisoned++;
    else if (ur) exp_ur++;
    if (t.kind == TLP_MRD && !ur) begin
      e.cur_off   = cfgm.bar_off(t.addr);
      e.remaining = pcie_tl_util::calc_byte_count(t.len, t.first_be, t.last_be);
      e.snap      = new[t.len];
      foreach (e.snap[i]) e.snap[i] = shadow.read(64'((e.cur_off + i * 4) & ~cfgm.bar_wmask()));
    end
    rc_np[t.tag] = e;
  endfunction

  // RC completion for a DUT (application) read -> expected application completion
  protected function void predict_app_cpl(pcie_tlp_item t);
    pcie_cpl_item c;
    bit [4:0]     tag = t.tag[4:0];
    if (t.tag[7:5] != 0 || !app_rd.exists(tag) || t.req_id != cfgm.completer_id()) begin
      if (t.tag[7:5] == 0 && cto_time.exists(tag)) begin
        n_late_cpl++;                       // completion after the timeout, in quarantine
        cg_cto_after.sample(1, 0);
      end
      exp_unexp++;
      return;
    end
    c = pcie_cpl_item::type_id::create("exp_app_cpl");
    c.tag        = tag;
    c.status     = t.status;
    c.byte_count = t.byte_count;
    c.lower_addr = t.lower_addr;
    c.poisoned   = (t.kind == TLP_CPLD) && t.ep;
    if (c.poisoned) begin
      exp_poisoned++;
      exp_poison_cpl++;
    end
    c.last       = (t.kind == TLP_CPL) || (t.status != PCIE_CPL_SC) ||
                   (t.byte_count + t.lower_addr[1:0] <= t.len * 4);
    if (t.kind == TLP_CPLD && t.status == PCIE_CPL_SC) begin
      c.data = new[t.payload.size()];
      foreach (c.data[i]) c.data[i] = t.payload[i];
    end
    app_cpl_exp[tag].push_back(c);
  endfunction

  // ===========================================================================
  // DUT -> RC
  // ===========================================================================
  function void write_tx(pcie_tlp_item t);
    case (t.kind)
      TLP_CPL, TLP_CPLD: check_dut_cpl(t);
      TLP_MWR:           check_dut_mwr(t);
      TLP_MRD:           check_dut_mrd(t);
      default:           `uvm_error("SB_TX", {"unexpected TLP type from DUT: ", t.convert2string()})
    endcase
  endfunction

  protected function void check_dut_cpl(pcie_tlp_item t);
    pcie_np_exp   e;
    pcie_tlp_item r;
    string        id = "SB_CPL";
    n_rc_cpl++;
    if (!rc_np.exists(t.tag)) begin
      `uvm_error(id, {"DUT completion without a pending request: ", t.convert2string()})
      return;
    end
    e = rc_np[t.tag];
    r = e.req;
    chk(t.req_id == r.req_id,            id, $sformatf("Requester ID %04h != %04h", t.req_id, r.req_id));
    chk(t.cpl_id == cfgm.completer_id(), id, $sformatf("Completer ID %04h != %04h", t.cpl_id, cfgm.completer_id()));
    chk(t.tc == r.tc && t.attr == r.attr, id, "TC/Attr not copied from the request");
    chk(t.bcm == 0,                      id, "BCM must be 0");

    if (e.ur) begin
      chk(t.kind == TLP_CPL && t.status == PCIE_CPL_UR, id,
          $sformatf("expected Cpl UR for %s, got %s", r.convert2string(), t.convert2string()));
      if (r.kind == TLP_MRD) begin
        chk(t.byte_count == pcie_tl_util::calc_byte_count(r.len, r.first_be, r.last_be), id, "UR byte count");
        chk(t.lower_addr == {r.addr[6:2], 2'(pcie_tl_util::first_be_offset(r.first_be))}, id, "UR lower address");
      end
      rc_np.delete(t.tag);
      return;
    end

    case (r.kind)
      TLP_CFGRD0: begin
        bit [31:0] v, m;
        cfgm.read(r.cfg_reg, v, m);
        chk(t.kind == TLP_CPLD && t.status == PCIE_CPL_SC && t.len == 1, id, {"CfgRd: expected CplD SC len 1: ", t.convert2string()});
        chk(t.byte_count == 4 && t.lower_addr == 0, id, "CfgRd: byte count/lower address");
        if (t.payload.size() == 1)
          chk((t.payload[0] & m) == (v & m), id,
              $sformatf("CfgRd reg 0x%03h: got %08h expected %08h (mask %08h)", {r.cfg_reg, 2'b00}, t.payload[0], v, m));
        rc_np.delete(t.tag);
      end

      TLP_CFGWR0: begin
        chk(t.kind == TLP_CPL && t.status == PCIE_CPL_SC, id, {"CfgWr: expected Cpl SC: ", t.convert2string()});
        chk(t.byte_count == 4, id, "CfgWr: byte count");
        begin
          bit [3:0] old_val = cfgm.devctl2[3:0];
          cfgm.write(r.cfg_reg, r.payload[0], r.first_be);
          if (r.cfg_reg == 10'd26) begin  // Device Control 2
            // the disable bit only stops new timeouts; a new timeout value makes the
            // timing of outstanding reads and running quarantines implementation specific
            foreach (app_rd[tg]) app_rd[tg].skip_bounds = 1;
            if (cfgm.devctl2[3:0] != old_val)
              foreach (cto_lim[tg]) cto_lim[tg] = 0;
          end
        end
        // Bus/Device numbers are captured from every CfgWr0; this completion
        // itself still carries the previous Completer ID.
        cfgm.bus = r.bus;
        cfgm.dev = r.dev;
        rc_np.delete(t.tag);
      end

      TLP_MRD: begin
        bit [6:0] exp_la;
        bit       last;
        int       off = (e.got_dw == 0) ? pcie_tl_util::first_be_offset(r.first_be) : 0;
        exp_la = {e.cur_off[6:2], 2'(off)};
        chk(t.kind == TLP_CPLD && t.status == PCIE_CPL_SC, id, {"MRd: expected CplD SC: ", t.convert2string()});
        chk(t.len <= cfgm.mps_dw(),      id, $sformatf("CplD length %0d exceeds MPS %0d DW", t.len, cfgm.mps_dw()));
        chk(t.byte_count == e.remaining, id, $sformatf("byte count %0d expected %0d", t.byte_count, e.remaining));
        chk(t.lower_addr == exp_la,      id, $sformatf("lower address %02h expected %02h", t.lower_addr, exp_la));
        chk(e.got_dw + t.len <= r.len,   id, "completions return more data than requested");
        last = (e.got_dw + t.len >= r.len);
        if (!last)
          chk(((e.cur_off + t.len * 4) % 64) == 0, id,
              "intermediate completion does not end on a 64B (RCB) boundary");
        for (int i = 0; i < t.len && i < t.payload.size() && (e.got_dw + i) < r.len; i++) begin
          int unsigned k     = e.got_dw + i;
          bit [31:0]   snapv = e.snap[k];
          bit          ok    = (t.payload[i] == snapv);
          if (!ok && e.later.exists(k))
            foreach (e.later[k][j]) if (t.payload[i] == e.later[k][j]) ok = 1;
          chk(ok, id, $sformatf("MRd data DW%0d (BAR off %h): got %08h expected %08h (+%0d later writes)",
                                k, e.cur_off + i * 4, t.payload[i], snapv,
                                e.later.exists(k) ? e.later[k].size() : 0));
        end
        e.cur_off   += t.len * 4;
        e.remaining -= t.len * 4 - off;
        e.got_dw    += t.len;
        if (last) rc_np.delete(t.tag);
      end

      default: `uvm_error(id, {"unexpected completion for ", r.convert2string()})
    endcase
  endfunction

  protected function void check_common_req(pcie_tlp_item t, pcie_req_item r, string id);
    chk(t.req_id == cfgm.completer_id(), id, $sformatf("Requester ID %04h != %04h", t.req_id, cfgm.completer_id()));
    chk(t.addr == {r.addr[63:2], 2'b00}, id, $sformatf("address %h expected %h", t.addr, r.addr));
    chk(t.len == r.len,                  id, $sformatf("length %0d expected %0d", t.len, r.len));
    chk(t.first_be == r.first_be,        id, "first BE");
    chk(t.last_be == ((r.len == 1) ? 4'h0 : r.last_be), id, "last BE");
    chk(!(t.force_4dw),                  id, "4DW header used for an address below 4GB");
    chk(t.tc == 0 && t.attr == 0 && t.td == 0 && t.ep == 0, id, "TC/Attr/TD/EP must be 0");
  endfunction

  protected function void check_dut_mwr(pcie_tlp_item t);
    pcie_req_item r;
    n_app_p++;
    if (app_p_q.size() == 0) begin
      `uvm_error("SB_MWR", {"DUT MWr without application request: ", t.convert2string()})
      return;
    end
    r = app_p_q.pop_front();
    check_common_req(t, r, "SB_MWR");
    chk(t.len <= cfgm.mps_dw(), "SB_MWR", "MWr payload exceeds MPS");
    chk(t.payload.size() == r.data.size(), "SB_MWR", "payload size");
    foreach (r.data[i])
      if (i < t.payload.size())
        chk(t.payload[i] == r.data[i], "SB_MWR",
            $sformatf("payload DW%0d %08h expected %08h", i, t.payload[i], r.data[i]));
    ord_p_done[r.seq_no] = 1;
  endfunction

  protected function void check_dut_mrd(pcie_tlp_item t);
    pcie_req_item r;
    pcie_app_rd   a;
    n_app_np++;
    if (t.tag[7:5] != 0 || !app_np.exists(t.tag[4:0])) begin
      `uvm_error("SB_MRD", {"DUT MRd with unknown tag: ", t.convert2string()})
      return;
    end
    r = app_np[t.tag[4:0]];
    check_common_req(t, r, "SB_MRD");
    // ordering: every request accepted before this one must be an NP or already sent
    while (ord_wm < r.seq_no && (ord_np.exists(ord_wm) || ord_p_done.exists(ord_wm))) ord_wm++;
    chk(ord_wm >= r.seq_no, "SB_ORDER",
        $sformatf("MRd (seq %0d) passed an earlier posted write (seq %0d)", r.seq_no, ord_wm));
    a = pcie_app_rd::type_id::create("app_rd");
    a.req         = r;
    a.tx_time     = $time;
    a.lim_cyc     = cfgm.cto_limit_us() * cfg.cto_tick_cycles;
    a.skip_bounds = cfgm.cto_disabled();
    app_rd[t.tag[4:0]] = a;
    app_np.delete(t.tag[4:0]);
  endfunction

  // ===========================================================================
  // Application side
  // ===========================================================================
  function void write_req(pcie_req_item r);
    if (r.wr) begin
      app_p_q.push_back(r);
    end else begin
      if (app_np.exists(r.tag) || app_rd.exists(r.tag))
        `uvm_error("SB_REQ", $sformatf("DUT re-assigned tag %0d while outstanding", r.tag))
      if (cto_time.exists(r.tag)) begin
        // a timed-out tag must stay quarantined for at least L (G-02)
        longint unsigned since = ($time - cto_time[r.tag]) / cfg.clk_ns;
        if (cto_lim[r.tag] != 0)
          chk(since + 2 >= cto_lim[r.tag], "SB_CTO",
              $sformatf("timed-out tag %0d reused after %0d cycles, quarantine is %0d cycles",
                        r.tag, since, cto_lim[r.tag]));
        n_tag_reuse++;
        cg_cto_after.sample(0, 1);
        cto_time.delete(r.tag);
        cto_lim.delete(r.tag);
      end
      app_np[r.tag] = r;
      ord_np[r.seq_no] = 1;
      last_rd_tag = r.tag;
    end
  endfunction

  function void write_cpl(pcie_cpl_item c);
    pcie_cpl_item e;
    string        id = "SB_APPCPL";
    n_app_cpl++;
    if (!app_cpl_exp.exists(c.tag) || app_cpl_exp[c.tag].size() == 0) begin
      `uvm_error(id, {"unexpected completion at the application port: ", c.convert2string()})
      return;
    end
    e = app_cpl_exp[c.tag].pop_front();
    chk(c.status == e.status,         id, $sformatf("status %0d expected %0d", c.status, e.status));
    chk(c.byte_count == e.byte_count, id, $sformatf("byte count %0d expected %0d", c.byte_count, e.byte_count));
    chk(c.lower_addr == e.lower_addr, id, "lower address");
    chk(c.last == e.last,             id, $sformatf("last flag %0d expected %0d", c.last, e.last));
    chk(c.poisoned == e.poisoned,     id, $sformatf("poisoned flag %0d expected %0d", c.poisoned, e.poisoned));
    chk(c.data.size() == e.data.size(), id, $sformatf("data size %0d expected %0d", c.data.size(), e.data.size()));
    foreach (e.data[i])
      if (i < c.data.size())
        chk(c.data[i] == e.data[i], id, $sformatf("data DW%0d %08h expected %08h", i, c.data[i], e.data[i]));
    if (app_rd.exists(c.tag)) begin
      app_rd[c.tag].last_dlv = $time;
      app_rd[c.tag].got_dw += c.data.size();
      if (c.last) begin
        if (c.status == PCIE_CPL_SC)
          chk(app_rd[c.tag].got_dw + app_rd[c.tag].lost_dw == app_rd[c.tag].req.len, id,
              $sformatf("read tag %0d returned %0d DW (+%0d dropped as Malformed), requested %0d", c.tag,
                        app_rd[c.tag].got_dw, app_rd[c.tag].lost_dw, app_rd[c.tag].req.len));
        app_rd.delete(c.tag);
      end
    end
  endfunction

  function void write_tgt(pcie_tgt_item t);
    pcie_tgt_item e;
    bit [31:0]    m;
    if (!t.wr) return;
    n_tgt_wr++;
    if (exp_tgt_wr.size() == 0) begin
      `uvm_error("SB_TGT", {"unexpected target write: ", t.convert2string()})
      return;
    end
    e = exp_tgt_wr.pop_front();
    m = {{8{e.be[3]}}, {8{e.be[2]}}, {8{e.be[1]}}, {8{e.be[0]}}};
    chk(t.addr == e.addr && t.be == e.be && (t.data & m) == (e.data & m), "SB_TGT",
        $sformatf("target write %s expected %s", t.convert2string(), e.convert2string()));
  endfunction

  function void write_evt(pcie_evt_item ev);
    case (ev.ev)
      EV_MALFORMED: obs_malformed++;
      EV_UR:        obs_ur++;
      EV_UNEXP_CPL: obs_unexp++;
      EV_POISONED:  obs_poisoned++;
      EV_CPL_TIMEOUT: obs_cto_evt++;
      default: ;
    endcase
  endfunction

  // ===========================================================================
  // Completion Timeout (G-02)
  // ===========================================================================
  function void write_cto(pcie_cpl_item c);
    pcie_app_rd  a;
    bit [4:0]    tag = c.tag;
    string       id  = "SB_CTO";
    n_cto++;
    last_cto_tag = tag;
    if (!app_rd.exists(tag)) begin
      `uvm_error(id, $sformatf("completion timeout for tag %0d, which has no transmitted read outstanding", tag))
      return;
    end
    a = app_rd[tag];
    // false timeout: the final completion was already received on the link
    if (app_cpl_exp.exists(tag))
      foreach (app_cpl_exp[tag][i])
        chk(!app_cpl_exp[tag][i].last, id,
            $sformatf("tag %0d timed out although its final completion was received", tag));
    // timing: (L, 1.25L] after transmission, + scan latency; skipped when DevCtl2 changed
    if (!a.skip_bounds) begin
      longint unsigned el = ($time - a.tx_time) / cfg.clk_ns;
      longint unsigned hi = a.lim_cyc + a.lim_cyc / 4 + 32 + 4;
      chk(el + 2 >= a.lim_cyc, id,
          $sformatf("tag %0d timed out after %0d cycles, limit is %0d cycles (too early)", tag, el, a.lim_cyc));
      // a completion delivered near the end can legally hold the timeout back
      if (!(a.last_dlv != 0 && (($time - a.last_dlv) / cfg.clk_ns) <= a.lim_cyc / 4 + 64))
        chk(el <= hi, id,
            $sformatf("tag %0d timed out after %0d cycles, expected at most %0d (too late)", tag, el, hi));
    end
    cg_cto.sample(a.got_dw != 0,
                  (cfgm.devctl2[3:0] == 4'b0000) ? 2'd0 : (cfgm.devctl2[3:0] == 4'b0001) ? 2'd1 :
                  (cfgm.devctl2[3:0] == 4'b0010) ? 2'd2 : 2'd3,
                  a.skip_bounds);
    // completions seen on the link but not yet delivered: the DUT now drops them
    // as Unexpected (the tag is no longer outstanding)
    if (app_cpl_exp.exists(tag)) begin
      foreach (app_cpl_exp[tag][i]) begin
        exp_unexp++;
        if (app_cpl_exp[tag][i].poisoned) begin
          exp_poisoned--;
          exp_poison_cpl--;
        end
      end
      app_cpl_exp.delete(tag);
    end
    `uvm_info(id, $sformatf("tag %0d timed out (%0d DW delivered before)", tag, a.got_dw), UVM_MEDIUM)
    app_rd.delete(tag);
    // quarantine is measured from the timeout with the limit in force now (even
    // if the timing of the timeout itself could not be checked)
    cto_time[tag] = $time;
    cto_lim[tag]  = cfgm.cto_limit_us() * cfg.cto_tick_cycles;
  endfunction

  // ===========================================================================
  // Quiescence: nothing outstanding anywhere (used by the virtual sequences)
  // ===========================================================================
  function bit is_idle();
    if (exp_tgt_wr.size() || rc_np.size() || app_p_q.size() || app_np.size() || app_rd.size())
      return 0;
    foreach (app_cpl_exp[t]) if (app_cpl_exp[t].size()) return 0;
    return 1;
  endfunction

  // ===========================================================================
  // End of test
  // ===========================================================================
  function void check_phase(uvm_phase phase);
    chk(exp_tgt_wr.size() == 0, "SB_END", $sformatf("%0d expected target writes never happened", exp_tgt_wr.size()));
    chk(rc_np.size() == 0,      "SB_END", $sformatf("%0d RC requests never completed", rc_np.size()));
    foreach (rc_np[t]) `uvm_info("SB_END", {"  pending: ", rc_np[t].req.convert2string()}, UVM_LOW)
    chk(app_p_q.size() == 0,    "SB_END", $sformatf("%0d application writes never sent", app_p_q.size()));
    chk(app_np.size() == 0,     "SB_END", $sformatf("%0d application reads never sent", app_np.size()));
    chk(app_rd.size() == 0,     "SB_END", $sformatf("%0d application reads not completed", app_rd.size()));
    foreach (app_cpl_exp[t])
      chk(app_cpl_exp[t].size() == 0, "SB_END", $sformatf("tag %0d: completions not delivered to the application", t));
    chk(obs_malformed == exp_malformed, "SB_EVT", $sformatf("malformed events %0d expected %0d", obs_malformed, exp_malformed));
    chk(obs_ur == exp_ur,               "SB_EVT", $sformatf("UR events %0d expected %0d", obs_ur, exp_ur));
    chk(obs_unexp == exp_unexp,         "SB_EVT", $sformatf("unexpected-completion events %0d expected %0d", obs_unexp, exp_unexp));
    chk(obs_poisoned == exp_poisoned,   "SB_EVT", $sformatf("poisoned-TLP events %0d expected %0d", obs_poisoned, exp_poisoned));
    chk(obs_cto_evt == n_cto,           "SB_EVT", $sformatf("err_cpl_timeout events %0d, cto_valid pulses %0d", obs_cto_evt, n_cto));
  endfunction

  function void report_phase(uvm_phase phase);
    `uvm_info("SB", $sformatf({"\n---------------- scoreboard ----------------",
                               "\n checks performed        : %0d",
                               "\n target writes           : %0d",
                               "\n DUT completions         : %0d",
                               "\n DUT MWr / MRd           : %0d / %0d",
                               "\n application completions : %0d",
                               "\n malformed / UR / unexp / poisoned : %0d / %0d / %0d / %0d",
                               "\n cpl timeouts / late cpl / tag reuse : %0d / %0d / %0d",
                               "\n--------------------------------------------"},
                              n_checks, n_tgt_wr, n_rc_cpl, n_app_p, n_app_np, n_app_cpl,
                              obs_malformed, obs_ur, obs_unexp, obs_poisoned,
                              n_cto, n_late_cpl, n_tag_reuse), UVM_LOW)
  endfunction

endclass : pcie_tl_scoreboard
