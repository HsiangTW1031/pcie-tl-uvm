// =============================================================================
// pcie_axi_pkg.sv
// Stage 2 AXI bridge (pcie_tl_axi_top) - common definitions
//
//   * AXI response / burst encodings
//   * WSTRB classification and legal-lane mask (docs/stage2_axi_bridge.md 5.3)
//   * outbound write segment descriptor
//   * APB register offsets, INT_STATUS bit numbers, OB_ERR_INFO codes (section 10)
// =============================================================================
// Constants are shared by all bridge modules and the testbench; not every one
// is used by every compilation unit.
/* verilator lint_off UNUSEDPARAM */
package pcie_axi_pkg;

  // ---------------------------------------------------------------------------
  // AXI encodings
  // ---------------------------------------------------------------------------
  localparam logic [1:0] AXI_RESP_OKAY   = 2'b00;
  localparam logic [1:0] AXI_RESP_EXOKAY = 2'b01;   // never returned by the bridge
  localparam logic [1:0] AXI_RESP_SLVERR = 2'b10;
  localparam logic [1:0] AXI_RESP_DECERR = 2'b11;

  localparam logic [1:0] AXI_BURST_FIXED = 2'b00;
  localparam logic [1:0] AXI_BURST_INCR  = 2'b01;
  localparam logic [1:0] AXI_BURST_WRAP  = 2'b10;

  // ---------------------------------------------------------------------------
  // Outbound request check result (5.2 / 6.2 items 1-5)
  // ---------------------------------------------------------------------------
  localparam logic [1:0] OB_REJ_NONE  = 2'd0;
  localparam logic [1:0] OB_REJ_UNSUP = 2'd1;       // OB_EN=0, burst, size, 4KB  -> SLVERR
  localparam logic [1:0] OB_REJ_MISS  = 2'd2;       // ATU miss                    -> DECERR

  // ---------------------------------------------------------------------------
  // WSTRB classes (5.3)
  // ---------------------------------------------------------------------------
  typedef enum logic [2:0] {
    SC_ZERO   = 3'd0,   // 0000                 : DW not written
    SC_FULL   = 3'd1,   // 1111                 : whole DW
    SC_HEAD   = 3'd2,   // 1110 / 1100 / 1000   : only the first DW of a segment
    SC_TAIL   = 3'd3,   // 0111 / 0011 / 0001   : only the last DW of a segment
    SC_SPARSE = 3'd4    // everything else      : 1-DW MWr of its own
  } strb_class_e;

  function automatic strb_class_e strb_class(input logic [3:0] s);
    case (s)
      4'b0000:                   return SC_ZERO;
      4'b1111:                   return SC_FULL;
      4'b1110, 4'b1100, 4'b1000: return SC_HEAD;
      4'b0111, 4'b0011, 4'b0001: return SC_TAIL;
      default:                   return SC_SPARSE;
    endcase
  endfunction

  // Byte lanes covered by the first beat of a burst:
  //   lo = addr[1:0];  hi = addr[1:0] | ((1 << size) - 1);  lanes lo..hi
  // Only size 0..2 are meaningful (size > 2 is rejected before any beat is used).
  function automatic logic [3:0] lane_mask(input logic [1:0] lo, input logic [2:0] size);
    logic [1:0] hi;
    logic [3:0] m;
    case (size)
      3'd0:    hi = lo;
      3'd1:    hi = lo | 2'b01;
      default: hi = 2'b11;
    endcase
    for (int i = 0; i < 4; i++)
      m[i] = (i >= int'(lo)) && (i <= int'(hi));
    return m;
  endfunction

  // MRRS / MPS encoding -> DW (6, 7 treated as 4096B)
  function automatic logic [10:0] size_enc_to_dw(input logic [2:0] enc);
    case (enc)
      3'd0:    return 11'd32;
      3'd1:    return 11'd64;
      3'd2:    return 11'd128;
      3'd3:    return 11'd256;
      3'd4:    return 11'd512;
      default: return 11'd1024;
    endcase
  endfunction

  // ---------------------------------------------------------------------------
  // Outbound write segment descriptor (ob_wr -> ob_arb)
  //   len = 0 : no-data entry, only carries the end of a burst (eob) so that the
  //             B response keeps its place in the AW order (rejected bursts,
  //             bursts whose last beat writes nothing).
  // ---------------------------------------------------------------------------
  typedef struct packed {
    logic [61:0] dw_addr;     // PCIe address [63:2] of the first DW
    logic [10:0] len;         // DW count (0 = no-data entry)
    logic [3:0]  fbe;
    logic [3:0]  lbe;         // 0 when len == 1
    logic        eob;         // last entry of its burst: B is produced when it is done
  } ob_wseg_t;

  // ---------------------------------------------------------------------------
  // APB register map (section 10)
  // ---------------------------------------------------------------------------
  localparam logic [11:0] REG_ID              = 12'h000;
  localparam logic [11:0] REG_VERSION         = 12'h004;
  localparam logic [11:0] REG_CTRL            = 12'h008;
  localparam logic [11:0] REG_STATUS          = 12'h00C;
  localparam logic [11:0] REG_INT_STATUS      = 12'h010;
  localparam logic [11:0] REG_INT_ENABLE      = 12'h014;
  localparam logic [11:0] REG_OB_ERR_ADDR     = 12'h018;
  localparam logic [11:0] REG_OB_ERR_INFO     = 12'h01C;
  localparam logic [11:0] REG_IB_ERR_ADDR     = 12'h020;
  localparam logic [11:0] REG_IB_ERR_INFO     = 12'h024;
  localparam logic [11:0] REG_IB_BASE         = 12'h028;
  localparam logic [11:0] REG_IB_ERR_RDATA    = 12'h02C;
  localparam logic [11:0] REG_IB_AXI_ATTR     = 12'h030;
  localparam logic [11:0] REG_CNT_OB_WR_BURST = 12'h040;
  localparam logic [11:0] REG_CNT_OB_MWR      = 12'h044;
  localparam logic [11:0] REG_CNT_OB_RD_BURST = 12'h048;
  localparam logic [11:0] REG_CNT_OB_MRD      = 12'h04C;
  localparam logic [11:0] REG_CNT_OB_CPL      = 12'h050;
  localparam logic [11:0] REG_CNT_IB_WR       = 12'h054;
  localparam logic [11:0] REG_CNT_IB_RD       = 12'h058;
  localparam logic [11:0] REG_CNT_ERR         = 12'h05C;
  // ATU window n: REG_ATU_BASE + REG_ATU_STRIDE * n + offset
  localparam logic [11:0] REG_ATU_BASE        = 12'h100;
  localparam logic [11:0] REG_ATU_STRIDE      = 12'h020;
  localparam logic [11:0] ATU_CTRL            = 12'h000;
  localparam logic [11:0] ATU_AXI_BASE        = 12'h004;
  localparam logic [11:0] ATU_AXI_LIMIT       = 12'h008;
  localparam logic [11:0] ATU_PCIE_BASE_LO    = 12'h00C;
  localparam logic [11:0] ATU_PCIE_BASE_HI    = 12'h010;

  localparam logic [31:0] BRIDGE_ID           = 32'h5043_4158;   // "PCAX"
  localparam logic [31:0] BRIDGE_VERSION      = 32'h0002_0000;   // stage 2, version 0

  // CTRL fields
  localparam int CTRL_OB_EN   = 0;
  localparam int CTRL_IB_EN   = 1;
  localparam int CTRL_MRRS_LO = 8;     // [10:8]
  localparam int CTRL_CNT_CLR = 31;    // W1S

  // ---------------------------------------------------------------------------
  // INT_STATUS / INT_ENABLE bits (10.2)
  // ---------------------------------------------------------------------------
  localparam int INT_W               = 22;
  localparam int INT_LINK_DOWN       = 0;
  localparam int INT_LINK_UP         = 1;
  localparam int INT_OB_UNSUP        = 2;
  localparam int INT_OB_WR_ATU_MISS  = 3;
  localparam int INT_OB_RD_ATU_MISS  = 4;
  localparam int INT_OB_WR_NOT_READY = 5;
  localparam int INT_OB_RD_NOT_READY = 6;
  localparam int INT_OB_RD_UR        = 7;
  localparam int INT_OB_RD_CA        = 8;
  localparam int INT_OB_RD_POISON    = 9;
  localparam int INT_OB_RD_CTO       = 10;
  localparam int INT_OB_RD_LINK_ABORT= 11;
  localparam int INT_OB_RD_CPL_ERR   = 12;
  localparam int INT_IB_WR_ERR       = 13;
  localparam int INT_IB_RD_ERR       = 14;
  localparam int INT_IB_DISABLED     = 15;
  localparam int INT_TL_MALFORMED    = 16;
  localparam int INT_TL_UR           = 17;
  localparam int INT_TL_UNEXP_CPL    = 18;
  localparam int INT_TL_POISONED     = 19;
  localparam int INT_TL_CPL_TIMEOUT  = 20;
  localparam int INT_OB_AXI_PROTO    = 21;

  // ---------------------------------------------------------------------------
  // OB_ERR_INFO.CODE
  // ---------------------------------------------------------------------------
  localparam logic [3:0] OB_ERR_UNSUP      = 4'd1;
  localparam logic [3:0] OB_ERR_ATU_MISS   = 4'd2;
  localparam logic [3:0] OB_ERR_NOT_READY  = 4'd3;
  localparam logic [3:0] OB_ERR_UR         = 4'd4;
  localparam logic [3:0] OB_ERR_CA         = 4'd5;
  localparam logic [3:0] OB_ERR_POISON     = 4'd6;
  localparam logic [3:0] OB_ERR_CTO        = 4'd7;
  localparam logic [3:0] OB_ERR_LINK_ABORT = 4'd8;
  localparam logic [3:0] OB_ERR_CPL_ERR    = 4'd9;

endpackage : pcie_axi_pkg
/* verilator lint_on UNUSEDPARAM */
