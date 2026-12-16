// =============================================================================
// pcie_tl_fifo.sv
// Synchronous FIFO, first-word-fall-through (dout is valid whenever !empty)
// DEPTH must be a power of two.
// =============================================================================
module pcie_tl_fifo #(
  parameter int WIDTH = 32,
  parameter int DEPTH = 16
) (
  input  logic             clk,
  input  logic             rst_n,
  input  logic             clr,      // synchronous flush

  input  logic             wr_en,
  input  logic [WIDTH-1:0] din,
  output logic             full,

  input  logic             rd_en,
  output logic [WIDTH-1:0] dout,
  output logic             empty,

  output logic [$clog2(DEPTH):0] count
);
  localparam int AW = $clog2(DEPTH);

  logic [WIDTH-1:0] mem [DEPTH];
  logic [AW:0]      wptr, rptr;

  assign count = wptr - rptr;
  assign full  = (count == (AW+1)'(DEPTH));
  assign empty = (count == '0);
  assign dout  = mem[rptr[AW-1:0]];

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      wptr <= '0;
      rptr <= '0;
    end else if (clr) begin
      wptr <= '0;
      rptr <= '0;
    end else begin
      if (wr_en && !full)  wptr <= wptr + 1'b1;
      if (rd_en && !empty) rptr <= rptr + 1'b1;
    end
  end

  always_ff @(posedge clk) begin
    if (wr_en && !full) mem[wptr[AW-1:0]] <= din;
  end

endmodule : pcie_tl_fifo
