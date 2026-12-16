// =============================================================================
// pcie_tl_env.sv
// =============================================================================

class pcie_tl_vseqr extends uvm_sequencer;
  `uvm_component_utils(pcie_tl_vseqr)

  pcie_link_sequencer link_seqr;
  pcie_req_sequencer  req_seqr;
  pcie_tl_env_cfg     cfg;
  pcie_tl_scoreboard  sb;          // used to wait for quiescence

  function new(string name, uvm_component parent);
    super.new(name, parent);
  endfunction
endclass : pcie_tl_vseqr

// -----------------------------------------------------------------------------
class pcie_tl_env extends uvm_env;
  `uvm_component_utils(pcie_tl_env)

  pcie_tl_env_cfg    cfg;
  pcie_link_agent    link_agt;
  pcie_req_agent     req_agt;
  pcie_tgt_agent     tgt_agt;
  pcie_tl_scoreboard sb;
  pcie_tl_coverage   cov;
  pcie_tl_vseqr      vseqr;

  function new(string name, uvm_component parent);
    super.new(name, parent);
  endfunction

  function void build_phase(uvm_phase phase);
    super.build_phase(phase);
    if (!uvm_config_db #(pcie_tl_env_cfg)::get(this, "", "env_cfg", cfg))
      `uvm_fatal("CFG", "pcie_tl_env_cfg not found")

    uvm_config_db #(pcie_link_agent_cfg)::set(this, "link_agt", "cfg", cfg.link_cfg);
    uvm_config_db #(pcie_req_agent_cfg) ::set(this, "req_agt",  "cfg", cfg.req_cfg);
    uvm_config_db #(pcie_tgt_agent_cfg) ::set(this, "tgt_agt",  "cfg", cfg.tgt_cfg);

    link_agt = pcie_link_agent::type_id::create("link_agt", this);
    req_agt  = pcie_req_agent ::type_id::create("req_agt",  this);
    tgt_agt  = pcie_tgt_agent ::type_id::create("tgt_agt",  this);
    sb       = pcie_tl_scoreboard::type_id::create("sb", this);
    if (cfg.has_coverage) cov = pcie_tl_coverage::type_id::create("cov", this);
    vseqr    = pcie_tl_vseqr::type_id::create("vseqr", this);
  endfunction

  function void connect_phase(uvm_phase phase);
    link_agt.mon.rx_ap.connect(sb.rx_imp);
    link_agt.mon.tx_ap.connect(sb.tx_imp);
    req_agt.mon.req_ap.connect(sb.req_imp);
    req_agt.mon.cpl_ap.connect(sb.cpl_imp);
    req_agt.mon.cto_ap.connect(sb.cto_imp);
    tgt_agt.mon.tgt_ap.connect(sb.tgt_imp);
    tgt_agt.mon.evt_ap.connect(sb.evt_imp);
    if (cfg.has_coverage) begin
      link_agt.mon.rx_ap.connect(cov.rx_imp);
      link_agt.mon.tx_ap.connect(cov.tx_imp);
      req_agt.mon.req_ap.connect(cov.req_imp);
      req_agt.mon.cpl_ap.connect(cov.cpl_imp);
    end
    vseqr.link_seqr = link_agt.seqr;
    vseqr.req_seqr  = req_agt.seqr;
    vseqr.cfg       = cfg;
    vseqr.sb        = sb;
  endfunction

endclass : pcie_tl_env
