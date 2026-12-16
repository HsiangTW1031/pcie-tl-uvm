// =============================================================================
// pcie_cfg_model.sv
// Reference model of the DUT configuration space (see docs/architecture.md)
// =============================================================================
class pcie_cfg_model extends uvm_object;
  `uvm_object_utils(pcie_cfg_model)

  pcie_tl_env_cfg cfg;

  bit [15:0] cmd;
  bit [31:0] bar0;
  bit [7:0]  int_line;
  bit [15:0] devctl;
  bit [4:0]  devctl2;      // Completion Timeout disable / value
  bit [7:0]  bus;
  bit [4:0]  dev;

  localparam bit [15:0] CMD_WMASK    = 16'h0546;
  localparam bit [15:0] DEVCTL_WMASK = 16'h78FF;
  localparam bit [15:0] DEVCTL_RST   = 16'h2810;

  function new(string name = "pcie_cfg_model");
    super.new(name);
  endfunction

  function void reset();
    cmd      = '0;
    bar0     = '0;
    int_line = '0;
    devctl   = DEVCTL_RST;
    devctl2  = '0;
    bus      = '0;
    dev      = '0;
  endfunction

  function bit [31:0] bar_wmask();
    return ~((32'h1 << cfg.bar0_size_log2) - 1);
  endfunction

  function bit [15:0] completer_id();
    return {bus, dev, 3'b000};
  endfunction

  function bit mem_en();
    return cmd[1];
  endfunction

  function bit bar_hit(bit [63:0] a);
    return mem_en() && (a[63:32] == 0) && ((a[31:0] & bar_wmask()) == (bar0 & bar_wmask()));
  endfunction

  function bit [31:0] bar_off(bit [63:0] a);
    return a[31:0] & ~bar_wmask();
  endfunction

  function bit [2:0] mps();
    return (devctl[7:5] > cfg.mps_supported) ? cfg.mps_supported : devctl[7:5];
  endfunction

  // Completion Timeout limit L in microseconds (pcie_tl_requester encoding)
  function int unsigned cto_limit_us();
    case (devctl2[3:0])
      4'b0001: return 64;
      4'b0010: return 4096;
      default: return 16384;
    endcase
  endfunction
  function bit cto_disabled();
    return devctl2[4];
  endfunction

  function int unsigned mps_dw();
    return pcie_tl_util::mps_to_dw(mps());
  endfunction

  // Expected read value and the bits that are compared
  function void read(bit [9:0] regn, output bit [31:0] val, output bit [31:0] mask);
    mask = 32'hFFFF_FFFF;
    case (regn)
      10'd0:  val = {cfg.device_id, cfg.vendor_id};
      10'd1:  begin val = {16'h0010, cmd}; mask = 32'h0010_FFFF; end   // status error bits ignored
      10'd2:  val = {cfg.class_code, cfg.revision_id};
      10'd4:  val = bar0 & bar_wmask();
      10'd11: val = {16'h0001, 16'h1D0F};
      10'd13: val = 32'h0000_0040;
      10'd15: val = {24'h0, int_line};
      10'd16: val = 32'h0002_0010;
      10'd17: val = {16'h0, 1'b1, 12'h0, cfg.mps_supported};
      10'd18: begin val = {16'h0, devctl}; mask = 32'h0000_FFFF; end
      10'd19: val = 32'h0000_0011;
      10'd20: val = 32'h0011_0000;
      10'd25: val = 32'h0000_0011;                                    // DevCap2: CTO range A, disable
      10'd26: val = {27'h0, devctl2};
      default: val = 32'h0;
    endcase
  endfunction

  function void write(bit [9:0] regn, bit [31:0] data, bit [3:0] be);
    bit [31:0] bm = {{8{be[3]}}, {8{be[2]}}, {8{be[1]}}, {8{be[0]}}};
    case (regn)
      10'd1:  cmd    = (cmd    & ~(CMD_WMASK    & bm[15:0])) | (data[15:0] & CMD_WMASK    & bm[15:0]);
      10'd4:  bar0   = (bar0   & ~(bar_wmask()  & bm))       | (data       & bar_wmask()  & bm);
      10'd15: int_line = (int_line & ~bm[7:0]) | (data[7:0] & bm[7:0]);
      10'd18: devctl = (devctl & ~(DEVCTL_WMASK & bm[15:0])) | (data[15:0] & DEVCTL_WMASK & bm[15:0]);
      10'd26: devctl2 = (devctl2 & ~bm[4:0]) | (data[4:0] & bm[4:0]);
      default: ;
    endcase
  endfunction

endclass : pcie_cfg_model
