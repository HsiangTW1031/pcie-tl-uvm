// =============================================================================
// pcie_tgt_if.sv
// Application target (BAR0) interface + status/error signals of the DUT.
// =============================================================================
interface pcie_tgt_if (input logic clk, input logic rst_n);

  // Mirror of the link state (driven by tb_top). Link down flushes the DUT,
  // so stalled transfers may legally vanish: the stability checks are off.
  logic        link_up;

  logic        wr_valid;
  logic        wr_ready;
  logic [31:0] wr_addr;
  logic [31:0] wr_data;
  logic [3:0]  wr_be;

  logic        rd_valid;
  logic        rd_ready;
  logic [31:0] rd_addr;
  logic        rdata_valid;
  logic [31:0] rdata;

  // status / error
  logic        cfg_mem_en;
  logic        cfg_bus_master_en;
  logic [15:0] cfg_completer_id;
  logic [2:0]  cfg_mps;
  logic        err_malformed;
  logic        err_ur;
  logic        err_unexp_cpl;
  logic        err_poisoned;
  logic        err_cpl_timeout;

  clocking drv_cb @(posedge clk);
    default input #1step output #1;
    input  wr_valid, wr_addr, wr_data, wr_be;
    output wr_ready;
    input  rd_valid, rd_addr;
    output rd_ready;
    output rdata_valid, rdata;
  endclocking

  clocking mon_cb @(posedge clk);
    default input #1step;
    input wr_valid, wr_ready, wr_addr, wr_data, wr_be;
    input rd_valid, rd_ready, rd_addr, rdata_valid, rdata;
    input cfg_mem_en, cfg_bus_master_en, cfg_completer_id, cfg_mps;
    input err_malformed, err_ur, err_unexp_cpl, err_poisoned, err_cpl_timeout;
  endclocking

  modport drv_mp (clocking drv_cb, input clk, input rst_n);
  modport mon_mp (clocking mon_cb, input clk, input rst_n);

`ifndef PCIE_NO_SVA
  a_wr_stable: assert property (@(posedge clk) disable iff (!rst_n || !link_up)
      (wr_valid && !wr_ready) |=> (wr_valid && $stable({wr_addr, wr_data, wr_be})))
    else $error("[SVA] target write changed while stalled");

  a_rd_stable: assert property (@(posedge clk) disable iff (!rst_n || !link_up)
      (rd_valid && !rd_ready) |=> (rd_valid && $stable(rd_addr)))
    else $error("[SVA] target read changed while stalled");

  a_wr_aligned: assert property (@(posedge clk) disable iff (!rst_n)
      wr_valid |-> (wr_addr[1:0] == 2'b00))
    else $error("[SVA] target write address not DW aligned");
`endif

endinterface : pcie_tgt_if
