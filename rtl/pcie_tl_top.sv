// =============================================================================
// pcie_tl_top.sv
// PCIe Transaction Layer IP - Endpoint (single function, VC0, 32-bit datapath)
//
//            +-------------------------------------------------------+
//  App  ---> | requester ---------------------> tx ----------------- | ---> tx_* (to DLL)
//  req/wd    |     ^ tag table                    ^  ^               |
//            |     |                              |  | completions   |
//  App  <--- | <---+------- rx (parse/route) <----+--+-------------- | <--- rx_* (from DLL)
//  cpl       |                |   |                  |               |
//            |      MWr       |   | MRd/Cfg/NP       |               |
//  tgt  <--- | <--------------+   +---> completer ---+               |
//  (BAR0)    |                            |   cfg_space              |
//            +-------------------------------------------------------+
// =============================================================================
module pcie_tl_top
  import pcie_tl_pkg::*;
#(
  parameter logic [15:0] VENDOR_ID      = 16'h1D0F,
  parameter logic [15:0] DEVICE_ID      = 16'hC0DE,
  parameter logic [7:0]  REVISION_ID    = 8'h01,
  parameter logic [23:0] CLASS_CODE     = 24'h058000,
  parameter int          BAR0_SIZE_LOG2 = 12,
  parameter logic [2:0]  MPS_SUPPORTED  = 3'd1,      // 0:128B 1:256B
  parameter int          RX_PH_CREDITS  = 8,
  parameter int          RX_PD_CREDITS  = 64,
  parameter int          RX_NPH_CREDITS = 8,
  parameter int          RX_NPD_CREDITS = 8,
  parameter int          RX_FIFO_DEPTH  = 2048,
  parameter int          CTO_TICK_CYCLES = 250     // clock cycles per microsecond (Completion Timeout)
) (
  input  logic         clk,
  input  logic         rst_n,
  input  logic         link_up,         // DL_Up + FC init complete

  // =========================== Link side ==================================
  output logic         tx_valid,
  input  logic         tx_ready,
  output logic [31:0]  tx_data,
  output logic         tx_sop,
  output logic         tx_eop,

  input  logic         rx_valid,
  output logic         rx_ready,
  input  logic [31:0]  rx_data,
  input  logic         rx_sop,
  input  logic         rx_eop,

  // partner credit limits
  input  logic [7:0]   fc_ph_limit,
  input  logic [11:0]  fc_pd_limit,
  input  logic [7:0]   fc_nph_limit,
  input  logic [11:0]  fc_npd_limit,
  input  logic [7:0]   fc_cplh_limit,
  input  logic [11:0]  fc_cpld_limit,
  input  logic [5:0]   fc_inf,          // {cpld, cplh, npd, nph, pd, ph}
  // credits consumed by this TX
  output logic [7:0]   fc_ph_cons,
  output logic [11:0]  fc_pd_cons,
  output logic [7:0]   fc_nph_cons,
  output logic [11:0]  fc_npd_cons,
  output logic [7:0]   fc_cplh_cons,
  output logic [11:0]  fc_cpld_cons,
  // credits advertised by this RX (Completion credits are infinite)
  output logic [7:0]   fc_ph_alloc,
  output logic [11:0]  fc_pd_alloc,
  output logic [7:0]   fc_nph_alloc,
  output logic [11:0]  fc_npd_alloc,

  // ======================== Application requester ==========================
  input  logic         req_valid,
  output logic         req_ready,
  input  logic         req_wr,
  input  logic [63:0]  req_addr,
  input  logic [10:0]  req_len,
  input  logic [3:0]   req_first_be,
  input  logic [3:0]   req_last_be,
  output logic [4:0]   req_tag,

  input  logic         wd_valid,
  output logic         wd_ready,
  input  logic [31:0]  wd_data,
  input  logic         wd_last,

  output logic         cpl_valid,
  input  logic         cpl_ready,
  output logic [31:0]  cpl_data,
  output logic         cpl_sop,
  output logic         cpl_eop,
  output logic         cpl_last,
  output logic [4:0]   cpl_tag,
  output logic [2:0]   cpl_status,
  output logic [12:0]  cpl_byte_count,
  output logic [6:0]   cpl_lower_addr,
  output logic         cpl_poisoned,       // EP=1 on this completion: data is not valid
  output logic         cto_valid,          // Completion Timeout: read with tag cto_tag aborted (pulse)
  output logic [4:0]   cto_tag,

  // ========================= Application target ============================
  output logic         tgt_wr_valid,
  input  logic         tgt_wr_ready,
  output logic [31:0]  tgt_wr_addr,
  output logic [31:0]  tgt_wr_data,
  output logic [3:0]   tgt_wr_be,

  output logic         tgt_rd_valid,
  input  logic         tgt_rd_ready,
  output logic [31:0]  tgt_rd_addr,
  input  logic         tgt_rdata_valid,
  input  logic [31:0]  tgt_rdata,

  // ============================ Status =====================================
  output logic         cfg_mem_en,
  output logic         cfg_bus_master_en,
  output logic [15:0]  cfg_completer_id,
  output logic [2:0]   cfg_mps,
  output logic         err_malformed,
  output logic         err_ur,
  output logic         err_unexp_cpl,
  output logic         err_poisoned,       // poisoned TLP received (MWr / CfgWr0 / CplD)
  output logic         err_cpl_timeout     // Completion Timeout (same pulse as cto_valid)
);

  localparam int CPL_BUF_DEPTH = 32 << MPS_SUPPORTED;
  // RX buffer left for completions after the worst case P/NP occupancy
  localparam int CPL_BUDGET    = RX_FIFO_DEPTH
                               - 4 * (RX_PH_CREDITS + RX_NPH_CREDITS)
                               - 4 * (RX_PD_CREDITS + RX_NPD_CREDITS);
  initial begin
    // An Endpoint advertises infinite completion credits, so the RX buffer must
    // absorb every completion of the largest read (1024 DW, split on 64B RCB):
    // 1024 + 4 * (64 + 1) = 1284 DW. (The requester has no bypass for this.)
    if (CPL_BUDGET < 1284)
      $fatal(1, "pcie_tl_top: RX_FIFO_DEPTH too small: completion budget %0d DW < 1284 DW",
             CPL_BUDGET);
    if (BAR0_SIZE_LOG2 < 12)
      $fatal(1, "pcie_tl_top: BAR0 must be at least 4KB");
  end

  // ---------------------------------------------------------------------------
  // Internal wiring
  // ---------------------------------------------------------------------------
  logic [31:0] bar0_base, bar0_mask;
  logic [2:0]  mps, mrrs;
  logic [15:0] completer_id;
  logic        mem_en, bus_master_en;

  logic        np_valid, np_ready, np_rel_valid;
  np_req_t     np_req;
  logic [7:0]  np_rel_npd;

  logic [31:0] tag_outstanding;
  logic        tag_free_valid;
  logic [4:0]  tag_free;

  logic        rq_p_pending, rq_p_valid, rq_p_take, rq_p_data_pop;
  logic [7:0]  rq_p_hdr_cnt;
  mem_req_t    rq_p_req;
  logic [31:0] rq_p_data;
  logic        rq_np_valid, rq_np_take;
  mem_req_t    rq_np_req;

  logic        cp_valid, cp_done, cp_data_pop;
  cpl_desc_t   cp_desc;
  logic [31:0] cp_data;

  logic [9:0]  cfg_rd_reg, cfg_wr_reg;
  logic [31:0] cfg_rd_data, cfg_wr_data;
  logic        cfg_wr_en, cfg_capture_en;
  logic [3:0]  cfg_wr_be;
  logic [7:0]  cfg_capture_bus;
  logic [4:0]  cfg_capture_dev;

  logic        ev_rcv_ur_cpl, ev_rcv_ca_cpl;
  logic        ev_poison_req, ev_poison_cpl;
  assign err_poisoned = ev_poison_req | ev_poison_cpl;

  // Completion timeout plumbing (G-02)
  logic [3:0]  cto_value;
  logic        cto_disable;
  logic        np_sent_valid, arrive_final_valid, cpl_bad_valid, cpl_hold_valid, ing_mid_pkt;
  logic [4:0]  np_sent_tag, arrive_final_tag, cpl_bad_tag, cpl_hold_tag;
  logic [9:0]  ing_pkt_cnt, prs_pkt_cnt;
  assign err_cpl_timeout = cto_valid;

  // ---------------------------------------------------------------------------
  // Configuration space
  // ---------------------------------------------------------------------------
  pcie_tl_cfg_space #(
    .VENDOR_ID      (VENDOR_ID),
    .DEVICE_ID      (DEVICE_ID),
    .REVISION_ID    (REVISION_ID),
    .CLASS_CODE     (CLASS_CODE),
    .BAR0_SIZE_LOG2 (BAR0_SIZE_LOG2),
    .MPS_SUPPORTED  (MPS_SUPPORTED)
  ) u_cfg (
    .clk                 (clk),
    .rst_n               (rst_n),
    .rd_reg              (cfg_rd_reg),
    .rd_data             (cfg_rd_data),
    .wr_en               (cfg_wr_en),
    .wr_reg              (cfg_wr_reg),
    .wr_data             (cfg_wr_data),
    .wr_be               (cfg_wr_be),
    .capture_en          (cfg_capture_en),
    .capture_bus         (cfg_capture_bus),
    .capture_dev         (cfg_capture_dev),
    .ev_ur_detected      (err_ur),
    .ev_fatal_detected   (err_malformed),
    .ev_rcv_master_abort (ev_rcv_ur_cpl),
    .ev_rcv_target_abort (ev_rcv_ca_cpl),
    .ev_poison_req       (ev_poison_req),
    .ev_poison_cpl       (ev_poison_cpl),
    .ev_cpl_timeout      (cto_valid),
    .mem_en              (mem_en),
    .bus_master_en       (bus_master_en),
    .bar0_base           (bar0_base),
    .bar0_mask           (bar0_mask),
    .mps                 (mps),
    .mrrs                (mrrs),
    .cto_value           (cto_value),
    .cto_disable         (cto_disable),
    .completer_id        (completer_id)
  );

  // ---------------------------------------------------------------------------
  // RX
  // ---------------------------------------------------------------------------
  pcie_tl_rx #(
    .RX_FIFO_DEPTH  (RX_FIFO_DEPTH),
    .RX_PH_CREDITS  (RX_PH_CREDITS),
    .RX_PD_CREDITS  (RX_PD_CREDITS),
    .RX_NPH_CREDITS (RX_NPH_CREDITS),
    .RX_NPD_CREDITS (RX_NPD_CREDITS)
  ) u_rx (
    .clk             (clk),
    .rst_n           (rst_n),
    .link_up         (link_up),
    .rx_valid        (rx_valid),
    .rx_ready        (rx_ready),
    .rx_data         (rx_data),
    .rx_sop          (rx_sop),
    .rx_eop          (rx_eop),
    .mem_en          (mem_en),
    .bar0_base       (bar0_base),
    .bar0_mask       (bar0_mask),
    .mps             (mps),
    .completer_id    (completer_id),
    .tgt_wr_valid    (tgt_wr_valid),
    .tgt_wr_ready    (tgt_wr_ready),
    .tgt_wr_addr     (tgt_wr_addr),
    .tgt_wr_data     (tgt_wr_data),
    .tgt_wr_be       (tgt_wr_be),
    .np_valid        (np_valid),
    .np_ready        (np_ready),
    .np_req          (np_req),
    .np_rel_valid    (np_rel_valid),
    .np_rel_npd      (np_rel_npd),
    .cpl_valid       (cpl_valid),
    .cpl_ready       (cpl_ready),
    .cpl_data        (cpl_data),
    .cpl_sop         (cpl_sop),
    .cpl_eop         (cpl_eop),
    .cpl_last        (cpl_last),
    .cpl_tag         (cpl_tag),
    .cpl_status      (cpl_status),
    .cpl_byte_count  (cpl_byte_count),
    .cpl_lower_addr  (cpl_lower_addr),
    .cpl_poisoned    (cpl_poisoned),
    .tag_outstanding (tag_outstanding),
    .tag_free_valid  (tag_free_valid),
    .tag_free        (tag_free),
    .fc_ph_alloc     (fc_ph_alloc),
    .fc_pd_alloc     (fc_pd_alloc),
    .fc_nph_alloc    (fc_nph_alloc),
    .fc_npd_alloc    (fc_npd_alloc),
    .err_malformed   (err_malformed),
    .err_ur          (err_ur),
    .err_unexp_cpl   (err_unexp_cpl),
    .ev_rcv_ur_cpl   (ev_rcv_ur_cpl),
    .ev_rcv_ca_cpl   (ev_rcv_ca_cpl),
    .ev_poison_req   (ev_poison_req),
    .ev_poison_cpl   (ev_poison_cpl),
    .arrive_final_valid (arrive_final_valid),
    .arrive_final_tag   (arrive_final_tag),
    .cpl_bad_valid      (cpl_bad_valid),
    .cpl_bad_tag        (cpl_bad_tag),
    .cpl_hold_valid     (cpl_hold_valid),
    .cpl_hold_tag       (cpl_hold_tag),
    .ing_pkt_cnt        (ing_pkt_cnt),
    .ing_mid_pkt        (ing_mid_pkt),
    .prs_pkt_cnt        (prs_pkt_cnt)
  );

  // ---------------------------------------------------------------------------
  // Completer
  // ---------------------------------------------------------------------------
  pcie_tl_completer #(
    .CPL_BUF_DEPTH (CPL_BUF_DEPTH)
  ) u_completer (
    .clk             (clk),
    .rst_n           (rst_n),
    .link_up         (link_up),
    .np_valid        (np_valid),
    .np_ready        (np_ready),
    .np_req          (np_req),
    .np_rel_valid    (np_rel_valid),
    .np_rel_npd      (np_rel_npd),
    .cfg_rd_reg      (cfg_rd_reg),
    .cfg_rd_data     (cfg_rd_data),
    .cfg_wr_en       (cfg_wr_en),
    .cfg_wr_reg      (cfg_wr_reg),
    .cfg_wr_data     (cfg_wr_data),
    .cfg_wr_be       (cfg_wr_be),
    .cfg_capture_en  (cfg_capture_en),
    .cfg_capture_bus (cfg_capture_bus),
    .cfg_capture_dev (cfg_capture_dev),
    .completer_id    (completer_id),
    .mps             (mps),
    .bar0_mask       (bar0_mask),
    .tgt_rd_valid    (tgt_rd_valid),
    .tgt_rd_ready    (tgt_rd_ready),
    .tgt_rd_addr     (tgt_rd_addr),
    .tgt_rdata_valid (tgt_rdata_valid),
    .tgt_rdata       (tgt_rdata),
    .cpl_valid       (cp_valid),
    .cpl_desc        (cp_desc),
    .cpl_done        (cp_done),
    .cpl_data_pop    (cp_data_pop),
    .cpl_data        (cp_data)
  );

  // ---------------------------------------------------------------------------
  // Requester
  // ---------------------------------------------------------------------------
  pcie_tl_requester #(
    .P_DATA_DEPTH (2 * CPL_BUF_DEPTH),
    .CPL_BUDGET   (CPL_BUDGET),
    .CTO_TICK_CYCLES (CTO_TICK_CYCLES)
  ) u_requester (
    .clk             (clk),
    .rst_n           (rst_n),
    .link_up         (link_up),
    .bus_master_en   (bus_master_en),
    .req_valid       (req_valid),
    .req_ready       (req_ready),
    .req_wr          (req_wr),
    .req_addr        (req_addr),
    .req_len         (req_len),
    .req_first_be    (req_first_be),
    .req_last_be     (req_last_be),
    .req_tag         (req_tag),
    .wd_valid        (wd_valid),
    .wd_ready        (wd_ready),
    .wd_data         (wd_data),
    .wd_last         (wd_last),
    .p_pending       (rq_p_pending),
    .p_hdr_cnt       (rq_p_hdr_cnt),
    .p_valid         (rq_p_valid),
    .p_req           (rq_p_req),
    .p_take          (rq_p_take),
    .p_data_pop      (rq_p_data_pop),
    .p_data          (rq_p_data),
    .np_valid        (rq_np_valid),
    .np_req          (rq_np_req),
    .np_take         (rq_np_take),
    .tag_outstanding (tag_outstanding),
    .tag_free_valid  (tag_free_valid),
    .tag_free        (tag_free),
    .cto_value          (cto_value),
    .cto_disable        (cto_disable),
    .np_sent_valid      (np_sent_valid),
    .np_sent_tag        (np_sent_tag),
    .arrive_final_valid (arrive_final_valid),
    .arrive_final_tag   (arrive_final_tag),
    .cpl_bad_valid      (cpl_bad_valid),
    .cpl_bad_tag        (cpl_bad_tag),
    .cpl_hold_valid     (cpl_hold_valid),
    .cpl_hold_tag       (cpl_hold_tag),
    .ing_pkt_cnt        (ing_pkt_cnt),
    .ing_mid_pkt        (ing_mid_pkt),
    .prs_pkt_cnt        (prs_pkt_cnt),
    .cto_valid          (cto_valid),
    .cto_tag            (cto_tag)
  );

  // ---------------------------------------------------------------------------
  // TX
  // ---------------------------------------------------------------------------
  pcie_tl_tx u_tx (
    .clk           (clk),
    .rst_n         (rst_n),
    .link_up       (link_up),
    .requester_id  (completer_id),
    .tx_valid      (tx_valid),
    .tx_ready      (tx_ready),
    .tx_data       (tx_data),
    .tx_sop        (tx_sop),
    .tx_eop        (tx_eop),
    .fc_ph_limit   (fc_ph_limit),
    .fc_pd_limit   (fc_pd_limit),
    .fc_nph_limit  (fc_nph_limit),
    .fc_npd_limit  (fc_npd_limit),
    .fc_cplh_limit (fc_cplh_limit),
    .fc_cpld_limit (fc_cpld_limit),
    .fc_inf        (fc_inf),
    .fc_ph_cons    (fc_ph_cons),
    .fc_pd_cons    (fc_pd_cons),
    .fc_nph_cons   (fc_nph_cons),
    .fc_npd_cons   (fc_npd_cons),
    .fc_cplh_cons  (fc_cplh_cons),
    .fc_cpld_cons  (fc_cpld_cons),
    .p_pending     (rq_p_pending),
    .p_hdr_cnt     (rq_p_hdr_cnt),
    .p_valid       (rq_p_valid),
    .p_req         (rq_p_req),
    .p_take        (rq_p_take),
    .p_data_pop    (rq_p_data_pop),
    .p_data        (rq_p_data),
    .np_valid      (rq_np_valid),
    .np_req        (rq_np_req),
    .np_take       (rq_np_take),
    .np_sent_valid (np_sent_valid),
    .np_sent_tag   (np_sent_tag),
    .cpl_valid     (cp_valid),
    .cpl_desc      (cp_desc),
    .cpl_done      (cp_done),
    .cpl_data_pop  (cp_data_pop),
    .cpl_data      (cp_data)
  );

  assign cfg_mem_en        = mem_en;
  assign cfg_bus_master_en = bus_master_en;
  assign cfg_completer_id  = completer_id;
  assign cfg_mps           = mps;

endmodule : pcie_tl_top
