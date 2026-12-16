// =============================================================================
// pcie_axi_int_chk.sv
// Internal invariants of the bridge (docs/stage2_axi_bridge.md 12.5, last group).
// TB only, bound into the bridge sub-modules:
//
//   bind pcie_axi_ib pcie_axi_ib_chk #(.IB_WR_MAX(IB_WR_MAX), .IB_RD_MAX(IB_RD_MAX))
//     u_ib_chk (.clk, .rst_n, .wr_out, .rd_out, .wr_ahead, .aw_v, .w_v, .m_axi_awready, .m_axi_wready,
//               .tgt_wr_ready, .tgt_rd_valid, .tgt_rd_ready, .tgt_rdata_valid,
//               .sq_head_syn, .m_axi_rready);
//   bind pcie_axi_ob_rd pcie_axi_ob_rd_chk #(.OB_RBUF_DW(OB_RBUF_DW))
//     u_ob_rd_chk (.clk, .rst_n, .rb_used, .cpl_ready);
//   bind pcie_axi_regs pcie_axi_regs_chk u_regs_chk
//     (.clk, .rst_n, .irq, .int_status_q, .int_enable_q, .int_set, .int_clr);
// =============================================================================
// Several checker modules in one file (file plan of 13.2)
/* verilator lint_off DECLFILENAME */

// -----------------------------------------------------------------------------
// pcie_axi_ib: rule IB-1, outstanding limits, return source queue
// -----------------------------------------------------------------------------
module pcie_axi_ib_chk #(
  parameter int IB_WR_MAX = 1,
  parameter int IB_RD_MAX = 8
) (
  input logic                         clk,
  input logic                         rst_n,
  input logic [3:0]                   wr_out,
  input logic [$clog2(IB_RD_MAX):0]   rd_out,
  input logic [3:0]                   wr_ahead,
  input logic                         aw_v,
  input logic                         w_v,
  input logic                         m_axi_awready,
  input logic                         m_axi_wready,
  input logic                         tgt_wr_ready,
  input logic                         tgt_rd_valid,
  input logic                         tgt_rd_ready,
  input logic                         tgt_rdata_valid,
  input logic                         sq_head_syn,
  input logic                         m_axi_rready
);

`ifndef PCIE_NO_SVA
  a_ib1_wr_ahead: assert property (@(posedge clk) disable iff (!rst_n)
      (tgt_rd_valid && tgt_rd_ready) |-> (wr_ahead == 4'd0))
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] tgt_rd accepted while %0d earlier writes wait for B (IB-1)", wr_ahead); end

  a_wr_out_max: assert property (@(posedge clk) disable iff (!rst_n)
      int'(wr_out) <= IB_WR_MAX)
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] wr_out %0d > IB_WR_MAX", wr_out); end

  a_rd_out_max: assert property (@(posedge clk) disable iff (!rst_n)
      int'(rd_out) <= IB_RD_MAX)
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] rd_out %0d > IB_RD_MAX", rd_out); end

  // writes never wait for reads (7.4, O-12); the AW / W stage is refilled in
  // the cycle it drains (11.3, C.5 IB-f)
  a_wr_ready_indep: assert property (@(posedge clk) disable iff (!rst_n)
      ((int'(wr_out) < IB_WR_MAX) && (!aw_v || m_axi_awready) && (!w_v || m_axi_wready)) |-> tgt_wr_ready)
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] tgt_wr_ready low with room for a write"); end

  a_syn_no_rready: assert property (@(posedge clk) disable iff (!rst_n)
      ((rd_out != '0) && sq_head_syn) |-> !m_axi_rready)
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] m_axi_rready high while a synthesized response is at the queue head"); end

  a_rdata_queued: assert property (@(posedge clk) disable iff (!rst_n)
      tgt_rdata_valid |-> (rd_out != '0))
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] tgt_rdata_valid with an empty return source queue"); end
`endif

endmodule : pcie_axi_ib_chk

// -----------------------------------------------------------------------------
// pcie_axi_ob_rd: reorder buffer occupancy, cpl_ready
// -----------------------------------------------------------------------------
module pcie_axi_ob_rd_chk #(
  parameter int OB_RBUF_DW = 512
) (
  input logic                          clk,
  input logic                          rst_n,
  input logic [$clog2(OB_RBUF_DW):0]   rb_used,
  input logic                          cpl_ready
);

`ifndef PCIE_NO_SVA
  a_rbuf_occupancy: assert property (@(posedge clk) disable iff (!rst_n)
      int'(rb_used) <= OB_RBUF_DW)
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] reorder buffer occupancy %0d > OB_RBUF_DW", rb_used); end

  a_cpl_ready_one: assert property (@(posedge clk) disable iff (!rst_n)
      cpl_ready)
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] cpl_ready must be constant 1"); end
`endif

endmodule : pcie_axi_ob_rd_chk

// -----------------------------------------------------------------------------
// pcie_axi_regs: irq = |(INT_STATUS & INT_ENABLE); INT_STATUS set / W1C
// priority (10.2: an event in the cycle of a W1C of its bit is not lost)
// -----------------------------------------------------------------------------
module pcie_axi_regs_chk (
  input logic        clk,
  input logic        rst_n,
  input logic        irq,
  input logic [21:0] int_status_q,
  input logic [21:0] int_enable_q,
  input logic [21:0] int_set,          // event pulses of this cycle
  input logic [21:0] int_clr           // W1C (PWDATA & PSTRB) of this cycle
);

  // cycles with an event and a W1C of the same bit (AX-44 requires some)
  int unsigned n_set_clr = 0;
  always @(posedge clk) if (rst_n && ((int_set & int_clr) != 22'd0)) n_set_clr++;

`ifndef PCIE_NO_SVA
  a_irq: assert property (@(posedge clk) disable iff (!rst_n)
      irq == ((int_status_q & int_enable_q) != 22'd0))
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] irq != |(INT_STATUS & INT_ENABLE)"); end

  a_int_set_wins: assert property (@(posedge clk) disable iff (!rst_n)
      (int_set != 22'd0) |=> ((int_status_q & $past(int_set)) == $past(int_set)))
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] INT_STATUS event lost (bits %06h), set must win over W1C", $past(int_set)); end

  a_int_w1c: assert property (@(posedge clk) disable iff (!rst_n)
      ((int_clr & ~int_set) != 22'd0) |=> ((int_status_q & $past(int_clr & ~int_set)) == 22'd0))
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] INT_STATUS bits %06h not cleared by W1C", $past(int_clr & ~int_set)); end
`endif

endmodule : pcie_axi_regs_chk
/* verilator lint_on DECLFILENAME */
