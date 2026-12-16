// =============================================================================
// tb_top.sv
// UVM testbench top: clock/reset, DUT, interfaces
// =============================================================================
`timescale 1ns/1ps

module tb_top;
  import uvm_pkg::*;
  import pcie_tl_uvm_pkg::*;

  logic clk;
  logic rst_n;

  initial begin
    clk = 1'b0;
    forever #2 clk = ~clk;          // 250 MHz
  end

  initial begin
    rst_n = 1'b0;
    repeat (10) @(posedge clk);
    rst_n = 1'b1;
  end

  pcie_link_if link_if (.clk(clk), .rst_n(rst_n));
  pcie_req_if  req_if  (.clk(clk), .rst_n(rst_n));
  pcie_tgt_if  tgt_if  (.clk(clk), .rst_n(rst_n));
  assign req_if.link_up = link_if.link_up;
  assign tgt_if.link_up = link_if.link_up;

  // Must match pcie_tl_env_cfg defaults
  pcie_tl_top #(
    .VENDOR_ID      (16'h1D0F),
    .DEVICE_ID      (16'hC0DE),
    .REVISION_ID    (8'h01),
    .CLASS_CODE     (24'h058000),
    .BAR0_SIZE_LOG2 (12),
    .MPS_SUPPORTED  (3'd1),
    .RX_PH_CREDITS  (8),
    .RX_PD_CREDITS  (64),
    .RX_NPH_CREDITS (8),
    .RX_NPD_CREDITS (8),
    .RX_FIFO_DEPTH  (2048),
    .CTO_TICK_CYCLES(4)          // "1 us" = 4 cycles: keeps completion timeouts short
  ) dut (
    .clk               (clk),
    .rst_n             (rst_n),
    .link_up           (link_if.link_up),
    .tx_valid          (link_if.tx_valid),
    .tx_ready          (link_if.tx_ready),
    .tx_data           (link_if.tx_data),
    .tx_sop            (link_if.tx_sop),
    .tx_eop            (link_if.tx_eop),
    .rx_valid          (link_if.rx_valid),
    .rx_ready          (link_if.rx_ready),
    .rx_data           (link_if.rx_data),
    .rx_sop            (link_if.rx_sop),
    .rx_eop            (link_if.rx_eop),
    .fc_ph_limit       (link_if.fc_ph_limit),
    .fc_pd_limit       (link_if.fc_pd_limit),
    .fc_nph_limit      (link_if.fc_nph_limit),
    .fc_npd_limit      (link_if.fc_npd_limit),
    .fc_cplh_limit     (link_if.fc_cplh_limit),
    .fc_cpld_limit     (link_if.fc_cpld_limit),
    .fc_inf            (link_if.fc_inf),
    .fc_ph_cons        (link_if.fc_ph_cons),
    .fc_pd_cons        (link_if.fc_pd_cons),
    .fc_nph_cons       (link_if.fc_nph_cons),
    .fc_npd_cons       (link_if.fc_npd_cons),
    .fc_cplh_cons      (link_if.fc_cplh_cons),
    .fc_cpld_cons      (link_if.fc_cpld_cons),
    .fc_ph_alloc       (link_if.fc_ph_alloc),
    .fc_pd_alloc       (link_if.fc_pd_alloc),
    .fc_nph_alloc      (link_if.fc_nph_alloc),
    .fc_npd_alloc      (link_if.fc_npd_alloc),
    .req_valid         (req_if.req_valid),
    .req_ready         (req_if.req_ready),
    .req_wr            (req_if.req_wr),
    .req_addr          (req_if.req_addr),
    .req_len           (req_if.req_len),
    .req_first_be      (req_if.req_first_be),
    .req_last_be       (req_if.req_last_be),
    .req_tag           (req_if.req_tag),
    .wd_valid          (req_if.wd_valid),
    .wd_ready          (req_if.wd_ready),
    .wd_data           (req_if.wd_data),
    .wd_last           (req_if.wd_last),
    .cpl_valid         (req_if.cpl_valid),
    .cpl_ready         (req_if.cpl_ready),
    .cpl_data          (req_if.cpl_data),
    .cpl_sop           (req_if.cpl_sop),
    .cpl_eop           (req_if.cpl_eop),
    .cpl_last          (req_if.cpl_last),
    .cpl_tag           (req_if.cpl_tag),
    .cpl_status        (req_if.cpl_status),
    .cpl_byte_count    (req_if.cpl_byte_count),
    .cpl_lower_addr    (req_if.cpl_lower_addr),
    .cpl_poisoned      (req_if.cpl_poisoned),
    .cto_valid         (req_if.cto_valid),
    .cto_tag           (req_if.cto_tag),
    .tgt_wr_valid      (tgt_if.wr_valid),
    .tgt_wr_ready      (tgt_if.wr_ready),
    .tgt_wr_addr       (tgt_if.wr_addr),
    .tgt_wr_data       (tgt_if.wr_data),
    .tgt_wr_be         (tgt_if.wr_be),
    .tgt_rd_valid      (tgt_if.rd_valid),
    .tgt_rd_ready      (tgt_if.rd_ready),
    .tgt_rd_addr       (tgt_if.rd_addr),
    .tgt_rdata_valid   (tgt_if.rdata_valid),
    .tgt_rdata         (tgt_if.rdata),
    .cfg_mem_en        (tgt_if.cfg_mem_en),
    .cfg_bus_master_en (tgt_if.cfg_bus_master_en),
    .cfg_completer_id  (tgt_if.cfg_completer_id),
    .cfg_mps           (tgt_if.cfg_mps),
    .err_malformed     (tgt_if.err_malformed),
    .err_ur            (tgt_if.err_ur),
    .err_unexp_cpl     (tgt_if.err_unexp_cpl),
    .err_poisoned      (tgt_if.err_poisoned),
    .err_cpl_timeout   (tgt_if.err_cpl_timeout)
  );

  initial begin
    uvm_config_db #(virtual pcie_link_if)::set(null, "uvm_test_top", "link_vif", link_if);
    uvm_config_db #(virtual pcie_req_if) ::set(null, "uvm_test_top", "req_vif",  req_if);
    uvm_config_db #(virtual pcie_tgt_if) ::set(null, "uvm_test_top", "tgt_vif",  tgt_if);
    run_test();
  end

// Waveform dump: compile with +define+DUMP_FSDB (VCS/Verdi) or +define+DUMP_VCD.
// The file name comes from +WAVE_FILE=<name> (the VCS Makefile passes
// <test>_<seed>.fsdb), default waves.fsdb / waves.vcd.
`ifdef DUMP_FSDB
  initial begin
    string wf;
    if (!$value$plusargs("WAVE_FILE=%s", wf)) wf = "waves.fsdb";
    $fsdbDumpfile(wf);
    $fsdbDumpvars(0, tb_top, "+all");
  end
`elsif DUMP_VCD
  initial begin
    string wf;
    if (!$value$plusargs("WAVE_FILE=%s", wf)) wf = "waves.vcd";
    $dumpfile(wf);
    $dumpvars(0, tb_top);
  end
`endif

endmodule : tb_top
