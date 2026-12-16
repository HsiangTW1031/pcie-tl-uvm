// =============================================================================
// pcie_axi_ram.sv
// Simple dual-port RAM (one write port, one read port, registered read data).
// Used for the outbound read reorder buffer (docs/stage2_axi_bridge.md 11.1).
// No reset on the storage, so synthesis can map it to a RAM macro.
// =============================================================================
module pcie_axi_ram #(
  parameter int WIDTH = 33,
  parameter int DEPTH = 512
) (
  input  logic                     clk,

  input  logic                     we,
  input  logic [$clog2(DEPTH)-1:0] waddr,
  input  logic [WIDTH-1:0]         wdata,

  input  logic                     re,
  input  logic [$clog2(DEPTH)-1:0] raddr,
  output logic [WIDTH-1:0]         rdata      // mem[raddr] one cycle after re
);

  logic [WIDTH-1:0] mem [DEPTH];

  always_ff @(posedge clk) begin
    if (we) mem[waddr] <= wdata;
    if (re) rdata <= mem[raddr];
  end

endmodule : pcie_axi_ram
