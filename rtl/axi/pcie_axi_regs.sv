// =============================================================================
// pcie_axi_regs.sv
// APB4 register block of the AXI bridge (docs/stage2_axi_bridge.md section 10)
//
//   * PREADY is always 1 (no wait state), PSLVERR always 0. Undefined offsets
//     read 0, writes to them are ignored. PPROT is ignored.
//   * Writes take effect in the access phase, byte by byte (PSTRB).
//   * PRDATA is a flop: it is loaded in the setup phase of a read, so it is
//     stable for the whole access phase.
//   * INT_STATUS bits are sticky W1C; set has priority over a clear in the same
//     cycle. irq = |(INT_STATUS & INT_ENABLE) (level, active high).
//   * OB_ERR_* / IB_ERR_* hold the first error until VALID is cleared (W1C).
//   * Counters: 32 bit, wrap, cleared only by reset or CTRL.CNT_CLR (W1S).
// =============================================================================
module pcie_axi_regs
  import pcie_axi_pkg::*;
#(
  parameter int ATU_NUM        = 4,
  parameter int BAR0_SIZE_LOG2 = 12
) (
  input  logic                      clk,
  input  logic                      rst_n,

  // ---- APB4 slave ----
  input  logic [11:0]               paddr,
  input  logic [2:0]                pprot,
  input  logic                      psel,
  input  logic                      penable,
  input  logic                      pwrite,
  input  logic [31:0]               pwdata,
  input  logic [3:0]                pstrb,
  output logic [31:0]               prdata,
  output logic                      pready,
  output logic                      pslverr,
  output logic                      irq,

  // ---- status inputs ----
  input  logic                      link_up,
  input  logic                      cfg_mem_en,
  input  logic                      cfg_bus_master_en,
  input  logic [2:0]                cfg_mps,
  input  logic [15:0]               cfg_completer_id,
  input  logic                      err_malformed,
  input  logic                      err_ur,
  input  logic                      err_unexp_cpl,
  input  logic                      err_poisoned,
  input  logic                      err_cpl_timeout,
  input  logic                      ob_idle,
  input  logic                      ib_idle,

  // ---- events from the bridge sub-modules (1-cycle pulses, INT_STATUS bit order) ----
  input  logic [INT_W-1:0]          int_ev,

  input  logic                      ob_err_valid,
  input  logic                      ob_err_is_write,
  input  logic [3:0]                ob_err_code,
  input  logic [15:0]               ob_err_id,
  input  logic [31:0]               ob_err_addr,

  input  logic                      ib_err_valid,
  input  logic                      ib_err_is_write,
  input  logic [1:0]                ib_err_resp,
  input  logic [31:0]               ib_err_addr,

  input  logic                      cnt_inc_ob_wr_burst,
  input  logic                      cnt_inc_ob_mwr,
  input  logic                      cnt_inc_ob_rd_burst,
  input  logic                      cnt_inc_ob_mrd,
  input  logic                      cnt_inc_ob_cpl,
  input  logic                      cnt_inc_ib_wr,
  input  logic                      cnt_inc_ib_rd,
  input  logic                      cnt_inc_err_wr,     // non-OKAY B
  input  logic                      cnt_inc_err_rd,     // R burst with a non-OKAY beat

  // ---- configuration outputs ----
  output logic                      ob_en,
  output logic                      ib_en,
  output logic [2:0]                mrrs,
  output logic [ATU_NUM-1:0]        atu_en,
  output logic [ATU_NUM-1:0][19:0]  atu_axi_base,
  output logic [ATU_NUM-1:0][19:0]  atu_axi_limit,
  output logic [ATU_NUM-1:0][51:0]  atu_pcie_base,
  output logic [31:0]               ib_base,
  output logic [31:0]               ib_err_rdata,
  output logic [2:0]                ib_prot,
  output logic [3:0]                ib_cache
);

  localparam logic [31:0] IB_BASE_WMASK = ~((32'h1 << BAR0_SIZE_LOG2) - 1);
  localparam logic [INT_W-1:0] INT_MASK = '1;

  assign pready  = 1'b1;
  assign pslverr = 1'b0;

  // ---------------------------------------------------------------------------
  // Registers
  // ---------------------------------------------------------------------------
  logic             ob_en_q, ib_en_q;
  logic [2:0]       mrrs_q;
  logic [INT_W-1:0] int_status_q, int_enable_q;
  logic [31:0]      ob_err_addr_q, ib_err_addr_q;
  logic             ob_err_vld_q, ob_err_wr_q;
  logic [3:0]       ob_err_code_q;
  logic [15:0]      ob_err_id_q;
  logic             ib_err_vld_q, ib_err_wr_q;
  logic [1:0]       ib_err_resp_q;
  logic [31:0]      ib_base_q, ib_err_rdata_q;
  logic [2:0]       ib_prot_q;
  logic [3:0]       ib_cache_q;
  logic [31:0]      cnt_ob_wr_burst, cnt_ob_mwr, cnt_ob_rd_burst, cnt_ob_mrd,
                    cnt_ob_cpl, cnt_ib_wr, cnt_ib_rd, cnt_err;
  logic             link_q;

  logic [ATU_NUM-1:0]       atu_en_q;
  logic [ATU_NUM-1:0][19:0] atu_base_q, atu_limit_q, atu_plo_q;
  logic [ATU_NUM-1:0][31:0] atu_phi_q;

  // ---------------------------------------------------------------------------
  // APB decode
  // ---------------------------------------------------------------------------
  logic        apb_wr, apb_rd_setup;
  logic [11:0] a;
  logic [31:0] bm;          // byte mask from PSTRB
  logic        a_atu;
  localparam int AIW = (ATU_NUM > 1) ? $clog2(ATU_NUM) : 1;
  logic [AIW-1:0] a_win;
  logic [11:0] a_atu_off;

  assign apb_wr       = psel && penable && pwrite;
  assign apb_rd_setup = psel && !penable && !pwrite;
  assign a            = {paddr[11:2], 2'b00};
  assign bm           = {{8{pstrb[3]}}, {8{pstrb[2]}}, {8{pstrb[1]}}, {8{pstrb[0]}}};
  assign a_atu        = (a[11:8] == 4'h1) && (int'(a[7:5]) < ATU_NUM);
  assign a_win        = AIW'(a[7:5]);
  assign a_atu_off    = {7'h0, a[4:0]};

  function automatic logic [31:0] merge(input logic [31:0] old, input logic [31:0] wd,
                                        input logic [31:0] wm, input logic [31:0] bmask);
    return (old & ~(wm & bmask)) | (wd & wm & bmask);
  endfunction

  // set has priority over a W1C clear in the same cycle
  logic [INT_W-1:0] int_set, int_clr;
  always_comb begin
    int_set = int_ev;
    int_set[INT_LINK_DOWN]      = link_q && !link_up;
    int_set[INT_LINK_UP]        = !link_q && link_up;
    int_set[INT_TL_MALFORMED]   = err_malformed;
    int_set[INT_TL_UR]          = err_ur;
    int_set[INT_TL_UNEXP_CPL]   = err_unexp_cpl;
    int_set[INT_TL_POISONED]    = err_poisoned;
    int_set[INT_TL_CPL_TIMEOUT] = err_cpl_timeout;
    int_clr = (apb_wr && a == REG_INT_STATUS) ? (pwdata[INT_W-1:0] & bm[INT_W-1:0]) : '0;
  end

  logic cnt_clr;
  assign cnt_clr = apb_wr && (a == REG_CTRL) && pwdata[CTRL_CNT_CLR] && pstrb[3];

  function automatic logic [31:0] cnt_nxt(input logic [31:0] c, input logic clr,
                                          input logic [1:0] inc);
    return (clr ? 32'h0 : c) + 32'(inc);
  endfunction

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      ob_en_q         <= 1'b0;
      ib_en_q         <= 1'b0;
      mrrs_q          <= 3'd0;
      int_status_q    <= '0;
      int_enable_q    <= '0;
      ob_err_addr_q   <= '0;
      ob_err_vld_q    <= 1'b0;
      ob_err_wr_q     <= 1'b0;
      ob_err_code_q   <= '0;
      ob_err_id_q     <= '0;
      ib_err_addr_q   <= '0;
      ib_err_vld_q    <= 1'b0;
      ib_err_wr_q     <= 1'b0;
      ib_err_resp_q   <= '0;
      ib_base_q       <= '0;
      ib_err_rdata_q  <= 32'hFFFF_FFFF;
      ib_prot_q       <= 3'b010;
      ib_cache_q      <= 4'b0000;
      cnt_ob_wr_burst <= '0;
      cnt_ob_mwr      <= '0;
      cnt_ob_rd_burst <= '0;
      cnt_ob_mrd      <= '0;
      cnt_ob_cpl      <= '0;
      cnt_ib_wr       <= '0;
      cnt_ib_rd       <= '0;
      cnt_err         <= '0;
      link_q          <= 1'b0;
      atu_en_q        <= '0;
      atu_base_q      <= '0;
      atu_limit_q     <= '0;
      atu_plo_q       <= '0;
      atu_phi_q       <= '0;
    end else begin
      link_q <= link_up;

      // ---- RW registers ----
      if (apb_wr) begin
        case (a)
          REG_CTRL: begin
            if (pstrb[0]) begin
              ob_en_q <= pwdata[CTRL_OB_EN];
              ib_en_q <= pwdata[CTRL_IB_EN];
            end
            if (pstrb[1]) mrrs_q <= pwdata[CTRL_MRRS_LO +: 3];
          end
          REG_INT_ENABLE:   int_enable_q   <= INT_W'(merge(32'(int_enable_q), pwdata, 32'(INT_MASK), bm));
          REG_IB_BASE:      ib_base_q      <= merge(ib_base_q, pwdata, IB_BASE_WMASK, bm);
          REG_IB_ERR_RDATA: ib_err_rdata_q <= merge(ib_err_rdata_q, pwdata, 32'hFFFF_FFFF, bm);
          REG_IB_AXI_ATTR: begin
            if (pstrb[0]) begin
              ib_prot_q  <= pwdata[2:0];
              ib_cache_q <= pwdata[7:4];
            end
          end
          default: ;
        endcase
        if (a_atu) begin
          case (a_atu_off)
            ATU_CTRL:         atu_en_q[a_win] <= merge({31'h0, atu_en_q[a_win]}, pwdata, 32'h1, bm) != 32'h0;
            ATU_AXI_BASE:     atu_base_q[a_win]  <= 20'(merge({atu_base_q[a_win], 12'h0}, pwdata, 32'hFFFF_F000, bm) >> 12);
            ATU_AXI_LIMIT:    atu_limit_q[a_win] <= 20'(merge({atu_limit_q[a_win], 12'h0}, pwdata, 32'hFFFF_F000, bm) >> 12);
            ATU_PCIE_BASE_LO: atu_plo_q[a_win]   <= 20'(merge({atu_plo_q[a_win], 12'h0}, pwdata, 32'hFFFF_F000, bm) >> 12);
            ATU_PCIE_BASE_HI: atu_phi_q[a_win]   <= merge(atu_phi_q[a_win], pwdata, 32'hFFFF_FFFF, bm);
            default: ;
          endcase
        end
      end

      // ---- INT_STATUS (W1C, set wins) ----
      int_status_q <= (int_status_q & ~int_clr) | int_set;

      // ---- OB error record: first error is kept while VALID = 1 ----
      if (ob_err_valid && (!ob_err_vld_q ||
                           (apb_wr && a == REG_OB_ERR_INFO && pwdata[0] && pstrb[0]))) begin
        ob_err_vld_q  <= 1'b1;
        ob_err_wr_q   <= ob_err_is_write;
        ob_err_code_q <= ob_err_code;
        ob_err_id_q   <= ob_err_id;
        ob_err_addr_q <= ob_err_addr;
      end else if (apb_wr && a == REG_OB_ERR_INFO && pwdata[0] && pstrb[0]) begin
        ob_err_vld_q  <= 1'b0;
      end

      if (ib_err_valid && (!ib_err_vld_q ||
                           (apb_wr && a == REG_IB_ERR_INFO && pwdata[0] && pstrb[0]))) begin
        ib_err_vld_q  <= 1'b1;
        ib_err_wr_q   <= ib_err_is_write;
        ib_err_resp_q <= ib_err_resp;
        ib_err_addr_q <= ib_err_addr;
      end else if (apb_wr && a == REG_IB_ERR_INFO && pwdata[0] && pstrb[0]) begin
        ib_err_vld_q  <= 1'b0;
      end

      // ---- counters: a clear does not lose the increments of the same cycle ----
      cnt_ob_wr_burst <= cnt_nxt(cnt_ob_wr_burst, cnt_clr, {1'b0, cnt_inc_ob_wr_burst});
      cnt_ob_mwr      <= cnt_nxt(cnt_ob_mwr,      cnt_clr, {1'b0, cnt_inc_ob_mwr});
      cnt_ob_rd_burst <= cnt_nxt(cnt_ob_rd_burst, cnt_clr, {1'b0, cnt_inc_ob_rd_burst});
      cnt_ob_mrd      <= cnt_nxt(cnt_ob_mrd,      cnt_clr, {1'b0, cnt_inc_ob_mrd});
      cnt_ob_cpl      <= cnt_nxt(cnt_ob_cpl,      cnt_clr, {1'b0, cnt_inc_ob_cpl});
      cnt_ib_wr       <= cnt_nxt(cnt_ib_wr,       cnt_clr, {1'b0, cnt_inc_ib_wr});
      cnt_ib_rd       <= cnt_nxt(cnt_ib_rd,       cnt_clr, {1'b0, cnt_inc_ib_rd});
      cnt_err         <= cnt_nxt(cnt_err,         cnt_clr,
                                 2'(cnt_inc_err_wr) + 2'(cnt_inc_err_rd));
    end
  end

  // ---------------------------------------------------------------------------
  // Read mux (registered in the setup phase)
  // ---------------------------------------------------------------------------
  logic [31:0] rd_mux;
  always_comb begin
    rd_mux = 32'h0;
    case (a)
      REG_ID:              rd_mux = BRIDGE_ID;
      REG_VERSION:         rd_mux = BRIDGE_VERSION;
      REG_CTRL:            rd_mux = {21'h0, mrrs_q, 6'h0, ib_en_q, ob_en_q};   // CNT_CLR reads 0
      REG_STATUS:          rd_mux = {cfg_completer_id, 6'h0, ib_idle, ob_idle,
                                     1'b0, cfg_mps, 1'b0, cfg_bus_master_en, cfg_mem_en, link_up};
      REG_INT_STATUS:      rd_mux = 32'(int_status_q);
      REG_INT_ENABLE:      rd_mux = 32'(int_enable_q);
      REG_OB_ERR_ADDR:     rd_mux = ob_err_addr_q;
      REG_OB_ERR_INFO:     rd_mux = {8'h0, ob_err_id_q, ob_err_code_q, 2'b00, ob_err_wr_q, ob_err_vld_q};
      REG_IB_ERR_ADDR:     rd_mux = ib_err_addr_q;
      REG_IB_ERR_INFO:     rd_mux = {26'h0, ib_err_resp_q, 2'b00, ib_err_wr_q, ib_err_vld_q};
      REG_IB_BASE:         rd_mux = ib_base_q;
      REG_IB_ERR_RDATA:    rd_mux = ib_err_rdata_q;
      REG_IB_AXI_ATTR:     rd_mux = {24'h0, ib_cache_q, 1'b0, ib_prot_q};
      REG_CNT_OB_WR_BURST: rd_mux = cnt_ob_wr_burst;
      REG_CNT_OB_MWR:      rd_mux = cnt_ob_mwr;
      REG_CNT_OB_RD_BURST: rd_mux = cnt_ob_rd_burst;
      REG_CNT_OB_MRD:      rd_mux = cnt_ob_mrd;
      REG_CNT_OB_CPL:      rd_mux = cnt_ob_cpl;
      REG_CNT_IB_WR:       rd_mux = cnt_ib_wr;
      REG_CNT_IB_RD:       rd_mux = cnt_ib_rd;
      REG_CNT_ERR:         rd_mux = cnt_err;
      default:             rd_mux = 32'h0;
    endcase
    if (a_atu) begin
      case (a_atu_off)
        ATU_CTRL:         rd_mux = {31'h0, atu_en_q[a_win]};
        ATU_AXI_BASE:     rd_mux = {atu_base_q[a_win], 12'h000};
        ATU_AXI_LIMIT:    rd_mux = {atu_limit_q[a_win], 12'hFFF};
        ATU_PCIE_BASE_LO: rd_mux = {atu_plo_q[a_win], 12'h000};
        ATU_PCIE_BASE_HI: rd_mux = atu_phi_q[a_win];
        default:          rd_mux = 32'h0;
      endcase
    end
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n)            prdata <= '0;
    else if (apb_rd_setup) prdata <= rd_mux;
  end

  // ---------------------------------------------------------------------------
  // Outputs
  // ---------------------------------------------------------------------------
  assign irq          = |(int_status_q & int_enable_q);
  assign ob_en        = ob_en_q;
  assign ib_en        = ib_en_q;
  assign mrrs         = mrrs_q;
  assign atu_en       = atu_en_q;
  assign atu_axi_base = atu_base_q;
  assign atu_axi_limit= atu_limit_q;
  assign ib_base      = ib_base_q;
  assign ib_err_rdata = ib_err_rdata_q;
  assign ib_prot      = ib_prot_q;
  assign ib_cache     = ib_cache_q;
  always_comb begin
    for (int n = 0; n < ATU_NUM; n++)
      atu_pcie_base[n] = {atu_phi_q[n], atu_plo_q[n]};
  end

  // PPROT is accepted and ignored (all registers are neither secure nor privileged)
  logic unused_ok;
  assign unused_ok = &{1'b0, pprot, paddr[1:0]};

endmodule : pcie_axi_regs
