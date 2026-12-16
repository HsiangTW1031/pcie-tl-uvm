// =============================================================================
// pcie_axi_ib.sv
// Inbound path: pcie_tl_top target interface (BAR0)  ->  M_AXI single-beat
// transactions (docs/stage2_axi_bridge.md section 7)
//
//   address  : {IB_BASE[31:N], tgt_addr[N-1:0]}, N = BAR0_SIZE_LOG2
//   write    : be == 0 or IB_EN = 0 -> accepted and dropped; else AW + W of one
//              beat; wr_out counted at the tgt_wr handshake (IB_WR_MAX).
//   read     : rule IB-1 (wr_ahead snapshot), IB_RD_MAX outstanding AR, return
//              source queue (AXI / SYN) so tgt_rdata stays in order.
//   errors   : bresp / rresp != OKAY -> IB_WR_ERR / IB_RD_ERR, IB_ERR_* record,
//              read data replaced by IB_ERR_RDATA.
//
//   B / R    : bready = 1; rready = 0 only while the head of the return source
//              queue is a synthesized (IB_EN = 0) response. All M_AXI outputs
//              are flops.
// =============================================================================
module pcie_axi_ib
  import pcie_axi_pkg::*;
#(
  parameter int BAR0_SIZE_LOG2 = 12,
  parameter int M_AXI_ID_W     = 1,
  parameter int IB_RD_MAX      = 8,
  parameter int IB_WR_MAX      = 1
) (
  input  logic                  clk,
  input  logic                  rst_n,

  // ---- control (pcie_axi_regs) ----
  input  logic                  ib_en,          // CTRL.IB_EN (sampled at each tgt_* handshake)
  input  logic [31:0]           ib_base,        // IB_BASE (low BAR0_SIZE_LOG2 bits are 0)
  input  logic [31:0]           ib_err_rdata,   // IB_ERR_RDATA
  input  logic [2:0]            ib_prot,        // IB_AXI_ATTR.PROT
  input  logic [3:0]            ib_cache,       // IB_AXI_ATTR.CACHE

  // ---- pcie_tl_top target interface ----
  input  logic                  tgt_wr_valid,
  output logic                  tgt_wr_ready,
  input  logic [31:0]           tgt_wr_addr,
  input  logic [31:0]           tgt_wr_data,
  input  logic [3:0]            tgt_wr_be,
  input  logic                  tgt_rd_valid,
  output logic                  tgt_rd_ready,
  input  logic [31:0]           tgt_rd_addr,
  output logic                  tgt_rdata_valid,
  output logic [31:0]           tgt_rdata,

  // ---- M_AXI (AXI4 master, single-beat transactions) ----
  output logic [M_AXI_ID_W-1:0] m_axi_awid,
  output logic [31:0]           m_axi_awaddr,
  output logic [7:0]            m_axi_awlen,
  output logic [2:0]            m_axi_awsize,
  output logic [1:0]            m_axi_awburst,
  output logic                  m_axi_awlock,
  output logic [3:0]            m_axi_awcache,
  output logic [2:0]            m_axi_awprot,
  output logic [3:0]            m_axi_awqos,
  output logic                  m_axi_awvalid,
  input  logic                  m_axi_awready,
  output logic [31:0]           m_axi_wdata,
  output logic [3:0]            m_axi_wstrb,
  output logic                  m_axi_wlast,
  output logic                  m_axi_wvalid,
  input  logic                  m_axi_wready,
  input  logic [M_AXI_ID_W-1:0] m_axi_bid,
  input  logic [1:0]            m_axi_bresp,
  input  logic                  m_axi_bvalid,
  output logic                  m_axi_bready,
  output logic [M_AXI_ID_W-1:0] m_axi_arid,
  output logic [31:0]           m_axi_araddr,
  output logic [7:0]            m_axi_arlen,
  output logic [2:0]            m_axi_arsize,
  output logic [1:0]            m_axi_arburst,
  output logic                  m_axi_arlock,
  output logic [3:0]            m_axi_arcache,
  output logic [2:0]            m_axi_arprot,
  output logic [3:0]            m_axi_arqos,
  output logic                  m_axi_arvalid,
  input  logic                  m_axi_arready,
  input  logic [M_AXI_ID_W-1:0] m_axi_rid,
  input  logic [31:0]           m_axi_rdata,
  input  logic [1:0]            m_axi_rresp,
  input  logic                  m_axi_rlast,
  input  logic                  m_axi_rvalid,
  output logic                  m_axi_rready,

  // ---- events (INT_STATUS) / error record / counters ----
  output logic                  ev_wr_err,      // IB_WR_ERR
  output logic                  ev_rd_err,      // IB_RD_ERR
  output logic                  ev_disabled,    // IB_DISABLED
  output logic                  err_valid,      // IB_ERR_* record
  output logic                  err_is_write,
  output logic [1:0]            err_resp,
  output logic [31:0]           err_addr,
  output logic                  cnt_wr,         // M_AXI write transaction
  output logic                  cnt_rd,         // M_AXI read transaction
  output logic                  idle            // wr_out == 0 && rd_out == 0, AW/W/AR stages empty
);

  localparam int WOW  = 4;                                     // wr_out / wr_ahead (IB_WR_MAX <= 15)
  localparam int RIW  = $clog2(IB_RD_MAX);                     // IB_RD_MAX >= 2 -> RIW >= 1
  localparam int WQ_D = (IB_WR_MAX <= 2) ? 2 : (1 << $clog2(IB_WR_MAX));
  localparam logic [WOW-1:0] WR_MAX_L = WOW'(unsigned'(IB_WR_MAX));
  localparam logic [RIW:0]   RD_MAX_L = (RIW+1)'(unsigned'(IB_RD_MAX));
  localparam logic [31:0] OFS_MASK = 32'((64'd1 << BAR0_SIZE_LOG2) - 64'd1);

  // ===========================================================================
  // Writes (7.3)
  // ===========================================================================
  logic            wr_hs, wr_drop, wr_acc, b_fire, aw_fire, w_fire;
  logic [WOW-1:0]  wr_out, wr_out_nxt;
  logic            aw_v, w_v;
  logic            wq_full_unused, wq_empty_unused;
  logic [31:0]     wq_addr;
  logic [$clog2(WQ_D):0] wq_cnt_unused;

  assign wr_hs        = tgt_wr_valid && tgt_wr_ready;
  assign wr_drop      = (tgt_wr_be == 4'h0) || !ib_en;
  assign wr_acc       = wr_hs && !wr_drop;
  // independent of the read side (7.4); a dropped write is always accepted.
  // The AW / W stage may be refilled in the cycle it drains (11.3: 1 DW / cycle;
  // internal path m_axi_awready / wready -> tgt_wr_ready, no AXI output involved)
  assign tgt_wr_ready = wr_drop || ((wr_out < WR_MAX_L) && (!aw_v || m_axi_awready) &&
                                    (!w_v || m_axi_wready));
  assign aw_fire      = m_axi_awvalid && m_axi_awready;
  assign w_fire       = m_axi_wvalid && m_axi_wready;
  // a B with no write outstanding (slave protocol error, or a late B after a
  // bridge-only reset) is accepted and ignored: wr_out must not wrap
  assign b_fire       = m_axi_bvalid && m_axi_bready && (wr_out != '0);
  assign wr_out_nxt   = wr_out + WOW'(wr_acc) - WOW'(b_fire);

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      wr_out        <= '0;
      aw_v          <= 1'b0;
      w_v           <= 1'b0;
      m_axi_awaddr  <= '0;
      m_axi_awprot  <= 3'b010;
      m_axi_awcache <= 4'h0;
      m_axi_wdata   <= '0;
      m_axi_wstrb   <= '0;
    end else begin
      wr_out <= wr_out_nxt;
      if (wr_acc) begin
        aw_v          <= 1'b1;
        w_v           <= 1'b1;
        m_axi_awaddr  <= ((ib_base & ~OFS_MASK) | (tgt_wr_addr & OFS_MASK)) & 32'hFFFF_FFFC;
        m_axi_awprot  <= ib_prot;
        m_axi_awcache <= ib_cache;
        m_axi_wdata   <= tgt_wr_data;
        m_axi_wstrb   <= tgt_wr_be;
      end else begin
        if (aw_fire) aw_v <= 1'b0;
        if (w_fire)  w_v  <= 1'b0;
      end
    end
  end

  // addresses of the writes waiting for B (error record; B is in AW order)
  pcie_tl_fifo #(.WIDTH(32), .DEPTH(WQ_D)) u_wq (
    .clk(clk), .rst_n(rst_n), .clr(1'b0),
    .wr_en(wr_acc), .din(((ib_base & ~OFS_MASK) | (tgt_wr_addr & OFS_MASK)) & 32'hFFFF_FFFC),
    .full(wq_full_unused),
    .rd_en(b_fire), .dout(wq_addr), .empty(wq_empty_unused), .count(wq_cnt_unused)
  );

  assign m_axi_awid    = '0;
  assign m_axi_awlen   = 8'd0;
  assign m_axi_awsize  = 3'd2;
  assign m_axi_awburst = AXI_BURST_INCR;
  assign m_axi_awlock  = 1'b0;
  assign m_axi_awqos   = 4'd0;
  assign m_axi_awvalid = aw_v;
  assign m_axi_wlast   = 1'b1;
  assign m_axi_wvalid  = w_v;
  assign m_axi_bready  = 1'b1;

  // ===========================================================================
  // Reads (7.4): rule IB-1, AR stage, return source queue
  // ===========================================================================
  logic            rd_hs, rd_valid_q, rd_rise, rd_armed;
  logic [WOW-1:0]  wr_ahead;
  logic            ar_v, ar_fire, r_hs, r_fire;
  logic [RIW:0]    rd_out;                       // = return source queue occupancy
  logic [RIW:0]    ar_pend;                      // AR handshaken, R not yet received
  logic [RIW-1:0]  sq_wp, sq_rp, sq_rp_nxt;
  logic            sq_syn  [IB_RD_MAX];
  logic [31:0]     sq_addr [IB_RD_MAX];
  logic            sq_has, sq_head_syn, sq_pop, nh_syn;
  logic [RIW:0]    rd_out_nxt, rd_keep;
  logic [31:0]     rd_axi_addr;

  assign rd_hs        = tgt_rd_valid && tgt_rd_ready;
  assign rd_rise      = tgt_rd_valid && !rd_valid_q;
  // the AR stage may be refilled in the cycle it drains (11.3: 1 DW / cycle)
  assign tgt_rd_ready = rd_armed && (wr_ahead == '0) && (rd_out < RD_MAX_L) && (!ar_v || m_axi_arready);
  assign ar_fire      = m_axi_arvalid && m_axi_arready;
  assign r_hs         = m_axi_rvalid && m_axi_rready;
  // an R with no AR outstanding (slave protocol error) is accepted and ignored;
  // ARs are issued in queue order, so an outstanding AR belongs to the head
  assign r_fire       = r_hs && (ar_pend != '0);
  assign rd_axi_addr  = ((ib_base & ~OFS_MASK) | (tgt_rd_addr & OFS_MASK)) & 32'hFFFF_FFFC;

  assign sq_has       = (rd_out != '0);
  assign sq_head_syn  = sq_syn[sq_rp];
  // exactly one tgt_rdata_valid per accepted tgt_rd, in order, at most one per cycle
  assign sq_pop       = sq_has && (sq_head_syn || r_fire);
  assign tgt_rdata_valid = sq_pop;
  assign tgt_rdata    = (sq_head_syn || (m_axi_rresp != AXI_RESP_OKAY)) ? ib_err_rdata : m_axi_rdata;

  assign rd_out_nxt   = rd_out + (RIW+1)'(rd_hs) - (RIW+1)'(sq_pop);
  assign rd_keep      = rd_out - (RIW+1)'(sq_pop);       // entries already queued that stay
  assign sq_rp_nxt    = sq_rp + RIW'(sq_pop);
  assign nh_syn       = (rd_keep == '0) ? !ib_en : sq_syn[sq_rp_nxt];

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      rd_valid_q    <= 1'b0;
      rd_armed      <= 1'b0;
      wr_ahead      <= '0;
      ar_v          <= 1'b0;
      m_axi_araddr  <= '0;
      m_axi_arprot  <= 3'b010;
      m_axi_arcache <= 4'h0;
      rd_out        <= '0;
      ar_pend       <= '0;
      sq_wp         <= '0;
      sq_rp         <= '0;
      m_axi_rready  <= 1'b1;
      for (int i = 0; i < IB_RD_MAX; i++) begin
        sq_syn[i]  <= 1'b0;
        sq_addr[i] <= '0;
      end
    end else begin
      rd_valid_q <= tgt_rd_valid;
      // snapshot of the writes accepted before this read chunk appeared
      if (!tgt_rd_valid) rd_armed <= 1'b0;
      else if (rd_rise)  rd_armed <= 1'b1;
      if (rd_rise)                        wr_ahead <= wr_out_nxt;
      else if (b_fire && wr_ahead != '0)  wr_ahead <= wr_ahead - 1'b1;

      rd_out  <= rd_out_nxt;
      ar_pend <= ar_pend + (RIW+1)'(ar_fire) - (RIW+1)'(r_fire);
      sq_rp   <= sq_rp_nxt;
      if (rd_hs) begin
        sq_syn[sq_wp]  <= !ib_en;
        sq_addr[sq_wp] <= rd_axi_addr;
        sq_wp          <= sq_wp + 1'b1;
      end
      if (rd_hs && ib_en) begin
        ar_v          <= 1'b1;
        m_axi_araddr  <= rd_axi_addr;
        m_axi_arprot  <= ib_prot;
        m_axi_arcache <= ib_cache;
      end else if (ar_fire) begin
        ar_v <= 1'b0;
      end
      // rready (flop): 0 while the next head is a synthesized response
      m_axi_rready <= !((rd_out_nxt != '0) && nh_syn);
    end
  end

  assign m_axi_arid    = '0;
  assign m_axi_arlen   = 8'd0;
  assign m_axi_arsize  = 3'd2;
  assign m_axi_arburst = AXI_BURST_INCR;
  assign m_axi_arlock  = 1'b0;
  assign m_axi_arqos   = 4'd0;
  assign m_axi_arvalid = ar_v;

  // ===========================================================================
  // Events, error record, counters
  // ===========================================================================
  logic rd_err;
  assign rd_err      = sq_has && !sq_head_syn && r_fire && (m_axi_rresp != AXI_RESP_OKAY);
  assign ev_wr_err   = b_fire && (m_axi_bresp != AXI_RESP_OKAY);
  assign ev_rd_err   = rd_err;
  assign ev_disabled = (wr_hs || rd_hs) && !ib_en;

  // write error first when both happen in the same cycle
  always_comb begin
    err_valid    = 1'b0;
    err_is_write = 1'b0;
    err_resp     = '0;
    err_addr     = '0;
    if (ev_wr_err) begin
      err_valid    = 1'b1;
      err_is_write = 1'b1;
      err_resp     = m_axi_bresp;
      err_addr     = wq_addr;
    end else if (rd_err) begin
      err_valid    = 1'b1;
      err_resp     = m_axi_rresp;
      err_addr     = sq_addr[sq_rp];
    end
  end

  assign cnt_wr = aw_fire;
  assign cnt_rd = ar_fire;
  assign idle   = (wr_out == '0) && (rd_out == '0) && !aw_v && !w_v && !ar_v;

  // bid / rid / rlast are not checked (single-beat transactions, ID 0)
  logic unused_ok;
  assign unused_ok = &{1'b0, m_axi_bid, m_axi_rid, m_axi_rlast, wq_full_unused, wq_empty_unused,
                       wq_cnt_unused};

endmodule : pcie_axi_ib
