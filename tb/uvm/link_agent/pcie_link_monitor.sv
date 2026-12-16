// =============================================================================
// pcie_link_monitor.sv
// Reassembles TLPs on both link streams and checks the DUT's flow-control
// compliance on its TX side with an independent credit counter.
// =============================================================================
class pcie_link_monitor extends uvm_monitor;
  `uvm_component_utils(pcie_link_monitor)

  pcie_link_agent_cfg  cfg;
  virtual pcie_link_if vif;

  uvm_analysis_port #(pcie_tlp_item) tx_ap;   // DUT -> RC
  uvm_analysis_port #(pcie_tlp_item) rx_ap;   // RC  -> DUT

  // Independent consumed-credit counters for the DUT TX
  protected int unsigned ph_c, pd_c, nph_c, npd_c, cplh_c, cpld_c;

  int unsigned n_tx, n_rx;
  int unsigned n_fc_violation;

  function new(string name, uvm_component parent);
    super.new(name, parent);
  endfunction

  function void build_phase(uvm_phase phase);
    super.build_phase(phase);
    tx_ap = new("tx_ap", this);
    rx_ap = new("rx_ap", this);
  endfunction

  task run_phase(uvm_phase phase);
    fork
      collect_tx();
      collect_rx();
      check_rx_stall();
    join
  endtask

  // ---------------------------------------------------------------------------
  protected task collect_tx();
    bit [31:0] dw[$];
    time       t0;
    forever begin
      @(vif.mon_cb);
      if (vif.mon_cb.link_up !== 1'b1) begin
        ph_c = 0; pd_c = 0; nph_c = 0; npd_c = 0; cplh_c = 0; cpld_c = 0;
        dw.delete();
        continue;
      end
      if (vif.mon_cb.tx_valid && vif.mon_cb.tx_ready) begin
        if (vif.mon_cb.tx_sop) begin
          if (dw.size() != 0) `uvm_error("LINK_MON", "DUT TX: SOP before EOP of previous TLP")
          dw.delete();
          t0 = $time;
          check_tx_credits(vif.mon_cb.tx_data);
        end
        dw.push_back(vif.mon_cb.tx_data);
        if (vif.mon_cb.tx_eop) begin
          pcie_tlp_item t = pcie_tlp_item::type_id::create("dut_tlp");
          if (!t.unpack_dw(dw))
            `uvm_error("LINK_MON", $sformatf("DUT sent a malformed TLP (%s): %s",
                                             t.err.name(), t.convert2string()))
          t.start_time = t0;
          t.end_time   = $time;
          n_tx++;
          `uvm_info("LINK_MON", $sformatf("DUT -> RC : %s", t.convert2string()), UVM_MEDIUM)
          tx_ap.write(t);
          dw.delete();
        end
      end
    end
  endtask

  // Credit compliance: checked at the start of every DUT TLP
  protected function void check_tx_credits(bit [31:0] dw0);
    bit [2:0]    fmt  = dw0[31:29];
    bit [4:0]    typ  = dw0[28:24];
    int unsigned len  = (dw0[9:0] == 0) ? 1024 : dw0[9:0];
    int unsigned dc   = fmt[1] ? pcie_tl_util::data_credits(len) : 0;
    bit [5:0]    inf  = vif.mon_cb.fc_inf;
    bit          ok   = 1;
    string       cls;

    if (typ == 5'b01010) begin                       // completion
      cls = "CPL";
      ok  = pcie_tl_util::fc_ok(vif.mon_cb.fc_cplh_limit, cplh_c, 1,  8,  inf[4]) &&
            pcie_tl_util::fc_ok(vif.mon_cb.fc_cpld_limit, cpld_c, dc, 12, inf[5]);
      cplh_c = (cplh_c + 1) & 8'hFF;
      cpld_c = (cpld_c + dc) & 12'hFFF;
    end else if (fmt[1] && (typ == 5'b00000 || typ[4:3] == 2'b10)) begin   // MWr / MsgD
      cls = "P";
      ok  = pcie_tl_util::fc_ok(vif.mon_cb.fc_ph_limit, ph_c, 1,  8,  inf[0]) &&
            pcie_tl_util::fc_ok(vif.mon_cb.fc_pd_limit, pd_c, dc, 12, inf[1]);
      ph_c = (ph_c + 1) & 8'hFF;
      pd_c = (pd_c + dc) & 12'hFFF;
    end else begin
      cls = "NP";
      ok  = pcie_tl_util::fc_ok(vif.mon_cb.fc_nph_limit, nph_c, 1,  8,  inf[2]) &&
            pcie_tl_util::fc_ok(vif.mon_cb.fc_npd_limit, npd_c, dc, 12, inf[3]);
      nph_c = (nph_c + 1) & 8'hFF;
      npd_c = (npd_c + dc) & 12'hFFF;
    end
    if (!ok) begin
      n_fc_violation++;
      `uvm_error("FC_CHK", $sformatf("DUT sent a %s TLP without enough flow-control credits (dw0=%08h)",
                                     cls, dw0))
    end
  endfunction

  // ---------------------------------------------------------------------------
  protected task collect_rx();
    bit [31:0] dw[$];
    time       t0;
    forever begin
      @(vif.mon_cb);
      if (vif.mon_cb.link_up !== 1'b1) begin
        dw.delete();
        continue;
      end
      if (vif.mon_cb.rx_valid && vif.mon_cb.rx_ready) begin
        if (vif.mon_cb.rx_sop) begin
          dw.delete();
          t0 = $time;
        end
        dw.push_back(vif.mon_cb.rx_data);
        if (vif.mon_cb.rx_eop) begin
          pcie_tlp_item t = pcie_tlp_item::type_id::create("rc_tlp");
          void'(t.unpack_dw(dw));      // err field reports intentional errors
          t.start_time = t0;
          t.end_time   = $time;
          n_rx++;
          `uvm_info("LINK_MON", $sformatf("RC -> DUT : %s", t.convert2string()), UVM_MEDIUM)
          rx_ap.write(t);
          dw.delete();
        end
      end
    end
  endtask

  // With credits obeyed, the DUT RX buffer can never be full
  protected task check_rx_stall();
    forever begin
      @(vif.mon_cb);
      if (cfg.check_rx_no_stall && cfg.obey_dut_credits && vif.mon_cb.link_up === 1'b1 &&
          vif.mon_cb.rx_valid === 1'b1 && vif.mon_cb.rx_ready !== 1'b1)
        `uvm_error("FC_CHK", "DUT de-asserted rx_ready although the RC obeys the advertised credits")
    end
  endtask

  function void report_phase(uvm_phase phase);
    `uvm_info("LINK_MON", $sformatf("TLPs RC->DUT: %0d   DUT->RC: %0d   FC violations: %0d",
                                    n_rx, n_tx, n_fc_violation), UVM_LOW)
  endfunction

endclass : pcie_link_monitor
