// =============================================================================
// pcie_link_agent.sv
// =============================================================================
class pcie_link_agent extends uvm_agent;
  `uvm_component_utils(pcie_link_agent)

  pcie_link_agent_cfg cfg;
  pcie_link_sequencer seqr;
  pcie_link_driver    drv;
  pcie_link_monitor   mon;

  function new(string name, uvm_component parent);
    super.new(name, parent);
  endfunction

  function void build_phase(uvm_phase phase);
    super.build_phase(phase);
    if (!uvm_config_db #(pcie_link_agent_cfg)::get(this, "", "cfg", cfg))
      `uvm_fatal("CFG", "pcie_link_agent_cfg not found")
    mon = pcie_link_monitor::type_id::create("mon", this);
    mon.cfg = cfg;
    if (cfg.is_active == UVM_ACTIVE) begin
      seqr = pcie_link_sequencer::type_id::create("seqr", this);
      drv  = pcie_link_driver::type_id::create("drv", this);
      seqr.cfg = cfg;
      drv.cfg  = cfg;
    end
  endfunction

  function void connect_phase(uvm_phase phase);
    mon.vif = cfg.vif;
    if (cfg.is_active == UVM_ACTIVE) begin
      drv.vif = cfg.vif;
      drv.seq_item_port.connect(seqr.seq_item_export);
      mon.tx_ap.connect(seqr.dut_tlp_fifo.analysis_export);
      mon.tx_ap.connect(drv.dut_tx_fifo.analysis_export);
    end
  endfunction

endclass : pcie_link_agent
