// =============================================================================
// pcie_axi_sva_pkg.sv
// Failure counter shared by every assertion of tb/axi (interfaces and bind
// checkers). Each action block increments n_fail before its $error, so that a
// testbench can fail the test on any assertion failure even on a simulator
// where $error does not stop the run (VCS): the UVM base test reports
// n_fail != 0 as a UVM_ERROR, tb_axi_smoke counts it as an error.
// =============================================================================
package pcie_axi_sva_pkg;
  int unsigned n_fail = 0;
endpackage : pcie_axi_sva_pkg
