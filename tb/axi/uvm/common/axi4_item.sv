// =============================================================================
// axi4_item.sv
// One AXI4 burst (write: AW + W beats + B, read: AR + R beats), used by the
// master agent (S_AXI), the slave agent (M_AXI), the monitors and the
// scoreboards. Also the APB item and the handshake-timing item for coverage.
// =============================================================================

typedef enum { AXI_WRITE, AXI_READ } axi4_dir_e;

// Relative timing of AW and W of one write burst (master driver, 12.3)
//   AW_FIRST    : AWVALID first, WVALID aw_w_gap cycles after the AW handshake
//   W_FIRST     : WVALID of the first beat first, AWVALID aw_w_gap cycles later
//   SAME_CYCLE  : AWVALID and the first WVALID in the same cycle
//   W_LONG_FIRST: like W_FIRST with a long gap (20..80 cycles). AXI forbids a
//                 master to wait for WREADY before AWVALID, and the bridge
//                 legally keeps WREADY low until it has the AW (5.1), so "all W
//                 beats before AW" is realised as "W presented long before AW"
//                 (docs/stage2_axi_bridge.md appendix C, TB-2).
typedef enum { AW_FIRST, W_FIRST, SAME_CYCLE, W_LONG_FIRST } axi4_aw_w_e;

// READY pattern of a channel the agent receives on (bready / rready of the
// master, awready / wready / arready of the slave)
//   RDY_ALWAYS     : constant 1
//   RDY_RANDOM     : random every cycle with probability ready_pct
//   RDY_AFTER_VALID: 0 until VALID is seen, then 1 after a random 0..max delay
//   RDY_TOGGLE     : random every cycle (ready_pct) also while VALID is 0
//   RDY_WAIT_BOTH  : (slave AW / W only) no AWREADY / WREADY before both
//                    AWVALID and WVALID are present, then both together
typedef enum { RDY_ALWAYS, RDY_RANDOM, RDY_AFTER_VALID, RDY_TOGGLE, RDY_WAIT_BOTH } axi4_ready_e;

// -----------------------------------------------------------------------------
class axi4_item extends uvm_sequence_item;

  axi4_dir_e   dir;
  bit [15:0]   id;
  bit [31:0]   addr;
  bit [7:0]    len;          // beats - 1
  bit [2:0]    size;
  bit [1:0]    burst;
  bit          lock;
  bit [3:0]    cache;
  bit [2:0]    prot;
  bit [3:0]    qos;

  // write: data / strb per beat (filled by the sequence or init_arrays)
  bit [31:0]        data[];
  bit [3:0]         strb[];
  // response per beat (read), resp[0] = BRESP (write)
  bit [1:0]         resp[];
  // read data / WLAST seen per beat (monitor)
  bit               wlast[];
  bit               rlast[];

  // ---- driver knobs (master) ----
  axi4_aw_w_e  aw_w_mode;
  int unsigned aw_w_gap;     // cycles between AW and W (see axi4_aw_w_e)
  int unsigned w_gap_max;    // random idle cycles between W beats: 0..w_gap_max
  int unsigned addr_delay;   // idle cycles before AWVALID / ARVALID
  int  unsigned     id_lim = 256; // IDs 0 .. id_lim-1 (1 << S_AXI_ID_W)

  // ---- filled by the driver / monitor ----
  int unsigned      seq_no;       // per-port AW / AR order (monitor)
  time              t_addr;       // AW / AR handshake
  time              t_wfirst;     // first W handshake
  time              t_wlast;      // last W handshake
  time              t_first;      // first R handshake
  time              t_done;       // B handshake / last R handshake
  time              t_aw_vld;     // AWVALID / ARVALID first seen (monitor)
  time              t_w_vld;      // WVALID of the first beat first seen (monitor)
  bit               done;         // driver: response complete
  bit               aborted;      // driver: dropped by a reset (no / partial response)
  event             done_ev;
  // driver bookkeeping (master): AW handshake done, first WVALID driven, W done
  bit               aw_hs;
  bit               w_vld;
  bit               w_done;

  // All stimulus is built procedurally with $urandom (12.9: no constraint
  // solver needed on either simulator): the sequences fill the fields and call
  // init_arrays(); there are no constraints and no randomize() call.

  `uvm_object_utils_begin(axi4_item)
    `uvm_field_enum(axi4_dir_e, dir, UVM_ALL_ON)
    `uvm_field_int(id,    UVM_ALL_ON)
    `uvm_field_int(addr,  UVM_ALL_ON)
    `uvm_field_int(len,   UVM_ALL_ON | UVM_DEC)
    `uvm_field_int(size,  UVM_ALL_ON)
    `uvm_field_int(burst, UVM_ALL_ON)
    `uvm_field_int(lock,  UVM_ALL_ON)
    `uvm_field_int(cache, UVM_ALL_ON)
    `uvm_field_int(prot,  UVM_ALL_ON)
    `uvm_field_int(qos,   UVM_ALL_ON)
    `uvm_field_array_int(data, UVM_ALL_ON)
    `uvm_field_array_int(strb, UVM_ALL_ON | UVM_BIN)
    `uvm_field_array_int(resp, UVM_ALL_ON)
    `uvm_field_int(seq_no, UVM_ALL_ON | UVM_DEC)
  `uvm_object_utils_end

  function new(string name = "axi4_item");
    super.new(name);
  endfunction

  function int unsigned beats();
    return int'(len) + 1;
  endfunction

  // Byte lanes the first beat may use (5.3): lanes lo..hi of the size-aligned block
  static function bit [3:0] first_lanes(bit [31:0] a, bit [2:0] sz);
    bit [1:0] lo = a[1:0];
    bit [1:0] hi;
    bit [3:0] m;
    case (sz)
      3'd0:    hi = lo;
      3'd1:    hi = lo | 2'b01;
      default: hi = 2'b11;
    endcase
    for (int i = 0; i < 4; i++) m[i] = (i >= int'(lo)) && (i <= int'(hi));
    return m;
  endfunction

  // Legal lanes of beat k (only size 2 bursts have k > 0)
  function bit [3:0] lanes(int unsigned k);
    if (k == 0) return first_lanes(addr, size);
    return 4'hF;
  endfunction

  // Prepare a freshly built item for the driver (directed sequences)
  function void init_arrays();
    if (dir == AXI_WRITE) begin
      if (data.size() != beats()) begin
        data = new[beats()];
        foreach (data[i]) data[i] = $urandom();
      end
      if (strb.size() != beats()) begin
        strb = new[beats()];
        foreach (strb[i]) strb[i] = lanes(i);
      end
    end
    resp.delete();
    done    = 0;
    aborted = 0;
    aw_hs  = 0;
    w_vld  = 0;
    w_done = 0;
  endfunction

  function bit is_okay();
    foreach (resp[i]) if (resp[i] != 2'b00) return 0;
    return 1;
  endfunction

  function string convert2string();
    return $sformatf("%s #%0d id=%0h addr=%08h len=%0d size=%0d burst=%0d%s",
                     (dir == AXI_WRITE) ? "AXI-WR" : "AXI-RD", seq_no, id, addr, len, size, burst,
                     (resp.size() != 0) ? $sformatf(" resp0=%0d", resp[0]) : "");
  endfunction

endclass : axi4_item

// -----------------------------------------------------------------------------
// One channel handshake as seen by the monitor (cg_axi_hs)
// -----------------------------------------------------------------------------
typedef enum { CH_AW, CH_W, CH_B, CH_AR, CH_R } axi4_ch_e;

class axi4_hs_item extends uvm_sequence_item;
  `uvm_object_utils(axi4_hs_item)
  bit          is_s_axi;       // 1 = S_AXI port, 0 = M_AXI port
  axi4_ch_e    ch;
  int unsigned wait_cycles;    // cycles VALID waited for READY (0 = same cycle)
  bit          ready_first;    // READY was already high before VALID rose
  bit          ready_moved;    // READY changed while VALID was low (since the last handshake)
  bit          b2b;            // handshake in the cycle right after the previous one
  function new(string name = "axi4_hs_item");
    super.new(name);
  endfunction
endclass : axi4_hs_item

// -----------------------------------------------------------------------------
// APB access
// -----------------------------------------------------------------------------
class apb_item extends uvm_sequence_item;

  bit          write;
  bit [11:0]   addr;
  bit [31:0]   data;         // write data / read data (filled by the driver)
  bit [3:0]    strb;
  bit [2:0]    prot;
  bit               slverr;
  time              t_done;

  `uvm_object_utils_begin(apb_item)
    `uvm_field_int(write,  UVM_ALL_ON)
    `uvm_field_int(addr,   UVM_ALL_ON)
    `uvm_field_int(data,   UVM_ALL_ON)
    `uvm_field_int(strb,   UVM_ALL_ON | UVM_BIN)
    `uvm_field_int(prot,   UVM_ALL_ON)
    `uvm_field_int(slverr, UVM_ALL_ON)
  `uvm_object_utils_end

  function new(string name = "apb_item");
    super.new(name);
  endfunction

  function string convert2string();
    return $sformatf("APB %s 0x%03h %s %08h strb=%b", write ? "WR" : "RD", addr,
                     write ? "<-" : "->", data, strb);
  endfunction

endclass : apb_item
