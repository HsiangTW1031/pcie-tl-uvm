// =============================================================================
// pcie_tl_requester.sv
// Application requester:
//   * accepts MWr / MRd requests from the user logic
//   * MWr: header + payload are buffered until the payload is complete (Posted queue)
//   * MRd: allocates a tag (32 outstanding, Extended Tag disabled) (Non-Posted queue)
//   * keeps the outstanding-tag table used by RX to match completions
//   * Completion buffer reservation: an Endpoint advertises infinite completion
//     credits, so it may only issue a read when the RX buffer can absorb all of
//     its completions. Each MRd reserves  len + 4 * (ceil(len/16) + 1)  DW
//     (payload + one header per 64B RCB block) until its last completion is
//     consumed by the application.
// =============================================================================
module pcie_tl_requester
  import pcie_tl_pkg::*;
#(
  parameter int P_HDR_DEPTH  = 4,
  parameter int P_DATA_DEPTH = 128,     // DW, must hold >= 1 max payload
  parameter int NP_DEPTH     = 4,
  parameter int CPL_BUDGET   = 512,     // DW of RX buffer reserved for completions
  parameter int CTO_TICK_CYCLES = 250   // clock cycles per microsecond (completion timeout)
) (
  input  logic         clk,
  input  logic         rst_n,
  input  logic         link_up,
  input  logic         bus_master_en,

  // ---- Application request ----
  input  logic         req_valid,
  output logic         req_ready,
  input  logic         req_wr,          // 1: MWr, 0: MRd
  input  logic [63:0]  req_addr,        // byte address, DW aligned
  input  logic [10:0]  req_len,         // DW count 1..1024
  input  logic [3:0]   req_first_be,
  input  logic [3:0]   req_last_be,
  output logic [4:0]   req_tag,         // tag assigned to an MRd (valid on handshake)

  // ---- Application write data ----
  input  logic         wd_valid,
  output logic         wd_ready,
  input  logic [31:0]  wd_data,
  input  logic         wd_last,

  // ---- To TX : Posted ----
  output logic         p_pending,       // a Posted header is queued (ordering)
  output logic [7:0]   p_hdr_cnt,       // number of queued Posted headers
  output logic         p_valid,
  output mem_req_t     p_req,
  input  logic         p_take,
  input  logic         p_data_pop,
  output logic [31:0]  p_data,

  // ---- To TX : Non-Posted ----
  output logic         np_valid,
  output mem_req_t     np_req,
  input  logic         np_take,

  // ---- Tag table ----
  output logic [31:0]  tag_outstanding,  // completions for these tags are expected
  input  logic         tag_free_valid,
  input  logic [4:0]   tag_free,

  // ---- Completion timeout (G-02) ----
  input  logic [3:0]   cto_value,        // Device Control 2 [3:0]
  input  logic         cto_disable,      // Device Control 2 [4]
  input  logic         np_sent_valid,    // TX: MRd transmitted
  input  logic [4:0]   np_sent_tag,
  input  logic         arrive_final_valid, // RX ingress: final completion arrived
  input  logic [4:0]   arrive_final_tag,
  input  logic         cpl_hold_valid,   // RX parser busy with a completion of this tag
  input  logic [4:0]   cpl_hold_tag,
  input  logic [9:0]   ing_pkt_cnt,      // RX: TLPs written into the buffer
  input  logic         ing_mid_pkt,      // RX: a TLP is being written right now
  input  logic [9:0]   prs_pkt_cnt,      // RX: TLPs consumed by the parser
  output logic         cto_valid,        // read with tag cto_tag timed out (1-cycle pulse)
  output logic [4:0]   cto_tag
);

  localparam int MR_W = $bits(mem_req_t);

  // ---------------------------------------------------------------------------
  // Tag allocation (lowest free tag)
  // ---------------------------------------------------------------------------
  logic       tag_avail;
  logic [4:0] free_tag;
  logic [31:0] tag_busy;          // tag not FREE (also quarantined / draining tags)
  always_comb begin
    tag_avail = 1'b0;
    free_tag  = '0;
    for (int i = 31; i >= 0; i--) begin
      if (!tag_busy[i]) begin
        tag_avail = 1'b1;
        free_tag  = 5'(i);
      end
    end
  end
  assign req_tag = free_tag;

  // ---------------------------------------------------------------------------
  // Queues
  // ---------------------------------------------------------------------------
  logic p_hdr_full, p_hdr_empty, np_full, np_empty, pd_full;
  logic [MR_W-1:0] p_hdr_dout, np_dout;
  mem_req_t new_req;

  always_comb begin
    new_req.addr     = {req_addr[63:2], 2'b00};
    new_req.len      = req_len;
    new_req.first_be = req_first_be;
    new_req.last_be  = (req_len == 11'd1) ? 4'h0 : req_last_be;
    new_req.tag      = req_wr ? 8'h00 : {3'b000, free_tag};
  end

  // ---------------------------------------------------------------------------
  // Completion buffer reservation
  // ---------------------------------------------------------------------------
  function automatic logic [12:0] cpl_rsv(input logic [10:0] len);
    logic [12:0] l;
    l = {2'b00, len};
    return l + (((l + 13'd15) >> 4) + 13'd1) * 13'd4;
  endfunction

  logic [12:0] rsv_tag [32];
  logic [15:0] rsv_total;
  logic        rsv_ok;
  // No "first read always allowed" bypass: pcie_tl_top guarantees that
  // CPL_BUDGET >= cpl_rsv(1024), so every legal read fits an empty buffer.
  assign rsv_ok = (rsv_total + 16'(cpl_rsv(req_len))) <= 16'(CPL_BUDGET);

  // ---------------------------------------------------------------------------
  // Header / payload alignment across link down
  //   req_* and wd_* are independent channels (payload may lead or lag its
  //   header). wr_bal = MWr headers accepted - wd_last beats accepted; it is
  //   never cleared by link down. When the link drops, the FIFOs are flushed and
  //   the imbalance at that moment is exactly what the application still owes:
  //     wr_bal > 0 : payloads whose header was flushed  -> drop that many payloads
  //     wr_bal < 0 : headers whose payload was flushed  -> drop that many headers
  //   Dropped items are accepted (ready = 1) and discarded, also while the link
  //   is down, so the application never deadlocks on a flushed transfer.
  // ---------------------------------------------------------------------------
  logic signed [9:0] wr_bal, wr_bal_nxt;
  logic        [9:0] drop_pl, drop_hdr;
  logic              drop_pl_now, drop_hdr_now;
  logic              hdr_acc_any, last_acc_any;

  assign drop_pl_now  = (drop_pl  != '0);
  assign drop_hdr_now = (drop_hdr != '0);

  assign req_ready = (req_wr && drop_hdr_now) ||
                     (link_up && bus_master_en &&
                      (req_wr ? !p_hdr_full : (!np_full && tag_avail && rsv_ok)));

  logic req_fire, req_fire_p, req_fire_np;
  assign req_fire    = req_valid && req_ready;
  assign req_fire_p  = req_fire &&  req_wr && !drop_hdr_now;
  assign req_fire_np = req_fire && !req_wr;

  assign hdr_acc_any  = req_fire && req_wr;                 // queued or dropped
  assign last_acc_any = wd_valid && wd_ready && wd_last;    // queued or dropped
  assign wr_bal_nxt   = wr_bal + (hdr_acc_any ? 10'sd1 : 10'sd0)
                               - (last_acc_any ? 10'sd1 : 10'sd0);

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      wr_bal   <= '0;
      drop_pl  <= '0;
      drop_hdr <= '0;
    end else begin
      wr_bal <= wr_bal_nxt;
      if (!link_up) begin
        drop_pl  <= (wr_bal_nxt > 0) ? 10'(wr_bal_nxt)  : '0;
        drop_hdr <= (wr_bal_nxt < 0) ? 10'(-wr_bal_nxt) : '0;
      end else begin
        if (drop_pl_now  && last_acc_any) drop_pl  <= drop_pl  - 10'd1;
        if (drop_hdr_now && hdr_acc_any)  drop_hdr <= drop_hdr - 10'd1;
      end
    end
  end

  logic [$clog2(P_HDR_DEPTH):0] p_hdr_count;
  pcie_tl_fifo #(.WIDTH(MR_W), .DEPTH(P_HDR_DEPTH)) u_p_hdr (
    .clk(clk), .rst_n(rst_n), .clr(!link_up),
    .wr_en(req_fire_p), .din(new_req), .full(p_hdr_full),
    .rd_en(p_take), .dout(p_hdr_dout), .empty(p_hdr_empty), .count(p_hdr_count)
  );
  assign p_hdr_cnt = 8'(p_hdr_count);

  pcie_tl_fifo #(.WIDTH(32), .DEPTH(P_DATA_DEPTH)) u_p_data (
    .clk(clk), .rst_n(rst_n), .clr(!link_up),
    .wr_en(wd_valid && wd_ready && !drop_pl_now), .din(wd_data), .full(pd_full),
    .rd_en(p_data_pop), .dout(p_data), .empty(), .count()
  );

  pcie_tl_fifo #(.WIDTH(MR_W), .DEPTH(NP_DEPTH)) u_np (
    .clk(clk), .rst_n(rst_n), .clr(!link_up),
    .wr_en(req_fire_np), .din(new_req), .full(np_full),
    .rd_en(np_take), .dout(np_dout), .empty(np_empty), .count()
  );

  assign wd_ready = drop_pl_now || (link_up && !pd_full);

  // Number of complete payloads sitting in the data FIFO
  logic [7:0] p_pkt_cnt;
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n)        p_pkt_cnt <= '0;
    else if (!link_up) p_pkt_cnt <= '0;
    else               p_pkt_cnt <= p_pkt_cnt + 8'(wd_valid && wd_ready && wd_last && !drop_pl_now)
                                               - 8'(p_take);
  end

  assign p_pending = !p_hdr_empty;
  assign p_valid   = !p_hdr_empty && (p_pkt_cnt != 8'd0);
  assign p_req    = mem_req_t'(p_hdr_dout);
  assign np_valid = !np_empty;
  assign np_req   = mem_req_t'(np_dout);

  // ---------------------------------------------------------------------------
  // Tag table + Completion Timeout (G-02)
  //
  //   FREE    -> QUEUED   tag allocated at the application handshake
  //   QUEUED  -> ACTIVE   MRd transmitted (np_sent): timer starts, age = 0
  //   ACTIVE  -> ARRIVED  final completion entered the RX buffer: timer stops
  //   ARRIVED -> ACTIVE   the parser consumed that completion without delivering it
  //                       (prs_pkt_cnt passed the snapshot taken at arrival: Malformed,
  //                       framing error, Requester ID changed, ...): timer resumes with
  //                       its age kept. The snapshot is renewed by every further final
  //                       completion seen for the tag, so the tag waits for the last one.
  //   ACTIVE/ARRIVED -> FREE  final completion delivered (tag_free), reservation released
  //   ACTIVE  -> QUAR     timeout: cto_valid pulse, tag no longer expected, age = 0
  //   QUAR    -> DRAIN    quarantine of >= L elapsed; snapshot of the RX ingress count
  //   DRAIN   -> FREE     the parser has consumed every TLP that entered the RX buffer
  //                       before the end of the quarantine; reservation released
  //
  //   Completions arriving during QUAR/DRAIN are dropped as Unexpected, still have
  //   reserved RX space, and cannot be matched to a new request (tag not reused).
  //
  //   Timer: 1 us tick from CTO_TICK_CYCLES, epoch E = L/4, per-tag 4-bit age
  //   counted on epoch pulses in ACTIVE/ARRIVED/QUAR. Timeout at age >= 5, i.e.
  //   (L, 1.25L] after transmission (+ <= 32 cycles scan latency). One tag is
  //   examined per cycle (scan_idx), so at most one timeout per cycle.
  //   Device Control 2 values: 0001b L = 64 us, 0010b L = 4096 us, else 16384 us.
  // ---------------------------------------------------------------------------
  localparam logic [2:0] TS_FREE = 3'd0, TS_QUEUED = 3'd1, TS_ACTIVE = 3'd2,
                         TS_ARRIVED = 3'd3, TS_QUAR = 3'd4, TS_DRAIN = 3'd5;

  logic [2:0] tstate [32];
  logic [3:0] tage   [32];
  logic [9:0] tsnap  [32];

  always_comb begin
    for (int i = 0; i < 32; i++) begin
      tag_busy[i]        = (tstate[i] != TS_FREE);
      tag_outstanding[i] = (tstate[i] == TS_ACTIVE) || (tstate[i] == TS_ARRIVED);
    end
  end

  // ---- time base ----
  logic [15:0] cto_pre;
  logic [12:0] cto_ep, ep_last;
  logic        us_tick, epoch;
  always_comb begin
    case (cto_value)
      4'b0001: ep_last = 13'd15;      // E =   16 us, L =    64 us (50-100 us)
      4'b0010: ep_last = 13'd1023;    // E = 1024 us, L =  4096 us (1-10 ms)
      default: ep_last = 13'd4095;    // E = 4096 us, L = 16384 us (default 50 us-50 ms)
    endcase
  end
  assign us_tick = (cto_pre >= 16'(CTO_TICK_CYCLES - 1));
  assign epoch   = us_tick && (cto_ep >= ep_last);

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      cto_pre <= '0;
      cto_ep  <= '0;
    end else if (!link_up) begin
      cto_pre <= '0;
      cto_ep  <= '0;
    end else begin
      cto_pre <= us_tick ? 16'd0 : cto_pre + 16'd1;
      if (us_tick) cto_ep <= epoch ? 13'd0 : cto_ep + 13'd1;
    end
  end

  // ---- scanner ----
  logic [4:0]        scan_idx;
  logic              scan_hold, cto_fire, quar_end, drain_done, arr_lost;
  logic signed [9:0] drain_diff;
  assign scan_hold  = (cpl_hold_valid     && (cpl_hold_tag     == scan_idx)) ||
                      (arrive_final_valid && (arrive_final_tag == scan_idx));
  assign cto_fire   = link_up && !cto_disable && (tstate[scan_idx] == TS_ACTIVE) &&
                      (tage[scan_idx] >= 4'd5) && !scan_hold;
  assign quar_end   = link_up && (tstate[scan_idx] == TS_QUAR) && (tage[scan_idx] >= 4'd5);
  assign drain_diff = prs_pkt_cnt - tsnap[scan_idx];
  assign drain_done = link_up && (tstate[scan_idx] == TS_DRAIN) && !drain_diff[9];
  // ARRIVED, but the snooped final completion has been consumed by the parser and
  // the tag is neither being delivered (cpl_hold) nor freed: it was dropped.
  assign arr_lost   = link_up && (tstate[scan_idx] == TS_ARRIVED) && !drain_diff[9] &&
                      !scan_hold;
  assign cto_valid  = cto_fire;
  assign cto_tag    = scan_idx;

  logic rel_free;      // normal release by the final completion
  assign rel_free = tag_free_valid &&
                    ((tstate[tag_free] == TS_ACTIVE) || (tstate[tag_free] == TS_ARRIVED));

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      scan_idx  <= '0;
      rsv_total <= '0;
      for (int i = 0; i < 32; i++) begin
        tstate[i]  <= TS_FREE;
        tage[i]    <= '0;
        tsnap[i]   <= '0;
        rsv_tag[i] <= '0;
      end
    end else if (!link_up) begin
      rsv_total <= '0;
      for (int i = 0; i < 32; i++) begin
        tstate[i] <= TS_FREE;
        tage[i]   <= '0;
      end
    end else begin
      scan_idx <= scan_idx + 5'd1;
      if (req_fire_np) rsv_tag[free_tag] <= cpl_rsv(req_len);
      rsv_total <= rsv_total
                 + (req_fire_np ? 16'(cpl_rsv(req_len))    : 16'd0)
                 - (rel_free    ? 16'(rsv_tag[tag_free])   : 16'd0)
                 - (drain_done  ? 16'(rsv_tag[scan_idx])   : 16'd0);

      for (int i = 0; i < 32; i++) begin
        logic [2:0] st;
        logic [3:0] ag;
        st = tstate[i];
        ag = tage[i];
        if (epoch && (st == TS_ACTIVE || st == TS_ARRIVED || st == TS_QUAR) && ag != 4'hF)
          ag = ag + 4'd1;
        case (st)
          TS_FREE:
            if (req_fire_np && free_tag == 5'(i)) st = TS_QUEUED;
          TS_QUEUED:
            if (np_sent_valid && np_sent_tag == 5'(i)) begin
              st = TS_ACTIVE;
              ag = '0;
            end
          TS_ACTIVE:
            if (tag_free_valid && tag_free == 5'(i)) begin
              st = TS_FREE;
            end else if (cto_fire && scan_idx == 5'(i)) begin
              st = TS_QUAR;
              ag = '0;
            end else if (arrive_final_valid && arrive_final_tag == 5'(i)) begin
              st       = TS_ARRIVED;
              tsnap[i] <= ing_pkt_cnt + 10'd1;   // this TLP is still entering the buffer
            end
          TS_ARRIVED:
            if (tag_free_valid && tag_free == 5'(i))      st = TS_FREE;
            else if (arrive_final_valid && arrive_final_tag == 5'(i))
              tsnap[i] <= ing_pkt_cnt + 10'd1;          // wait for this one instead
            else if (arr_lost && scan_idx == 5'(i))         st = TS_ACTIVE;   // age kept
          TS_QUAR:
            if (quar_end && scan_idx == 5'(i)) begin
              st       = TS_DRAIN;
              tsnap[i] <= ing_pkt_cnt + (ing_mid_pkt ? 10'd1 : 10'd0);
            end
          TS_DRAIN:
            if (drain_done && scan_idx == 5'(i)) st = TS_FREE;
          default: st = TS_FREE;
        endcase
        tstate[i] <= st;
        tage[i]   <= ag;
      end
    end
  end

endmodule : pcie_tl_requester
