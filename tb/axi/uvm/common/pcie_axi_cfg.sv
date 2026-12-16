// =============================================================================
// pcie_axi_cfg.sv
// Configuration objects of the stage 2 AXI bridge environment
//   axi4_agent_cfg   : S_AXI master agent / M_AXI slave agent
//   apb_agent_cfg    : APB master agent
//   pcie_axi_atu_win : one outbound ATU window (init sequence, reg model)
//   pcie_axi_mrd_fate: what pcie_axi_host_seq did with one MRd of the bridge
//                      (read by the outbound scoreboard to predict RRESP)
//   pcie_axi_cfg     : environment configuration; embeds the existing
//                      pcie_tl_env_cfg (published as "env_cfg", 12.2)
// =============================================================================

// -----------------------------------------------------------------------------
// Address range that the M_AXI slave answers with an error (12.3)
// -----------------------------------------------------------------------------
class axi4_err_range extends uvm_object;
  `uvm_object_utils(axi4_err_range)
  bit [31:0] lo;
  bit [31:0] hi;            // inclusive
  bit [1:0]  resp = 2'b10;  // SLVERR / DECERR
  bit        on_wr = 1;
  bit        on_rd = 1;
  function new(string name = "axi4_err_range");
    super.new(name);
  endfunction
endclass : axi4_err_range

// -----------------------------------------------------------------------------
class axi4_agent_cfg extends uvm_object;
  `uvm_object_utils(axi4_agent_cfg)

  virtual axi4_if         vif;
  uvm_active_passive_enum is_active = UVM_ACTIVE;
  bit                     is_s_axi  = 1;   // 1: S_AXI (bridge is the slave), 0: M_AXI
  int unsigned            id_w      = 8;   // ID width of the port

  // ---- master (S_AXI) ----
  int unsigned  max_wr_out   = 4;          // write bursts outstanding (AW issued, B not received)
  int unsigned  max_rd_out   = 8;          // read bursts outstanding
  axi4_ready_e  bready_mode  = RDY_RANDOM;
  axi4_ready_e  rready_mode  = RDY_RANDOM;
  int unsigned  ready_pct    = 80;         // RDY_RANDOM / RDY_TOGGLE probability (bready / rready)
  int unsigned  ready_dly_max = 4;         // RDY_AFTER_VALID: 0..ready_dly_max cycles
  bit           chk_master   = 1;          // master legality checks in the monitor (WLAST, WSTRB lanes)

  // ---- slave (M_AXI) ----
  axi4_ready_e  aw_ready_mode = RDY_RANDOM;
  axi4_ready_e  w_ready_mode  = RDY_RANDOM;
  axi4_ready_e  ar_ready_mode = RDY_RANDOM;
  int unsigned  aw_ready_pct  = 80;
  int unsigned  w_ready_pct   = 80;
  int unsigned  ar_ready_pct  = 80;
  int unsigned  b_lat_min     = 1;          // cycles from the last W / AW to BVALID
  int unsigned  b_lat_max     = 8;
  int unsigned  r_lat_min     = 1;          // cycles from AR to the first RVALID
  int unsigned  r_lat_max     = 8;
  int unsigned  r_gap_max     = 0;          // idle cycles between R beats of a burst
  // memory: indexed by (axi address - mem_base) & mem_mask so that it uses the
  // same index (BAR0 offset) and background pattern as pcie_tl_scoreboard.shadow
  pcie_mem_model mem;
  bit [31:0]     mem_base   = 32'h0;
  bit [31:0]     mem_mask   = 32'hFFFF_FFFF;
  // error injection: address ranges and the next N transactions
  axi4_err_range err_ranges[$];
  int unsigned   err_next_wr = 0;
  bit [1:0]      err_next_wr_resp = 2'b10;
  int unsigned   err_next_rd = 0;
  bit [1:0]      err_next_rd_resp = 2'b11;

  function new(string name = "axi4_agent_cfg");
    super.new(name);
  endfunction

  function bit [31:0] mem_off(bit [31:0] a);
    return (a - mem_base) & mem_mask;
  endfunction
endclass : axi4_agent_cfg

// -----------------------------------------------------------------------------
class apb_agent_cfg extends uvm_object;
  `uvm_object_utils(apb_agent_cfg)
  virtual apb_if          vif;
  uvm_active_passive_enum is_active = UVM_ACTIVE;
  int unsigned            idle_pct  = 30;   // chance of an IDLE cycle between back-to-back transfers
  function new(string name = "apb_agent_cfg");
    super.new(name);
  endfunction
endclass : apb_agent_cfg

// -----------------------------------------------------------------------------
class pcie_axi_atu_win extends uvm_object;
  `uvm_object_utils(pcie_axi_atu_win)
  bit        en;
  bit [31:0] axi_base;     // [11:0] = 0
  bit [31:0] axi_limit;    // last byte of the last page ([11:0] = FFF)
  bit [63:0] pcie_base;    // [11:0] = 0
  function new(string name = "pcie_axi_atu_win");
    super.new(name);
  endfunction
  function void set(bit e, bit [31:0] b, bit [31:0] l, bit [63:0] p);
    en        = e;
    axi_base  = {b[31:12], 12'h000};
    axi_limit = {l[31:12], 12'hFFF};
    pcie_base = {p[63:12], 12'h000};
  endfunction
endclass : pcie_axi_atu_win

// -----------------------------------------------------------------------------
// Fate of one MRd as decided by pcie_axi_host_seq (12.4: the expected error
// beats of an outbound read follow from the Host model settings)
// -----------------------------------------------------------------------------
typedef enum { MF_OK, MF_DROP, MF_PARTIAL, MF_LATE, MF_STATUS, MF_MANUAL } pcie_axi_mrd_fate_e;

class pcie_axi_mrd_fate extends uvm_object;
  `uvm_object_utils(pcie_axi_mrd_fate)
  bit [63:0]          addr;          // MRd address (DW aligned)
  int unsigned        len;           // DW
  bit [7:0]           tag;
  time                t_rx;          // received by the Host
  pcie_axi_mrd_fate_e kind;
  bit [2:0]           sts;           // MF_STATUS: completion status
  int unsigned        n_sent;        // DWs sent in successful completions
  bit                 pois[];        // per DW: sent in a poisoned completion
  bit                 used;          // matched with a segment by the scoreboard
  function new(string name = "pcie_axi_mrd_fate");
    super.new(name);
  endfunction
  function string convert2string();
    return $sformatf("MRd %016h len %0d tag %02h at %0t: %s sts %0d sent %0d", addr, len, tag, t_rx,
                     kind.name(), sts, n_sent);
  endfunction
endclass : pcie_axi_mrd_fate

// -----------------------------------------------------------------------------
// Environment configuration
// -----------------------------------------------------------------------------
class pcie_axi_cfg extends uvm_object;
  `uvm_object_utils(pcie_axi_cfg)

  pcie_tl_env_cfg env_cfg;     // existing TL environment configuration (link / req / tgt agents)
  axi4_agent_cfg  s_cfg;       // S_AXI master agent
  axi4_agent_cfg  m_cfg;       // M_AXI slave agent
  apb_agent_cfg   p_cfg;       // APB agent
  virtual pcie_axi_tb_ctl_if ctl_vif;   // testbench control (mid-test reset, expected SVA failures)

  // ---- bridge parameters (must match tb_axi_top, which publishes them) ----
  int unsigned s_axi_id_w    = 8;
  int unsigned m_axi_id_w    = 1;
  int unsigned atu_num       = 4;
  int unsigned ob_wbuf_dw    = 128;
  int unsigned ob_wseg_depth = 4;
  int unsigned ob_rbuf_dw    = 512;
  int unsigned ob_rseg_max   = 8;
  int unsigned ob_ar_depth   = 2;
  int unsigned ib_rd_max     = 8;
  int unsigned ib_wr_max     = 1;

  // ---- software initialisation (10.4) done by the base virtual sequence ----
  pcie_axi_atu_win atu_init[];          // default: 4 windows, one above 4GB
  bit [31:0]       ib_base_init  = 32'h4000_0000;
  bit [7:0]        ib_attr_init  = 8'h02;          // CACHE=0000, PROT=010
  bit [31:0]       ib_err_rdata_init = 32'hFFFF_FFFF;
  bit [2:0]        mrrs_init     = 3'd2;           // 512B (<= Host Device Control MRRS reset value)
  bit [21:0]       int_enable_init = 22'h3F_FFFF;
  bit              ob_en_init    = 1;
  bit              ib_en_init    = 1;
  bit              do_init       = 1;              // run the 10.4 initialisation in the base vseq

  bit              has_coverage  = 1;
  // MRd fates published by pcie_axi_host_seq (fate_log_en = 1 once it runs)
  bit               fate_log_en;
  pcie_axi_mrd_fate mrd_fates[$];
  int unsigned     settle_quiet  = 200;            // idle cycles required by settle()

  function new(string name = "pcie_axi_cfg");
    super.new(name);
    env_cfg = pcie_tl_env_cfg::type_id::create("env_cfg");
    s_cfg   = axi4_agent_cfg::type_id::create("s_cfg");
    m_cfg   = axi4_agent_cfg::type_id::create("m_cfg");
    p_cfg   = apb_agent_cfg::type_id::create("p_cfg");
    s_cfg.is_s_axi = 1;
    m_cfg.is_s_axi = 0;
    // the requester / target sides of pcie_tl_top are internal: observe only (12.2)
    env_cfg.req_cfg.is_active = UVM_PASSIVE;
    env_cfg.tgt_cfg.is_active = UVM_PASSIVE;
    // M_AXI slave memory = the BAR0 reference memory of the TL scoreboard (12.2)
    m_cfg.mem = env_cfg.tgt_cfg.mem;
    atu_init = new[4];
    foreach (atu_init[i]) atu_init[i] = pcie_axi_atu_win::type_id::create($sformatf("atu%0d", i));
    atu_init[0].set(1, 32'h8000_0000, 32'h8000_FFFF, 64'h0000_0000_1000_0000);   // 3DW
    atu_init[1].set(1, 32'h8001_0000, 32'h8001_FFFF, 64'h0000_0001_2000_0000);   // 4DW (>= 4GB)
    atu_init[2].set(1, 32'h9000_0000, 32'h9000_3FFF, 64'h0000_0000_4000_0000);   // 3DW
    atu_init[3].set(1, 32'hA000_0000, 32'hA0FF_FFFF, 64'h0000_0002_0000_0000);   // 4DW, 16MB
  endfunction

  // Called by the base test after the parameters were read from tb_axi_top
  function void apply_params();
    s_cfg.id_w = s_axi_id_w;
    m_cfg.id_w = m_axi_id_w;
    m_cfg.mem_base = ib_base_init;
    m_cfg.mem_mask = env_cfg.bar0_size() - 1;
  endfunction

  function bit [31:0] bar0_size();
    return env_cfg.bar0_size();
  endfunction
endclass : pcie_axi_cfg
