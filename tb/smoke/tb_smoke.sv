// =============================================================================
// tb_smoke.sv
// Directed smoke test (no UVM). Runs on Verilator (--binary --timing) / VCS.
// Contains a tiny Root-Complex model: host memory, CplD generation and a
// target-side memory with random read latency.
// =============================================================================
`timescale 1ns/1ps
module tb_smoke;
  import pcie_tl_pkg::*;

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

  logic        req_valid, req_ready, req_wr;
  logic [63:0] req_addr;
  logic [10:0] req_len;
  logic [3:0]  req_first_be, req_last_be;
  logic [4:0]  req_tag;
  logic        wd_valid, wd_ready, wd_last;
  logic [31:0] wd_data;
  logic        cpl_valid, cpl_ready, cpl_sop, cpl_eop, cpl_last;
  logic [31:0] cpl_data;
  logic [4:0]  cpl_tag;
  logic [2:0]  cpl_status;
  logic [12:0] cpl_byte_count;
  logic [6:0]  cpl_lower_addr;
  logic        cpl_poisoned, err_poisoned;
  logic        cto_valid, err_cpl_timeout;
  logic [4:0]  cto_tag;
  int          n_cto = 0;
  always @(posedge clk) if (cto_valid === 1'b1) n_cto++;

  logic        tgt_wr_valid, tgt_wr_ready, tgt_rd_valid, tgt_rd_ready, tgt_rdata_valid;
  logic [31:0] tgt_wr_addr, tgt_wr_data, tgt_rd_addr, tgt_rdata;
  logic [3:0]  tgt_wr_be;

  logic        cfg_mem_en, cfg_bus_master_en, err_malformed, err_ur, err_unexp_cpl;
  logic [15:0] cfg_completer_id;
  logic [2:0]  cfg_mps;

  pcie_tl_top dut (.*);

  // ---------------------------------------------------------------------------
  // Scoreboard counters
  // ---------------------------------------------------------------------------
  int errors = 0;
  int checks = 0;
  int n_malformed = 0, n_ur = 0;

  task automatic check(input bit cond, input string msg);
    checks++;
    if (!cond) begin
      errors++;
      $display("[%0t] ERROR: %s", $time, msg);
    end
  endtask

  always @(posedge clk) begin
    if (err_malformed) n_malformed++;
    if (err_ur)        n_ur++;
  end

  // ---------------------------------------------------------------------------
  // Packet container
  // ---------------------------------------------------------------------------
  class pkt_c;
    logic [31:0] dw[$];
  endclass

  // ---------------------------------------------------------------------------
  // RX driver (link -> DUT). Single process, fed by rx_q.
  // ---------------------------------------------------------------------------
  pkt_c rx_q[$];
  int   rc_p_sent = 0, rc_np_sent = 0;

  initial begin
    rx_valid = 0; rx_sop = 0; rx_eop = 0; rx_data = '0;
    forever begin
      @(posedge clk);
      if (rx_q.size() > 0) begin
        automatic pkt_c p = rx_q.pop_front();
        if (p.dw[0][28:24] == TYPE_MEM && p.dw[0][30]) rc_p_sent++;
        else if (p.dw[0][28:24] != TYPE_CPL)           rc_np_sent++;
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
  // TX monitor (DUT -> link) with random back-pressure
  // ---------------------------------------------------------------------------
  pkt_c tx_cpl_q[$];         // completions sent by the DUT (for the test thread)
  pkt_c tx_req_q[$];         // requests sent by the DUT (for the host model)
  pkt_c cur_tx;

  always @(posedge clk) begin
    tx_ready <= ($urandom_range(0, 3) != 0);
    if (tx_valid && tx_ready) begin
      if (tx_sop) cur_tx = new();
      cur_tx.dw.push_back(tx_data);
      if (tx_eop) begin
        if (cur_tx.dw[0][28:24] == TYPE_CPL) tx_cpl_q.push_back(cur_tx);
        else                                 tx_req_q.push_back(cur_tx);
      end
    end
  end

  // ---------------------------------------------------------------------------
  // Host (Root Complex) memory model: services DUT MWr / MRd
  // ---------------------------------------------------------------------------
  logic [31:0] host_mem [logic [63:0]];
  localparam logic [15:0] RC_ID = 16'h0000;

  function automatic logic [31:0] host_rd(input logic [63:0] a);
    if (host_mem.exists(a)) return host_mem[a];
    return {a[15:0], 16'hA5A5} ^ a[47:16];
  endfunction

  initial begin
    forever begin
      @(posedge clk);
      if (tx_req_q.size() > 0) begin
        automatic pkt_c p = tx_req_q.pop_front();
        automatic logic [2:0]  fmt  = p.dw[0][31:29];
        automatic logic [10:0] len  = field_to_len(p.dw[0][9:0]);
        automatic logic [63:0] addr = fmt[0] ? {p.dw[2], p.dw[3][31:2], 2'b00} : {32'h0, p.dw[2][31:2], 2'b00};
        automatic int          hl   = fmt[0] ? 4 : 3;
        automatic logic [3:0]  fbe  = p.dw[1][3:0];
        automatic logic [3:0]  lbe  = p.dw[1][7:4];
        if (fmt[1]) begin
          // MWr: byte-enable merge into host memory
          for (int i = 0; i < len; i++) begin
            automatic logic [3:0]  be  = (i == 0) ? fbe : ((i == len - 1) ? lbe : 4'hF);
            automatic logic [31:0] old = host_rd(addr + 64'(i * 4));
            for (int b = 0; b < 4; b++)
              if (be[b]) old[b*8 +: 8] = p.dw[hl + i][b*8 +: 8];
            host_mem[addr + 64'(i * 4)] = old;
          end
        end else begin
          // MRd: reply with a single CplD (host RCB not modelled)
          automatic pkt_c c = new();
          automatic logic [12:0] bc = calc_byte_count(len, fbe, lbe);
          c.dw.push_back({FMT_3DW_DATA, TYPE_CPL, 14'h0, len_to_field(len)});
          c.dw.push_back({RC_ID, CPL_SC, 1'b0, bc[11:0]});
          c.dw.push_back({p.dw[1][31:16], p.dw[1][15:8], 1'b0, addr[6:2], first_be_offset(fbe)});
          for (int i = 0; i < len; i++) c.dw.push_back(host_rd(addr + 64'(i * 4)));
          repeat ($urandom_range(5, 30)) @(posedge clk);
          rx_q.push_back(c);
        end
      end
    end
  end

  // ---------------------------------------------------------------------------
  // Target (BAR0) memory with random read latency
  // ---------------------------------------------------------------------------
  logic [31:0] tgt_mem [1024];
  logic [31:0] rd_pipe[$];
  int          rd_delay[$];

  initial for (int i = 0; i < 1024; i++) tgt_mem[i] = 32'hDEAD_0000 | i;

  always @(posedge clk) begin
    tgt_wr_ready <= ($urandom_range(0, 4) != 0);
    tgt_rd_ready <= ($urandom_range(0, 4) != 0);
    if (tgt_wr_valid && tgt_wr_ready) begin
      for (int b = 0; b < 4; b++)
        if (tgt_wr_be[b]) tgt_mem[tgt_wr_addr[11:2]][b*8 +: 8] <= tgt_wr_data[b*8 +: 8];
    end
    if (tgt_rd_valid && tgt_rd_ready) begin
      rd_pipe.push_back(tgt_mem[tgt_rd_addr[11:2]]);
      rd_delay.push_back($urandom_range(1, 6));
    end
    tgt_rdata_valid <= 1'b0;
    if (rd_delay.size() > 0) begin
      if (rd_delay[0] <= 1) begin
        tgt_rdata_valid <= 1'b1;
        tgt_rdata       <= rd_pipe.pop_front();
        void'(rd_delay.pop_front());
      end else begin
        rd_delay[0] = rd_delay[0] - 1;
      end
    end
  end

  // ---------------------------------------------------------------------------
  // Application completion sink
  // ---------------------------------------------------------------------------
  logic [31:0] app_cpl_data[$];
  int          app_cpl_last_cnt = 0;
  logic [2:0]  app_cpl_last_status;
  always @(posedge clk) begin
    cpl_ready <= ($urandom_range(0, 2) != 0);
    if (cpl_valid && cpl_ready) begin
      if (cpl_status == CPL_SC) app_cpl_data.push_back(cpl_data);
      if (cpl_last) begin
        app_cpl_last_cnt++;
        app_cpl_last_status = cpl_status;
      end
    end
  end

  // ---------------------------------------------------------------------------
  // TLP builders (RC -> DUT)
  // ---------------------------------------------------------------------------
  byte unsigned rc_tag = 0;

  function automatic pkt_c mk_cfg(input bit wr, input logic [9:0] regn, input logic [31:0] data,
                                  input logic [3:0] be, input logic [7:0] bus, input logic [4:0] dev);
    pkt_c p = new();
    p.dw.push_back({wr ? FMT_3DW_DATA : FMT_3DW_NODATA, TYPE_CFG0, 14'h0, 10'd1});
    p.dw.push_back({RC_ID, rc_tag, 4'h0, be});
    p.dw.push_back({bus, dev, 3'd0, 4'h0, regn, 2'b00});
    if (wr) p.dw.push_back(data);
    rc_tag++;
    return p;
  endfunction

  function automatic pkt_c mk_mem(input bit wr, input logic [63:0] addr, input int len,
                                  input logic [3:0] fbe, input logic [3:0] lbe,
                                  input logic [31:0] data[$]);
    pkt_c p = new();
    bit is64 = (addr[63:32] != 0);
    p.dw.push_back({1'b0, wr, is64, TYPE_MEM, 14'h0, len_to_field(11'(len))});
    p.dw.push_back({RC_ID, rc_tag, (len == 1) ? 4'h0 : lbe, fbe});
    if (is64) p.dw.push_back(addr[63:32]);
    p.dw.push_back({addr[31:2], 2'b00});
    if (wr) foreach (data[i]) p.dw.push_back(data[i]);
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
    rx_q.push_back(mk_cfg(0, regn, 0, 4'hF, 8'h01, 5'd0));
    wait_cpl(c);
    data = 'x;
    if (c != null) begin
      check(c.dw[0][31:29] == FMT_3DW_DATA, "CfgRd: expected CplD");
      check(c.dw[1][15:13] == CPL_SC,       "CfgRd: status SC");
      check(c.dw[1][11:0] == 12'd4,         "CfgRd: byte count 4");
      data = c.dw[3];
    end
  endtask

  task automatic cfg_wr(input logic [9:0] regn, input logic [31:0] data);
    pkt_c c;
    rx_q.push_back(mk_cfg(1, regn, data, 4'hF, 8'h01, 5'd0));
    wait_cpl(c);
    if (c != null) begin
      check(c.dw[0][31:29] == FMT_3DW_NODATA, "CfgWr: expected Cpl");
      check(c.dw[1][15:13] == CPL_SC,         "CfgWr: status SC");
    end
  endtask

  // RC memory read of the BAR; collects all split completions and checks them
  task automatic rc_mrd_check(input logic [31:0] addr, input int len, input logic [3:0] fbe,
                              input logic [3:0] lbe);
    logic [31:0] none[$];
    int          got = 0;
    logic [12:0] exp_bc = calc_byte_count(11'(len), fbe, (len == 1) ? 4'h0 : lbe);
    logic [31:0] cur = addr;
    rx_q.push_back(mk_mem(0, {32'h0, addr}, len, fbe, lbe, none));
    while (got < len) begin
      pkt_c c;
      int   clen;
      wait_cpl(c);
      if (c == null) return;
      clen = field_to_len(c.dw[0][9:0]);
      check(c.dw[1][15:13] == CPL_SC, "MRd: status SC");
      check(c.dw[1][11:0] == exp_bc[11:0], $sformatf("MRd: byte count exp %0d got %0d", exp_bc, c.dw[1][11:0]));
      check(c.dw[2][6:0] == ((got == 0) ? {cur[6:2], first_be_offset(fbe)} : {cur[6:2], 2'b00}),
            "MRd: lower address");
      check(clen <= 32, "MRd: completion larger than MPS");
      for (int i = 0; i < clen; i++)
        check(c.dw[3 + i] == tgt_mem[(cur[11:2] + i) % 1024],
              $sformatf("MRd data DW%0d exp %h got %h", got + i, tgt_mem[(cur[11:2] + i) % 1024], c.dw[3 + i]));
      exp_bc = exp_bc - 13'(clen * 4) + ((got == 0) ? 13'(first_be_offset(fbe)) : 13'd0);
      cur    = cur + clen * 4;
      got   += clen;
    end
  endtask

  // Application request helpers
  task automatic app_req(input bit wr, input logic [63:0] addr, input int len,
                         input logic [31:0] data[$], output logic [4:0] tag);
    @(posedge clk);
    req_valid    <= 1'b1;
    req_wr       <= wr;
    req_addr     <= addr;
    req_len      <= 11'(len);
    req_first_be <= 4'hF;
    req_last_be  <= 4'hF;
    @(posedge clk);
    while (!req_ready) @(posedge clk);
    tag = req_tag;
    req_valid <= 1'b0;
    if (wr) begin
      for (int i = 0; i < len; i++) begin
        wd_valid <= 1'b1;
        wd_data  <= data[i];
        wd_last  <= (i == len - 1);
        @(posedge clk);
        while (!wd_ready) @(posedge clk);
      end
      wd_valid <= 1'b0;
      wd_last  <= 1'b0;
    end
  endtask

  // ---------------------------------------------------------------------------
  // Main test
  // ---------------------------------------------------------------------------
  initial begin
    logic [31:0] rd;
    logic [31:0] d[$];
    logic [4:0]  tag;
    pkt_c        c;
    logic [31:0] none[$];

    req_valid = 0; req_wr = 0; req_addr = 0; req_len = 0; req_first_be = 0; req_last_be = 0;
    wd_valid = 0; wd_data = 0; wd_last = 0;
    fc_ph_limit = 8'd32; fc_pd_limit = 12'd256; fc_nph_limit = 8'd16; fc_npd_limit = 12'd16;
    fc_cplh_limit = 8'd0; fc_cpld_limit = 12'd0;
    fc_inf = 6'b110000;   // RC advertises infinite completion credits

    repeat (5) @(posedge clk);
    rst_n = 1'b1;
    repeat (5) @(posedge clk);
    link_up = 1'b1;
    repeat (5) @(posedge clk);

    // ---------------- 1. Enumeration ----------------
    $display("[%0t] --- Test 1: configuration / enumeration", $time);
    cfg_rd(10'd0, rd);
    check(rd == 32'hC0DE_1D0F, $sformatf("Vendor/Device ID %h", rd));
    check(cfg_completer_id == 16'h0000, $sformatf("completer id must only be captured by CfgWr (%h)", cfg_completer_id));
    cfg_wr(10'd4, 32'hFFFF_FFFF);
    check(cfg_completer_id == 16'h0100, "completer id captured from CfgWr");
    cfg_rd(10'd4, rd);
    check(rd == 32'hFFFF_F000, $sformatf("BAR0 sizing %h", rd));
    cfg_wr(10'd4, 32'hF000_0000);
    cfg_wr(10'd1, 32'h0000_0006);   // MSE | BME
    cfg_rd(10'd1, rd);
    check(rd[2:0] == 3'b110 && rd[20] == 1'b1, $sformatf("Command/Status %h", rd));
    cfg_rd(10'd16, rd);
    check(rd[7:0] == 8'h10, "PCIe capability ID");

    // ---------------- 2. RC MWr / MRd to BAR0 ----------------
    $display("[%0t] --- Test 2: RC memory write / read BAR0", $time);
    d = '{32'h1111_1111, 32'h2222_2222, 32'h3333_3333, 32'h4444_4444};
    rx_q.push_back(mk_mem(1, 64'hF000_0010, 4, 4'hF, 4'hF, d));
    repeat (100) @(posedge clk);
    check(tgt_mem[4] == 32'h1111_1111 && tgt_mem[7] == 32'h4444_4444, "MWr data in target memory");
    rc_mrd_check(32'hF000_0010, 4, 4'hF, 4'hF);

    // partial byte enables
    d = '{32'hAABB_CCDD, 32'h5566_7788};
    rx_q.push_back(mk_mem(1, 64'hF000_0100, 2, 4'b1100, 4'b0011, d));
    repeat (100) @(posedge clk);
    check(tgt_mem[64] == 32'hAABB_0040, $sformatf("BE first DW %h", tgt_mem[64]));
    check(tgt_mem[65] == 32'hDEAD_7788, $sformatf("BE last DW %h", tgt_mem[65]));
    rc_mrd_check(32'hF000_0100, 2, 4'b1100, 4'b0011);

    // ---------------- 3. Split completions ----------------
    $display("[%0t] --- Test 3: MRd 100 DW -> split completions on 128B boundaries", $time);
    rc_mrd_check(32'hF000_0044, 100, 4'b1110, 4'b0111);
    rc_mrd_check(32'hF000_0000, 1, 4'b0110, 4'h0);

    // ---------------- 4. Unsupported requests ----------------
    $display("[%0t] --- Test 4: unsupported requests", $time);
    rx_q.push_back(mk_mem(0, 64'h8000_0000, 1, 4'hF, 4'h0, none));
    wait_cpl(c);
    if (c != null) check(c.dw[1][15:13] == CPL_UR, "MRd outside BAR -> UR");
    rx_q.push_back(mk_mem(0, 64'h1_F000_0000, 1, 4'hF, 4'h0, none));
    wait_cpl(c);
    if (c != null) check(c.dw[1][15:13] == CPL_UR, "MRd 64-bit outside BAR -> UR");
    begin
      automatic int ur0 = n_ur;
      d = '{32'h1};
      rx_q.push_back(mk_mem(1, 64'h8000_0000, 1, 4'hF, 4'h0, d));
      repeat (50) @(posedge clk);
      check(n_ur == ur0 + 1, "MWr outside BAR -> err_ur");
    end

    // ---------------- 5. Malformed ----------------
    $display("[%0t] --- Test 5: malformed TLP (payload > MPS)", $time);
    begin
      automatic int m0 = n_malformed;
      d.delete();
      for (int i = 0; i < 40; i++) d.push_back(i);
      rx_q.push_back(mk_mem(1, 64'hF000_0000, 40, 4'hF, 4'hF, d));
      repeat (100) @(posedge clk);
      check(n_malformed == m0 + 1, "MWr > MPS -> malformed");
      check(tgt_mem[0] == 32'hDEAD_0000, "malformed MWr must not write");
    end

    // ---------------- 6. Application DMA ----------------
    $display("[%0t] --- Test 6: application MWr / MRd to host (64-bit)", $time);
    d.delete();
    for (int i = 0; i < 16; i++) d.push_back(32'hCAFE_0000 + i);
    app_req(1, 64'h1_0000_0000, 16, d, tag);
    repeat (200) @(posedge clk);
    for (int i = 0; i < 16; i++)
      check(host_rd(64'h1_0000_0000 + 64'(i * 4)) == 32'hCAFE_0000 + i, $sformatf("host DW%0d", i));

    app_cpl_data.delete();
    app_req(0, 64'h1_0000_0000, 16, none, tag);
    begin
      automatic int to = 0;
      while (app_cpl_last_cnt == 0 && to < 2000) begin @(posedge clk); to++; end
    end
    check(app_cpl_data.size() == 16, $sformatf("app completion size %0d", app_cpl_data.size()));
    foreach (app_cpl_data[i]) check(app_cpl_data[i] == 32'hCAFE_0000 + i, "app completion data");
    repeat (2) @(posedge clk);       // the tag is released by a non-blocking update of the same edge
    check(dut.tag_outstanding == 0, "tag released");

    // 32-bit address MRd with multiple outstanding tags
    app_cpl_last_cnt = 0;
    for (int k = 0; k < 4; k++) app_req(0, 64'h0000_2000 + 64'(k * 64), 8, none, tag);
    begin
      automatic int to = 0;
      while (app_cpl_last_cnt < 4 && to < 4000) begin @(posedge clk); to++; end
    end
    check(app_cpl_last_cnt == 4, "4 outstanding reads completed");

    // ---------------- 7. Flow control ----------------
    $display("[%0t] --- Test 7: partner flow-control blocking", $time);
    begin
      automatic logic [7:0] ph0 = fc_ph_cons;
      fc_ph_limit = fc_ph_cons + 8'd1;          // room for exactly one posted header
      d = '{32'h1, 32'h2};
      app_req(1, 64'h3000, 2, d, tag);
      app_req(1, 64'h3008, 2, d, tag);
      repeat (100) @(posedge clk);
      check(fc_ph_cons == ph0 + 8'd1, "second MWr must be blocked by PH credits");
      fc_ph_limit = fc_ph_limit + 8'd1;         // UpdateFC
      repeat (100) @(posedge clk);
      check(fc_ph_cons == ph0 + 8'd2, "second MWr released by UpdateFC");
    end

    // advertised credits fully returned
    repeat (100) @(posedge clk);
    check(fc_ph_alloc  == 8'(8 + rc_p_sent),  $sformatf("PH credits returned (%0d / %0d)", fc_ph_alloc, rc_p_sent));
    check(fc_nph_alloc == 8'(8 + rc_np_sent), $sformatf("NPH credits returned (%0d / %0d)", fc_nph_alloc, rc_np_sent));
    check(n_malformed == 1, "no unexpected malformed TLPs");
    check(err_unexp_cpl == 0, "no unexpected completions");
    check(err_poisoned  == 0, "no poisoned TLPs");
    check(n_cto == 0, "no completion timeouts");

    $display("==========================================================");
    $display(" SMOKE TEST %s : %0d checks, %0d errors", (errors == 0) ? "PASSED" : "FAILED", checks, errors);
    $display("==========================================================");
    $finish;
  end

  initial begin
    #2_000_000;
    $display("GLOBAL TIMEOUT");
    $finish;
  end

endmodule
