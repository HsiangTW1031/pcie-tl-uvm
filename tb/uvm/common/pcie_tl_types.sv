// =============================================================================
// pcie_tl_types.sv
// Testbench-side PCIe definitions. 刻意不 import RTL 的 pcie_tl_pkg，
// 讓驗證環境的參考模型與設計彼此獨立。
// =============================================================================

typedef enum {
  TLP_MRD, TLP_MWR, TLP_MRDLK,
  TLP_IORD, TLP_IOWR,
  TLP_CFGRD0, TLP_CFGWR0, TLP_CFGRD1, TLP_CFGWR1,
  TLP_CPL, TLP_CPLD,
  TLP_MSG, TLP_MSGD
} pcie_tlp_kind_e;

// Structural error injection (link agent -> DUT)
typedef enum {
  ERR_NONE,
  ERR_PAYLOAD_SHORT,   // fewer payload DW than Length
  ERR_PAYLOAD_LONG,    // more payload DW than Length
  ERR_BAD_TYPE         // reserved Fmt/Type encoding
} pcie_tlp_err_e;

typedef enum { EV_MALFORMED, EV_UR, EV_UNEXP_CPL, EV_POISONED, EV_CPL_TIMEOUT } pcie_tl_event_e;

localparam bit [2:0] PCIE_CPL_SC  = 3'b000;
localparam bit [2:0] PCIE_CPL_UR  = 3'b001;
localparam bit [2:0] PCIE_CPL_CRS = 3'b010;
localparam bit [2:0] PCIE_CPL_CA  = 3'b100;

// -----------------------------------------------------------------------------
// Static helper functions
// -----------------------------------------------------------------------------
class pcie_tl_util;

  static function bit is_posted(pcie_tlp_kind_e k);
    return k inside {TLP_MWR, TLP_MSG, TLP_MSGD};
  endfunction

  static function bit is_nonposted(pcie_tlp_kind_e k);
    return k inside {TLP_MRD, TLP_MRDLK, TLP_IORD, TLP_IOWR,
                     TLP_CFGRD0, TLP_CFGWR0, TLP_CFGRD1, TLP_CFGWR1};
  endfunction

  static function bit is_cpl(pcie_tlp_kind_e k);
    return k inside {TLP_CPL, TLP_CPLD};
  endfunction

  static function bit has_data(pcie_tlp_kind_e k);
    return k inside {TLP_MWR, TLP_IOWR, TLP_CFGWR0, TLP_CFGWR1, TLP_CPLD, TLP_MSGD};
  endfunction

  static function int unsigned data_credits(int unsigned len_dw);
    return (len_dw + 3) / 4;
  endfunction

  static function int unsigned first_be_offset(bit [3:0] fbe);
    for (int i = 0; i < 4; i++) if (fbe[i]) return i;
    return 0;
  endfunction

  static function int unsigned last_be_trail(bit [3:0] lbe);
    for (int i = 3; i >= 0; i--) if (lbe[i]) return 3 - i;
    return 3;
  endfunction

  // Byte Count for a Memory Read Request (PCIe Base Spec Table "Calculating Byte Count")
  static function int unsigned calc_byte_count(int unsigned len, bit [3:0] fbe, bit [3:0] lbe);
    if (len == 1) begin
      int first, last;
      if (fbe == 4'b0000) return 1;
      first = -1;
      last  = -1;
      for (int i = 0; i < 4; i++) if (fbe[i]) begin
        if (first < 0) first = i;
        last = i;
      end
      return last - first + 1;
    end
    return len * 4 - first_be_offset(fbe) - last_be_trail(lbe);
  endfunction

  static function int unsigned mps_to_dw(bit [2:0] code);
    return 32 << ((code > 5) ? 5 : code);
  endfunction

  // Flow-control check, header (8b) / data (12b) fields
  static function bit fc_ok(int unsigned limit, int unsigned consumed, int unsigned need,
                            int unsigned field_bits, bit inf);
    int unsigned m = 1 << field_bits;
    if (inf) return 1;
    return ((limit - (consumed + need)) % m) <= (m / 2);
  endfunction

endclass : pcie_tl_util
