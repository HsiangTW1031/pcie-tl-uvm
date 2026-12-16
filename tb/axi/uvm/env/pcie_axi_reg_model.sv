// =============================================================================
// pcie_axi_reg_model.sv
// Hand-written mirror of the bridge registers (docs/stage2_axi_bridge.md 10,
// 12.3; no uvm_reg, 12.9) and the APB predictor component.
//
//   pcie_axi_reg_model
//     * reset values, writable / W1C masks, byte-strobed writes
//     * read check of every register whose value the mirror knows (ID,
//       VERSION, CTRL, INT_ENABLE, IB_*, ATU, undefined offsets read 0).
//       STATUS / INT_STATUS / error records / counters are live values: they
//       are checked by the sequences and the INT_STATUS model below.
//     * ATU translation as programmed (used by the outbound scoreboard)
//     * expected INT_STATUS: "must" bits (an event that certainly happened)
//       and "may" bits (an event that may have happened, e.g. an error whose
//       exact outcome depends on timing); W1C writes clear both
//     * IB_BASE range vs enabled ATU windows (11.4 point 8, no loopback)
//
//   pcie_axi_reg_predictor (uvm_component)
//     * APB monitor -> predict / check
//     * link_up edges -> LINK_DOWN / LINK_UP, TL error pulses -> TL_* bits
// =============================================================================

class pcie_axi_reg_model extends uvm_object;
  `uvm_object_utils(pcie_axi_reg_model)

  int unsigned atu_num   = 4;
  int unsigned bar0_log2 = 12;

  // mirrored values
  bit [31:0] ctrl;                 // [0] OB_EN [1] IB_EN [10:8] MRRS
  bit [21:0] int_enable;
  bit [31:0] ib_base;
  bit [31:0] ib_err_rdata;
  bit [7:0]  ib_attr;              // [2:0] PROT [7:4] CACHE
  pcie_axi_atu_win atu[];

  // PCIe ranges of every window that was enabled at some time (TLP checker)
  bit [63:0] pcie_lo_hist[$];
  bit [63:0] pcie_hi_hist[$];
  // previous CTRL.MRRS (a burst accepted just before a change may use it)
  bit [2:0]  mrrs_prev;

  // expected counters (CNT_OB_WR_BURST .. CNT_ERR, in register order), counted
  // by pcie_axi_reg_predictor from the port events the RTL counts (10.1, IB-e)
  bit [31:0] cnt_exp[8];
  // expected INT_STATUS
  bit [21:0] int_must;
  bit [21:0] int_may;

  // CTRL before the last write and the time of that write: a transaction
  // handshake in the same cycle as the APB access still used the old value
  bit [31:0] ctrl_prev;
  time       t_ctrl = -1;

  function new(string name = "pcie_axi_reg_model");
    super.new(name);
  endfunction

  function void configure(int unsigned n_atu, int unsigned bar_log2);
    atu_num   = n_atu;
    bar0_log2 = bar_log2;
    reset();
  endfunction

  function void reset();
    ctrl         = '0;
    ctrl_prev    = '0;
    t_ctrl       = -1;
    int_enable   = '0;
    ib_base      = '0;
    ib_err_rdata = 32'hFFFF_FFFF;
    ib_attr      = 8'h02;
    mrrs_prev    = '0;
    int_must     = '0;
    int_may      = '0;
    foreach (cnt_exp[i]) cnt_exp[i] = '0;
    atu = new[atu_num];
    foreach (atu[i]) begin
      atu[i] = pcie_axi_atu_win::type_id::create($sformatf("atu_m%0d", i));
      atu[i].set(0, 0, 0, 0);
    end
  endfunction

  // ---- field accessors (value in force for a handshake at the current time) ----
  function bit [31:0] ctrl_now();  return (t_ctrl == $time) ? ctrl_prev : ctrl; endfunction
  function bit ob_en();       bit [31:0] c = ctrl_now(); return c[pcie_axi_pkg::CTRL_OB_EN]; endfunction
  function bit ib_en();       bit [31:0] c = ctrl_now(); return c[pcie_axi_pkg::CTRL_IB_EN]; endfunction
  function bit [2:0] mrrs();  bit [31:0] c = ctrl_now(); return c[10:8];                     endfunction
  function bit [31:0] ib_mask(); return (32'd1 << bar0_log2) - 1;   endfunction
  function bit [2:0] ib_prot();  return ib_attr[2:0];               endfunction
  function bit [3:0] ib_cache(); return ib_attr[7:4];               endfunction

  // MRd segment limit in DW for an MRRS encoding: min(32 << mrrs, 256) (6.3)
  static function int unsigned mrrs_seg_dw(bit [2:0] enc);
    int unsigned dw = 32 << ((enc > 5) ? 5 : enc);
    return (dw > 256) ? 256 : dw;
  endfunction

  // ATU lookup (4.1): lowest enabled window that hits
  function bit translate(bit [31:0] a, output bit [63:0] pcie, output int idx);
    pcie = '0;
    idx  = -1;
    foreach (atu[i]) begin
      if (atu[i].en && a[31:12] >= atu[i].axi_base[31:12] && a[31:12] <= atu[i].axi_limit[31:12]) begin
        pcie = {atu[i].pcie_base[63:12] + 52'(a[31:12] - atu[i].axi_base[31:12]), a[11:0]};
        idx  = i;
        return 1;
      end
    end
    return 0;
  endfunction

  // M_AXI address of a BAR0 offset (7.2)
  function bit [31:0] ib_addr(bit [31:0] off);
    return (ib_base & ~ib_mask()) | (off & ib_mask());
  endfunction

  // 11.4 point 8: the IB_BASE range must not be decoded by an enabled window
  function bit ib_overlap();
    bit [31:0] lo = ib_base & ~ib_mask();
    bit [31:0] hi = lo | ib_mask();
    foreach (atu[i])
      if (atu[i].en && !(hi < atu[i].axi_base || lo > atu[i].axi_limit)) return 1;
    return 0;
  endfunction

  // byte mask of PSTRB
  static function bit [31:0] bmask(bit [3:0] strb);
    return {{8{strb[3]}}, {8{strb[2]}}, {8{strb[1]}}, {8{strb[0]}}};
  endfunction

  protected function bit atu_reg(bit [11:0] a, output int n, output bit [11:0] off);
    n   = (int'(a) - int'(pcie_axi_pkg::REG_ATU_BASE)) / int'(pcie_axi_pkg::REG_ATU_STRIDE);
    off = 12'((int'(a) - int'(pcie_axi_pkg::REG_ATU_BASE)) % int'(pcie_axi_pkg::REG_ATU_STRIDE));
    return (a >= pcie_axi_pkg::REG_ATU_BASE) && (n < int'(atu_num)) && (off <= pcie_axi_pkg::ATU_PCIE_BASE_HI);
  endfunction

  // ---------------------------------------------------------------------------
  // APB write
  // ---------------------------------------------------------------------------
  function void predict_write(bit [11:0] addr, bit [31:0] data, bit [3:0] strb);
    bit [31:0]  m = bmask(strb);
    bit [11:0]  a = {addr[11:2], 2'b00};
    int         n;
    bit [11:0]  off;
    bit [31:0]  v;
    case (a)
      pcie_axi_pkg::REG_CTRL: begin
        mrrs_prev = ctrl[10:8];
        ctrl_prev = ctrl;
        t_ctrl    = $time;
        v    = (ctrl & ~m) | (data & m);
        ctrl = v & 32'h0000_0703;                              // CNT_CLR (W1S) reads 0
      end
      pcie_axi_pkg::REG_INT_STATUS: begin                      // W1C
        int_must &= ~(data[21:0] & m[21:0]);
        int_may  &= ~(data[21:0] & m[21:0]);
      end
      pcie_axi_pkg::REG_INT_ENABLE:   int_enable   = ((int_enable & ~m[21:0]) | (data[21:0] & m[21:0]));
      pcie_axi_pkg::REG_IB_BASE:      ib_base      = ((ib_base & ~m) | (data & m)) & ~ib_mask();
      pcie_axi_pkg::REG_IB_ERR_RDATA: ib_err_rdata = (ib_err_rdata & ~m) | (data & m);
      pcie_axi_pkg::REG_IB_AXI_ATTR:  ib_attr      = ((ib_attr & ~m[7:0]) | (data[7:0] & m[7:0])) & 8'hF7;
      default: begin
        if (atu_reg(a, n, off)) begin
          case (off)
            pcie_axi_pkg::ATU_CTRL: begin
              if (strb[0]) atu[n].en = data[0];
              if (atu[n].en) begin
                pcie_lo_hist.push_back(atu[n].pcie_base);
                pcie_hi_hist.push_back(atu[n].pcie_base + 64'(atu[n].axi_limit - atu[n].axi_base));
              end
            end
            pcie_axi_pkg::ATU_AXI_BASE:
              atu[n].axi_base  = (((atu[n].axi_base & ~m) | (data & m)) & 32'hFFFF_F000);
            pcie_axi_pkg::ATU_AXI_LIMIT:
              atu[n].axi_limit = (((atu[n].axi_limit & ~m) | (data & m)) & 32'hFFFF_F000) | 32'h0000_0FFF;
            pcie_axi_pkg::ATU_PCIE_BASE_LO:
              atu[n].pcie_base[31:0]  = ((atu[n].pcie_base[31:0] & ~m) | (data & m)) & 32'hFFFF_F000;
            pcie_axi_pkg::ATU_PCIE_BASE_HI:
              atu[n].pcie_base[63:32] = (atu[n].pcie_base[63:32] & ~m) | (data & m);
            default: ;
          endcase
        end
      end
    endcase
  endfunction

  // ---------------------------------------------------------------------------
  // APB read: expected value and the bits that can be compared
  // ---------------------------------------------------------------------------
  function void expect_read(bit [11:0] addr, output bit [31:0] val, output bit [31:0] mask);
    bit [11:0] a = {addr[11:2], 2'b00};
    int        n;
    bit [11:0] off;
    val  = 32'h0;
    mask = 32'hFFFF_FFFF;
    case (a)
      pcie_axi_pkg::REG_ID:           val = pcie_axi_pkg::BRIDGE_ID;
      pcie_axi_pkg::REG_VERSION:      val = pcie_axi_pkg::BRIDGE_VERSION;
      pcie_axi_pkg::REG_CTRL:         val = ctrl;
      pcie_axi_pkg::REG_INT_ENABLE:   val = {10'h0, int_enable};
      pcie_axi_pkg::REG_IB_BASE:      val = ib_base;
      pcie_axi_pkg::REG_IB_ERR_RDATA: val = ib_err_rdata;
      pcie_axi_pkg::REG_IB_AXI_ATTR:  val = {24'h0, ib_attr};
      // live registers: only the always-zero bits are compared here
      pcie_axi_pkg::REG_STATUS:       mask = 32'h0000_FC88;
      pcie_axi_pkg::REG_INT_STATUS:   mask = 32'hFFC0_0000;
      pcie_axi_pkg::REG_OB_ERR_ADDR:  mask = 32'h0;
      pcie_axi_pkg::REG_OB_ERR_INFO:  mask = 32'hFF00_000C;
      pcie_axi_pkg::REG_IB_ERR_ADDR:  mask = 32'h0;
      pcie_axi_pkg::REG_IB_ERR_INFO:  mask = 32'hFFFF_FFCC;
      pcie_axi_pkg::REG_CNT_OB_WR_BURST, pcie_axi_pkg::REG_CNT_OB_MWR, pcie_axi_pkg::REG_CNT_OB_RD_BURST,
      pcie_axi_pkg::REG_CNT_OB_MRD, pcie_axi_pkg::REG_CNT_OB_CPL, pcie_axi_pkg::REG_CNT_IB_WR,
      pcie_axi_pkg::REG_CNT_IB_RD, pcie_axi_pkg::REG_CNT_ERR:
                                      mask = 32'h0;
      default: begin
        if (atu_reg(a, n, off)) begin
          case (off)
            pcie_axi_pkg::ATU_CTRL:         val = {31'h0, atu[n].en};
            pcie_axi_pkg::ATU_AXI_BASE:     val = atu[n].axi_base;
            pcie_axi_pkg::ATU_AXI_LIMIT:    val = atu[n].axi_limit;
            pcie_axi_pkg::ATU_PCIE_BASE_LO: val = {atu[n].pcie_base[31:12], 12'h000};
            pcie_axi_pkg::ATU_PCIE_BASE_HI: val = atu[n].pcie_base[63:32];
            default:                        val = 32'h0;
          endcase
        end
      end
    endcase
  endfunction

  // ---------------------------------------------------------------------------
  // INT_STATUS model
  // ---------------------------------------------------------------------------
  function void int_set(int bitn, bit must = 1);
    if (must) int_must[bitn] = 1'b1;
    else      int_may[bitn]  = 1'b1;
  endfunction

  // returns "" when INT_STATUS is as expected
  function string int_check(bit [21:0] act);
    bit [21:0] extra   = act & ~(int_must | int_may);
    bit [21:0] missing = int_must & ~act;
    if (extra == 0 && missing == 0) return "";
    return $sformatf("INT_STATUS = %06h: unexpected bits %06h, missing bits %06h (must %06h may %06h)",
                     act, extra, missing, int_must, int_may);
  endfunction

endclass : pcie_axi_reg_model

// -----------------------------------------------------------------------------
// APB predictor / checker, INT_STATUS event collector
// -----------------------------------------------------------------------------
`uvm_analysis_imp_decl(_axi_apb)
`uvm_analysis_imp_decl(_axi_evt)

class pcie_axi_reg_predictor extends uvm_component;
  `uvm_component_utils(pcie_axi_reg_predictor)

  uvm_analysis_imp_axi_apb #(apb_item,      pcie_axi_reg_predictor) apb_imp;
  uvm_analysis_imp_axi_evt #(pcie_evt_item, pcie_axi_reg_predictor) evt_imp;

  pcie_axi_cfg       cfg;
  pcie_axi_reg_model rm;
  int unsigned       n_rd_checked, n_wr, n_err;

  function new(string name, uvm_component parent);
    super.new(name, parent);
  endfunction

  function void build_phase(uvm_phase phase);
    super.build_phase(phase);
    apb_imp = new("apb_imp", this);
    evt_imp = new("evt_imp", this);
  endfunction

  function void write_axi_apb(apb_item t);
    bit [31:0] v, m;
    if (t.slverr) begin
      n_err++;
      `uvm_error("REG_CHK", {"PSLVERR = 1 (the bridge never signals an APB error): ", t.convert2string()})
    end
    if (t.write) begin
      n_wr++;
      rm.predict_write(t.addr, t.data, t.strb);
      return;
    end
    rm.expect_read(t.addr, v, m);
    n_rd_checked++;
    if ((t.data & m) != (v & m)) begin
      n_err++;
      `uvm_error("REG_CHK", $sformatf("APB read 0x%03h = %08h, expected %08h (compared bits %08h)",
                                      t.addr, t.data, v, m))
    end
  endfunction

  // TL error pulses -> TL_* bits of INT_STATUS
  function void write_axi_evt(pcie_evt_item e);
    case (e.ev)
      EV_MALFORMED:   rm.int_set(pcie_axi_pkg::INT_TL_MALFORMED);
      EV_UR:          rm.int_set(pcie_axi_pkg::INT_TL_UR);
      EV_UNEXP_CPL:   rm.int_set(pcie_axi_pkg::INT_TL_UNEXP_CPL);
      EV_POISONED: begin
        rm.int_set(pcie_axi_pkg::INT_TL_POISONED);
        rm.int_set(pcie_axi_pkg::INT_OB_RD_POISON, 0);     // when it was a CplD of a bridge read
      end
      EV_CPL_TIMEOUT: begin
        rm.int_set(pcie_axi_pkg::INT_TL_CPL_TIMEOUT);
        rm.int_set(pcie_axi_pkg::INT_OB_RD_CTO);           // RD-8: always together
      end
      default: ;
    endcase
  endfunction

  // link_up edges -> LINK_DOWN / LINK_UP (R-5: the first link up after reset counts)
  // Counters (10.1): the events the RTL counts, sampled every cycle on the
  // port interfaces; CTRL.CNT_CLR (PSTRB[3]) sets every counter to the
  // increment of that cycle (R-4); rst_n clears them
  protected task count_events();
    virtual pcie_req_if req = cfg.env_cfg.req_cfg.vif;
    virtual axi4_if     sv  = cfg.s_cfg.vif;
    virtual axi4_if     mv  = cfg.m_cfg.vif;
    virtual apb_if      pv  = cfg.p_cfg.vif;
    bit [31:0] inc[8];
    bit        r_err;                 // a non-OKAY R beat in the current S_AXI read burst
    forever begin
      @(sv.mon_cb);
      if (sv.rst_n !== 1'b1) begin
        foreach (rm.cnt_exp[i]) rm.cnt_exp[i] = '0;
        r_err = 0;
        continue;
      end
      foreach (inc[i]) inc[i] = 0;
      if (sv.mon_cb.bvalid === 1'b1 && sv.mon_cb.bready === 1'b1) begin
        inc[0] = 1;
        if (sv.mon_cb.bresp != 2'b00) inc[7]++;
      end
      if (req.mon_cb.req_valid === 1'b1 && req.mon_cb.req_ready === 1'b1) begin
        if (req.mon_cb.req_wr) inc[1] = 1;
        else                   inc[3] = 1;
      end
      if (sv.mon_cb.rvalid === 1'b1 && sv.mon_cb.rready === 1'b1) begin
        if (sv.mon_cb.rlast) begin
          inc[2] = 1;
          if (r_err || sv.mon_cb.rresp != 2'b00) inc[7]++;
          r_err = 0;
        end else if (sv.mon_cb.rresp != 2'b00) r_err = 1;
      end
      if (req.mon_cb.cpl_valid === 1'b1 && req.mon_cb.cpl_ready === 1'b1 && req.mon_cb.cpl_sop === 1'b1) inc[4] = 1;
      if (mv.mon_cb.awvalid === 1'b1 && mv.mon_cb.awready === 1'b1) inc[5] = 1;
      if (mv.mon_cb.arvalid === 1'b1 && mv.mon_cb.arready === 1'b1) inc[6] = 1;
      if (pv.mon_cb.psel === 1'b1 && pv.mon_cb.penable === 1'b1 && pv.mon_cb.pwrite === 1'b1 &&
          {pv.mon_cb.paddr[11:2], 2'b00} == pcie_axi_pkg::REG_CTRL &&
          pv.mon_cb.pwdata[pcie_axi_pkg::CTRL_CNT_CLR] && pv.mon_cb.pstrb[3])
        foreach (rm.cnt_exp[i]) rm.cnt_exp[i] = inc[i];
      else
        foreach (rm.cnt_exp[i]) rm.cnt_exp[i] += inc[i];
    end
  endtask

  task run_phase(uvm_phase phase);
    virtual pcie_link_if lv = cfg.env_cfg.link_cfg.vif;
    bit up_q;
    fork
      count_events();
    join_none
    forever begin
      @(lv.mon_cb);
      if (lv.rst_n !== 1'b1) begin
        up_q = 0;
        continue;
      end
      if (lv.mon_cb.link_up === 1'b1 && !up_q) rm.int_set(pcie_axi_pkg::INT_LINK_UP);
      if (lv.mon_cb.link_up !== 1'b1 && up_q) begin
        rm.int_set(pcie_axi_pkg::INT_LINK_DOWN);
        rm.int_set(pcie_axi_pkg::INT_OB_RD_LINK_ABORT, 0);  // if a read was in flight
      end
      up_q = (lv.mon_cb.link_up === 1'b1);
    end
  endtask

  function void report_phase(uvm_phase phase);
    `uvm_info("REG_CHK", $sformatf("APB writes %0d, reads checked %0d, errors %0d", n_wr, n_rd_checked, n_err), UVM_LOW)
  endfunction

endclass : pcie_axi_reg_predictor
