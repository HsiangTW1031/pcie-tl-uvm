// =============================================================================
// pcie_tl_coverage.sv
// Functional coverage of the traffic seen at the DUT boundaries
// =============================================================================
class pcie_tl_coverage extends uvm_component;
  `uvm_component_utils(pcie_tl_coverage)

  uvm_analysis_imp_rx  #(pcie_tlp_item, pcie_tl_coverage) rx_imp;
  uvm_analysis_imp_tx  #(pcie_tlp_item, pcie_tl_coverage) tx_imp;
  uvm_analysis_imp_req #(pcie_req_item, pcie_tl_coverage) req_imp;
  uvm_analysis_imp_cpl #(pcie_cpl_item, pcie_tl_coverage) cpl_imp;

  pcie_tlp_item rx_t, tx_t;
  pcie_req_item req_t;
  pcie_cpl_item cpl_t;
  int unsigned  cpl_split_idx[bit [7:0]];   // completions seen per RC tag
  int unsigned  split_idx;

  // ---------------------------------------------------------------------------
  covergroup cg_rx;
    option.per_instance = 1;
    cp_kind: coverpoint rx_t.kind;
    cp_len:  coverpoint rx_t.len {
      bins one    = {1};
      bins short_len  = {[2:4]};
      bins mid    = {[5:16]};
      bins mps128 = {[17:32]};
      bins mps256 = {[33:64]};
      bins big    = {[65:1024]};
    }
    cp_addr64: coverpoint (rx_t.addr[63:32] != 0);
    cp_fbe:    coverpoint rx_t.first_be;
    cp_lbe:    coverpoint rx_t.last_be;
    cp_err:    coverpoint rx_t.err;
    cp_cfgreg: coverpoint rx_t.cfg_reg iff (rx_t.kind inside {TLP_CFGRD0, TLP_CFGWR0}) {
      bins id = {0}; bins cmd = {1}; bins cls = {2}; bins bar0 = {4};
      bins cap = {[16:20]}; bins others = default;
    }
    x_mem_len: cross cp_kind, cp_len {
      ignore_bins not_mem = !binsof(cp_kind) intersect {TLP_MRD, TLP_MWR};
    }
    x_mem_fbe: cross cp_kind, cp_fbe {
      ignore_bins not_mem = !binsof(cp_kind) intersect {TLP_MRD, TLP_MWR};
    }
  endgroup

  covergroup cg_tx_cpl;
    option.per_instance = 1;
    cp_kind:   coverpoint tx_t.kind { bins cpl = {TLP_CPL}; bins cpld = {TLP_CPLD}; }
    cp_status: coverpoint tx_t.status { bins sc = {PCIE_CPL_SC}; bins ur = {PCIE_CPL_UR}; }
    cp_split:  coverpoint split_idx { bins first = {0}; bins second = {1}; bins later = {[2:$]}; }
    cp_la:     coverpoint tx_t.lower_addr[1:0];
    cp_len:    coverpoint tx_t.len iff (tx_t.kind == TLP_CPLD) {
      bins one = {1}; bins short_len = {[2:15]}; bins rcb = {16}; bins mid = {[17:31]};
      bins mps128 = {32}; bins mid2 = {[33:63]}; bins mps256 = {64};
    }
  endgroup

  covergroup cg_app_req;
    option.per_instance = 1;
    cp_wr:     coverpoint req_t.wr;
    cp_addr64: coverpoint (req_t.addr[63:32] != 0);
    cp_len:    coverpoint req_t.len {
      bins one = {1}; bins short_len = {[2:8]}; bins mid = {[9:32]}; bins big = {[33:128]};
    }
    x_wr_len:  cross cp_wr, cp_len;
    x_wr_a64:  cross cp_wr, cp_addr64;
  endgroup

  covergroup cg_app_cpl;
    option.per_instance = 1;
    cp_status: coverpoint cpl_t.status { bins sc = {PCIE_CPL_SC}; bins ur = {PCIE_CPL_UR}; bins ca = {PCIE_CPL_CA}; }
    cp_last:   coverpoint cpl_t.last;
    x_sts_last: cross cp_status, cp_last;
  endgroup

  // ---------------------------------------------------------------------------
  function new(string name, uvm_component parent);
    super.new(name, parent);
    cg_rx      = new();
    cg_tx_cpl  = new();
    cg_app_req = new();
    cg_app_cpl = new();
  endfunction

  function void build_phase(uvm_phase phase);
    super.build_phase(phase);
    rx_imp  = new("rx_imp",  this);
    tx_imp  = new("tx_imp",  this);
    req_imp = new("req_imp", this);
    cpl_imp = new("cpl_imp", this);
  endfunction

  function void write_rx(pcie_tlp_item t);
    rx_t = t;
    cg_rx.sample();
  endfunction

  function void write_tx(pcie_tlp_item t);
    if (!pcie_tl_util::is_cpl(t.kind)) return;
    tx_t      = t;
    split_idx = cpl_split_idx.exists(t.tag) ? cpl_split_idx[t.tag] : 0;
    cpl_split_idx[t.tag] = split_idx + 1;
    // byte count == payload bytes -> last completion of the request
    if (t.kind == TLP_CPL || t.byte_count + t.lower_addr[1:0] <= t.len * 4)
      cpl_split_idx.delete(t.tag);
    cg_tx_cpl.sample();
  endfunction

  function void write_req(pcie_req_item r);
    req_t = r;
    cg_app_req.sample();
  endfunction

  function void write_cpl(pcie_cpl_item c);
    cpl_t = c;
    cg_app_cpl.sample();
  endfunction

  function void report_phase(uvm_phase phase);
    `uvm_info("COV", $sformatf("coverage: rx=%0.1f%% tx_cpl=%0.1f%% app_req=%0.1f%% app_cpl=%0.1f%%",
                               cg_rx.get_inst_coverage(), cg_tx_cpl.get_inst_coverage(),
                               cg_app_req.get_inst_coverage(), cg_app_cpl.get_inst_coverage()), UVM_LOW)
  endfunction

endclass : pcie_tl_coverage
