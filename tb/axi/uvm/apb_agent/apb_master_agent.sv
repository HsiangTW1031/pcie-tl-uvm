// =============================================================================
// apb_master_agent.sv
// APB4 master agent for the bridge registers (12.3)
//   * setup -> access -> wait for PREADY; back-to-back transfers go straight
//     from one access phase to the next setup phase (no IDLE cycle) when the
//     next item is already waiting (and the random idle_pct does not insert one)
//   * reads drive PSTRB = 0
//   * the monitor publishes every completed transfer (write data or read data)
// =============================================================================

typedef uvm_sequencer #(apb_item) apb_sequencer;

class apb_driver extends uvm_driver #(apb_item);
  `uvm_component_utils(apb_driver)

  apb_agent_cfg  cfg;
  virtual apb_if vif;

  function new(string name, uvm_component parent);
    super.new(name, parent);
  endfunction

  task run_phase(uvm_phase phase);
    apb_item it;
    bit      b2b;
    vif.psel    <= 1'b0;
    vif.penable <= 1'b0;
    vif.pwrite  <= 1'b0;
    vif.paddr   <= '0;
    vif.pwdata  <= '0;
    vif.pstrb   <= '0;
    vif.pprot   <= '0;
    @(posedge vif.rst_n);
    forever begin
      if (!b2b) begin
        seq_item_port.get_next_item(it);
        @(vif.drv_cb);
      end
      // setup phase
      vif.drv_cb.psel    <= 1'b1;
      vif.drv_cb.penable <= 1'b0;
      vif.drv_cb.pwrite  <= it.write;
      vif.drv_cb.paddr   <= it.addr;
      vif.drv_cb.pwdata  <= it.write ? it.data : 32'h0;
      vif.drv_cb.pstrb   <= it.write ? it.strb : 4'h0;
      vif.drv_cb.pprot   <= it.prot;
      @(vif.drv_cb);
      // access phase
      vif.drv_cb.penable <= 1'b1;
      do @(vif.drv_cb); while (vif.drv_cb.pready !== 1'b1);
      if (!it.write) it.data = vif.drv_cb.prdata;
      it.slverr = vif.drv_cb.pslverr;
      it.t_done = $time;
      `uvm_info("APB_DRV", it.convert2string(), UVM_HIGH)
      seq_item_port.item_done();
      // next transfer already waiting: no IDLE cycle in between
      b2b = 0;
      seq_item_port.try_next_item(it);
      if (it != null) begin
        if ($urandom_range(1, 100) > cfg.idle_pct) begin
          b2b = 1;
        end else begin
          vif.drv_cb.psel    <= 1'b0;
          vif.drv_cb.penable <= 1'b0;
          @(vif.drv_cb);
          b2b = 1;           // item already fetched: start its setup phase now
        end
      end else begin
        vif.drv_cb.psel    <= 1'b0;
        vif.drv_cb.penable <= 1'b0;
      end
    end
  endtask

endclass : apb_driver

// -----------------------------------------------------------------------------
class apb_monitor extends uvm_monitor;
  `uvm_component_utils(apb_monitor)

  apb_agent_cfg  cfg;
  virtual apb_if vif;
  uvm_analysis_port #(apb_item) ap;
  int unsigned n_wr, n_rd;

  function new(string name, uvm_component parent);
    super.new(name, parent);
  endfunction

  function void build_phase(uvm_phase phase);
    super.build_phase(phase);
    ap = new("ap", this);
  endfunction

  task run_phase(uvm_phase phase);
    apb_item t;
    forever begin
      @(vif.mon_cb);
      if (vif.rst_n !== 1'b1) continue;
      if (vif.mon_cb.psel === 1'b1 && vif.mon_cb.penable === 1'b1 && vif.mon_cb.pready === 1'b1) begin
        t = apb_item::type_id::create("apb_mon");
        t.write  = vif.mon_cb.pwrite;
        t.addr   = vif.mon_cb.paddr;
        t.data   = t.write ? vif.mon_cb.pwdata : vif.mon_cb.prdata;
        t.strb   = vif.mon_cb.pstrb;
        t.prot   = vif.mon_cb.pprot;
        t.slverr = vif.mon_cb.pslverr;
        t.t_done = $time;
        if (t.write) n_wr++; else n_rd++;
        `uvm_info("APB_MON", t.convert2string(), UVM_HIGH)
        ap.write(t);
      end
    end
  endtask

  function void report_phase(uvm_phase phase);
    `uvm_info("APB_MON", $sformatf("APB writes %0d reads %0d", n_wr, n_rd), UVM_LOW)
  endfunction

endclass : apb_monitor

// -----------------------------------------------------------------------------
class apb_master_agent extends uvm_agent;
  `uvm_component_utils(apb_master_agent)

  apb_agent_cfg cfg;
  apb_sequencer seqr;
  apb_driver    drv;
  apb_monitor   mon;

  function new(string name, uvm_component parent);
    super.new(name, parent);
  endfunction

  function void build_phase(uvm_phase phase);
    super.build_phase(phase);
    if (!uvm_config_db #(apb_agent_cfg)::get(this, "", "cfg", cfg))
      `uvm_fatal("CFG", "apb_agent_cfg not found")
    mon = apb_monitor::type_id::create("mon", this);
    mon.cfg = cfg;
    if (cfg.is_active == UVM_ACTIVE) begin
      seqr = apb_sequencer::type_id::create("seqr", this);
      drv  = apb_driver::type_id::create("drv", this);
      drv.cfg = cfg;
    end
  endfunction

  function void connect_phase(uvm_phase phase);
    mon.vif = cfg.vif;
    if (cfg.is_active == UVM_ACTIVE) begin
      drv.vif = cfg.vif;
      drv.seq_item_port.connect(seqr.seq_item_export);
    end
  endfunction

endclass : apb_master_agent
