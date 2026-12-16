// =============================================================================
// pcie_req_if.sv
// Application requester interface: requests, write data, completions.
// =============================================================================
interface pcie_req_if (input logic clk, input logic rst_n);

  // Mirror of the link state (driven by tb_top). Link down flushes the DUT,
  // so stalled transfers may legally vanish: the stability checks are off.
  logic        link_up;

  // request
  logic        req_valid;
  logic        req_ready;
  logic        req_wr;
  logic [63:0] req_addr;
  logic [10:0] req_len;
  logic [3:0]  req_first_be;
  logic [3:0]  req_last_be;
  logic [4:0]  req_tag;

  // write data
  logic        wd_valid;
  logic        wd_ready;
  logic [31:0] wd_data;
  logic        wd_last;

  // completion
  logic        cpl_valid;
  logic        cpl_ready;
  logic [31:0] cpl_data;
  logic        cpl_sop;
  logic        cpl_eop;
  logic        cpl_last;
  logic [4:0]  cpl_tag;
  logic [2:0]  cpl_status;
  logic [12:0] cpl_byte_count;
  logic [6:0]  cpl_lower_addr;
  logic        cpl_poisoned;
  // completion timeout
  logic        cto_valid;
  logic [4:0]  cto_tag;

  clocking drv_cb @(posedge clk);
    default input #1step output #1;
    output req_valid, req_wr, req_addr, req_len, req_first_be, req_last_be;
    input  req_ready, req_tag;
    output wd_valid, wd_data, wd_last;
    input  wd_ready;
    output cpl_ready;
    input  cpl_valid;
  endclocking

  clocking mon_cb @(posedge clk);
    default input #1step;
    input req_valid, req_ready, req_wr, req_addr, req_len, req_first_be, req_last_be, req_tag;
    input wd_valid, wd_ready, wd_data, wd_last;
    input cpl_valid, cpl_ready, cpl_data, cpl_sop, cpl_eop, cpl_last, cpl_tag,
          cpl_status, cpl_byte_count, cpl_lower_addr, cpl_poisoned, cto_valid, cto_tag;
  endclocking

  modport drv_mp (clocking drv_cb, input clk, input rst_n);
  modport mon_mp (clocking mon_cb, input clk, input rst_n);

`ifndef PCIE_NO_SVA
  a_cpl_stable: assert property (@(posedge clk) disable iff (!rst_n || !link_up)
      (cpl_valid && !cpl_ready) |=> (cpl_valid && $stable({cpl_data, cpl_sop, cpl_eop, cpl_last, cpl_tag, cpl_status})))
    else $error("[SVA] completion stream changed while stalled");

  a_cpl_last_on_eop: assert property (@(posedge clk) disable iff (!rst_n)
      (cpl_valid && cpl_last) |-> cpl_eop)
    else $error("[SVA] cpl_last without cpl_eop");

  a_cpl_no_x: assert property (@(posedge clk) disable iff (!rst_n)
      cpl_valid |-> !$isunknown({cpl_data, cpl_sop, cpl_eop, cpl_last, cpl_tag, cpl_status}))
    else $error("[SVA] X on completion stream");
`endif

endinterface : pcie_req_if
