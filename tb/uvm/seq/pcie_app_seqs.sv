// =============================================================================
// pcie_app_seqs.sv
// Sequences running on the application requester sequencer
// =============================================================================
class pcie_app_rand_seq extends uvm_sequence #(pcie_req_item);
  `uvm_object_utils(pcie_app_rand_seq)

  int unsigned num_txn    = 100;
  int unsigned wr_pct     = 50;
  int unsigned max_wr_len = 64;      // set to the programmed MPS
  int unsigned max_rd_len = 128;     // Max_Read_Request_Size (512B)
  bit [63:0]   addr_base  = 64'h0;   // 0: anywhere
  bit [63:0]   addr_mask  = 64'hFFFF_FFFF_FFFF_FFFC;

  function new(string name = "pcie_app_rand_seq");
    super.new(name);
  endfunction

  task body();
    for (int n = 0; n < num_txn; n++) begin
      pcie_req_item r = pcie_req_item::type_id::create("app_req");
      bit is_wr = ($urandom_range(1, 100) <= wr_pct);
      r.max_wr_len = max_wr_len;
      r.max_rd_len = max_rd_len;
      start_item(r);
      if (!r.randomize() with { wr == is_wr; })
        `uvm_fatal("RAND", "pcie_req_item randomize failed")
      if (addr_base != 0) begin
        // keep the request inside one 4KB page of the selected window
        bit [63:0] page = (addr_base | ({$urandom(), $urandom()} & addr_mask)) & ~64'hFFF;
        r.addr = page | {52'h0, r.addr[11:0]};
      end
      finish_item(r);
    end
  endtask
endclass : pcie_app_rand_seq

// Fixed-address request (directed tests)
class pcie_app_req_seq extends uvm_sequence #(pcie_req_item);
  `uvm_object_utils(pcie_app_req_seq)

  bit          wr;
  bit [63:0]   addr;
  int unsigned len;
  bit [3:0]    first_be = 4'hF;
  bit [3:0]    last_be  = 4'hF;
  bit [31:0]   data[];

  function new(string name = "pcie_app_req_seq");
    super.new(name);
  endfunction

  task body();
    pcie_req_item r = pcie_req_item::type_id::create("app_req");
    start_item(r);
    r.wr          = wr;
    r.addr        = addr;
    r.len         = len;
    r.first_be    = first_be;
    r.last_be     = (len == 1) ? 4'h0 : last_be;
    r.idle_cycles = 0;
    r.data_gaps   = 0;
    r.data        = data;
    if (wr && r.data.size() != len) begin
      r.data = new[len];
      foreach (r.data[i]) r.data[i] = $urandom();
    end
    finish_item(r);
  endtask
endclass : pcie_app_req_seq
