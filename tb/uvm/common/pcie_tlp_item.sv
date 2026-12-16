// =============================================================================
// pcie_tlp_item.sv
// Generic TLP transaction with pack/unpack to the 32-bit DW stream.
//   Header DW : bit[31:24] = Byte 0 (PCIe spec layout)
//   Payload DW: little-endian, byte at address+0 in bit[7:0]
// =============================================================================
class pcie_tlp_item extends uvm_sequence_item;

  rand pcie_tlp_kind_e kind;
  rand bit [2:0]       tc;
  rand bit [2:0]       attr;        // {Attr[2], Attr[1:0]} = {IDO, RO, NS}
  rand bit             td;
  rand bit             ep;
  rand bit [10:0]      len;         // DW count 1..1024

  // Request header
  rand bit [15:0]      req_id;
  rand bit [7:0]       tag;
  rand bit [3:0]       first_be;
  rand bit [3:0]       last_be;
  rand bit [63:0]      addr;
  rand bit             force_4dw;   // illegal for addr < 4GB; only used in error tests

  // Configuration
  rand bit [7:0]       bus;
  rand bit [4:0]       dev;
  rand bit [2:0]       func;
  rand bit [9:0]       cfg_reg;     // DW index {ext_reg, reg}

  // Completion
  rand bit [15:0]      cpl_id;
  rand bit [2:0]       status;
  rand bit             bcm;
  rand bit [12:0]      byte_count;  // 1..4096
  rand bit [6:0]       lower_addr;

  // Message
  rand bit [2:0]       msg_route;
  rand bit [7:0]       msg_code;

  // Payload (filled in post_randomize when empty)
  bit [31:0]           payload[];

  // Error injection / driver controls
  rand pcie_tlp_err_e  err;
  rand int unsigned    idle_cycles;   // idle cycles before the TLP
  rand bit             bubbles;       // insert valid gaps inside the TLP

  // Filled by the monitor
  time                 start_time;
  time                 end_time;

  // ---------------------------------------------------------------------------
  // Constraints
  // ---------------------------------------------------------------------------
  constraint c_defaults {
    soft err       == ERR_NONE;
    soft td        == 0;
    soft ep        == 0;
    soft tc        == 0;
    soft force_4dw == 0;
    soft bcm       == 0;
    idle_cycles inside {[0:20]};
    soft idle_cycles dist {0 := 60, [1:3] := 30, [4:20] := 10};
    soft bubbles dist {0 := 80, 1 := 20};
  }

  constraint c_len {
    len inside {[1:1024]};
    kind inside {TLP_CFGRD0, TLP_CFGWR0, TLP_CFGRD1, TLP_CFGWR1, TLP_IORD, TLP_IOWR} -> len == 1;
    kind == TLP_CPL -> len == 1;      // unused for Cpl (no payload)
    kind == TLP_MSG -> len == 1;
  }

  constraint c_be {
    (len == 1) -> last_be == 4'h0;
    (len >  1) -> (first_be != 4'h0 && last_be != 4'h0);
    kind inside {TLP_CFGRD0, TLP_CFGWR0, TLP_CFGRD1, TLP_CFGWR1, TLP_IORD, TLP_IOWR} -> first_be != 4'h0;
  }

  constraint c_mem {
    addr[1:0] == 2'b00;
    // a request must not cross a 4KB boundary
    kind inside {TLP_MRD, TLP_MWR, TLP_MRDLK} -> ({20'h0, addr[11:0]} + (32'(len) << 2)) <= 32'h1000;
    kind inside {TLP_IORD, TLP_IOWR}         -> addr[63:32] == 0;
  }

  constraint c_cfg {
    kind inside {TLP_CFGRD0, TLP_CFGWR0, TLP_CFGRD1, TLP_CFGWR1} -> (tc == 0 && attr[1:0] == 0);
    soft cfg_reg < 10'd32;
  }

  constraint c_cpl {
    status inside {PCIE_CPL_SC, PCIE_CPL_UR, PCIE_CPL_CRS, PCIE_CPL_CA};
    soft status == PCIE_CPL_SC;
    byte_count inside {[1:4096]};
  }

  `uvm_object_utils_begin(pcie_tlp_item)
    `uvm_field_enum(pcie_tlp_kind_e, kind, UVM_ALL_ON)
    `uvm_field_int(tc,         UVM_ALL_ON)
    `uvm_field_int(attr,       UVM_ALL_ON)
    `uvm_field_int(td,         UVM_ALL_ON)
    `uvm_field_int(ep,         UVM_ALL_ON)
    `uvm_field_int(len,        UVM_ALL_ON | UVM_DEC)
    `uvm_field_int(req_id,     UVM_ALL_ON)
    `uvm_field_int(tag,        UVM_ALL_ON)
    `uvm_field_int(first_be,   UVM_ALL_ON | UVM_BIN)
    `uvm_field_int(last_be,    UVM_ALL_ON | UVM_BIN)
    `uvm_field_int(addr,       UVM_ALL_ON)
    `uvm_field_int(force_4dw,  UVM_ALL_ON)
    `uvm_field_int(bus,        UVM_ALL_ON)
    `uvm_field_int(dev,        UVM_ALL_ON)
    `uvm_field_int(func,       UVM_ALL_ON)
    `uvm_field_int(cfg_reg,    UVM_ALL_ON)
    `uvm_field_int(cpl_id,     UVM_ALL_ON)
    `uvm_field_int(status,     UVM_ALL_ON)
    `uvm_field_int(bcm,        UVM_ALL_ON)
    `uvm_field_int(byte_count, UVM_ALL_ON | UVM_DEC)
    `uvm_field_int(lower_addr, UVM_ALL_ON)
    `uvm_field_int(msg_route,  UVM_ALL_ON)
    `uvm_field_int(msg_code,   UVM_ALL_ON)
    `uvm_field_array_int(payload, UVM_ALL_ON)
    `uvm_field_enum(pcie_tlp_err_e, err, UVM_ALL_ON)
    `uvm_field_int(idle_cycles, UVM_ALL_ON | UVM_NOCOMPARE | UVM_DEC)
    `uvm_field_int(bubbles,     UVM_ALL_ON | UVM_NOCOMPARE)
  `uvm_object_utils_end

  function new(string name = "pcie_tlp_item");
    super.new(name);
  endfunction

  // ---------------------------------------------------------------------------
  // Derived properties
  // ---------------------------------------------------------------------------
  function bit has_data();
    return pcie_tl_util::has_data(kind);
  endfunction

  function bit is_4dw();
    if (kind inside {TLP_MSG, TLP_MSGD}) return 1;
    if (kind inside {TLP_MRD, TLP_MWR, TLP_MRDLK}) return (addr[63:32] != 0) || force_4dw;
    return 0;
  endfunction

  function int unsigned payload_dw();
    if (!has_data()) return (err == ERR_PAYLOAD_LONG) ? 1 : 0;
    case (err)
      ERR_PAYLOAD_SHORT: return (len > 1) ? len - 1 : 0;
      ERR_PAYLOAD_LONG:  return len + 1;
      default:           return len;
    endcase
  endfunction

  function void post_randomize();
    int unsigned n = payload_dw();
    if (payload.size() != n) begin
      payload = new[n];
      foreach (payload[i]) payload[i] = $urandom();
    end
  endfunction

  // ---------------------------------------------------------------------------
  // Fmt / Type
  // ---------------------------------------------------------------------------
  function bit [2:0] fmt_field();
    return {1'b0, has_data(), is_4dw()};
  endfunction

  function bit [4:0] type_field();
    if (err == ERR_BAD_TYPE) return 5'b00011;     // reserved
    case (kind)
      TLP_MRD, TLP_MWR:          return 5'b00000;
      TLP_MRDLK:                 return 5'b00001;
      TLP_IORD, TLP_IOWR:        return 5'b00010;
      TLP_CFGRD0, TLP_CFGWR0:    return 5'b00100;
      TLP_CFGRD1, TLP_CFGWR1:    return 5'b00101;
      TLP_CPL, TLP_CPLD:         return 5'b01010;
      TLP_MSG, TLP_MSGD:         return {2'b10, msg_route};
      default:                   return 5'b00000;
    endcase
  endfunction

  // ---------------------------------------------------------------------------
  // Pack into DW stream
  // ---------------------------------------------------------------------------
  function void pack_dw(ref bit [31:0] dw[$]);
    bit [9:0] len_f = (kind == TLP_CPL) ? 10'd0 : len[9:0];   // 1024 -> 0
    dw.delete();
    dw.push_back({fmt_field(), type_field(), 1'b0, tc, 1'b0, attr[2], 1'b0, 1'b0,
                  td, ep, attr[1:0], 2'b00, (has_data() || kind == TLP_MRD || kind == TLP_MRDLK ||
                  kind inside {TLP_IORD, TLP_CFGRD0, TLP_CFGRD1}) ? len_f : 10'd0});
    case (kind)
      TLP_CPL, TLP_CPLD: begin
        dw.push_back({cpl_id, status, bcm, byte_count[11:0]});
        dw.push_back({req_id, tag, 1'b0, lower_addr});
      end
      TLP_MSG, TLP_MSGD: begin
        dw.push_back({req_id, tag, msg_code});
        dw.push_back(addr[63:32]);
        dw.push_back(addr[31:0]);
      end
      TLP_CFGRD0, TLP_CFGWR0, TLP_CFGRD1, TLP_CFGWR1: begin
        dw.push_back({req_id, tag, last_be, first_be});
        dw.push_back({bus, dev, func, 4'h0, cfg_reg, 2'b00});
      end
      default: begin   // memory / IO
        dw.push_back({req_id, tag, last_be, first_be});
        if (is_4dw()) dw.push_back(addr[63:32]);
        dw.push_back({addr[31:2], 2'b00});
      end
    endcase
    for (int i = 0; i < payload.size(); i++) dw.push_back(payload[i]);
    if (td) dw.push_back(32'hD16E_57D1);           // dummy ECRC
  endfunction

  // ---------------------------------------------------------------------------
  // Unpack from DW stream. Returns 0 (and sets err) on a framing problem.
  // ---------------------------------------------------------------------------
  function bit unpack_dw(const ref bit [31:0] dw[$]);
    bit [2:0]    fmt;
    bit [4:0]    typ;
    int unsigned hlen, exp;
    if (dw.size() < 3) begin
      err = ERR_PAYLOAD_SHORT;
      return 0;
    end
    fmt  = dw[0][31:29];
    typ  = dw[0][28:24];
    tc   = dw[0][22:20];
    attr = {dw[0][18], dw[0][13:12]};
    td   = dw[0][15];
    ep   = dw[0][14];
    len  = (dw[0][9:0] == 0) ? 11'd1024 : {1'b0, dw[0][9:0]};
    err  = ERR_NONE;
    force_4dw = 0;

    casez (typ)
      5'b00000: kind = fmt[1] ? TLP_MWR    : TLP_MRD;
      5'b00001: kind = TLP_MRDLK;
      5'b00010: kind = fmt[1] ? TLP_IOWR   : TLP_IORD;
      5'b00100: kind = fmt[1] ? TLP_CFGWR0 : TLP_CFGRD0;
      5'b00101: kind = fmt[1] ? TLP_CFGWR1 : TLP_CFGRD1;
      5'b01010: kind = fmt[1] ? TLP_CPLD   : TLP_CPL;
      5'b10???: begin
        kind      = fmt[1] ? TLP_MSGD : TLP_MSG;
        msg_route = typ[2:0];
      end
      default: begin
        err = ERR_BAD_TYPE;
        return 0;
      end
    endcase

    hlen = fmt[0] ? 4 : 3;
    if (dw.size() < hlen) begin
      err = ERR_PAYLOAD_SHORT;
      return 0;
    end

    case (kind)
      TLP_CPL, TLP_CPLD: begin
        cpl_id     = dw[1][31:16];
        status     = dw[1][15:13];
        bcm        = dw[1][12];
        byte_count = (dw[1][11:0] == 0) ? 13'd4096 : {1'b0, dw[1][11:0]};
        req_id     = dw[2][31:16];
        tag        = dw[2][15:8];
        lower_addr = dw[2][6:0];
      end
      TLP_MSG, TLP_MSGD: begin
        req_id   = dw[1][31:16];
        tag      = dw[1][15:8];
        msg_code = dw[1][7:0];
        addr     = {dw[2], dw[3]};
      end
      TLP_CFGRD0, TLP_CFGWR0, TLP_CFGRD1, TLP_CFGWR1: begin
        req_id   = dw[1][31:16];
        tag      = dw[1][15:8];
        last_be  = dw[1][7:4];
        first_be = dw[1][3:0];
        bus      = dw[2][31:24];
        dev      = dw[2][23:19];
        func     = dw[2][18:16];
        cfg_reg  = dw[2][11:2];
      end
      default: begin
        req_id   = dw[1][31:16];
        tag      = dw[1][15:8];
        last_be  = dw[1][7:4];
        first_be = dw[1][3:0];
        if (fmt[0]) begin
          addr      = {dw[2], dw[3][31:2], 2'b00};
          force_4dw = (dw[2] == 0);
        end else begin
          addr = {32'h0, dw[2][31:2], 2'b00};
        end
      end
    endcase

    exp = hlen + (fmt[1] ? len : 0) + td;
    begin
      int n = dw.size() - int'(hlen) - int'(td);
      if (n < 0) n = 0;
      payload = new[n];
      foreach (payload[i]) payload[i] = dw[hlen + i];
    end
    if (dw.size() < exp) begin
      err = ERR_PAYLOAD_SHORT;
      return 0;
    end
    if (dw.size() > exp) begin
      err = ERR_PAYLOAD_LONG;
      return 0;
    end
    return 1;
  endfunction

  // ---------------------------------------------------------------------------
  function string convert2string();
    string s;
    s = $sformatf("%-7s", kind.name().substr(4, kind.name().len() - 1));
    case (kind)
      TLP_CPL, TLP_CPLD:
        s = {s, $sformatf(" cpl_id=%04h sts=%0d bc=%0d req_id=%04h tag=%02h la=%02h len=%0d",
                          cpl_id, status, byte_count, req_id, tag, lower_addr,
                          has_data() ? len : 0)};
      TLP_CFGRD0, TLP_CFGWR0, TLP_CFGRD1, TLP_CFGWR1:
        s = {s, $sformatf(" req_id=%04h tag=%02h bdf=%02h:%02h.%0d reg=0x%03h be=%b",
                          req_id, tag, bus, dev, func, {cfg_reg, 2'b00}, first_be)};
      TLP_MSG, TLP_MSGD:
        s = {s, $sformatf(" req_id=%04h code=%02h route=%0d", req_id, msg_code, msg_route)};
      default:
        s = {s, $sformatf(" req_id=%04h tag=%02h addr=%016h len=%0d be=%b/%b",
                          req_id, tag, addr, len, first_be, last_be)};
    endcase
    if (has_data() && payload.size() > 0) s = {s, $sformatf(" d0=%08h", payload[0])};
    if (err != ERR_NONE) s = {s, " err=", err.name()};
    return s;
  endfunction

endclass : pcie_tlp_item
