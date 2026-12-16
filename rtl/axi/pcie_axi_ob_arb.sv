// =============================================================================
// pcie_axi_ob_arb.sv
// Outbound request arbiter: drives req_* / wd_* of pcie_tl_top
// (docs/stage2_axi_bridge.md 5.4, 11.2; decision D-07 option (a))
//
//   A_IDLE   : write segment and read segment both waiting -> alternate (the
//              last one sent was a write -> the read goes first).
//              Before raising req_valid: link_up && cfg_bus_master_en, else the
//              entry is failed without touching the TL (req_ready is 0 for ever
//              in that state, waiting would hang the AXI side):
//                write : the segment's DWs are flushed from the W buffer
//                read  : rs_reject
//              A no-data write entry (len = 0) is finished at once.
//   A_HDR_W  : MWr header held until the handshake. If link_up or BME drops
//              while waiting, req_valid is withdrawn (safe: the requester latches
//              nothing before req_valid && req_ready) and the segment is flushed.
//   A_DATA_W : exactly req_len wd beats, wd_valid stays 1, the last one with
//              wd_last. Once the header was accepted the payload is always sent
//              completely, whatever happens to the link (TL wr_bal mechanism).
//   A_FLUSH_W: drop one DW of the W buffer per cycle.
//   A_HDR_R  : MRd header held until the handshake (or withdrawn on link/BME).
// =============================================================================
module pcie_axi_ob_arb (
  input  logic         clk,
  input  logic         rst_n,
  input  logic         link_up,
  input  logic         bus_master_en,

  // ---- write segments (pcie_axi_ob_wr) ----
  input  logic         ws_valid,
  input  logic [63:0]  ws_addr,
  input  logic [10:0]  ws_len,          // 0: no-data entry
  input  logic [3:0]   ws_fbe,
  input  logic [3:0]   ws_lbe,
  input  logic         ws_fail,
  input  logic [31:0]  wb_data,
  output logic         ws_done,
  output logic         ws_drop,
  output logic         wb_pop,

  // ---- read segments (pcie_axi_ob_rd) ----
  input  logic         rs_valid,
  input  logic [63:0]  rs_addr,
  input  logic [10:0]  rs_len,
  input  logic [3:0]   rs_fbe,
  input  logic [3:0]   rs_lbe,
  output logic         rs_issued,       // MRd header accepted, tag on rs_tag
  output logic [4:0]   rs_tag,
  output logic         rs_reject,       // not issued: link down or BME = 0

  // ---- pcie_tl_top requester ----
  output logic         req_valid,
  input  logic         req_ready,
  output logic         req_wr,
  output logic [63:0]  req_addr,
  output logic [10:0]  req_len,
  output logic [3:0]   req_first_be,
  output logic [3:0]   req_last_be,
  input  logic [4:0]   req_tag,
  output logic         wd_valid,
  input  logic         wd_ready,
  output logic [31:0]  wd_data,
  output logic         wd_last,

  output logic         idle
);

  typedef enum logic [2:0] { A_IDLE, A_HDR_W, A_DATA_W, A_FLUSH_W, A_HDR_R } astate_e;

  astate_e     state, state_n;
  logic [10:0] cnt, cnt_n;
  logic        last_wr, last_wr_n;
  logic        ok;                      // link_up && BME
  logic        wr_cand, rd_cand, pick_wr, pick_rd;

  assign ok      = link_up && bus_master_en;
  assign wr_cand = ws_valid && (ws_len != 11'd0);
  assign rd_cand = rs_valid;
  assign pick_rd = rd_cand && (!wr_cand || last_wr);
  assign pick_wr = wr_cand && !pick_rd;

  always_comb begin
    state_n   = state;
    cnt_n     = cnt;
    last_wr_n = last_wr;
    ws_done   = 1'b0;
    ws_drop   = 1'b0;
    wb_pop    = 1'b0;
    rs_issued = 1'b0;
    rs_reject = 1'b0;
    case (state)
      A_IDLE: begin
        if (ws_valid && (ws_len == 11'd0)) ws_done = 1'b1;   // end-of-burst marker only
        if (pick_wr) begin
          last_wr_n = 1'b1;
          cnt_n     = '0;
          state_n   = (ws_fail || !ok) ? A_FLUSH_W : A_HDR_W;
        end else if (pick_rd) begin
          last_wr_n = 1'b0;
          if (!ok) rs_reject = 1'b1;
          else     state_n   = A_HDR_R;
        end
      end
      A_HDR_W: begin
        if (!ok) begin
          state_n = A_FLUSH_W;
          cnt_n   = '0;
        end else if (req_ready) begin
          state_n = A_DATA_W;
          cnt_n   = '0;
        end
      end
      A_DATA_W: begin
        if (wd_ready) begin
          wb_pop = 1'b1;
          cnt_n  = cnt + 11'd1;
          if (cnt == ws_len - 11'd1) begin
            ws_done = 1'b1;
            state_n = A_IDLE;
          end
        end
      end
      A_FLUSH_W: begin
        wb_pop = 1'b1;
        cnt_n  = cnt + 11'd1;
        if (cnt == ws_len - 11'd1) begin
          ws_done = 1'b1;
          ws_drop = 1'b1;
          state_n = A_IDLE;
        end
      end
      A_HDR_R: begin
        if (!ok) begin
          rs_reject = 1'b1;
          state_n   = A_IDLE;
        end else if (req_ready) begin
          rs_issued = 1'b1;
          state_n   = A_IDLE;
        end
      end
      default: state_n = A_IDLE;
    endcase
  end

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state   <= A_IDLE;
      cnt     <= '0;
      last_wr <= 1'b0;
    end else begin
      state   <= state_n;
      cnt     <= cnt_n;
      last_wr <= last_wr_n;
    end
  end

  // ---------------------------------------------------------------------------
  // TL requester interface. The request fields come from the queue heads, which
  // do not change before the entry is finished, so they are stable while
  // req_valid is high. req_valid is withdrawn in the same cycle link_up / BME
  // drops (req_ready is 0 then as well).
  // ---------------------------------------------------------------------------
  always_comb begin
    req_valid    = 1'b0;
    req_wr       = 1'b1;
    req_addr     = ws_addr;
    req_len      = ws_len;
    req_first_be = ws_fbe;
    req_last_be  = ws_lbe;
    if (state == A_HDR_W) begin
      req_valid = ok;
    end else if (state == A_HDR_R) begin
      req_valid    = ok;
      req_wr       = 1'b0;
      req_addr     = rs_addr;
      req_len      = rs_len;
      req_first_be = rs_fbe;
      req_last_be  = rs_lbe;
    end
  end

  assign wd_valid = (state == A_DATA_W);
  assign wd_data  = wb_data;
  assign wd_last  = (state == A_DATA_W) && (cnt == ws_len - 11'd1);
  assign rs_tag   = req_tag;
  assign idle     = (state == A_IDLE);

endmodule : pcie_axi_ob_arb
