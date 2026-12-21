// =============================================================================
// pcie_tl_axi_top.sv
// Stage 2: AXI bridge around the unmodified PCIe Transaction Layer (pcie_tl_top)
// (docs/stage2_axi_bridge.md)
//
//   S_AXI (AXI4 slave, 32-bit)  : outbound  AW/W -> MWr, AR -> MRd, CplD -> R
//   M_AXI (AXI4 master, 32-bit) : inbound   BAR0 tgt_* -> single-beat AXI
//   APB4                        : registers, irq (local SoC interrupt)
//   Link side (tx_*, rx_*, fc_*, link_up) and cfg_* / err_* are passed through
//   to / from u_tl unchanged.
//
//    SoC side                     bridge (rtl/axi)                          PCIe side
//
//                  +-------+
//  S_AXI AW/W  --->| ob_wr |--- ws_* ---+
//  S_AXI B     <---|       |            |
//                  +-------+            v
//                   u_atu_wr        +--------+  req_*, wd_*   +--------------+
//                                   | ob_arb |--------------->|              |---> tx_*
//                  +-------+        +--------+                |              |<--- rx_*
//  S_AXI AR    --->| ob_rd |--- rs_* ---^                     |     u_tl     |<--> fc_*
//  S_AXI R     <---|       |                                  | (pcie_tl_top |
//                  |       |<----------- cpl_*, cto_* --------|  unchanged)  |
//                  +-------+                                  |              |
//                   u_atu_rd                                  |              |
//                  +-------+                                  |              |
//  M_AXI       <-->|  ib   |<----------- tgt_* -------------->|              |
//                  +-------+                                  |              |
//                  +-------+                                  |              |
//  APB         <-->| regs  |<----------- cfg_*, err_* --------|              |
//  irq         <---|       |                                  +--------------+
//                  +-------+
//
// Not drawn: regs drives the ATU windows (u_atu_wr, u_atu_rd), CTRL.OB_EN
// (ob_wr, ob_rd), CTRL.MRRS (ob_rd) and CTRL.IB_EN (ib); ob_wr, ob_rd and ib
// report their error events (ev_*) to regs.
// =============================================================================
module pcie_tl_axi_top
  import pcie_axi_pkg::*;
#(
  // ---- pcie_tl_top parameters (passed to u_tl unchanged) ----
  parameter logic [15:0] VENDOR_ID       = 16'hFEED,     // example value, not assigned by PCI-SIG
  parameter logic [15:0] DEVICE_ID       = 16'hC0DE,
  parameter logic [7:0]  REVISION_ID     = 8'h01,
  parameter logic [23:0] CLASS_CODE      = 24'h058000,
  parameter int          BAR0_SIZE_LOG2  = 12,
  parameter logic [2:0]  MPS_SUPPORTED   = 3'd1,      // 0:128B 1:256B
  parameter int          RX_PH_CREDITS   = 8,
  parameter int          RX_PD_CREDITS   = 64,
  parameter int          RX_NPH_CREDITS  = 8,
  parameter int          RX_NPD_CREDITS  = 8,
  parameter int          RX_FIFO_DEPTH   = 2048,
  parameter int          CTO_TICK_CYCLES = 250,
  // ---- bridge parameters (section 3.2) ----
  parameter int          S_AXI_ID_W      = 8,         // 1..16
  parameter int          M_AXI_ID_W      = 1,
  parameter int          ATU_NUM         = 4,         // 1..8
  parameter int          OB_WBUF_DW      = 128,       // 2^n, >= 32 << MPS_SUPPORTED
  parameter int          OB_WSEG_DEPTH   = 4,         // 2^n, >= 2
  parameter int          OB_RBUF_DW      = 512,       // 2^n, >= 256
  parameter int          OB_RSEG_MAX     = 8,         // 2^n, 2..32
  parameter int          OB_AR_DEPTH     = 2,         // 2^n, >= 2
  parameter int          IB_RD_MAX       = 8,         // 2^n, >= 2
  parameter int          IB_WR_MAX       = 1          // 1..15
) (
  input  logic                  clk,
  input  logic                  rst_n,
  input  logic                  link_up,

  // =========================== Link side (pass-through) ====================
  output logic                  tx_valid,
  input  logic                  tx_ready,
  output logic [31:0]           tx_data,
  output logic                  tx_sop,
  output logic                  tx_eop,

  input  logic                  rx_valid,
  output logic                  rx_ready,
  input  logic [31:0]           rx_data,
  input  logic                  rx_sop,
  input  logic                  rx_eop,

  input  logic [7:0]            fc_ph_limit,
  input  logic [11:0]           fc_pd_limit,
  input  logic [7:0]            fc_nph_limit,
  input  logic [11:0]           fc_npd_limit,
  input  logic [7:0]            fc_cplh_limit,
  input  logic [11:0]           fc_cpld_limit,
  input  logic [5:0]            fc_inf,
  output logic [7:0]            fc_ph_cons,
  output logic [11:0]           fc_pd_cons,
  output logic [7:0]            fc_nph_cons,
  output logic [11:0]           fc_npd_cons,
  output logic [7:0]            fc_cplh_cons,
  output logic [11:0]           fc_cpld_cons,
  output logic [7:0]            fc_ph_alloc,
  output logic [11:0]           fc_pd_alloc,
  output logic [7:0]            fc_nph_alloc,
  output logic [11:0]           fc_npd_alloc,

  // ============================ Status (pass-through) ======================
  output logic                  cfg_mem_en,
  output logic                  cfg_bus_master_en,
  output logic [15:0]           cfg_completer_id,
  output logic [2:0]            cfg_mps,
  output logic                  err_malformed,
  output logic                  err_ur,
  output logic                  err_unexp_cpl,
  output logic                  err_poisoned,
  output logic                  err_cpl_timeout,
  output logic                  irq,

  // ============================ S_AXI (outbound) ===========================
  input  logic [S_AXI_ID_W-1:0] s_axi_awid,
  input  logic [31:0]           s_axi_awaddr,
  input  logic [7:0]            s_axi_awlen,
  input  logic [2:0]            s_axi_awsize,
  input  logic [1:0]            s_axi_awburst,
  input  logic                  s_axi_awlock,
  input  logic [3:0]            s_axi_awcache,
  input  logic [2:0]            s_axi_awprot,
  input  logic [3:0]            s_axi_awqos,
  input  logic                  s_axi_awvalid,
  output logic                  s_axi_awready,
  input  logic [31:0]           s_axi_wdata,
  input  logic [3:0]            s_axi_wstrb,
  input  logic                  s_axi_wlast,
  input  logic                  s_axi_wvalid,
  output logic                  s_axi_wready,
  output logic [S_AXI_ID_W-1:0] s_axi_bid,
  output logic [1:0]            s_axi_bresp,
  output logic                  s_axi_bvalid,
  input  logic                  s_axi_bready,
  input  logic [S_AXI_ID_W-1:0] s_axi_arid,
  input  logic [31:0]           s_axi_araddr,
  input  logic [7:0]            s_axi_arlen,
  input  logic [2:0]            s_axi_arsize,
  input  logic [1:0]            s_axi_arburst,
  input  logic                  s_axi_arlock,
  input  logic [3:0]            s_axi_arcache,
  input  logic [2:0]            s_axi_arprot,
  input  logic [3:0]            s_axi_arqos,
  input  logic                  s_axi_arvalid,
  output logic                  s_axi_arready,
  output logic [S_AXI_ID_W-1:0] s_axi_rid,
  output logic [31:0]           s_axi_rdata,
  output logic [1:0]            s_axi_rresp,
  output logic                  s_axi_rlast,
  output logic                  s_axi_rvalid,
  input  logic                  s_axi_rready,

  // ============================ M_AXI (inbound) ============================
  output logic [M_AXI_ID_W-1:0] m_axi_awid,
  output logic [31:0]           m_axi_awaddr,
  output logic [7:0]            m_axi_awlen,
  output logic [2:0]            m_axi_awsize,
  output logic [1:0]            m_axi_awburst,
  output logic                  m_axi_awlock,
  output logic [3:0]            m_axi_awcache,
  output logic [2:0]            m_axi_awprot,
  output logic [3:0]            m_axi_awqos,
  output logic                  m_axi_awvalid,
  input  logic                  m_axi_awready,
  output logic [31:0]           m_axi_wdata,
  output logic [3:0]            m_axi_wstrb,
  output logic                  m_axi_wlast,
  output logic                  m_axi_wvalid,
  input  logic                  m_axi_wready,
  input  logic [M_AXI_ID_W-1:0] m_axi_bid,
  input  logic [1:0]            m_axi_bresp,
  input  logic                  m_axi_bvalid,
  output logic                  m_axi_bready,
  output logic [M_AXI_ID_W-1:0] m_axi_arid,
  output logic [31:0]           m_axi_araddr,
  output logic [7:0]            m_axi_arlen,
  output logic [2:0]            m_axi_arsize,
  output logic [1:0]            m_axi_arburst,
  output logic                  m_axi_arlock,
  output logic [3:0]            m_axi_arcache,
  output logic [2:0]            m_axi_arprot,
  output logic [3:0]            m_axi_arqos,
  output logic                  m_axi_arvalid,
  input  logic                  m_axi_arready,
  input  logic [M_AXI_ID_W-1:0] m_axi_rid,
  input  logic [31:0]           m_axi_rdata,
  input  logic [1:0]            m_axi_rresp,
  input  logic                  m_axi_rlast,
  input  logic                  m_axi_rvalid,
  output logic                  m_axi_rready,

  // ============================ APB4 (registers) ===========================
  input  logic [11:0]           paddr,
  input  logic [2:0]            pprot,
  input  logic                  psel,
  input  logic                  penable,
  input  logic                  pwrite,
  input  logic [31:0]           pwdata,
  input  logic [3:0]            pstrb,
  output logic [31:0]           prdata,
  output logic                  pready,
  output logic                  pslverr
);

  // ---------------------------------------------------------------------------
  // Elaboration checks (section 3.2)
  // ---------------------------------------------------------------------------
  function automatic bit is_pow2(input int v);
    return (v > 0) && ((v & (v - 1)) == 0);
  endfunction

  // Elaboration-time checks: stop simulation and synthesis alike on a bad parameter.
  if (S_AXI_ID_W < 1 || S_AXI_ID_W > 16) begin : g_chk_s_id_w
    $fatal(1, "pcie_tl_axi_top: S_AXI_ID_W must be 1..16 (%0d)", S_AXI_ID_W);
  end
  if (M_AXI_ID_W < 1) begin : g_chk_m_id_w
    $fatal(1, "pcie_tl_axi_top: M_AXI_ID_W must be >= 1 (%0d)", M_AXI_ID_W);
  end
  if (ATU_NUM < 1 || ATU_NUM > 8) begin : g_chk_atu_num
    $fatal(1, "pcie_tl_axi_top: ATU_NUM must be 1..8 (%0d)", ATU_NUM);
  end
  if (!is_pow2(OB_WBUF_DW) || OB_WBUF_DW < (32 << MPS_SUPPORTED)) begin : g_chk_ob_wbuf
    $fatal(1, "pcie_tl_axi_top: OB_WBUF_DW must be a power of two >= %0d (%0d)",
           32 << MPS_SUPPORTED, OB_WBUF_DW);
  end
  if (!is_pow2(OB_WSEG_DEPTH) || OB_WSEG_DEPTH < 2) begin : g_chk_ob_wseg
    $fatal(1, "pcie_tl_axi_top: OB_WSEG_DEPTH must be a power of two >= 2 (%0d)", OB_WSEG_DEPTH);
  end
  if (!is_pow2(OB_RBUF_DW) || OB_RBUF_DW < 256) begin : g_chk_ob_rbuf
    $fatal(1, "pcie_tl_axi_top: OB_RBUF_DW must be a power of two >= 256 (%0d)", OB_RBUF_DW);
  end
  if (!is_pow2(OB_RSEG_MAX) || OB_RSEG_MAX < 2 || OB_RSEG_MAX > 32) begin : g_chk_ob_rseg
    $fatal(1, "pcie_tl_axi_top: OB_RSEG_MAX must be a power of two in 2..32 (%0d)", OB_RSEG_MAX);
  end
  if (!is_pow2(OB_AR_DEPTH) || OB_AR_DEPTH < 2) begin : g_chk_ob_ar
    $fatal(1, "pcie_tl_axi_top: OB_AR_DEPTH must be a power of two >= 2 (%0d)", OB_AR_DEPTH);
  end
  if (!is_pow2(IB_RD_MAX) || IB_RD_MAX < 2) begin : g_chk_ib_rd
    $fatal(1, "pcie_tl_axi_top: IB_RD_MAX must be a power of two >= 2 (%0d)", IB_RD_MAX);
  end
  if (IB_WR_MAX < 1 || IB_WR_MAX > 15) begin : g_chk_ib_wr
    $fatal(1, "pcie_tl_axi_top: IB_WR_MAX must be 1..15 (%0d)", IB_WR_MAX);
  end
  if (BAR0_SIZE_LOG2 > 31) begin : g_chk_bar0_size
    $fatal(1, "pcie_tl_axi_top: BAR0_SIZE_LOG2 must be <= 31 for IB_BASE (%0d)", BAR0_SIZE_LOG2);
  end

  // ---------------------------------------------------------------------------
  // TL application interface (internal)
  // ---------------------------------------------------------------------------
  logic         req_valid, req_ready, req_wr;
  logic [63:0]  req_addr;
  logic [10:0]  req_len;
  logic [3:0]   req_first_be, req_last_be;
  logic [4:0]   req_tag;
  logic         wd_valid, wd_ready, wd_last;
  logic [31:0]  wd_data;
  logic         cpl_valid, cpl_ready, cpl_sop, cpl_eop, cpl_last, cpl_poisoned;
  logic [31:0]  cpl_data;
  logic [4:0]   cpl_tag;
  logic [2:0]   cpl_status;
  logic [12:0]  cpl_byte_count;
  logic [6:0]   cpl_lower_addr;
  logic         cto_valid;
  logic [4:0]   cto_tag;
  logic         tgt_wr_valid, tgt_wr_ready, tgt_rd_valid, tgt_rd_ready, tgt_rdata_valid;
  logic [31:0]  tgt_wr_addr, tgt_wr_data, tgt_rd_addr, tgt_rdata;
  logic [3:0]   tgt_wr_be;

  // ---------------------------------------------------------------------------
  // Bridge internal signals
  // ---------------------------------------------------------------------------
  localparam int ATU_IW = $clog2(ATU_NUM + 1);

  logic                      ob_en, ib_en;
  logic [2:0]                mrrs;
  logic [ATU_NUM-1:0]        atu_en;
  logic [ATU_NUM-1:0][19:0]  atu_axi_base, atu_axi_limit;
  logic [ATU_NUM-1:0][51:0]  atu_pcie_base;
  logic [31:0]               ib_base, ib_err_rdata;
  logic [2:0]                ib_prot;
  logic [3:0]                ib_cache;

  logic [31:0]  atu_wr_addr, atu_rd_addr;
  logic         atu_wr_hit, atu_rd_hit;
  logic [63:0]  atu_wr_pcie, atu_rd_pcie;
  logic [ATU_IW-1:0] atu_wr_idx, atu_rd_idx;

  logic         ws_valid, ws_fail, ws_done, ws_drop, wb_pop;
  logic [63:0]  ws_addr;
  logic [10:0]  ws_len;
  logic [3:0]   ws_fbe, ws_lbe;
  logic [31:0]  wb_data;

  logic         rs_valid, rs_issued, rs_reject;
  logic [63:0]  rs_addr;
  logic [10:0]  rs_len;
  logic [3:0]   rs_fbe, rs_lbe;
  logic [4:0]   rs_tag;

  logic         wr_ev_unsup, wr_ev_atu_miss, wr_ev_not_ready, wr_ev_axi_proto;
  logic         wr_err_valid;
  logic [3:0]   wr_err_code;
  logic [15:0]  wr_err_id;
  logic [31:0]  wr_err_addr;
  logic         wr_cnt_burst, wr_cnt_err, wr_idle;

  logic         rd_ev_unsup, rd_ev_atu_miss, rd_ev_not_ready, rd_ev_ur, rd_ev_ca, rd_ev_poison,
                rd_ev_cto, rd_ev_link_abort, rd_ev_cpl_err;
  logic         rd_err_valid;
  logic [3:0]   rd_err_code;
  logic [15:0]  rd_err_id;
  logic [31:0]  rd_err_addr;
  logic         rd_cnt_burst, rd_cnt_err, rd_idle;

  logic         ib_ev_wr_err, ib_ev_rd_err, ib_ev_disabled;
  logic         ib_err_valid, ib_err_is_write;
  logic [1:0]   ib_err_resp;
  logic [31:0]  ib_err_addr;
  logic         ib_cnt_wr, ib_cnt_rd, ib_idle;

  logic         arb_idle;

  // ---------------------------------------------------------------------------
  // Transaction Layer (unmodified)
  // ---------------------------------------------------------------------------
  pcie_tl_top #(
    .VENDOR_ID       (VENDOR_ID),
    .DEVICE_ID       (DEVICE_ID),
    .REVISION_ID     (REVISION_ID),
    .CLASS_CODE      (CLASS_CODE),
    .BAR0_SIZE_LOG2  (BAR0_SIZE_LOG2),
    .MPS_SUPPORTED   (MPS_SUPPORTED),
    .RX_PH_CREDITS   (RX_PH_CREDITS),
    .RX_PD_CREDITS   (RX_PD_CREDITS),
    .RX_NPH_CREDITS  (RX_NPH_CREDITS),
    .RX_NPD_CREDITS  (RX_NPD_CREDITS),
    .RX_FIFO_DEPTH   (RX_FIFO_DEPTH),
    .CTO_TICK_CYCLES (CTO_TICK_CYCLES)
  ) u_tl (
    .clk               (clk),
    .rst_n             (rst_n),
    .link_up           (link_up),
    .tx_valid          (tx_valid),
    .tx_ready          (tx_ready),
    .tx_data           (tx_data),
    .tx_sop            (tx_sop),
    .tx_eop            (tx_eop),
    .rx_valid          (rx_valid),
    .rx_ready          (rx_ready),
    .rx_data           (rx_data),
    .rx_sop            (rx_sop),
    .rx_eop            (rx_eop),
    .fc_ph_limit       (fc_ph_limit),
    .fc_pd_limit       (fc_pd_limit),
    .fc_nph_limit      (fc_nph_limit),
    .fc_npd_limit      (fc_npd_limit),
    .fc_cplh_limit     (fc_cplh_limit),
    .fc_cpld_limit     (fc_cpld_limit),
    .fc_inf            (fc_inf),
    .fc_ph_cons        (fc_ph_cons),
    .fc_pd_cons        (fc_pd_cons),
    .fc_nph_cons       (fc_nph_cons),
    .fc_npd_cons       (fc_npd_cons),
    .fc_cplh_cons      (fc_cplh_cons),
    .fc_cpld_cons      (fc_cpld_cons),
    .fc_ph_alloc       (fc_ph_alloc),
    .fc_pd_alloc       (fc_pd_alloc),
    .fc_nph_alloc      (fc_nph_alloc),
    .fc_npd_alloc      (fc_npd_alloc),
    .req_valid         (req_valid),
    .req_ready         (req_ready),
    .req_wr            (req_wr),
    .req_addr          (req_addr),
    .req_len           (req_len),
    .req_first_be      (req_first_be),
    .req_last_be       (req_last_be),
    .req_tag           (req_tag),
    .wd_valid          (wd_valid),
    .wd_ready          (wd_ready),
    .wd_data           (wd_data),
    .wd_last           (wd_last),
    .cpl_valid         (cpl_valid),
    .cpl_ready         (cpl_ready),
    .cpl_data          (cpl_data),
    .cpl_sop           (cpl_sop),
    .cpl_eop           (cpl_eop),
    .cpl_last          (cpl_last),
    .cpl_tag           (cpl_tag),
    .cpl_status        (cpl_status),
    .cpl_byte_count    (cpl_byte_count),
    .cpl_lower_addr    (cpl_lower_addr),
    .cpl_poisoned      (cpl_poisoned),
    .cto_valid         (cto_valid),
    .cto_tag           (cto_tag),
    .tgt_wr_valid      (tgt_wr_valid),
    .tgt_wr_ready      (tgt_wr_ready),
    .tgt_wr_addr       (tgt_wr_addr),
    .tgt_wr_data       (tgt_wr_data),
    .tgt_wr_be         (tgt_wr_be),
    .tgt_rd_valid      (tgt_rd_valid),
    .tgt_rd_ready      (tgt_rd_ready),
    .tgt_rd_addr       (tgt_rd_addr),
    .tgt_rdata_valid   (tgt_rdata_valid),
    .tgt_rdata         (tgt_rdata),
    .cfg_mem_en        (cfg_mem_en),
    .cfg_bus_master_en (cfg_bus_master_en),
    .cfg_completer_id  (cfg_completer_id),
    .cfg_mps           (cfg_mps),
    .err_malformed     (err_malformed),
    .err_ur            (err_ur),
    .err_unexp_cpl     (err_unexp_cpl),
    .err_poisoned      (err_poisoned),
    .err_cpl_timeout   (err_cpl_timeout)
  );

  // ---------------------------------------------------------------------------
  // ATU (one lookup for writes, one for reads)
  // ---------------------------------------------------------------------------
  pcie_axi_atu #(.ATU_NUM(ATU_NUM)) u_atu_wr (
    .addr          (atu_wr_addr),
    .atu_en        (atu_en),
    .atu_axi_base  (atu_axi_base),
    .atu_axi_limit (atu_axi_limit),
    .atu_pcie_base (atu_pcie_base),
    .hit           (atu_wr_hit),
    .hit_idx       (atu_wr_idx),
    .pcie_addr     (atu_wr_pcie)
  );

  pcie_axi_atu #(.ATU_NUM(ATU_NUM)) u_atu_rd (
    .addr          (atu_rd_addr),
    .atu_en        (atu_en),
    .atu_axi_base  (atu_axi_base),
    .atu_axi_limit (atu_axi_limit),
    .atu_pcie_base (atu_pcie_base),
    .hit           (atu_rd_hit),
    .hit_idx       (atu_rd_idx),
    .pcie_addr     (atu_rd_pcie)
  );

  // ---------------------------------------------------------------------------
  // Outbound write path
  // ---------------------------------------------------------------------------
  pcie_axi_ob_wr #(
    .S_AXI_ID_W    (S_AXI_ID_W),
    .OB_WBUF_DW    (OB_WBUF_DW),
    .OB_WSEG_DEPTH (OB_WSEG_DEPTH)
  ) u_ob_wr (
    .clk           (clk),
    .rst_n         (rst_n),
    .s_axi_awid    (s_axi_awid),
    .s_axi_awaddr  (s_axi_awaddr),
    .s_axi_awlen   (s_axi_awlen),
    .s_axi_awsize  (s_axi_awsize),
    .s_axi_awburst (s_axi_awburst),
    .s_axi_awlock  (s_axi_awlock),
    .s_axi_awcache (s_axi_awcache),
    .s_axi_awprot  (s_axi_awprot),
    .s_axi_awqos   (s_axi_awqos),
    .s_axi_awvalid (s_axi_awvalid),
    .s_axi_awready (s_axi_awready),
    .s_axi_wdata   (s_axi_wdata),
    .s_axi_wstrb   (s_axi_wstrb),
    .s_axi_wlast   (s_axi_wlast),
    .s_axi_wvalid  (s_axi_wvalid),
    .s_axi_wready  (s_axi_wready),
    .s_axi_bid     (s_axi_bid),
    .s_axi_bresp   (s_axi_bresp),
    .s_axi_bvalid  (s_axi_bvalid),
    .s_axi_bready  (s_axi_bready),
    .ob_en         (ob_en),
    .cfg_mps       (cfg_mps),
    .link_up       (link_up),
    .atu_addr      (atu_wr_addr),
    .atu_hit       (atu_wr_hit),
    .atu_pcie_addr (atu_wr_pcie),
    .ws_valid      (ws_valid),
    .ws_addr       (ws_addr),
    .ws_len        (ws_len),
    .ws_fbe        (ws_fbe),
    .ws_lbe        (ws_lbe),
    .ws_fail       (ws_fail),
    .wb_data       (wb_data),
    .ws_done       (ws_done),
    .ws_drop       (ws_drop),
    .wb_pop        (wb_pop),
    .ev_unsup      (wr_ev_unsup),
    .ev_atu_miss   (wr_ev_atu_miss),
    .ev_not_ready  (wr_ev_not_ready),
    .ev_axi_proto  (wr_ev_axi_proto),
    .err_valid     (wr_err_valid),
    .err_code      (wr_err_code),
    .err_id        (wr_err_id),
    .err_addr      (wr_err_addr),
    .cnt_burst     (wr_cnt_burst),
    .cnt_err       (wr_cnt_err),
    .idle          (wr_idle)
  );

  // ---------------------------------------------------------------------------
  // Outbound read path
  // ---------------------------------------------------------------------------
  pcie_axi_ob_rd #(
    .S_AXI_ID_W    (S_AXI_ID_W),
    .OB_RBUF_DW    (OB_RBUF_DW),
    .OB_RSEG_MAX   (OB_RSEG_MAX),
    .OB_AR_DEPTH   (OB_AR_DEPTH)
  ) u_ob_rd (
    .clk            (clk),
    .rst_n          (rst_n),
    .s_axi_arid     (s_axi_arid),
    .s_axi_araddr   (s_axi_araddr),
    .s_axi_arlen    (s_axi_arlen),
    .s_axi_arsize   (s_axi_arsize),
    .s_axi_arburst  (s_axi_arburst),
    .s_axi_arlock   (s_axi_arlock),
    .s_axi_arcache  (s_axi_arcache),
    .s_axi_arprot   (s_axi_arprot),
    .s_axi_arqos    (s_axi_arqos),
    .s_axi_arvalid  (s_axi_arvalid),
    .s_axi_arready  (s_axi_arready),
    .s_axi_rid      (s_axi_rid),
    .s_axi_rdata    (s_axi_rdata),
    .s_axi_rresp    (s_axi_rresp),
    .s_axi_rlast    (s_axi_rlast),
    .s_axi_rvalid   (s_axi_rvalid),
    .s_axi_rready   (s_axi_rready),
    .ob_en          (ob_en),
    .mrrs           (mrrs),
    .link_up        (link_up),
    .atu_addr       (atu_rd_addr),
    .atu_hit        (atu_rd_hit),
    .atu_pcie_addr  (atu_rd_pcie),
    .rs_valid       (rs_valid),
    .rs_addr        (rs_addr),
    .rs_len         (rs_len),
    .rs_fbe         (rs_fbe),
    .rs_lbe         (rs_lbe),
    .rs_issued      (rs_issued),
    .rs_tag         (rs_tag),
    .rs_reject      (rs_reject),
    .cpl_valid      (cpl_valid),
    .cpl_ready      (cpl_ready),
    .cpl_data       (cpl_data),
    .cpl_sop        (cpl_sop),
    .cpl_eop        (cpl_eop),
    .cpl_last       (cpl_last),
    .cpl_tag        (cpl_tag),
    .cpl_status     (cpl_status),
    .cpl_byte_count (cpl_byte_count),
    .cpl_lower_addr (cpl_lower_addr),
    .cpl_poisoned   (cpl_poisoned),
    .cto_valid      (cto_valid),
    .cto_tag        (cto_tag),
    .ev_unsup       (rd_ev_unsup),
    .ev_atu_miss    (rd_ev_atu_miss),
    .ev_not_ready   (rd_ev_not_ready),
    .ev_ur          (rd_ev_ur),
    .ev_ca          (rd_ev_ca),
    .ev_poison      (rd_ev_poison),
    .ev_cto         (rd_ev_cto),
    .ev_link_abort  (rd_ev_link_abort),
    .ev_cpl_err     (rd_ev_cpl_err),
    .err_valid      (rd_err_valid),
    .err_code       (rd_err_code),
    .err_id         (rd_err_id),
    .err_addr       (rd_err_addr),
    .cnt_burst      (rd_cnt_burst),
    .cnt_err        (rd_cnt_err),
    .idle           (rd_idle)
  );

  // ---------------------------------------------------------------------------
  // Request arbiter (req_* / wd_*)
  // ---------------------------------------------------------------------------
  pcie_axi_ob_arb u_ob_arb (
    .clk           (clk),
    .rst_n         (rst_n),
    .link_up       (link_up),
    .bus_master_en (cfg_bus_master_en),
    .ws_valid      (ws_valid),
    .ws_addr       (ws_addr),
    .ws_len        (ws_len),
    .ws_fbe        (ws_fbe),
    .ws_lbe        (ws_lbe),
    .ws_fail       (ws_fail),
    .wb_data       (wb_data),
    .ws_done       (ws_done),
    .ws_drop       (ws_drop),
    .wb_pop        (wb_pop),
    .rs_valid      (rs_valid),
    .rs_addr       (rs_addr),
    .rs_len        (rs_len),
    .rs_fbe        (rs_fbe),
    .rs_lbe        (rs_lbe),
    .rs_issued     (rs_issued),
    .rs_tag        (rs_tag),
    .rs_reject     (rs_reject),
    .req_valid     (req_valid),
    .req_ready     (req_ready),
    .req_wr        (req_wr),
    .req_addr      (req_addr),
    .req_len       (req_len),
    .req_first_be  (req_first_be),
    .req_last_be   (req_last_be),
    .req_tag       (req_tag),
    .wd_valid      (wd_valid),
    .wd_ready      (wd_ready),
    .wd_data       (wd_data),
    .wd_last       (wd_last),
    .idle          (arb_idle)
  );

  // ---------------------------------------------------------------------------
  // Inbound path
  // ---------------------------------------------------------------------------
  pcie_axi_ib #(
    .BAR0_SIZE_LOG2 (BAR0_SIZE_LOG2),
    .M_AXI_ID_W     (M_AXI_ID_W),
    .IB_RD_MAX      (IB_RD_MAX),
    .IB_WR_MAX      (IB_WR_MAX)
  ) u_ib (
    .clk             (clk),
    .rst_n           (rst_n),
    .ib_en           (ib_en),
    .ib_base         (ib_base),
    .ib_err_rdata    (ib_err_rdata),
    .ib_prot         (ib_prot),
    .ib_cache        (ib_cache),
    .tgt_wr_valid    (tgt_wr_valid),
    .tgt_wr_ready    (tgt_wr_ready),
    .tgt_wr_addr     (tgt_wr_addr),
    .tgt_wr_data     (tgt_wr_data),
    .tgt_wr_be       (tgt_wr_be),
    .tgt_rd_valid    (tgt_rd_valid),
    .tgt_rd_ready    (tgt_rd_ready),
    .tgt_rd_addr     (tgt_rd_addr),
    .tgt_rdata_valid (tgt_rdata_valid),
    .tgt_rdata       (tgt_rdata),
    .m_axi_awid      (m_axi_awid),
    .m_axi_awaddr    (m_axi_awaddr),
    .m_axi_awlen     (m_axi_awlen),
    .m_axi_awsize    (m_axi_awsize),
    .m_axi_awburst   (m_axi_awburst),
    .m_axi_awlock    (m_axi_awlock),
    .m_axi_awcache   (m_axi_awcache),
    .m_axi_awprot    (m_axi_awprot),
    .m_axi_awqos     (m_axi_awqos),
    .m_axi_awvalid   (m_axi_awvalid),
    .m_axi_awready   (m_axi_awready),
    .m_axi_wdata     (m_axi_wdata),
    .m_axi_wstrb     (m_axi_wstrb),
    .m_axi_wlast     (m_axi_wlast),
    .m_axi_wvalid    (m_axi_wvalid),
    .m_axi_wready    (m_axi_wready),
    .m_axi_bid       (m_axi_bid),
    .m_axi_bresp     (m_axi_bresp),
    .m_axi_bvalid    (m_axi_bvalid),
    .m_axi_bready    (m_axi_bready),
    .m_axi_arid      (m_axi_arid),
    .m_axi_araddr    (m_axi_araddr),
    .m_axi_arlen     (m_axi_arlen),
    .m_axi_arsize    (m_axi_arsize),
    .m_axi_arburst   (m_axi_arburst),
    .m_axi_arlock    (m_axi_arlock),
    .m_axi_arcache   (m_axi_arcache),
    .m_axi_arprot    (m_axi_arprot),
    .m_axi_arqos     (m_axi_arqos),
    .m_axi_arvalid   (m_axi_arvalid),
    .m_axi_arready   (m_axi_arready),
    .m_axi_rid       (m_axi_rid),
    .m_axi_rdata     (m_axi_rdata),
    .m_axi_rresp     (m_axi_rresp),
    .m_axi_rlast     (m_axi_rlast),
    .m_axi_rvalid    (m_axi_rvalid),
    .m_axi_rready    (m_axi_rready),
    .ev_wr_err       (ib_ev_wr_err),
    .ev_rd_err       (ib_ev_rd_err),
    .ev_disabled     (ib_ev_disabled),
    .err_valid       (ib_err_valid),
    .err_is_write    (ib_err_is_write),
    .err_resp        (ib_err_resp),
    .err_addr        (ib_err_addr),
    .cnt_wr          (ib_cnt_wr),
    .cnt_rd          (ib_cnt_rd),
    .idle            (ib_idle)
  );

  // ---------------------------------------------------------------------------
  // Registers, events, interrupt
  // ---------------------------------------------------------------------------
  logic [INT_W-1:0] int_ev;
  always_comb begin
    int_ev = '0;     // LINK_*, TL_* are generated inside pcie_axi_regs
    int_ev[INT_OB_UNSUP]         = wr_ev_unsup | rd_ev_unsup;
    int_ev[INT_OB_WR_ATU_MISS]   = wr_ev_atu_miss;
    int_ev[INT_OB_RD_ATU_MISS]   = rd_ev_atu_miss;
    int_ev[INT_OB_WR_NOT_READY]  = wr_ev_not_ready;
    int_ev[INT_OB_RD_NOT_READY]  = rd_ev_not_ready;
    int_ev[INT_OB_RD_UR]         = rd_ev_ur;
    int_ev[INT_OB_RD_CA]         = rd_ev_ca;
    int_ev[INT_OB_RD_POISON]     = rd_ev_poison;
    int_ev[INT_OB_RD_CTO]        = rd_ev_cto;
    int_ev[INT_OB_RD_LINK_ABORT] = rd_ev_link_abort;
    int_ev[INT_OB_RD_CPL_ERR]    = rd_ev_cpl_err;
    int_ev[INT_IB_WR_ERR]        = ib_ev_wr_err;
    int_ev[INT_IB_RD_ERR]        = ib_ev_rd_err;
    int_ev[INT_IB_DISABLED]      = ib_ev_disabled;
    int_ev[INT_OB_AXI_PROTO]     = wr_ev_axi_proto;
  end

  // outbound error record: the write path wins when both report in the same cycle
  logic        ob_err_valid, ob_err_is_write;
  logic [3:0]  ob_err_code;
  logic [15:0] ob_err_id;
  logic [31:0] ob_err_addr;
  assign ob_err_valid    = wr_err_valid | rd_err_valid;
  assign ob_err_is_write = wr_err_valid;
  assign ob_err_code     = wr_err_valid ? wr_err_code : rd_err_code;
  assign ob_err_id       = wr_err_valid ? wr_err_id   : rd_err_id;
  assign ob_err_addr     = wr_err_valid ? wr_err_addr : rd_err_addr;

  pcie_axi_regs #(
    .ATU_NUM        (ATU_NUM),
    .BAR0_SIZE_LOG2 (BAR0_SIZE_LOG2)
  ) u_regs (
    .clk                 (clk),
    .rst_n               (rst_n),
    .paddr               (paddr),
    .pprot               (pprot),
    .psel                (psel),
    .penable             (penable),
    .pwrite              (pwrite),
    .pwdata              (pwdata),
    .pstrb               (pstrb),
    .prdata              (prdata),
    .pready              (pready),
    .pslverr             (pslverr),
    .irq                 (irq),
    .link_up             (link_up),
    .cfg_mem_en          (cfg_mem_en),
    .cfg_bus_master_en   (cfg_bus_master_en),
    .cfg_mps             (cfg_mps),
    .cfg_completer_id    (cfg_completer_id),
    .err_malformed       (err_malformed),
    .err_ur              (err_ur),
    .err_unexp_cpl       (err_unexp_cpl),
    .err_poisoned        (err_poisoned),
    .err_cpl_timeout     (err_cpl_timeout),
    .ob_idle             (wr_idle && rd_idle && arb_idle),
    .ib_idle             (ib_idle),
    .int_ev              (int_ev),
    .ob_err_valid        (ob_err_valid),
    .ob_err_is_write     (ob_err_is_write),
    .ob_err_code         (ob_err_code),
    .ob_err_id           (ob_err_id),
    .ob_err_addr         (ob_err_addr),
    .ib_err_valid        (ib_err_valid),
    .ib_err_is_write     (ib_err_is_write),
    .ib_err_resp         (ib_err_resp),
    .ib_err_addr         (ib_err_addr),
    .cnt_inc_ob_wr_burst (wr_cnt_burst),
    .cnt_inc_ob_mwr      (req_valid && req_ready && req_wr),
    .cnt_inc_ob_rd_burst (rd_cnt_burst),
    .cnt_inc_ob_mrd      (req_valid && req_ready && !req_wr),
    .cnt_inc_ob_cpl      (cpl_valid && cpl_ready && cpl_sop),
    .cnt_inc_ib_wr       (ib_cnt_wr),
    .cnt_inc_ib_rd       (ib_cnt_rd),
    .cnt_inc_err_wr      (wr_cnt_err),
    .cnt_inc_err_rd      (rd_cnt_err),
    .ob_en               (ob_en),
    .ib_en               (ib_en),
    .mrrs                (mrrs),
    .atu_en              (atu_en),
    .atu_axi_base        (atu_axi_base),
    .atu_axi_limit       (atu_axi_limit),
    .atu_pcie_base       (atu_pcie_base),
    .ib_base             (ib_base),
    .ib_err_rdata        (ib_err_rdata),
    .ib_prot             (ib_prot),
    .ib_cache            (ib_cache)
  );

  // hit_idx is only for waveform / coverage
  logic unused_ok;
  assign unused_ok = &{1'b0, atu_wr_idx, atu_rd_idx};

endmodule : pcie_tl_axi_top
