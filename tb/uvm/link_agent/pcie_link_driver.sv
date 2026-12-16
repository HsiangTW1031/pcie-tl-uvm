// =============================================================================
// pcie_link_driver.sv
// Drives TLPs into the DUT RX stream (as the Data Link Layer of the RC would)
//   * honours the credits advertised by the DUT (fc_*_alloc)
//   * provides InitFC/UpdateFC credit limits to the DUT TX and returns them
//     after a random latency once the DUT TLP has been "consumed" by the RC
//   * randomises tx_ready back-pressure
// =============================================================================
class pcie_link_driver extends uvm_driver #(pcie_tlp_item);
  `uvm_component_utils(pcie_link_driver)

  pcie_link_agent_cfg  cfg;
  virtual pcie_link_if vif;

  // DUT TX TLPs observed by the monitor (used to return credits)
  uvm_tlm_analysis_fifo #(pcie_tlp_item) dut_tx_fifo;

  // Credits consumed by our RX-side transmissions (towards the DUT)
  protected int unsigned ph_cons, pd_cons, nph_cons, npd_cons;
  // Credit limits we advertise to the DUT
  protected int unsigned ph_lim, pd_lim, nph_lim, npd_lim, cplh_lim, cpld_lim;
  // Time of the latest clocking-block event seen (see sync_cb)
  protected time last_cb = -1;

  function new(string name, uvm_component parent);
    super.new(name, parent);
  endfunction

  function void build_phase(uvm_phase phase);
    super.build_phase(phase);
    dut_tx_fifo = new("dut_tx_fifo", this);
  endfunction

  // ---------------------------------------------------------------------------
  task run_phase(uvm_phase phase);
    reset_signals();
    @(posedge vif.rst_n);
    repeat (cfg.link_up_delay) @(vif.drv_cb);
    vif.drv_cb.link_up <= 1'b1;
    @(vif.drv_cb);
    fork
      drive_tlps();
      drive_tx_ready();
      return_credits();
    join
  endtask

  protected task reset_signals();
    ph_cons  = 0; pd_cons  = 0; nph_cons = 0; npd_cons = 0;
    ph_lim   = cfg.init_ph   & 8'hFF;
    pd_lim   = cfg.init_pd   & 12'hFFF;
    nph_lim  = cfg.init_nph  & 8'hFF;
    npd_lim  = cfg.init_npd  & 12'hFFF;
    cplh_lim = cfg.init_cplh & 8'hFF;
    cpld_lim = cfg.init_cpld & 12'hFFF;
    vif.link_up       <= 1'b0;
    vif.rx_valid      <= 1'b0;
    vif.rx_data       <= '0;
    vif.rx_sop        <= 1'b0;
    vif.rx_eop        <= 1'b0;
    vif.tx_ready      <= 1'b0;
    vif.fc_inf        <= cfg.fc_inf;
    update_limits_now();
  endtask

  protected task update_limits_now();
    vif.fc_ph_limit   <= 8'(ph_lim);
    vif.fc_pd_limit   <= 12'(pd_lim);
    vif.fc_nph_limit  <= 8'(nph_lim);
    vif.fc_npd_limit  <= 12'(npd_lim);
    vif.fc_cplh_limit <= 8'(cplh_lim);
    vif.fc_cpld_limit <= 12'(cpld_lim);
  endtask

  // ---------------------------------------------------------------------------
  // TLP transmission towards the DUT
  // ---------------------------------------------------------------------------
  protected task drive_tlps();
    pcie_tlp_item t;
    bit [31:0]    dw[$];
    forever begin
      seq_item_port.get_next_item(t);
      sync_cb();
      repeat (t.idle_cycles) @(vif.drv_cb);
      wait_for_credits(t);
      t.pack_dw(dw);
      `uvm_info("LINK_DRV", $sformatf("RC -> DUT : %s", t.convert2string()), UVM_HIGH)
      for (int i = 0; i < dw.size(); i++) begin
        if (t.bubbles && i > 0 && $urandom_range(0, 3) == 0) begin
          vif.drv_cb.rx_valid <= 1'b0;
          repeat ($urandom_range(1, 3)) @(vif.drv_cb);
        end
        vif.drv_cb.rx_valid <= 1'b1;
        vif.drv_cb.rx_data  <= dw[i];
        vif.drv_cb.rx_sop   <= (i == 0);
        vif.drv_cb.rx_eop   <= (i == dw.size() - 1);
        do @(vif.drv_cb); while (vif.drv_cb.rx_ready !== 1'b1);
      end
      vif.drv_cb.rx_valid <= 1'b0;
      vif.drv_cb.rx_sop   <= 1'b0;
      vif.drv_cb.rx_eop   <= 1'b0;
      seq_item_port.item_done();
    end
  endtask

  // Credits the DUT consumes / releases for a TLP (header length field based)
  protected function void credits_of(pcie_tlp_item t, output int unsigned ph, output int unsigned pd,
                                     output int unsigned nph, output int unsigned npd);
    int unsigned dc = t.has_data() ? pcie_tl_util::data_credits(t.len) : 0;
    ph = 0; pd = 0; nph = 0; npd = 0;
    if (t.err == ERR_BAD_TYPE) return;   // DUT cannot classify it: no credit accounting
    if (pcie_tl_util::is_posted(t.kind)) begin
      ph = 1; pd = dc;
    end else if (pcie_tl_util::is_nonposted(t.kind)) begin
      nph = 1; npd = dc;
    end
  endfunction

  protected task wait_for_credits(pcie_tlp_item t);
    int unsigned ph, pd, nph, npd;
    credits_of(t, ph, pd, nph, npd);
    if (cfg.obey_dut_credits) begin
      while (!(pcie_tl_util::fc_ok(vif.drv_cb.fc_ph_alloc,  ph_cons,  ph,  8,  0) &&
               pcie_tl_util::fc_ok(vif.drv_cb.fc_pd_alloc,  pd_cons,  pd,  12, 0) &&
               pcie_tl_util::fc_ok(vif.drv_cb.fc_nph_alloc, nph_cons, nph, 8,  0) &&
               pcie_tl_util::fc_ok(vif.drv_cb.fc_npd_alloc, npd_cons, npd, 12, 0)))
        @(vif.drv_cb);
    end
    ph_cons  = (ph_cons  + ph)  & 8'hFF;
    pd_cons  = (pd_cons  + pd)  & 12'hFFF;
    nph_cons = (nph_cons + nph) & 8'hFF;
    npd_cons = (npd_cons + npd) & 12'hFFF;
  endtask

  // ---------------------------------------------------------------------------
  // DUT TX back-pressure
  // ---------------------------------------------------------------------------
  protected task drive_tx_ready();
    forever begin
      vif.drv_cb.tx_ready <= ($urandom_range(1, 100) <= cfg.tx_ready_pct);
      @(vif.drv_cb);
      last_cb = $time;
    end
  endtask

  // An item may arrive at a clock edge *before* that edge's clocking event has
  // triggered (e.g. a sequence waiting on @(posedge clk)). Driving it right away
  // and then waiting @(drv_cb) would sample the handshake at that very edge,
  // before the DUT ever saw valid. Align to a clocking event first.
  protected task sync_cb();
    if (last_cb != $time) @(vif.drv_cb);
  endtask

  // ---------------------------------------------------------------------------
  // UpdateFC: return the credits of every TLP the DUT sent, after a delay
  // ---------------------------------------------------------------------------
  protected task return_credits();
    pcie_tlp_item t;
    forever begin
      dut_tx_fifo.get(t);
      fork
        begin
          pcie_tlp_item tt = t;
          int unsigned  dc = tt.has_data() ? pcie_tl_util::data_credits(tt.len) : 0;
          repeat ($urandom_range(cfg.credit_ret_min, cfg.credit_ret_max)) @(vif.drv_cb);
          if (pcie_tl_util::is_posted(tt.kind)) begin
            ph_lim = (ph_lim + 1)  & 8'hFF;
            pd_lim = (pd_lim + dc) & 12'hFFF;
          end else if (pcie_tl_util::is_nonposted(tt.kind)) begin
            nph_lim = (nph_lim + 1)  & 8'hFF;
            npd_lim = (npd_lim + dc) & 12'hFFF;
          end else begin
            cplh_lim = (cplh_lim + 1)  & 8'hFF;
            cpld_lim = (cpld_lim + dc) & 12'hFFF;
          end
          vif.drv_cb.fc_ph_limit   <= 8'(ph_lim);
          vif.drv_cb.fc_pd_limit   <= 12'(pd_lim);
          vif.drv_cb.fc_nph_limit  <= 8'(nph_lim);
          vif.drv_cb.fc_npd_limit  <= 12'(npd_lim);
          vif.drv_cb.fc_cplh_limit <= 8'(cplh_lim);
          vif.drv_cb.fc_cpld_limit <= 12'(cpld_lim);
        end
      join_none
    end
  endtask

endclass : pcie_link_driver
