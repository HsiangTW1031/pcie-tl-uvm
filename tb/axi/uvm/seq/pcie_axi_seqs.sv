// =============================================================================
// pcie_axi_seqs.sv
// AXI master sequences (S_AXI)
//   axi4_base_seq   : helpers to build / issue / wait for one burst
//   axi4_burst_seq  : one prepared burst (used by the virtual sequences)
//   axi4_rand_seq   : random legal bursts inside the enabled ATU windows
// Structured stimulus (WSTRB patterns) is built procedurally, not by the
// solver (12.9).
// =============================================================================

class axi4_base_seq extends uvm_sequence #(axi4_item);
  `uvm_object_utils(axi4_base_seq)
  `uvm_declare_p_sequencer(axi4_sequencer)

  function new(string name = "axi4_base_seq");
    super.new(name);
  endfunction

  // random driver knobs (AW/W timing, W gaps, address delay) and attributes
  static function void rand_knobs(axi4_item it, bit rand_attr = 1);
    int unsigned r = $urandom_range(1, 100);
    it.aw_w_mode  = (r <= 40) ? AW_FIRST : (r <= 65) ? W_FIRST : (r <= 95) ? SAME_CYCLE : W_LONG_FIRST;
    it.aw_w_gap   = $urandom_range(0, 8);
    it.w_gap_max  = ($urandom_range(0, 1) == 1) ? $urandom_range(1, 4) : 0;
    it.addr_delay = ($urandom_range(1, 100) <= 60) ? 0 : $urandom_range(1, 6);
    if (rand_attr) begin
      it.lock  = 1'b0;
      it.cache = 4'($urandom_range(0, 15));
      it.prot  = 3'($urandom_range(0, 7));
      it.qos   = 4'($urandom_range(0, 15));
    end
  endfunction

  static function axi4_item mk(axi4_dir_e dir, bit [15:0] id, bit [31:0] addr, int unsigned len,
                               bit [2:0] size = 3'd2, bit [1:0] burst = 2'b01);
    axi4_item it = axi4_item::type_id::create((dir == AXI_WRITE) ? "axi_wr" : "axi_rd");
    it.dir   = dir;
    it.id    = id;
    it.addr  = addr;
    it.len   = 8'(len);
    it.size  = size;
    it.burst = burst;
    rand_knobs(it);
    it.init_arrays();
    return it;
  endfunction

  task issue(axi4_item it, bit wait_done = 1);
    it.done = 0;
    start_item(it);
    finish_item(it);
    if (wait_done) wait_item(it);
  endtask

  static task wait_item(axi4_item it);
    if (!it.done) @(it.done_ev);
  endtask

  task body();
  endtask
endclass : axi4_base_seq

// -----------------------------------------------------------------------------
class axi4_burst_seq extends axi4_base_seq;
  `uvm_object_utils(axi4_burst_seq)
  axi4_item it;
  bit       wait_done = 1;
  function new(string name = "axi4_burst_seq");
    super.new(name);
  endfunction
  task body();
    if (it == null) `uvm_fatal("AXI_SEQ", "axi4_burst_seq: no item")
    issue(it, wait_done);
  endtask
endclass : axi4_burst_seq

// -----------------------------------------------------------------------------
// Random legal bursts: address inside one of the given windows (AXI side),
// never crossing 4KB; WSTRB random per class; reads and writes mixed.
// -----------------------------------------------------------------------------
class axi4_rand_seq extends axi4_base_seq;
  `uvm_object_utils(axi4_rand_seq)

  int unsigned     num_txn  = 50;
  int unsigned     wr_pct   = 50;
  int unsigned     max_len  = 64;      // beats
  int unsigned     id_lim   = 256;
  int unsigned     strb_pct = 30;      // % of write beats with a non-FULL strobe
  bit [31:0]       win_lo[$];          // AXI windows to use
  bit [31:0]       win_hi[$];
  bit              wait_each = 0;
  axi4_item        items[$];

  function new(string name = "axi4_rand_seq");
    super.new(name);
  endfunction

  function bit [3:0] rand_strb(bit [3:0] lanes);
    bit [3:0] pats[13] = '{4'h0, 4'hE, 4'hC, 4'h8, 4'h7, 4'h3, 4'h1, 4'h2, 4'h4, 4'h6, 4'h5, 4'hA, 4'h9};
    if ($urandom_range(1, 100) > strb_pct) return lanes;
    return pats[$urandom_range(0, 12)] & lanes;
  endfunction

  task body();
    axi4_item    it;
    int unsigned w, len, sz, nbytes;
    bit [31:0]   a, page_end;
    for (int n = 0; n < num_txn; n++) begin
      w   = $urandom_range(0, win_lo.size() - 1);
      sz  = ($urandom_range(1, 100) <= 10) ? $urandom_range(0, 1) : 2;
      len = (sz < 2) ? 1 : (($urandom_range(1, 100) <= 30) ? $urandom_range(1, 4) : $urandom_range(1, max_len));
      a   = win_lo[w] + ($urandom() % (win_hi[w] - win_lo[w] + 1));
      if (sz == 2) begin
        // keep the burst inside its 4KB page
        page_end = {a[31:12], 12'hFFF};
        nbytes   = len * 4;
        if (({a[31:2], 2'b00} + nbytes - 1) > page_end) a = page_end - nbytes + 1;
      end else begin
        a[1:0] = 2'($urandom_range(0, 3)) & ((sz == 1) ? 2'b10 : 2'b11);
      end
      it = mk(($urandom_range(1, 100) <= wr_pct) ? AXI_WRITE : AXI_READ, 16'($urandom_range(0, id_lim - 1)),
              a, len - 1, 3'(sz));
      if (it.dir == AXI_WRITE) foreach (it.strb[k]) it.strb[k] = rand_strb(it.lanes(k));
      items.push_back(it);
      issue(it, wait_each);
    end
    foreach (items[i]) wait_item(items[i]);
  endtask
endclass : axi4_rand_seq
