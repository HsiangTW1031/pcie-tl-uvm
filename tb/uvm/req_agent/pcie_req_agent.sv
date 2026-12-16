// =============================================================================
// pcie_req_agent.sv
// Application requester agent: issues MWr/MRd to the DUT and sinks completions
// =============================================================================

typedef uvm_sequencer #(pcie_req_item) pcie_req_sequencer;

// -----------------------------------------------------------------------------
class pcie_req_driver extends uvm_driver #(pcie_req_item);
  `uvm_component_utils(pcie_req_driver)

  pcie_req_agent_cfg  cfg;
  virtual pcie_req_if vif;
  protected time      last_cb = -1;   // see pcie_link_driver::sync_cb

  function new(string name, uvm_component parent);
    super.new(name, parent);
  endfunction

  task run_phase(uvm_phase phase);
    vif.req_valid    <= 1'b0;
    vif.req_wr       <= 1'b0;
    vif.req_addr     <= '0;
    vif.req_len      <= '0;
    vif.req_first_be <= '0;
    vif.req_last_be  <= '0;
    vif.wd_valid     <= 1'b0;
    vif.wd_data      <= '0;
    vif.wd_last      <= 1'b0;
    vif.cpl_ready    <= 1'b0;
    @(posedge vif.rst_n);
    fork
      drive_requests();
      drive_cpl_ready();
    join
  endtask

  protected task drive_requests();
    pcie_req_item r;
    forever begin
      seq_item_port.get_next_item(r);
      if (last_cb != $time) @(vif.drv_cb);
      repeat (r.idle_cycles) @(vif.drv_cb);
      vif.drv_cb.req_valid    <= 1'b1;
      vif.drv_cb.req_wr       <= r.wr;
      vif.drv_cb.req_addr     <= r.addr;
      vif.drv_cb.req_len      <= r.len;
      vif.drv_cb.req_first_be <= r.first_be;
      vif.drv_cb.req_last_be  <= r.last_be;
      do @(vif.drv_cb); while (vif.drv_cb.req_ready !== 1'b1);
      r.tag = vif.drv_cb.req_tag;
      vif.drv_cb.req_valid <= 1'b0;
      if (r.wr) begin
        foreach (r.data[i]) begin
          if (r.data_gaps && $urandom_range(0, 3) == 0) begin
            vif.drv_cb.wd_valid <= 1'b0;
            repeat ($urandom_range(1, 4)) @(vif.drv_cb);
          end
          vif.drv_cb.wd_valid <= 1'b1;
          vif.drv_cb.wd_data  <= r.data[i];
          vif.drv_cb.wd_last  <= (i == r.data.size() - 1);
          do @(vif.drv_cb); while (vif.drv_cb.wd_ready !== 1'b1);
        end
        vif.drv_cb.wd_valid <= 1'b0;
        vif.drv_cb.wd_last  <= 1'b0;
      end
      `uvm_info("REQ_DRV", r.convert2string(), UVM_HIGH)
      seq_item_port.item_done();
    end
  endtask

  protected task drive_cpl_ready();
    forever begin
      vif.drv_cb.cpl_ready <= ($urandom_range(1, 100) <= cfg.cpl_ready_pct);
      @(vif.drv_cb);
      last_cb = $time;
    end
  endtask

endclass : pcie_req_driver

// -----------------------------------------------------------------------------
class pcie_req_monitor extends uvm_monitor;
  `uvm_component_utils(pcie_req_monitor)

  pcie_req_agent_cfg  cfg;
  virtual pcie_req_if vif;

  uvm_analysis_port #(pcie_req_item) req_ap;   // MRd at accept, MWr when data complete
  uvm_analysis_port #(pcie_cpl_item) cpl_ap;   // one item per completion TLP
  uvm_analysis_port #(pcie_cpl_item) cto_ap;   // Completion Timeout pulses (timeout = 1)
  int unsigned n_cto;

  protected int unsigned  seq_cnt;
  protected pcie_req_item wr_wait_q[$];        // MWr waiting for their payload

  int unsigned n_req, n_cpl;

  function new(string name, uvm_component parent);
    super.new(name, parent);
  endfunction

  function void build_phase(uvm_phase phase);
    super.build_phase(phase);
    req_ap = new("req_ap", this);
    cpl_ap = new("cpl_ap", this);
    cto_ap = new("cto_ap", this);
  endfunction

  task run_phase(uvm_phase phase);
    bit [31:0]     wd_buf[$];
    bit [31:0]     cpl_buf[$];
    pcie_cpl_item  c;
    forever begin
      @(vif.mon_cb);
      if (vif.rst_n !== 1'b1) continue;

      // ---- request accept ----
      if (vif.mon_cb.req_valid && vif.mon_cb.req_ready) begin
        pcie_req_item r = pcie_req_item::type_id::create("app_req");
        r.wr          = vif.mon_cb.req_wr;
        r.addr        = vif.mon_cb.req_addr;
        r.len         = vif.mon_cb.req_len;
        r.first_be    = vif.mon_cb.req_first_be;
        r.last_be     = vif.mon_cb.req_last_be;
        r.tag         = vif.mon_cb.req_tag;
        r.seq_no      = seq_cnt++;
        r.accept_time = $time;
        if (r.wr) wr_wait_q.push_back(r);
        else begin
          n_req++;
          req_ap.write(r);
        end
      end

      // ---- write data ----
      if (vif.mon_cb.wd_valid && vif.mon_cb.wd_ready) begin
        wd_buf.push_back(vif.mon_cb.wd_data);
        if (vif.mon_cb.wd_last) begin
          if (wr_wait_q.size() == 0) begin
            `uvm_error("REQ_MON", "write data without a pending MWr request")
          end else begin
            pcie_req_item r = wr_wait_q.pop_front();
            r.data = new[wd_buf.size()];
            foreach (wd_buf[i]) r.data[i] = wd_buf[i];
            if (r.data.size() != r.len)
              `uvm_error("REQ_MON", $sformatf("MWr payload %0d DW but len=%0d", r.data.size(), r.len))
            n_req++;
            req_ap.write(r);
          end
          wd_buf.delete();
        end
      end

      // ---- completion ----
      if (vif.mon_cb.cpl_valid && vif.mon_cb.cpl_ready) begin
        if (vif.mon_cb.cpl_sop) begin
          if (cpl_buf.size() != 0) `uvm_error("REQ_MON", "completion SOP before EOP")
          cpl_buf.delete();
          c = pcie_cpl_item::type_id::create("app_cpl");
          c.tag        = vif.mon_cb.cpl_tag;
          c.status     = vif.mon_cb.cpl_status;
          c.byte_count = vif.mon_cb.cpl_byte_count;
          c.lower_addr = vif.mon_cb.cpl_lower_addr;
          c.poisoned   = vif.mon_cb.cpl_poisoned;
        end
        if (vif.mon_cb.cpl_status == PCIE_CPL_SC) cpl_buf.push_back(vif.mon_cb.cpl_data);
        if (vif.mon_cb.cpl_eop) begin
          if (c == null) begin
            `uvm_error("REQ_MON", "completion EOP without SOP")
          end else begin
            c.last = vif.mon_cb.cpl_last;
            c.data = new[cpl_buf.size()];
            foreach (cpl_buf[i]) c.data[i] = cpl_buf[i];
            n_cpl++;
            `uvm_info("REQ_MON", c.convert2string(), UVM_HIGH)
            cpl_ap.write(c);
          end
          cpl_buf.delete();
          c = null;
        end
      end

      // ---- completion timeout (published after a completion of the same cycle) ----
      if (vif.mon_cb.cto_valid === 1'b1) begin
        pcie_cpl_item t = pcie_cpl_item::type_id::create("app_cto");
        t.tag     = vif.mon_cb.cto_tag;
        t.timeout = 1;
        n_cto++;
        `uvm_info("REQ_MON", t.convert2string(), UVM_MEDIUM)
        cto_ap.write(t);
      end
    end
  endtask

  function void report_phase(uvm_phase phase);
    `uvm_info("REQ_MON", $sformatf("app requests: %0d   app completions: %0d   completion timeouts: %0d",
                                   n_req, n_cpl, n_cto), UVM_LOW)
  endfunction

endclass : pcie_req_monitor

// -----------------------------------------------------------------------------
class pcie_req_agent extends uvm_agent;
  `uvm_component_utils(pcie_req_agent)

  pcie_req_agent_cfg cfg;
  pcie_req_sequencer seqr;
  pcie_req_driver    drv;
  pcie_req_monitor   mon;

  function new(string name, uvm_component parent);
    super.new(name, parent);
  endfunction

  function void build_phase(uvm_phase phase);
    super.build_phase(phase);
    if (!uvm_config_db #(pcie_req_agent_cfg)::get(this, "", "cfg", cfg))
      `uvm_fatal("CFG", "pcie_req_agent_cfg not found")
    mon = pcie_req_monitor::type_id::create("mon", this);
    mon.cfg = cfg;
    if (cfg.is_active == UVM_ACTIVE) begin
      seqr = pcie_req_sequencer::type_id::create("seqr", this);
      drv  = pcie_req_driver::type_id::create("drv", this);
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

endclass : pcie_req_agent
