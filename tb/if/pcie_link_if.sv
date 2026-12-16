// =============================================================================
// pcie_link_if.sv
// Link-side interface of the Transaction Layer (TLP streams + flow control).
// The UVM link agent plays the role of the Data Link Layer / Root Complex.
// =============================================================================
interface pcie_link_if (input logic clk, input logic rst_n);

  logic        link_up;

  // DUT -> link
  logic        tx_valid;
  logic        tx_ready;
  logic [31:0] tx_data;
  logic        tx_sop;
  logic        tx_eop;

  // link -> DUT
  logic        rx_valid;
  logic        rx_ready;
  logic [31:0] rx_data;
  logic        rx_sop;
  logic        rx_eop;

  // partner (RC) credit limits seen by the DUT TX
  logic [7:0]  fc_ph_limit;
  logic [11:0] fc_pd_limit;
  logic [7:0]  fc_nph_limit;
  logic [11:0] fc_npd_limit;
  logic [7:0]  fc_cplh_limit;
  logic [11:0] fc_cpld_limit;
  logic [5:0]  fc_inf;

  // DUT TX consumed credits (observability)
  logic [7:0]  fc_ph_cons;
  logic [11:0] fc_pd_cons;
  logic [7:0]  fc_nph_cons;
  logic [11:0] fc_npd_cons;
  logic [7:0]  fc_cplh_cons;
  logic [11:0] fc_cpld_cons;

  // DUT RX advertised credits
  logic [7:0]  fc_ph_alloc;
  logic [11:0] fc_pd_alloc;
  logic [7:0]  fc_nph_alloc;
  logic [11:0] fc_npd_alloc;

  // ---------------------------------------------------------------------------
  // Clocking blocks
  // ---------------------------------------------------------------------------
  clocking drv_cb @(posedge clk);
    default input #1step output #1;
    output link_up;
    output rx_valid, rx_data, rx_sop, rx_eop;
    input  rx_ready;
    output tx_ready;
    input  tx_valid, tx_data, tx_sop, tx_eop;
    output fc_ph_limit, fc_pd_limit, fc_nph_limit, fc_npd_limit,
           fc_cplh_limit, fc_cpld_limit, fc_inf;
    input  fc_ph_alloc, fc_pd_alloc, fc_nph_alloc, fc_npd_alloc;
  endclocking

  clocking mon_cb @(posedge clk);
    default input #1step;
    input link_up;
    input tx_valid, tx_ready, tx_data, tx_sop, tx_eop;
    input rx_valid, rx_ready, rx_data, rx_sop, rx_eop;
    input fc_ph_limit, fc_pd_limit, fc_nph_limit, fc_npd_limit,
          fc_cplh_limit, fc_cpld_limit, fc_inf;
    input fc_ph_cons, fc_pd_cons, fc_nph_cons, fc_npd_cons, fc_cplh_cons, fc_cpld_cons;
    input fc_ph_alloc, fc_pd_alloc, fc_nph_alloc, fc_npd_alloc;
  endclocking

  modport drv_mp (clocking drv_cb, input clk, input rst_n);
  modport mon_mp (clocking mon_cb, input clk, input rst_n);

  // ---------------------------------------------------------------------------
  // Protocol assertions (valid/ready streaming)
  // ---------------------------------------------------------------------------
`ifndef PCIE_NO_SVA
  // TX: payload must be held stable while stalled
  property p_tx_stable;
    @(posedge clk) disable iff (!rst_n || !link_up)
      (tx_valid && !tx_ready) |=> (tx_valid && $stable({tx_data, tx_sop, tx_eop}));
  endproperty
  a_tx_stable: assert property (p_tx_stable)
    else $error("[SVA] TX stream changed while stalled");

  // TX: the DUT never inserts bubbles inside a TLP (needed by most DLL cores)
  logic tx_in_pkt;
  always_ff @(posedge clk or negedge rst_n)
    if (!rst_n)                    tx_in_pkt <= 1'b0;
    else if (!link_up)             tx_in_pkt <= 1'b0;   // TLP truncated by link down
    else if (tx_valid && tx_ready) tx_in_pkt <= !tx_eop;

  a_tx_no_bubble: assert property (@(posedge clk) disable iff (!rst_n || !link_up)
                                   tx_in_pkt |-> tx_valid)
    else $error("[SVA] TX bubble inside a TLP");

  a_tx_sop_framing: assert property (@(posedge clk) disable iff (!rst_n || !link_up)
                                     (tx_valid && !tx_in_pkt) |-> tx_sop)
    else $error("[SVA] TX first DW without SOP");

  a_tx_no_sop_inside: assert property (@(posedge clk) disable iff (!rst_n || !link_up)
                                       (tx_valid && tx_in_pkt) |-> !tx_sop)
    else $error("[SVA] TX SOP inside a TLP");

  a_tx_no_x: assert property (@(posedge clk) disable iff (!rst_n)
                              tx_valid |-> !$isunknown({tx_data, tx_sop, tx_eop}))
    else $error("[SVA] X on TX stream");

  a_rx_ready_known: assert property (@(posedge clk) disable iff (!rst_n)
                                     !$isunknown(rx_ready))
    else $error("[SVA] X on rx_ready");
`endif

endinterface : pcie_link_if
