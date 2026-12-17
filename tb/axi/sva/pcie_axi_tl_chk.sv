// =============================================================================
// pcie_axi_tl_chk.sv
// Bridge obligations on the pcie_tl_top application interface
// (docs/stage2_axi_bridge.md 12.5, decision D-01 (a)).
//
// Bound into pcie_tl_top (TB only, the RTL is unchanged):
//
//   bind pcie_tl_top pcie_axi_tl_chk u_axi_tl_chk (
//     .clk, .rst_n, .link_up, .bus_master_en, .mps, .mrrs,
//     .req_valid, .req_ready, .req_wr, .req_addr, .req_len, .req_first_be, .req_last_be,
//     .wd_valid, .wd_ready, .wd_last, .cpl_ready,
//     .tgt_rd_valid, .tgt_rd_ready, .tgt_rdata_valid);
//
// mps / mrrs / bus_master_en are the internal Device Control / Command values
// of pcie_tl_top (decoded by pcie_tl_cfg_space). mrrs is not visible on any
// port (G-06): the MRd length check below is the D-01 check that CTRL.MRRS was
// programmed no larger than the Host's Max_Read_Request_Size.
//
// Counting checks use small counters; only |->, |=>, $stable are used (12.9).
// =============================================================================
module pcie_axi_tl_chk (
  input logic        clk,
  input logic        rst_n,
  input logic        link_up,
  input logic        bus_master_en,
  input logic [2:0]  mps,
  input logic [2:0]  mrrs,
  input logic        req_valid,
  input logic        req_ready,
  input logic        req_wr,
  input logic [63:0] req_addr,
  input logic [10:0] req_len,
  input logic [3:0]  req_first_be,
  input logic [3:0]  req_last_be,
  input logic        wd_valid,
  input logic        wd_ready,
  input logic        wd_last,
  input logic        cpl_ready,
  input logic        tgt_rd_valid,
  input logic        tgt_rd_ready,
  input logic        tgt_rdata_valid
);

  // size encoding -> DW (MPS / MRRS; 6, 7 are reserved, treated as 4096B)
  function automatic logic [11:0] enc_dw(input logic [2:0] e);
    case (e)
      3'd0:    return 12'd32;
      3'd1:    return 12'd64;
      3'd2:    return 12'd128;
      3'd3:    return 12'd256;
      3'd4:    return 12'd512;
      default: return 12'd1024;
    endcase
  endfunction

  // AX-47 (negative test): set by the testbench top, see a_mrd_len_mrrs
  logic        mrrs_expect = 1'b0;
  int unsigned n_mrrs_viol = 0;

  // DWs of MWr payload still owed after the last MWr header handshake
  logic [11:0] wd_rem;
  // tgt_rd handshakes not yet answered by tgt_rdata_valid
  logic [15:0] rd_cnt;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      wd_rem <= '0;
      rd_cnt <= '0;
    end else begin
      if (req_valid && req_ready && req_wr) wd_rem <= {1'b0, req_len};
      else if (wd_valid && wd_ready)        wd_rem <= wd_rem - 12'd1;
      rd_cnt <= rd_cnt + ((tgt_rd_valid && tgt_rd_ready) ? 16'd1 : 16'd0)
                       - (tgt_rdata_valid ? 16'd1 : 16'd0);
    end
  end

`ifndef PCIE_NO_SVA
  // ---- request contents ----
  a_mwr_len: assert property (@(posedge clk) disable iff (!rst_n)
      (req_valid && req_wr) |-> ((req_len != 11'd0) && ({1'b0, req_len} <= enc_dw(mps))))
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] MWr req_len %0d outside 1..%0d (MPS)", req_len, enc_dw(mps)); end

  // D-01: CTRL.MRRS must not exceed the Host's Device Control MRRS.
  // The negative test AX-47 sets mrrs_expect (hierarchical write from the TB
  // top): the assertion is then disabled and the violations are counted in
  // n_mrrs_viol by the always block below instead. Counting inside the
  // assertion's action block is not enough: VCS prints its own failure report
  // ("Offending ...") for every failing attempt, even when the action block
  // prints nothing, and the regress flow treats that as an SVA failure.
  a_mrd_len_mrrs: assert property (@(posedge clk) disable iff (!rst_n || mrrs_expect)
      (req_valid && !req_wr) |-> ((req_len != 11'd0) && ({1'b0, req_len} <= enc_dw(mrrs))))
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] MRd req_len %0d exceeds the Device Control MRRS (%0d DW)", req_len, enc_dw(mrrs)); end

  // same condition and the same sampled values as a_mrd_len_mrrs
  always @(posedge clk) begin : cnt_mrrs_viol
    logic [10:0] s_len;
    s_len = $sampled(req_len);
    if (rst_n && mrrs_expect && $sampled(req_valid) && !$sampled(req_wr) &&
        !((s_len != 11'd0) && ({1'b0, s_len} <= enc_dw($sampled(mrrs)))))
      n_mrrs_viol++;
  end

  a_no_4k_cross: assert property (@(posedge clk) disable iff (!rst_n)
      req_valid |-> (({2'b00, req_addr[11:2]} + {1'b0, req_len}) <= 12'd1024))
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] request crosses a 4KB boundary: addr %h len %0d", req_addr, req_len); end

  a_mwr_be: assert property (@(posedge clk) disable iff (!rst_n)
      (req_valid && req_wr && (req_len >= 11'd2)) |->
        ((req_first_be inside {4'hF, 4'hE, 4'hC, 4'h8}) &&
         (req_last_be  inside {4'hF, 4'h7, 4'h3, 4'h1})))
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] MWr Length %0d with First BE %b / Last BE %b", req_len, req_first_be, req_last_be); end

  // ---- valid/ready rule of the TL interface (withdrawal only on link / BME loss) ----
  a_req_stable: assert property (@(posedge clk) disable iff (!rst_n)
      (req_valid && !req_ready && link_up && bus_master_en) |=>
        (!(link_up && bus_master_en) ||
         (req_valid && $stable({req_wr, req_addr, req_len, req_first_be, req_last_be}))))
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] req_* changed or withdrawn before the handshake"); end

  // ---- MWr payload: exactly req_len wd beats after the header, none before ----
  a_wd_after_hdr: assert property (@(posedge clk) disable iff (!rst_n)
      wd_valid |-> (wd_rem != 12'd0))
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] wd_valid without an outstanding MWr header"); end

  a_wd_last: assert property (@(posedge clk) disable iff (!rst_n)
      wd_valid |-> (wd_last == (wd_rem == 12'd1)))
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] wd_last on the wrong beat (%0d DW owed)", wd_rem); end

  a_hdr_after_payload: assert property (@(posedge clk) disable iff (!rst_n)
      (req_valid && req_ready && req_wr) |-> (wd_rem == 12'd0))
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] MWr header accepted before the previous payload was complete"); end

  // ---- completion / target read side ----
  a_cpl_ready: assert property (@(posedge clk) disable iff (!rst_n)
      cpl_ready)
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] cpl_ready must be constant 1"); end

  a_rdata_count: assert property (@(posedge clk) disable iff (!rst_n)
      tgt_rdata_valid |-> (rd_cnt != 16'd0))
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] more tgt_rdata_valid than accepted tgt_rd"); end
`endif

endmodule : pcie_axi_tl_chk
