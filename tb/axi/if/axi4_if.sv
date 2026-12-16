// =============================================================================
// axi4_if.sv
// AXI4 interface shared by both bridge ports (docs/stage2_axi_bridge.md 12.3 / 12.5)
//   s_if : S_AXI of pcie_tl_axi_top, driven by axi4_master_agent (mst_cb)
//   m_if : M_AXI of pcie_tl_axi_top, answered by axi4_slave_agent  (slv_cb)
//
// The ID fields are AXI_ID_MAX_W (16) bits wide so that the UVM classes need no
// parameterised virtual interface; tb_axi_top connects the low S_AXI_ID_W /
// M_AXI_ID_W bits and ties the rest to 0. Data width is fixed at 32 bits (D-03).
//
// Protocol assertions (12.5), all under `ifndef PCIE_NO_SVA:
//   * VALID && !READY -> next cycle VALID still 1 and the payload unchanged (5 channels)
//   * no X on a payload while VALID; VALID / READY never X after reset
//   * every VALID is 0 during reset and at the first rising edge after reset
//   * master-side legality (compiled out with `define AXI_ALLOW_ILLEGAL, or
//     switched off at run time with master_chk_en = 0):
//       AxBURST != 2'b11, AxSIZE <= 2, the burst does not cross 4KB (4.2)
//     The WSTRB lane rule and the WLAST position need per-burst state and are
//     checked in axi4_monitor (12.5 / 12.9: counting checks live in classes).
// =============================================================================
interface axi4_if (input logic clk, input logic rst_n);

  localparam int ID_W = 16;          // AXI_ID_MAX_W

  // write address
  logic [ID_W-1:0] awid;
  logic [31:0]     awaddr;
  logic [7:0]      awlen;
  logic [2:0]      awsize;
  logic [1:0]      awburst;
  logic            awlock;
  logic [3:0]      awcache;
  logic [2:0]      awprot;
  logic [3:0]      awqos;
  logic            awvalid;
  logic            awready;
  // write data
  logic [31:0]     wdata;
  logic [3:0]      wstrb;
  logic            wlast;
  logic            wvalid;
  logic            wready;
  // write response
  logic [ID_W-1:0] bid;
  logic [1:0]      bresp;
  logic            bvalid;
  logic            bready;
  // read address
  logic [ID_W-1:0] arid;
  logic [31:0]     araddr;
  logic [7:0]      arlen;
  logic [2:0]      arsize;
  logic [1:0]      arburst;
  logic            arlock;
  logic [3:0]      arcache;
  logic [2:0]      arprot;
  logic [3:0]      arqos;
  logic            arvalid;
  logic            arready;
  // read data
  logic [ID_W-1:0] rid;
  logic [31:0]     rdata;
  logic [1:0]      rresp;
  logic            rlast;
  logic            rvalid;
  logic            rready;

  // run-time switch of the master-side legality assertions (error-injection tests)
  bit master_chk_en = 1'b1;

  // ---------------------------------------------------------------------------
  // Clocking blocks
  // ---------------------------------------------------------------------------
  clocking mst_cb @(posedge clk);
    default input #1step output #1;
    output awid, awaddr, awlen, awsize, awburst, awlock, awcache, awprot, awqos, awvalid;
    input  awready;
    output wdata, wstrb, wlast, wvalid;
    input  wready;
    input  bid, bresp, bvalid;
    output bready;
    output arid, araddr, arlen, arsize, arburst, arlock, arcache, arprot, arqos, arvalid;
    input  arready;
    input  rid, rdata, rresp, rlast, rvalid;
    output rready;
  endclocking

  clocking slv_cb @(posedge clk);
    default input #1step output #1;
    input  awid, awaddr, awlen, awsize, awburst, awlock, awcache, awprot, awqos, awvalid;
    output awready;
    input  wdata, wstrb, wlast, wvalid;
    output wready;
    output bid, bresp, bvalid;
    input  bready;
    input  arid, araddr, arlen, arsize, arburst, arlock, arcache, arprot, arqos, arvalid;
    output arready;
    output rid, rdata, rresp, rlast, rvalid;
    input  rready;
  endclocking

  clocking mon_cb @(posedge clk);
    default input #1step;
    input awid, awaddr, awlen, awsize, awburst, awlock, awcache, awprot, awqos, awvalid, awready;
    input wdata, wstrb, wlast, wvalid, wready;
    input bid, bresp, bvalid, bready;
    input arid, araddr, arlen, arsize, arburst, arlock, arcache, arprot, arqos, arvalid, arready;
    input rid, rdata, rresp, rlast, rvalid, rready;
  endclocking

  modport mst_mp (clocking mst_cb, input clk, input rst_n);
  modport slv_mp (clocking slv_cb, input clk, input rst_n);
  modport mon_mp (clocking mon_cb, input clk, input rst_n);

  // ---------------------------------------------------------------------------
  // Protocol assertions
  // ---------------------------------------------------------------------------
`ifndef PCIE_NO_SVA
  // ---- VALID && !READY: VALID stays and the payload is stable ----
  a_aw_stable: assert property (@(posedge clk) disable iff (!rst_n)
      (awvalid && !awready) |=> (awvalid && $stable({awid, awaddr, awlen, awsize, awburst,
                                                     awlock, awcache, awprot, awqos})))
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] AXI AW changed / dropped before AWREADY"); end

  a_w_stable: assert property (@(posedge clk) disable iff (!rst_n)
      (wvalid && !wready) |=> (wvalid && $stable({wdata, wstrb, wlast})))
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] AXI W changed / dropped before WREADY"); end

  a_b_stable: assert property (@(posedge clk) disable iff (!rst_n)
      (bvalid && !bready) |=> (bvalid && $stable({bid, bresp})))
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] AXI B changed / dropped before BREADY"); end

  a_ar_stable: assert property (@(posedge clk) disable iff (!rst_n)
      (arvalid && !arready) |=> (arvalid && $stable({arid, araddr, arlen, arsize, arburst,
                                                     arlock, arcache, arprot, arqos})))
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] AXI AR changed / dropped before ARREADY"); end

  a_r_stable: assert property (@(posedge clk) disable iff (!rst_n)
      (rvalid && !rready) |=> (rvalid && $stable({rid, rdata, rresp, rlast})))
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] AXI R changed / dropped before RREADY"); end

  // ---- no X on a payload while VALID ----
  a_aw_no_x: assert property (@(posedge clk) disable iff (!rst_n)
      awvalid |-> !$isunknown({awid, awaddr, awlen, awsize, awburst, awlock, awcache, awprot, awqos}))
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] X on AXI AW payload"); end
  a_w_no_x: assert property (@(posedge clk) disable iff (!rst_n)
      wvalid |-> !$isunknown({wdata, wstrb, wlast}))
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] X on AXI W payload"); end
  a_b_no_x: assert property (@(posedge clk) disable iff (!rst_n)
      bvalid |-> !$isunknown({bid, bresp}))
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] X on AXI B payload"); end
  a_ar_no_x: assert property (@(posedge clk) disable iff (!rst_n)
      arvalid |-> !$isunknown({arid, araddr, arlen, arsize, arburst, arlock, arcache, arprot, arqos}))
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] X on AXI AR payload"); end
  a_r_no_x: assert property (@(posedge clk) disable iff (!rst_n)
      rvalid |-> !$isunknown({rid, rdata, rresp, rlast}))
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] X on AXI R payload"); end

  // ---- VALID / READY never X after reset ----
  a_hs_no_x: assert property (@(posedge clk) disable iff (!rst_n)
      !$isunknown({awvalid, awready, wvalid, wready, bvalid, bready, arvalid, arready, rvalid, rready}))
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] X on an AXI VALID / READY"); end

  // ---- reset: every VALID low during reset and at the first edge after it ----
  // (antecedent = "rst_n was low at the previous edge": every reset edge but the
  //  very first one, where the flops may not have seen the reset yet, plus the
  //  first edge after reset)
  a_rst_valid: assert property (@(posedge clk)
      !$past(rst_n) |-> !(awvalid || wvalid || bvalid || arvalid || rvalid))
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] AXI VALID asserted during reset or at the first edge after reset"); end

`ifndef AXI_ALLOW_ILLEGAL
  // ---- master-side legality ----
  a_aw_burst: assert property (@(posedge clk) disable iff (!rst_n || !master_chk_en)
      awvalid |-> (awburst != 2'b11))
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] AWBURST reserved value 2'b11"); end
  a_ar_burst: assert property (@(posedge clk) disable iff (!rst_n || !master_chk_en)
      arvalid |-> (arburst != 2'b11))
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] ARBURST reserved value 2'b11"); end
  a_aw_size: assert property (@(posedge clk) disable iff (!rst_n || !master_chk_en)
      awvalid |-> (awsize <= 3'd2))
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] AWSIZE larger than the 32-bit data bus"); end
  a_ar_size: assert property (@(posedge clk) disable iff (!rst_n || !master_chk_en)
      arvalid |-> (arsize <= 3'd2))
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] ARSIZE larger than the 32-bit data bus"); end
  // INCR burst must not cross 4KB: ((addr & ~(2^size-1)) % 4096) + (len+1) << size <= 4096 (4.2)
  a_aw_4k: assert property (@(posedge clk) disable iff (!rst_n || !master_chk_en)
      (awvalid && awburst == 2'b01 && awsize <= 3'd2) |->
        ((({20'h0, awaddr[11:0]} & ~((32'd1 << awsize) - 32'd1)) + ((32'(awlen) + 32'd1) << awsize)) <= 32'd4096))
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] AXI write burst crosses a 4KB boundary"); end
  a_ar_4k: assert property (@(posedge clk) disable iff (!rst_n || !master_chk_en)
      (arvalid && arburst == 2'b01 && arsize <= 3'd2) |->
        ((({20'h0, araddr[11:0]} & ~((32'd1 << arsize) - 32'd1)) + ((32'(arlen) + 32'd1) << arsize)) <= 32'd4096))
    else begin pcie_axi_sva_pkg::n_fail++; $error("[SVA] AXI read burst crosses a 4KB boundary"); end
`endif
`endif

endinterface : axi4_if
