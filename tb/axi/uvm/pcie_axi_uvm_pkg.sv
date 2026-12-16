// =============================================================================
// pcie_axi_uvm_pkg.sv
// UVM environment of the Stage 2 AXI bridge (docs/stage2_axi_bridge.md 12).
// Reuses the existing TL environment (pcie_tl_uvm_pkg) unchanged.
// =============================================================================
package pcie_axi_uvm_pkg;
  import uvm_pkg::*;
  `include "uvm_macros.svh"
  import pcie_tl_uvm_pkg::*;

  typedef class pcie_axi_coverage;

  // common
  `include "common/axi4_item.sv"
  `include "common/pcie_axi_cfg.sv"

  // agents
  `include "axi_agent/axi4_master_agent.sv"
  `include "axi_agent/axi4_slave_agent.sv"
  `include "apb_agent/apb_master_agent.sv"

  // environment
  `include "env/pcie_axi_reg_model.sv"
  `include "env/pcie_axi_tl_scoreboard.sv"
  `include "env/pcie_axi_ob_scoreboard.sv"
  `include "env/pcie_axi_coverage.sv"
  `include "env/pcie_axi_tlp_checker.sv"
  `include "env/pcie_axi_ib_scoreboard.sv"
  `include "env/pcie_axi_env.sv"

  // sequences / tests
  `include "seq/pcie_axi_seqs.sv"
  `include "seq/pcie_axi_apb_seqs.sv"
  `include "seq/pcie_axi_host_seq.sv"
  `include "seq/pcie_axi_vseqs.sv"
  `include "seq/pcie_axi_dir_vseqs.sv"
  `include "seq/pcie_axi_err_vseqs.sv"
  `include "seq/pcie_axi_rand_vseqs.sv"
  `include "test/pcie_axi_tests.sv"

endpackage : pcie_axi_uvm_pkg
