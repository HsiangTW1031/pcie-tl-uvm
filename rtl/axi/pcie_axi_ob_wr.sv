// =============================================================================
// pcie_axi_ob_wr.sv
// Outbound write path: S_AXI AW / W / B  ->  MWr segments
// (docs/stage2_axi_bridge.md section 5)
//
//   AW handshake : checks of 5.2 items 1-5 and the ATU lookup are done in the
//                  handshake cycle; the decoded burst waits in a depth-1 stage.
//   W            : one burst at a time, the end of the burst is the awlen beat
//                  counter (wlast is only checked). WSTRB is masked with the
//                  legal lanes and classified (ZERO/FULL/HEAD/TAIL/SPARSE); the
//                  segmenter of 5.3 closes segments on the class, on MPS and on
//                  the last beat. Only the written DWs enter the W buffer.
//   Segments     : closed segments wait in the segment queue (store-and-forward:
//                  a segment is offered to ob_arb only when all its DWs are in
//                  the W buffer). Every burst ends with exactly one entry that
//                  has eob = 1; a burst that closes nothing at its last beat
//                  (rejected burst, ZERO last beat) pushes a no-data entry
//                  (len = 0), so B keeps its position in the AW order.
//   B            : produced when ob_arb is done with the eob entry (sent, or
//                  dropped) -> early B of 5.5. BRESP:
//                    rejected at AW      -> SLVERR (unsupported) / DECERR (ATU miss)
//                    link_fell / BME=0   -> SLVERR (OB_WR_NOT_READY)
//                    otherwise           -> OKAY
//   link_fell    : kill_cnt = number of in-flight bursts (AW accepted, B not yet
//                  produced) when link_up was last seen low; the oldest kill_cnt
//                  bursts are failed. B is produced in AW order, so each B
//                  consumes one count.
//   All S_AXI outputs are flops.
// =============================================================================
module pcie_axi_ob_wr
  import pcie_axi_pkg::*;
#(
  parameter int S_AXI_ID_W    = 8,
  parameter int OB_WBUF_DW    = 128,
  parameter int OB_WSEG_DEPTH = 4
) (
  input  logic                  clk,
  input  logic                  rst_n,

  // ---- S_AXI write channels ----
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

  // ---- control / status ----
  input  logic                  ob_en,          // CTRL.OB_EN
  input  logic [2:0]            cfg_mps,        // effective MPS (sampled at AW)
  input  logic                  link_up,

  // ---- ATU lookup (combinational, instance in the top) ----
  output logic [31:0]           atu_addr,
  input  logic                  atu_hit,
  input  logic [63:0]           atu_pcie_addr,

  // ---- segment queue head -> ob_arb ----
  output logic                  ws_valid,
  output logic [63:0]           ws_addr,
  output logic [10:0]           ws_len,         // 0: no-data entry
  output logic [3:0]            ws_fbe,
  output logic [3:0]            ws_lbe,
  output logic                  ws_fail,        // burst already failed: drop the segment
  output logic [31:0]           wb_data,        // W buffer head
  input  logic                  ws_done,        // entry finished (sent or dropped)
  input  logic                  ws_drop,        // with ws_done: segment dropped (link / BME)
  input  logic                  wb_pop,         // one DW of the W buffer consumed

  // ---- events / error record / counters ----
  output logic                  ev_unsup,
  output logic                  ev_atu_miss,
  output logic                  ev_not_ready,
  output logic                  ev_axi_proto,
  output logic                  err_valid,
  output logic [3:0]            err_code,
  output logic [15:0]           err_id,
  output logic [31:0]           err_addr,
  output logic                  cnt_burst,      // B handshake
  output logic                  cnt_err,        // B handshake with BRESP != OKAY
  output logic                  idle
);

  localparam int CTX_DEPTH = 2 * OB_WSEG_DEPTH;
  localparam int SEG_W     = $bits(ob_wseg_t);
  localparam int CTX_W     = S_AXI_ID_W + 32 + 2;
  localparam int B_W       = S_AXI_ID_W + 2;
  localparam int IFW       = $clog2(CTX_DEPTH + 2) + 1;
  localparam int WBW       = $clog2(OB_WBUF_DW);
  localparam int SGW       = $clog2(OB_WSEG_DEPTH);

  typedef enum logic [1:0] { W_IDLE, W_DATA, W_DROP } wstate_e;

  // ---------------------------------------------------------------------------
  // AW decode (5.2 items 1-5) in the handshake cycle
  // ---------------------------------------------------------------------------
  logic       aw_fire, aw_cross;
  logic [1:0] aw_rej;

  assign aw_fire  = s_axi_awvalid && s_axi_awready;
  assign atu_addr = s_axi_awaddr;
  // size = 2: cross = (addr[11:2] + len) > 1023 (11-bit add); single-beat narrow cannot cross
  assign aw_cross = ({1'b0, s_axi_awaddr[11:2]} + {3'b000, s_axi_awlen}) > 11'd1023;

  always_comb begin
    if (!ob_en)                                              aw_rej = OB_REJ_UNSUP;
    else if (s_axi_awburst != AXI_BURST_INCR)                aw_rej = OB_REJ_UNSUP;
    else if ((s_axi_awsize > 3'd2) ||
             ((s_axi_awsize < 3'd2) && (s_axi_awlen != 8'd0))) aw_rej = OB_REJ_UNSUP;
    else if ((s_axi_awsize == 3'd2) && aw_cross)             aw_rej = OB_REJ_UNSUP;
    else if (!atu_hit)                                       aw_rej = OB_REJ_MISS;
    else                                                     aw_rej = OB_REJ_NONE;
  end

  // ---------------------------------------------------------------------------
  // AW stage (depth 1) and current burst
  // ---------------------------------------------------------------------------
  logic                  stg_vld;
  logic [S_AXI_ID_W-1:0] stg_id;
  logic [31:0]           stg_addr;
  logic [7:0]            stg_len;
  logic [2:0]            stg_size;
  logic [1:0]            stg_rej;
  logic [63:0]           stg_pcie;
  logic [10:0]           stg_mps_dw;

  wstate_e               wstate;
  logic [1:0]            cb_lo;          // awaddr[1:0]
  logic [7:0]            cb_len;
  logic [2:0]            cb_size;
  logic [63:0]           cb_pcie;
  logic [10:0]           cb_mps_dw;
  logic [7:0]            beat;

  // open segment (os_close: closed, waiting for a free slot in the segment queue)
  logic                  os_vld, os_close, os_eob;
  logic [61:0]           os_addr;
  logic [10:0]           os_n;
  logic [3:0]            os_fbe, os_lbe;

  // ---------------------------------------------------------------------------
  // Queues
  // ---------------------------------------------------------------------------
  logic                  sp_push, seg_full, seg_empty;
  ob_wseg_t              sp_d, seg_head;
  logic [SEG_W-1:0]      seg_dout;
  logic [SGW:0]          seg_cnt;

  logic                  wb_push, wb_full_unused, wb_empty;
  logic [WBW:0]          wb_cnt;

  logic                  ctx_push, ctx_full, ctx_empty;
  logic [CTX_W-1:0]      ctx_din, ctx_dout;
  logic [S_AXI_ID_W-1:0] ctx_id;
  logic [31:0]           ctx_addr;
  logic [1:0]            ctx_rej;

  logic                  b_push, b_full, b_empty, b_pop;
  logic [1:0]            b_cnt_unused;
  logic [$clog2(CTX_DEPTH):0] ctx_cnt_unused;
  logic [B_W-1:0]        b_din, b_dout;

  pcie_tl_fifo #(.WIDTH(SEG_W), .DEPTH(OB_WSEG_DEPTH)) u_seg_q (
    .clk(clk), .rst_n(rst_n), .clr(1'b0),
    .wr_en(sp_push), .din(sp_d), .full(seg_full),
    .rd_en(ws_done), .dout(seg_dout), .empty(seg_empty), .count(seg_cnt)
  );
  assign seg_head = ob_wseg_t'(seg_dout);

  pcie_tl_fifo #(.WIDTH(32), .DEPTH(OB_WBUF_DW)) u_wbuf (
    .clk(clk), .rst_n(rst_n), .clr(1'b0),
    .wr_en(wb_push), .din(s_axi_wdata), .full(wb_full_unused),
    .rd_en(wb_pop), .dout(wb_data), .empty(wb_empty), .count(wb_cnt)
  );

  pcie_tl_fifo #(.WIDTH(CTX_W), .DEPTH(CTX_DEPTH)) u_ctx_q (
    .clk(clk), .rst_n(rst_n), .clr(1'b0),
    .wr_en(ctx_push), .din(ctx_din), .full(ctx_full),
    .rd_en(b_push), .dout(ctx_dout), .empty(ctx_empty), .count(ctx_cnt_unused)
  );
  assign {ctx_id, ctx_addr, ctx_rej} = ctx_dout;

  pcie_tl_fifo #(.WIDTH(B_W), .DEPTH(2)) u_b_q (
    .clk(clk), .rst_n(rst_n), .clr(1'b0),
    .wr_en(b_push), .din(b_din), .full(b_full),
    .rd_en(b_pop), .dout(b_dout), .empty(b_empty), .count(b_cnt_unused)
  );

  // ---------------------------------------------------------------------------
  // W beat classification
  // ---------------------------------------------------------------------------
  logic        w_fire, w_last;
  logic [3:0]  w_mask, w_mstrb;
  strb_class_e w_cls;
  logic [61:0] w_dwa;

  assign w_fire  = s_axi_wvalid && s_axi_wready;
  assign w_last  = (beat == cb_len);
  assign w_mask  = (beat == 8'd0) ? lane_mask(cb_lo, cb_size) : 4'hF;
  assign w_mstrb = s_axi_wstrb & w_mask;
  assign w_cls   = strb_class(w_mstrb);
  // no carry out of [11:2]: the burst does not cross 4KB (checked at AW)
  assign w_dwa   = {cb_pcie[63:12], cb_pcie[11:2] + {2'b00, beat}};

  function automatic ob_wseg_t mkseg(input logic [61:0] a, input logic [10:0] n,
                                     input logic [3:0] fbe, input logic [3:0] lbe,
                                     input logic eob);
    ob_wseg_t s;
    s.dw_addr = a;
    s.len     = n;
    s.fbe     = fbe;
    s.lbe     = (n == 11'd1) ? 4'h0 : lbe;
    s.eob     = eob;
    return s;
  endfunction

  function automatic ob_wseg_t mknull();
    ob_wseg_t s;
    s     = '0;
    s.eob = 1'b1;
    return s;
  endfunction

  // ---------------------------------------------------------------------------
  // Segmenter (5.3)
  // ---------------------------------------------------------------------------
  logic        os_vld_n, os_close_n, os_eob_n;
  logic [61:0] os_addr_n;
  logic [10:0] os_n_n;
  logic [3:0]  os_fbe_n, os_lbe_n;
  logic        proto_lane, proto_last;

  always_comb begin
    logic closed_old, close_new;
    os_vld_n   = os_vld;
    os_close_n = os_close;
    os_eob_n   = os_eob;
    os_addr_n  = os_addr;
    os_n_n     = os_n;
    os_fbe_n   = os_fbe;
    os_lbe_n   = os_lbe;
    sp_push    = 1'b0;
    sp_d       = '0;
    wb_push    = 1'b0;
    closed_old = 1'b0;
    close_new  = 1'b0;

    // A segment closed by an earlier beat that could not be pushed together with
    // another one. s_axi_wready is 0 in this cycle (see wready_n).
    if (os_close && !seg_full) begin
      sp_push    = 1'b1;
      sp_d       = mkseg(os_addr, os_n, os_fbe, os_lbe, os_eob);
      os_vld_n   = 1'b0;
      os_close_n = 1'b0;
      os_eob_n   = 1'b0;
    end

    if (w_fire && (wstate == W_DATA)) begin
      // 1. ZERO / HEAD / SPARSE close the open segment (its last DW was FULL)
      if (os_vld && ((w_cls == SC_ZERO) || (w_cls == SC_HEAD) || (w_cls == SC_SPARSE))) begin
        sp_push    = 1'b1;
        sp_d       = mkseg(os_addr, os_n, os_fbe, os_lbe, w_last && (w_cls == SC_ZERO));
        os_vld_n   = 1'b0;
        closed_old = 1'b1;
      end
      // 2. this beat's DW
      case (w_cls)
        SC_FULL: begin
          if (os_vld_n) begin
            os_n_n   = os_n + 11'd1;
            os_lbe_n = 4'hF;
          end else begin
            os_vld_n  = 1'b1;
            os_addr_n = w_dwa;
            os_n_n    = 11'd1;
            os_fbe_n  = 4'hF;
            os_lbe_n  = 4'hF;
          end
        end
        SC_HEAD: begin
          os_vld_n  = 1'b1;
          os_addr_n = w_dwa;
          os_n_n    = 11'd1;
          os_fbe_n  = w_mstrb;
          os_lbe_n  = 4'hF;
        end
        SC_TAIL: begin
          if (os_vld_n) begin
            os_n_n   = os_n + 11'd1;
            os_lbe_n = w_mstrb;
          end else begin
            os_vld_n  = 1'b1;
            os_addr_n = w_dwa;
            os_n_n    = 11'd1;
            os_fbe_n  = w_mstrb;
            os_lbe_n  = w_mstrb;
          end
          close_new = 1'b1;
        end
        SC_SPARSE: begin
          os_vld_n  = 1'b1;
          os_addr_n = w_dwa;
          os_n_n    = 11'd1;
          os_fbe_n  = w_mstrb;
          os_lbe_n  = w_mstrb;
          close_new = 1'b1;
        end
        default: ;   // SC_ZERO: no data
      endcase
      // 3. MPS, 4. last beat
      if (os_vld_n && (os_n_n == cb_mps_dw)) close_new = 1'b1;
      if (os_vld_n && w_last)                close_new = 1'b1;

      if (close_new) begin
        if (!closed_old) begin
          sp_push  = 1'b1;
          sp_d     = mkseg(os_addr_n, os_n_n, os_fbe_n, os_lbe_n, w_last);
          os_vld_n = 1'b0;
        end else begin
          os_close_n = 1'b1;          // second closure of this beat: next cycle
          os_eob_n   = w_last;
        end
      end
      // last beat closes nothing (ZERO, no open segment): end-of-burst entry
      if (w_last && !closed_old && !close_new) begin
        sp_push = 1'b1;
        sp_d    = mknull();
      end
      wb_push = (w_cls != SC_ZERO);
    end

    if (w_fire && (wstate == W_DROP) && w_last) begin
      sp_push = 1'b1;
      sp_d    = mknull();
    end
  end

  assign proto_lane = w_fire && (wstate == W_DATA) && ((s_axi_wstrb & ~w_mask) != 4'h0);
  assign proto_last = w_fire && (wstate != W_IDLE) && (s_axi_wlast != w_last);

  // ---------------------------------------------------------------------------
  // Burst sequencing
  // ---------------------------------------------------------------------------
  logic    load_burst, stg_vld_n, wready_n;
  wstate_e wstate_n;
  int      seg_cnt_n, wb_cnt_n;

  assign load_burst = stg_vld && !ctx_full && !os_close_n &&
                      ((wstate == W_IDLE) || (w_fire && w_last));
  assign stg_vld_n  = (stg_vld && !load_burst) || aw_fire;

  always_comb begin
    wstate_n = wstate;
    if (w_fire && w_last) wstate_n = W_IDLE;
    if (load_burst)       wstate_n = (stg_rej == OB_REJ_NONE) ? W_DATA : W_DROP;
  end

  assign seg_cnt_n = int'(seg_cnt) + int'(sp_push) - int'(ws_done);
  assign wb_cnt_n  = int'(wb_cnt)  + int'(wb_push) - int'(wb_pop);
  // Next-cycle WREADY: every accepted beat may push one segment entry and one DW
  assign wready_n  = (wstate_n != W_IDLE) && !os_close_n &&
                     (seg_cnt_n < OB_WSEG_DEPTH) && (wb_cnt_n < OB_WBUF_DW);

  assign ctx_push = load_burst;
  assign ctx_din  = {stg_id, stg_addr, stg_rej};

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      s_axi_awready <= 1'b0;
      s_axi_wready  <= 1'b0;
      stg_vld       <= 1'b0;
      stg_id        <= '0;
      stg_addr      <= '0;
      stg_len       <= '0;
      stg_size      <= '0;
      stg_rej       <= OB_REJ_NONE;
      stg_pcie      <= '0;
      stg_mps_dw    <= 11'd32;
      wstate        <= W_IDLE;
      cb_lo         <= '0;
      cb_len        <= '0;
      cb_size       <= '0;
      cb_pcie       <= '0;
      cb_mps_dw     <= 11'd32;
      beat          <= '0;
      os_vld        <= 1'b0;
      os_close      <= 1'b0;
      os_eob        <= 1'b0;
      os_addr       <= '0;
      os_n          <= '0;
      os_fbe        <= '0;
      os_lbe        <= '0;
    end else begin
      s_axi_awready <= !stg_vld_n;
      s_axi_wready  <= wready_n;
      stg_vld       <= stg_vld_n;
      if (aw_fire) begin
        stg_id     <= s_axi_awid;
        stg_addr   <= s_axi_awaddr;
        stg_len    <= s_axi_awlen;
        stg_size   <= s_axi_awsize;
        stg_rej    <= aw_rej;
        stg_pcie   <= atu_pcie_addr;
        stg_mps_dw <= size_enc_to_dw(cfg_mps);
      end
      wstate <= wstate_n;
      if (load_burst) begin
        cb_lo     <= stg_addr[1:0];
        cb_len    <= stg_len;
        cb_size   <= stg_size;
        cb_pcie   <= stg_pcie;
        cb_mps_dw <= stg_mps_dw;
        beat      <= '0;
      end else if (w_fire) begin
        beat      <= beat + 8'd1;
      end
      os_vld   <= os_vld_n;
      os_close <= os_close_n;
      os_eob   <= os_eob_n;
      os_addr  <= os_addr_n;
      os_n     <= os_n_n;
      os_fbe   <= os_fbe_n;
      os_lbe   <= os_lbe_n;
    end
  end

  // ---------------------------------------------------------------------------
  // Burst failure (link_fell, BME) and B
  // ---------------------------------------------------------------------------
  logic [IFW-1:0] inflight, inflight_n, kill_cnt;
  logic           hd_fail, failed;
  logic [1:0]     b_resp;

  assign b_push     = ws_done && seg_head.eob;
  assign inflight_n = inflight + IFW'(aw_fire) - IFW'(b_push);
  assign failed     = (kill_cnt != '0) || !link_up || hd_fail;
  assign ws_fail    = (kill_cnt != '0) || hd_fail;

  always_comb begin
    if (ctx_rej == OB_REJ_UNSUP)     b_resp = AXI_RESP_SLVERR;
    else if (ctx_rej == OB_REJ_MISS) b_resp = AXI_RESP_DECERR;
    else if (failed || ws_drop)      b_resp = AXI_RESP_SLVERR;
    else                             b_resp = AXI_RESP_OKAY;
  end
  assign b_din = {ctx_id, b_resp};

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      inflight <= '0;
      kill_cnt <= '0;
      hd_fail  <= 1'b0;
    end else begin
      inflight <= inflight_n;
      if (!link_up)                        kill_cnt <= inflight_n;
      else if (b_push && kill_cnt != '0)   kill_cnt <= kill_cnt - 1'b1;
      if (b_push)                          hd_fail  <= 1'b0;
      else if (ws_done && ws_drop)         hd_fail  <= 1'b1;
    end
  end

  // B output register (flop-driven S_AXI outputs)
  assign b_pop = !b_empty && (!s_axi_bvalid || s_axi_bready);
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      s_axi_bvalid <= 1'b0;
      s_axi_bid    <= '0;
      s_axi_bresp  <= AXI_RESP_OKAY;
    end else if (!s_axi_bvalid || s_axi_bready) begin
      s_axi_bvalid <= !b_empty;
      if (!b_empty) {s_axi_bid, s_axi_bresp} <= b_dout;
    end
  end

  // ---------------------------------------------------------------------------
  // Segment queue head -> ob_arb (an eob entry waits for room in the B queue)
  // ---------------------------------------------------------------------------
  assign ws_valid = !seg_empty && !(seg_head.eob && b_full);
  assign ws_addr  = {seg_head.dw_addr, 2'b00};
  assign ws_len   = seg_head.len;
  assign ws_fbe   = seg_head.fbe;
  assign ws_lbe   = seg_head.lbe;

  // ---------------------------------------------------------------------------
  // Events, error record, counters
  // ---------------------------------------------------------------------------
  assign ev_unsup     = aw_fire && (aw_rej == OB_REJ_UNSUP);
  assign ev_atu_miss  = aw_fire && (aw_rej == OB_REJ_MISS);
  assign ev_not_ready = b_push && (ctx_rej == OB_REJ_NONE) && (failed || ws_drop);
  assign ev_axi_proto = proto_lane || proto_last;

  // B of an older burst first when both happen in the same cycle
  always_comb begin
    err_valid = 1'b0;
    err_code  = '0;
    err_id    = '0;
    err_addr  = '0;
    if (ev_not_ready) begin
      err_valid = 1'b1;
      err_code  = OB_ERR_NOT_READY;
      err_id    = 16'(ctx_id);
      err_addr  = ctx_addr;
    end else if (aw_fire && (aw_rej != OB_REJ_NONE)) begin
      err_valid = 1'b1;
      err_code  = (aw_rej == OB_REJ_MISS) ? OB_ERR_ATU_MISS : OB_ERR_UNSUP;
      err_id    = 16'(s_axi_awid);
      err_addr  = s_axi_awaddr;
    end
  end

  assign cnt_burst = s_axi_bvalid && s_axi_bready;
  assign cnt_err   = s_axi_bvalid && s_axi_bready && (s_axi_bresp != AXI_RESP_OKAY);
  assign idle      = (inflight == '0) && b_empty && !s_axi_bvalid;

  // AxLOCK / AxCACHE / AxPROT / AxQOS are accepted and ignored (1.3)
  logic unused_ok;
  assign unused_ok = &{1'b0, s_axi_awlock, s_axi_awcache, s_axi_awprot, s_axi_awqos,
                       wb_full_unused, wb_empty, ctx_empty,
                       ctx_cnt_unused, b_cnt_unused, cb_pcie[1:0]};

endmodule : pcie_axi_ob_wr
