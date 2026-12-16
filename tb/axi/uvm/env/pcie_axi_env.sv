// =============================================================================
// pcie_axi_env.sv
// Environment of the AXI bridge (docs/stage2_axi_bridge.md 12.2)
//
//   existing (reused, unchanged)              new
//   ---------------------------------------   ---------------------------------
//   link_agt  ACTIVE  (RC + DLL; the driver   s_agt   axi4_master_agent (S_AXI)
//             is pcie_adv_link_driver by      m_agt   axi4_slave_agent  (M_AXI)
//             the base test's override)       apb_agt apb_master_agent
//   req_agt   PASSIVE (monitor of u_tl req/   reg_pred, rm  register mirror
//             wd/cpl/cto)                     tlp_chk  TLP legality, MWr stream
//   tgt_agt   PASSIVE (monitor of u_tl tgt/   ob_sb    outbound end-to-end
//             cfg/err)                        ib_sb    inbound tgt_* <-> M_AXI
//   sb        pcie_tl_scoreboard (factory ->  axi_cov  12.6
//             pcie_axi_tl_scoreboard)         vseqr    pcie_axi_vseqr
//   cov       pcie_tl_coverage
//
// "env_cfg" (pcie_tl_env_cfg) is published by the base test for "*", so the
// link sequencer (pcie_rc_base_seq::pre_body) and the TL scoreboard find it.
// =============================================================================

// Virtual sequencer: extends pcie_tl_vseqr so that the existing director /
// host sequences (pcie_adv_rc_seq: link_seqr, cfg, sb) work unchanged. req_seqr
// stays null (the requester side is driven by the bridge, not by the TB).
class pcie_axi_vseqr extends pcie_tl_vseqr;
  `uvm_component_utils(pcie_axi_vseqr)

  axi4_sequencer         s_seqr;
  apb_sequencer          apb_seqr;
  pcie_axi_cfg           acfg;
  pcie_axi_reg_model     rm;
  pcie_axi_ob_scoreboard ob_sb;
  pcie_axi_ib_scoreboard ib_sb;
  pcie_axi_tl_scoreboard tl_sb;
  axi4_master_driver     s_drv;
  axi4_slave_driver      m_drv;
  axi4_monitor           s_mon;
  axi4_monitor           m_mon;

  function new(string name, uvm_component parent);
    super.new(name, parent);
  endfunction
endclass : pcie_axi_vseqr

// -----------------------------------------------------------------------------
class pcie_axi_env extends uvm_env;
  `uvm_component_utils(pcie_axi_env)

  pcie_axi_cfg           cfg;
  // existing
  pcie_link_agent        link_agt;
  pcie_req_agent         req_agt;
  pcie_tgt_agent         tgt_agt;
  pcie_axi_tl_scoreboard sb;
  pcie_tl_coverage       tl_cov;
  // new
  axi4_master_agent      s_agt;
  axi4_slave_agent       m_agt;
  apb_master_agent       apb_agt;
  pcie_axi_reg_model     rm;
  pcie_axi_reg_predictor reg_pred;
  pcie_axi_tlp_checker   tlp_chk;
  pcie_axi_ob_scoreboard ob_sb;
  pcie_axi_ib_scoreboard ib_sb;
  pcie_axi_coverage      axi_cov;
  pcie_axi_vseqr         vseqr;

  function new(string name, uvm_component parent);
    super.new(name, parent);
  endfunction

  function void build_phase(uvm_phase phase);
    pcie_tl_scoreboard base_sb;
    super.build_phase(phase);
    if (!uvm_config_db #(pcie_axi_cfg)::get(this, "", "axi_cfg", cfg))
      `uvm_fatal("CFG", "pcie_axi_cfg not found")

    uvm_config_db #(pcie_link_agent_cfg)::set(this, "link_agt", "cfg", cfg.env_cfg.link_cfg);
    uvm_config_db #(pcie_req_agent_cfg) ::set(this, "req_agt",  "cfg", cfg.env_cfg.req_cfg);
    uvm_config_db #(pcie_tgt_agent_cfg) ::set(this, "tgt_agt",  "cfg", cfg.env_cfg.tgt_cfg);
    uvm_config_db #(axi4_agent_cfg)     ::set(this, "s_agt",    "cfg", cfg.s_cfg);
    uvm_config_db #(axi4_agent_cfg)     ::set(this, "m_agt",    "cfg", cfg.m_cfg);
    uvm_config_db #(apb_agent_cfg)      ::set(this, "apb_agt",  "cfg", cfg.p_cfg);

    link_agt = pcie_link_agent::type_id::create("link_agt", this);
    req_agt  = pcie_req_agent ::type_id::create("req_agt",  this);
    tgt_agt  = pcie_tgt_agent ::type_id::create("tgt_agt",  this);
    base_sb  = pcie_tl_scoreboard::type_id::create("sb", this);
    if (!$cast(sb, base_sb))
      `uvm_fatal("CFG", "the TL scoreboard must be pcie_axi_tl_scoreboard (factory override of pcie_axi_base_test)")
    if (cfg.env_cfg.has_coverage) tl_cov = pcie_tl_coverage::type_id::create("tl_cov", this);

    s_agt    = axi4_master_agent::type_id::create("s_agt", this);
    m_agt    = axi4_slave_agent ::type_id::create("m_agt", this);
    apb_agt  = apb_master_agent ::type_id::create("apb_agt", this);
    rm       = pcie_axi_reg_model::type_id::create("rm");
    rm.configure(cfg.atu_num, cfg.env_cfg.bar0_size_log2);
    reg_pred = pcie_axi_reg_predictor::type_id::create("reg_pred", this);
    tlp_chk  = pcie_axi_tlp_checker  ::type_id::create("tlp_chk", this);
    ob_sb    = pcie_axi_ob_scoreboard::type_id::create("ob_sb", this);
    ib_sb    = pcie_axi_ib_scoreboard::type_id::create("ib_sb", this);
    if (cfg.has_coverage) axi_cov = pcie_axi_coverage::type_id::create("axi_cov", this);
    vseqr    = pcie_axi_vseqr::type_id::create("vseqr", this);

    reg_pred.cfg = cfg;  reg_pred.rm = rm;
    tlp_chk.rm   = rm;   tlp_chk.tl_sb = sb;
    ob_sb.cfg    = cfg;  ob_sb.rm = rm;  ob_sb.cov = axi_cov;
    ib_sb.cfg    = cfg;  ib_sb.rm = rm;  ib_sb.tl_sb = sb;  ib_sb.cov = axi_cov;
    if (axi_cov != null) begin
      axi_cov.cfg = cfg;
      axi_cov.rm  = rm;
    end
  endfunction

  function void connect_phase(uvm_phase phase);
    // ---- existing TL scoreboard (12.2): the link TX stream goes through the
    //      bridge hook (axi_tx_imp) instead of tx_imp ----
    sb.slave_mem = cfg.m_cfg.mem;
    link_agt.mon.rx_ap.connect(sb.rx_imp);
    link_agt.mon.tx_ap.connect(sb.axi_tx_imp);
    req_agt.mon.req_ap.connect(sb.axi_req_imp);   // link-down filter in front of write_req
    req_agt.mon.cpl_ap.connect(sb.cpl_imp);
    req_agt.mon.cto_ap.connect(sb.cto_imp);
    tgt_agt.mon.tgt_ap.connect(sb.tgt_imp);
    tgt_agt.mon.evt_ap.connect(sb.evt_imp);
    if (tl_cov != null) begin
      link_agt.mon.rx_ap.connect(tl_cov.rx_imp);
      link_agt.mon.tx_ap.connect(tl_cov.tx_imp);
      req_agt.mon.req_ap.connect(tl_cov.req_imp);
      req_agt.mon.cpl_ap.connect(tl_cov.cpl_imp);
    end
    // ---- registers ----
    apb_agt.mon.ap.connect(reg_pred.apb_imp);
    tgt_agt.mon.evt_ap.connect(reg_pred.evt_imp);
    // ---- outbound ----
    link_agt.mon.tx_ap.connect(tlp_chk.analysis_export);
    tlp_chk.mwr_ap.connect(ob_sb.mwr_imp);
    tlp_chk.mrd_ap.connect(ob_sb.mrd_imp);
    s_agt.mon.aw_ap.connect(ob_sb.aw_imp);
    s_agt.mon.wr_ap.connect(ob_sb.wr_imp);
    s_agt.mon.ar_ap.connect(ob_sb.ar_imp);
    s_agt.mon.rd_ap.connect(ob_sb.rd_imp);
    // ---- coverage ----
    if (axi_cov != null) begin
      s_agt.mon.hs_ap.connect(axi_cov.hs_imp);
      m_agt.mon.hs_ap.connect(axi_cov.hs_imp);
      s_agt.mon.aw_ap.connect(axi_cov.s_aw_imp);
      s_agt.mon.ar_ap.connect(axi_cov.s_ar_imp);
      s_agt.mon.wr_ap.connect(axi_cov.s_wr_imp);
      s_agt.mon.rd_ap.connect(axi_cov.s_rd_imp);
      m_agt.mon.aw_ap.connect(axi_cov.m_aw_imp);
      m_agt.mon.wr_ap.connect(axi_cov.m_wr_imp);
      apb_agt.mon.ap.connect(axi_cov.apb_imp);
      req_agt.mon.cpl_ap.connect(axi_cov.cpl_imp);
      req_agt.mon.req_ap.connect(axi_cov.req_imp);
    end
    // ---- virtual sequencer ----
    vseqr.link_seqr = link_agt.seqr;
    vseqr.req_seqr  = null;
    vseqr.cfg       = cfg.env_cfg;
    vseqr.sb        = sb;
    vseqr.tl_sb     = sb;
    vseqr.s_seqr    = s_agt.seqr;
    vseqr.apb_seqr  = apb_agt.seqr;
    vseqr.acfg      = cfg;
    vseqr.rm        = rm;
    vseqr.ob_sb     = ob_sb;
    vseqr.ib_sb     = ib_sb;
    vseqr.s_drv     = s_agt.drv;
    vseqr.m_drv     = m_agt.drv;
    vseqr.s_mon     = s_agt.mon;
    vseqr.m_mon     = m_agt.mon;
  endfunction

endclass : pcie_axi_env
