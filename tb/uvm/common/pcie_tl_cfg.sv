// =============================================================================
// pcie_tl_cfg.sv
// Memory models and configuration objects
// =============================================================================

// -----------------------------------------------------------------------------
// Sparse DW memory with a deterministic background pattern
// -----------------------------------------------------------------------------
class pcie_mem_model extends uvm_object;
  `uvm_object_utils(pcie_mem_model)

  bit [31:0] seed_pattern = 32'h5A5A_0000;
  protected bit [31:0] mem [bit [63:0]];

  function new(string name = "pcie_mem_model");
    super.new(name);
  endfunction

  function bit [31:0] init_val(bit [63:0] dw_addr);
    return seed_pattern ^ {dw_addr[15:0], dw_addr[31:16]} ^ dw_addr[47:16];
  endfunction

  function bit [31:0] read(bit [63:0] byte_addr);
    bit [63:0] a = byte_addr >> 2;
    return mem.exists(a) ? mem[a] : init_val(a);
  endfunction

  function void write(bit [63:0] byte_addr, bit [31:0] data, bit [3:0] be);
    bit [63:0] a   = byte_addr >> 2;
    bit [31:0] old = read(byte_addr);
    for (int b = 0; b < 4; b++) if (be[b]) old[b*8 +: 8] = data[b*8 +: 8];
    mem[a] = old;
  endfunction

endclass : pcie_mem_model

// -----------------------------------------------------------------------------
// Link agent configuration (Root Complex / DLL model)
// -----------------------------------------------------------------------------
class pcie_link_agent_cfg extends uvm_object;
  `uvm_object_utils(pcie_link_agent_cfg)

  virtual pcie_link_if vif;
  uvm_active_passive_enum is_active = UVM_ACTIVE;

  int unsigned link_up_delay   = 20;    // cycles after reset
  int unsigned tx_ready_pct    = 80;    // DUT TX back-pressure (100 = never)

  // Credits advertised by the RC to the DUT (InitFC)
  int unsigned init_ph   = 32;
  int unsigned init_pd   = 256;
  int unsigned init_nph  = 16;
  int unsigned init_npd  = 16;
  int unsigned init_cplh = 0;
  int unsigned init_cpld = 0;
  bit [5:0]    fc_inf    = 6'b110000;   // {cpld,cplh,npd,nph,pd,ph}: Cpl infinite
  int unsigned credit_ret_min = 2;      // UpdateFC latency
  int unsigned credit_ret_max = 20;

  // Honour the DUT's advertised credits when sending TLPs
  bit          obey_dut_credits  = 1;
  // With credits obeyed the DUT must never de-assert rx_ready
  bit          check_rx_no_stall = 1;

  // Host memory / completer behaviour of the RC
  pcie_mem_model host_mem;
  bit [15:0]   rc_id          = 16'h0000;
  int unsigned rcb_bytes      = 64;      // Read Completion Boundary used to split
  int unsigned split_pct      = 50;      // chance to split at RCB
  int unsigned cpl_delay_min  = 2;
  int unsigned cpl_delay_max  = 40;
  bit [63:0]   ur_base        = 64'hFFFF_FFFF_FFFF_FFFF; // host region answering UR
  bit [63:0]   ur_limit       = 64'h0;

  function new(string name = "pcie_link_agent_cfg");
    super.new(name);
  endfunction
endclass : pcie_link_agent_cfg

// -----------------------------------------------------------------------------
// Requester (application) agent configuration
// -----------------------------------------------------------------------------
class pcie_req_agent_cfg extends uvm_object;
  `uvm_object_utils(pcie_req_agent_cfg)

  virtual pcie_req_if vif;
  uvm_active_passive_enum is_active = UVM_ACTIVE;
  int unsigned cpl_ready_pct = 80;

  function new(string name = "pcie_req_agent_cfg");
    super.new(name);
  endfunction
endclass : pcie_req_agent_cfg

// -----------------------------------------------------------------------------
// Target (BAR0 memory) agent configuration
// -----------------------------------------------------------------------------
class pcie_tgt_agent_cfg extends uvm_object;
  `uvm_object_utils(pcie_tgt_agent_cfg)

  virtual pcie_tgt_if vif;
  uvm_active_passive_enum is_active = UVM_ACTIVE;
  int unsigned wr_ready_pct = 80;
  int unsigned rd_ready_pct = 80;
  int unsigned rd_lat_min   = 1;
  int unsigned rd_lat_max   = 8;
  pcie_mem_model mem;

  function new(string name = "pcie_tgt_agent_cfg");
    super.new(name);
  endfunction
endclass : pcie_tgt_agent_cfg

// -----------------------------------------------------------------------------
// Environment configuration (must match the DUT parameters in tb_top)
// -----------------------------------------------------------------------------
class pcie_tl_env_cfg extends uvm_object;
  `uvm_object_utils(pcie_tl_env_cfg)

  pcie_link_agent_cfg link_cfg;
  pcie_req_agent_cfg  req_cfg;
  pcie_tgt_agent_cfg  tgt_cfg;

  // DUT parameters
  bit [15:0] vendor_id      = 16'hFEED;
  bit [15:0] device_id      = 16'hC0DE;
  bit [7:0]  revision_id    = 8'h01;
  bit [23:0] class_code     = 24'h058000;
  int        bar0_size_log2 = 12;
  bit [2:0]  mps_supported  = 3'd1;
  int        rx_ph_credits  = 8;
  int        rx_pd_credits  = 64;
  int        rx_nph_credits = 8;
  int        rx_npd_credits = 8;
  int        rx_fifo_depth  = 2048;  // DW
  int        cto_tick_cycles = 4;    // pcie_tl_top CTO_TICK_CYCLES (cycles per "us")
  int        clk_ns          = 4;    // tb_top clock period

  // Completion buffer budget of the requester (pcie_tl_top CPL_BUDGET)
  function int cpl_budget();
    return rx_fifo_depth - 4 * (rx_ph_credits + rx_nph_credits)
                         - 4 * (rx_pd_credits + rx_npd_credits);
  endfunction
  // DW reserved by one MRd of len DW (pcie_tl_requester cpl_rsv)
  function int cpl_rsv(int len);
    return len + 4 * ((len + 15) / 16 + 1);
  endfunction

  // Enumeration values programmed by the RC
  bit [7:0]  ep_bus         = 8'h01;
  bit [4:0]  ep_dev         = 5'd0;
  bit [31:0] bar0_addr      = 32'hF000_0000;
  bit [2:0]  mps_program    = 3'd1;   // Device Control MPS

  // Traffic amount
  int unsigned num_rc_txn   = 200;
  int unsigned num_app_txn  = 200;

  bit        has_coverage   = 1;

  function new(string name = "pcie_tl_env_cfg");
    super.new(name);
    link_cfg = pcie_link_agent_cfg::type_id::create("link_cfg");
    req_cfg  = pcie_req_agent_cfg::type_id::create("req_cfg");
    tgt_cfg  = pcie_tgt_agent_cfg::type_id::create("tgt_cfg");
    link_cfg.host_mem = pcie_mem_model::type_id::create("host_mem");
    link_cfg.host_mem.seed_pattern = 32'hA5A5_0000;
    tgt_cfg.mem       = pcie_mem_model::type_id::create("bar0_mem");
  endfunction

  function int unsigned bar0_size();
    return 1 << bar0_size_log2;
  endfunction

  function int unsigned mps_dw();
    return pcie_tl_util::mps_to_dw((mps_program > mps_supported) ? mps_supported : mps_program);
  endfunction
endclass : pcie_tl_env_cfg
