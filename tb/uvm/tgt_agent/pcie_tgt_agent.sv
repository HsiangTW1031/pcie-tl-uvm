// =============================================================================
// pcie_tgt_agent.sv
// Application target agent: reactive BAR0 memory (random ready / read latency)
// and passive observation of the DUT status/error pulses.
// =============================================================================

class pcie_tgt_driver extends uvm_component;
  `uvm_component_utils(pcie_tgt_driver)

  pcie_tgt_agent_cfg  cfg;
  virtual pcie_tgt_if vif;

  function new(string name, uvm_component parent);
    super.new(name, parent);
  endfunction

  task run_phase(uvm_phase phase);
    bit [31:0]   rd_q[$];
    int unsigned lat_q[$];
    vif.wr_ready    <= 1'b0;
    vif.rd_ready    <= 1'b0;
    vif.rdata_valid <= 1'b0;
    vif.rdata       <= '0;
    @(posedge vif.rst_n);
    forever begin
      @(vif.drv_cb);
      // writes: commit into the memory model
      if (vif.drv_cb.wr_valid && vif.wr_ready)
        cfg.mem.write(64'(vif.drv_cb.wr_addr), vif.drv_cb.wr_data, vif.drv_cb.wr_be);
      // reads: capture the data now (in-order pipeline with random latency)
      if (vif.drv_cb.rd_valid && vif.rd_ready) begin
        rd_q.push_back(cfg.mem.read(64'(vif.drv_cb.rd_addr)));
        lat_q.push_back($urandom_range(cfg.rd_lat_min, cfg.rd_lat_max));
      end
      vif.drv_cb.rdata_valid <= 1'b0;
      if (lat_q.size() > 0) begin
        if (lat_q[0] <= 1) begin
          vif.drv_cb.rdata_valid <= 1'b1;
          vif.drv_cb.rdata       <= rd_q.pop_front();
          void'(lat_q.pop_front());
        end else begin
          lat_q[0]--;
        end
      end
      vif.drv_cb.wr_ready <= ($urandom_range(1, 100) <= cfg.wr_ready_pct);
      vif.drv_cb.rd_ready <= ($urandom_range(1, 100) <= cfg.rd_ready_pct);
    end
  endtask

endclass : pcie_tgt_driver

// -----------------------------------------------------------------------------
class pcie_tgt_monitor extends uvm_monitor;
  `uvm_component_utils(pcie_tgt_monitor)

  pcie_tgt_agent_cfg  cfg;
  virtual pcie_tgt_if vif;

  uvm_analysis_port #(pcie_tgt_item) tgt_ap;
  uvm_analysis_port #(pcie_evt_item) evt_ap;

  int unsigned n_wr, n_rd, n_malformed, n_ur, n_unexp, n_poisoned, n_cto;

  function new(string name, uvm_component parent);
    super.new(name, parent);
  endfunction

  function void build_phase(uvm_phase phase);
    super.build_phase(phase);
    tgt_ap = new("tgt_ap", this);
    evt_ap = new("evt_ap", this);
  endfunction

  task run_phase(uvm_phase phase);
    forever begin
      @(vif.mon_cb);
      if (vif.rst_n !== 1'b1) continue;
      if (vif.mon_cb.wr_valid && vif.mon_cb.wr_ready) begin
        pcie_tgt_item t = pcie_tgt_item::type_id::create("tgt_wr");
        t.wr   = 1;
        t.addr = vif.mon_cb.wr_addr;
        t.data = vif.mon_cb.wr_data;
        t.be   = vif.mon_cb.wr_be;
        n_wr++;
        tgt_ap.write(t);
      end
      if (vif.mon_cb.rd_valid && vif.mon_cb.rd_ready) begin
        pcie_tgt_item t = pcie_tgt_item::type_id::create("tgt_rd");
        t.wr   = 0;
        t.addr = vif.mon_cb.rd_addr;
        n_rd++;
        tgt_ap.write(t);
      end
      if (vif.mon_cb.err_malformed === 1'b1) begin n_malformed++; publish(EV_MALFORMED); end
      if (vif.mon_cb.err_ur        === 1'b1) begin n_ur++;        publish(EV_UR);        end
      if (vif.mon_cb.err_unexp_cpl === 1'b1) begin n_unexp++;     publish(EV_UNEXP_CPL); end
      if (vif.mon_cb.err_poisoned  === 1'b1) begin n_poisoned++;  publish(EV_POISONED);  end
      if (vif.mon_cb.err_cpl_timeout === 1'b1) begin n_cto++;     publish(EV_CPL_TIMEOUT); end
    end
  endtask

  protected function void publish(pcie_tl_event_e e);
    pcie_evt_item ev = pcie_evt_item::type_id::create("evt");
    ev.ev = e;
    `uvm_info("TGT_MON", $sformatf("DUT event %s", e.name()), UVM_MEDIUM)
    evt_ap.write(ev);
  endfunction

  function void report_phase(uvm_phase phase);
    `uvm_info("TGT_MON", $sformatf("target writes: %0d reads: %0d | malformed: %0d UR: %0d unexpected-cpl: %0d poisoned: %0d cpl-timeout: %0d",
                                   n_wr, n_rd, n_malformed, n_ur, n_unexp, n_poisoned, n_cto), UVM_LOW)
  endfunction

endclass : pcie_tgt_monitor

// -----------------------------------------------------------------------------
class pcie_tgt_agent extends uvm_agent;
  `uvm_component_utils(pcie_tgt_agent)

  pcie_tgt_agent_cfg cfg;
  pcie_tgt_driver    drv;
  pcie_tgt_monitor   mon;

  function new(string name, uvm_component parent);
    super.new(name, parent);
  endfunction

  function void build_phase(uvm_phase phase);
    super.build_phase(phase);
    if (!uvm_config_db #(pcie_tgt_agent_cfg)::get(this, "", "cfg", cfg))
      `uvm_fatal("CFG", "pcie_tgt_agent_cfg not found")
    mon = pcie_tgt_monitor::type_id::create("mon", this);
    mon.cfg = cfg;
    if (cfg.is_active == UVM_ACTIVE) begin
      drv = pcie_tgt_driver::type_id::create("drv", this);
      drv.cfg = cfg;
    end
  endfunction

  function void connect_phase(uvm_phase phase);
    mon.vif = cfg.vif;
    if (cfg.is_active == UVM_ACTIVE) drv.vif = cfg.vif;
  endfunction

endclass : pcie_tgt_agent
