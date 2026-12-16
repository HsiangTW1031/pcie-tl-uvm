// =============================================================================
// pcie_tl_uvm_pkg.sv
// =============================================================================
package pcie_tl_uvm_pkg;
  import uvm_pkg::*;
  `include "uvm_macros.svh"

  // common
  `include "common/pcie_tl_types.sv"
  `include "common/pcie_tlp_item.sv"
  `include "common/pcie_app_items.sv"
  `include "common/pcie_tl_cfg.sv"

  // agents
  `include "link_agent/pcie_link_sequencer.sv"
  `include "link_agent/pcie_link_driver.sv"
  `include "link_agent/pcie_link_monitor.sv"
  `include "link_agent/pcie_link_agent.sv"
  `include "req_agent/pcie_req_agent.sv"
  `include "tgt_agent/pcie_tgt_agent.sv"

  // environment
  `include "env/pcie_cfg_model.sv"
  `include "env/pcie_tl_scoreboard.sv"
  `include "env/pcie_tl_coverage.sv"
  `include "env/pcie_tl_env.sv"

  // sequences / tests
  `include "seq/pcie_rc_seqs.sv"
  `include "seq/pcie_app_seqs.sv"
  `include "seq/pcie_vseqs.sv"
  `include "test/pcie_tl_tests.sv"

  // Stage 3: review follow-up (advanced checkers, coverage, sequences, tests)
  `include "env/pcie_adv_coverage.sv"
  `include "seq/pcie_adv_seqs.sv"
  `include "test/pcie_adv_tests.sv"

endpackage : pcie_tl_uvm_pkg
