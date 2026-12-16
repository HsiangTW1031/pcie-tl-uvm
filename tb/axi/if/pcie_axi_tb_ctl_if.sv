// =============================================================================
// pcie_axi_tb_ctl_if.sv
// Testbench control of tb_axi_top (not a DUT interface)
//   rst_req_n   : 0 = assert rst_n in the middle of the test (AX-48). Drive it
//                 through drv_cb so that the reset is released synchronously
//                 to clk (3.3: rst_n must be released synchronously)
//   mrrs_expect : 1 = the negative test AX-47 expects the D-01 MRd length
//                 assertion of pcie_axi_tl_chk to fail: failures are counted
//                 (n_mrrs_viol) instead of being reported with $error
//   n_mrrs_viol : failures of that assertion so far (copied by tb_axi_top)
//   n_set_clr   : cycles with an INT_STATUS event and a W1C of the same bit
//                 (pcie_axi_regs_chk, copied by tb_axi_top; AX-44)
// =============================================================================
interface pcie_axi_tb_ctl_if (input logic clk);
  logic        rst_req_n   = 1'b1;
  logic        mrrs_expect = 1'b0;
  int unsigned n_mrrs_viol;
  int unsigned n_set_clr;

  clocking drv_cb @(posedge clk);
    default output #1;
    output rst_req_n;
  endclocking
endinterface : pcie_axi_tb_ctl_if
