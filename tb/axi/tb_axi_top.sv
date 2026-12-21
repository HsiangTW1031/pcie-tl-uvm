// =============================================================================
// tb_axi_top.sv
// UVM testbench top of the Stage 2 AXI bridge (docs/stage2_axi_bridge.md 12.2)
//
//   * clock / reset as tb/tb_top.sv (4 ns clock, reset low for 10 cycles)
//   * pcie_tl_axi_top with the TL parameters of tb_top (= pcie_tl_env_cfg)
//   * link_if   : link side, driven by the existing link agent (RC + DLL)
//   * req_if / tgt_if : PASSIVE copies of the internal requester / target ports
//                 of u_tl (hierarchical references, TB only), observed by the
//                 existing req / tgt monitors and the TL scoreboard
//   * s_if / m_if : S_AXI / M_AXI (16-bit ID fields, the DUT uses the low bits)
//   * p_if      : APB + irq
//   * the bind checkers of tb/axi/sva (12.5), as tb/axi/smoke/tb_axi_smoke.sv
//
// Bridge parameters can be overridden (Verilator -G / VCS -pvalue+); they are
// published to the test through uvm_config_db #(int) "<NAME>".
// =============================================================================
`timescale 1ns/1ps

module tb_axi_top #(
  parameter int S_AXI_ID_W    = 8,
  parameter int M_AXI_ID_W    = 1,
  parameter int ATU_NUM       = 4,
  parameter int OB_WBUF_DW    = 128,
  parameter int OB_WSEG_DEPTH = 4,
  parameter int OB_RBUF_DW    = 512,
  parameter int OB_RSEG_MAX   = 8,
  parameter int OB_AR_DEPTH   = 2,
  parameter int IB_RD_MAX     = 8,
  parameter int IB_WR_MAX     = 1
);
  import uvm_pkg::*;
  import pcie_tl_uvm_pkg::*;
  import pcie_axi_uvm_pkg::*;

  logic clk;
  logic rst_n;
  logic por_n;                      // power-on reset

  initial begin
    clk = 1'b0;
    forever #2 clk = ~clk;          // 250 MHz
  end

  initial begin
    por_n = 1'b0;
    repeat (10) @(posedge clk);
    por_n = 1'b1;
  end

  // testbench control: reset in the middle of the test (AX-48), expected
  // assertion failures of the negative test AX-47
  pcie_axi_tb_ctl_if ctl_if (.clk(clk));
  assign rst_n = por_n & ctl_if.rst_req_n;

  // ---------------------------------------------------------------------------
  // Interfaces
  // ---------------------------------------------------------------------------
  pcie_link_if link_if (.clk(clk), .rst_n(rst_n));
  pcie_req_if  req_if  (.clk(clk), .rst_n(rst_n));
  pcie_tgt_if  tgt_if  (.clk(clk), .rst_n(rst_n));
  axi4_if      s_if    (.clk(clk), .rst_n(rst_n));
  axi4_if      m_if    (.clk(clk), .rst_n(rst_n));
  apb_if       p_if    (.clk(clk), .rst_n(rst_n));
  assign req_if.link_up = link_if.link_up;
  assign tgt_if.link_up = link_if.link_up;

  // ---------------------------------------------------------------------------
  // Copies into interface variables that are clocking-block outputs
  //   * passive requester / target ports (copies of the u_tl ports): the
  //     (passive, never started) existing drivers reset them with nonblocking
  //     assignments through the virtual interface
  //   * every DUT output on s_if / m_if: each axi4_if variable is an output of
  //     mst_cb or slv_cb (the unused role of that instance)
  // IEEE 1800 does not allow a continuous assignment (or an output port
  // connection) to a variable that also has procedural / clocking-block
  // drivers, so the other simulators get a procedural copy. The copy runs once
  // at time 0 and then on every change of the source: always @(*) would miss a
  // source that never changes after time 0 (cpl_ready is a constant 1).
  // On Verilator a procedural copy next to the nonblocking writers is an error
  // (BLKANDNBLK), a continuous assignment is accepted.
  // ---------------------------------------------------------------------------
`ifdef VERILATOR
  `define AXI_TB_COPY(dst, src) assign dst = src;
`else
  `define AXI_TB_COPY(dst, src) initial begin dst = src; forever @(src) dst = src; end
`endif
  `AXI_TB_COPY(req_if.req_valid, dut.req_valid)
  `AXI_TB_COPY(req_if.req_wr, dut.req_wr)
  `AXI_TB_COPY(req_if.req_addr, dut.req_addr)
  `AXI_TB_COPY(req_if.req_len, dut.req_len)
  `AXI_TB_COPY(req_if.req_first_be, dut.req_first_be)
  `AXI_TB_COPY(req_if.req_last_be, dut.req_last_be)
  `AXI_TB_COPY(req_if.wd_valid, dut.wd_valid)
  `AXI_TB_COPY(req_if.wd_data, dut.wd_data)
  `AXI_TB_COPY(req_if.wd_last, dut.wd_last)
  `AXI_TB_COPY(req_if.cpl_ready, dut.cpl_ready)
  `AXI_TB_COPY(tgt_if.wr_ready, dut.tgt_wr_ready)
  `AXI_TB_COPY(tgt_if.rd_ready, dut.tgt_rd_ready)
  `AXI_TB_COPY(tgt_if.rdata_valid, dut.tgt_rdata_valid)
  `AXI_TB_COPY(tgt_if.rdata, dut.tgt_rdata)
  assign req_if.req_ready      = dut.req_ready;
  assign req_if.req_tag        = dut.req_tag;
  assign req_if.wd_ready       = dut.wd_ready;
  assign req_if.cpl_valid      = dut.cpl_valid;
  assign req_if.cpl_data       = dut.cpl_data;
  assign req_if.cpl_sop        = dut.cpl_sop;
  assign req_if.cpl_eop        = dut.cpl_eop;
  assign req_if.cpl_last       = dut.cpl_last;
  assign req_if.cpl_tag        = dut.cpl_tag;
  assign req_if.cpl_status     = dut.cpl_status;
  assign req_if.cpl_byte_count = dut.cpl_byte_count;
  assign req_if.cpl_lower_addr = dut.cpl_lower_addr;
  assign req_if.cpl_poisoned   = dut.cpl_poisoned;
  assign req_if.cto_valid      = dut.cto_valid;
  assign req_if.cto_tag        = dut.cto_tag;
  assign tgt_if.wr_valid       = dut.tgt_wr_valid;
  assign tgt_if.wr_addr        = dut.tgt_wr_addr;
  assign tgt_if.wr_data        = dut.tgt_wr_data;
  assign tgt_if.wr_be          = dut.tgt_wr_be;
  assign tgt_if.rd_valid       = dut.tgt_rd_valid;
  assign tgt_if.rd_addr        = dut.tgt_rd_addr;

  // ---------------------------------------------------------------------------
  // DUT outputs of S_AXI / M_AXI (copied into s_if / m_if, see AXI_TB_COPY);
  // ID width adaptation (interface ID fields are 16 bits)
  // ---------------------------------------------------------------------------
  logic [S_AXI_ID_W-1:0] s_bid, s_rid;
  logic                  s_awready, s_wready, s_bvalid, s_arready, s_rlast, s_rvalid;
  logic [1:0]            s_bresp, s_rresp;
  logic [M_AXI_ID_W-1:0] m_awid, m_arid;
  logic [31:0]           m_awaddr, m_wdata, m_araddr;
  logic [7:0]            m_awlen, m_arlen;
  logic [2:0]            m_awsize, m_awprot, m_arsize, m_arprot;
  logic [1:0]            m_awburst, m_arburst;
  logic                  m_awlock, m_awvalid, m_wlast, m_wvalid, m_bready, m_arlock, m_arvalid, m_rready;
  logic [3:0]            m_awcache, m_awqos, m_wstrb, m_arcache, m_arqos;

  // Checker sanity (+define+AXI_TB_MUTATE): corrupt one data bit of S_AXI W
  // (towards the DUT) and of S_AXI R (towards the TB); the scoreboards must fail.
  logic [31:0] s_wdata, s_rdata;
`ifdef AXI_TB_MUTATE
  assign s_wdata = s_if.wdata ^ 32'h0000_0100;
  `AXI_TB_COPY(s_if.rdata, s_rdata ^ 32'h0001_0000)
`else
  assign s_wdata = s_if.wdata;
  `AXI_TB_COPY(s_if.rdata, s_rdata)
`endif
  `AXI_TB_COPY(s_if.awready, s_awready)
  `AXI_TB_COPY(s_if.wready,  s_wready)
  `AXI_TB_COPY(s_if.bid,     16'(s_bid))
  `AXI_TB_COPY(s_if.bresp,   s_bresp)
  `AXI_TB_COPY(s_if.bvalid,  s_bvalid)
  `AXI_TB_COPY(s_if.arready, s_arready)
  `AXI_TB_COPY(s_if.rid,     16'(s_rid))
  `AXI_TB_COPY(s_if.rresp,   s_rresp)
  `AXI_TB_COPY(s_if.rlast,   s_rlast)
  `AXI_TB_COPY(s_if.rvalid,  s_rvalid)
  `AXI_TB_COPY(m_if.awid,    16'(m_awid))
  `AXI_TB_COPY(m_if.awaddr,  m_awaddr)
  `AXI_TB_COPY(m_if.awlen,   m_awlen)
  `AXI_TB_COPY(m_if.awsize,  m_awsize)
  `AXI_TB_COPY(m_if.awburst, m_awburst)
  `AXI_TB_COPY(m_if.awlock,  m_awlock)
  `AXI_TB_COPY(m_if.awcache, m_awcache)
  `AXI_TB_COPY(m_if.awprot,  m_awprot)
  `AXI_TB_COPY(m_if.awqos,   m_awqos)
  `AXI_TB_COPY(m_if.awvalid, m_awvalid)
  `AXI_TB_COPY(m_if.wdata,   m_wdata)
  `AXI_TB_COPY(m_if.wstrb,   m_wstrb)
  `AXI_TB_COPY(m_if.wlast,   m_wlast)
  `AXI_TB_COPY(m_if.wvalid,  m_wvalid)
  `AXI_TB_COPY(m_if.bready,  m_bready)
  `AXI_TB_COPY(m_if.arid,    16'(m_arid))
  `AXI_TB_COPY(m_if.araddr,  m_araddr)
  `AXI_TB_COPY(m_if.arlen,   m_arlen)
  `AXI_TB_COPY(m_if.arsize,  m_arsize)
  `AXI_TB_COPY(m_if.arburst, m_arburst)
  `AXI_TB_COPY(m_if.arlock,  m_arlock)
  `AXI_TB_COPY(m_if.arcache, m_arcache)
  `AXI_TB_COPY(m_if.arprot,  m_arprot)
  `AXI_TB_COPY(m_if.arqos,   m_arqos)
  `AXI_TB_COPY(m_if.arvalid, m_arvalid)
  `AXI_TB_COPY(m_if.rready,  m_rready)
  `undef AXI_TB_COPY

  // ---------------------------------------------------------------------------
  // DUT (TL parameters must match pcie_tl_env_cfg defaults)
  // ---------------------------------------------------------------------------
  pcie_tl_axi_top #(
    .VENDOR_ID      (16'hFEED),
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
    .CTO_TICK_CYCLES(4),         // = pcie_tl_env_cfg.cto_tick_cycles
    .S_AXI_ID_W     (S_AXI_ID_W),
    .M_AXI_ID_W     (M_AXI_ID_W),
    .ATU_NUM        (ATU_NUM),
    .OB_WBUF_DW     (OB_WBUF_DW),
    .OB_WSEG_DEPTH  (OB_WSEG_DEPTH),
    .OB_RBUF_DW     (OB_RBUF_DW),
    .OB_RSEG_MAX    (OB_RSEG_MAX),
    .OB_AR_DEPTH    (OB_AR_DEPTH),
    .IB_RD_MAX      (IB_RD_MAX),
    .IB_WR_MAX      (IB_WR_MAX)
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
    .cfg_mem_en        (tgt_if.cfg_mem_en),
    .cfg_bus_master_en (tgt_if.cfg_bus_master_en),
    .cfg_completer_id  (tgt_if.cfg_completer_id),
    .cfg_mps           (tgt_if.cfg_mps),
    .err_malformed     (tgt_if.err_malformed),
    .err_ur            (tgt_if.err_ur),
    .err_unexp_cpl     (tgt_if.err_unexp_cpl),
    .err_poisoned      (tgt_if.err_poisoned),
    .err_cpl_timeout   (tgt_if.err_cpl_timeout),
    .irq               (p_if.irq),
    // S_AXI
    .s_axi_awid        (s_if.awid[S_AXI_ID_W-1:0]),
    .s_axi_awaddr      (s_if.awaddr),
    .s_axi_awlen       (s_if.awlen),
    .s_axi_awsize      (s_if.awsize),
    .s_axi_awburst     (s_if.awburst),
    .s_axi_awlock      (s_if.awlock),
    .s_axi_awcache     (s_if.awcache),
    .s_axi_awprot      (s_if.awprot),
    .s_axi_awqos       (s_if.awqos),
    .s_axi_awvalid     (s_if.awvalid),
    .s_axi_awready     (s_awready),
    .s_axi_wdata       (s_wdata),
    .s_axi_wstrb       (s_if.wstrb),
    .s_axi_wlast       (s_if.wlast),
    .s_axi_wvalid      (s_if.wvalid),
    .s_axi_wready      (s_wready),
    .s_axi_bid         (s_bid),
    .s_axi_bresp       (s_bresp),
    .s_axi_bvalid      (s_bvalid),
    .s_axi_bready      (s_if.bready),
    .s_axi_arid        (s_if.arid[S_AXI_ID_W-1:0]),
    .s_axi_araddr      (s_if.araddr),
    .s_axi_arlen       (s_if.arlen),
    .s_axi_arsize      (s_if.arsize),
    .s_axi_arburst     (s_if.arburst),
    .s_axi_arlock      (s_if.arlock),
    .s_axi_arcache     (s_if.arcache),
    .s_axi_arprot      (s_if.arprot),
    .s_axi_arqos       (s_if.arqos),
    .s_axi_arvalid     (s_if.arvalid),
    .s_axi_arready     (s_arready),
    .s_axi_rid         (s_rid),
    .s_axi_rdata       (s_rdata),
    .s_axi_rresp       (s_rresp),
    .s_axi_rlast       (s_rlast),
    .s_axi_rvalid      (s_rvalid),
    .s_axi_rready      (s_if.rready),
    // M_AXI
    .m_axi_awid        (m_awid),
    .m_axi_awaddr      (m_awaddr),
    .m_axi_awlen       (m_awlen),
    .m_axi_awsize      (m_awsize),
    .m_axi_awburst     (m_awburst),
    .m_axi_awlock      (m_awlock),
    .m_axi_awcache     (m_awcache),
    .m_axi_awprot      (m_awprot),
    .m_axi_awqos       (m_awqos),
    .m_axi_awvalid     (m_awvalid),
    .m_axi_awready     (m_if.awready),
    .m_axi_wdata       (m_wdata),
    .m_axi_wstrb       (m_wstrb),
    .m_axi_wlast       (m_wlast),
    .m_axi_wvalid      (m_wvalid),
    .m_axi_wready      (m_if.wready),
    .m_axi_bid         (m_if.bid[M_AXI_ID_W-1:0]),
    .m_axi_bresp       (m_if.bresp),
    .m_axi_bvalid      (m_if.bvalid),
    .m_axi_bready      (m_bready),
    .m_axi_arid        (m_arid),
    .m_axi_araddr      (m_araddr),
    .m_axi_arlen       (m_arlen),
    .m_axi_arsize      (m_arsize),
    .m_axi_arburst     (m_arburst),
    .m_axi_arlock      (m_arlock),
    .m_axi_arcache     (m_arcache),
    .m_axi_arprot      (m_arprot),
    .m_axi_arqos       (m_arqos),
    .m_axi_arvalid     (m_arvalid),
    .m_axi_arready     (m_if.arready),
    .m_axi_rid         (m_if.rid[M_AXI_ID_W-1:0]),
    .m_axi_rdata       (m_if.rdata),
    .m_axi_rresp       (m_if.rresp),
    .m_axi_rlast       (m_if.rlast),
    .m_axi_rvalid      (m_if.rvalid),
    .m_axi_rready      (m_rready),
    // APB
    .paddr             (p_if.paddr),
    .pprot             (p_if.pprot),
    .psel              (p_if.psel),
    .penable           (p_if.penable),
    .pwrite            (p_if.pwrite),
    .pwdata            (p_if.pwdata),
    .pstrb             (p_if.pstrb),
    .prdata            (p_if.prdata),
    .pready            (p_if.pready),
    .pslverr           (p_if.pslverr)
  );

  // ---------------------------------------------------------------------------
  // Bind checkers (docs/stage2_axi_bridge.md 12.5)
  // ---------------------------------------------------------------------------
`ifndef PCIE_NO_SVA
  bind pcie_tl_top pcie_axi_tl_chk u_axi_tl_chk (
    .clk(clk), .rst_n(rst_n), .link_up(link_up), .bus_master_en(bus_master_en),
    .mps(mps), .mrrs(mrrs),
    .req_valid(req_valid), .req_ready(req_ready), .req_wr(req_wr), .req_addr(req_addr),
    .req_len(req_len), .req_first_be(req_first_be), .req_last_be(req_last_be),
    .wd_valid(wd_valid), .wd_ready(wd_ready), .wd_last(wd_last), .cpl_ready(cpl_ready),
    .tgt_rd_valid(tgt_rd_valid), .tgt_rd_ready(tgt_rd_ready), .tgt_rdata_valid(tgt_rdata_valid));

  bind pcie_axi_ib pcie_axi_ib_chk #(.IB_WR_MAX(IB_WR_MAX), .IB_RD_MAX(IB_RD_MAX)) u_ib_chk (
    .clk(clk), .rst_n(rst_n), .wr_out(wr_out), .rd_out(rd_out), .wr_ahead(wr_ahead),
    .aw_v(aw_v), .w_v(w_v), .m_axi_awready(m_axi_awready), .m_axi_wready(m_axi_wready),
    .tgt_wr_ready(tgt_wr_ready), .tgt_rd_valid(tgt_rd_valid),
    .tgt_rd_ready(tgt_rd_ready), .tgt_rdata_valid(tgt_rdata_valid),
    .sq_head_syn(sq_head_syn), .m_axi_rready(m_axi_rready));

  bind pcie_axi_ob_rd pcie_axi_ob_rd_chk #(.OB_RBUF_DW(OB_RBUF_DW)) u_ob_rd_chk (
    .clk(clk), .rst_n(rst_n), .rb_used(rb_used), .cpl_ready(cpl_ready));

  bind pcie_axi_regs pcie_axi_regs_chk u_regs_chk (
    .clk(clk), .rst_n(rst_n), .irq(irq), .int_status_q(int_status_q), .int_enable_q(int_enable_q),
    .int_set(int_set), .int_clr(int_clr));

  // AX-47: expected failures of the D-01 MRd length assertion are counted
  always @(ctl_if.mrrs_expect) dut.u_tl.u_axi_tl_chk.mrrs_expect = ctl_if.mrrs_expect;
  assign ctl_if.n_mrrs_viol = dut.u_tl.u_axi_tl_chk.n_mrrs_viol;
  assign ctl_if.n_set_clr   = dut.u_regs.u_regs_chk.n_set_clr;
`endif

  // ---------------------------------------------------------------------------
  // UVM
  // ---------------------------------------------------------------------------
  initial begin
    uvm_config_db #(virtual pcie_link_if)::set(null, "uvm_test_top", "link_vif",  link_if);
    uvm_config_db #(virtual pcie_req_if) ::set(null, "uvm_test_top", "req_vif",   req_if);
    uvm_config_db #(virtual pcie_tgt_if) ::set(null, "uvm_test_top", "tgt_vif",   tgt_if);
    uvm_config_db #(virtual axi4_if)     ::set(null, "uvm_test_top", "s_axi_vif", s_if);
    uvm_config_db #(virtual axi4_if)     ::set(null, "uvm_test_top", "m_axi_vif", m_if);
    uvm_config_db #(virtual apb_if)      ::set(null, "uvm_test_top", "apb_vif",   p_if);
    uvm_config_db #(virtual pcie_axi_tb_ctl_if)::set(null, "uvm_test_top", "ctl_vif", ctl_if);
    uvm_config_db #(int)::set(null, "uvm_test_top", "S_AXI_ID_W",    S_AXI_ID_W);
    uvm_config_db #(int)::set(null, "uvm_test_top", "M_AXI_ID_W",    M_AXI_ID_W);
    uvm_config_db #(int)::set(null, "uvm_test_top", "ATU_NUM",       ATU_NUM);
    uvm_config_db #(int)::set(null, "uvm_test_top", "OB_WBUF_DW",    OB_WBUF_DW);
    uvm_config_db #(int)::set(null, "uvm_test_top", "OB_WSEG_DEPTH", OB_WSEG_DEPTH);
    uvm_config_db #(int)::set(null, "uvm_test_top", "OB_RBUF_DW",    OB_RBUF_DW);
    uvm_config_db #(int)::set(null, "uvm_test_top", "OB_RSEG_MAX",   OB_RSEG_MAX);
    uvm_config_db #(int)::set(null, "uvm_test_top", "OB_AR_DEPTH",   OB_AR_DEPTH);
    uvm_config_db #(int)::set(null, "uvm_test_top", "IB_RD_MAX",     IB_RD_MAX);
    uvm_config_db #(int)::set(null, "uvm_test_top", "IB_WR_MAX",     IB_WR_MAX);
    run_test();
  end

// Waveform dump: compile with +define+DUMP_FSDB (VCS/Verdi) or +define+DUMP_VCD.
// The file name comes from +WAVE_FILE=<name> (Makefile.axi passes
// <test>_<seed>.fsdb), default waves_axi.fsdb / waves_axi.vcd.
`ifdef DUMP_FSDB
  initial begin
    string wf;
    if (!$value$plusargs("WAVE_FILE=%s", wf)) wf = "waves_axi.fsdb";
    $fsdbDumpfile(wf);
    $fsdbDumpvars(0, tb_axi_top, "+all");
  end
`elsif DUMP_VCD
  initial begin
    string wf;
    if (!$value$plusargs("WAVE_FILE=%s", wf)) wf = "waves_axi.vcd";
    $dumpfile(wf);
    $dumpvars(0, tb_axi_top);
  end
`endif

endmodule : tb_axi_top
