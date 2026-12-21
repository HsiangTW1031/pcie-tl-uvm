// =============================================================================
// pcie_tl_cfg_space.sv
// Type 0 Configuration Space (Endpoint, single function) + PCI Express Capability
//
//   Offset  Register
//   0x00    Device ID / Vendor ID                       RO
//   0x04    Status / Command                            Cmd RW, Status RW1C
//   0x08    Class Code / Revision ID                    RO
//   0x0C    BIST / Header Type / Lat Timer / CLS         RO (0)
//   0x10    BAR0 (32-bit, non-prefetchable memory)      RW (upper bits)
//   0x2C    Subsystem ID / Subsystem Vendor ID          RO
//   0x34    Capabilities Pointer = 0x40                 RO
//   0x3C    Int Pin / Int Line                          Int Line RW
//   0x40    PCIe Cap ID(0x10) / Next / PCIe Cap Reg      RO
//   0x44    Device Capabilities                         RO
//   0x48    Device Status / Device Control              Ctl RW, Sts RW1C
//   0x4C    Link Capabilities                           RO
//   0x50    Link Status / Link Control                  RO
//   0x64    Device Capabilities 2                       RO (Cpl Timeout ranges A, disable supported)
//   0x68    Device Status 2 / Device Control 2          Ctl[4:0] RW (Cpl Timeout value / disable)
// =============================================================================
module pcie_tl_cfg_space #(
  parameter logic [15:0] VENDOR_ID      = 16'hFEED,      // example value, not assigned by PCI-SIG
  parameter logic [15:0] DEVICE_ID      = 16'hC0DE,
  parameter logic [7:0]  REVISION_ID    = 8'h01,
  parameter logic [23:0] CLASS_CODE     = 24'h058000, // Memory controller, other
  parameter logic [15:0] SUBSYS_VEN_ID  = 16'hFEED,
  parameter logic [15:0] SUBSYS_ID      = 16'h0001,
  parameter int          BAR0_SIZE_LOG2 = 12,         // 4 KB
  parameter logic [2:0]  MPS_SUPPORTED  = 3'd1,       // 256 B
  parameter logic [2:0]  FUNC_NUM       = 3'd0
) (
  input  logic        clk,
  input  logic        rst_n,

  // Read port (combinational)
  input  logic [9:0]  rd_reg,
  output logic [31:0] rd_data,

  // Write port
  input  logic        wr_en,
  input  logic [9:0]  wr_reg,
  input  logic [31:0] wr_data,   // little-endian (byte 0 in [7:0])
  input  logic [3:0]  wr_be,

  // Bus/Device number capture (from CfgWr0)
  input  logic        capture_en,
  input  logic [7:0]  capture_bus,
  input  logic [4:0]  capture_dev,

  // Error events
  input  logic        ev_ur_detected,      // received an Unsupported Request
  input  logic        ev_fatal_detected,   // received a Malformed TLP
  input  logic        ev_rcv_master_abort, // received a UR Completion
  input  logic        ev_rcv_target_abort, // received a CA Completion
  input  logic        ev_poison_req,       // received a poisoned MWr / CfgWr0
  input  logic        ev_poison_cpl,       // received a poisoned CplD for our own read
  input  logic        ev_cpl_timeout,      // completion timeout of one of our reads

  // Decoded outputs
  output logic        mem_en,
  output logic        bus_master_en,
  output logic [31:0] bar0_base,
  output logic [31:0] bar0_mask,           // 1 = address bits inside the BAR
  output logic [2:0]  mps,                 // effective Max_Payload_Size
  output logic [2:0]  mrrs,
  output logic [3:0]  cto_value,           // Device Control 2: Completion Timeout Value
  output logic        cto_disable,         // Device Control 2: Completion Timeout Disable
  output logic [15:0] completer_id
);

  localparam logic [15:0] CMD_WMASK    = 16'h0546;
  localparam logic [15:0] STS_W1C      = 16'hB100;  // [15] DPE, [13] RMA, [12] RTA, [8] MDPE
  localparam logic [15:0] DEVCTL_WMASK = 16'h78FF;
  localparam logic [15:0] DEVCTL_RST   = 16'h2810;  // MRRS=512B, RO_en, NS_en
  localparam logic [15:0] DEVSTS_W1C   = 16'h000F;
  localparam logic [15:0] DEVCTL2_WMASK = 16'h001F;
  // Device Capabilities 2: [4] Completion Timeout Disable Supported,
  //                        [3:0] Completion Timeout Ranges Supported = 0001b (Range A)
  localparam logic [31:0] DEVCAP2      = 32'h0000_0011;
  localparam logic [31:0] BAR0_WMASK   = ~((32'h1 << BAR0_SIZE_LOG2) - 1);

  logic [15:0] cmd_q, sts_q, devctl_q, devsts_q;
  logic [4:0]  devctl2_q;
  logic [31:0] bar0_q;
  logic [7:0]  int_line_q;
  logic [7:0]  bus_q;
  logic [4:0]  dev_q;

  logic [31:0] bemask;
  assign bemask = {{8{wr_be[3]}}, {8{wr_be[2]}}, {8{wr_be[1]}}, {8{wr_be[0]}}};

  function automatic logic [31:0] rw_merge(input logic [31:0] old, input logic [31:0] wd,
                                           input logic [31:0] wm, input logic [31:0] w1c,
                                           input logic [31:0] bm);
    logic [31:0] v;
    v = (old & ~(wm & bm)) | (wd & wm & bm);
    v = v & ~(wd & w1c & bm);
    return v;
  endfunction

  // ---------------------------------------------------------------------------
  // Registers
  // ---------------------------------------------------------------------------
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      cmd_q      <= '0;
      sts_q      <= '0;
      bar0_q     <= '0;
      int_line_q <= '0;
      devctl_q   <= DEVCTL_RST;
      devsts_q   <= '0;
      devctl2_q  <= '0;
      bus_q      <= '0;
      dev_q      <= '0;
    end else begin
      logic [31:0] w_cmdsts, w_dev, w_il, w_dc2;
      w_il     = rw_merge({24'h0, int_line_q}, wr_data, 32'hFF, '0, bemask);
      w_dc2    = rw_merge({27'h0, devctl2_q}, wr_data, {16'h0, DEVCTL2_WMASK}, '0, bemask);
      w_cmdsts = rw_merge({sts_q, cmd_q}, wr_data, {16'h0, CMD_WMASK}, {STS_W1C, 16'h0}, bemask);
      w_dev    = rw_merge({devsts_q, devctl_q}, wr_data, {16'h0, DEVCTL_WMASK}, {DEVSTS_W1C, 16'h0}, bemask);

      if (wr_en) begin
        case (wr_reg)
          10'd1:  begin cmd_q <= w_cmdsts[15:0]; sts_q <= w_cmdsts[31:16]; end
          10'd4:  bar0_q <= rw_merge(bar0_q, wr_data, BAR0_WMASK, '0, bemask);
          10'd15: int_line_q <= w_il[7:0];
          10'd18: begin devctl_q <= w_dev[15:0]; devsts_q <= w_dev[31:16]; end
          10'd26: devctl2_q <= w_dc2[4:0];
          default: ;
        endcase
      end

      // Error status set (has priority over RW1C clear in the same cycle)
      if (ev_rcv_master_abort) sts_q[13]   <= 1'b1;
      if (ev_rcv_target_abort) sts_q[12]   <= 1'b1;
      // Poisoned TLP Received (no AER: reported as non-fatal)
      if (ev_poison_req || ev_poison_cpl) begin
        sts_q[15]   <= 1'b1;                   // Detected Parity Error
        devsts_q[1] <= 1'b1;                   // Non-Fatal Error Detected
      end
      if (ev_poison_cpl && cmd_q[6])           // Parity Error Response enabled
        sts_q[8]    <= 1'b1;                   // Master Data Parity Error
      if (ev_cpl_timeout)      devsts_q[1] <= 1'b1;   // Completion Timeout: non-fatal (no AER)
      if (ev_fatal_detected)   devsts_q[2] <= 1'b1;
      if (ev_ur_detected)      devsts_q[3] <= 1'b1;

      if (capture_en) begin
        bus_q <= capture_bus;
        dev_q <= capture_dev;
      end
    end
  end

  // ---------------------------------------------------------------------------
  // Read mux
  // ---------------------------------------------------------------------------
  always_comb begin
    case (rd_reg)
      10'd0:  rd_data = {DEVICE_ID, VENDOR_ID};
      10'd1:  rd_data = {sts_q | 16'h0010, cmd_q};            // Cap List = 1
      10'd2:  rd_data = {CLASS_CODE, REVISION_ID};
      10'd3:  rd_data = 32'h0;                                 // Header Type 0
      10'd4:  rd_data = bar0_q & BAR0_WMASK;                   // 32-bit, NP, mem
      10'd11: rd_data = {SUBSYS_ID, SUBSYS_VEN_ID};
      10'd13: rd_data = 32'h0000_0040;
      10'd15: rd_data = {16'h0, 8'h00, int_line_q};            // Int Pin = 0
      10'd16: rd_data = {16'h0002, 8'h00, 8'h10};              // v2, Endpoint
      10'd17: rd_data = {16'h0000, 1'b1, 12'h0, MPS_SUPPORTED}; // RBER
      10'd18: rd_data = {devsts_q, devctl_q};
      10'd19: rd_data = {22'h0, 6'd1, 4'd1};                   // x1, 2.5GT/s
      10'd20: rd_data = {6'h0, 6'd1, 4'd1, 16'h0};
      10'd25: rd_data = DEVCAP2;
      10'd26: rd_data = {16'h0, 11'h0, devctl2_q};             // Device Status 2 = 0
      default: rd_data = 32'h0;
    endcase
  end

  assign mem_en        = cmd_q[1];
  assign bus_master_en = cmd_q[2];
  assign bar0_mask     = ~BAR0_WMASK;
  assign bar0_base     = bar0_q & BAR0_WMASK;
  assign mps           = (devctl_q[7:5] > MPS_SUPPORTED) ? MPS_SUPPORTED : devctl_q[7:5];
  assign mrrs          = devctl_q[14:12];
  assign cto_value     = devctl2_q[3:0];
  assign cto_disable   = devctl2_q[4];
  assign completer_id  = {bus_q, dev_q, FUNC_NUM};

endmodule : pcie_tl_cfg_space
