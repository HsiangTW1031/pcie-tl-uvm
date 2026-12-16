// =============================================================================
// pcie_tl_tx.sv
// Transmit side of the Transaction Layer
//   * Ordering-aware arbitration between Posted / Completion / Non-Posted
//       - nothing may pass a pending Posted request (RO not used)
//       - Completion has priority over Non-Posted, and either may proceed
//         when the other one is blocked by flow control
//   * Flow-control gating with the partner's credit limits
//   * TLP header generation and serialisation (32-bit datapath)
// =============================================================================
module pcie_tl_tx
  import pcie_tl_pkg::*;
(
  input  logic         clk,
  input  logic         rst_n,
  input  logic         link_up,
  input  logic [15:0]  requester_id,

  // ---- Link TX stream (to Data Link Layer) ----
  output logic         tx_valid,
  input  logic         tx_ready,
  output logic [31:0]  tx_data,
  output logic         tx_sop,
  output logic         tx_eop,

  // ---- Partner credit limits (from InitFC / UpdateFC) ----
  input  logic [7:0]   fc_ph_limit,
  input  logic [11:0]  fc_pd_limit,
  input  logic [7:0]   fc_nph_limit,
  input  logic [11:0]  fc_npd_limit,
  input  logic [7:0]   fc_cplh_limit,
  input  logic [11:0]  fc_cpld_limit,
  input  logic [5:0]   fc_inf,          // {cpld, cplh, npd, nph, pd, ph}

  // ---- Credits consumed (observability) ----
  output logic [7:0]   fc_ph_cons,
  output logic [11:0]  fc_pd_cons,
  output logic [7:0]   fc_nph_cons,
  output logic [11:0]  fc_npd_cons,
  output logic [7:0]   fc_cplh_cons,
  output logic [11:0]  fc_cpld_cons,

  // ---- Posted source ----
  input  logic         p_pending,       // Posted header queued (payload may be incomplete)
  input  logic [7:0]   p_hdr_cnt,       // number of queued Posted headers
  input  logic         p_valid,
  input  mem_req_t     p_req,
  output logic         p_take,
  output logic         p_data_pop,
  input  logic [31:0]  p_data,

  // ---- Non-Posted source ----
  input  logic         np_valid,
  input  mem_req_t     np_req,
  output logic         np_take,
  output logic         np_sent_valid,   // MRd header fully transmitted (completion timer start)
  output logic [4:0]   np_sent_tag,

  // ---- Completion source ----
  input  logic         cpl_valid,
  input  cpl_desc_t    cpl_desc,
  output logic         cpl_done,
  output logic         cpl_data_pop,
  input  logic [31:0]  cpl_data
);

  typedef enum logic [1:0] { SRC_P, SRC_NP, SRC_CPL } src_e;
  typedef enum logic [1:0] { T_IDLE, T_HDR, T_DATA } state_e;

  state_e      state;
  src_e        src_q;
  logic [31:0] hdr_q [4];
  logic [2:0]  hdr_len_q;
  logic [1:0]  hdr_idx;
  logic [10:0] data_len_q;
  logic [10:0] data_cnt;

  // ---------------------------------------------------------------------------
  // Header builders
  // ---------------------------------------------------------------------------
  function automatic void build_mem_hdr(input mem_req_t r, input logic wr,
                                        input logic [15:0] rid,
                                        output logic [31:0] h [4], output logic [2:0] hl);
    logic is64;
    logic [2:0] fmt;
    is64 = (r.addr[63:32] != 32'h0);
    fmt  = {1'b0, wr, is64};
    h[0] = {fmt, TYPE_MEM, 1'b0, 3'd0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0, 1'b0,
            2'b00, 2'b00, len_to_field(r.len)};
    h[1] = {rid, r.tag, r.last_be, r.first_be};
    if (is64) begin
      h[2] = r.addr[63:32];
      h[3] = {r.addr[31:2], 2'b00};
      hl   = 3'd4;
    end else begin
      h[2] = {r.addr[31:2], 2'b00};
      h[3] = 32'h0;
      hl   = 3'd3;
    end
  endfunction

  function automatic void build_cpl_hdr(input cpl_desc_t c,
                                        output logic [31:0] h [4], output logic [2:0] hl);
    logic [2:0] fmt;
    fmt  = c.has_data ? FMT_3DW_DATA : FMT_3DW_NODATA;
    h[0] = {fmt, TYPE_CPL, 1'b0, c.tc, 1'b0, c.attr[2], 1'b0, 1'b0, 1'b0, 1'b0,
            c.attr[1:0], 2'b00, c.has_data ? len_to_field(c.len) : 10'd0};
    h[1] = {c.cpl_id, c.status, 1'b0, c.byte_count};
    h[2] = {c.req_id, c.tag, 1'b0, c.lower_addr};
    h[3] = 32'h0;
    hl   = 3'd3;
  endfunction

  // ---------------------------------------------------------------------------
  // Credit checks
  // ---------------------------------------------------------------------------
  logic [8:0] p_dcred9, cpl_dcred9;
  assign p_dcred9   = data_credits(p_req.len);
  assign cpl_dcred9 = cpl_desc.has_data ? data_credits(cpl_desc.len) : 9'd0;

  logic p_ok, np_ok, cpl_ok;
  assign p_ok   = fc_hdr_ok (fc_ph_limit,   fc_ph_cons,   8'd1, fc_inf[0]) &&
                  fc_data_ok(fc_pd_limit,   fc_pd_cons,   {3'd0, p_dcred9}, fc_inf[1]);
  assign np_ok  = fc_hdr_ok (fc_nph_limit,  fc_nph_cons,  8'd1, fc_inf[2]);   // MRd: no data
  assign cpl_ok = fc_hdr_ok (fc_cplh_limit, fc_cplh_cons, 8'd1, fc_inf[4]) &&
                  fc_data_ok(fc_cpld_limit, fc_cpld_cons, {3'd0, cpl_dcred9}, fc_inf[5]);

  // ---------------------------------------------------------------------------
  // Arbitration (only in T_IDLE)
  // ---------------------------------------------------------------------------
  // Ordering: a Completion must not pass an OLDER Posted request, but it may
  // (and, to avoid starvation by a continuous MWr stream, does) go ahead of
  // Posted requests queued after it became ready. When a completion first
  // becomes valid, the number of Posted headers then queued is snapshotted
  // (cpl_p_ahead) and counted down as those headers are sent.
  // Non-Posted requests stay behind every queued Posted request.
  logic       sel_p, sel_np, sel_cpl;
  logic       cpl_seen;
  logic [7:0] cpl_p_ahead_q, cpl_p_ahead;
  assign cpl_p_ahead = cpl_seen ? cpl_p_ahead_q : p_hdr_cnt;

  always_comb begin
    sel_p   = 1'b0;
    sel_np  = 1'b0;
    sel_cpl = 1'b0;
    if (state == T_IDLE && link_up) begin
      if (cpl_valid && cpl_ok && (cpl_p_ahead == 8'd0)) begin
        sel_cpl = 1'b1;
      end else if (p_pending) begin
        sel_p = p_valid && p_ok;         // NP (and younger Cpl) wait behind P
      end else if (np_valid && np_ok) begin
        sel_np = 1'b1;
      end
    end
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      cpl_seen      <= 1'b0;
      cpl_p_ahead_q <= '0;
    end else if (!link_up || cpl_done) begin
      cpl_seen      <= 1'b0;
      cpl_p_ahead_q <= '0;
    end else if (cpl_valid) begin
      cpl_seen      <= 1'b1;
      cpl_p_ahead_q <= cpl_p_ahead - ((p_take && cpl_p_ahead != 8'd0) ? 8'd1 : 8'd0);
    end
  end

  assign p_take  = sel_p;
  assign np_take = sel_np;

  // ---------------------------------------------------------------------------
  // Output stream
  // ---------------------------------------------------------------------------
  assign tx_valid = (state == T_HDR) || (state == T_DATA);
  assign tx_data  = (state == T_HDR)  ? hdr_q[hdr_idx] :
                    (state == T_DATA) ? ((src_q == SRC_P) ? p_data : cpl_data) : 32'h0;
  assign tx_sop   = (state == T_HDR) && (hdr_idx == 2'd0);
  assign tx_eop   = ((state == T_HDR)  && ({1'b0, hdr_idx} == hdr_len_q - 3'd1) && (data_len_q == 11'd0)) ||
                    ((state == T_DATA) && (data_cnt == data_len_q - 11'd1));

  assign p_data_pop   = (state == T_DATA) && (src_q == SRC_P)   && tx_ready;
  assign cpl_data_pop = (state == T_DATA) && (src_q == SRC_CPL) && tx_ready;
  assign cpl_done     = (src_q == SRC_CPL) && tx_valid && tx_ready && tx_eop;
  // The Completion Timeout starts when the request is transmitted, i.e. its
  // last DW is accepted by the Data Link Layer (not when it is selected).
  assign np_sent_valid = (src_q == SRC_NP) && tx_valid && tx_ready && tx_eop;
  assign np_sent_tag   = hdr_q[1][12:8];               // MRd DW1: {Requester ID, Tag, BEs}

  // ---------------------------------------------------------------------------
  // FSM + consumed-credit counters
  // ---------------------------------------------------------------------------
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state        <= T_IDLE;
      src_q        <= SRC_P;
      hdr_len_q    <= 3'd3;
      hdr_idx      <= '0;
      data_len_q   <= '0;
      data_cnt     <= '0;
      for (int i = 0; i < 4; i++) hdr_q[i] <= '0;
      fc_ph_cons   <= '0;
      fc_pd_cons   <= '0;
      fc_nph_cons  <= '0;
      fc_npd_cons  <= '0;
      fc_cplh_cons <= '0;
      fc_cpld_cons <= '0;
    end else if (!link_up) begin
      state        <= T_IDLE;
      fc_ph_cons   <= '0;
      fc_pd_cons   <= '0;
      fc_nph_cons  <= '0;
      fc_npd_cons  <= '0;
      fc_cplh_cons <= '0;
      fc_cpld_cons <= '0;
    end else begin
      case (state)
        T_IDLE: begin
          logic [31:0] h [4];
          logic [2:0]  hl;
          h  = '{default: 32'h0};
          hl = 3'd3;
          if (sel_p) begin
            build_mem_hdr(p_req, 1'b1, requester_id, h, hl);
            src_q        <= SRC_P;
            data_len_q   <= p_req.len;
            fc_ph_cons   <= fc_ph_cons + 8'd1;
            fc_pd_cons   <= fc_pd_cons + {3'd0, p_dcred9};
          end else if (sel_cpl) begin
            build_cpl_hdr(cpl_desc, h, hl);
            src_q        <= SRC_CPL;
            data_len_q   <= cpl_desc.has_data ? cpl_desc.len : 11'd0;
            fc_cplh_cons <= fc_cplh_cons + 8'd1;
            fc_cpld_cons <= fc_cpld_cons + {3'd0, cpl_dcred9};
          end else if (sel_np) begin
            build_mem_hdr(np_req, 1'b0, requester_id, h, hl);
            src_q        <= SRC_NP;
            data_len_q   <= 11'd0;
            fc_nph_cons  <= fc_nph_cons + 8'd1;
          end
          if (sel_p || sel_cpl || sel_np) begin
            for (int i = 0; i < 4; i++) hdr_q[i] <= h[i];
            hdr_len_q <= hl;
            hdr_idx   <= '0;
            data_cnt  <= '0;
            state     <= T_HDR;
          end
        end

        T_HDR: if (tx_ready) begin
          hdr_idx <= hdr_idx + 2'd1;
          if ({1'b0, hdr_idx} == hdr_len_q - 3'd1) begin
            state <= (data_len_q == 11'd0) ? T_IDLE : T_DATA;
          end
        end

        T_DATA: if (tx_ready) begin
          data_cnt <= data_cnt + 11'd1;
          if (data_cnt == data_len_q - 11'd1) state <= T_IDLE;
        end

        default: state <= T_IDLE;
      endcase
    end
  end

endmodule : pcie_tl_tx
