// =============================================================================
// pcie_axi_atu.sv
// Outbound address translation (docs/stage2_axi_bridge.md section 4).
// Purely combinational; instantiated twice (write path, read path).
//
//   hit[n]    = EN[n] && addr[31:12] >= AXI_BASE[n] && addr[31:12] <= AXI_LIMIT[n]
//   pcie_addr = {PCIE_BASE[n] + (addr[31:12] - AXI_BASE[n]), addr[11:0]}
//   Several windows hit: the lowest index wins. LIMIT < BASE never hits.
// =============================================================================
module pcie_axi_atu #(
  parameter int ATU_NUM = 4
) (
  input  logic [31:0]               addr,
  input  logic [ATU_NUM-1:0]        atu_en,
  input  logic [ATU_NUM-1:0][19:0]  atu_axi_base,    // [31:12]
  input  logic [ATU_NUM-1:0][19:0]  atu_axi_limit,   // [31:12]
  input  logic [ATU_NUM-1:0][51:0]  atu_pcie_base,   // [63:12]
  output logic                      hit,
  output logic [$clog2(ATU_NUM+1)-1:0] hit_idx,      // window number (valid with hit)
  output logic [63:0]               pcie_addr
);

  logic [ATU_NUM-1:0] w_hit;

  always_comb begin
    for (int n = 0; n < ATU_NUM; n++)
      w_hit[n] = atu_en[n] && (addr[31:12] >= atu_axi_base[n]) && (addr[31:12] <= atu_axi_limit[n]);
  end

  always_comb begin
    hit       = 1'b0;
    hit_idx   = '0;
    pcie_addr = {32'h0, addr};
    for (int n = ATU_NUM - 1; n >= 0; n--) begin
      if (w_hit[n]) begin
        hit       = 1'b1;
        hit_idx   = ($clog2(ATU_NUM+1))'(unsigned'(n));
        pcie_addr = {atu_pcie_base[n] + 52'(addr[31:12] - atu_axi_base[n]), addr[11:0]};
      end
    end
  end

endmodule : pcie_axi_atu
