// =============================================================================
// pcie_tl_pkg.sv
// PCIe Transaction Layer - common definitions
//
// Header DW 格式依照 PCIe Base Spec 的圖示：bit[31:24] 為 Byte 0。
// Payload DW 為 little-endian：位址 A+0 的 byte 在 bit[7:0]，BE[i] 對應 bit[8i+7:8i]。
// =============================================================================
package pcie_tl_pkg;

  // ---------------------------------------------------------------------------
  // Fmt / Type encodings
  // ---------------------------------------------------------------------------
  localparam logic [2:0] FMT_3DW_NODATA = 3'b000;
  localparam logic [2:0] FMT_4DW_NODATA = 3'b001;
  localparam logic [2:0] FMT_3DW_DATA   = 3'b010;
  localparam logic [2:0] FMT_4DW_DATA   = 3'b011;
  localparam logic [2:0] FMT_PREFIX     = 3'b100;

  localparam logic [4:0] TYPE_MEM    = 5'b00000; // MRd / MWr
  localparam logic [4:0] TYPE_MEMLK  = 5'b00001; // MRdLk
  localparam logic [4:0] TYPE_IO     = 5'b00010; // IORd / IOWr
  localparam logic [4:0] TYPE_CFG0   = 5'b00100; // CfgRd0 / CfgWr0
  localparam logic [4:0] TYPE_CFG1   = 5'b00101; // CfgRd1 / CfgWr1
  localparam logic [4:0] TYPE_CPL    = 5'b01010; // Cpl / CplD
  localparam logic [4:0] TYPE_CPLLK  = 5'b01011; // CplLk / CplDLk
  // Message: 5'b10rrr

  // Completion status
  localparam logic [2:0] CPL_SC  = 3'b000; // Successful Completion
  localparam logic [2:0] CPL_UR  = 3'b001; // Unsupported Request
  localparam logic [2:0] CPL_CRS = 3'b010; // Configuration Request Retry Status
  localparam logic [2:0] CPL_CA  = 3'b100; // Completer Abort

  // ---------------------------------------------------------------------------
  // Decoded TLP kind (internal)
  // ---------------------------------------------------------------------------
  typedef enum logic [3:0] {
    K_MRD     = 4'd0,
    K_MWR     = 4'd1,
    K_CFGRD0  = 4'd2,
    K_CFGWR0  = 4'd3,
    K_CPL     = 4'd4,
    K_CPLD    = 4'd5,
    K_MSG     = 4'd6,  // Msg / MsgD  (posted)
    K_NP_UNSUP= 4'd7,  // IO, MRdLk, Cfg1 ... (non-posted, unsupported -> UR)
    K_BAD     = 4'd8   // reserved Fmt/Type -> malformed
  } tlp_kind_e;

  // Non-posted request entry passed from RX to the completer
  typedef struct packed {
    tlp_kind_e   kind;
    logic        ur;          // request already known to be unsupported
    logic [15:0] req_id;
    logic [7:0]  tag;
    logic [2:0]  tc;
    logic [2:0]  attr;        // {Attr2, Attr[1:0]}
    logic [31:0] addr;        // byte address (Memory) - bits[1:0] = 0
    logic [10:0] len;         // DW count 1..1024
    logic [3:0]  first_be;
    logic [3:0]  last_be;
    logic [15:0] cfg_bdf;     // target Bus/Dev/Func for Cfg
    logic [9:0]  cfg_reg;     // {ext reg, reg} DW index
    logic [31:0] wdata;       // CfgWr data (1 DW)
    logic [7:0]  npd_credits; // NPD credits to return when popped
  } np_req_t;

  // Completion descriptor (completer -> TX)
  typedef struct packed {
    logic [15:0] cpl_id;
    logic [2:0]  status;
    logic [11:0] byte_count;
    logic [15:0] req_id;
    logic [7:0]  tag;
    logic [2:0]  tc;
    logic [2:0]  attr;
    logic [6:0]  lower_addr;
    logic [10:0] len;         // DW count, 0 when no data
    logic        has_data;
  } cpl_desc_t;

  // Memory request descriptor (requester -> TX)
  typedef struct packed {
    logic [63:0] addr;
    logic [10:0] len;         // DW count 1..1024
    logic [3:0]  first_be;
    logic [3:0]  last_be;
    logic [7:0]  tag;
  } mem_req_t;

  // ---------------------------------------------------------------------------
  // Helper functions
  // ---------------------------------------------------------------------------

  // 10-bit Length field <-> DW count (0 means 1024)
  function automatic logic [9:0] len_to_field(input logic [10:0] len);
    return len[9:0];
  endfunction

  function automatic logic [10:0] field_to_len(input logic [9:0] f);
    return (f == 10'd0) ? 11'd1024 : {1'b0, f};
  endfunction

  // Is this the final completion of its request? Evaluated on the raw header
  // DWs of a 3DW Cpl/CplD (Byte Count 0 = 4096, Length 0 = 1024 DW).
  // Shared by the RX parser and the RX ingress snoop (completion timeout) so
  // both always agree.
  function automatic logic cpl_is_last(input logic [31:0] dw0, input logic [31:0] dw1,
                                       input logic [31:0] dw2);
    logic        has_data;
    logic [12:0] bc;
    logic [10:0] len;
    has_data = dw0[30];                                   // Fmt[1]
    bc       = (dw1[11:0] == 12'd0) ? 13'd4096 : {1'b0, dw1[11:0]};
    len      = field_to_len(dw0[9:0]);
    return !has_data || (dw1[15:13] != 3'b000) ||          // Cpl, or status != SC
           ((bc + 13'(dw2[1:0])) <= 13'({len, 2'b00}));
  endfunction

  // Data credits: 1 credit = 4 DW (16 bytes)
  function automatic logic [8:0] data_credits(input logic [10:0] len);
    return 9'((len + 11'd3) >> 2);
  endfunction

  // Number of leading disabled bytes from First DW BE
  function automatic logic [1:0] first_be_offset(input logic [3:0] fbe);
    if (fbe[0])      return 2'd0;
    else if (fbe[1]) return 2'd1;
    else if (fbe[2]) return 2'd2;
    else if (fbe[3]) return 2'd3;
    else             return 2'd0;
  endfunction

  // Number of trailing disabled bytes from Last DW BE
  function automatic logic [1:0] last_be_trail(input logic [3:0] lbe);
    if (lbe[3])      return 2'd0;
    else if (lbe[2]) return 2'd1;
    else if (lbe[1]) return 2'd2;
    else             return 2'd3;
  endfunction

  // Byte Count of a Memory Read request (PCIe Base Spec, Byte Count rules)
  function automatic logic [12:0] calc_byte_count(input logic [10:0] len,
                                                  input logic [3:0]  fbe,
                                                  input logic [3:0]  lbe);
    if (len == 11'd1) begin
      casez (fbe)
        4'b1??1: return 13'd4;
        4'b01?1: return 13'd3;
        4'b1?10: return 13'd3;
        4'b0011: return 13'd2;
        4'b0110: return 13'd2;
        4'b1100: return 13'd2;
        default: return 13'd1; // 0001/0010/0100/1000/0000
      endcase
    end else begin
      return 13'({len, 2'b00}) - 13'(first_be_offset(fbe)) - 13'(last_be_trail(lbe));
    end
  endfunction

  // PCIe Flow-control credit check (Spec 2.6.1.2)
  //   (CREDIT_LIMIT - (CREDITS_CONSUMED + CUMULATIVE_REQUIRED)) mod 2^N <= 2^N / 2
  function automatic logic fc_hdr_ok(input logic [7:0] limit, input logic [7:0] consumed,
                                     input logic [7:0] need, input logic inf);
    logic [7:0] diff;
    diff = limit - (consumed + need);
    return inf || (diff <= 8'd128);
  endfunction

  function automatic logic fc_data_ok(input logic [11:0] limit, input logic [11:0] consumed,
                                      input logic [11:0] need, input logic inf);
    logic [11:0] diff;
    diff = limit - (consumed + need);
    return inf || (diff <= 12'd2048);
  endfunction

  // MPS encoding (Device Control[7:5]) -> DW
  function automatic logic [10:0] mps_to_dw(input logic [2:0] mps);
    case (mps)
      3'd0:    return 11'd32;   // 128B
      3'd1:    return 11'd64;   // 256B
      3'd2:    return 11'd128;  // 512B
      3'd3:    return 11'd256;  // 1024B
      3'd4:    return 11'd512;  // 2048B
      default: return 11'd1024; // 4096B
    endcase
  endfunction

endpackage : pcie_tl_pkg
