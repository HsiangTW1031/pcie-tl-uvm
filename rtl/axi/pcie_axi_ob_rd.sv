// =============================================================================
// pcie_axi_ob_rd.sv
// Outbound read path: S_AXI AR / R  <->  MRd segments / completions
// (docs/stage2_axi_bridge.md section 6)
//
//   AR handshake : checks of 6.2 items 1-5 and the ATU lookup are done in the
//                  handshake cycle; CTRL.MRRS is sampled; the decoded AR waits
//                  in the AR queue (OB_AR_DEPTH).
//   Segmenter    : the AR queue head is cut into segments of at most
//                  min(32 << mrrs, 256) DW (6.3). A segment is allocated only
//                  when a segment table entry is free AND its len DWs fit in the
//                  reorder buffer (space reserved before the MRd is issued, so
//                  cpl_ready can stay 1). A rejected AR becomes one no-data
//                  segment of arlen+1 beats (no buffer space).
//   Segment table: ring of OB_RSEG_MAX entries, four pointers:
//                    freep <= outp <= issp <= tail
//                  tail  : next entry to allocate
//                  issp  : next entry to offer to pcie_axi_ob_arb (rs_*);
//                          no-data / terminated entries are skipped
//                  outp  : entry whose beats are read out to R (AR order, D-04(a))
//                  freep : oldest entry; freed once all its beats were read out
//                          AND its tag is no longer mapped (late completions of
//                          a terminated segment must never reach a reused entry)
//   Tag map      : 32 x {valid, segment}; written at the MRd handshake (req_tag),
//                  cleared by cpl_last, cto_valid or a link-down edge.
//   Completions  : per TLP (cpl_sop) Byte Count / Lower Address check against
//                  the segment's progress (exp_bc / exp_la of 6.6); status,
//                  poisoned, too little / too much data. Accepted DWs are
//                  written to rbuf[base + rcv] as {poisoned, data}.
//   R            : per-beat RRESP (6.7); beats < rcv come from the reorder
//                  buffer (OKAY, SLVERR if poisoned), beats >= rcv of a
//                  terminated segment are 0 with the segment's term_resp.
//                  Pipeline: fetch (RAM read) -> 4-deep beat queue -> output
//                  register, so all S_AXI outputs are flops.
//   Link down    : on the falling edge of link_up every unfinished segment
//                  (allocated or issued, rcv < len) is terminated with SLVERR
//                  (OB_RD_LINK_ABORT) and the tag map is cleared (9.2).
//
//   Interface to pcie_axi_ob_arb:
//     rs_valid / rs_addr / rs_len / rs_fbe / rs_lbe : entry issp, held until
//         rs_issued (MRd header accepted, tag = rs_tag in that cycle) or
//         rs_reject (link down / BME = 0 when the MRd was to be issued).
// =============================================================================
module pcie_axi_ob_rd
  import pcie_axi_pkg::*;
#(
  parameter int S_AXI_ID_W  = 8,
  parameter int OB_RBUF_DW  = 512,
  parameter int OB_RSEG_MAX = 8,
  parameter int OB_AR_DEPTH = 2
) (
  input  logic                  clk,
  input  logic                  rst_n,

  // ---- S_AXI read channels ----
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

  // ---- control ----
  input  logic                  ob_en,          // CTRL.OB_EN
  input  logic [2:0]            mrrs,           // CTRL.MRRS (sampled at AR)
  input  logic                  link_up,

  // ---- ATU lookup (combinational, instance in the top) ----
  output logic [31:0]           atu_addr,
  input  logic                  atu_hit,
  input  logic [63:0]           atu_pcie_addr,

  // ---- read segments -> pcie_axi_ob_arb ----
  output logic                  rs_valid,
  output logic [63:0]           rs_addr,
  output logic [10:0]           rs_len,
  output logic [3:0]            rs_fbe,
  output logic [3:0]            rs_lbe,
  input  logic                  rs_issued,
  input  logic [4:0]            rs_tag,
  input  logic                  rs_reject,

  // ---- pcie_tl_top completion interface ----
  input  logic                  cpl_valid,
  output logic                  cpl_ready,
  input  logic [31:0]           cpl_data,
  input  logic                  cpl_sop,
  input  logic                  cpl_eop,
  input  logic                  cpl_last,
  input  logic [4:0]            cpl_tag,
  input  logic [2:0]            cpl_status,
  input  logic [12:0]           cpl_byte_count,
  input  logic [6:0]            cpl_lower_addr,
  input  logic                  cpl_poisoned,
  input  logic                  cto_valid,
  input  logic [4:0]            cto_tag,

  // ---- events (INT_STATUS) / error record / counters ----
  output logic                  ev_unsup,       // OB_UNSUP (6.2 items 1-4)
  output logic                  ev_atu_miss,    // OB_RD_ATU_MISS
  output logic                  ev_not_ready,   // OB_RD_NOT_READY
  output logic                  ev_ur,          // OB_RD_UR (UR or reserved status)
  output logic                  ev_ca,          // OB_RD_CA
  output logic                  ev_poison,      // OB_RD_POISON
  output logic                  ev_cto,         // OB_RD_CTO
  output logic                  ev_link_abort,  // OB_RD_LINK_ABORT
  output logic                  ev_cpl_err,     // OB_RD_CPL_ERR
  output logic                  err_valid,      // OB_ERR_* record (IS_WRITE = 0)
  output logic [3:0]            err_code,
  output logic [15:0]           err_id,
  output logic [31:0]           err_addr,
  output logic                  cnt_burst,      // RLAST handshake
  output logic                  cnt_err,        // RLAST handshake of a burst with a non-OKAY beat
  output logic                  idle            // no AR, segment, MRd or R in progress
);

  localparam int RBW      = $clog2(OB_RBUF_DW);
  localparam int SIW      = $clog2(OB_RSEG_MAX);      // OB_RSEG_MAX >= 2 -> SIW >= 1
  localparam int unsigned NSEG = unsigned'(OB_RSEG_MAX);
  localparam int RQ_DEPTH = 4;                        // R beat queue
  localparam int RQW      = $clog2(RQ_DEPTH);
  localparam logic [SIW:0] NSEG_L   = (SIW+1)'(NSEG);
  localparam logic [RBW:0] RBUF_L   = (RBW+1)'(unsigned'(OB_RBUF_DW));

  localparam logic [2:0] CPL_ST_SC  = 3'b000;
  localparam logic [2:0] CPL_ST_CRS = 3'b010;
  localparam logic [2:0] CPL_ST_CA  = 3'b100;

  // Index of the first enabled lane of a (contiguous) First BE
  function automatic logic [1:0] fbe_lo(input logic [2:0] be);
    if (be[0])      return 2'd0;
    else if (be[1]) return 2'd1;
    else if (be[2]) return 2'd2;
    else            return 2'd3;
  endfunction

  function automatic logic [2:0] be_ones(input logic [3:0] be);
    return 3'(be[0]) + 3'(be[1]) + 3'(be[2]) + 3'(be[3]);
  endfunction

  // ===========================================================================
  // AR decode (6.2 items 1-5) in the handshake cycle -> AR queue
  // ===========================================================================
  typedef struct packed {
    logic [S_AXI_ID_W-1:0] id;
    logic [31:0]           addr;      // AXI address (error record, First BE)
    logic [7:0]            len;       // arlen
    logic [2:0]            size;
    logic [1:0]            rej;       // OB_REJ_*
    logic [61:0]           dwa;       // PCIe address [63:2] of the first DW
    logic [8:0]            seg_max;   // DW per MRd: min(32 << mrrs, 256)
  } ar_ent_t;
  localparam int ARE_W = $bits(ar_ent_t);

  logic       ar_fire, ar_cross;
  logic [1:0] ar_rej;
  logic [10:0] ar_mrrs_dw;
  ar_ent_t    ar_din, ar_head;
  logic [ARE_W-1:0] ar_dout;
  logic       ar_pop, ar_full_unused, ar_empty;
  logic [$clog2(OB_AR_DEPTH):0] ar_cnt;

  assign ar_fire    = s_axi_arvalid && s_axi_arready;
  assign atu_addr   = s_axi_araddr;
  // size = 2: cross = (addr[11:2] + len) > 1023 (11-bit add); single-beat narrow cannot cross
  assign ar_cross   = ({1'b0, s_axi_araddr[11:2]} + {3'b000, s_axi_arlen}) > 11'd1023;
  assign ar_mrrs_dw = size_enc_to_dw(mrrs);

  always_comb begin
    if (!ob_en)                                              ar_rej = OB_REJ_UNSUP;
    else if (s_axi_arburst != AXI_BURST_INCR)                ar_rej = OB_REJ_UNSUP;
    else if ((s_axi_arsize > 3'd2) ||
             ((s_axi_arsize < 3'd2) && (s_axi_arlen != 8'd0))) ar_rej = OB_REJ_UNSUP;
    else if ((s_axi_arsize == 3'd2) && ar_cross)             ar_rej = OB_REJ_UNSUP;
    else if (!atu_hit)                                       ar_rej = OB_REJ_MISS;
    else                                                     ar_rej = OB_REJ_NONE;
  end

  always_comb begin
    ar_din.id      = s_axi_arid;
    ar_din.addr    = s_axi_araddr;
    ar_din.len     = s_axi_arlen;
    ar_din.size    = s_axi_arsize;
    ar_din.rej     = ar_rej;
    ar_din.dwa     = atu_pcie_addr[63:2];
    ar_din.seg_max = (ar_mrrs_dw > 11'd256) ? 9'd256 : ar_mrrs_dw[8:0];
  end

  pcie_tl_fifo #(.WIDTH(ARE_W), .DEPTH(OB_AR_DEPTH)) u_ar_q (
    .clk(clk), .rst_n(rst_n), .clr(1'b0),
    .wr_en(ar_fire), .din(ar_din), .full(ar_full_unused),
    .rd_en(ar_pop), .dout(ar_dout), .empty(ar_empty), .count(ar_cnt)
  );
  assign ar_head = ar_ent_t'(ar_dout);

  // ===========================================================================
  // Segment table and tag map (state)
  // ===========================================================================
  logic                  st_vld    [NSEG];   // allocated (freep <= idx < tail)
  logic                  st_nodata [NSEG];   // rejected AR (6.2)
  logic                  st_term   [NSEG];   // terminated: beats >= rcv use st_resp
  logic [1:0]            st_resp   [NSEG];   // term_resp / no-data response
  logic                  st_tlive  [NSEG];   // a tag map entry points to this segment
  logic                  st_last   [NSEG];   // last segment of its AR (RLAST)
  logic [S_AXI_ID_W-1:0] st_id     [NSEG];
  logic [31:0]           st_axi    [NSEG];   // AXI address of the segment start (OB_ERR_ADDR)
  logic [61:0]           st_dwa    [NSEG];   // PCIe DW address of the first DW
  logic [8:0]            st_len    [NSEG];   // DW (beats for a no-data segment), 1..256
  logic [3:0]            st_fbe    [NSEG];
  logic [RBW-1:0]        st_base   [NSEG];   // reorder buffer start
  logic [8:0]            st_rcv    [NSEG];   // DWs written
  logic [8:0]            st_out    [NSEG];   // beats read out

  logic [SIW:0]          tail, issp, outp, freep;
  logic [8:0]            seg_off;            // DW offset of the next segment in the AR head
  logic [RBW:0]          rb_used, rb_tail;

  logic                  tm_v   [32];
  logic [SIW-1:0]        tm_seg [32];

  logic                  link_up_q;
  logic                  ld_edge;

  assign ld_edge = link_up_q && !link_up;

  // ===========================================================================
  // Segmenter (6.3): allocate one segment per cycle from the AR queue head
  // ===========================================================================
  logic [8:0]      h_ndw, h_rem, a_len;
  logic            a_last, a_nodata, alloc, seg_room, rb_room;
  logic [SIW-1:0]  t_idx;
  logic [31:0]     a_axi;
  logic [61:0]     a_dwa;
  logic [3:0]      a_fbe;
  logic [1:0]      a_resp;

  assign t_idx    = tail[SIW-1:0];
  assign h_ndw    = {1'b0, ar_head.len} + 9'd1;        // arlen + 1 (also 1 for a narrow beat)
  assign h_rem    = h_ndw - seg_off;
  assign a_nodata = (ar_head.rej != OB_REJ_NONE);
  assign a_len    = a_nodata ? h_ndw : ((h_rem > ar_head.seg_max) ? ar_head.seg_max : h_rem);
  assign a_last   = (seg_off + a_len) == h_ndw;
  assign seg_room = (tail - freep) < NSEG_L;
  assign rb_room  = (RBUF_L - rb_used) >= (RBW+1)'(a_len);
  assign alloc    = !ar_empty && seg_room && (a_nodata || rb_room);
  assign ar_pop   = alloc && a_last;

  // no carry out of [11:2]: the AR does not cross 4KB (checked at AR)
  assign a_dwa  = {ar_head.dwa[61:10], ar_head.dwa[9:0] + {1'b0, seg_off}};
  assign a_axi  = (seg_off == 9'd0) ? ar_head.addr : {ar_head.addr[31:2] + {21'd0, seg_off}, 2'b00};
  assign a_fbe  = (seg_off == 9'd0) ? lane_mask(ar_head.addr[1:0], ar_head.size) : 4'hF;
  assign a_resp = (ar_head.rej == OB_REJ_MISS) ? AXI_RESP_DECERR :
                  a_nodata ? AXI_RESP_SLVERR : AXI_RESP_OKAY;

  // ===========================================================================
  // Issue (rs_* to pcie_axi_ob_arb)
  // ===========================================================================
  logic            i_has, iss_skip, iss_adv;
  logic [SIW-1:0]  i_idx;

  assign i_idx    = issp[SIW-1:0];
  assign i_has    = (issp != tail);
  assign rs_valid = i_has && !st_nodata[i_idx] && !st_term[i_idx];
  assign iss_skip = i_has && (st_nodata[i_idx] || st_term[i_idx]);
  assign iss_adv  = rs_issued || rs_reject || iss_skip;
  assign rs_addr  = {st_dwa[i_idx], 2'b00};
  assign rs_len   = {2'b00, st_len[i_idx]};
  assign rs_fbe   = st_fbe[i_idx];
  assign rs_lbe   = (st_len[i_idx] == 9'd1) ? 4'h0 : 4'hF;

  // ===========================================================================
  // Completions (6.6) - cpl_ready is always 1
  // ===========================================================================
  logic            c_fire, c_tv, c_term_q, c_bad_sts, c_mismatch;
  logic            c_sop_drop, c_drop, drop_q, c_acc, c_wr, c_ovf, c_short, c_clr;
  logic            c_unexp, c_sts_term, c_term;
  logic [1:0]      c_term_resp;
  logic [SIW-1:0]  c_seg;
  logic [8:0]      c_len, c_rcv;
  logic [3:0]      c_fbe;
  logic [1:0]      c_lo;
  logic [12:0]     exp_bc;
  logic [6:0]      exp_la;
  logic [4:0]      c_a62;

  assign cpl_ready = 1'b1;
  assign c_fire    = cpl_valid && link_up;     // nothing is delivered for a link that is down
  assign c_tv      = tm_v[cpl_tag];
  assign c_seg     = tm_seg[cpl_tag];
  assign c_len     = st_len[c_seg];
  assign c_rcv     = st_rcv[c_seg];
  assign c_fbe     = st_fbe[c_seg];
  assign c_term_q  = st_term[c_seg];
  assign c_lo      = fbe_lo(c_fbe[2:0]);
  assign c_a62     = st_dwa[c_seg][4:0];        // PCIe address [6:2] of the first DW

  always_comb begin
    if (c_rcv == 9'd0) begin
      exp_bc = (c_len == 9'd1) ? {10'd0, be_ones(c_fbe)}
                               : ({2'b00, c_len, 2'b00} - {11'd0, c_lo});
      exp_la = {c_a62, c_lo};
    end else begin
      exp_bc = {2'b00, (c_len - c_rcv), 2'b00};
      exp_la = {c_a62 + c_rcv[4:0], 2'b00};
    end
  end

  assign c_bad_sts  = (cpl_status != CPL_ST_SC);
  assign c_mismatch = (cpl_byte_count != exp_bc) || (cpl_lower_addr != exp_la);

  always_comb begin
    c_term_resp = AXI_RESP_SLVERR;
    if (cpl_status == CPL_ST_CA || cpl_status == CPL_ST_CRS) c_term_resp = AXI_RESP_SLVERR;
    else if (c_bad_sts)                                       c_term_resp = AXI_RESP_DECERR; // UR, reserved
  end

  // First beat of a TLP: decide for the whole TLP
  assign c_unexp    = c_fire && cpl_sop && !c_tv;
  assign c_sts_term = c_fire && cpl_sop && c_tv && !c_term_q && c_bad_sts && (c_rcv < c_len);
  assign c_sop_drop = !c_tv || c_term_q || c_bad_sts || c_mismatch;
  assign c_drop     = cpl_sop ? c_sop_drop : drop_q;
  assign c_acc      = c_fire && c_tv && !c_drop && !c_term_q;   // status is SC here
  assign c_wr       = c_acc && (c_rcv < c_len);
  assign c_ovf      = c_acc && (c_rcv == c_len);                // host sent too much: dropped
  assign c_short    = c_acc && cpl_last && ((c_rcv + 9'(c_wr)) < c_len);
  assign c_clr      = c_fire && c_tv && cpl_last;
  // Byte Count / Lower Address mismatch of an SC TLP
  logic c_bcla_term;
  assign c_bcla_term = c_fire && cpl_sop && c_tv && !c_term_q && !c_bad_sts && c_mismatch && (c_rcv < c_len);
  assign c_term      = c_sts_term || c_bcla_term || c_short;
  // a failing TLP for a segment that already has all its data: dropped, only
  // OB_RD_CPL_ERR (6.6 / RD-7, like the data of c_ovf)
  logic c_late;
  assign c_late      = c_fire && cpl_sop && c_tv && !c_term_q && (c_bad_sts || c_mismatch) &&
                       (c_rcv == c_len);

  // ===========================================================================
  // Completion Timeout
  // ===========================================================================
  logic            t_hit, t_term;
  logic [SIW-1:0]  t_seg;
  assign t_hit  = cto_valid && tm_v[cto_tag];
  assign t_seg  = tm_seg[cto_tag];
  assign t_term = t_hit && !st_term[t_seg] && (st_rcv[t_seg] < st_len[t_seg]);

  // ===========================================================================
  // Link down: every unfinished segment is terminated
  // ===========================================================================
  logic [NSEG-1:0] ld_hit;
  always_comb begin
    for (int unsigned i = 0; i < NSEG; i++)
      ld_hit[i] = st_vld[i] && !st_nodata[i] && !st_term[i] && (st_rcv[i] < st_len[i]);
  end

  // ===========================================================================
  // Read out (R): fetch -> RAM -> beat queue -> output register
  // ===========================================================================
  logic            o_has, o_nd, o_use_ram, o_avail, o_lastbeat, fetch, room;
  logic [SIW-1:0]  o_idx, f_idx;
  logic            free_seg;

  logic                  p1_v, p1_ram, p1_last;
  logic [S_AXI_ID_W-1:0] p1_id;
  logic [1:0]            p1_resp;
  logic [32:0]           ram_rdata;

  localparam int RQE_W = S_AXI_ID_W + 32 + 2 + 1;
  logic             rq_push, rq_pop, rq_full_unused, rq_empty;
  logic [RQE_W-1:0] rq_din, rq_dout;
  logic [RQW:0]     rq_cnt;

  assign o_idx      = outp[SIW-1:0];
  assign o_has      = (outp != tail);
  assign o_nd       = st_nodata[o_idx];
  assign o_use_ram  = !o_nd && (st_out[o_idx] < st_rcv[o_idx]);
  assign o_avail    = o_has && (o_nd || o_use_ram || st_term[o_idx]);
  assign o_lastbeat = (st_out[o_idx] == (st_len[o_idx] - 9'd1));
  assign room       = (int'(rq_cnt) + int'(p1_v)) < RQ_DEPTH;
  assign fetch      = o_avail && room;

  assign f_idx      = freep[SIW-1:0];
  assign free_seg   = (freep != outp) && !st_tlive[f_idx];

  // reorder buffer addresses (base + offset, modulo OB_RBUF_DW)
  logic [RBW+8:0] rb_wsum, rb_rsum;
  assign rb_wsum = (RBW+9)'(st_base[c_seg]) + (RBW+9)'(c_rcv);
  assign rb_rsum = (RBW+9)'(st_base[o_idx]) + (RBW+9)'(st_out[o_idx]);

  pcie_axi_ram #(.WIDTH(33), .DEPTH(OB_RBUF_DW)) u_rbuf (
    .clk   (clk),
    .we    (c_wr),
    .waddr (rb_wsum[RBW-1:0]),
    .wdata ({cpl_poisoned, cpl_data}),
    .re    (fetch && o_use_ram),
    .raddr (rb_rsum[RBW-1:0]),
    .rdata (ram_rdata)
  );

  assign rq_push = p1_v;
  assign rq_din  = {p1_id,
                    p1_ram ? ram_rdata[31:0] : 32'h0,
                    p1_ram ? (ram_rdata[32] ? AXI_RESP_SLVERR : AXI_RESP_OKAY) : p1_resp,
                    p1_last};

  pcie_tl_fifo #(.WIDTH(RQE_W), .DEPTH(RQ_DEPTH)) u_rq (
    .clk(clk), .rst_n(rst_n), .clr(1'b0),
    .wr_en(rq_push), .din(rq_din), .full(rq_full_unused),
    .rd_en(rq_pop), .dout(rq_dout), .empty(rq_empty), .count(rq_cnt)
  );

  assign rq_pop = !rq_empty && (!s_axi_rvalid || s_axi_rready);

  // ===========================================================================
  // Sequential state
  // ===========================================================================
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      tail      <= '0;
      issp      <= '0;
      outp      <= '0;
      freep     <= '0;
      seg_off   <= '0;
      rb_used   <= '0;
      rb_tail   <= '0;
      drop_q    <= 1'b0;
      link_up_q <= 1'b0;
      p1_v      <= 1'b0;
      p1_ram    <= 1'b0;
      p1_last   <= 1'b0;
      p1_id     <= '0;
      p1_resp   <= AXI_RESP_OKAY;
      for (int unsigned i = 0; i < NSEG; i++) begin
        st_vld[i]    <= 1'b0;
        st_nodata[i] <= 1'b0;
        st_term[i]   <= 1'b0;
        st_resp[i]   <= AXI_RESP_OKAY;
        st_tlive[i]  <= 1'b0;
        st_last[i]   <= 1'b0;
        st_id[i]     <= '0;
        st_axi[i]    <= '0;
        st_dwa[i]    <= '0;
        st_len[i]    <= '0;
        st_fbe[i]    <= '0;
        st_base[i]   <= '0;
        st_rcv[i]    <= '0;
        st_out[i]    <= '0;
      end
      for (int unsigned t = 0; t < 32; t++) begin
        tm_v[t]   <= 1'b0;
        tm_seg[t] <= '0;
      end
    end else begin
      link_up_q <= link_up;

      // ---- pointers ----
      if (alloc)    tail  <= tail + 1'b1;
      if (iss_adv)  issp  <= issp + 1'b1;
      if (fetch && o_lastbeat) outp <= outp + 1'b1;
      if (free_seg) freep <= freep + 1'b1;
      if (alloc)    seg_off <= a_last ? 9'd0 : (seg_off + a_len);

      // ---- reorder buffer space: reserved at allocation, returned per beat read ----
      rb_used <= rb_used + ((alloc && !a_nodata) ? (RBW+1)'(a_len) : '0)
                         - ((fetch && !o_nd) ? (RBW+1)'(1) : '0);
      if (alloc && !a_nodata) rb_tail <= rb_tail + (RBW+1)'(a_len);

      if (c_fire && cpl_sop) drop_q <= c_sop_drop;

      // ---- read-out pipeline stage 1 ----
      p1_v <= fetch;
      if (fetch) begin
        p1_ram  <= o_use_ram;
        p1_id   <= st_id[o_idx];
        p1_resp <= st_resp[o_idx];
        p1_last <= o_lastbeat && st_last[o_idx];
      end

      // ---- segment table ----
      for (int unsigned i = 0; i < NSEG; i++) begin
        if (alloc && (t_idx == SIW'(i))) begin
          st_vld[i]    <= 1'b1;
          st_nodata[i] <= a_nodata;
          st_term[i]   <= 1'b0;
          st_resp[i]   <= a_resp;
          st_tlive[i]  <= 1'b0;
          st_last[i]   <= a_last;
          st_id[i]     <= ar_head.id;
          st_axi[i]    <= a_axi;
          st_dwa[i]    <= a_dwa;
          st_len[i]    <= a_len;
          st_fbe[i]    <= a_fbe;
          st_base[i]   <= rb_tail[RBW-1:0];
          st_rcv[i]    <= '0;
          st_out[i]    <= '0;
        end else begin
          if (free_seg && (f_idx == SIW'(i))) st_vld[i] <= 1'b0;
          if (rs_issued && (i_idx == SIW'(i))) st_tlive[i] <= 1'b1;
          if (c_wr && (c_seg == SIW'(i)))      st_rcv[i]   <= st_rcv[i] + 9'd1;
          if (fetch && (o_idx == SIW'(i)))     st_out[i]   <= st_out[i] + 9'd1;
          // termination: the first reason wins
          if (!st_term[i]) begin
            if (ld_edge && ld_hit[i]) begin
              st_term[i] <= 1'b1;
              st_resp[i] <= AXI_RESP_SLVERR;
            end else if (rs_reject && (i_idx == SIW'(i))) begin
              st_term[i] <= 1'b1;
              st_resp[i] <= AXI_RESP_SLVERR;
            end else if (c_term && (c_seg == SIW'(i))) begin
              st_term[i] <= 1'b1;
              st_resp[i] <= c_short ? AXI_RESP_SLVERR : c_term_resp;
            end else if (t_term && (t_seg == SIW'(i))) begin
              st_term[i] <= 1'b1;
              st_resp[i] <= AXI_RESP_SLVERR;
            end
          end
          if (ld_edge || (c_clr && (c_seg == SIW'(i))) || (t_hit && (t_seg == SIW'(i))))
            st_tlive[i] <= 1'b0;
        end
      end

      // ---- tag map ----
      for (int unsigned t = 0; t < 32; t++) begin
        if (ld_edge) begin
          tm_v[t] <= 1'b0;
        end else begin
          if (c_clr && (cpl_tag == 5'(t))) tm_v[t] <= 1'b0;
          if (t_hit && (cto_tag == 5'(t))) tm_v[t] <= 1'b0;
          if (rs_issued && (rs_tag == 5'(t))) begin
            tm_v[t]   <= 1'b1;
            tm_seg[t] <= i_idx;
          end
        end
      end
    end
  end

  // R output register (flop-driven S_AXI outputs)
  logic r_err_q;   // a non-OKAY beat was sent in the current burst
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      s_axi_rvalid <= 1'b0;
      s_axi_rid    <= '0;
      s_axi_rdata  <= '0;
      s_axi_rresp  <= AXI_RESP_OKAY;
      s_axi_rlast  <= 1'b0;
      r_err_q      <= 1'b0;
    end else begin
      if (!s_axi_rvalid || s_axi_rready) begin
        s_axi_rvalid <= !rq_empty;
        if (!rq_empty) {s_axi_rid, s_axi_rdata, s_axi_rresp, s_axi_rlast} <= rq_dout;
      end
      if (s_axi_rvalid && s_axi_rready)
        r_err_q <= !s_axi_rlast && (r_err_q || (s_axi_rresp != AXI_RESP_OKAY));
    end
  end

  // AR ready: room in the AR queue next cycle (flop)
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) s_axi_arready <= 1'b0;
    else        s_axi_arready <= (int'(ar_cnt) + int'(ar_fire) - int'(ar_pop)) < OB_AR_DEPTH;
  end

  // ===========================================================================
  // Events, error record, counters
  // ===========================================================================
  assign ev_unsup      = ar_fire && (ar_rej == OB_REJ_UNSUP);
  assign ev_atu_miss   = ar_fire && (ar_rej == OB_REJ_MISS);
  // a segment offered in the cycle of the link-down edge existed at the edge:
  // it is a link abort (ld_hit), not a "not ready" (RD-6)
  assign ev_not_ready  = rs_reject && !ld_edge;
  assign ev_ur         = c_sts_term && (cpl_status != CPL_ST_CA) && (cpl_status != CPL_ST_CRS);
  assign ev_ca         = c_sts_term && (cpl_status == CPL_ST_CA);
  assign ev_poison     = c_fire && cpl_sop && c_tv && !c_term_q && !c_bad_sts && !c_mismatch &&
                         cpl_poisoned;
  assign ev_cto        = cto_valid;
  assign ev_link_abort = ld_edge && (ld_hit != '0);
  assign ev_cpl_err    = (c_sts_term && (cpl_status == CPL_ST_CRS)) || c_bcla_term || c_short ||
                         c_ovf || c_unexp || c_late;

  // oldest segment hit by the link-down edge (error record)
  logic [SIW-1:0] ld_idx;
  always_comb begin
    logic [SIW-1:0] j;
    logic           found;
    ld_idx = f_idx;
    found  = 1'b0;
    for (int unsigned k = 0; k < NSEG; k++) begin
      j = f_idx + SIW'(k);
      if (ld_hit[j] && !found) begin
        ld_idx = j;
        found  = 1'b1;
      end
    end
  end

  // one record per cycle: link abort > not ready > completion > timeout > AR check
  always_comb begin
    err_valid = 1'b0;
    err_code  = '0;
    err_id    = '0;
    err_addr  = '0;
    if (ev_link_abort) begin
      err_valid = 1'b1;
      err_code  = OB_ERR_LINK_ABORT;
      err_id    = 16'(st_id[ld_idx]);
      err_addr  = st_axi[ld_idx];
    end else if (ev_not_ready) begin
      err_valid = 1'b1;
      err_code  = OB_ERR_NOT_READY;
      err_id    = 16'(st_id[i_idx]);
      err_addr  = st_axi[i_idx];
    end else if (c_term || ev_poison) begin
      err_valid = 1'b1;
      err_id    = 16'(st_id[c_seg]);
      err_addr  = st_axi[c_seg];
      if (ev_ur)          err_code = OB_ERR_UR;
      else if (ev_ca)     err_code = OB_ERR_CA;
      else if (ev_poison) err_code = OB_ERR_POISON;
      else                err_code = OB_ERR_CPL_ERR;
    end else if (t_term) begin
      err_valid = 1'b1;
      err_code  = OB_ERR_CTO;
      err_id    = 16'(st_id[t_seg]);
      err_addr  = st_axi[t_seg];
    end else if (ar_fire && (ar_rej != OB_REJ_NONE)) begin
      err_valid = 1'b1;
      err_code  = (ar_rej == OB_REJ_MISS) ? OB_ERR_ATU_MISS : OB_ERR_UNSUP;
      err_id    = 16'(s_axi_arid);
      err_addr  = s_axi_araddr;
    end
  end

  assign cnt_burst = s_axi_rvalid && s_axi_rready && s_axi_rlast;
  assign cnt_err   = cnt_burst && (r_err_q || (s_axi_rresp != AXI_RESP_OKAY));
  assign idle      = ar_empty && (tail == freep) && !p1_v && rq_empty && !s_axi_rvalid;

  // AxLOCK / AxCACHE / AxPROT / AxQOS are accepted and ignored (1.3); the TLP
  // boundary (cpl_eop) is not needed: every TLP starts with cpl_sop (9.2).
  logic unused_ok;
  assign unused_ok = &{1'b0, s_axi_arlock, s_axi_arcache, s_axi_arprot, s_axi_arqos, cpl_eop,
                       ar_full_unused, rq_full_unused, rb_tail[RBW], atu_pcie_addr[1:0],
                       rb_wsum[RBW+8:RBW], rb_rsum[RBW+8:RBW]};

endmodule : pcie_axi_ob_rd
