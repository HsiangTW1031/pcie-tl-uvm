// =============================================================================
// pcie_tl_completer.sv
// Services non-posted requests received from the link:
//   * CfgRd0 / CfgWr0  -> Configuration Space, CplD / Cpl
//   * MRd (BAR0 hit)   -> target read port, CplD (split on MPS boundaries)
//   * anything else    -> Cpl with Unsupported Request status
// =============================================================================
module pcie_tl_completer
  import pcie_tl_pkg::*;
#(
  parameter int CPL_BUF_DEPTH = 64          // >= Max_Payload_Size in DW
) (
  input  logic         clk,
  input  logic         rst_n,
  input  logic         link_up,

  // ---- NP request queue (from RX) ----
  input  logic         np_valid,
  output logic         np_ready,
  input  np_req_t      np_req,
  output logic         np_rel_valid,
  output logic [7:0]   np_rel_npd,

  // ---- Configuration space access ----
  output logic [9:0]   cfg_rd_reg,
  input  logic [31:0]  cfg_rd_data,
  output logic         cfg_wr_en,
  output logic [9:0]   cfg_wr_reg,
  output logic [31:0]  cfg_wr_data,
  output logic [3:0]   cfg_wr_be,
  output logic         cfg_capture_en,
  output logic [7:0]   cfg_capture_bus,
  output logic [4:0]   cfg_capture_dev,
  input  logic [15:0]  completer_id,
  input  logic [2:0]   mps,
  input  logic [31:0]  bar0_mask,

  // ---- Target read port ----
  output logic         tgt_rd_valid,
  input  logic         tgt_rd_ready,
  output logic [31:0]  tgt_rd_addr,
  input  logic         tgt_rdata_valid,
  input  logic [31:0]  tgt_rdata,

  // ---- Completion to TX ----
  output logic         cpl_valid,
  output cpl_desc_t    cpl_desc,
  input  logic         cpl_done,          // TX finished sending this completion
  input  logic         cpl_data_pop,
  output logic [31:0]  cpl_data
);

  typedef enum logic [2:0] { C_IDLE, C_CHUNK, C_FETCH, C_SEND } state_e;
  state_e state;

  np_req_t     req_q;
  logic [31:0] cur_addr;      // offset in BAR0
  logic [10:0] remain;        // DW remaining
  logic [12:0] bc_rem;        // byte count remaining
  logic        first_chunk;
  logic [10:0] chunk;
  logic [10:0] issue_cnt, rcv_cnt;
  cpl_desc_t   desc_q;

  // ---------------------------------------------------------------------------
  // Completion data buffer
  // ---------------------------------------------------------------------------
  logic        buf_wr, buf_empty;
  logic [31:0] buf_din;

  pcie_tl_fifo #(.WIDTH(32), .DEPTH(CPL_BUF_DEPTH)) u_cpl_buf (
    .clk   (clk),
    .rst_n (rst_n),
    .clr   (!link_up),
    .wr_en (buf_wr),
    .din   (buf_din),
    .full  (),
    .rd_en (cpl_data_pop),
    .dout  (cpl_data),
    .empty (buf_empty),
    .count ()
  );

  // ---------------------------------------------------------------------------
  // Combinational helpers
  // ---------------------------------------------------------------------------
  logic [10:0] mps_dw;
  logic [10:0] off_dw;       // DW offset inside the current MPS-aligned block
  logic [10:0] to_bound;
  assign mps_dw   = mps_to_dw(mps);
  assign off_dw   = cur_addr[12:2] & (mps_dw - 11'd1);
  assign to_bound = mps_dw - off_dw;

  assign np_ready     = (state == C_IDLE) && link_up;
  assign np_rel_valid = np_valid && np_ready;
  assign np_rel_npd   = np_req.npd_credits;

  // Configuration access happens in the cycle the request is popped
  assign cfg_rd_reg      = np_req.cfg_reg;
  assign cfg_wr_en       = np_rel_valid && (np_req.kind == K_CFGWR0) && !np_req.ur;
  assign cfg_wr_reg      = np_req.cfg_reg;
  assign cfg_wr_data     = np_req.wdata;
  assign cfg_wr_be       = np_req.first_be;
  assign cfg_capture_en  = cfg_wr_en;
  assign cfg_capture_bus = np_req.cfg_bdf[15:8];
  assign cfg_capture_dev = np_req.cfg_bdf[7:3];

  // Target reads
  // The tgt_rdata return path carries no tag. Reads issued for an MRd that a
  // link down aborted can still return after the link is back; they must not
  // be taken as data of the next MRd. rd_out counts issued-but-not-returned
  // reads and is NOT cleared by link down; on link down every outstanding read
  // becomes stale and its return is dropped.
  logic [11:0] rd_out, rd_out_nxt, rd_stale;
  logic        rd_issue, rd_drop, rd_ret_ok;
  assign tgt_rd_valid = (state == C_FETCH) && (issue_cnt < chunk) && link_up;
  assign rd_issue     = tgt_rd_valid && tgt_rd_ready;
  assign rd_drop      = tgt_rdata_valid && (rd_stale != '0);
  assign rd_ret_ok    = tgt_rdata_valid && (rd_stale == '0);
  assign rd_out_nxt   = rd_out + (rd_issue ? 12'd1 : 12'd0) - (tgt_rdata_valid ? 12'd1 : 12'd0);

  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      rd_out   <= '0;
      rd_stale <= '0;
    end else begin
      rd_out <= rd_out_nxt;
      if (!link_up)     rd_stale <= rd_out_nxt;
      else if (rd_drop) rd_stale <= rd_stale - 12'd1;
    end
  end
  assign tgt_rd_addr  = (cur_addr + {19'd0, issue_cnt, 2'b00}) & bar0_mask;

  // Buffer write: config read data or target read data
  always_comb begin
    buf_wr  = 1'b0;
    buf_din = tgt_rdata;
    if (np_rel_valid && np_req.kind == K_CFGRD0 && !np_req.ur) begin
      buf_wr  = 1'b1;
      buf_din = cfg_rd_data;
    end else if (state == C_FETCH && rd_ret_ok) begin
      buf_wr  = 1'b1;
    end
  end

  assign cpl_valid = (state == C_SEND);
  assign cpl_desc  = desc_q;

  // ---------------------------------------------------------------------------
  // FSM
  // ---------------------------------------------------------------------------
  always_ff @(posedge clk or negedge rst_n) begin
    if (!rst_n) begin
      state       <= C_IDLE;
      req_q       <= '0;
      cur_addr    <= '0;
      remain      <= '0;
      bc_rem      <= '0;
      first_chunk <= 1'b0;
      chunk       <= '0;
      issue_cnt   <= '0;
      rcv_cnt     <= '0;
      desc_q      <= '0;
    end else if (!link_up) begin
      state <= C_IDLE;
    end else begin
      case (state)
        // -------------------------------------------------------------
        C_IDLE: if (np_valid) begin
          req_q <= np_req;
          // defaults common to every completion
          desc_q.cpl_id     <= completer_id;
          desc_q.req_id     <= np_req.req_id;
          desc_q.tag        <= np_req.tag;
          desc_q.tc         <= np_req.tc;
          desc_q.attr       <= np_req.attr;
          desc_q.status     <= CPL_SC;
          desc_q.byte_count <= 12'd4;
          desc_q.lower_addr <= 7'd0;
          desc_q.len        <= 11'd0;
          desc_q.has_data   <= 1'b0;

          if (np_req.ur) begin
            logic [12:0] bc;
            bc = calc_byte_count(np_req.len, np_req.first_be, np_req.last_be);
            desc_q.status <= CPL_UR;
            if (np_req.kind == K_MRD) begin
              desc_q.byte_count <= bc[11:0];
              desc_q.lower_addr <= {np_req.addr[6:2], first_be_offset(np_req.first_be)};
            end
            state <= C_SEND;
          end else begin
            case (np_req.kind)
              K_CFGRD0: begin
                desc_q.len      <= 11'd1;
                desc_q.has_data <= 1'b1;
                state           <= C_SEND;
              end
              K_CFGWR0: begin
                state <= C_SEND;                  // Cpl, no data
              end
              K_MRD: begin
                cur_addr    <= np_req.addr;
                remain      <= np_req.len;
                bc_rem      <= calc_byte_count(np_req.len, np_req.first_be, np_req.last_be);
                first_chunk <= 1'b1;
                state       <= C_CHUNK;
              end
              default: begin                      // should not happen (ur set)
                desc_q.status <= CPL_UR;
                state         <= C_SEND;
              end
            endcase
          end
        end

        // -------------------------------------------------------------
        C_CHUNK: begin
          chunk     <= (remain < to_bound) ? remain : to_bound;
          issue_cnt <= '0;
          rcv_cnt   <= '0;
          state     <= C_FETCH;
        end

        // -------------------------------------------------------------
        C_FETCH: begin
          logic [10:0] rcv_nxt;
          rcv_nxt = rcv_cnt + (rd_ret_ok ? 11'd1 : 11'd0);
          if (tgt_rd_valid && tgt_rd_ready) issue_cnt <= issue_cnt + 11'd1;
          rcv_cnt <= rcv_nxt;
          if (rcv_nxt == chunk) begin
            desc_q.status     <= CPL_SC;
            desc_q.len        <= chunk;
            desc_q.has_data   <= 1'b1;
            desc_q.byte_count <= bc_rem[11:0];   // 4096 encodes as 0
            desc_q.lower_addr <= first_chunk ?
                                 {cur_addr[6:2], first_be_offset(req_q.first_be)} :
                                 {cur_addr[6:2], 2'b00};
            state <= C_SEND;
          end
        end

        // -------------------------------------------------------------
        C_SEND: if (cpl_done) begin
          if (req_q.kind == K_MRD && !req_q.ur && remain != chunk) begin
            cur_addr    <= cur_addr + {19'd0, chunk, 2'b00};
            remain      <= remain - chunk;
            bc_rem      <= bc_rem - 13'({chunk, 2'b00}) +
                           (first_chunk ? 13'(first_be_offset(req_q.first_be)) : 13'd0);
            first_chunk <= 1'b0;
            state       <= C_CHUNK;
          end else begin
            state <= C_IDLE;
          end
        end

        default: state <= C_IDLE;
      endcase
    end
  end

endmodule : pcie_tl_completer
