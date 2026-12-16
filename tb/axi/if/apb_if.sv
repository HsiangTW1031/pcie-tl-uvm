// =============================================================================
// apb_if.sv
// APB4 register port of pcie_tl_axi_top (+ the local irq output)
// (docs/stage2_axi_bridge.md 3.6, 12.3, 12.5)
//
// Assertions (`ifndef PCIE_NO_SVA):
//   * PADDR / PWRITE / PWDATA / PSTRB / PPROT stable while PSEL is held through
//     a transfer (setup -> access, and access with PREADY = 0)
//   * PENABLE only in the second (and later) cycle of a transfer
//   * PSTRB = 0 for a read
//   * PREADY / PSLVERR / PRDATA not X in the access phase
// =============================================================================
interface apb_if (input logic clk, input logic rst_n);

  logic [11:0] paddr;
  logic [2:0]  pprot;
  logic        psel;
  logic        penable;
  logic        pwrite;
  logic [31:0] pwdata;
  logic [3:0]  pstrb;
  logic [31:0] prdata;
  logic        pready;
  logic        pslverr;
  logic        irq;          // pcie_tl_axi_top.irq (observed only)

  clocking drv_cb @(posedge clk);
    default input #1step output #1;
    output paddr, pprot, psel, penable, pwrite, pwdata, pstrb;
    input  prdata, pready, pslverr, irq;
  endclocking

  clocking mon_cb @(posedge clk);
    default input #1step;
    input paddr, pprot, psel, penable, pwrite, pwdata, pstrb, prdata, pready, pslverr, irq;
  endclocking

  modport drv_mp (clocking drv_cb, input clk, input rst_n);
  modport mon_mp (clocking mon_cb, input clk, input rst_n);

`ifndef PCIE_NO_SVA
  // setup phase (PSEL && !PENABLE) is always followed by the access phase of the same transfer
  a_setup_to_access: assert property (@(posedge clk) disable iff (!rst_n)
      (psel && !penable) |=> (psel && penable && $stable({paddr, pwrite, pwdata, pstrb, pprot})))
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] APB setup phase not followed by an access phase with stable controls"); end

  // access phase with wait state: everything held
  a_access_hold: assert property (@(posedge clk) disable iff (!rst_n)
      (psel && penable && !pready) |=> (psel && penable && $stable({paddr, pwrite, pwdata, pstrb, pprot})))
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] APB transfer changed during a wait state"); end

  // PENABLE only in the second cycle of a transfer (never without PSEL, never right after an access)
  a_penable_psel: assert property (@(posedge clk) disable iff (!rst_n)
      penable |-> psel)
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] APB PENABLE without PSEL"); end
  a_penable_second: assert property (@(posedge clk) disable iff (!rst_n)
      (psel && penable && pready) |=> !penable)
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] APB PENABLE not low in the cycle after a completed transfer"); end

  a_read_strb: assert property (@(posedge clk) disable iff (!rst_n)
      (psel && !pwrite) |-> (pstrb == 4'h0))
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] APB read with PSTRB != 0"); end

  a_ctrl_no_x: assert property (@(posedge clk) disable iff (!rst_n)
      !$isunknown({psel, penable}))
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] X on PSEL / PENABLE"); end
  a_setup_no_x: assert property (@(posedge clk) disable iff (!rst_n)
      psel |-> !$isunknown({paddr, pwrite, pprot, pstrb}))
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] X on the APB address / control"); end
  a_resp_no_x: assert property (@(posedge clk) disable iff (!rst_n)
      (psel && penable) |-> !$isunknown({pready, pslverr}))
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] X on PREADY / PSLVERR in the access phase"); end
  a_rdata_no_x: assert property (@(posedge clk) disable iff (!rst_n)
      (psel && penable && pready && !pwrite) |-> !$isunknown(prdata))
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] X on PRDATA"); end
  a_irq_no_x: assert property (@(posedge clk) disable iff (!rst_n)
      !$isunknown(irq))
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] X on irq"); end
`endif

endinterface : apb_if
