// =============================================================================
// pcie_tl_rx.sv
// Receive side of the Transaction Layer
//   * RX buffer (sized for the advertised P/NP credits), store-and-forward:
//     a TLP is parsed only after it has been received completely, and its real
//     length is checked against the header before anything is forwarded, so a
//     malformed TLP never has side effects.
//   * TLP header parse / check (malformed, unsupported request, unexpected cpl)
//   * Routing:
//       MWr          -> target write port (BAR0)
//       MRd/Cfg/NP   -> non-posted request queue (completer)
//       Cpl/CplD     -> application completion port (requester side)
//       Msg          -> silently discarded
//   * Advertised credit counters (CREDITS_ALLOCATED), Completion credits infinite
// =============================================================================
module pcie_tl_rx
  import pcie_tl_pkg::*;
#(
  parameter int RX_FIFO_DEPTH = 512,
  parameter int RX_PH_CREDITS  = 8,
  parameter int RX_PD_CREDITS  = 64,
  parameter int RX_NPH_CREDITS = 8,
  parameter int RX_NPD_CREDITS = 8,
  parameter int RX_MAX_PKTS    = 256      // TLPs that may sit in the RX buffer
) (
  input  logic         clk,
  input  logic         rst_n,
  input  logic         link_up,

  // ---- Link RX stream (from Data Link Layer) ----
  input  logic         rx_valid,
  output logic         rx_ready,
  input  logic [31:0]  rx_data,
  input  logic         rx_sop,
  input  logic         rx_eop,

  // ---- Config info ----
  input  logic         mem_en,
  input  logic [31:0]  bar0_base,
  input  logic [31:0]  bar0_mask,
  input  logic [2:0]   mps,
  input  logic [15:0]  completer_id,

  // ---- Target write port ----
  output logic         tgt_wr_valid,
  input  logic         tgt_wr_ready,
  output logic [31:0]  tgt_wr_addr,
  output logic [31:0]  tgt_wr_data,
  output logic [3:0]   tgt_wr_be,

  // ---- Non-posted requests to the completer ----
  output logic         np_valid,
  input  logic         np_ready,
  output np_req_t      np_req,
  input  logic         np_rel_valid,     // completer consumed one NP request
  input  logic [7:0]   np_rel_npd,

  // ---- Completions to the application ----
  output logic         cpl_valid,
  input  logic         cpl_ready,
  output logic [31:0]  cpl_data,
  output logic         cpl_sop,
  output logic         cpl_eop,
  output logic         cpl_last,          // last completion of the request
  output logic [4:0]   cpl_tag,
  output logic [2:0]   cpl_status,
  output logic [12:0]  cpl_byte_count,
  output logic [6:0]   cpl_lower_addr,
  output logic         cpl_poisoned,      // completion arrived with EP=1 (data must not be trusted)

  // ---- Tag bookkeeping (requester) ----
  input  logic [31:0]  tag_outstanding,
  output logic         tag_free_valid,
  output logic [4:0]   tag_free,

  // ---- Advertised (cumulative) credits ----
  output logic [7:0]   fc_ph_alloc,
  output logic [11:0]  fc_pd_alloc,
  output logic [7:0]   fc_nph_alloc,
  output logic [11:0]  fc_npd_alloc,

  // ---- Error events (1-cycle pulses) ----
  output logic         err_malformed,
  output logic         err_ur,           // received unsupported request (P or NP)
  output logic         err_unexp_cpl,
  output logic         ev_rcv_ur_cpl,
  output logic         ev_rcv_ca_cpl,
  output logic         ev_poison_req,    // poisoned MWr / CfgWr0 received (completer side)
  output logic         ev_poison_cpl,    // poisoned CplD received for our own read (requester side)

  // ---- Completion timeout support (G-02) ----
  output logic         arrive_final_valid, // final completion of a request entered the RX buffer
  output logic [4:0]   arrive_final_tag,
  output logic         cpl_bad_valid,      // a completion for one of our tags was dropped as Malformed
  output logic [4:0]   cpl_bad_tag,
  output logic         cpl_hold_valid,     // parser is deciding on / delivering a completion for this tag
  output logic [4:0]   cpl_hold_tag,
  output logic [9:0]   ing_pkt_cnt,        // TLPs fully written into the RX buffer (wraps)
  output logic         ing_mid_pkt,        // a TLP is being written into the RX buffer
  output logic [9:0]   prs_pkt_cnt         // TLPs fully consumed by the parser (wraps)
);

  // ---------------------------------------------------------------------------
  // RX buffer
  // ---------------------------------------------------------------------------
  logic        f_empty, f_full, f_pop;
  logic [33:0] f_dout;
  logic        f_valid, f_sop, f_eop;
  logic [31:0] f_data;

  // Per-TLP length FIFO (DW count measured at ingress)
  logic        l_full, l_empty, l_pop;
  logic [10:0] l_dout;
  logic [10:0] in_cnt, in_cnt_nxt;

  assign rx_ready   = link_up && !f_full && !l_full;
  assign in_cnt_nxt = rx_sop ? 11'd1 : ((in_cnt == 11'h7FF) ? in_cnt : in_cnt + 11'd1);

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n)                       in_cnt <= '0;
    else if (!link_up)                in_cnt <= '0;
    else if (rx_valid && rx_ready)    in_cnt <= rx_eop ? 11'd0 : in_cnt_nxt;
  end

  pcie_tl_fifo #(.WIDTH(11), .DEPTH(RX_MAX_PKTS)) u_len_fifo (
    .clk   (clk),
    .rst_n (rst_n),
    .clr   (!link_up),
    .wr_en (rx_valid && rx_ready && rx_eop),
    .din   (in_cnt_nxt),
    .full  (l_full),
    .rd_en (l_pop),
    .dout  (l_dout),
    .empty (l_empty),
    .count ()
  );

  pcie_tl_fifo #(.WIDTH(34), .DEPTH(RX_FIFO_DEPTH)) u_rx_fifo (
    .clk   (clk),
    .rst_n (rst_n),
    .clr   (!link_up),
    .wr_en (rx_valid && rx_ready),
    .din   ({rx_sop, rx_eop, rx_data}),
    .full  (f_full),
    .rd_en (f_pop),
    .dout  (f_dout),
    .empty (f_empty),
    .count ()
  );

  assign f_valid = !f_empty;
  assign {f_sop, f_eop, f_data} = f_dout;

  // ---------------------------------------------------------------------------
  // Ingress snoop for the completion timeout (G-02)
  //   A completion is "received" when it enters the TL receive buffer, not when
  //   the parser hands it to a (possibly slow) application. At DW2 of a 3DW
  //   Cpl/CplD addressed to us, report the tag if this is the request's final
  //   completion (same cpl_is_last() as the parser). The requester ignores the
  //   report unless the tag is ACTIVE.
  // ---------------------------------------------------------------------------
  logic [31:0] sn_dw0, sn_dw1;
  logic [10:0] sn_idx;
  logic        rx_beat;
  assign rx_beat = rx_valid && rx_ready;
  assign sn_idx  = rx_sop ? 11'd0 : in_cnt;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      sn_dw0 <= '0;
      sn_dw1 <= '0;
    end else if (rx_beat) begin
      if (sn_idx == 11'd0) sn_dw0 <= rx_data;
      if (sn_idx == 11'd1) sn_dw1 <= rx_data;
    end
  end

  assign arrive_final_valid = rx_beat && (sn_idx == 11'd2) &&
                              (sn_dw0[31:29] == FMT_3DW_NODATA || sn_dw0[31:29] == FMT_3DW_DATA) &&
                              (sn_dw0[28:24] == TYPE_CPL) &&
                              (rx_data[31:16] == completer_id) && (rx_data[15:13] == 3'b000) &&
                              cpl_is_last(sn_dw0, sn_dw1, rx_data);
  assign arrive_final_tag   = rx_data[12:8];
  assign ing_mid_pkt        = (in_cnt != 11'd0) || rx_beat;

  // Packet counters: ingress (EOP written) and parser (EOP popped, any path)
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      ing_pkt_cnt <= '0;
      prs_pkt_cnt <= '0;
    end else if (!link_up) begin
      ing_pkt_cnt <= '0;
      prs_pkt_cnt <= '0;
    end else begin
      if (rx_beat && rx_eop) ing_pkt_cnt <= ing_pkt_cnt + 10'd1;
      if (f_pop && f_eop)    prs_pkt_cnt <= prs_pkt_cnt + 10'd1;
    end
  end

  // ---------------------------------------------------------------------------
  // Parser state
  // ---------------------------------------------------------------------------
  typedef enum logic [3:0] {
    S_IDLE, S_HDR, S_DECIDE, S_MWR, S_NP_DATA, S_NP_PUSH,
    S_CPL_DATA, S_CPL_NODATA, S_DROP
  } state_e;

  state_e      state;
  logic [31:0] hdr [4];
  logic [2:0]  hdr_cnt;
  logic [2:0]  hdr_len;
  logic        pkt_ended;       // eop seen inside the header
  logic [10:0] pkt_len_q;       // real DW count of the current TLP
  logic [10:0] cnt;             // payload DW index

  // Per-packet decoded/latched info
  tlp_kind_e   kind_q;
  logic [31:0] wr_addr_q;       // offset inside BAR0
  logic [10:0] wr_len_q;
  logic [3:0]  wr_fbe_q, wr_lbe_q;
  np_req_t     np_q;
  // completion header
  logic [4:0]  cq_tag;
  logic [2:0]  cq_sts;
  logic [12:0] cq_bc;
  logic [6:0]  cq_la;
  logic [10:0] cq_len;
  logic        cq_last;
  logic        cq_poison;      // current completion is poisoned (EP=1)
  logic        np_poison_q;    // current NP request is a poisoned CfgWr0 (UR completion, poisoned error)

  // Credits pending release at end of packet
  logic [7:0]  pend_ph, pend_nph;
  logic [11:0] pend_pd, pend_npd;
  logic        np_will_push;

  // ---------------------------------------------------------------------------
  // Header field extraction
  // ---------------------------------------------------------------------------
  logic [2:0]  h_fmt;
  logic [4:0]  h_type;
  logic [2:0]  h_tc;
  logic [2:0]  h_attr;
  logic        h_td;
  logic        h_ep;
  logic [10:0] h_len;
  logic        h_has_data;
  logic [15:0] h_req_id;
  logic [7:0]  h_tag;
  logic [3:0]  h_fbe, h_lbe;
  logic [31:0] h_addr_hi, h_addr_lo;
  logic [15:0] h_cpl_id;
  logic [2:0]  h_cpl_sts;
  logic [12:0] h_cpl_bc;
  logic [15:0] h_cpl_req_id;
  logic [7:0]  h_cpl_tag;
  logic [6:0]  h_cpl_la;

  assign h_fmt      = hdr[0][31:29];
  assign h_type     = hdr[0][28:24];
  assign h_tc       = hdr[0][22:20];
  assign h_attr     = {hdr[0][18], hdr[0][13:12]};
  assign h_td       = hdr[0][15];
  assign h_ep       = hdr[0][14] && h_fmt[1];   // EP is only meaningful on TLPs with data
  assign h_len      = field_to_len(hdr[0][9:0]);
  assign h_has_data = h_fmt[1];
  assign h_req_id   = hdr[1][31:16];
  assign h_tag      = hdr[1][15:8];
  assign h_lbe      = hdr[1][7:4];
  assign h_fbe      = hdr[1][3:0];
  assign h_addr_hi  = h_fmt[0] ? hdr[2] : 32'h0;
  assign h_addr_lo  = h_fmt[0] ? {hdr[3][31:2], 2'b00} : {hdr[2][31:2], 2'b00};
  assign h_cpl_id     = hdr[1][31:16];
  assign h_cpl_sts    = hdr[1][15:13];
  assign h_cpl_bc     = (hdr[1][11:0] == 12'd0) ? 13'd4096 : {1'b0, hdr[1][11:0]};
  assign h_cpl_req_id = hdr[2][31:16];
  assign h_cpl_tag    = hdr[2][15:8];
  assign h_cpl_la     = hdr[2][6:0];

  // Kind decode
  tlp_kind_e h_kind;
  always_comb begin
    h_kind = K_BAD;
    if (h_fmt[2]) begin
      h_kind = K_BAD;                                   // TLP prefix: unsupported
    end else begin
      case (h_type)
        TYPE_MEM:   h_kind = h_has_data ? K_MWR : K_MRD;
        TYPE_MEMLK: h_kind = h_has_data ? K_BAD : K_NP_UNSUP;
        TYPE_IO:    h_kind = h_fmt[0] ? K_BAD : K_NP_UNSUP;
        TYPE_CFG0:  h_kind = h_fmt[0] ? K_BAD : (h_has_data ? K_CFGWR0 : K_CFGRD0);
        TYPE_CFG1:  h_kind = h_fmt[0] ? K_BAD : K_NP_UNSUP;
        TYPE_CPL:   h_kind = h_fmt[0] ? K_BAD : (h_has_data ? K_CPLD : K_CPL);
        default:    h_kind = (h_type[4:3] == 2'b10) ? K_MSG : K_BAD;
      endcase
    end
  end

  logic h_is_posted, h_is_np;
  assign h_is_posted = (h_kind == K_MWR) || (h_kind == K_MSG);
  assign h_is_np     = (h_kind == K_MRD) || (h_kind == K_CFGRD0) ||
                       (h_kind == K_CFGWR0) || (h_kind == K_NP_UNSUP);

  // Payload expected (data + optional digest)
  logic [11:0] h_exp_dw;
  assign h_exp_dw = (h_has_data ? {1'b0, h_len} : 12'd0) + {11'd0, h_td};

  // BAR0 hit
  logic h_bar_hit;
  assign h_bar_hit = mem_en && (h_addr_hi == 32'h0) &&
                     ((h_addr_lo & ~bar0_mask) == bar0_base);

  logic [10:0] mps_dw;
  assign mps_dw = mps_to_dw(mps);

  // Completion "last" detection:  Byte Count + LowerAddr[1:0] <= Length*4
  logic h_cpl_last;
  assign h_cpl_last = cpl_is_last(hdr[0], hdr[1], hdr[2]);   // same function as the ingress snoop

  logic h_cpl_expected;
  assign h_cpl_expected = (h_cpl_req_id == completer_id) && (h_cpl_tag[7:5] == 3'b0) &&
                          tag_outstanding[h_cpl_tag[4:0]];

  // Completion timeout must not fire for a tag while the parser decides on or
  // delivers one of its completions (the match uses tag_outstanding).
  assign cpl_hold_valid = ((state == S_DECIDE) && (h_kind == K_CPL || h_kind == K_CPLD)) ||
                          (state == S_CPL_DATA) || (state == S_CPL_NODATA);
  assign cpl_hold_tag   = (state == S_DECIDE) ? h_cpl_tag[4:0] : cq_tag;

  // ---------------------------------------------------------------------------
  // Datapath handshakes (combinational)
  // ---------------------------------------------------------------------------
  always_comb begin
    f_pop        = 1'b0;
    l_pop        = 1'b0;
    tgt_wr_valid = 1'b0;
    np_valid     = 1'b0;
    cpl_valid    = 1'b0;
    case (state)
      S_IDLE: begin                       // start only with a complete TLP buffered
        f_pop = f_valid && !l_empty;
        l_pop = f_valid && !l_empty;
      end
      S_HDR, S_NP_DATA, S_DROP: f_pop = f_valid;
      S_MWR: begin
        tgt_wr_valid = f_valid;
        f_pop        = f_valid && tgt_wr_ready;
      end
      S_NP_PUSH:    np_valid = 1'b1;
      S_CPL_DATA: begin
        cpl_valid = f_valid;
        f_pop     = f_valid && cpl_ready;
      end
      S_CPL_NODATA: cpl_valid = 1'b1;
      default: ;
    endcase
  end

  // Target write
  assign tgt_wr_addr = (wr_addr_q + {19'd0, cnt, 2'b00}) & bar0_mask;
  assign tgt_wr_data = f_data;
  always_comb begin
    if (cnt == 11'd0)                    tgt_wr_be = wr_fbe_q;
    else if (cnt == wr_len_q - 11'd1)    tgt_wr_be = wr_lbe_q;
    else                                 tgt_wr_be = 4'hF;
  end

  // NP request
  assign np_req = np_q;

  // Completion to application
  assign cpl_data       = (state == S_CPL_DATA) ? f_data : 32'h0;
  assign cpl_sop        = (cnt == 11'd0);
  assign cpl_eop        = (state == S_CPL_NODATA) ||
                          (cnt == cq_len - 11'd1) || f_eop;
  assign cpl_last       = cpl_eop && cq_last;
  assign cpl_tag        = cq_tag;
  assign cpl_status     = cq_sts;
  assign cpl_byte_count = cq_bc;
  assign cpl_lower_addr = cq_la;
  assign cpl_poisoned   = cq_poison;

  // ---------------------------------------------------------------------------
  // Parser FSM
  // ---------------------------------------------------------------------------
  logic pkt_end;        // final word of the current packet consumed
  logic set_malformed, set_ur, set_unexp, set_rcv_ur, set_rcv_ca;
  logic set_poison_req, set_poison_cpl;
  logic set_cpl_bad;
  logic [4:0] cpl_bad_tag_q;

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state          <= S_IDLE;
      hdr_cnt        <= '0;
      hdr_len        <= 3'd3;
      pkt_ended      <= 1'b0;
      pkt_len_q      <= '0;
      cnt            <= '0;
      kind_q         <= K_BAD;
      wr_addr_q      <= '0;
      wr_len_q       <= '0;
      wr_fbe_q       <= '0;
      wr_lbe_q       <= '0;
      np_q           <= '0;
      cq_tag         <= '0;
      cq_sts         <= '0;
      cq_bc          <= '0;
      cq_la          <= '0;
      cq_len         <= '0;
      cq_last        <= 1'b0;
      cq_poison      <= 1'b0;
      np_poison_q    <= 1'b0;
      pend_ph        <= '0;
      pend_pd        <= '0;
      pend_nph       <= '0;
      pend_npd       <= '0;
      np_will_push   <= 1'b0;
      for (int i = 0; i < 4; i++) hdr[i] <= '0;
      pkt_end        <= 1'b0;
      set_malformed  <= 1'b0;
      set_ur         <= 1'b0;
      set_unexp      <= 1'b0;
      set_rcv_ur     <= 1'b0;
      set_rcv_ca     <= 1'b0;
      set_poison_req <= 1'b0;
      set_poison_cpl <= 1'b0;
      set_cpl_bad    <= 1'b0;
      cpl_bad_tag_q  <= '0;
    end else if (!link_up) begin
      state         <= S_IDLE;
      pkt_end       <= 1'b0;
      set_malformed <= 1'b0;
      set_ur        <= 1'b0;
      set_unexp     <= 1'b0;
      set_rcv_ur    <= 1'b0;
      set_rcv_ca    <= 1'b0;
      set_poison_req <= 1'b0;
      set_poison_cpl <= 1'b0;
      set_cpl_bad    <= 1'b0;
    end else begin
      pkt_end       <= 1'b0;
      set_poison_req <= 1'b0;
      set_poison_cpl <= 1'b0;
      set_cpl_bad    <= 1'b0;
      set_malformed <= 1'b0;
      set_ur        <= 1'b0;
      set_unexp     <= 1'b0;
      set_rcv_ur    <= 1'b0;
      set_rcv_ca    <= 1'b0;

      case (state)
        // ---------------------------------------------------------------
        S_IDLE: if (f_valid && !l_empty) begin
          pkt_len_q    <= l_dout;
          pend_ph      <= '0;
          pend_pd      <= '0;
          pend_nph     <= '0;
          pend_npd     <= '0;
          np_will_push <= 1'b0;
          if (!f_sop) begin
            set_malformed <= 1'b1;               // data outside of a packet
            if (!f_eop) state <= S_DROP;
          end else if (f_eop) begin
            set_malformed <= 1'b1;               // 1-DW packet
          end else begin
            hdr[0]    <= f_data;
            hdr_cnt   <= 3'd1;
            hdr_len   <= f_data[29] ? 3'd4 : 3'd3;
            pkt_ended <= 1'b0;
            state     <= S_HDR;
          end
        end

        // ---------------------------------------------------------------
        S_HDR: if (f_valid) begin
          hdr[hdr_cnt[1:0]] <= f_data;
          hdr_cnt           <= hdr_cnt + 3'd1;
          if (hdr_cnt + 3'd1 == hdr_len) begin
            pkt_ended <= f_eop;
            state     <= S_DECIDE;
          end else if (f_eop) begin
            set_malformed <= 1'b1;               // truncated header
            state         <= S_IDLE;
          end
        end

        // ---------------------------------------------------------------
        S_DECIDE: begin
          logic       malformed;
          logic [8:0] dcred9;
          logic [7:0] dcred;
          kind_q <= h_kind;
          cnt    <= '0;
          dcred9 = data_credits(h_has_data ? h_len : 11'd0);
          dcred  = dcred9[7:0];

          // credits that will be returned at the end of this packet
          if (h_is_posted) begin
            pend_ph <= 8'd1;
            pend_pd <= {4'd0, dcred};
          end
          if (h_is_np) begin
            pend_nph <= 8'd1;
            pend_npd <= {4'd0, dcred};
          end

          // ---- malformed checks ----
          malformed = 1'b0;
          if (h_kind == K_BAD)                                    malformed = 1'b1;
          if ({1'b0, pkt_len_q} != {9'd0, hdr_len} + h_exp_dw)    malformed = 1'b1;
          if (h_kind == K_MWR && h_len > mps_dw)                  malformed = 1'b1;
          if ((h_kind == K_CFGRD0 || h_kind == K_CFGWR0) &&
              (h_len != 11'd1 || h_tc != 3'd0))                   malformed = 1'b1;
          if ((h_kind == K_CPLD) && (h_len > mps_dw))             malformed = 1'b1;

          // Common NP request fields
          np_q.kind        <= h_kind;
          np_q.ur          <= 1'b0;
          np_q.req_id      <= h_req_id;
          np_q.tag         <= h_tag;
          np_q.tc          <= h_tc;
          np_q.attr        <= h_attr;
          np_q.addr        <= h_addr_lo & bar0_mask;
          np_q.len         <= h_len;
          np_q.first_be    <= h_fbe;
          np_q.last_be     <= (h_len == 11'd1) ? 4'h0 : h_lbe;
          np_q.cfg_bdf     <= hdr[2][31:16];
          np_q.cfg_reg     <= hdr[2][11:2];
          np_q.wdata       <= '0;
          np_q.npd_credits <= dcred;

          if (malformed) begin
            set_malformed <= 1'b1;
            // A dropped completion for one of our tags: if the ingress snoop had
            // already stopped that tag's timer, the requester restarts it (G-02).
            if ((h_kind == K_CPL || h_kind == K_CPLD) &&
                (h_cpl_req_id == completer_id) && (h_cpl_tag[7:5] == 3'b0)) begin
              set_cpl_bad   <= 1'b1;
              cpl_bad_tag_q <= h_cpl_tag[4:0];
            end
            if (pkt_ended) begin
              pkt_end <= 1'b1;
              state   <= S_IDLE;
            end else begin
              state   <= S_DROP;
            end
          end else begin
            case (h_kind)
              K_MWR: begin
                wr_addr_q <= h_addr_lo & bar0_mask;
                wr_len_q  <= h_len;
                wr_fbe_q  <= h_fbe;
                wr_lbe_q  <= (h_len == 11'd1) ? h_fbe : h_lbe;
                if (!h_bar_hit) begin
                  set_ur <= 1'b1;                // posted UR: no completion
                  state  <= S_DROP;
                end else if (h_ep) begin
                  // Poisoned write (G-03): the data must not be used; it is
                  // discarded and "Poisoned TLP Received" is logged.
                  set_poison_req <= 1'b1;
                  state          <= S_DROP;
                end else begin
                  state <= S_MWR;
                end
              end

              K_MRD, K_CFGRD0, K_CFGWR0, K_NP_UNSUP: begin
                np_will_push <= 1'b1;
                np_poison_q  <= 1'b0;
                // Poisoned CfgWr0 (G-03): discarded, completed with UR, logged
                // as Poisoned TLP Received. A function-number UR takes precedence.
                if (h_kind == K_CFGWR0 && h_ep && hdr[2][18:16] == completer_id[2:0]) begin
                  np_q.ur     <= 1'b1;
                  np_poison_q <= 1'b1;
                end
                if (h_kind == K_MRD && !h_bar_hit)                 np_q.ur <= 1'b1;
                if (h_kind == K_NP_UNSUP)                          np_q.ur <= 1'b1;
                if ((h_kind == K_CFGRD0 || h_kind == K_CFGWR0) &&
                    hdr[2][18:16] != completer_id[2:0])            np_q.ur <= 1'b1;
                if (h_kind == K_MRD || h_kind == K_NP_UNSUP)
                  np_q.addr <= h_addr_lo;                          // keep low bits for UR cpl
                if (h_kind == K_MRD && h_bar_hit)
                  np_q.addr <= h_addr_lo & bar0_mask;
                state <= pkt_ended ? S_NP_PUSH : S_NP_DATA;
              end

              K_CPL, K_CPLD: begin
                cq_tag  <= h_cpl_tag[4:0];
                cq_sts  <= h_cpl_sts;
                cq_bc   <= h_cpl_bc;
                cq_la   <= h_cpl_la;
                cq_len  <= h_has_data ? h_len : 11'd1;
                cq_last <= h_cpl_last;
                cq_poison <= h_ep;
                if (h_cpl_sts == CPL_UR) set_rcv_ur <= 1'b1;
                if (h_cpl_sts == CPL_CA) set_rcv_ca <= 1'b1;
                if (!h_cpl_expected) begin
                  set_unexp <= 1'b1;
                  state     <= pkt_ended ? S_IDLE : S_DROP;
                end else begin
                  if (h_ep) set_poison_cpl <= 1'b1;   // unexpected takes precedence
                  state     <= h_has_data ? S_CPL_DATA : S_CPL_NODATA;
                end
              end

              default: begin                     // K_MSG: discard
                if (pkt_ended) begin
                  pkt_end <= 1'b1;
                  state   <= S_IDLE;
                end else begin
                  state   <= S_DROP;
                end
              end
            endcase
          end
        end

        // ---------------------------------------------------------------
        S_MWR: if (f_pop) begin
          cnt <= cnt + 11'd1;
          if (f_eop) begin
            if (cnt != wr_len_q - 11'd1 || h_td) set_malformed <= 1'b1;
            pkt_end <= 1'b1;
            state   <= S_IDLE;
          end else if (cnt == wr_len_q - 11'd1) begin
            if (!h_td) set_malformed <= 1'b1;
            state <= S_DROP;                       // digest (or garbage)
          end
        end

        // ---------------------------------------------------------------
        S_NP_DATA: if (f_pop) begin
          cnt <= cnt + 11'd1;
          if (cnt == 11'd0) np_q.wdata <= f_data;
          if (f_eop) begin
            if ({1'b0, cnt} + 12'd1 != h_exp_dw) begin
              set_malformed <= 1'b1;
              np_will_push  <= 1'b0;
              pkt_end       <= 1'b1;
              state         <= S_IDLE;
            end else begin
              state <= S_NP_PUSH;
            end
          end
        end

        // ---------------------------------------------------------------
        S_NP_PUSH: if (np_ready) begin
          if (np_poison_q)  set_poison_req <= 1'b1;
          else if (np_q.ur) set_ur         <= 1'b1;
          pkt_end <= 1'b1;                         // releases nothing for pushed NP
          state   <= S_IDLE;
        end

        // ---------------------------------------------------------------
        S_CPL_DATA: if (f_pop) begin
          cnt <= cnt + 11'd1;
          if (f_eop) begin
            if (cnt != cq_len - 11'd1 || h_td) set_malformed <= 1'b1;
            state <= S_IDLE;
          end else if (cnt == cq_len - 11'd1) begin
            if (!h_td) set_malformed <= 1'b1;
            state <= S_DROP;
          end
        end

        S_CPL_NODATA: if (cpl_ready) begin
          state <= pkt_ended ? S_IDLE : S_DROP;    // TD=1: discard the digest DW
        end

        // ---------------------------------------------------------------
        S_DROP: if (f_pop && f_eop) begin
          pkt_end <= 1'b1;
          state   <= S_IDLE;
        end

        default: state <= S_IDLE;
      endcase
    end
  end

  // Tag release on the last beat of the final completion
  assign tag_free_valid = cpl_valid && cpl_ready && cpl_last;
  assign tag_free       = cq_tag;

  // ---------------------------------------------------------------------------
  // Advertised credit counters
  // ---------------------------------------------------------------------------
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      fc_ph_alloc  <= 8'(RX_PH_CREDITS);
      fc_pd_alloc  <= 12'(RX_PD_CREDITS);
      fc_nph_alloc <= 8'(RX_NPH_CREDITS);
      fc_npd_alloc <= 12'(RX_NPD_CREDITS);
    end else if (!link_up) begin
      fc_ph_alloc  <= 8'(RX_PH_CREDITS);
      fc_pd_alloc  <= 12'(RX_PD_CREDITS);
      fc_nph_alloc <= 8'(RX_NPH_CREDITS);
      fc_npd_alloc <= 12'(RX_NPD_CREDITS);
    end else begin
      logic [7:0]  add_nph;
      logic [11:0] add_npd;
      add_nph = '0;
      add_npd = '0;
      if (pkt_end && !np_will_push) begin
        add_nph = pend_nph;
        add_npd = pend_npd;
      end
      if (np_rel_valid) begin
        add_nph = add_nph + 8'd1;
        add_npd = add_npd + {4'd0, np_rel_npd};
      end
      if (pkt_end) begin
        fc_ph_alloc <= fc_ph_alloc + pend_ph;
        fc_pd_alloc <= fc_pd_alloc + pend_pd;
      end
      fc_nph_alloc <= fc_nph_alloc + add_nph;
      fc_npd_alloc <= fc_npd_alloc + add_npd;
    end
  end

  // ---------------------------------------------------------------------------
  // Error outputs
  // ---------------------------------------------------------------------------
  assign err_malformed = set_malformed;
  assign err_ur        = set_ur;
  assign err_unexp_cpl = set_unexp;
  assign ev_rcv_ur_cpl = set_rcv_ur;
  assign ev_rcv_ca_cpl = set_rcv_ca;
  assign ev_poison_req = set_poison_req;
  assign ev_poison_cpl = set_poison_cpl;
  assign cpl_bad_valid = set_cpl_bad;
  assign cpl_bad_tag   = cpl_bad_tag_q;

endmodule : pcie_tl_rx
