// =============================================================================
// tb_axi_smoke.sv
// Directed smoke test of pcie_tl_axi_top (no UVM). Runs on Verilator
// (--binary --timing) / VCS.
//
//   * Root-Complex model on the link side: Cfg requests (enumeration, MPS),
//     host memory that services the DUT's MWr / MRd, credit return.
//   * APB master tasks, AXI4 master tasks (S_AXI), a small reactive AXI4 slave
//     memory on M_AXI (used once pcie_axi_ib is implemented).
//   * Outbound write checks: a reference model of the segmentation rules of
//     docs/stage2_axi_bridge.md 5.3 predicts every MWr (address, Length,
//     First/Last BE, payload); BRESP / BID; host memory contents; INT_STATUS,
//     OB_ERR_*, counters, irq.
//
//   * Outbound read checks: R beats (RID, RLAST, per-beat RRESP, data) against
//     the host memory; a manual host mode (host_manual) hands the DUT's MRd to
//     the test thread, which builds the completions itself (RCB split, out of
//     order across tags, UR, lost completion).
//   * Inbound checks: RC MWr / MRd to BAR0 -> single-beat M_AXI transactions on
//     a reactive slave memory with slow AWREADY / delayed B (rule IB-1: the
//     read's AR follows the earlier writes' B), BE handling, M_AXI errors,
//     IB_EN = 0.
//   * The bind checkers of tb/axi/sva (12.5) are bound below (Verilator
//     --assert / VCS -assert svaext).
// =============================================================================
`timescale 1ns/1ps
module tb_axi_smoke
  import pcie_tl_pkg::*;
  import pcie_axi_pkg::*;
#(
  // bridge parameters (override with -G to run the test on other configurations)
  parameter int OB_RBUF_DW  = 512,
  parameter int OB_RSEG_MAX = 8,
  parameter int OB_AR_DEPTH = 2,
  parameter int IB_RD_MAX   = 8,
  parameter int IB_WR_MAX   = 1
);

  localparam int ID_W = 8;

  // ---------------------------------------------------------------------------
  // Clock / reset
  // ---------------------------------------------------------------------------
  logic clk = 1'b0;
  logic rst_n = 1'b0;
  logic link_up = 1'b0;
  always #2 clk = ~clk;

  // ---------------------------------------------------------------------------
  // DUT signals
  // ---------------------------------------------------------------------------
  logic        tx_valid, tx_ready, tx_sop, tx_eop;
  logic [31:0] tx_data;
  logic        rx_valid, rx_ready, rx_sop, rx_eop;
  logic [31:0] rx_data;
  logic [7:0]  fc_ph_limit, fc_nph_limit, fc_cplh_limit;
  logic [11:0] fc_pd_limit, fc_npd_limit, fc_cpld_limit;
  logic [5:0]  fc_inf;
  logic [7:0]  fc_ph_cons, fc_nph_cons, fc_cplh_cons, fc_ph_alloc, fc_nph_alloc;
  logic [11:0] fc_pd_cons, fc_npd_cons, fc_cpld_cons, fc_pd_alloc, fc_npd_alloc;

  logic        cfg_mem_en, cfg_bus_master_en;
  logic [15:0] cfg_completer_id;
  logic [2:0]  cfg_mps;
  logic        err_malformed, err_ur, err_unexp_cpl, err_poisoned, err_cpl_timeout;
  logic        irq;

  logic [ID_W-1:0] s_axi_awid, s_axi_bid, s_axi_arid, s_axi_rid;
  logic [31:0] s_axi_awaddr, s_axi_wdata, s_axi_araddr, s_axi_rdata;
  logic [7:0]  s_axi_awlen, s_axi_arlen;
  logic [2:0]  s_axi_awsize, s_axi_awprot, s_axi_arsize, s_axi_arprot;
  logic [1:0]  s_axi_awburst, s_axi_bresp, s_axi_arburst, s_axi_rresp;
  logic        s_axi_awlock, s_axi_arlock;
  logic [3:0]  s_axi_awcache, s_axi_awqos, s_axi_wstrb, s_axi_arcache, s_axi_arqos;
  logic        s_axi_awvalid, s_axi_awready, s_axi_wlast, s_axi_wvalid, s_axi_wready;
  logic        s_axi_bvalid, s_axi_bready, s_axi_arvalid, s_axi_arready;
  logic        s_axi_rlast, s_axi_rvalid, s_axi_rready;

  logic [0:0]  m_axi_awid, m_axi_bid, m_axi_arid, m_axi_rid;
  logic [31:0] m_axi_awaddr, m_axi_wdata, m_axi_araddr, m_axi_rdata;
  logic [7:0]  m_axi_awlen, m_axi_arlen;
  logic [2:0]  m_axi_awsize, m_axi_awprot, m_axi_arsize, m_axi_arprot;
  logic [1:0]  m_axi_awburst, m_axi_bresp, m_axi_arburst, m_axi_rresp;
  logic        m_axi_awlock, m_axi_arlock;
  logic [3:0]  m_axi_awcache, m_axi_awqos, m_axi_wstrb, m_axi_arcache, m_axi_arqos;
  logic        m_axi_awvalid, m_axi_awready, m_axi_wlast, m_axi_wvalid, m_axi_wready;
  logic        m_axi_bvalid, m_axi_bready, m_axi_arvalid, m_axi_arready;
  logic        m_axi_rlast, m_axi_rvalid, m_axi_rready;

  logic [11:0] paddr;
  logic [2:0]  pprot;
  logic        psel, penable, pwrite, pready, pslverr;
  logic [31:0] pwdata, prdata;
  logic [3:0]  pstrb;

  pcie_tl_axi_top #(
    .S_AXI_ID_W  (ID_W),
    .M_AXI_ID_W  (1),
    .OB_RBUF_DW  (OB_RBUF_DW),
    .OB_RSEG_MAX (OB_RSEG_MAX),
    .OB_AR_DEPTH (OB_AR_DEPTH),
    .IB_RD_MAX   (IB_RD_MAX),
    .IB_WR_MAX   (IB_WR_MAX)
  ) dut (.*);

  logic [2:0] ib_prot_exp  = 3'b010;     // IB_AXI_ATTR as programmed by the test
  logic [3:0] ib_cache_exp = 4'h0;

  // ---------------------------------------------------------------------------
  // Bind checkers (docs/stage2_axi_bridge.md 12.5)
  // ---------------------------------------------------------------------------
`ifndef PCIE_NO_SVA
  bind pcie_tl_top pcie_axi_tl_chk u_axi_tl_chk (
    .clk(clk), .rst_n(rst_n), .link_up(link_up), .bus_master_en(bus_master_en),
    .mps(mps), .mrrs(mrrs),
    .req_valid(req_valid), .req_ready(req_ready), .req_wr(req_wr), .req_addr(req_addr),
    .req_len(req_len), .req_first_be(req_first_be), .req_last_be(req_last_be),
    .wd_valid(wd_valid), .wd_ready(wd_ready), .wd_last(wd_last), .cpl_ready(cpl_ready),
    .tgt_rd_valid(tgt_rd_valid), .tgt_rd_ready(tgt_rd_ready), .tgt_rdata_valid(tgt_rdata_valid));

  bind pcie_axi_ib pcie_axi_ib_chk #(.IB_WR_MAX(IB_WR_MAX), .IB_RD_MAX(IB_RD_MAX)) u_ib_chk (
    .clk(clk), .rst_n(rst_n), .wr_out(wr_out), .rd_out(rd_out), .wr_ahead(wr_ahead),
    .aw_v(aw_v), .w_v(w_v), .m_axi_awready(m_axi_awready), .m_axi_wready(m_axi_wready),
    .tgt_wr_ready(tgt_wr_ready), .tgt_rd_valid(tgt_rd_valid),
    .tgt_rd_ready(tgt_rd_ready), .tgt_rdata_valid(tgt_rdata_valid),
    .sq_head_syn(sq_head_syn), .m_axi_rready(m_axi_rready));

  bind pcie_axi_ob_rd pcie_axi_ob_rd_chk #(.OB_RBUF_DW(OB_RBUF_DW)) u_ob_rd_chk (
    .clk(clk), .rst_n(rst_n), .rb_used(rb_used), .cpl_ready(cpl_ready));

  bind pcie_axi_regs pcie_axi_regs_chk u_regs_chk (
    .clk(clk), .rst_n(rst_n), .irq(irq), .int_status_q(int_status_q), .int_enable_q(int_enable_q),
    .int_set(int_set), .int_clr(int_clr));
`endif

  // ---------------------------------------------------------------------------
  // Checks
  // ---------------------------------------------------------------------------
  int errors = 0;
  int checks = 0;

  task automatic check(input bit cond, input string msg);
    checks++;
    if (!cond) begin
      errors++;
      $display("[%0t] ERROR: %s", $time, msg);
    end
  endtask

  // link-down edge in the cycle ob_arb rejects an offered MRd (test 19)
  int n_ld_rej = 0;
  always @(posedge clk) if (dut.rs_reject && dut.u_ob_rd.ld_edge) n_ld_rej++;

  int n_malformed = 0, n_ur = 0, n_unexp = 0, n_poison = 0;
  int exp_poison = 0;                  // poisoned CplD injected on purpose
  always @(posedge clk) begin
    if (err_malformed) n_malformed++;
    if (err_ur)        n_ur++;
    if (err_unexp_cpl) n_unexp++;
    if (err_poisoned)  n_poison++;
  end

  // ---------------------------------------------------------------------------
  // Packet container
  // ---------------------------------------------------------------------------
  class pkt_c;
    logic [31:0] dw[$];
  endclass

  // ---------------------------------------------------------------------------
  // RX driver (link -> DUT), fed by rx_q
  // ---------------------------------------------------------------------------
  pkt_c rx_q[$];

  initial begin
    rx_valid = 0; rx_sop = 0; rx_eop = 0; rx_data = '0;
    forever begin
      @(posedge clk);
      if (rx_q.size() > 0) begin
        automatic pkt_c p = rx_q.pop_front();
        for (int i = 0; i < p.dw.size(); i++) begin
          rx_valid <= 1'b1;
          rx_data  <= p.dw[i];
          rx_sop   <= (i == 0);
          rx_eop   <= (i == p.dw.size() - 1);
          @(posedge clk);
          while (!rx_ready) @(posedge clk);
        end
        rx_valid <= 1'b0;
        rx_sop   <= 1'b0;
        rx_eop   <= 1'b0;
      end
    end
  end

  // ---------------------------------------------------------------------------
  // TX monitor (DUT -> link) with random back-pressure. Every MWr is also logged
  // for the outbound checks.
  // ---------------------------------------------------------------------------
  pkt_c tx_cpl_q[$];         // completions sent by the DUT
  pkt_c tx_req_q[$];         // requests sent by the DUT (for the host model)
  pkt_c mwr_log[$];          // MWr sent by the DUT (for the test thread)
  pkt_c mrd_log[$];          // MRd sent by the DUT
  pkt_c cur_tx;
  bit   tx_bp_en = 1'b1;

  always @(posedge clk) begin
    tx_ready <= !tx_bp_en || ($urandom_range(0, 3) != 0);
    if (tx_valid && tx_ready) begin
      if (tx_sop) cur_tx = new();
      cur_tx.dw.push_back(tx_data);
      if (tx_eop) begin
        if (cur_tx.dw[0][28:24] == TYPE_CPL) tx_cpl_q.push_back(cur_tx);
        else begin
          tx_req_q.push_back(cur_tx);
          if (cur_tx.dw[0][30]) mwr_log.push_back(cur_tx);
          else                  mrd_log.push_back(cur_tx);
        end
      end
    end
  end

  // Credit return: the RC drains instantly and always advertises a fixed window
  // above what the DUT has consumed (models periodic UpdateFC).
  int fc_win_ph = 16;       // 0: the RC stops granting posted credits
  always @(posedge clk) begin
    fc_ph_limit  <= fc_ph_cons  + 8'(fc_win_ph);
    fc_pd_limit  <= fc_pd_cons  + 12'd128;
    fc_nph_limit <= fc_nph_cons + 8'd8;
    fc_npd_limit <= fc_npd_cons + 12'd8;
  end

  // ---------------------------------------------------------------------------
  // Host (Root Complex) memory: services DUT MWr / MRd
  // ---------------------------------------------------------------------------
  logic [31:0] host_mem [logic [63:0]];
  localparam logic [15:0] RC_ID = 16'h0000;
  bit          host_manual = 1'b0;   // 1: MRd go to host_mrd_q instead of being answered
  pkt_c        host_mrd_q[$];

  function automatic logic [31:0] host_rd(input logic [63:0] a);
    if (host_mem.exists(a)) return host_mem[a];
    return {a[15:0], 16'hA5A5} ^ a[47:16];
  endfunction

  // TLP field helpers
  function automatic logic [63:0] tlp_addr(input pkt_c p);
    return p.dw[0][29] ? {p.dw[2], p.dw[3][31:2], 2'b00} : {32'h0, p.dw[2][31:2], 2'b00};
  endfunction
  function automatic int tlp_hl(input pkt_c p);
    return p.dw[0][29] ? 4 : 3;
  endfunction

  initial begin
    forever begin
      @(posedge clk);
      if (tx_req_q.size() > 0) begin
        automatic pkt_c p = tx_req_q.pop_front();
        automatic logic [10:0] len  = field_to_len(p.dw[0][9:0]);
        automatic logic [63:0] addr = tlp_addr(p);
        automatic int          hl   = tlp_hl(p);
        automatic logic [3:0]  fbe  = p.dw[1][3:0];
        automatic logic [3:0]  lbe  = p.dw[1][7:4];
        if (p.dw[0][30]) begin
          // MWr: byte-enable merge into host memory
          for (int i = 0; i < len; i++) begin
            automatic logic [3:0]  be  = (i == 0) ? fbe : ((i == len - 1) ? lbe : 4'hF);
            automatic logic [31:0] old = host_rd(addr + 64'(i * 4));
            for (int b = 0; b < 4; b++)
              if (be[b]) old[b*8 +: 8] = p.dw[hl + i][b*8 +: 8];
            host_mem[addr + 64'(i * 4)] = old;
          end
        end else if (host_manual) begin
          host_mrd_q.push_back(p);                  // the test thread answers
        end else begin
          // MRd: completions split at 128B address boundaries (RCB), so no CplD
          // payload exceeds the smallest MPS
          automatic logic [12:0] bc  = calc_byte_count(len, fbe, lbe);
          automatic logic [63:0] a   = addr;
          automatic int          rem = len;
          automatic bit          first = 1'b1;
          repeat ($urandom_range(5, 30)) @(posedge clk);
          while (rem > 0) begin
            automatic pkt_c c = new();
            automatic int   n = (128 - int'(a[6:0])) / 4;
            if (n > rem) n = rem;
            c.dw.push_back({FMT_3DW_DATA, TYPE_CPL, 14'h0, len_to_field(11'(n))});
            c.dw.push_back({RC_ID, CPL_SC, 1'b0, bc[11:0]});
            c.dw.push_back({p.dw[1][31:16], p.dw[1][15:8], 1'b0, a[6:2],
                            first ? first_be_offset(fbe) : 2'b00});
            for (int i = 0; i < n; i++) c.dw.push_back(host_rd(a + 64'(i * 4)));
            rx_q.push_back(c);
            bc    = bc - 13'(4 * n) + (first ? 13'(first_be_offset(fbe)) : 13'd0);
            a     = a + 64'(4 * n);
            rem   = rem - n;
            first = 1'b0;
          end
        end
      end
    end
  end

  // ---------------------------------------------------------------------------
  // RC configuration requests
  // ---------------------------------------------------------------------------
  byte unsigned rc_tag = 0;

  function automatic pkt_c mk_cfg(input bit wr, input logic [9:0] regn, input logic [31:0] data,
                                  input logic [3:0] be);
    pkt_c p = new();
    p.dw.push_back({wr ? FMT_3DW_DATA : FMT_3DW_NODATA, TYPE_CFG0, 14'h0, 10'd1});
    p.dw.push_back({RC_ID, rc_tag, 4'h0, be});
    p.dw.push_back({8'h01, 5'd0, 3'd0, 4'h0, regn, 2'b00});
    if (wr) p.dw.push_back(data);
    rc_tag++;
    return p;
  endfunction

  task automatic wait_cpl(output pkt_c c);
    int to = 0;
    while (tx_cpl_q.size() == 0) begin
      @(posedge clk);
      to++;
      if (to > 5000) begin
        check(0, "timeout waiting for completion");
        c = null;
        return;
      end
    end
    c = tx_cpl_q.pop_front();
  endtask

  task automatic cfg_rd(input logic [9:0] regn, output logic [31:0] data);
    pkt_c c;
    rx_q.push_back(mk_cfg(0, regn, 0, 4'hF));
    wait_cpl(c);
    data = 'x;
    if (c != null) begin
      check(c.dw[1][15:13] == CPL_SC, "CfgRd: status SC");
      data = c.dw[3];
    end
  endtask

  task automatic cfg_wr(input logic [9:0] regn, input logic [31:0] data);
    pkt_c c;
    rx_q.push_back(mk_cfg(1, regn, data, 4'hF));
    wait_cpl(c);
    if (c != null) check(c.dw[1][15:13] == CPL_SC, "CfgWr: status SC");
  endtask

  // Device Control (cfg reg 18): MRRS=512B, RO_en, NS_en + the given MPS
  task automatic set_mps(input logic [2:0] mps);
    cfg_wr(10'd18, {16'h0000, 1'b0, 3'b010, 4'b1000, mps, 5'b10000});
    repeat (2) @(posedge clk);
    check(cfg_mps == mps, $sformatf("cfg_mps = %0d after CfgWr (exp %0d)", cfg_mps, mps));
  endtask

  // ---------------------------------------------------------------------------
  // APB master
  // ---------------------------------------------------------------------------
  initial begin
    psel = 0; penable = 0; pwrite = 0; paddr = '0; pwdata = '0; pstrb = '0; pprot = '0;
  end

  task automatic apb_write(input logic [11:0] addr, input logic [31:0] data,
                           input logic [3:0] strb = 4'hF);
    @(posedge clk);
    psel <= 1'b1; penable <= 1'b0; pwrite <= 1'b1;
    paddr <= addr; pwdata <= data; pstrb <= strb; pprot <= 3'b010;
    @(posedge clk);
    penable <= 1'b1;
    @(posedge clk);
    while (!pready) @(posedge clk);
    check(pslverr == 1'b0, "APB write: PSLVERR");
    psel <= 1'b0; penable <= 1'b0; pwrite <= 1'b0;
  endtask

  task automatic apb_read(input logic [11:0] addr, output logic [31:0] data);
    @(posedge clk);
    psel <= 1'b1; penable <= 1'b0; pwrite <= 1'b0;
    paddr <= addr; pstrb <= 4'h0;
    @(posedge clk);
    penable <= 1'b1;
    @(posedge clk);
    while (!pready) @(posedge clk);
    data = prdata;
    check(pslverr == 1'b0, "APB read: PSLVERR");
    psel <= 1'b0; penable <= 1'b0;
  endtask

  task automatic apb_check(input logic [11:0] addr, input logic [31:0] exp,
                           input logic [31:0] mask = 32'hFFFF_FFFF);
    logic [31:0] v;
    apb_read(addr, v);
    check((v & mask) == (exp & mask),
          $sformatf("APB 0x%03h = %08h, expected %08h (mask %08h)", addr, v, exp, mask));
  endtask

  task automatic atu_set(input int n, input logic [31:0] axi_base, input logic [31:0] axi_limit,
                         input logic [63:0] pcie_base);
    logic [11:0] b = 12'(REG_ATU_BASE + REG_ATU_STRIDE * n);
    apb_write(b + ATU_CTRL, 32'h0);
    apb_write(b + ATU_AXI_BASE, axi_base);
    apb_write(b + ATU_AXI_LIMIT, axi_limit);
    apb_write(b + ATU_PCIE_BASE_LO, pcie_base[31:0]);
    apb_write(b + ATU_PCIE_BASE_HI, pcie_base[63:32]);
    apb_write(b + ATU_CTRL, 32'h1);
  endtask

  // ---------------------------------------------------------------------------
  // S_AXI master
  // ---------------------------------------------------------------------------
  int w_gap_max  = 2;        // random idle cycles between W beats (0..w_gap_max)
  int b_ready_pct = 70;      // probability of s_axi_bready = 1 per cycle

  initial begin
    s_axi_awvalid = 0; s_axi_awid = '0; s_axi_awaddr = '0; s_axi_awlen = '0; s_axi_awsize = '0;
    s_axi_awburst = '0; s_axi_awlock = 0; s_axi_awcache = '0; s_axi_awprot = '0; s_axi_awqos = '0;
    s_axi_wvalid = 0; s_axi_wdata = '0; s_axi_wstrb = '0; s_axi_wlast = 0;
    s_axi_arvalid = 0; s_axi_arid = '0; s_axi_araddr = '0; s_axi_arlen = '0; s_axi_arsize = '0;
    s_axi_arburst = '0; s_axi_arlock = 0; s_axi_arcache = '0; s_axi_arprot = '0; s_axi_arqos = '0;
    s_axi_rready = 1'b1;
  end

  // B collector
  typedef struct { logic [ID_W-1:0] id; logic [1:0] resp; } bresp_t;
  bresp_t b_q[$];
  always @(posedge clk) begin
    if (s_axi_bvalid && s_axi_bready) b_q.push_back('{s_axi_bid, s_axi_bresp});
    s_axi_bready <= ($urandom_range(0, 99) < b_ready_pct);
  end

  // AXI stability check on the DUT outputs (VALID && !READY -> held, payload stable)
  logic            bvalid_q, bready_q;
  logic [ID_W-1:0] bid_q;
  logic [1:0]      bresp_q;
  always @(posedge clk) begin
    if (rst_n && bvalid_q && !bready_q)
      check(s_axi_bvalid && s_axi_bid == bid_q && s_axi_bresp == bresp_q, "B changed before handshake");
    bvalid_q <= s_axi_bvalid; bready_q <= s_axi_bready; bid_q <= s_axi_bid; bresp_q <= s_axi_bresp;
  end

  typedef struct {
    logic [ID_W-1:0] id;
    logic [31:0]     addr;
    int              len;          // awlen (beats - 1)
    logic [2:0]      size;
    logic [1:0]      burst;
    logic [31:0]     data[$];
    logic [3:0]      strb[$];
  } axi_wr_t;

  task automatic axi_aw(input axi_wr_t t);
    @(posedge clk);
    s_axi_awvalid <= 1'b1;
    s_axi_awid    <= t.id;
    s_axi_awaddr  <= t.addr;
    s_axi_awlen   <= 8'(t.len);
    s_axi_awsize  <= t.size;
    s_axi_awburst <= t.burst;
    s_axi_awlock  <= 1'($urandom_range(0, 1));     // ignored by the bridge
    s_axi_awcache <= 4'($urandom_range(0, 15));
    s_axi_awprot  <= 3'($urandom_range(0, 7));
    s_axi_awqos   <= 4'($urandom_range(0, 15));
    @(posedge clk);
    while (!s_axi_awready) @(posedge clk);
    s_axi_awvalid <= 1'b0;
  endtask

  task automatic axi_w(input axi_wr_t t);
    for (int k = 0; k <= t.len; k++) begin
      if (w_gap_max > 0) repeat ($urandom_range(0, w_gap_max)) @(posedge clk);
      s_axi_wvalid <= 1'b1;
      s_axi_wdata  <= t.data[k];
      s_axi_wstrb  <= t.strb[k];
      s_axi_wlast  <= (k == t.len);
      @(posedge clk);
      while (!s_axi_wready) @(posedge clk);
      s_axi_wvalid <= 1'b0;
      s_axi_wlast  <= 1'b0;
    end
  endtask

  // Issue AW and W of one burst. aw_delay > 0: W starts first and AW follows
  // aw_delay cycles later; aw_delay < 0: W starts -aw_delay cycles after AW.
  task automatic axi_write_issue(input axi_wr_t t, input int aw_delay = 0);
    fork
      begin
        if (aw_delay > 0) repeat (aw_delay) @(posedge clk);
        axi_aw(t);
      end
      begin
        if (aw_delay < 0) repeat (-aw_delay) @(posedge clk);
        axi_w(t);
      end
    join
  endtask

  task automatic wait_b(output bresp_t b);
    int to = 0;
    while (b_q.size() == 0) begin
      @(posedge clk);
      to++;
      if (to > 20000) begin
        check(0, "timeout waiting for B");
        b.id = 'x; b.resp = 'x;
        return;
      end
    end
    b = b_q.pop_front();
  endtask

  // ---------------------------------------------------------------------------
  // M_AXI slave memory (reactive; exercised once pcie_axi_ib is implemented)
  // ---------------------------------------------------------------------------
  logic [31:0] slv_mem [logic [31:0]];
  logic [31:0] slv_aw_q[$], slv_ar_q[$];
  logic [31:0] slv_w_q[$];
  logic [3:0]  slv_ws_q[$];
  int          n_m_axi_wr = 0, n_m_axi_rd = 0;
  int          slv_aw_pct = 75;                     // AWREADY probability per cycle
  int          slv_b_delay = 0;                     // cycles before a B is produced
  int          slv_b_wait = 0;
  logic [31:0] slv_rd_err_addr = 32'hFFFF_FFFF;     // a read of this address gets SLVERR
  bit          slv_fast    = 1'b0;                  // WREADY / ARREADY always 1
  bit          slv_ar_hold = 1'b0;                  // ARREADY held at 0
  bit          inj_b       = 1'b0;                  // one B without a write (slave protocol error)
  bit          inj_r       = 1'b0;                  // one R without a read (slave protocol error)
  longint      cyc = 0;
  longint      m_b_t[$], m_ar_t[$];                 // M_AXI B / AR handshake cycles
  logic [31:0] m_aw_a[$], m_ar_a[$];                // M_AXI AW / AR addresses
  logic [3:0]  m_w_s[$];                            // M_AXI WSTRB

  function automatic logic [31:0] slv_rd(input logic [31:0] a);
    return slv_mem.exists(a) ? slv_mem[a] : ~a;
  endfunction

  // M_AXI request checks (3.5, 12.5): single beat, size 2, INCR, ID 0, attributes
  always @(posedge clk) begin
    cyc++;
    if (m_axi_awvalid && m_axi_awready) begin
      m_aw_a.push_back(m_axi_awaddr);
      check(m_axi_awlen == 8'd0 && m_axi_awsize == 3'd2 && m_axi_awburst == AXI_BURST_INCR &&
            m_axi_awid == '0 && m_axi_awlock == 1'b0 && m_axi_awqos == 4'd0 &&
            m_axi_awaddr[1:0] == 2'b00, "M_AXI AW fields");
      check(m_axi_awprot == ib_prot_exp && m_axi_awcache == ib_cache_exp, "M_AXI AWPROT/AWCACHE = IB_AXI_ATTR");
    end
    if (m_axi_wvalid && m_axi_wready) begin
      m_w_s.push_back(m_axi_wstrb);
      check(m_axi_wlast == 1'b1, "M_AXI WLAST = 1");
    end
    if (m_axi_arvalid && m_axi_arready) begin
      m_ar_t.push_back(cyc);
      m_ar_a.push_back(m_axi_araddr);
      check(m_axi_arlen == 8'd0 && m_axi_arsize == 3'd2 && m_axi_arburst == AXI_BURST_INCR &&
            m_axi_arid == '0 && m_axi_arlock == 1'b0 && m_axi_arqos == 4'd0 &&
            m_axi_araddr[1:0] == 2'b00, "M_AXI AR fields");
      check(m_axi_arprot == ib_prot_exp && m_axi_arcache == ib_cache_exp, "M_AXI ARPROT/ARCACHE = IB_AXI_ATTR");
    end
    if (m_axi_bvalid && m_axi_bready) m_b_t.push_back(cyc);
  end

  always @(posedge clk) begin
    m_axi_awready <= ($urandom_range(0, 99) < slv_aw_pct);
    m_axi_wready  <= slv_fast || ($urandom_range(0, 3) != 0);
    m_axi_arready <= !slv_ar_hold && (slv_fast || ($urandom_range(0, 3) != 0));
    if (m_axi_awvalid && m_axi_awready) slv_aw_q.push_back(m_axi_awaddr);
    if (m_axi_wvalid && m_axi_wready) begin
      slv_w_q.push_back(m_axi_wdata);
      slv_ws_q.push_back(m_axi_wstrb);
    end
    if (m_axi_arvalid && m_axi_arready) slv_ar_q.push_back(m_axi_araddr);
    if (m_axi_bvalid && m_axi_bready) m_axi_bvalid <= 1'b0;
    if (m_axi_rvalid && m_axi_rready) m_axi_rvalid <= 1'b0;
    if ((!m_axi_bvalid || m_axi_bready) && slv_aw_q.size() > 0 && slv_w_q.size() > 0 &&
        slv_b_wait < slv_b_delay) begin
      slv_b_wait++;
    end else if ((!m_axi_bvalid || m_axi_bready) && slv_aw_q.size() > 0 && slv_w_q.size() > 0) begin
      automatic logic [31:0] a = {slv_aw_q.pop_front() >> 2, 2'b00};
      automatic logic [31:0] d = slv_w_q.pop_front();
      automatic logic [3:0]  s = slv_ws_q.pop_front();
      automatic logic [31:0] o = slv_mem.exists(a) ? slv_mem[a] : ~a;
      slv_b_wait = 0;
      for (int b = 0; b < 4; b++) if (s[b]) o[b*8 +: 8] = d[b*8 +: 8];
      slv_mem[a]   = o;
      m_axi_bvalid <= 1'b1;
      m_axi_bresp  <= AXI_RESP_OKAY;
      m_axi_bid    <= '0;
      n_m_axi_wr++;
    end
    if ((!m_axi_rvalid || m_axi_rready) && slv_ar_q.size() > 0) begin
      automatic logic [31:0] a = {slv_ar_q.pop_front() >> 2, 2'b00};
      m_axi_rvalid <= 1'b1;
      m_axi_rdata  <= slv_rd(a);
      m_axi_rresp  <= (a == slv_rd_err_addr) ? AXI_RESP_SLVERR : AXI_RESP_OKAY;
      m_axi_rid    <= '0;
      m_axi_rlast  <= 1'b1;
      n_m_axi_rd++;
    end
    // stray responses (review regression, test 19): injected while nothing else is driven
    if (inj_b) begin
      m_axi_bvalid <= 1'b1;
      m_axi_bresp  <= AXI_RESP_OKAY;
      m_axi_bid    <= '0;
      inj_b = 1'b0;
    end
    if (inj_r) begin
      m_axi_rvalid <= 1'b1;
      m_axi_rdata  <= 32'hDEAD_BEEF;
      m_axi_rresp  <= AXI_RESP_OKAY;
      m_axi_rid    <= '0;
      m_axi_rlast  <= 1'b1;
      inj_r = 1'b0;
    end
  end
  initial begin
    m_axi_bvalid = 0; m_axi_rvalid = 0; m_axi_bresp = '0; m_axi_rresp = '0;
    m_axi_bid = '0; m_axi_rid = '0; m_axi_rdata = '0; m_axi_rlast = 0;
  end

  // ---------------------------------------------------------------------------
  // S_AXI read side: AR task, R collector, R stability check
  // ---------------------------------------------------------------------------
  typedef struct { logic [ID_W-1:0] id; logic [31:0] data; logic [1:0] resp; logic last; } rbeat_t;
  rbeat_t r_q[$];
  int     r_ready_pct = 80;            // probability of s_axi_rready = 1 per cycle

  always @(posedge clk) begin
    if (s_axi_rvalid && s_axi_rready) r_q.push_back('{s_axi_rid, s_axi_rdata, s_axi_rresp, s_axi_rlast});
    s_axi_rready <= ($urandom_range(0, 99) < r_ready_pct);
  end

  logic            rvalid_q, rready_q, rlast_q;
  logic [ID_W-1:0] rid_q;
  logic [31:0]     rdata_q;
  logic [1:0]      rresp_q;
  always @(posedge clk) begin
    if (rst_n && rvalid_q && !rready_q)
      check(s_axi_rvalid && s_axi_rid == rid_q && s_axi_rdata == rdata_q && s_axi_rresp == rresp_q &&
            s_axi_rlast == rlast_q, "R changed before handshake");
    if (s_axi_rvalid) check(s_axi_rresp != AXI_RESP_EXOKAY, "RRESP = EXOKAY");
    rvalid_q <= s_axi_rvalid; rready_q <= s_axi_rready; rid_q <= s_axi_rid;
    rdata_q <= s_axi_rdata; rresp_q <= s_axi_rresp; rlast_q <= s_axi_rlast;
  end

  task automatic axi_ar(input logic [ID_W-1:0] id, input logic [31:0] addr, input int len,
                        input logic [2:0] size = 3'd2, input logic [1:0] burst = AXI_BURST_INCR);
    @(posedge clk);
    s_axi_arvalid <= 1'b1;
    s_axi_arid    <= id;
    s_axi_araddr  <= addr;
    s_axi_arlen   <= 8'(len);
    s_axi_arsize  <= size;
    s_axi_arburst <= burst;
    s_axi_arlock  <= 1'($urandom_range(0, 1));     // ignored by the bridge
    s_axi_arcache <= 4'($urandom_range(0, 15));
    s_axi_arprot  <= 3'($urandom_range(0, 7));
    s_axi_arqos   <= 4'($urandom_range(0, 15));
    @(posedge clk);
    while (!s_axi_arready) @(posedge clk);
    s_axi_arvalid <= 1'b0;
  endtask

  // wait for n R beats
  task automatic wait_r(input int n, input string tag);
    int to = 0;
    while (r_q.size() < n && to < 20000) begin @(posedge clk); to++; end
    check(r_q.size() >= n, $sformatf("%s: %0d R beats, expected %0d", tag, r_q.size(), n));
  endtask

  // Check (and consume) one read burst of len+1 beats from r_q.
  //   resp[k]  : expected RRESP of beat k
  //   data[k]  : expected RDATA of beat k (OKAY / poisoned beats); 0 for error beats
  task automatic check_rd(input logic [ID_W-1:0] id, input int len, input logic [1:0] resp[$],
                          input logic [31:0] data[$], input string tag);
    wait_r(len + 1, tag);
    for (int k = 0; k <= len; k++) begin
      rbeat_t r;
      if (r_q.size() == 0) break;
      r = r_q.pop_front();
      check(r.id == id, $sformatf("%s beat %0d: RID %0h, expected %0h", tag, k, r.id, id));
      check(r.last == (k == len), $sformatf("%s beat %0d: RLAST %0b", tag, k, r.last));
      check(r.resp == resp[k], $sformatf("%s beat %0d: RRESP %0d, expected %0d", tag, k, r.resp, resp[k]));
      check(r.data == data[k], $sformatf("%s beat %0d: RDATA %h, expected %h", tag, k, r.data, data[k]));
    end
  endtask

  // Read burst against the (automatic) host model: every beat OKAY, data from host memory
  task automatic rd_auto_check(input logic [ID_W-1:0] id, input logic [31:0] addr, input int len,
                               input logic [63:0] pcie, input logic [2:0] size, input string tag);
    logic [1:0]  resp[$];
    logic [31:0] data[$];
    for (int k = 0; k <= len; k++) begin
      resp.push_back(AXI_RESP_OKAY);
      data.push_back(host_rd({pcie[63:2], 2'b00} + 64'(4 * k)));
    end
    axi_ar(id, addr, len, size);
    check_rd(id, len, resp, data, tag);
  endtask

  // Wait for n MRd from the DUT in manual host mode
  task automatic wait_mrd(input int n, input string tag);
    int to = 0;
    while (host_mrd_q.size() < n && to < 5000) begin @(posedge clk); to++; end
    check(host_mrd_q.size() == n, $sformatf("%s: %0d MRd, expected %0d", tag, host_mrd_q.size(), n));
  endtask

  // Completion built by the test (manual host mode)
  function automatic pkt_c mk_cpl(input pkt_c rq, input logic [2:0] sts, input logic [12:0] bc,
                                  input logic [6:0] la, input logic [31:0] data[$]);
    pkt_c c = new();
    c.dw.push_back({(data.size() > 0) ? FMT_3DW_DATA : FMT_3DW_NODATA, TYPE_CPL, 14'h0,
                    len_to_field(11'(data.size()))});
    c.dw.push_back({RC_ID, sts, 1'b0, bc[11:0]});
    c.dw.push_back({rq.dw[1][31:16], rq.dw[1][15:8], 1'b0, la});
    foreach (data[i]) c.dw.push_back(data[i]);
    return c;
  endfunction

  function automatic void host_data(input logic [63:0] a, input int n, ref logic [31:0] q[$]);
    q.delete();
    for (int i = 0; i < n; i++) q.push_back(host_rd(a + 64'(4 * i)));
  endfunction

  // RC memory request to BAR0
  function automatic pkt_c mk_mem(input bit wr, input logic [31:0] addr, input int len,
                                  input logic [3:0] fbe, input logic [3:0] lbe,
                                  input logic [31:0] data[$]);
    pkt_c p = new();
    p.dw.push_back({wr ? FMT_3DW_DATA : FMT_3DW_NODATA, TYPE_MEM, 14'h0, len_to_field(11'(len))});
    p.dw.push_back({RC_ID, rc_tag, lbe, fbe});
    p.dw.push_back({addr[31:2], 2'b00});
    if (wr) foreach (data[i]) p.dw.push_back(data[i]);
    rc_tag++;
    return p;
  endfunction

  // ---------------------------------------------------------------------------
  // Outbound write reference model (docs/stage2_axi_bridge.md 5.3)
  // ---------------------------------------------------------------------------
  typedef struct {
    logic [63:0] addr;
    int          len;
    logic [3:0]  fbe;
    logic [3:0]  lbe;
    logic [31:0] data[$];
  } seg_t;

  function automatic logic [3:0] ref_lane_mask(input logic [1:0] lo, input logic [2:0] size);
    logic [3:0] m = '0;
    int hi = int'(lo) | ((1 << size) - 1);
    for (int i = 0; i < 4; i++) m[i] = (i >= int'(lo)) && (i <= hi);
    return m;
  endfunction

  function automatic int ref_class(input logic [3:0] s);   // 0 ZERO 1 FULL 2 HEAD 3 TAIL 4 SPARSE
    if (s == 4'b0000) return 0;
    if (s == 4'b1111) return 1;
    if (s inside {4'b1110, 4'b1100, 4'b1000}) return 2;
    if (s inside {4'b0111, 4'b0011, 4'b0001}) return 3;
    return 4;
  endfunction

  // Expected MWr list of a legal (accepted) burst
  function automatic void ref_wr_segs(input axi_wr_t t, input logic [63:0] pcie, input int mps_dw,
                                      ref seg_t q[$]);
    seg_t cur;
    bit   open = 0;
    q.delete();
    for (int k = 0; k <= t.len; k++) begin
      logic [3:0]  m   = (k == 0) ? ref_lane_mask(t.addr[1:0], t.size) : 4'hF;
      logic [3:0]  s   = t.strb[k] & m;
      int          c   = ref_class(s);
      logic [63:0] dwa = {pcie[63:2], 2'b00} + 64'(4 * k);
      bit          last = (k == t.len);
      if (open && (c == 0 || c == 2 || c == 4)) begin
        cur.lbe = (cur.len == 1) ? 4'h0 : 4'hF;
        q.push_back(cur);
        open = 0;
      end
      case (c)
        1: if (open) begin cur.len++; cur.data.push_back(t.data[k]); end
           else begin cur = '{dwa, 1, 4'hF, 4'hF, '{t.data[k]}}; open = 1; end
        2: begin cur = '{dwa, 1, s, 4'hF, '{t.data[k]}}; open = 1; end
        3: begin
             if (open) begin cur.len++; cur.data.push_back(t.data[k]); cur.lbe = s; end
             else      begin cur = '{dwa, 1, s, 4'h0, '{t.data[k]}}; end
             if (cur.len == 1) cur.lbe = 4'h0;
             q.push_back(cur);
             open = 0;
           end
        4: begin q.push_back('{dwa, 1, s, 4'h0, '{t.data[k]}}); open = 0; end
        default: ;
      endcase
      if (open && (cur.len == mps_dw || last)) begin
        if (cur.len == 1) cur.lbe = 4'h0;
        q.push_back(cur);
        open = 0;
      end
    end
  endfunction

  // Compare the MWr TLPs logged on the link with the expected list. Waits for
  // the TLPs to appear (early B: they may still be queued in the TL).
  task automatic check_mwr(input seg_t exp[$], input string tag);
    int to = 0;
    while (mwr_log.size() < exp.size() && to < 20000) begin @(posedge clk); to++; end
    repeat (50) @(posedge clk);               // nothing extra may follow
    check(mwr_log.size() == exp.size(),
          $sformatf("%s: %0d MWr on the link, expected %0d", tag, mwr_log.size(), exp.size()));
    foreach (exp[i]) begin
      pkt_c        p;
      logic [63:0] a;
      int          len, hl;
      if (mwr_log.size() == 0) break;
      p   = mwr_log.pop_front();
      a   = tlp_addr(p);
      hl  = tlp_hl(p);
      len = field_to_len(p.dw[0][9:0]);
      check(p.dw[0][29] == (exp[i].addr[63:32] != 0),
            $sformatf("%s MWr%0d: header size (4DW=%0b)", tag, i, p.dw[0][29]));
      check(a == exp[i].addr,
            $sformatf("%s MWr%0d: address %h, expected %h", tag, i, a, exp[i].addr));
      check(len == exp[i].len,
            $sformatf("%s MWr%0d: Length %0d, expected %0d", tag, i, len, exp[i].len));
      check(p.dw[1][3:0] == exp[i].fbe,
            $sformatf("%s MWr%0d: First BE %b, expected %b", tag, i, p.dw[1][3:0], exp[i].fbe));
      check(p.dw[1][7:4] == exp[i].lbe,
            $sformatf("%s MWr%0d: Last BE %b, expected %b", tag, i, p.dw[1][7:4], exp[i].lbe));
      check(p.dw.size() == hl + len, $sformatf("%s MWr%0d: TLP size", tag, i));
      for (int k = 0; k < len && k < exp[i].len; k++)
        check(p.dw[hl + k] == exp[i].data[k],
              $sformatf("%s MWr%0d DW%0d: %h, expected %h", tag, i, k, p.dw[hl + k], exp[i].data[k]));
    end
    while (mwr_log.size() > 0) void'(mwr_log.pop_front());
  endtask

  // Host memory expected after the burst (strobes masked with the legal lanes)
  logic [31:0] exp_mem [logic [63:0]];
  function automatic void ref_wr_mem(input axi_wr_t t, input logic [63:0] pcie);
    for (int k = 0; k <= t.len; k++) begin
      logic [3:0]  m = (k == 0) ? ref_lane_mask(t.addr[1:0], t.size) : 4'hF;
      logic [3:0]  s = t.strb[k] & m;
      logic [63:0] a = {pcie[63:2], 2'b00} + 64'(4 * k);
      logic [31:0] o = exp_mem.exists(a) ? exp_mem[a] : host_rd(a);
      for (int b = 0; b < 4; b++) if (s[b]) o[b*8 +: 8] = t.data[k][b*8 +: 8];
      exp_mem[a] = o;
    end
  endfunction

  task automatic check_host_mem(input string tag);
    foreach (exp_mem[a])
      check(host_rd(a) == exp_mem[a],
            $sformatf("%s: host memory %h = %h, expected %h", tag, a, host_rd(a), exp_mem[a]));
    exp_mem.delete();
  endtask

  // One accepted burst end to end: issue, B, MWr list, host memory
  task automatic wr_burst_check(input axi_wr_t t, input logic [63:0] pcie, input int mps_dw,
                                input string tag, input int aw_delay = 0);
    seg_t   exp[$];
    bresp_t b;
    ref_wr_segs(t, pcie, mps_dw, exp);
    ref_wr_mem(t, pcie);
    axi_write_issue(t, aw_delay);
    wait_b(b);
    check(b.id == t.id && b.resp == AXI_RESP_OKAY,
          $sformatf("%s: B id %0d resp %0d, expected id %0d OKAY", tag, b.id, b.resp, t.id));
    check_mwr(exp, tag);
    check_host_mem(tag);
  endtask

  function automatic axi_wr_t mk_wr(input logic [ID_W-1:0] id, input logic [31:0] addr,
                                    input int len, input logic [2:0] size = 3'd2,
                                    input logic [1:0] burst = AXI_BURST_INCR);
    axi_wr_t t;
    t.id = id; t.addr = addr; t.len = len; t.size = size; t.burst = burst;
    for (int k = 0; k <= len; k++) begin
      t.data.push_back($urandom());
      t.strb.push_back(4'hF);
    end
    return t;
  endfunction

  // ---------------------------------------------------------------------------
  // Main test
  // ---------------------------------------------------------------------------
  localparam logic [31:0] W0_AXI  = 32'h8000_0000;          // window 0: >= 4GB target (4DW)
  localparam logic [63:0] W0_PCIE = 64'h0000_0001_2000_0000;
  localparam logic [31:0] W1_AXI  = 32'h4000_0000;          // window 1: < 4GB target (3DW)
  localparam logic [63:0] W1_PCIE = 64'h0000_0000_C000_0000;

  initial begin
    logic [31:0] rd;
    axi_wr_t     t;
    bresp_t      b;
    seg_t        exp[$];
    logic [31:0] cnt_b0, cnt_mwr0;

    fc_cplh_limit = 8'd0; fc_cpld_limit = 12'd0;
    fc_inf = 6'b110000;   // RC advertises infinite completion credits

    repeat (5) @(posedge clk);
    rst_n = 1'b1;
    repeat (5) @(posedge clk);

    // ---------------- 1. Register reset values ----------------
    $display("[%0t] --- Test 1: APB register reset values", $time);
    apb_check(REG_ID,           BRIDGE_ID);
    apb_check(REG_VERSION,      BRIDGE_VERSION);
    apb_check(REG_CTRL,         32'h0);
    apb_check(REG_STATUS,       32'h0000_0300);           // link down, OB_IDLE, IB_IDLE
    apb_check(REG_INT_STATUS,   32'h0);
    apb_check(REG_IB_ERR_RDATA, 32'hFFFF_FFFF);
    apb_check(REG_IB_AXI_ATTR,  32'h0000_0002);
    apb_check(REG_ATU_BASE + ATU_AXI_LIMIT, 32'h0000_0FFF);
    apb_check(12'h0FC, 32'h0);                            // undefined offset
    // byte strobes: only byte 1 of INT_ENABLE written
    apb_write(REG_INT_ENABLE, 32'hFFFF_FFFF, 4'b0010);
    apb_check(REG_INT_ENABLE, 32'h0000_FF00);
    apb_write(REG_IB_BASE, 32'hFFFF_FFFF);
    apb_check(REG_IB_BASE, 32'hFFFF_F000);                // low BAR0_SIZE_LOG2 bits RO 0
    apb_write(REG_IB_BASE, 32'h0);

    // ---------------- 2. Link up + enumeration ----------------
    $display("[%0t] --- Test 2: link up, enumeration (BAR0, MSE/BME, MPS=128B)", $time);
    link_up = 1'b1;
    repeat (5) @(posedge clk);
    cfg_rd(10'd0, rd);
    check(rd == 32'hC0DE_1D0F, $sformatf("Vendor/Device ID %h", rd));
    cfg_wr(10'd4, 32'hF000_0000);
    cfg_wr(10'd1, 32'h0000_0006);   // MSE | BME
    set_mps(3'd0);
    apb_check(REG_STATUS, 32'h0100_0307, 32'hFFFF_FF77);  // completer id 01:00.0, BME, MSE, LINK_UP, MPS 0
    apb_check(REG_INT_STATUS, 32'h1 << INT_LINK_UP);

    // ---------------- 3. APB setup ----------------
    $display("[%0t] --- Test 3: ATU windows, INT_ENABLE, OB_EN", $time);
    atu_set(0, W0_AXI, 32'h8FFF_F000, W0_PCIE);
    atu_set(1, W1_AXI, 32'h4000_F000, W1_PCIE);
    apb_check(REG_ATU_BASE + ATU_AXI_BASE,     W0_AXI);
    apb_check(REG_ATU_BASE + ATU_AXI_LIMIT,    32'h8FFF_FFFF);
    apb_check(REG_ATU_BASE + ATU_PCIE_BASE_HI, 32'h1);
    apb_check(REG_ATU_BASE + ATU_PCIE_BASE_LO, 32'h2000_0000);
    apb_check(REG_ATU_BASE + ATU_CTRL,         32'h1);
    apb_write(REG_INT_STATUS, 32'hFFFF_FFFF);             // W1C
    apb_check(REG_INT_STATUS, 32'h0);
    apb_write(REG_INT_ENABLE, 32'h003F_FFFF);
    apb_write(REG_CTRL, 32'h0000_0001);                   // OB_EN
    apb_check(REG_CTRL, 32'h0000_0001);
    check(irq == 1'b0, "irq low after INT_STATUS clear");
    apb_read(REG_CNT_OB_WR_BURST, cnt_b0);
    apb_read(REG_CNT_OB_MWR, cnt_mwr0);

    // ---------------- 4. Example of 5.6: one burst -> 5 MWr ----------------
    $display("[%0t] --- Test 4: AWADDR 0x80001E02, 60 beats, sparse WSTRB -> 5 MWr (5.6)", $time);
    t = mk_wr(8'd5, 32'h8000_1E02, 59);
    t.strb[0]  = 4'b1100;
    t.strb[40] = 4'b0000;
    t.strb[50] = 4'b0101;
    t.strb[59] = 4'b0011;
    ref_wr_segs(t, W0_PCIE + 64'h1E02, 32, exp);
    // the expected list must be the table of the specification
    check(exp.size() == 5, $sformatf("reference model: %0d segments", exp.size()));
    if (exp.size() == 5) begin
      check(exp[0].addr == 64'h1_2000_1E00 && exp[0].len == 32 && exp[0].fbe == 4'b1100 && exp[0].lbe == 4'hF, "ref A");
      check(exp[1].addr == 64'h1_2000_1E80 && exp[1].len == 8  && exp[1].fbe == 4'hF    && exp[1].lbe == 4'hF, "ref B");
      check(exp[2].addr == 64'h1_2000_1EA4 && exp[2].len == 9  && exp[2].fbe == 4'hF    && exp[2].lbe == 4'hF, "ref C");
      check(exp[3].addr == 64'h1_2000_1EC8 && exp[3].len == 1  && exp[3].fbe == 4'b0101 && exp[3].lbe == 4'h0, "ref D");
      check(exp[4].addr == 64'h1_2000_1ECC && exp[4].len == 9  && exp[4].fbe == 4'hF    && exp[4].lbe == 4'b0011, "ref E");
    end
    wr_burst_check(t, W0_PCIE + 64'h1E02, 32, "5.6 example");

    // ---------------- 5. MPS = 256B, 3DW, W before AW ----------------
    $display("[%0t] --- Test 5: MPS=256B, 100-beat burst to a 32-bit target, W before AW", $time);
    set_mps(3'd1);
    t = mk_wr(8'd7, W1_AXI + 32'h0100, 99);
    wr_burst_check(t, W1_PCIE + 64'h0100, 64, "MPS 256B", 12);
    t = mk_wr(8'd8, W1_AXI + 32'h0F00, 63);               // ends exactly at the 4KB boundary
    t.strb[0] = 4'b0010;                                   // SPARSE first beat
    t.strb[1] = 4'b1110;                                   // HEAD
    t.strb[63] = 4'b0111;                                  // TAIL last beat
    wr_burst_check(t, W1_PCIE + 64'h0F00, 64, "4KB end, SPARSE/HEAD/TAIL", -3);

    // ---------------- 6. Single-beat narrow, unaligned, HEAD at last beat ----------------
    $display("[%0t] --- Test 6: narrow / unaligned single beats, two closures in one beat", $time);
    t = mk_wr(8'd9, W0_AXI + 32'h2003, 0, 3'd0);           // byte write to lane 3
    t.strb[0] = 4'b1111;                                   // lanes outside the mask are illegal
    wr_burst_check(t, W0_PCIE + 64'h2003, 64, "narrow byte (masked strobe)");
    begin
      // the out-of-lane strobe is an AXI protocol error: OB_AXI_PROTO
      apb_read(REG_INT_STATUS, rd);
      check(rd[INT_OB_AXI_PROTO], "OB_AXI_PROTO set by strobe outside the legal lanes");
      check(irq == 1'b1, "irq follows INT_STATUS & INT_ENABLE");
      apb_write(REG_INT_STATUS, 32'h1 << INT_OB_AXI_PROTO);
      apb_check(REG_INT_STATUS, 32'h0);
      check(irq == 1'b0, "irq released by W1C");
    end
    t = mk_wr(8'd10, W0_AXI + 32'h2101, 0, 3'd1);          // halfword at offset 1 -> lanes 1
    t.strb[0] = 4'b0010;
    wr_burst_check(t, W0_PCIE + 64'h2101, 64, "narrow halfword unaligned");
    t = mk_wr(8'd11, W0_AXI + 32'h2201, 3);                // unaligned INCR, sparse subset first
    t.strb[0] = 4'b0110;
    t.strb[3] = 4'b1100;                                   // HEAD at the last beat (2 closures)
    wr_burst_check(t, W0_PCIE + 64'h2201, 64, "unaligned + HEAD last");
    t = mk_wr(8'd12, W0_AXI + 32'h2300, 5);
    t.strb[2] = 4'b1001;                                   // SPARSE in the middle (2 closures)
    t.strb[5] = 4'b0000;                                   // ZERO last beat closes the open segment
    wr_burst_check(t, W0_PCIE + 64'h2300, 64, "SPARSE middle + ZERO last");

    // ---------------- 7. All-zero strobes ----------------
    $display("[%0t] --- Test 7: burst with all strobes 0 -> OKAY, no TLP", $time);
    t = mk_wr(8'd13, W0_AXI + 32'h3000, 7);
    foreach (t.strb[k]) t.strb[k] = 4'h0;
    wr_burst_check(t, W0_PCIE + 64'h3000, 64, "all ZERO");

    // ---------------- 8. Back-to-back bursts (B not awaited) ----------------
    $display("[%0t] --- Test 8: 4 bursts back to back, B and MWr in AW order", $time);
    begin
      axi_wr_t ts[4];
      seg_t    all[$];
      w_gap_max = 0;
      for (int i = 0; i < 4; i++) begin
        seg_t q[$];
        ts[i] = mk_wr(8'(20 + i), W1_AXI + 32'h4000 + 32'(i * 32'h200), 2 + i * 30);
        if (i == 1) ts[i].strb[5] = 4'b0000;
        ref_wr_segs(ts[i], W1_PCIE + 64'h4000 + 64'(i * 32'h200), 64, q);
        ref_wr_mem(ts[i], W1_PCIE + 64'h4000 + 64'(i * 32'h200));
        foreach (q[j]) all.push_back(q[j]);
      end
      for (int i = 0; i < 4; i++) axi_write_issue(ts[i]);
      for (int i = 0; i < 4; i++) begin
        wait_b(b);
        check(b.id == ts[i].id && b.resp == AXI_RESP_OKAY,
              $sformatf("b2b: B%0d id %0d resp %0d", i, b.id, b.resp));
      end
      check_mwr(all, "b2b");
      check_host_mem("b2b");
      w_gap_max = 2;
    end

    // ---------------- 9. Counters ----------------
    $display("[%0t] --- Test 9: counters", $time);
    apb_check(REG_CNT_OB_WR_BURST, cnt_b0 + 32'd12);       // tests 4-8
    begin
      logic [31:0] n;
      apb_read(REG_CNT_OB_MWR, n);
      check(n - cnt_mwr0 == 32'(5 + 2 + 2 + 1 + 1 + 3 + 3 + 0 + 6),
            $sformatf("CNT_OB_MWR delta %0d", n - cnt_mwr0));
    end
    apb_check(REG_CNT_ERR, 32'd0);
    apb_write(REG_CTRL, 32'h8000_0001);                    // CNT_CLR (W1S), keep OB_EN
    apb_check(REG_CNT_OB_WR_BURST, 32'd0);
    apb_check(REG_CNT_OB_MWR, 32'd0);
    apb_check(REG_CTRL, 32'h0000_0001);                    // CNT_CLR reads 0

    // ---------------- 10. ATU miss -> DECERR ----------------
    $display("[%0t] --- Test 10: ATU miss -> DECERR, no TLP, OB_ERR_*", $time);
    t = mk_wr(8'h5A, 32'h2000_0040, 3);
    axi_write_issue(t);
    wait_b(b);
    check(b.id == 8'h5A && b.resp == AXI_RESP_DECERR, $sformatf("ATU miss: B id %0h resp %0d", b.id, b.resp));
    exp.delete();
    check_mwr(exp, "ATU miss");
    apb_check(REG_INT_STATUS, 32'h1 << INT_OB_WR_ATU_MISS);
    apb_check(REG_OB_ERR_ADDR, 32'h2000_0040);
    apb_check(REG_OB_ERR_INFO, {8'h0, 16'h005A, OB_ERR_ATU_MISS, 2'b00, 1'b1, 1'b1});
    // a second error does not overwrite the record while VALID = 1
    t = mk_wr(8'h33, 32'h8000_4000, 1, 3'd2, AXI_BURST_FIXED);
    axi_write_issue(t);
    wait_b(b);
    check(b.id == 8'h33 && b.resp == AXI_RESP_SLVERR, $sformatf("FIXED: B id %0h resp %0d", b.id, b.resp));
    check_mwr(exp, "FIXED");
    apb_check(REG_OB_ERR_ADDR, 32'h2000_0040);
    apb_check(REG_INT_STATUS, (32'h1 << INT_OB_WR_ATU_MISS) | (32'h1 << INT_OB_UNSUP));
    apb_write(REG_OB_ERR_INFO, 32'h1);                     // unlock
    apb_check(REG_OB_ERR_INFO, 32'h0, 32'h1);
    apb_write(REG_INT_STATUS, 32'hFFFF_FFFF);

    // ---------------- 11. Other rejections ----------------
    $display("[%0t] --- Test 11: unsupported bursts, OB_EN=0, BME=0, link down", $time);
    t = mk_wr(8'h40, 32'h8000_5000, 3, 3'd0);              // multi-beat narrow
    axi_write_issue(t);
    wait_b(b);
    check(b.resp == AXI_RESP_SLVERR, "multi-beat narrow -> SLVERR");
    t = mk_wr(8'h41, 32'h8000_5FF8, 3);                    // crosses 4KB (AXI violation)
    axi_write_issue(t);
    wait_b(b);
    check(b.resp == AXI_RESP_SLVERR, "4KB crossing -> SLVERR");
    t = mk_wr(8'h42, 32'h8000_5FF2, 3);                    // legal: last byte at 0xFFF (4.2)
    t.strb[0] = 4'b1100;                                   // only lanes 2-3 are legal in beat 0
    wr_burst_check(t, W0_PCIE + 64'h5FF2, 64, "0xFF2 len 3 (legal)");
    apb_check(REG_INT_STATUS, 32'h1 << INT_OB_UNSUP);
    apb_write(REG_CTRL, 32'h0);                            // OB_EN = 0
    t = mk_wr(8'h43, 32'h8000_6000, 0);
    axi_write_issue(t);
    wait_b(b);
    check(b.resp == AXI_RESP_SLVERR, "OB_EN=0 -> SLVERR");
    apb_write(REG_CTRL, 32'h1);
    exp.delete();
    check_mwr(exp, "rejected bursts");
    apb_write(REG_INT_STATUS, 32'hFFFF_FFFF);
    apb_write(REG_OB_ERR_INFO, 32'h1);

    cfg_wr(10'd1, 32'h0000_0002);                          // BME = 0
    t = mk_wr(8'h44, 32'h8000_6000, 40);
    axi_write_issue(t);
    wait_b(b);
    check(b.resp == AXI_RESP_SLVERR, "BME=0 -> SLVERR");
    check_mwr(exp, "BME=0");
    apb_check(REG_INT_STATUS, 32'h1 << INT_OB_WR_NOT_READY);
    apb_check(REG_OB_ERR_INFO, {8'h0, 16'h0044, OB_ERR_NOT_READY, 2'b00, 1'b1, 1'b1});
    apb_check(REG_OB_ERR_ADDR, 32'h8000_6000);
    cfg_wr(10'd1, 32'h0000_0006);                          // BME = 1
    apb_write(REG_INT_STATUS, 32'hFFFF_FFFF);
    apb_write(REG_OB_ERR_INFO, 32'h1);

    link_up = 1'b0;
    repeat (3) @(posedge clk);
    t = mk_wr(8'h45, 32'h8000_7000, 3);
    axi_write_issue(t);
    wait_b(b);
    check(b.resp == AXI_RESP_SLVERR, "link down -> SLVERR (no hang)");
    link_up = 1'b1;
    repeat (5) @(posedge clk);
    check_mwr(exp, "link down");
    apb_check(REG_INT_STATUS, (32'h1 << INT_OB_WR_NOT_READY) | (32'h1 << INT_LINK_DOWN) |
                              (32'h1 << INT_LINK_UP));
    apb_write(REG_INT_STATUS, 32'hFFFF_FFFF);
    apb_write(REG_OB_ERR_INFO, 32'h1);

    // link recovers without software action
    t = mk_wr(8'h46, 32'h8000_7000, 20);
    wr_burst_check(t, W0_PCIE + 64'h7000, 64, "after link up");
    apb_check(REG_CNT_ERR, 32'd7);                         // DECERR + 6 SLVERR B since the clear

    // ---------------- 12. Link pulse during a multi-segment burst ----------------
    $display("[%0t] --- Test 12: link drops during segment payload, back up before the next header", $time);
    begin
      automatic int to = 0;
      w_gap_max = 0;
      t = mk_wr(8'h60, 32'h8000_9000, 255);                // 4 segments of 64 DW
      fork
        axi_write_issue(t);
        begin
          // first MWr header accepted by the TL -> pulse link_up while its payload is sent
          while (!(dut.req_valid && dut.req_ready && dut.req_wr) && to < 5000) begin
            @(posedge clk); to++;
          end
          repeat (3) @(posedge clk);
          link_up = 1'b0;
          repeat (2) @(posedge clk);
          link_up = 1'b1;
        end
      join
      wait_b(b);
      check(b.id == 8'h60 && b.resp == AXI_RESP_SLVERR,
            $sformatf("link pulse: B id %0h resp %0d, expected SLVERR (link_fell)", b.id, b.resp));
      repeat (500) @(posedge clk);
      check(mwr_log.size() < 4, $sformatf("link pulse: %0d MWr reached the link, later segments must be dropped",
                                          mwr_log.size()));
      while (mwr_log.size() > 0) void'(mwr_log.pop_front());
      apb_check(REG_INT_STATUS, (32'h1 << INT_OB_WR_NOT_READY) | (32'h1 << INT_LINK_DOWN) |
                                (32'h1 << INT_LINK_UP));
      apb_write(REG_INT_STATUS, 32'hFFFF_FFFF);
      apb_write(REG_OB_ERR_INFO, 32'h1);
      // header / payload alignment in the TL is intact afterwards
      t = mk_wr(8'h61, 32'h8000_A000, 100);
      t.strb[30] = 4'b1010;
      wr_burst_check(t, W0_PCIE + 64'hA000, 64, "after link pulse");
      w_gap_max = 2;
    end

    // ---------------- 13. Back-pressure: TL stalled by flow control ----------------
    $display("[%0t] --- Test 13: no posted credits -> W buffer / segment queue full -> WREADY low", $time);
    set_mps(3'd0);
    begin
      axi_wr_t ts[3];
      seg_t    all[$];
      automatic int low_run = 0, max_low = 0;
      ts[0] = mk_wr(8'h70, 32'h8000_B000, 255);            // fills the W buffer (8 x 32 DW)
      ts[1] = mk_wr(8'h71, 32'h8000_C000, 40);             // many small segments
      for (int k = 0; k <= 40; k += 3) ts[1].strb[k] = 4'b0110;
      ts[2] = mk_wr(8'h72, 32'h4000_D000, 9);
      for (int i = 0; i < 3; i++) begin
        seg_t q[$];
        logic [63:0] pa;
        case (i)
          0:       pa = W0_PCIE + 64'hB000;
          1:       pa = W0_PCIE + 64'hC000;
          default: pa = W1_PCIE + 64'hD000;
        endcase
        ref_wr_segs(ts[i], pa, 32, q);
        ref_wr_mem(ts[i], pa);
        foreach (q[j]) all.push_back(q[j]);
      end
      fc_win_ph = 0;
      w_gap_max = 0;
      fork
        for (int i = 0; i < 3; i++) axi_write_issue(ts[i]);
      join_none
      repeat (3000) begin
        @(posedge clk);
        low_run = (s_axi_wvalid && !s_axi_wready) ? low_run + 1 : 0;
        if (low_run > max_low) max_low = low_run;
      end
      check(max_low > 1000, $sformatf("WREADY held low while the TL is stalled (%0d cycles)", max_low));
      apb_check(REG_STATUS, 32'h0, 32'h0000_0100);         // OB_IDLE = 0
      fc_win_ph = 16;
      wait fork;
      for (int i = 0; i < 3; i++) begin
        wait_b(b);
        check(b.id == ts[i].id && b.resp == AXI_RESP_OKAY,
              $sformatf("back-pressure: B%0d id %0h resp %0d", i, b.id, b.resp));
      end
      check_mwr(all, "back-pressure");
      check_host_mem("back-pressure");
      w_gap_max = 2;
    end

    // ---------------- 14. Outbound reads (automatic host) ----------------
    $display("[%0t] --- Test 14: outbound reads: MRRS split, unaligned, narrow, 3DW, ATU miss, unsupported", $time);
    begin
      logic [31:0] rb0, mrd0, cpl0;
      logic [1:0]  resp[$];
      logic [31:0] data[$];
      pkt_c        p;
      apb_read(REG_CNT_OB_RD_BURST, rb0);
      apb_read(REG_CNT_OB_MRD, mrd0);
      apb_read(REG_CNT_OB_CPL, cpl0);
      apb_write(REG_CTRL, 32'h0000_0001);                  // OB_EN, CTRL.MRRS = 0 (128B)
      while (mrd_log.size() > 0) void'(mrd_log.pop_front());
      rd_auto_check(8'h21, W0_AXI + 32'h2000, 7, W0_PCIE + 64'h2000, 3'd2, "rd 8 beats");
      // unaligned start, 41 beats -> MRd of 32 DW (First BE 1100) + 9 DW
      rd_auto_check(8'h22, W0_AXI + 32'h3002, 40, W0_PCIE + 64'h3002, 3'd2, "rd unaligned 41 beats");
      // single-beat narrow (byte 3) -> 1-DW MRd, First BE 1000
      rd_auto_check(8'h23, W0_AXI + 32'h3103, 0, W0_PCIE + 64'h3103, 3'd0, "rd narrow byte");
      // 3DW target, 64 beats, CTRL.MRRS = 1 (256B) -> 1 MRd
      apb_write(REG_CTRL, 32'h0000_0101);
      rd_auto_check(8'h24, W1_AXI + 32'h0500, 63, W1_PCIE + 64'h0500, 3'd2, "rd MRRS 256B");
      apb_write(REG_CTRL, 32'h0000_0001);
      // MRd on the link: 1 + 2 + 1 + 1
      check(mrd_log.size() == 5, $sformatf("rd: %0d MRd on the link, expected 5", mrd_log.size()));
      if (mrd_log.size() == 5) begin
        p = mrd_log[1];
        check(tlp_addr(p) == W0_PCIE + 64'h3000 && field_to_len(p.dw[0][9:0]) == 32 &&
              p.dw[1][3:0] == 4'b1100 && p.dw[1][7:4] == 4'hF, "unaligned read: first MRd");
        p = mrd_log[2];
        check(tlp_addr(p) == W0_PCIE + 64'h3080 && field_to_len(p.dw[0][9:0]) == 9 &&
              p.dw[1][3:0] == 4'hF && p.dw[1][7:4] == 4'hF, "unaligned read: second MRd");
        p = mrd_log[3];
        check(tlp_addr(p) == W0_PCIE + 64'h3100 && field_to_len(p.dw[0][9:0]) == 1 &&
              p.dw[1][3:0] == 4'b1000 && p.dw[1][7:4] == 4'h0, "narrow read: MRd First BE");
        p = mrd_log[4];
        check(p.dw[0][29] == 1'b0 && field_to_len(p.dw[0][9:0]) == 64, "MRRS 256B: one 3DW MRd of 64 DW");
      end
      while (mrd_log.size() > 0) void'(mrd_log.pop_front());

      // ATU miss -> arlen+1 beats DECERR, data 0, no MRd
      resp.delete(); data.delete();
      for (int k = 0; k < 4; k++) begin resp.push_back(AXI_RESP_DECERR); data.push_back(32'h0); end
      axi_ar(8'h5B, 32'h2000_0100, 3);
      check_rd(8'h5B, 3, resp, data, "rd ATU miss");
      apb_check(REG_INT_STATUS, 32'h1 << INT_OB_RD_ATU_MISS);
      apb_check(REG_OB_ERR_ADDR, 32'h2000_0100);
      apb_check(REG_OB_ERR_INFO, {8'h0, 16'h005B, OB_ERR_ATU_MISS, 2'b00, 1'b0, 1'b1});
      apb_write(REG_OB_ERR_INFO, 32'h1);
      // FIXED -> SLVERR (behind a good read: R stays in AR order)
      axi_ar(8'h25, W0_AXI + 32'h2000, 1);
      axi_ar(8'h26, W0_AXI + 32'h2000, 2, 3'd2, AXI_BURST_FIXED);
      resp.delete(); data.delete();
      for (int k = 0; k < 2; k++) begin resp.push_back(AXI_RESP_OKAY); data.push_back(host_rd(W0_PCIE + 64'h2000 + 64'(4 * k))); end
      check_rd(8'h25, 1, resp, data, "rd before FIXED");
      resp.delete(); data.delete();
      for (int k = 0; k < 3; k++) begin resp.push_back(AXI_RESP_SLVERR); data.push_back(32'h0); end
      check_rd(8'h26, 2, resp, data, "rd FIXED");
      check(mrd_log.size() == 1, $sformatf("rejected reads: %0d MRd, expected 1", mrd_log.size()));
      while (mrd_log.size() > 0) void'(mrd_log.pop_front());
      apb_check(REG_INT_STATUS, (32'h1 << INT_OB_RD_ATU_MISS) | (32'h1 << INT_OB_UNSUP));
      apb_write(REG_INT_STATUS, 32'hFFFF_FFFF);
      apb_write(REG_OB_ERR_INFO, 32'h1);
      apb_check(REG_CNT_OB_RD_BURST, rb0 + 32'd7);
      apb_check(REG_CNT_OB_MRD, mrd0 + 32'd6);
      apb_check(REG_CNT_OB_CPL, cpl0 + 32'd7);                // the 64-DW read gets 2 CplD
    end

    // ---------------- 15. Split read, completions split and out of order (6.8) ----------------
    $display("[%0t] --- Test 15: 6.8 example: 48 beats -> 2 MRd, RCB-split completions, later segment first", $time);
    host_manual = 1'b1;
    r_ready_pct = 100;
    begin
      pkt_c        s0, s1;
      logic [31:0] d0[$], d1[$], part[$];
      logic [1:0]  resp[$];
      logic [31:0] data[$];
      logic [7:0]  tag0, tag1;
      fork axi_ar(8'd3, 32'h8000_2040, 47); join_none
      wait_mrd(2, "6.8");
      if (host_mrd_q.size() == 2) begin
        s0 = host_mrd_q.pop_front();
        s1 = host_mrd_q.pop_front();
        tag0 = s0.dw[1][15:8];
        tag1 = s1.dw[1][15:8];
        check(tlp_addr(s0) == 64'h1_2000_2040 && field_to_len(s0.dw[0][9:0]) == 32 && s0.dw[0][29] &&
              s0.dw[1][3:0] == 4'hF && s0.dw[1][7:4] == 4'hF, "6.8: MRd S0 (0x1_2000_2040, 32 DW, F/F)");
        check(tlp_addr(s1) == 64'h1_2000_20C0 && field_to_len(s1.dw[0][9:0]) == 16 &&
              s1.dw[1][3:0] == 4'hF && s1.dw[1][7:4] == 4'hF, "6.8: MRd S1 (0x1_2000_20C0, 16 DW, F/F)");
        check(tag0 != tag1, $sformatf("6.8: two different tags (%0d, %0d)", tag0, tag1));
        host_data(64'h1_2000_2040, 32, d0);
        host_data(64'h1_2000_20C0, 16, d1);
        // #1: Tag S0, 16 DW, Byte Count 128, Lower Address 0x40
        part.delete(); for (int i = 0; i < 16; i++) part.push_back(d0[i]);
        rx_q.push_back(mk_cpl(s0, CPL_SC, 13'd128, 7'h40, part));
        wait_r(16, "6.8 #1");
        // #2: Tag S1, 16 DW, Byte Count 64, Lower Address 0x40 -> R stalls (S0 beat 16 missing)
        rx_q.push_back(mk_cpl(s1, CPL_SC, 13'd64, 7'h40, d1));
        repeat (300) @(posedge clk);
        check(r_q.size() == 16, $sformatf("6.8: R must wait for S0 (%0d beats out)", r_q.size()));
        // #3: Tag S0, 16 DW, Byte Count 64, Lower Address 0x00
        part.delete(); for (int i = 16; i < 32; i++) part.push_back(d0[i]);
        rx_q.push_back(mk_cpl(s0, CPL_SC, 13'd64, 7'h00, part));
        for (int k = 0; k < 48; k++) begin
          resp.push_back(AXI_RESP_OKAY);
          data.push_back((k < 32) ? d0[k] : d1[k - 32]);
        end
        check_rd(8'd3, 47, resp, data, "6.8");
      end
    end
    apb_check(REG_INT_STATUS, 32'h0);

    // ---------------- 16. UR completion, lost completion, link down ----------------
    $display("[%0t] --- Test 16: UR completion -> DECERR, lost middle completion, link down during a read", $time);
    begin
      pkt_c        s0, s1;
      logic [31:0] d0[$], part[$];
      logic [1:0]  resp[$];
      logic [31:0] data[$];
      // (a) 2 segments, the second one gets UR (no data), before the first one's CplD
      fork axi_ar(8'd4, 32'h8000_2240, 47); join_none
      wait_mrd(2, "UR");
      if (host_mrd_q.size() == 2) begin
        s0 = host_mrd_q.pop_front();
        s1 = host_mrd_q.pop_front();
        host_data(64'h1_2000_2240, 32, d0);
        part.delete();
        rx_q.push_back(mk_cpl(s1, CPL_UR, 13'd64, 7'h40, part));
        rx_q.push_back(mk_cpl(s0, CPL_SC, 13'd128, 7'h40, d0));
        resp.delete(); data.delete();
        for (int k = 0; k < 48; k++) begin
          resp.push_back((k < 32) ? AXI_RESP_OKAY : AXI_RESP_DECERR);
          data.push_back((k < 32) ? d0[k] : 32'h0);
        end
        check_rd(8'd4, 47, resp, data, "UR");
      end
      apb_check(REG_INT_STATUS, 32'h1 << INT_OB_RD_UR);
      apb_check(REG_OB_ERR_INFO, {8'h0, 16'h0004, OB_ERR_UR, 2'b00, 1'b0, 1'b1});
      apb_check(REG_OB_ERR_ADDR, 32'h8000_22C0);            // start of the UR segment
      apb_write(REG_INT_STATUS, 32'hFFFF_FFFF);
      apb_write(REG_OB_ERR_INFO, 32'h1);

      // (b) one 32-DW segment; the first completion (16 DW) is lost, the last one
      //     arrives: Byte Count 64 != 128 expected -> nothing written, all SLVERR
      fork axi_ar(8'd5, 32'h8000_2400, 31); join_none
      wait_mrd(1, "lost cpl");
      if (host_mrd_q.size() == 1) begin
        s0 = host_mrd_q.pop_front();
        host_data(64'h1_2000_2440, 16, part);
        rx_q.push_back(mk_cpl(s0, CPL_SC, 13'd64, 7'h40, part));
        resp.delete(); data.delete();
        for (int k = 0; k < 32; k++) begin resp.push_back(AXI_RESP_SLVERR); data.push_back(32'h0); end
        check_rd(8'd5, 31, resp, data, "lost cpl");
      end
      apb_check(REG_INT_STATUS, 32'h1 << INT_OB_RD_CPL_ERR);
      apb_check(REG_OB_ERR_INFO, {8'h0, 16'h0005, OB_ERR_CPL_ERR, 2'b00, 1'b0, 1'b1});
      apb_write(REG_INT_STATUS, 32'hFFFF_FFFF);
      apb_write(REG_OB_ERR_INFO, 32'h1);

      // (c) MRd issued, link goes down before the completion -> all beats SLVERR
      fork axi_ar(8'd6, 32'h8000_2500, 3); join_none
      wait_mrd(1, "link down rd");
      repeat (10) @(posedge clk);
      link_up = 1'b0;
      repeat (3) @(posedge clk);
      link_up = 1'b1;
      host_mrd_q.delete();                                  // never answered
      resp.delete(); data.delete();
      for (int k = 0; k < 4; k++) begin resp.push_back(AXI_RESP_SLVERR); data.push_back(32'h0); end
      check_rd(8'd6, 3, resp, data, "link down rd");
      apb_check(REG_INT_STATUS, (32'h1 << INT_OB_RD_LINK_ABORT) | (32'h1 << INT_LINK_DOWN) |
                                (32'h1 << INT_LINK_UP));
      apb_check(REG_OB_ERR_INFO, {8'h0, 16'h0006, OB_ERR_LINK_ABORT, 2'b00, 1'b0, 1'b1});
      apb_write(REG_INT_STATUS, 32'hFFFF_FFFF);
      apb_write(REG_OB_ERR_INFO, 32'h1);
      apb_check(REG_CNT_ERR, 32'd13);                        // since test 9: 8 B + ATU, FIXED, UR, lost, link
    end

    // ---------------- 16b. Poisoned CplD, Completion Timeout ----------------
    $display("[%0t] --- Test 16b: poisoned CplD -> SLVERR with data; Completion Timeout after partial data", $time);
    begin
      pkt_c        s0, c;
      logic [31:0] d0[$], part[$];
      logic [1:0]  resp[$];
      logic [31:0] data[$];
      int          to;
      // (a) 16 DW: first CplD (8 DW) good, second (8 DW) poisoned
      fork axi_ar(8'd8, 32'h8000_2700, 15); join_none
      wait_mrd(1, "poison");
      if (host_mrd_q.size() == 1) begin
        s0 = host_mrd_q.pop_front();
        host_data(64'h1_2000_2700, 16, d0);
        part.delete(); for (int i = 0; i < 8; i++) part.push_back(d0[i]);
        rx_q.push_back(mk_cpl(s0, CPL_SC, 13'd64, 7'h00, part));
        part.delete(); for (int i = 8; i < 16; i++) part.push_back(d0[i]);
        c = mk_cpl(s0, CPL_SC, 13'd32, 7'h20, part);
        c.dw[0][14] = 1'b1;                                 // EP
        rx_q.push_back(c);
        resp.delete(); data.delete();
        for (int k = 0; k < 16; k++) begin
          resp.push_back((k < 8) ? AXI_RESP_OKAY : AXI_RESP_SLVERR);
          data.push_back(d0[k]);                            // poisoned data is still returned
        end
        check_rd(8'd8, 15, resp, data, "poison");
      end
      apb_check(REG_INT_STATUS, (32'h1 << INT_OB_RD_POISON) | (32'h1 << INT_TL_POISONED));
      apb_check(REG_OB_ERR_INFO, {8'h0, 16'h0008, OB_ERR_POISON, 2'b00, 1'b0, 1'b1});
      apb_write(REG_INT_STATUS, 32'hFFFF_FFFF);
      apb_write(REG_OB_ERR_INFO, 32'h1);
      exp_poison++;

      // (b) Device Control 2: timeout range 50-100 us. 32 DW read, only the first
      //     16 DW arrive: beats 0-15 OKAY (already sent), 16-31 SLVERR after cto_valid
      cfg_wr(10'd26, 32'h0000_0001);
      fork axi_ar(8'd9, 32'h8000_2800, 31); join_none
      wait_mrd(1, "CTO");
      if (host_mrd_q.size() == 1) begin
        s0 = host_mrd_q.pop_front();
        host_data(64'h1_2000_2800, 16, part);
        rx_q.push_back(mk_cpl(s0, CPL_SC, 13'd128, 7'h00, part));
        wait_r(16, "CTO first half");
        to = 0;
        while (r_q.size() < 32 && to < 200000) begin @(posedge clk); to++; end
        resp.delete(); data.delete();
        for (int k = 0; k < 32; k++) begin
          resp.push_back((k < 16) ? AXI_RESP_OKAY : AXI_RESP_SLVERR);
          data.push_back((k < 16) ? part[k] : 32'h0);
        end
        check_rd(8'd9, 31, resp, data, "CTO");
      end
      apb_check(REG_INT_STATUS, (32'h1 << INT_OB_RD_CTO) | (32'h1 << INT_TL_CPL_TIMEOUT));
      apb_check(REG_OB_ERR_INFO, {8'h0, 16'h0009, OB_ERR_CTO, 2'b00, 1'b0, 1'b1});
      apb_check(REG_STATUS, 32'h0000_0100, 32'h0000_0100);   // segment freed (tag released by CTO)
      apb_write(REG_INT_STATUS, 32'hFFFF_FFFF);
      apb_write(REG_OB_ERR_INFO, 32'h1);
      cfg_wr(10'd26, 32'h0000_0000);
    end
    host_manual = 1'b0;
    r_ready_pct = 80;
    // reads work again after the link bounce
    rd_auto_check(8'h27, W0_AXI + 32'h2600, 20, W0_PCIE + 64'h2600, 3'd2, "rd after link bounce");
    while (mrd_log.size() > 0) void'(mrd_log.pop_front());

    // ---------------- 17. Inbound: BAR0 -> M_AXI ----------------
    $display("[%0t] --- Test 17: inbound MWr / MRd to BAR0 -> M_AXI, IB-1 ordering, BE, errors, IB_EN", $time);
    begin
      pkt_c        c;
      logic [31:0] d[$], none[$];
      logic [31:0] ib_wr0, ib_rd0;
      int          nwr0;
      apb_read(REG_CNT_IB_WR, ib_wr0);
      apb_read(REG_CNT_IB_RD, ib_rd0);
      apb_write(REG_IB_BASE, 32'h3000_0000);
      apb_write(REG_CTRL, 32'h0000_0003);                   // OB_EN | IB_EN
      apb_check(REG_STATUS, 32'h0000_0300, 32'h0000_0300);
      // (a) MWr of 4 DW and an MRd of the same DWs right behind it. The slave's AWREADY
      //     is slow and its B late: the MRd must read the new data (IB-1).
      slv_aw_pct  = 8;
      slv_b_delay = 30;
      m_b_t.delete(); m_ar_t.delete(); m_aw_a.delete(); m_ar_a.delete(); m_w_s.delete();
      nwr0 = n_m_axi_wr;
      for (int i = 0; i < 4; i++) d.push_back($urandom());
      rx_q.push_back(mk_mem(1'b1, 32'hF000_0100, 4, 4'hF, 4'hF, d));
      rx_q.push_back(mk_mem(1'b0, 32'hF000_0100, 4, 4'hF, 4'hF, none));
      wait_cpl(c);
      if (c != null) begin
        check(c.dw[1][15:13] == CPL_SC && field_to_len(c.dw[0][9:0]) == 4 && c.dw.size() == 7,
              "inbound read: CplD SC, 4 DW");
        for (int i = 0; i < 4 && i + 3 < c.dw.size(); i++)
          check(c.dw[3 + i] == d[i], $sformatf("inbound read DW%0d: %h, expected %h (written data)",
                                               i, c.dw[3 + i], d[i]));
      end
      check(m_aw_a.size() == 4 && m_ar_a.size() == 4, $sformatf("inbound: %0d AW, %0d AR (expected 4, 4)",
                                                                m_aw_a.size(), m_ar_a.size()));
      for (int i = 0; i < 4 && i < m_aw_a.size() && i < m_ar_a.size(); i++) begin
        check(m_aw_a[i] == 32'h3000_0100 + 32'(4 * i) && m_w_s[i] == 4'hF,
              $sformatf("inbound AW%0d address %h / WSTRB %b", i, m_aw_a[i], m_w_s[i]));
        check(m_ar_a[i] == 32'h3000_0100 + 32'(4 * i), $sformatf("inbound AR%0d address %h", i, m_ar_a[i]));
      end
      if (m_b_t.size() >= 4 && m_ar_t.size() >= 1)
        check(m_ar_t[0] > m_b_t[3], $sformatf("IB-1: first AR (cycle %0d) after the 4th B (cycle %0d)",
                                              m_ar_t[0], m_b_t[3]));
      else
        check(0, "IB-1: missing B / AR");
      slv_aw_pct  = 75;
      slv_b_delay = 0;

      // (b) partial BE, zero-length write (dropped), read back 2 DW
      d.delete(); d.push_back(32'hAABB_CCDD);
      rx_q.push_back(mk_mem(1'b1, 32'hF000_0200, 1, 4'b0010, 4'h0, d));
      d.delete(); d.push_back(32'h1111_1111);
      rx_q.push_back(mk_mem(1'b1, 32'hF000_0204, 1, 4'b0000, 4'h0, d));
      rx_q.push_back(mk_mem(1'b0, 32'hF000_0200, 2, 4'hF, 4'hF, none));
      wait_cpl(c);
      if (c != null && c.dw.size() == 5) begin
        check(c.dw[3] == {~8'h30, ~8'h00, 8'hCC, ~8'h00}, $sformatf("BE 0010 write: read %h", c.dw[3]));
        check(c.dw[4] == ~32'h3000_0204, $sformatf("zero-length write must not reach M_AXI: read %h", c.dw[4]));
      end else check(0, "inbound read (b): CplD with 2 DW");
      check(n_m_axi_wr - nwr0 == 5, $sformatf("M_AXI writes: %0d, expected 5", n_m_axi_wr - nwr0));
      check(m_w_s.size() == 5 && m_w_s[4] == 4'b0010, "M_AXI WSTRB = tgt_wr_be");

      // (c) M_AXI read error -> SC with IB_ERR_RDATA, IB_RD_ERR, IB_ERR_*
      slv_rd_err_addr = 32'h3000_0300;
      rx_q.push_back(mk_mem(1'b0, 32'hF000_0300, 2, 4'hF, 4'hF, none));
      wait_cpl(c);
      if (c != null && c.dw.size() == 5) begin
        check(c.dw[1][15:13] == CPL_SC, "M_AXI read error: Completion is SC");
        check(c.dw[3] == 32'hFFFF_FFFF, $sformatf("M_AXI read error: data %h = IB_ERR_RDATA", c.dw[3]));
        check(c.dw[4] == ~32'h3000_0304, "M_AXI read error: next DW unaffected");
      end else check(0, "inbound read (c): CplD with 2 DW");
      slv_rd_err_addr = 32'hFFFF_FFFF;
      apb_check(REG_INT_STATUS, 32'h1 << INT_IB_RD_ERR);
      apb_check(REG_IB_ERR_ADDR, 32'h3000_0300);
      apb_check(REG_IB_ERR_INFO, {26'h0, AXI_RESP_SLVERR, 2'b00, 1'b0, 1'b1});
      apb_write(REG_INT_STATUS, 32'hFFFF_FFFF);
      apb_write(REG_IB_ERR_INFO, 32'h1);

      // (d) IB_AXI_ATTR is driven on AxPROT / AxCACHE
      apb_write(REG_IB_AXI_ATTR, 32'h0000_00B5);
      ib_prot_exp = 3'b101; ib_cache_exp = 4'hB;
      d.delete(); d.push_back(32'h0BAD_F00D);
      rx_q.push_back(mk_mem(1'b1, 32'hF000_0400, 1, 4'hF, 4'h0, d));
      rx_q.push_back(mk_mem(1'b0, 32'hF000_0400, 1, 4'hF, 4'h0, none));
      wait_cpl(c);
      if (c != null && c.dw.size() == 4) check(c.dw[3] == 32'h0BAD_F00D, "IB_AXI_ATTR: read back");
      else check(0, "inbound read (d): CplD with 1 DW");
      apb_write(REG_IB_AXI_ATTR, 32'h0000_0002);
      ib_prot_exp = 3'b010; ib_cache_exp = 4'h0;

      // (e) IB_EN = 0: write dropped, read answered with IB_ERR_RDATA (programmable)
      apb_write(REG_CTRL, 32'h0000_0001);
      apb_write(REG_IB_ERR_RDATA, 32'hDEAD_BEEF);
      nwr0 = n_m_axi_wr;
      d.delete(); d.push_back(32'h2222_2222);
      rx_q.push_back(mk_mem(1'b1, 32'hF000_0100, 1, 4'hF, 4'h0, d));
      rx_q.push_back(mk_mem(1'b0, 32'hF000_0100, 2, 4'hF, 4'hF, none));
      wait_cpl(c);
      if (c != null && c.dw.size() == 5)
        check(c.dw[1][15:13] == CPL_SC && c.dw[3] == 32'hDEAD_BEEF && c.dw[4] == 32'hDEAD_BEEF,
              "IB_EN=0: SC with IB_ERR_RDATA");
      else check(0, "inbound read (e): CplD with 2 DW");
      repeat (50) @(posedge clk);
      check(n_m_axi_wr == nwr0, "IB_EN=0: no M_AXI write");
      apb_check(REG_INT_STATUS, 32'h1 << INT_IB_DISABLED);
      apb_write(REG_INT_STATUS, 32'hFFFF_FFFF);
      apb_write(REG_IB_ERR_RDATA, 32'hFFFF_FFFF);
      // M_AXI transactions: writes 4 + 1 + 1, reads 4 + 2 + 2 + 1
      apb_check(REG_CNT_IB_WR, ib_wr0 + 32'd6);
      apb_check(REG_CNT_IB_RD, ib_rd0 + 32'd9);
      apb_write(REG_CTRL, 32'h0000_0003);
      // the earlier write of (a) is still there (the IB_EN=0 write was dropped)
      rx_q.push_back(mk_mem(1'b0, 32'hF000_0100, 1, 4'hF, 4'h0, none));
      wait_cpl(c);
      if (c != null && c.dw.size() == 4) check(c.dw[3] == slv_rd(32'h3000_0100), "IB_EN=0 write was dropped");
      else check(0, "inbound read (f): CplD with 1 DW");
    end

    // ---------------- 18. Outbound and inbound at the same time ----------------
    $display("[%0t] --- Test 18: outbound reads / writes while the RC reads and writes BAR0", $time);
    begin
      pkt_c        c;
      logic [31:0] d[$], none[$];
      axi_wr_t     tw;
      bresp_t      bb;
      slv_b_delay = 5;
      for (int i = 0; i < 8; i++) d.push_back($urandom());
      tw = mk_wr(8'h7A, W0_AXI + 32'hE000, 63);
      fork
        begin
          rx_q.push_back(mk_mem(1'b1, 32'hF000_0800, 8, 4'hF, 4'hF, d));
          rx_q.push_back(mk_mem(1'b0, 32'hF000_0800, 8, 4'hF, 4'hF, none));
          wait_cpl(c);
          if (c != null && c.dw.size() == 11)
            for (int i = 0; i < 8; i++) check(c.dw[3 + i] == d[i], $sformatf("mixed: inbound DW%0d", i));
          else check(0, "mixed: inbound CplD with 8 DW");
        end
        rd_auto_check(8'h28, W0_AXI + 32'h2800, 99, W0_PCIE + 64'h2800, 3'd2, "mixed rd");
        wr_burst_check(tw, W0_PCIE + 64'hE000, 32, "mixed wr");
      join
      slv_b_delay = 0;
      while (mrd_log.size() > 0) void'(mrd_log.pop_front());
    end
    apb_check(REG_INT_STATUS, 32'h0);

    // ---------------- 19. Review regressions ----------------
    $display("[%0t] --- Test 19: inbound throughput, link down while an MRd is offered, stray B / R", $time);
    begin
      pkt_c        c;
      logic [31:0] d[$], none[$], st;
      logic [1:0]  resp[$];
      logic [31:0] data[$];
      real         cpd;
      int          hit0, n_try, to;
      apb_write(REG_IB_BASE, 32'h3000_0000);
      apb_write(REG_CTRL, 32'h0000_0003);
      while (tx_cpl_q.size() > 0) void'(tx_cpl_q.pop_front());
      // (a) 11.3: inbound reads (and writes with IB_WR_MAX >= 4) reach 1 DW / cycle
      //     with an always-ready slave: the AW / W / AR stage refills in the cycle
      //     it drains
      slv_fast = 1'b1; slv_aw_pct = 100; slv_b_delay = 0; tx_bp_en = 1'b0;
      repeat (10) @(posedge clk);
      m_b_t.delete(); m_ar_t.delete();
      for (int i = 0; i < 32; i++) d.push_back($urandom());
      rx_q.push_back(mk_mem(1'b1, 32'hF000_0400, 32, 4'hF, 4'hF, d));
      repeat (300) @(posedge clk);
      rx_q.push_back(mk_mem(1'b0, 32'hF000_0400, 32, 4'hF, 4'hF, none));
      wait_cpl(c);
      if (c != null && c.dw.size() == 35)
        for (int i = 0; i < 32; i++) check(c.dw[3 + i] == d[i], $sformatf("throughput: inbound DW%0d", i));
      else check(0, "throughput: inbound CplD with 32 DW");
      if (m_b_t.size() == 32 && m_ar_t.size() == 32) begin
        cpd = real'(m_ar_t[31] - m_ar_t[0]) / 31.0;
        $display("[%0t] inbound read : %0.2f cycles / DW", $time, cpd);
        check(cpd <= 1.2, $sformatf("inbound read throughput %0.2f cycles / DW (11.3: 1 DW / cycle)", cpd));
        cpd = real'(m_b_t[31] - m_b_t[0]) / 31.0;
        $display("[%0t] inbound write: %0.2f cycles / DW (IB_WR_MAX = %0d)", $time, cpd, IB_WR_MAX);
        if (IB_WR_MAX >= 4)
          check(cpd <= 1.2, $sformatf("inbound write throughput %0.2f cycles / DW with IB_WR_MAX = %0d", cpd, IB_WR_MAX));
        else
          check(cpd <= 3.2, $sformatf("inbound write throughput %0.2f cycles / DW with IB_WR_MAX = %0d", cpd, IB_WR_MAX));
      end else check(0, $sformatf("throughput: %0d B, %0d AR (expected 32, 32)", m_b_t.size(), m_ar_t.size()));
      slv_fast = 1'b0; slv_aw_pct = 75; tx_bp_en = 1'b1;

      // (b) link drops in the cycle ob_arb offers the MRd: the segment existed at the
      //     falling edge, so only OB_RD_LINK_ABORT (RD-6), not OB_RD_NOT_READY too
      host_manual = 1'b1;
      apb_write(REG_INT_STATUS, 32'hFFFF_FFFF);
      apb_write(REG_OB_ERR_INFO, 32'h1);
      hit0  = n_ld_rej;
      n_try = 0;
      while (n_ld_rej == hit0 && n_try < 12) begin
        fork axi_ar(8'h61, W0_AXI + 32'h3000, 3); join_none
        to = 0;
        while (!dut.rs_valid && to < 2000) begin @(posedge clk); to++; end
        repeat (n_try % 3) @(posedge clk);
        link_up = 1'b0;
        repeat (3) @(posedge clk);
        link_up = 1'b1;
        resp.delete(); data.delete();
        for (int k = 0; k < 4; k++) begin resp.push_back(AXI_RESP_SLVERR); data.push_back(32'h0); end
        check_rd(8'h61, 3, resp, data, "link down at MRd offer");
        repeat (20) @(posedge clk);
        host_mrd_q.delete();                                  // never answered
        while (mrd_log.size() > 0) void'(mrd_log.pop_front());
        apb_read(REG_INT_STATUS, st);
        if (n_ld_rej != hit0)
          check(st[INT_OB_RD_LINK_ABORT] && !st[INT_OB_RD_NOT_READY],
                $sformatf("link down while the MRd is offered: INT_STATUS %h (LINK_ABORT only, RD-6)", st));
        else
          check(st[INT_OB_RD_LINK_ABORT] || st[INT_OB_RD_NOT_READY],
                $sformatf("link down around the MRd: INT_STATUS %h", st));
        apb_write(REG_INT_STATUS, 32'hFFFF_FFFF);
        apb_write(REG_OB_ERR_INFO, 32'h1);
        n_try++;
      end
      check(n_ld_rej != hit0, "scenario not reached: link-down edge in the cycle of an MRd offer");
      host_manual = 1'b0;

      // (c) one B on M_AXI with no write outstanding (slave protocol error, or a
      //     late B after a bridge-only reset): ignored, inbound writes keep working
      to = 0;
      while (!dut.u_ib.idle && to < 1000) begin @(posedge clk); to++; end
      inj_b = 1'b1;
      repeat (5) @(posedge clk);
      d.delete(); d.push_back(32'h1234_5678);
      rx_q.push_back(mk_mem(1'b1, 32'hF000_0500, 1, 4'hF, 4'h0, d));
      rx_q.push_back(mk_mem(1'b0, 32'hF000_0500, 1, 4'hF, 4'h0, none));
      wait_cpl(c);
      if (c != null && c.dw.size() == 4) check(c.dw[3] == 32'h1234_5678, "stray B: inbound write / read after it");
      else check(0, "stray B: inbound read CplD with 1 DW");

      // (d) one R on M_AXI while the AR of a real read is still waiting for ARREADY:
      //     ignored, the read returns the slave's data
      slv_ar_hold = 1'b1;
      rx_q.push_back(mk_mem(1'b0, 32'hF000_0504, 1, 4'hF, 4'h0, none));
      to = 0;
      while (!m_axi_arvalid && to < 1000) begin @(posedge clk); to++; end
      inj_r = 1'b1;
      repeat (5) @(posedge clk);
      slv_ar_hold = 1'b0;
      wait_cpl(c);
      if (c != null && c.dw.size() == 4)
        check(c.dw[3] == slv_rd(32'h3000_0504), $sformatf("stray R: inbound read returned %h, expected %h",
                                                           c.dw[3], slv_rd(32'h3000_0504)));
      else check(0, "stray R: inbound read CplD with 1 DW");
      repeat (20) @(posedge clk);
      apb_check(REG_INT_STATUS, 32'h0);
    end

    // ---------------- end ----------------
    repeat (100) @(posedge clk);
    apb_check(REG_STATUS, 32'h0000_0300, 32'h0000_0300);   // OB_IDLE, IB_IDLE
    apb_check(REG_INT_STATUS, 32'h0);
    check(b_q.size() == 0, "no extra B");
    check(r_q.size() == 0, "no extra R");
    check(n_malformed == 0 && n_ur == 0 && n_unexp == 0 && n_poison == exp_poison, "no unexpected TL errors");
    check(pcie_axi_sva_pkg::n_fail == 0, $sformatf("%0d assertion failure(s)", pcie_axi_sva_pkg::n_fail));

    $display("==========================================================");
    $display(" AXI SMOKE TEST %s : %0d checks, %0d errors", (errors == 0) ? "PASSED" : "FAILED", checks, errors);
    $display("==========================================================");
    $finish;
  end

  initial begin
    #5_000_000;
    $display("GLOBAL TIMEOUT");
    $display(" AXI SMOKE TEST FAILED : timeout");
    $finish;
  end

`ifdef DUMP_VCD
  initial begin
    $dumpfile("tb_axi_smoke.vcd");
    $dumpvars(0, tb_axi_smoke);
  end
`endif

endmodule
