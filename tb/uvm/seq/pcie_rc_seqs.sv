// =============================================================================
// pcie_rc_seqs.sv
// Sequences running on the link (Root Complex) sequencer
// =============================================================================

// -----------------------------------------------------------------------------
// Base: helper tasks for configuration / memory requests
// -----------------------------------------------------------------------------
class pcie_rc_base_seq extends uvm_sequence #(pcie_tlp_item);
  `uvm_object_utils(pcie_rc_base_seq)
  `uvm_declare_p_sequencer(pcie_link_sequencer)

  pcie_tl_env_cfg ecfg;
  int unsigned    td_pct = 0;     // % of memory requests carrying a TLP digest (TD=1)
  int unsigned    ep_pct = 0;     // % of MWr (RC) / CplD (host responder) sent poisoned (EP=1)

  function new(string name = "pcie_rc_base_seq");
    super.new(name);
  endfunction

  task pre_body();
    if (!uvm_config_db #(pcie_tl_env_cfg)::get(p_sequencer, "", "env_cfg", ecfg))
      `uvm_fatal("CFG", "env_cfg not found")
  endtask

  // Create a request TLP with the common RC fields filled in
  function pcie_tlp_item mk(pcie_tlp_kind_e k, string name = "rc_tlp");
    pcie_tlp_item t = pcie_tlp_item::type_id::create(name);
    if (!t.randomize() with { kind == k; err == ERR_NONE; td == 0; tc == 0; attr == 0; })
      `uvm_fatal("RAND", "pcie_tlp_item randomize failed")
    t.req_id   = ecfg.link_cfg.rc_id;
    t.tag      = p_sequencer.alloc_tag();
    t.bus      = ecfg.ep_bus;
    t.dev      = ecfg.ep_dev;
    t.func     = 3'd0;
    return t;
  endfunction

  task send(pcie_tlp_item t);
    start_item(t);
    finish_item(t);
  endtask

  // ---------------------------------------------------------------------------
  task cfg_rd(bit [9:0] regn, output bit [31:0] data, output bit [2:0] status,
              input bit [2:0] func = 3'd0);
    pcie_tlp_item t = mk(TLP_CFGRD0, "cfg_rd");
    pcie_tlp_item c;
    t.cfg_reg  = regn;
    t.first_be = 4'hF;
    t.last_be  = 4'h0;
    t.len      = 1;
    t.func     = func;
    t.payload.delete();
    send(t);
    p_sequencer.wait_cpl(t.tag, c);
    status = c.status;
    data   = (c.payload.size() > 0) ? c.payload[0] : 32'h0;
    `uvm_info("RC_SEQ", $sformatf("CfgRd  0x%03h -> %08h (sts %0d)", {regn, 2'b00}, data, status), UVM_MEDIUM)
  endtask

  task cfg_wr(bit [9:0] regn, bit [31:0] data, output bit [2:0] status,
              input bit [3:0] be = 4'hF, input bit [2:0] func = 3'd0, input bit ep = 0);
    pcie_tlp_item t = mk(TLP_CFGWR0, "cfg_wr");
    pcie_tlp_item c;
    t.cfg_reg  = regn;
    t.first_be = be;
    t.last_be  = 4'h0;
    t.len      = 1;
    t.func     = func;
    t.ep       = ep;
    t.payload  = new[1];
    t.payload[0] = data;
    send(t);
    p_sequencer.wait_cpl(t.tag, c);
    status = c.status;
    `uvm_info("RC_SEQ", $sformatf("CfgWr  0x%03h <- %08h be=%b ep=%0d (sts %0d)", {regn, 2'b00}, data, be, ep, status), UVM_MEDIUM)
  endtask

  task mem_wr(bit [63:0] addr, bit [31:0] data[], bit [3:0] fbe = 4'hF, bit [3:0] lbe = 4'hF,
              bit bubbles = 0, int ep = -1);           // ep: -1 = random by ep_pct
    pcie_tlp_item t = mk(TLP_MWR, "mem_wr");
    t.addr     = addr;
    t.len      = data.size();
    t.first_be = fbe;
    t.last_be  = (data.size() == 1) ? 4'h0 : lbe;
    t.payload  = data;
    t.bubbles  = bubbles;
    t.td       = ($urandom_range(1, 100) <= td_pct);
    t.ep       = (ep < 0) ? ($urandom_range(1, 100) <= ep_pct) : (ep != 0);
    send(t);
  endtask

  // Memory read; when wait_done is set the task returns the data of all completions
  task mem_rd(bit [63:0] addr, int unsigned len, output bit [31:0] data[$], output bit [2:0] status,
              input bit [3:0] fbe = 4'hF, input bit [3:0] lbe = 4'hF, input bit wait_done = 1);
    pcie_tlp_item t = mk(TLP_MRD, "mem_rd");
    t.addr     = addr;
    t.len      = len;
    t.first_be = fbe;
    t.last_be  = (len == 1) ? 4'h0 : lbe;
    t.payload.delete();
    t.td       = ($urandom_range(1, 100) <= td_pct);
    send(t);
    data.delete();
    status = PCIE_CPL_SC;
    if (!wait_done) return;
    forever begin
      pcie_tlp_item c;
      p_sequencer.wait_cpl(t.tag, c);
      status = c.status;
      foreach (c.payload[i]) data.push_back(c.payload[i]);
      if (c.kind == TLP_CPL || c.status != PCIE_CPL_SC ||
          (c.byte_count + c.lower_addr[1:0] <= c.len * 4)) break;
    end
  endtask

endclass : pcie_rc_base_seq

// -----------------------------------------------------------------------------
// Enumeration: identify the device, size and assign BAR0, enable it
// -----------------------------------------------------------------------------
class pcie_rc_enum_seq extends pcie_rc_base_seq;
  `uvm_object_utils(pcie_rc_enum_seq)

  bit full_dump = 0;

  function new(string name = "pcie_rc_enum_seq");
    super.new(name);
  endfunction

  task body();
    bit [31:0] v;
    bit [2:0]  sts;
    int unsigned size;

    cfg_rd(10'd0, v, sts);
    if (v != {ecfg.device_id, ecfg.vendor_id})
      `uvm_error("ENUM", $sformatf("unexpected Vendor/Device ID %08h", v))

    // BAR sizing
    cfg_wr(10'd4, 32'hFFFF_FFFF, sts);
    cfg_rd(10'd4, v, sts);
    size = ~(v & 32'hFFFF_FFF0) + 1;
    `uvm_info("ENUM", $sformatf("BAR0: 32-bit %s memory, %0d bytes", v[3] ? "prefetchable" : "non-prefetchable", size), UVM_LOW)
    if (size != ecfg.bar0_size())
      `uvm_error("ENUM", $sformatf("BAR0 size %0d expected %0d", size, ecfg.bar0_size()))

    // BAR assignment
    cfg_wr(10'd4, ecfg.bar0_addr, sts);

    // PCI Express capability: program Max_Payload_Size
    cfg_rd(10'd16, v, sts);
    if (v[7:0] != 8'h10) `uvm_error("ENUM", "PCI Express capability not found at 0x40")
    cfg_rd(10'd17, v, sts);
    `uvm_info("ENUM", $sformatf("Max_Payload_Size supported: %0d bytes", 128 << v[2:0]), UVM_LOW)
    cfg_rd(10'd18, v, sts);
    v[7:5] = ecfg.mps_program;
    cfg_wr(10'd18, v, sts);

    // Memory Space + Bus Master enable
    cfg_wr(10'd1, 32'h0000_0006, sts);

    if (full_dump) begin
      for (int r = 0; r < 24; r++) cfg_rd(10'(r), v, sts);
      // byte-enable writes and read-back
      cfg_wr(10'd15, 32'h0000_00A5, sts, 4'b0001);
      cfg_wr(10'd15, 32'hFFFF_FF00, sts, 4'b1110);
      cfg_rd(10'd15, v, sts);
      cfg_wr(10'd0,  32'hFFFF_FFFF, sts);      // read-only register
      cfg_rd(10'd0,  v, sts);
    end
    `uvm_info("ENUM", $sformatf("enumeration done: BAR0=%08h, bus %0d dev %0d", ecfg.bar0_addr,
                                ecfg.ep_bus, ecfg.ep_dev), UVM_LOW)
  endtask
endclass : pcie_rc_enum_seq

// -----------------------------------------------------------------------------
// Random MWr / MRd traffic into BAR0
// -----------------------------------------------------------------------------
class pcie_rc_mem_rand_seq extends pcie_rc_base_seq;
  `uvm_object_utils(pcie_rc_mem_rand_seq)

  int unsigned num_txn    = 100;
  int unsigned wr_pct     = 50;
  int unsigned max_rd_len = 256;
  int unsigned wait_pct   = 30;     // % of reads that block until completed

  function new(string name = "pcie_rc_mem_rand_seq");
    super.new(name);
    td_pct = 10;
  endfunction

  task body();
    int unsigned bar_dw = ecfg.bar0_size() / 4;
    for (int n = 0; n < num_txn; n++) begin
      bit          wr  = ($urandom_range(1, 100) <= wr_pct);
      int unsigned max = wr ? ecfg.mps_dw() : max_rd_len;
      int unsigned len = $urandom_range(1, 100) <= 30 ? $urandom_range(1, 4) : $urandom_range(1, max);
      int unsigned off = $urandom_range(0, bar_dw - len);
      bit [3:0]    fbe = ($urandom_range(0, 3) == 0) ? 4'($urandom_range(0, 15)) : 4'hF;
      bit [3:0]    lbe = ($urandom_range(0, 3) == 0) ? 4'($urandom_range(1, 15)) : 4'hF;
      bit [63:0]   a   = {32'h0, ecfg.bar0_addr + off * 4};
      if (len > 1) begin
        // multi-DW: contiguous byte enables only (any pattern is legal for 1 DW)
        bit [3:0] f_ok[4] = '{4'hF, 4'hE, 4'hC, 4'h8};
        bit [3:0] l_ok[4] = '{4'hF, 4'h7, 4'h3, 4'h1};
        fbe = ($urandom_range(0, 3) == 0) ? f_ok[$urandom_range(0, 3)] : 4'hF;
        lbe = ($urandom_range(0, 3) == 0) ? l_ok[$urandom_range(0, 3)] : 4'hF;
      end
      if (wr) begin
        bit [31:0] d[];
        d = new[len];
        foreach (d[i]) d[i] = $urandom();
        mem_wr(a, d, fbe, lbe, $urandom_range(0, 4) == 0);
      end else begin
        bit [31:0] rd[$];
        bit [2:0]  sts;
        mem_rd(a, len, rd, sts, fbe, lbe, $urandom_range(1, 100) <= wait_pct);
      end
    end
  endtask
endclass : pcie_rc_mem_rand_seq

// -----------------------------------------------------------------------------
// Unsupported requests: every NP must be answered with a UR completion
// -----------------------------------------------------------------------------
class pcie_rc_ur_seq extends pcie_rc_base_seq;
  `uvm_object_utils(pcie_rc_ur_seq)

  int unsigned num_txn = 40;

  function new(string name = "pcie_rc_ur_seq");
    super.new(name);
  endfunction

  task expect_ur(pcie_tlp_item t);
    pcie_tlp_item c;
    send(t);
    p_sequencer.wait_cpl(t.tag, c);
    if (c.status != PCIE_CPL_UR)
      `uvm_error("UR_SEQ", $sformatf("%s answered with status %0d", t.convert2string(), c.status))
  endtask

  task body();
    for (int n = 0; n < num_txn; n++) begin
      pcie_tlp_item t;
      case ($urandom_range(0, 8))
        0: begin                                     // MRd outside BAR0 (32-bit)
          t = mk(TLP_MRD);
          t.addr = {32'h0, ecfg.bar0_addr ^ 32'h8000_0000} + ($urandom_range(0, 255) * 4);
          t.len = $urandom_range(1, 16); t.first_be = 4'hF; t.last_be = (t.len == 1) ? 0 : 4'hF;
          t.payload.delete();
          expect_ur(t);
        end
        1: begin                                     // MRd 64-bit address
          t = mk(TLP_MRD);
          t.addr = {32'h0000_0001, ecfg.bar0_addr};
          t.len = 1; t.first_be = 4'b0110; t.last_be = 0;
          t.payload.delete();
          expect_ur(t);
        end
        2: begin                                     // MWr outside BAR0 (posted, no completion)
          bit [31:0] d[] = new[2];
          d[0] = $urandom(); d[1] = $urandom();
          mem_wr({32'h0, ecfg.bar0_addr + 32'h0010_0000}, d);
        end
        3: begin t = mk(TLP_IORD);   t.len = 1; t.first_be = 4'hF; t.last_be = 0; t.addr = 64'h1000; expect_ur(t); end
        4: begin t = mk(TLP_IOWR);   t.len = 1; t.first_be = 4'hF; t.last_be = 0; t.addr = 64'h1000; expect_ur(t); end
        5: begin t = mk(TLP_CFGRD1); t.len = 1; t.first_be = 4'hF; t.last_be = 0; expect_ur(t); end
        6: begin t = mk(TLP_MRDLK);  t.addr = {32'h0, ecfg.bar0_addr}; t.len = 1; t.first_be = 4'hF; t.last_be = 0; expect_ur(t); end
        7: begin                                     // CfgRd0 to a function that does not exist
          bit [31:0] v; bit [2:0] sts;
          cfg_rd(10'd0, v, sts, 3'd1);
          if (sts != PCIE_CPL_UR) `uvm_error("UR_SEQ", "CfgRd0 to function 1 not UR")
        end
        8: begin                                     // Messages are silently discarded
          t = mk(($urandom_range(0, 1) == 1) ? TLP_MSGD : TLP_MSG);
          t.msg_route = 3'b100; t.msg_code = 8'h7F;   // vendor defined, local
          if (t.kind == TLP_MSGD) begin
            t.len = 2; t.payload = new[2];
          end else begin
            t.payload.delete();
          end
          send(t);
        end
      endcase
    end
  endtask
endclass : pcie_rc_ur_seq

// -----------------------------------------------------------------------------
// Command.Memory_Space_Enable = 0: BAR0 is not decoded any more
// -----------------------------------------------------------------------------
class pcie_rc_mem_disable_seq extends pcie_rc_base_seq;
  `uvm_object_utils(pcie_rc_mem_disable_seq)

  function new(string name = "pcie_rc_mem_disable_seq");
    super.new(name);
  endfunction

  task body();
    bit [2:0]  sts;
    bit [31:0] d[$];
    bit [31:0] w[] = new[1];
    cfg_wr(10'd1, 32'h0000_0004, sts);                 // BME only
    mem_rd({32'h0, ecfg.bar0_addr}, 4, d, sts);
    if (sts != PCIE_CPL_UR) `uvm_error("MSE_SEQ", "MRd with Memory Space disabled was not UR")
    w[0] = 32'h1234_5678;
    mem_wr({32'h0, ecfg.bar0_addr}, w);                 // dropped (posted UR)
    cfg_wr(10'd1, 32'h0000_0006, sts);                 // re-enable
    mem_rd({32'h0, ecfg.bar0_addr}, 1, d, sts);
    if (sts != PCIE_CPL_SC) `uvm_error("MSE_SEQ", "MRd after re-enabling Memory Space failed")
  endtask
endclass : pcie_rc_mem_disable_seq

// -----------------------------------------------------------------------------
// Malformed TLPs and unexpected completions, mixed with good traffic
// -----------------------------------------------------------------------------
class pcie_rc_err_seq extends pcie_rc_base_seq;
  `uvm_object_utils(pcie_rc_err_seq)

  int unsigned num_txn = 30;

  function new(string name = "pcie_rc_err_seq");
    super.new(name);
  endfunction

  task body();
    for (int n = 0; n < num_txn; n++) begin
      pcie_tlp_item t;
      bit [31:0]    rd[$];
      bit [2:0]     sts;
      case ($urandom_range(0, 6))
        0: begin                                     // MWr larger than MPS
          bit [31:0] d[] = new[ecfg.mps_dw() + 4];
          foreach (d[i]) d[i] = $urandom();
          mem_wr({32'h0, ecfg.bar0_addr}, d);
        end
        1: begin                                     // payload shorter than Length
          t = mk(TLP_MWR); t.addr = {32'h0, ecfg.bar0_addr + 32'h100};
          t.len = 8; t.first_be = 4'hF; t.last_be = 4'hF; t.err = ERR_PAYLOAD_SHORT;
          t.payload = new[7]; send(t);
        end
        2: begin                                     // payload longer than Length
          t = mk(TLP_MWR); t.addr = {32'h0, ecfg.bar0_addr + 32'h200};
          t.len = 4; t.first_be = 4'hF; t.last_be = 4'hF; t.err = ERR_PAYLOAD_LONG;
          t.payload = new[5]; send(t);
        end
        3: begin                                     // MRd carrying data
          t = mk(TLP_MRD); t.addr = {32'h0, ecfg.bar0_addr};
          t.len = 1; t.first_be = 4'hF; t.last_be = 0; t.err = ERR_PAYLOAD_LONG;
          t.payload = new[1]; send(t);
        end
        4: begin                                     // reserved Type
          t = mk(TLP_MRD); t.err = ERR_BAD_TYPE; t.payload.delete(); send(t);
        end
        5: begin                                     // completion nobody asked for
          t = mk(TLP_CPLD);
          t.cpl_id = ecfg.link_cfg.rc_id;
          t.req_id = {ecfg.ep_bus, ecfg.ep_dev, 3'd0};
          t.tag = 8'($urandom_range(0, 31));
          t.status = PCIE_CPL_SC; t.len = 1; t.byte_count = 4; t.lower_addr = 0;
          t.payload = new[1]; send(t);
        end
        6: begin                                     // good traffic still works
          mem_rd({32'h0, ecfg.bar0_addr + 32'h40}, 4, rd, sts);
          if (sts != PCIE_CPL_SC || rd.size() != 4)
            `uvm_error("ERR_SEQ", "good MRd after malformed TLP failed")
        end
      endcase
    end
  endtask
endclass : pcie_rc_err_seq

// -----------------------------------------------------------------------------
// Host completer: services MWr / MRd issued by the DUT (runs forever)
//   * MRd completions split at the RCB, randomly delayed and interleaved
//     between tags (completions of one tag stay in address order)
//   * addresses inside [ur_base, ur_limit] are answered with UR
// -----------------------------------------------------------------------------
class pcie_rc_responder_seq extends pcie_rc_base_seq;
  `uvm_object_utils(pcie_rc_responder_seq)

  typedef struct {
    pcie_tlp_item req;
    bit [63:0]    addr;
    int unsigned  remain_dw;
    int unsigned  remain_bc;
    bit           first;
    bit           partial;      // never send the last completion (completion timeout)
  } rd_ctx_t;

  protected rd_ctx_t pending[$];
  protected event    pending_ev;

  // Completion timeout stimulus (G-02). Random per read, or directed for the
  // next N reads (drop_next etc. take precedence). Reads to the UR window are
  // always answered.
  int unsigned drop_pct    = 0;   // never answer the read
  int unsigned partial_pct = 0;   // answer all but the last completion
  int unsigned late_pct    = 0;   // answer after late_cycles (from receipt of the read)
  int unsigned late_cycles = 0;
  int unsigned drop_next, partial_next, late_next;
  int unsigned n_dropped, n_partial, n_late, late_pending;

  function new(string name = "pcie_rc_responder_seq");
    super.new(name);
  endfunction

  task body();
    fork
      collect();
      respond();
    join
  endtask

  protected task collect();
    pcie_mem_model hm = ecfg.link_cfg.host_mem;
    forever begin
      pcie_tlp_item t;
      p_sequencer.req_mbx.get(t);
      if (t.kind == TLP_MWR) begin
        for (int i = 0; i < t.len && i < t.payload.size(); i++) begin
          bit [3:0] be = (i == 0) ? t.first_be : ((i == t.len - 1) ? t.last_be : 4'hF);
          hm.write(t.addr + i * 4, t.payload[i], be);
        end
      end else if (t.kind == TLP_MRD) begin
        rd_ctx_t c;
        c.req       = t;
        c.addr      = t.addr;
        c.remain_dw = t.len;
        c.remain_bc = pcie_tl_util::calc_byte_count(t.len, t.first_be, t.last_be);
        c.first     = 1;
        c.partial   = 0;
        begin
          pcie_link_agent_cfg lc = ecfg.link_cfg;
          bit ur  = (t.addr >= lc.ur_base) && (t.addr <= lc.ur_limit);
          int fate = 0;                                    // 0 normal 1 drop 2 partial 3 late
          if (!ur) begin
            if      (drop_next    != 0) begin drop_next--;    fate = 1; end
            else if (partial_next != 0) begin partial_next--; fate = 2; end
            else if (late_next    != 0) begin late_next--;    fate = 3; end
            else begin
              int unsigned r = $urandom_range(1, 100);
              if      (r <= drop_pct)                         fate = 1;
              else if (r <= drop_pct + partial_pct)           fate = 2;
              else if (r <= drop_pct + partial_pct + late_pct) fate = 3;
            end
          end
          case (fate)
            1: begin
              n_dropped++;
              `uvm_info("HOST", $sformatf("dropping read tag %02h (no completion)", t.tag), UVM_MEDIUM)
            end
            3: begin
              n_late++;
              late_pending++;
              `uvm_info("HOST", $sformatf("read tag %02h answered %0d cycles late", t.tag, late_cycles), UVM_MEDIUM)
              fork
                automatic rd_ctx_t lcx = c;
                begin
                  repeat (late_cycles) @(posedge lc.vif.clk);
                  pending.push_back(lcx);
                  late_pending--;
                  ->pending_ev;
                end
              join_none
            end
            default: begin
              if (fate == 2) begin
                c.partial = 1;
                n_partial++;
                `uvm_info("HOST", $sformatf("read tag %02h: last completion withheld", t.tag), UVM_MEDIUM)
              end
              pending.push_back(c);
              ->pending_ev;
            end
          endcase
        end
      end
    end
  endtask

  protected task respond();
    pcie_link_agent_cfg lc = ecfg.link_cfg;
    forever begin
      int unsigned  idx;
      int unsigned  chunk;
      int unsigned  rcb_dw = lc.rcb_bytes / 4;
      pcie_tlp_item c;
      rd_ctx_t      x;
      bit           ur;

      if (pending.size() == 0) @pending_ev;
      repeat ($urandom_range(lc.cpl_delay_min, lc.cpl_delay_max)) @(posedge lc.vif.clk);
      idx = $urandom_range(0, pending.size() - 1);
      x   = pending[idx];
      ur  = (x.req.addr >= lc.ur_base) && (x.req.addr <= lc.ur_limit);

      c = pcie_tlp_item::type_id::create("host_cpl");
      if (!c.randomize() with { kind == TLP_CPLD; err == ERR_NONE; td == 0; })
        `uvm_fatal("RAND", "completion randomize failed")
      c.cpl_id     = lc.rc_id;
      c.req_id     = x.req.req_id;
      c.tag        = x.req.tag;
      c.tc         = x.req.tc;
      c.attr       = x.req.attr;
      c.bcm        = 0;
      c.byte_count = x.remain_bc;
      c.td         = ($urandom_range(1, 100) <= 10);
      c.ep         = !ur && ($urandom_range(1, 100) <= ep_pct);   // poisoned CplD
      c.lower_addr = {x.addr[6:2], x.first ? 2'(pcie_tl_util::first_be_offset(x.req.first_be)) : 2'b00};

      if (ur) begin
        c.kind   = TLP_CPL;
        c.status = PCIE_CPL_UR;
        c.len    = 1;
        c.payload.delete();
        pending.delete(idx);
      end else begin : gen_cpld
        int unsigned mps_dw  = ecfg.mps_dw();
        int unsigned to_mps  = mps_dw - ((x.addr >> 2) % mps_dw);   // never exceed MPS
        chunk = x.remain_dw;
        if ($urandom_range(1, 100) <= lc.split_pct) begin
          int unsigned to_rcb = rcb_dw - ((x.addr >> 2) % rcb_dw);
          chunk = to_rcb + rcb_dw * $urandom_range(0, 2);
        end
        if (chunk > to_mps)      chunk = to_mps;
        if (chunk > x.remain_dw) chunk = x.remain_dw;
        if (x.partial && chunk == x.remain_dw) begin   // this would be the last one: withhold
          pending.delete(idx);
          continue;
        end
        c.status  = PCIE_CPL_SC;
        c.len     = chunk;
        c.payload = new[chunk];
        foreach (c.payload[i]) c.payload[i] = lc.host_mem.read(x.addr + i * 4);
        x.remain_bc -= chunk * 4 - (x.first ? pcie_tl_util::first_be_offset(x.req.first_be) : 0);
        x.remain_dw -= chunk;
        x.addr      += chunk * 4;
        x.first      = 0;
        if (x.remain_dw == 0) pending.delete(idx);
        else                  pending[idx] = x;
      end
      `uvm_info("HOST", $sformatf("host completion: %s", c.convert2string()), UVM_HIGH)
      send(c);
    end
  endtask

endclass : pcie_rc_responder_seq

// -----------------------------------------------------------------------------
// Poisoned TLP (G-03), directed part
//   * CfgWr0 with EP=1 to a writable register: UR completion, register unchanged
//   * MWr with EP=1 to BAR0: discarded, a following read returns the old data
//   * a poisoned MWr outside BAR0 is reported as UR (UR has precedence)
// The scoreboard predicts the events and data; this sequence also checks the
// returned completion status and read-back values directly.
// -----------------------------------------------------------------------------
class pcie_rc_poison_dir_seq extends pcie_rc_base_seq;
  `uvm_object_utils(pcie_rc_poison_dir_seq)
  bit per;          // Command.Parity Error Response to program first
  function new(string name = "pcie_rc_poison_dir_seq"); super.new(name); endfunction

  task body();
    bit [31:0] v, d[], pat_a[], pat_b[];
    bit [31:0] rd[$];
    bit [2:0]  sts;
    bit [63:0] a = {32'h0, ecfg.bar0_addr + 32'h100};

    cfg_wr(10'd1, per ? 32'h0000_0046 : 32'h0000_0006, sts);   // MSE | BME [| PER]

    // ---- Interrupt Line (reg 15, byte 0 is RW) ----
    cfg_wr(10'd15, 32'h0000_00A5, sts, 4'h1);
    if (sts != PCIE_CPL_SC) `uvm_error("POISON", $sformatf("normal CfgWr0 status %0d", sts))
    cfg_wr(10'd15, 32'h0000_005A, sts, 4'h1, 3'd0, 1);
    if (sts != PCIE_CPL_UR) `uvm_error("POISON", $sformatf("poisoned CfgWr0: status %0d, expected UR", sts))
    cfg_rd(10'd15, v, sts);
    if (v[7:0] != 8'hA5) `uvm_error("POISON", $sformatf("poisoned CfgWr0 modified Interrupt Line: %02h", v[7:0]))
    // poisoned CfgWr0 to another function: UR (function UR takes precedence)
    cfg_wr(10'd15, 32'h0000_0011, sts, 4'h1, 3'd1, 1);
    if (sts != PCIE_CPL_UR) `uvm_error("POISON", $sformatf("poisoned CfgWr0 to function 1: status %0d", sts))

    // ---- BAR0 write ----
    pat_a = new[4]; foreach (pat_a[i]) pat_a[i] = 32'hA000_0000 | i;
    pat_b = new[4]; foreach (pat_b[i]) pat_b[i] = 32'hB000_0000 | i;
    mem_wr(a, pat_a, 4'hF, 4'hF, 0, 0);
    mem_wr(a, pat_b, 4'hF, 4'hF, 0, 1);              // poisoned: must be discarded
    mem_rd(a, 4, rd, sts);
    foreach (rd[i])
      if (rd[i] != pat_a[i])
        `uvm_error("POISON", $sformatf("poisoned MWr reached the target: DW%0d = %08h expected %08h", i, rd[i], pat_a[i]))
    // poisoned MWr outside BAR0 -> UR event, not poisoned
    d = new[2]; d[0] = 32'hDEAD_0000; d[1] = 32'hDEAD_0001;
    mem_wr(64'h0000_0000_1000_0000, d, 4'hF, 4'hF, 0, 1);
  endtask
endclass : pcie_rc_poison_dir_seq

// -----------------------------------------------------------------------------
// Check / clear the error status bits set by poisoned TLPs
//   Status[15] Detected Parity Error, Status[8] Master Data Parity Error,
//   Device Status[1] Non-Fatal Error Detected (RW1C)
// -----------------------------------------------------------------------------
class pcie_rc_poison_status_seq extends pcie_rc_base_seq;
  `uvm_object_utils(pcie_rc_poison_status_seq)
  bit exp_dpe, exp_mdpe, exp_nfed;
  function new(string name = "pcie_rc_poison_status_seq"); super.new(name); endfunction

  task body();
    bit [31:0] v1, v18;
    bit [2:0]  sts;
    cfg_rd(10'd1,  v1,  sts);
    cfg_rd(10'd18, v18, sts);
    `uvm_info("POISON", $sformatf("Status=%04h DevSts=%04h (expect DPE=%0d MDPE=%0d NFED=%0d)",
                                  v1[31:16], v18[31:16], exp_dpe, exp_mdpe, exp_nfed), UVM_LOW)
    if (v1[31] != exp_dpe)  `uvm_error("POISON", $sformatf("Status.Detected Parity Error = %0d expected %0d", v1[31], exp_dpe))
    if (v1[24] != exp_mdpe) `uvm_error("POISON", $sformatf("Status.Master Data Parity Error = %0d expected %0d", v1[24], exp_mdpe))
    if (v18[17] != exp_nfed) `uvm_error("POISON", $sformatf("DevSts.Non-Fatal Error Detected = %0d expected %0d", v18[17], exp_nfed))
    // RW1C clear (Command / Device Control written back unchanged)
    cfg_wr(10'd1,  {16'hB100, v1[15:0]},  sts);
    cfg_wr(10'd18, {16'h0002, v18[15:0]}, sts);
    cfg_rd(10'd1,  v1,  sts);
    cfg_rd(10'd18, v18, sts);
    if (v1[31] || v1[24] || v18[17])
      `uvm_error("POISON", $sformatf("error bits not cleared by RW1C: Status=%04h DevSts=%04h", v1[31:16], v18[31:16]))
  endtask
endclass : pcie_rc_poison_status_seq

// -----------------------------------------------------------------------------
// One configuration access (for virtual sequences)
// -----------------------------------------------------------------------------
class pcie_rc_cfg_access_seq extends pcie_rc_base_seq;
  `uvm_object_utils(pcie_rc_cfg_access_seq)
  bit        wr;
  bit [9:0]  regn;
  bit [31:0] data;
  bit [3:0]  be = 4'hF;
  bit [2:0]  status;
  function new(string name = "pcie_rc_cfg_access_seq"); super.new(name); endfunction
  task body();
    if (wr) cfg_wr(regn, data, status, be);
    else    cfg_rd(regn, data, status);
  endtask
endclass : pcie_rc_cfg_access_seq
