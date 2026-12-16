// =============================================================================
// pcie_app_items.sv
// Application-side transactions
//   pcie_req_item  : user logic -> DUT requester (MWr / MRd)
//   pcie_cpl_item  : DUT -> user logic completion (one per completion TLP)
//   pcie_tgt_item  : DUT -> target (BAR0) access
//   pcie_evt_item  : DUT error/status pulse
// =============================================================================

class pcie_req_item extends uvm_sequence_item;

  rand bit          wr;
  rand bit [63:0]   addr;
  rand bit [10:0]   len;
  rand bit [3:0]    first_be;
  rand bit [3:0]    last_be;
  bit      [31:0]   data[];
  rand int unsigned idle_cycles;
  rand bit          data_gaps;    // insert gaps in the write-data stream

  // knobs used by constraints
  int unsigned      max_wr_len = 64;
  int unsigned      max_rd_len = 128;

  // filled by monitor / driver
  bit [4:0]         tag;
  int unsigned      seq_no;
  time              accept_time;

  constraint c_addr {
    addr[1:0] == 2'b00;
    ({20'h0, addr[11:0]} + (32'(len) << 2)) <= 32'h1000;   // no 4KB crossing
    soft addr[63:32] dist {0 := 60, [1:32'hFFFF_FFFF] :/ 40};
  }
  constraint c_len {
    len inside {[1:1024]};
    wr  -> len <= max_wr_len;
    !wr -> len <= max_rd_len;
    soft len dist {1 := 10, [2:8] := 30, [9:32] := 30, [33:1024] := 30};
  }
  constraint c_be {
    (len == 1) -> last_be == 4'h0;
    (len >  1) -> (first_be != 4'h0 && last_be != 4'h0);
    // multi-DW requests need contiguous byte enables (PCIe Base Spec 2.2.5)
    (len > 1) -> first_be inside {4'hF, 4'hE, 4'hC, 4'h8};
    (len > 1) -> last_be  inside {4'hF, 4'h7, 4'h3, 4'h1};
    soft first_be dist {4'hF := 70, [4'h0:4'hE] :/ 30};
    soft last_be  dist {4'hF := 70, [4'h0:4'hE] :/ 30};
  }
  constraint c_misc {
    idle_cycles inside {[0:10]};
    soft idle_cycles dist {0 := 50, [1:10] := 50};
    soft data_gaps dist {0 := 70, 1 := 30};
  }

  `uvm_object_utils_begin(pcie_req_item)
    `uvm_field_int(wr,       UVM_ALL_ON)
    `uvm_field_int(addr,     UVM_ALL_ON)
    `uvm_field_int(len,      UVM_ALL_ON | UVM_DEC)
    `uvm_field_int(first_be, UVM_ALL_ON | UVM_BIN)
    `uvm_field_int(last_be,  UVM_ALL_ON | UVM_BIN)
    `uvm_field_array_int(data, UVM_ALL_ON)
    `uvm_field_int(tag,      UVM_ALL_ON)
    `uvm_field_int(seq_no,   UVM_ALL_ON | UVM_DEC)
  `uvm_object_utils_end

  function new(string name = "pcie_req_item");
    super.new(name);
  endfunction

  function void post_randomize();
    if (wr && data.size() != len) begin
      data = new[len];
      foreach (data[i]) data[i] = $urandom();
    end
    if (!wr) data.delete();
  endfunction

  function string convert2string();
    return $sformatf("%s #%0d addr=%016h len=%0d be=%b/%b tag=%0d",
                     wr ? "MWr" : "MRd", seq_no, addr, len, first_be, last_be, tag);
  endfunction

endclass : pcie_req_item

// -----------------------------------------------------------------------------
class pcie_cpl_item extends uvm_sequence_item;

  bit [4:0]  tag;
  bit [2:0]  status;
  bit [12:0] byte_count;
  bit [6:0]  lower_addr;
  bit        last;
  bit        poisoned;     // EP=1 on the completion TLP
  bit        timeout;      // not a completion: Completion Timeout for this tag (cto_ap only)
  bit [31:0] data[];

  `uvm_object_utils_begin(pcie_cpl_item)
    `uvm_field_int(tag,        UVM_ALL_ON)
    `uvm_field_int(status,     UVM_ALL_ON)
    `uvm_field_int(byte_count, UVM_ALL_ON | UVM_DEC)
    `uvm_field_int(lower_addr, UVM_ALL_ON)
    `uvm_field_int(last,       UVM_ALL_ON)
    `uvm_field_int(poisoned,   UVM_ALL_ON)
    `uvm_field_int(timeout,    UVM_ALL_ON)
    `uvm_field_array_int(data, UVM_ALL_ON)
  `uvm_object_utils_end

  function new(string name = "pcie_cpl_item");
    super.new(name);
  endfunction

  function string convert2string();
    if (timeout) return $sformatf("APP-CPL-TIMEOUT tag=%0d", tag);
    return $sformatf("APP-CPL tag=%0d sts=%0d bc=%0d la=%02h last=%0d ep=%0d ndw=%0d",
                     tag, status, byte_count, lower_addr, last, poisoned, data.size());
  endfunction

endclass : pcie_cpl_item

// -----------------------------------------------------------------------------
class pcie_tgt_item extends uvm_sequence_item;

  bit        wr;
  bit [31:0] addr;
  bit [31:0] data;
  bit [3:0]  be;

  `uvm_object_utils_begin(pcie_tgt_item)
    `uvm_field_int(wr,   UVM_ALL_ON)
    `uvm_field_int(addr, UVM_ALL_ON)
    `uvm_field_int(data, UVM_ALL_ON)
    `uvm_field_int(be,   UVM_ALL_ON | UVM_BIN)
  `uvm_object_utils_end

  function new(string name = "pcie_tgt_item");
    super.new(name);
  endfunction

  function string convert2string();
    return $sformatf("TGT %s addr=%08h data=%08h be=%b", wr ? "WR" : "RD", addr, data, be);
  endfunction

endclass : pcie_tgt_item

// -----------------------------------------------------------------------------
class pcie_evt_item extends uvm_sequence_item;

  pcie_tl_event_e ev;

  `uvm_object_utils_begin(pcie_evt_item)
    `uvm_field_enum(pcie_tl_event_e, ev, UVM_ALL_ON)
  `uvm_object_utils_end

  function new(string name = "pcie_evt_item");
    super.new(name);
  endfunction

endclass : pcie_evt_item
