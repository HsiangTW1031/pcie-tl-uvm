// =============================================================================
// pcie_adv_seqs.sv   (Stage 3 - advanced scenarios found during code review)
//
//   pcie_adv_rc_seq        : "director" base. Runs on the link sequencer (so it
//                            has cfg_rd/cfg_wr/mem_rd/mem_wr of pcie_rc_base_seq)
//                            and also owns handles to the application sequencer,
//                            the scoreboard and the link driver. One director
//                            per scenario keeps host and application actions in
//                            one thread of control.
//   pcie_adv_vseq          : virtual sequence = enumerate + run one director
//
//   Directors
//     pcie_adv_tag_dir          32 outstanding tags, completion-buffer budget, BME
//     pcie_adv_fc_wrap_dir      every credit counter wraps at least once
//     pcie_adv_b2b_dir          zero-idle bursts, TD=1 on every TLP type
//     pcie_adv_bar_len_dir      BAR0 boundaries, Length=1024 in both directions
//     pcie_adv_cpl_status_dir   CA / CRS / UR completions, RW1C status bits
//     pcie_adv_cov_dir          coverage-closure sweep
//     pcie_adv_link_flap_dir    link down / up in the middle of traffic
//     pcie_adv_link_raw_dir     same, DUT TX TLPs may be truncated by the link down
//     pcie_adv_link_mwr_dir     link down in the middle of an application MWr payload
//     pcie_adv_link_fast_dir    very short link down while the completer reads the target
//     pcie_adv_slow_app_dir     1024-DW read with a slow application (G-09)
// =============================================================================

class pcie_adv_rc_seq extends pcie_rc_base_seq;
  `uvm_object_utils(pcie_adv_rc_seq)

  pcie_tl_vseqr        vsqr;      // set by pcie_adv_vseq
  pcie_adv_scoreboard  sb;
  pcie_adv_link_driver drv;
  virtual pcie_link_if lvif;
  virtual pcie_req_if  rvif;
  virtual pcie_tgt_if  tvif;

  // flags shared with forked threads
  bit          app_thread_done;
  bit          bg_stop, bg_done;
  int unsigned n_app_threads_done;

  function new(string name = "pcie_adv_rc_seq");
    super.new(name);
  endfunction

  task pre_body();
    super.pre_body();
    lvif = ecfg.link_cfg.vif;
    rvif = ecfg.req_cfg.vif;
    tvif = ecfg.tgt_cfg.vif;
    drv  = pcie_adv_link_driver::inst;
    if (vsqr == null) `uvm_fatal("ADV_SEQ", "vsqr handle not set")
    if (!$cast(sb, vsqr.sb))
      `uvm_fatal("ADV_SEQ", "advanced sequences need pcie_adv_scoreboard (use pcie_adv_base_test)")
    if (drv == null)
      `uvm_fatal("ADV_SEQ", "advanced sequences need pcie_adv_link_driver (use pcie_adv_base_test)")
  endtask

  // ---------------------------------------------------------------------------
  // generic helpers
  // ---------------------------------------------------------------------------
  task clocks(int unsigned n);
    repeat (n) @(lvif.mon_cb);
  endtask

  task settle(int unsigned quiet = 200, int unsigned max_cycles = 200000);
    int unsigned q = 0;
    for (int unsigned n = 0; n < max_cycles; n++) begin
      @(lvif.mon_cb);
      q = sb.is_idle() ? q + 1 : 0;
      if (q >= quiet) return;
    end
    `uvm_error("SETTLE", $sformatf("DUT not idle after %0d cycles", max_cycles))
  endtask

  function bit [63:0] bar(int unsigned off = 0);
    return {32'h0, ecfg.bar0_addr + off};
  endfunction

  // TLP with no idle time in front of it and no bubbles
  function pcie_tlp_item mk0(pcie_tlp_kind_e k, string name = "adv_tlp");
    pcie_tlp_item t = mk(k, name);
    t.idle_cycles = 0;
    t.bubbles     = 0;
    return t;
  endfunction

  // Send-only memory write / read (nobody waits for the completion)
  task wr_nowait(bit [63:0] addr, int unsigned len, bit td = 0, bit [3:0] fbe = 4'hF, bit [3:0] lbe = 4'hF,
                 int unsigned idle = 0);
    pcie_tlp_item t = mk0(TLP_MWR, "adv_mwr");
    t.addr     = addr;
    t.len      = len;
    t.first_be = fbe;
    t.last_be  = (len == 1) ? 4'h0 : lbe;
    t.td       = td;
    t.idle_cycles = idle;
    t.payload  = new[len];
    foreach (t.payload[i]) t.payload[i] = $urandom();
    send(t);
  endtask

  task rd_nowait(bit [63:0] addr, int unsigned len, bit td = 0, bit [3:0] fbe = 4'hF, bit [3:0] lbe = 4'hF,
                 int unsigned idle = 0);
    pcie_tlp_item t = mk0(TLP_MRD, "adv_mrd");
    t.addr     = addr;
    t.len      = len;
    t.first_be = fbe;
    t.last_be  = (len == 1) ? 4'h0 : lbe;
    t.td       = td;
    t.idle_cycles = idle;
    t.payload.delete();
    send(t);
  endtask

  task cfg_nowait(bit wr, bit [9:0] regn, bit [31:0] data = 0, bit [3:0] be = 4'hF, bit td = 0,
                  bit [2:0] func = 0);
    pcie_tlp_item t = mk0(wr ? TLP_CFGWR0 : TLP_CFGRD0, "adv_cfg");
    t.cfg_reg  = regn;
    t.first_be = be;
    t.last_be  = 4'h0;
    t.len      = 1;
    t.func     = func;
    t.td       = td;
    if (wr) begin
      t.payload    = new[1];
      t.payload[0] = data;
    end else begin
      t.payload.delete();
    end
    send(t);
  endtask

  // ---------------------------------------------------------------------------
  // application side
  // ---------------------------------------------------------------------------
  task app_req(bit wr, bit [63:0] addr, int unsigned len, bit [3:0] fbe = 4'hF, bit [3:0] lbe = 4'hF);
    pcie_app_req_seq s = pcie_app_req_seq::type_id::create("adv_app_req");
    s.wr       = wr;
    s.addr     = addr;
    s.len      = len;
    s.first_be = fbe;
    s.last_be  = lbe;
    s.start(vsqr.req_seqr);
  endtask

  task app_wr_data(bit [63:0] addr, bit [31:0] data[]);
    pcie_app_req_seq s = pcie_app_req_seq::type_id::create("adv_app_wr");
    s.wr   = 1;
    s.addr = addr;
    s.len  = data.size();
    s.data = data;
    s.start(vsqr.req_seqr);
  endtask

  // The application request must stay blocked (req_valid=1, req_ready=0)
  task expect_req_stall(int unsigned cycles, string why);
    repeat (cycles) begin
      @(rvif.mon_cb);
      if (!(rvif.mon_cb.req_valid === 1'b1 && rvif.mon_cb.req_ready === 1'b0)) begin
        `uvm_error("ADV_STALL", $sformatf("request was expected to be blocked (%s): req_valid=%b req_ready=%b",
                                          why, rvif.mon_cb.req_valid, rvif.mon_cb.req_ready))
        return;
      end
    end
    `uvm_info("ADV_SEQ", $sformatf("request correctly blocked for %0d cycles (%s)", cycles, why), UVM_LOW)
  endtask

  // ---------------------------------------------------------------------------
  // host side (directed completer, used instead of pcie_rc_responder_seq)
  // ---------------------------------------------------------------------------
  task get_dut_req(output pcie_tlp_item t, input int unsigned max_cycles = 20000);
    t = null;
    for (int unsigned n = 0; n < max_cycles; n++) begin
      if (p_sequencer.req_mbx.try_get(t)) return;
      @(lvif.mon_cb);
    end
    t = null;
    `uvm_error("ADV_SEQ", "timeout waiting for a request TLP from the DUT")
  endtask

  function void drain_req_mbx();
    pcie_tlp_item t;
    while (p_sequencer.req_mbx.try_get(t)) begin end   // discard everything
  endfunction

  task start_host();
    pcie_rc_responder_seq s = pcie_rc_responder_seq::type_id::create("adv_host");
    fork
      s.start(p_sequencer, this);
    join_none
  endtask

  // Completion for the DUT request `r`. ndw = 0 -> Cpl (no data)
  function pcie_tlp_item mk_cpl(pcie_tlp_item r, bit [2:0] sts, int unsigned ndw,
                                int unsigned bc, bit [6:0] la, bit td = 0, bit [63:0] data_addr = 0);
    pcie_tlp_item   c = pcie_tlp_item::type_id::create("adv_cpl");
    pcie_tlp_kind_e k = (ndw != 0) ? TLP_CPLD : TLP_CPL;
    if (!c.randomize() with { kind == k; err == ERR_NONE; })
      `uvm_fatal("RAND", "completion randomize failed")
    c.cpl_id      = ecfg.link_cfg.rc_id;
    c.req_id      = r.req_id;
    c.tag         = r.tag;
    c.tc          = r.tc;
    c.attr        = r.attr;
    c.bcm         = 0;
    c.status      = sts;
    c.byte_count  = 13'(bc);
    c.lower_addr  = la;
    c.td          = td;
    c.ep          = 0;
    c.len         = (ndw != 0) ? ndw : 1;
    c.idle_cycles = 0;
    c.bubbles     = 0;
    c.payload     = new[ndw];
    foreach (c.payload[i]) c.payload[i] = ecfg.link_cfg.host_mem.read(data_addr + i * 4);
    return c;
  endfunction

  // Successful completion(s) for a DUT MRd, split on MPS boundaries (max_chunk
  // optionally forces smaller, RCB-aligned pieces). stop_after limits the number
  // of completions sent (0 = all).
  task complete_rd(pcie_tlp_item r, int unsigned max_chunk = 0, bit td = 0, int unsigned stop_after = 0);
    bit [63:0]   addr   = r.addr;
    int unsigned rem    = r.len;
    int unsigned bc     = pcie_tl_util::calc_byte_count(r.len, r.first_be, r.last_be);
    int unsigned off    = pcie_tl_util::first_be_offset(r.first_be);
    int unsigned mps_dw = ecfg.mps_dw();
    bit          first  = 1;
    int unsigned n      = 0;
    while (rem > 0) begin
      int unsigned chunk = mps_dw - ((addr >> 2) % mps_dw);
      if (max_chunk != 0 && chunk > max_chunk) chunk = max_chunk - ((addr >> 2) % max_chunk);
      if (chunk > rem) chunk = rem;
      send(mk_cpl(r, PCIE_CPL_SC, chunk, bc, {addr[6:2], first ? 2'(off) : 2'b00}, td, addr));
      bc   -= chunk * 4 - (first ? off : 0);
      rem  -= chunk;
      addr += chunk * 4;
      first = 0;
      n++;
      if (stop_after != 0 && n >= stop_after) return;
    end
  endtask

  // ---------------------------------------------------------------------------
  // link down / up
  // ---------------------------------------------------------------------------
  bit tx_clean = 1;                     // see pcie_adv_link_driver::bounce

  task link_bounce(int unsigned down_cycles);
    int unsigned n0 = drv.n_bounce;
    fork
      drv.bounce(down_cycles, tx_clean);
    join_none
    while (drv.n_bounce == n0) @(lvif.mon_cb);   // link_up is being driven low now
    clocks(2);                          // link_up low has reached the DUT, FSMs are idle
    sb.flush_link_down();
    drain_req_mbx();                    // the RC forgets the DUT requests as well
    // while the link is down every credit counter must sit at its initial value
    clocks(2);
    if (drv.link_is_up || lvif.mon_cb.link_up !== 1'b0) begin
      // very short link down: already up again, nothing to check here
    end else begin
    if (lvif.mon_cb.fc_ph_alloc  !== 8'(ecfg.rx_ph_credits)   || lvif.mon_cb.fc_pd_alloc  !== 12'(ecfg.rx_pd_credits) ||
        lvif.mon_cb.fc_nph_alloc !== 8'(ecfg.rx_nph_credits)  || lvif.mon_cb.fc_npd_alloc !== 12'(ecfg.rx_npd_credits))
      `uvm_error("ADV_LINK", "advertised credits not back at their initial value during link down")
    if (lvif.mon_cb.fc_ph_cons !== 0 || lvif.mon_cb.fc_pd_cons !== 0 || lvif.mon_cb.fc_nph_cons !== 0 ||
        lvif.mon_cb.fc_cplh_cons !== 0 || lvif.mon_cb.fc_cpld_cons !== 0)
      `uvm_error("ADV_LINK", "consumed-credit counters not cleared during link down")
    if (lvif.mon_cb.tx_valid === 1'b1 || rvif.mon_cb.cpl_valid === 1'b1 || tvif.mon_cb.wr_valid === 1'b1 ||
        tvif.mon_cb.rd_valid === 1'b1 || lvif.mon_cb.rx_ready === 1'b1 ||
        (rvif.mon_cb.req_ready === 1'b1 && rvif.mon_cb.req_wr !== 1'b1))
      // wd_ready (and req_ready for an MWr header) may legally stay high while the
      // link is down: the requester drains payloads / headers whose partner was
      // flushed, so the application never deadlocks on a flushed transfer (R-01)
      `uvm_error("ADV_LINK", "DUT interface still active while link_up = 0")
    end
    while (!drv.link_is_up) @(lvif.mon_cb);
    clocks(2);
  endtask

  // Background RC traffic that never waits for a completion (safe across a link down)
  task bg_rc_traffic();
    int unsigned bar_dw = ecfg.bar0_size() / 4;
    bg_done = 0;
    while (!bg_stop) begin
      int unsigned len = $urandom_range(1, 32);
      int unsigned off = $urandom_range(0, bar_dw - len);
      if ($urandom_range(0, 1)) wr_nowait(bar(off * 4), len, 0, 4'hF, 4'hF, $urandom_range(0, 3));
      else                      rd_nowait(bar(off * 4), len, 0, 4'hF, 4'hF, $urandom_range(0, 3));
    end
    bg_done = 1;
  endtask

  task stop_bg();
    bg_stop = 1;
    while (!bg_done) @(lvif.mon_cb);
    bg_stop = 0;
  endtask

  task body();
  endtask

endclass : pcie_adv_rc_seq

// =============================================================================
// Virtual sequence: enumerate, then run the director selected by the test
// =============================================================================
class pcie_adv_vseq extends pcie_base_vseq;
  `uvm_object_utils(pcie_adv_vseq)

  static string dir_type_name = "pcie_adv_rc_seq";

  function new(string name = "pcie_adv_vseq");
    super.new(name);
  endfunction

  task body();
    uvm_object      obj;
    pcie_adv_rc_seq d;
    uvm_factory     f = uvm_factory::get();
    enumerate();
    obj = f.create_object_by_name(dir_type_name, get_full_name(), "dir");
    if (obj == null || !$cast(d, obj))
      `uvm_fatal("ADV_VSEQ", {"cannot create director sequence ", dir_type_name})
    `uvm_info("ADV_VSEQ", {"running director ", dir_type_name}, UVM_LOW)
    d.vsqr = p_sequencer;
    d.start(p_sequencer.link_seqr, this);
  endtask
endclass : pcie_adv_vseq

// =============================================================================
// 1. Tag exhaustion, completion-buffer reservation, Bus Master Enable
// =============================================================================
class pcie_adv_tag_dir extends pcie_adv_rc_seq;
  `uvm_object_utils(pcie_adv_tag_dir)
  function new(string name = "pcie_adv_tag_dir"); super.new(name); endfunction

  task app_reads(int unsigned n, bit [63:0] base, int unsigned len);
    for (int unsigned i = 0; i < n; i++) app_req(0, base + 64'(i) * 64'h1000, len);
    n_app_threads_done++;
  endtask

  task body();
    pcie_tlp_item reqs[$];
    pcie_tlp_item t, c;
    bit           seen[int];
    bit [2:0]     sts;
    int unsigned  n_fit;

    // ---------------- 32 outstanding reads ----------------
    fork
      app_reads(33, 64'h0000_0001_0000_0000, 1);
    join_none
    for (int i = 0; i < 32; i++) begin
      get_dut_req(t);
      if (t == null) return;
      if (t.kind != TLP_MRD || t.tag > 31) `uvm_error("ADV_TAG", {"unexpected request: ", t.convert2string()})
      if (seen.exists(int'(t.tag))) `uvm_error("ADV_TAG", $sformatf("tag %0d used twice", t.tag))
      seen[int'(t.tag)] = 1;
      reqs.push_back(t);
    end
    if (seen.size() != 32) `uvm_error("ADV_TAG", $sformatf("only %0d distinct tags in use", seen.size()))
    clocks(20);
    expect_req_stall(300, "all 32 tags outstanding");
    if (p_sequencer.req_mbx.num() != 0) `uvm_error("ADV_TAG", "33rd read was transmitted while no tag was free")

    // Completions that must NOT free anything: tag[7:5] != 0 and wrong Requester ID
    c = mk_cpl(reqs[3], PCIE_CPL_SC, 1, 4, 0, 0, reqs[3].addr);
    c.tag = {3'b001, reqs[3].tag[4:0]};
    send(c);
    c = mk_cpl(reqs[4], PCIE_CPL_SC, 1, 4, 0, 0, reqs[4].addr);
    c.req_id = reqs[4].req_id ^ 16'h0100;
    send(c);
    clocks(100);
    expect_req_stall(50, "unexpected completions must not release a tag");

    // complete in reverse order -> the 33rd read gets the tag freed first
    for (int i = 31; i >= 0; i--) complete_rd(reqs[i], 0, (i % 3) == 0);
    get_dut_req(t);
    if (t == null) return;
    if (t.tag != reqs[31].tag)
      `uvm_info("ADV_TAG", $sformatf("33rd read uses tag %0d (first tag released was %0d)", t.tag, reqs[31].tag), UVM_LOW)
    complete_rd(t);
    settle(100);
    // a second completion for a tag that is free again is unexpected
    send(mk_cpl(reqs[7], PCIE_CPL_SC, 1, 4, 0, 0, reqs[7].addr));
    settle(100);

    // ---------------- completion-buffer budget ----------------
    // 128-DW read reserves 128 + 4*(8+1) = 164 DW; n_fit = budget / 164 fit,
    // read n_fit+1 waits (budget 1696 DW with the default RX_FIFO_DEPTH = 2048 -> 10 fit)
    reqs.delete();
    n_fit = ecfg.cpl_budget() / ecfg.cpl_rsv(128);
    fork
      app_reads(n_fit + 1, 64'h0000_0000_4000_0000, 128);
    join_none
    for (int i = 0; i < n_fit; i++) begin
      get_dut_req(t);
      if (t == null) return;
      reqs.push_back(t);
    end
    clocks(20);
    expect_req_stall(300, "completion buffer budget exhausted");
    if (p_sequencer.req_mbx.num() != 0)
      `uvm_error("ADV_TAG", $sformatf("read %0d (128 DW) was transmitted beyond the completion budget", n_fit + 1))
    complete_rd(reqs[0], 16);                 // 8 completions of 64 bytes
    get_dut_req(t);
    if (t == null) return;
    reqs.push_back(t);
    for (int i = 1; i <= n_fit; i++) complete_rd(reqs[i], (i % 2) ? 0 : 32);
    settle(100);

    // ---------------- Bus Master Enable = 0 blocks new requests ----------------
    cfg_wr(10'd1, 32'h0000_0002, sts);
    fork
      app_reads(1, 64'h0000_0000_5000_0000, 2);
    join_none
    clocks(20);
    expect_req_stall(100, "Bus Master Enable = 0");
    cfg_wr(10'd1, 32'h0000_0006, sts);
    get_dut_req(t);
    if (t == null) return;
    complete_rd(t);
    while (n_app_threads_done < 3) clocks(1);
    settle(200);
  endtask
endclass : pcie_adv_tag_dir

// =============================================================================
// 2. Credit counters wrap-around (all six consumed + four allocated counters)
// =============================================================================
class pcie_adv_fc_wrap_dir extends pcie_adv_rc_seq;
  `uvm_object_utils(pcie_adv_fc_wrap_dir)
  function new(string name = "pcie_adv_fc_wrap_dir"); super.new(name); endfunction

  task rc_side();
    int unsigned bar_dw = ecfg.bar0_size() / 4;
    // PH (8 bit) and PD (12 bit) allocated: 280 x 64 DW = 280 hdr / 4480 data credits
    for (int i = 0; i < 280; i++) wr_nowait(bar(($urandom_range(0, bar_dw / 64 - 1)) * 256), 64, 0);
    // CPLD consumed (12 bit): 18 x 1024-DW read = 4608 data credits, 288 completions
    for (int i = 0; i < 18; i++) rd_nowait(bar(0), 1024);
    // NPH allocated (8 bit) / NPD allocated (12 bit): 4200 CfgWr0 (1 data credit each)
    for (int i = 0; i < 4200; i++) cfg_nowait(1, 10'd15, 32'(i), 4'h1);
    n_app_threads_done++;
  endtask

  task app_side();
    // PH / PD consumed: 270 x 64 DW ; NPH consumed: 270 reads
    for (int i = 0; i < 270; i++) begin
      app_req(1, 64'h0000_0000_8000_0000 + 64'(i % 16) * 256, 64);
      app_req(0, 64'h0000_0002_0000_0000 + 64'(i % 16) * 256, 1 + (i % 8));
    end
    n_app_threads_done++;
  endtask

  task body();
    start_host();
    fork
      rc_side();
      app_side();
    join
    settle(300, 600000);
  endtask
endclass : pcie_adv_fc_wrap_dir

// =============================================================================
// 3. Back-to-back TLPs (zero idle) and TD=1 on every type
// =============================================================================
class pcie_adv_b2b_dir extends pcie_adv_rc_seq;
  `uvm_object_utils(pcie_adv_b2b_dir)
  function new(string name = "pcie_adv_b2b_dir"); super.new(name); endfunction

  task app_side();
    for (int i = 0; i < 120; i++) begin
      if (i % 3 == 2) app_req(0, 64'h0000_0003_0000_0000 + 64'(i) * 64, 1 + (i % 16));
      else            app_req(1, 64'h0000_0000_9000_0000 + 64'(i) * 64, 1 + (i % 16));
    end
    n_app_threads_done++;
  endtask

  task body();
    start_host();
    fork
      app_side();
    join_none
    for (int round = 0; round < 40; round++) begin
      bit td = round[0];
      case (round % 4)
        0: for (int i = 0; i < 8; i++) wr_nowait(bar(i * 32), 8, td);                 // uses all 8 PH / 64 PD credits
        1: for (int i = 0; i < 8; i++) rd_nowait(bar(i * 32), 1 + i, td);             // all 8 NPH credits
        2: begin                                                                      // P / NP / Msg interleaved
          for (int i = 0; i < 4; i++) begin
            wr_nowait(bar(32'h400 + i * 16), 4, td);
            cfg_nowait(i[0], 10'd15, 32'h0000_0011 * i, 4'h1, td);
            rd_nowait(bar(32'h400 + i * 16), 4, td);
          end
        end
        default: begin                                                                // 1-DW bursts
          for (int i = 0; i < 8; i++) wr_nowait(bar(32'h800 + i * 4), 1, td, 4'(1 << (i % 4)));
          for (int i = 0; i < 8; i++) rd_nowait(bar(32'h800 + i * 4), 1, td, 4'(1 << (i % 4)));
        end
      endcase
      clocks(120);
    end
    while (n_app_threads_done < 1) clocks(1);
    settle(200);
  endtask
endclass : pcie_adv_b2b_dir

// =============================================================================
// 4. BAR0 boundary accesses and Length = 1024 (Length field 0)
// =============================================================================
class pcie_adv_bar_len_dir extends pcie_adv_rc_seq;
  `uvm_object_utils(pcie_adv_bar_len_dir)
  function new(string name = "pcie_adv_bar_len_dir"); super.new(name); endfunction

  task expect_status(bit [63:0] addr, int unsigned len, bit [2:0] exp, string what,
                     bit [3:0] fbe = 4'hF, bit [3:0] lbe = 4'hF);
    bit [31:0] d[$];
    bit [2:0]  sts;
    mem_rd(addr, len, d, sts, fbe, lbe);
    if (sts != exp)
      `uvm_error("ADV_BAR", $sformatf("%s: MRd %h len %0d answered with status %0d, expected %0d", what, addr, len, sts, exp))
    if (exp == PCIE_CPL_SC && d.size() != len)
      `uvm_error("ADV_BAR", $sformatf("%s: %0d DW returned, %0d requested", what, d.size(), len))
  endtask

  task body();
    int unsigned size = ecfg.bar0_size();
    bit [31:0]   pat[];
    bit [31:0]   d[$];
    bit [31:0]   w1[] = new[1];
    bit [31:0]   w2[] = new[2];
    bit [2:0]    sts;
    pcie_tlp_item t;

    td_pct = 50;
    // ---- first / last DW of the BAR, every single-byte enable ----
    for (int b = 0; b < 4; b++) begin
      w1[0] = $urandom();
      mem_wr(bar(0), w1, 4'(1 << b));
      w1[0] = $urandom();
      mem_wr(bar(size - 4), w1, 4'(1 << b));
    end
    expect_status(bar(0), 1, PCIE_CPL_SC, "first DW");
    expect_status(bar(size - 4), 1, PCIE_CPL_SC, "last DW");
    expect_status(bar(size - 4), 1, PCIE_CPL_SC, "last DW, zero-length read", 4'h0);
    expect_status(bar(size - 8), 2, PCIE_CPL_SC, "ends at the BAR limit", 4'hC, 4'h3);
    w2[0] = $urandom(); w2[1] = $urandom();
    mem_wr(bar(size - 8), w2, 4'h8, 4'h1);
    // ---- one DW outside on both sides: UR ----
    expect_status(bar(0) - 4, 1, PCIE_CPL_UR, "base - 4");
    expect_status(bar(size), 1, PCIE_CPL_UR, "base + size");
    mem_wr(bar(0) - 4, w1);                         // posted UR, dropped
    mem_wr(bar(size), w1);
    expect_status(bar(0) - 8, 2, PCIE_CPL_UR, "ends at base");
    // ---- 4DW header with an address below 4GB still decodes (G-17: not rejected) ----
    t = mk0(TLP_MWR, "mwr_4dw");
    t.addr = bar(32'h40); t.len = 2; t.first_be = 4'hF; t.last_be = 4'hF; t.force_4dw = 1;
    t.payload = new[2]; t.payload[0] = 32'h4D57_0001; t.payload[1] = 32'h4D57_0002;
    send(t);
    t = mk0(TLP_MRD, "mrd_4dw");
    t.addr = bar(32'h40); t.len = 2; t.first_be = 4'hF; t.last_be = 4'hF; t.force_4dw = 1;
    t.payload.delete();
    send(t);
    expect_status({32'h1, ecfg.bar0_addr}, 1, PCIE_CPL_UR, "BAR address above 4GB");
    settle(50);

    // ---- Length = 1024: read the complete BAR with one request ----
    pat = new[64];
    for (int blk = 0; blk < size / 256; blk++) begin
      foreach (pat[i]) pat[i] = {16'hBA5E, 16'(blk * 64 + i)};
      mem_wr(bar(blk * 256), pat);
    end
    settle(50);
    if (size == 4096) begin
      mem_rd(bar(0), 1024, d, sts);
      if (sts != PCIE_CPL_SC || d.size() != 1024)
        `uvm_error("ADV_LEN", $sformatf("1024-DW read: status %0d, %0d DW", sts, d.size()))
      foreach (d[i])
        if (d[i] != {16'hBA5E, 16'(i)}) begin
          `uvm_error("ADV_LEN", $sformatf("1024-DW read: DW%0d = %08h", i, d[i]))
          break;
        end
      mem_rd(bar(0), 1024, d, sts, 4'h8, 4'h1);     // byte count 4090, lower address 3
      if (sts != PCIE_CPL_SC || d.size() != 1024) `uvm_error("ADV_LEN", "1024-DW read with partial BEs failed")
      rd_nowait(bar(0), 1024, 1);                   // with digest, overlapped by writes
      wr_nowait(bar(32'h200), 64);
      rd_nowait(bar(32'hC00), 256);
    end
    settle(100);

    // ---- application side: 1024-DW reads (Length field 0 on the DUT TX) ----
    start_host();
    app_req(0, 64'h0000_0004_0000_0000, 1024);            // 4DW header, whole 4K page
    settle(100);
    app_req(0, 64'h0000_0000_7000_0000, 1024, 4'hE, 4'h7); // 3DW header, byte count 4094
    settle(100);
    app_req(1, 64'h0000_0000_7000_0F00, 64);               // MPS-sized write ending at the 4K boundary
    app_req(0, 64'h0000_0000_7000_0FFC, 1, 4'h0);          // zero-length read on the last DW of a page
    app_req(1, 64'h0000_0000_7000_0FFC, 1, 4'h0);          // zero-length write
    app_req(0, 64'h0000_0000_7000_0E00, 128);
    settle(200);
  endtask
endclass : pcie_adv_bar_len_dir

// =============================================================================
// 5. Completion status from the host (CA / CRS / UR), RW1C error status bits
// =============================================================================
class pcie_adv_cpl_status_dir extends pcie_adv_rc_seq;
  `uvm_object_utils(pcie_adv_cpl_status_dir)
  function new(string name = "pcie_adv_cpl_status_dir"); super.new(name); endfunction

  // Status register bits (reg 1, upper half): [29] Received Master Abort, [28] Received Target Abort
  task chk_sts(bit exp_rma, bit exp_rta, string when);
    bit [31:0] v;
    bit [2:0]  s;
    cfg_rd(10'd1, v, s);
    if (v[29] !== exp_rma || v[28] !== exp_rta)
      `uvm_error("ADV_RW1C", $sformatf("%s: Status RMA/RTA = %b/%b expected %b/%b (reg=%08h)",
                                       when, v[29], v[28], exp_rma, exp_rta, v))
    if (v[15:0] != 16'h0006)
      `uvm_error("ADV_RW1C", $sformatf("%s: Command register changed to %04h", when, v[15:0]))
  endtask

  // Device Status (reg 18, upper half): [19] UR Detected, [18] Fatal Error Detected
  task chk_devsts(bit exp_ur, bit exp_fatal, string when);
    bit [31:0] v;
    bit [2:0]  s;
    cfg_rd(10'd18, v, s);
    if (v[19] !== exp_ur || v[18] !== exp_fatal)
      `uvm_error("ADV_RW1C", $sformatf("%s: DevStatus UR/Fatal = %b/%b expected %b/%b (reg=%08h)",
                                       when, v[19], v[18], exp_ur, exp_fatal, v))
  endtask

  task one_read(output pcie_tlp_item t, input bit [63:0] addr, input int unsigned len);
    app_req(0, addr, len);
    get_dut_req(t);
  endtask

  task body();
    pcie_tlp_item t;
    bit [2:0]     s;
    bit [31:0]    d[$];

    chk_sts(0, 0, "after enumeration");
    chk_devsts(0, 0, "after enumeration");

    // ---- Completer Abort, no data ----
    one_read(t, 64'h0000_0000_C000_0000, 4);
    if (t == null) return;
    send(mk_cpl(t, PCIE_CPL_CA, 0, 16, 0));
    settle(50);
    chk_sts(0, 1, "after CA completion");

    // ---- UR completion with TD=1 (was G-01: digest left in the RX buffer) ----
    one_read(t, 64'h0000_0000_C000_0100, 4);
    if (t == null) return;
    send(mk_cpl(t, PCIE_CPL_UR, 0, 16, 0, 1));
    // the RX stream must still be in sync: a normal read right behind it
    one_read(t, 64'h0000_0000_C000_0200, 8);
    if (t == null) return;
    complete_rd(t, 0, 1);
    settle(50);
    chk_sts(1, 1, "after UR completion");

    // ---- Configuration Request Retry Status on a memory read (passed through) ----
    one_read(t, 64'h0000_0000_C000_0300, 2);
    if (t == null) return;
    send(mk_cpl(t, PCIE_CPL_CRS, 0, 8, 0, 1));
    settle(50);

    // ---- first half successful, then CA: the request ends, the tag is released ----
    one_read(t, 64'h0000_0000_C000_0400, 32);
    if (t == null) return;
    complete_rd(t, 16, 0, 1);                        // 16 of 32 DW
    send(mk_cpl(t, PCIE_CPL_CA, 0, 64, 7'h40));
    settle(50);
    // the rest of the data arrives late: unexpected completion now
    send(mk_cpl(t, PCIE_CPL_SC, 16, 64, 7'h40, 0, t.addr + 64));
    settle(50);

    // ---- CplD carrying a non-successful status (illegal, G-10: forwarded) ----
    one_read(t, 64'h0000_0000_C000_0500, 4);
    if (t == null) return;
    send(mk_cpl(t, PCIE_CPL_CA, 4, 16, 0, 0, t.addr));
    settle(50);

    // ---- RW1C behaviour of Status[13:12] ----
    cfg_wr(10'd1, 32'h0000_0006, s);                 // writing 0 keeps both bits
    chk_sts(1, 1, "after writing 0 to the RW1C bits");
    cfg_wr(10'd1, 32'h1000_0000, s, 4'b1000);        // clear RTA only (byte 3)
    chk_sts(1, 0, "after clearing RTA");
    cfg_wr(10'd1, 32'h2000_0000, s, 4'b0111);        // byte 3 not enabled: nothing cleared
    cfg_wr(10'd1, 32'h0000_0006, s, 4'b0011);        //   (restore Command written by the line above)
    chk_sts(1, 0, "after a write with BE[3] = 0");
    cfg_wr(10'd1, 32'h3000_0006, s);
    chk_sts(0, 0, "after clearing RMA");

    // ---- Device Status: UR Detected / Fatal Error Detected ----
    mem_rd(bar(0) - 16, 1, d, s);                    // BAR miss -> UR
    if (s != PCIE_CPL_UR) `uvm_error("ADV_RW1C", "MRd outside BAR0 not answered with UR")
    chk_devsts(1, 0, "after an unsupported request");
    t = mk0(TLP_MRD, "bad_type");
    t.err = ERR_BAD_TYPE; t.payload.delete();
    send(t);
    clocks(50);
    chk_devsts(1, 1, "after a malformed TLP");
    cfg_wr(10'd18, 32'h0008_0000, s, 4'b0100);       // clear UR Detected only
    chk_devsts(0, 1, "after clearing UR Detected");
    cfg_wr(10'd18, 32'h0004_0000, s, 4'b0100);
    chk_devsts(0, 0, "after clearing Fatal Error Detected");
    // Device Control must not have been touched by the byte-2 writes
    begin
      bit [31:0] v;
      cfg_rd(10'd18, v, s);
      if (v[14:12] != 3'b010) `uvm_error("ADV_RW1C", $sformatf("Device Control corrupted: %04h", v[15:0]))
    end
    // traffic still fine afterwards
    one_read(t, 64'h0000_0000_C000_0600, 16);
    if (t == null) return;
    complete_rd(t);
    settle(200);
  endtask
endclass : pcie_adv_cpl_status_dir

// =============================================================================
// 6. Coverage closure sweep
// =============================================================================
class pcie_adv_cov_dir extends pcie_adv_rc_seq;
  `uvm_object_utils(pcie_adv_cov_dir)
  function new(string name = "pcie_adv_cov_dir"); super.new(name); endfunction

  task body();
    bit [31:0]    v;
    bit [2:0]     s;
    pcie_tlp_item t;
    bit [9:0]     regs[$] = '{0, 1, 2, 3, 4, 5, 9, 11, 13, 15, 16, 17, 18, 19, 20, 21, 63, 64, 256, 1023};

    // ---- configuration space: every register x read/write x byte enables ----
    foreach (regs[i]) begin
      cfg_rd(regs[i], v, s);
      // writes that do not disturb the enumeration (same value back, RW1C bits written as 0)
      if (regs[i] == 1)       v = v & 32'h0000_FFFF;
      else if (regs[i] == 18) v = v & 32'h0000_FFFF;
      for (int b = 0; b < 4; b++) cfg_wr(regs[i], v, s, 4'(1 << b));
      cfg_wr(regs[i], v, s, 4'hF);
      cfg_wr(regs[i], v, s, 4'b0110);
      cfg_rd(regs[i], v, s);
    end
    // function != 0: UR, no side effect
    cfg_rd(10'd0, v, s, 3'd3);
    if (s != PCIE_CPL_UR) `uvm_error("ADV_COV", "CfgRd0 to function 3 not UR")
    cfg_wr(10'd15, 32'h0000_00EE, s, 4'hF, 3'd5);
    if (s != PCIE_CPL_UR) `uvm_error("ADV_COV", "CfgWr0 to function 5 not UR")
    cfg_rd(10'd15, v, s);
    if (v[7:0] == 8'hEE) `uvm_error("ADV_COV", "CfgWr0 to function 5 modified the Interrupt Line register")
    // Bus Number change: later completions must use the new Completer ID (scoreboard)
    t = mk0(TLP_CFGWR0, "cfg_newbus");
    t.bus = 8'h2A; t.dev = 5'd3; t.cfg_reg = 10'd15; t.first_be = 4'h1; t.last_be = 0; t.len = 1;
    t.payload = new[1]; t.payload[0] = 32'h0000_0042;
    send(t);
    begin
      pcie_tlp_item c;
      p_sequencer.wait_cpl(t.tag, c);
    end
    cfg_rd(10'd15, v, s);
    cfg_wr(10'd15, 32'h0, s);                        // back to the bus/dev of env_cfg (mk() uses ep_bus/ep_dev)
    cfg_rd(10'd0, v, s);
    // MPS programming: below / equal / above the supported value
    for (int m = 0; m < 3; m++) begin
      cfg_rd(10'd18, v, s);
      v[31:16] = 0; v[7:5] = 3'(m);
      cfg_wr(10'd18, v, s);
      rd_nowait(bar(0), 100);                        // completion split follows the effective MPS
      settle(20);
    end
    cfg_rd(10'd18, v, s);
    v[31:16] = 0; v[7:5] = ecfg.mps_program;
    cfg_wr(10'd18, v, s);
    // malformed configuration requests: Length != 1, TC != 0
    t = mk0(TLP_CFGRD0, "cfg_len2"); t.cfg_reg = 0; t.first_be = 4'hF; t.last_be = 0; t.len = 2; t.payload.delete();
    send(t);
    t = mk0(TLP_CFGWR0, "cfg_tc1");  t.cfg_reg = 15; t.first_be = 4'hF; t.last_be = 0; t.len = 1; t.tc = 3'd1;
    t.payload = new[1]; t.payload[0] = 32'hFFFF_FFFF;
    send(t);
    clocks(40);
    cfg_rd(10'd15, v, s);
    if (v[7:0] == 8'hFF) `uvm_error("ADV_COV", "malformed CfgWr0 (TC=1) changed a register")

    // ---- memory requests: every First BE on 1 DW, TC / Attr copied to the completion ----
    for (int fbe = 0; fbe < 16; fbe++) begin
      wr_nowait(bar(32'h100 + fbe * 4), 1, fbe[0], 4'(fbe));
      rd_nowait(bar(32'h100 + fbe * 4), 1, fbe[1], 4'(fbe));
    end
    for (int k = 0; k < 8; k++) begin
      t = mk0(TLP_MRD, "mrd_tc_attr");
      t.addr = bar(32'h200 + k * 8); t.len = 2; t.first_be = 4'hF; t.last_be = 4'hF;
      t.tc = 3'(k); t.attr = 3'(7 - k); t.td = k[0];
      t.payload.delete();
      send(t);
      t = mk0(TLP_MWR, "mwr_tc_attr");
      t.addr = bar(32'h200 + k * 8); t.len = 2; t.first_be = 4'hF; t.last_be = 4'hF;
      t.tc = 3'(k); t.attr = 3'(k); t.ep = (k == 5);            // EP=1: discarded, Poisoned TLP Received (G-03)
      t.payload = new[2]; t.payload[0] = $urandom(); t.payload[1] = $urandom();
      send(t);
    end
    // length corners around MPS (64 DW programmed, 32 DW = RCB multiple)
    begin
      int unsigned lens[$] = '{2, 3, 31, 32, 33, 63, 64};
      foreach (lens[i]) begin
        wr_nowait(bar(32'h400), lens[i], i[0]);
        rd_nowait(bar(32'h400 + 4), lens[i], !i[0], 4'hE, 4'h7);
        rd_nowait(bar(32'hFFC - lens[i] * 4 + 4), lens[i]);
      end
      wr_nowait(bar(32'h400), ecfg.mps_dw() + 1);                 // one DW above MPS: malformed
      rd_nowait(bar(0), 65);
      rd_nowait(bar(4), 1023);
    end
    // messages: with / without data, different routing, back-to-back
    for (int r = 0; r < 6; r++) begin
      t = mk0(r[0] ? TLP_MSGD : TLP_MSG, "msg");
      t.msg_route = 3'(r); t.msg_code = r[0] ? 8'h50 : 8'h7F; t.td = (r == 4);
      if (r[0]) begin t.len = 1; t.payload = new[1]; end
      else      t.payload.delete();
      send(t);
    end
    // unsupported NP kinds with TD
    t = mk0(TLP_IOWR, "iowr"); t.addr = 64'h3F8; t.len = 1; t.first_be = 4'h1; t.last_be = 0; t.td = 1;
    t.payload = new[1];
    send(t);
    t = mk0(TLP_CFGWR1, "cfgwr1"); t.len = 1; t.first_be = 4'hF; t.last_be = 0; t.payload = new[1];
    send(t);
    settle(100);

    // ---- application side ----
    start_host();
    for (int fbe = 0; fbe < 16; fbe++) begin
      app_req(1, 64'h0000_0000_A000_0000 + fbe * 4, 1, 4'(fbe));
      app_req(0, 64'h0000_0000_A000_0000 + fbe * 4, 1, 4'(fbe));
    end
    begin
      bit [3:0] f_ok[4] = '{4'hF, 4'hE, 4'hC, 4'h8};
      bit [3:0] l_ok[4] = '{4'hF, 4'h7, 4'h3, 4'h1};
      for (int k = 0; k < 16; k++) begin
        app_req(k[0], {k[1] ? 32'h5 : 32'h0, 32'hA000_1000} + k * 256, (k < 8) ? 2 + k * 4 : 64, f_ok[k % 4], l_ok[(k / 4) % 4]);
        app_req(0, 64'h0000_0000_A000_2000 + k * 128, 33 + k * 6, f_ok[(k / 4) % 4], l_ok[k % 4]);
      end
    end
    settle(300);
  endtask
endclass : pcie_adv_cov_dir

// =============================================================================
// 7. Link down / up in the middle of traffic, full recovery afterwards
// =============================================================================
class pcie_adv_link_flap_dir extends pcie_adv_rc_seq;
  `uvm_object_utils(pcie_adv_link_flap_dir)
  function new(string name = "pcie_adv_link_flap_dir"); super.new(name); endfunction

  int unsigned down_cycles = 700;      // longer than the slowest target read pipeline (see G-14)

  task body();
    pcie_tlp_item old_reqs[$];
    pcie_tlp_item t;

    // ---- sanity traffic ----
    wr_nowait(bar(0), 16);
    rd_nowait(bar(0), 16);
    settle(50);

    for (int round = 0; round < 4; round++) begin
      // some application reads stay outstanding (nobody answers them)
      old_reqs.delete();
      for (int i = 0; i < 6 + round; i++) begin
        app_req(0, 64'h0000_0000_D000_0000 + i * 64, 4);
        get_dut_req(t);
        if (t == null) return;
        old_reqs.push_back(t);
      end
      // RC traffic in flight when the link goes down
      fork
        bg_rc_traffic();
      join_none
      clocks($urandom_range(40, 400));
      link_bounce(down_cycles);
      stop_bg();
      settle(100, 50000);
      vsqr.sb.check_phase(null);                    // nothing may be left over from before the bounce
      // a completion for a read issued before the link went down is unexpected now
      send(mk_cpl(old_reqs[0], PCIE_CPL_SC, 4, 16, 0, 0, old_reqs[0].addr));
      settle(50, 20000);
      // tags restart from 0 and are all usable again
      app_req(0, 64'h0000_0000_D100_0000, 2);
      get_dut_req(t);
      if (t == null) return;
      if (t.tag != 0) `uvm_error("ADV_LINK", $sformatf("first read after link-up uses tag %0d, expected 0", t.tag))
      complete_rd(t);
      for (int i = 0; i < 32; i++) app_req(0, 64'h0000_0000_D200_0000 + i * 64, 1);
      for (int i = 0; i < 32; i++) begin
        get_dut_req(t);
        if (t == null) return;
        complete_rd(t);
      end
      // application writes work again
      app_req(1, 64'h0000_0000_D300_0000, 32);
      get_dut_req(t);
      settle(100, 50000);
    end

    // ---- full random traffic after the last recovery ----
    drain_req_mbx();
    start_host();
    begin
      pcie_rc_mem_rand_seq rs = pcie_rc_mem_rand_seq::type_id::create("rc_after");
      pcie_app_rand_seq    as = pcie_app_rand_seq::type_id::create("app_after");
      rs.num_txn    = 60;
      as.num_txn    = 60;
      as.max_wr_len = ecfg.mps_dw();
      fork
        rs.start(p_sequencer, this);
        as.start(vsqr.req_seqr);
      join
    end
    settle(200);
  endtask
endclass : pcie_adv_link_flap_dir

// Same scenario, but the link may drop in the middle of a DUT TX TLP (CC-49)
class pcie_adv_link_raw_dir extends pcie_adv_link_flap_dir;
  `uvm_object_utils(pcie_adv_link_raw_dir)
  function new(string name = "pcie_adv_link_raw_dir");
    super.new(name);
    tx_clean = 0;
  endfunction
endclass : pcie_adv_link_raw_dir

// =============================================================================
// 8. Link down in the middle of an application MWr payload
//    The application is not told that its request was flushed: it finishes the
//    burst after link-up. The requester must not pair that tail with the next
//    MWr header.
// =============================================================================
class pcie_adv_link_mwr_dir extends pcie_adv_rc_seq;
  `uvm_object_utils(pcie_adv_link_mwr_dir)
  function new(string name = "pcie_adv_link_mwr_dir"); super.new(name); endfunction

  task big_write();
    app_req(1, 64'h0000_0000_E000_0000, 64);
    app_thread_done = 1;
  endtask

  task body();
    int unsigned   beats = 0;
    bit [31:0]     pat[];
    pcie_mem_model hm = ecfg.link_cfg.host_mem;
    int unsigned   n_bad = 0;

    start_host();
    app_req(1, 64'h0000_0000_E100_0000, 8);
    settle(50);

    fork
      big_write();
    join_none
    while (beats < 10) begin
      @(rvif.mon_cb);
      if (rvif.mon_cb.wd_valid === 1'b1 && rvif.mon_cb.wd_ready === 1'b1) beats++;
    end
    link_bounce(40);
    while (!app_thread_done) clocks(1);     // the application completes its burst after link-up
    clocks(100);
    sb.flush_link_down();                   // the flushed MWr is not expected on the link any more

    // ---- three clean writes after recovery ----
    for (int k = 0; k < 3; k++) begin
      pat = new[8];
      foreach (pat[i]) pat[i] = {8'hC1, 8'(k), 16'(i)};
      app_wr_data(64'h0000_0000_E200_0000 + k * 256, pat);
    end
    settle(200, 30000);
    for (int k = 0; k < 3; k++)
      for (int i = 0; i < 8; i++) begin
        bit [31:0] got = hm.read(64'h0000_0000_E200_0000 + k * 256 + i * 4);
        if (got != {8'hC1, 8'(k), 16'(i)}) begin
          n_bad++;
          if (n_bad <= 4)
            `uvm_error("ADV_LINK_MWR", $sformatf("host memory after recovery: write %0d DW%0d = %08h expected %08h",
                                                 k, i, got, {8'hC1, 8'(k), 16'(i)}))
        end
      end
    if (n_bad != 0)
      `uvm_error("ADV_LINK_MWR", $sformatf("%0d of 24 DW written after the link recovery are wrong: MWr headers are paired with stale payload", n_bad))
  endtask
endclass : pcie_adv_link_mwr_dir

// =============================================================================
// 9. Very short link down while the completer is reading the target (G-14)
// =============================================================================
class pcie_adv_link_fast_dir extends pcie_adv_rc_seq;
  `uvm_object_utils(pcie_adv_link_fast_dir)
  function new(string name = "pcie_adv_link_fast_dir"); super.new(name); endfunction

  task body();
    int unsigned rds = 0;
    bit [31:0]   d[$];
    bit [2:0]    sts;

    wr_nowait(bar(0), 8);
    settle(50);
    rd_nowait(bar(0), 32);
    while (rds < 6) begin
      @(tvif.mon_cb);
      if (tvif.mon_cb.rd_valid === 1'b1 && tvif.mon_cb.rd_ready === 1'b1) rds++;
    end
    link_bounce(2);
    // a new read right after link-up: its data must not contain late read data
    // of the read that was aborted by the link down
    rd_nowait(bar(32'h800), 8);
    settle(300, 20000);
    rd_nowait(bar(32'h900), 4);
    settle(200, 20000);
  endtask
endclass : pcie_adv_link_fast_dir

// =============================================================================
// 10. One 1024-DW application read with a very slow application (G-09)
//     The DUT advertises infinite completion credits, so rx_ready must not drop.
// =============================================================================
class pcie_adv_slow_app_dir extends pcie_adv_rc_seq;
  `uvm_object_utils(pcie_adv_slow_app_dir)
  function new(string name = "pcie_adv_slow_app_dir"); super.new(name); endfunction

  task body();
    start_host();
    app_req(0, 64'h0000_0006_0000_0000, 1024);
    settle(300, 400000);
  endtask
endclass : pcie_adv_slow_app_dir

// =============================================================================
// 11. Completion Timeout corner cases (G-02), directed host
//     1. 32 dropped reads: the 33rd waits for a tag; tags come back only after
//        the quarantine; then 32 reads are accepted and completed again
//     2. partial answer -> timeout; the missing completion sent afterwards (in
//        the quarantine) is an Unexpected Completion, not delivered
//     3. the final completion is Malformed (CplD above MPS): the timer that the
//        ingress snoop had stopped resumes and the read still times out
//     4. 4 KB read: first completion has Byte Count field 0 (= 4096), the last
//        of 16 completions is lost -> timeout (snoop and parser decode alike)
//     5. tx_ready held low while the MRd is selected: the timer starts only when
//        the MRd is transmitted (scoreboard: not earlier than L after the EOP)
//     6. link down with tags in quarantine and tags still waiting (L = 4096 us):
//        all 32 tags usable at once afterwards, the flushed reads never time out
//     7. application stalls (cpl_ready = 0): (a) a final completion waiting in
//        the RX buffer stops the timer (ingress snoop / ARRIVED); (b) a tag whose
//        non-final completion is being delivered does not time out until the
//        delivery ends (cpl_hold), then it does
//     8. late completion still in the RX buffer when the quarantine ends: the tag
//        is not reused until the parser has dropped it (DRAIN)
//     9. final completion without SOP: seen by the ingress snoop, dropped by the
//        parser as Malformed: the tag must still time out
//    10. malformed non-final completion followed by the valid final one, both
//        queued behind a stalled delivery past the deadline: no timeout
//    11. final completion without SOP, then a long completion of another read,
//        then the valid final completion, all queued past the deadline: the
//        tag waits for the last final completion seen, no timeout
// =============================================================================
class pcie_adv_cto_dir extends pcie_adv_rc_seq;
  `uvm_object_utils(pcie_adv_cto_dir)
  int unsigned l;              // current timeout limit, cycles
  bit          rd_done;
  function new(string name = "pcie_adv_cto_dir"); super.new(name); endfunction

  task set_devctl2(bit [4:0] v);
    bit [2:0]  sts;
    bit [31:0] d;
    cfg_wr(10'd26, {27'h0, v}, sts);
    cfg_rd(10'd26, d, sts);
    if (d[4:0] != v) `uvm_error("ADV_CTO", $sformatf("DevCtl2 readback %02h, wrote %02h", d[4:0], v))
    case (v[3:0])
      4'b0001: l = 64 * ecfg.cto_tick_cycles;
      4'b0010: l = 4096 * ecfg.cto_tick_cycles;
      default: l = 16384 * ecfg.cto_tick_cycles;
    endcase
  endtask

  task app_reads(int unsigned n, bit [63:0] base, int unsigned len);
    rd_done = 0;
    for (int unsigned i = 0; i < n; i++) app_req(0, base + 64'(i) * 64'h1000, len);
    rd_done = 1;
  endtask

  task wait_cto(int unsigned target, int unsigned max_cycles, string what);
    for (int unsigned n = 0; n < max_cycles; n++) begin
      if (sb.n_cto >= target) return;
      clocks(1);
    end
    `uvm_error("ADV_CTO", $sformatf("%s: %0d of %0d timeouts within %0d cycles", what, sb.n_cto, target, max_cycles))
  endtask

  task quarantine_over();
    clocks(l + l / 4 + 600);
  endtask

  task wait_since(time t0, int unsigned cycles);
    while (($time - t0) < time'(cycles) * time'(ecfg.clk_ns)) clocks(1);
  endtask

  task body();
    pcie_tlp_item t, r2, tx, q[$];
    int unsigned  n0, rdy, m;
    time          tc;

    // ---------------- 1. 32 dropped reads, recovery ----------------
    set_devctl2(5'b00001);                                   // L = 64 us = 256 cycles
    n0 = sb.n_cto;
    fork app_reads(33, 64'h0000_0002_0000_0000, 1); join_none
    for (int i = 0; i < 32; i++) begin
      get_dut_req(t);
      if (t == null) return;                                 // not answered
    end
    // the first tag cannot come back earlier than ~2L after its MRd
    expect_req_stall(200, "32 tags outstanding / quarantined");
    get_dut_req(t);                                          // 33rd: reused tag (scoreboard checks when)
    if (t == null) return;
    complete_rd(t);
    wait_cto(n0 + 32, 8 * l, "32 dropped reads");
    while (!rd_done) clocks(1);
    settle(100);
    quarantine_over();
    fork app_reads(32, 64'h0000_0002_1000_0000, 2); join_none
    for (int i = 0; i < 32; i++) begin
      get_dut_req(t);
      if (t == null) return;
      complete_rd(t);
    end
    while (!rd_done) clocks(1);
    settle(100);

    // ---------------- 2. partial answer, then a late completion ----------------
    n0 = sb.n_cto;
    fork app_reads(1, 64'h0000_0002_2000_0000, 64); join_none
    get_dut_req(t);
    if (t == null) return;
    complete_rd(t, 16, 0, 2);                                // 2 of 4 completions of 64 B
    wait_cto(n0 + 1, 4 * l, "partial read");
    clocks(l / 4);                                           // inside the quarantine
    $cast(r2, t.clone());
    r2.addr = t.addr + 128;                                  // the 3rd completion
    r2.len  = 32;
    complete_rd(r2, 16, 0, 1);
    settle(100);
    if (sb.n_late_cpl == 0) `uvm_error("ADV_CTO", "late completion was not seen as unexpected")
    quarantine_over();

    // ---------------- 3. Malformed final completion ----------------
    n0 = sb.n_cto;
    fork app_reads(1, 64'h0000_0002_3000_0000, 128); join_none
    get_dut_req(t);
    if (t == null) return;
    send(mk_cpl(t, PCIE_CPL_SC, 128, 512, {t.addr[6:2], 2'b00}, 0, t.addr));   // 512 B > MPS
    wait_cto(n0 + 1, 4 * l, "malformed final completion");
    settle(100);
    quarantine_over();

    // ---------------- 4. 4 KB read, last completion lost ----------------
    set_devctl2(5'b00010);                                   // L = 4096 us: room for 15 CplD
    n0 = sb.n_cto;
    fork app_reads(1, 64'h0000_0002_4000_0000, 1024); join_none
    get_dut_req(t);
    if (t == null) return;
    complete_rd(t, 0, 0, 15);                                // 15 of 16 completions of 256 B
    wait_cto(n0 + 1, 3 * l, "4 KB read, last completion lost");
    settle(100);
    quarantine_over();

    // ---------------- 5. MRd held in TX: timer starts at transmission ----------------
    set_devctl2(5'b00001);
    n0 = sb.n_cto;
    drv.hold_tx(1);
    clocks(20);
    fork app_reads(1, 64'h0000_0002_5000_0000, 1); join_none
    clocks(3 * l);                                           // selected but not transmitted
    if (sb.n_cto != n0) `uvm_error("ADV_CTO", "timeout before the MRd was transmitted")
    drv.hold_tx(0);
    get_dut_req(t);                                          // not answered
    if (t == null) return;
    wait_cto(n0 + 1, 4 * l, "held MRd");
    settle(100);
    quarantine_over();

    // ---------------- 6. link down with quarantined and waiting tags ----------------
    set_devctl2(5'b00010);                                   // L = 4096 us: nothing expires by itself
    n0 = sb.n_cto;
    fork app_reads(2, 64'h0000_0002_6000_0000, 1); join_none
    for (int i = 0; i < 2; i++) begin
      get_dut_req(t);
      if (t == null) return;
    end
    while (!rd_done) clocks(1);
    wait_cto(n0 + 2, 2 * l, "reads before link down");      // these two tags are quarantined now
    fork app_reads(2, 64'h0000_0002_6100_0000, 1); join_none
    for (int i = 0; i < 2; i++) begin                        // transmitted, timer running
      get_dut_req(t);
      if (t == null) return;
    end
    while (!rd_done) clocks(1);
    link_bounce(40);
    fork app_reads(32, 64'h0000_0002_7000_0000, 1); join_none
    q.delete();
    for (int i = 0; i < 32; i++) begin                       // every tag is free again at once
      get_dut_req(t, 300);
      if (t == null) return;
      q.push_back(t);
    end
    // tags 0 and 1 were quarantined before the link down (lowest free tag first)
    if (q[0].tag != 0 || q[1].tag != 1)
      `uvm_error("ADV_CTO", $sformatf("first tags after link down %0d, %0d: quarantine survived the link down",
                                      q[0].tag, q[1].tag))
    foreach (q[i]) complete_rd(q[i]);
    while (!rd_done) clocks(1);
    settle(200);
    clocks(l + l / 2);                                       // flushed reads must never time out
    if (sb.n_cto != n0 + 2) `uvm_error("ADV_CTO", "timeout reported for a read flushed by link down")

    // ---------------- 7a. final completion waiting in the RX buffer ----------------
    set_devctl2(5'b00001);
    rdy = ecfg.req_cfg.cpl_ready_pct;
    n0  = sb.n_cto;
    fork app_reads(2, 64'h0000_0002_8000_0000, 16); join_none
    get_dut_req(t);
    if (t == null) return;
    get_dut_req(r2);
    if (r2 == null) return;
    while (!rd_done) clocks(1);
    ecfg.req_cfg.cpl_ready_pct = 0;                          // application stops taking completions
    clocks(4);
    complete_rd(t);                                          // being delivered, stalled (cpl_hold)
    complete_rd(r2);                                         // waits behind it in the RX buffer
    clocks(3 * l);
    if (sb.n_cto != n0)
      `uvm_error("ADV_CTO", "timeout although the final completion was already in the RX buffer")
    ecfg.req_cfg.cpl_ready_pct = rdy;
    settle(100);

    // ---------------- 7b. timeout due while a non-final completion is delivered ----------------
    n0 = sb.n_cto;
    fork app_reads(1, 64'h0000_0002_9000_0000, 64); join_none
    get_dut_req(t);
    if (t == null) return;
    while (!rd_done) clocks(1);
    ecfg.req_cfg.cpl_ready_pct = 0;
    clocks(4);
    complete_rd(t, 16, 0, 2);                                // 2 of 4; the 1st stalls at the application
    clocks(3 * l);
    if (sb.n_cto != n0)
      `uvm_error("ADV_CTO", "timeout while a completion of the same tag was being delivered")
    ecfg.req_cfg.cpl_ready_pct = rdy;                        // delivery ends -> timeout now
    wait_cto(n0 + 1, 2 * l, "after the stalled delivery");
    settle(100);
    quarantine_over();

    // ---------------- 8. late completion in the RX buffer at the end of the quarantine ----------------
    n0 = sb.n_cto;
    fork app_reads(1, 64'h0000_0002_A000_0000, 1); join_none
    get_dut_req(tx);                                         // X: lowest free tag, not answered
    if (tx == null) return;
    while (!rd_done) clocks(1);
    wait_cto(n0 + 1, 2 * l, "drain: dropped read");
    tc = $time;                                              // X quarantined from here, for > L
    fork app_reads(1, 64'h0000_0002_A100_0000, 16); join_none
    get_dut_req(t);                                          // Y
    if (t == null) return;
    while (!rd_done) clocks(1);
    ecfg.req_cfg.cpl_ready_pct = 0;
    clocks(4);
    complete_rd(t);                                          // parser stalls on Y's completion
    wait_since(tc, l - 40);
    complete_rd(tx);                                         // late completion for X, queued behind Y
    wait_since(tc, l + l / 4 + 120);                         // quarantine of X has ended
    fork app_reads(1, 64'h0000_0002_A200_0000, 1); join_none
    get_dut_req(r2);                                         // Z
    if (r2 == null) return;
    if (r2.tag == tx.tag)
      `uvm_error("ADV_CTO", $sformatf("tag %0d reused while its late completion was still in the RX buffer",
                                      tx.tag))
    ecfg.req_cfg.cpl_ready_pct = rdy;
    while (!rd_done) clocks(1);
    complete_rd(r2);
    settle(100);
    quarantine_over();

    // ---------------- 9. final completion without SOP ----------------
    n0 = sb.n_cto;
    fork app_reads(1, 64'h0000_0002_B000_0000, 1); join_none
    get_dut_req(t);
    if (t == null) return;
    while (!rd_done) clocks(1);
    sb.rx_force_malformed++;                                 // the link monitor cannot see the missing SOP
    drv.no_sop_next = 1;
    complete_rd(t);
    wait_cto(n0 + 1, 4 * l, "final completion dropped (no SOP)");
    settle(100);
    quarantine_over();
    // ---------------- 10. malformed non-final completion, valid final one queued ----------------
    n0  = sb.n_cto;
    m   = ecfg.mps_dw();
    fork app_reads(1, 64'h0000_0002_C000_0000, 16); join_none
    get_dut_req(r2);                                         // Y: blocks the parser
    if (r2 == null) return;
    while (!rd_done) clocks(1);
    fork app_reads(1, 64'h0000_0002_C100_0000, 3 * m); join_none
    get_dut_req(t);                                          // X
    if (t == null) return;
    while (!rd_done) clocks(1);
    ecfg.req_cfg.cpl_ready_pct = 0;
    clocks(4);
    complete_rd(r2);
    // C1: 2*MPS of data (Malformed, not final), C2: the final MPS
    send(mk_cpl(t, PCIE_CPL_SC, 2 * m, 12 * m, {t.addr[6:2], 2'b00}, 0, t.addr));
    send(mk_cpl(t, PCIE_CPL_SC, m, 4 * m, 7'(t.addr + 8 * m), 0, t.addr + 8 * m));
    clocks(3 * l);
    ecfg.req_cfg.cpl_ready_pct = rdy;
    settle(200);
    if (sb.n_cto != n0)
      `uvm_error("ADV_CTO", "timeout after a malformed non-final completion although the final one was queued")

    // ---------------- 11. no-SOP final, long completion of another read, valid final ----------------
    n0 = sb.n_cto;
    fork app_reads(1, 64'h0000_0002_D000_0000, 16); join_none
    get_dut_req(r2);                                         // Y: blocks the parser
    if (r2 == null) return;
    while (!rd_done) clocks(1);
    fork app_reads(1, 64'h0000_0002_D100_0000, 4 * m); join_none
    get_dut_req(tx);                                         // V: long read
    if (tx == null) return;
    while (!rd_done) clocks(1);
    fork app_reads(1, 64'h0000_0002_D200_0000, 1); join_none
    get_dut_req(t);                                          // W
    if (t == null) return;
    while (!rd_done) clocks(1);
    ecfg.req_cfg.cpl_ready_pct = 0;
    clocks(4);
    complete_rd(r2);
    clocks(4);                                               // Y has passed the link monitor
    sb.rx_force_malformed++;
    drv.no_sop_next = 1;
    complete_rd(t);                                          // F1 for W: no SOP
    complete_rd(tx);                                         // V: 4 completions of MPS
    complete_rd(t);                                          // F2 for W: valid
    clocks(3 * l);
    ecfg.req_cfg.cpl_ready_pct = rdy;
    settle(200);
    if (sb.n_cto != n0)
      `uvm_error("ADV_CTO", "timeout although a valid final completion was queued behind a dropped one")
    `uvm_info("ADV_CTO", $sformatf("completion timeouts: %0d, late completions: %0d, tag reuses checked: %0d",
                                   sb.n_cto, sb.n_late_cpl, sb.n_tag_reuse), UVM_LOW)
  endtask
endclass : pcie_adv_cto_dir
