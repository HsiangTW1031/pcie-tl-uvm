// =============================================================================
// pcie_axi_apb_seqs.sv
// APB register sequences
//   apb_rw_seq        : one write(addr, data, strb) or read(addr) (task-like)
//   pcie_axi_init_seq : software initialisation of 10.4 (ATU windows with EN
//                       last, IB_BASE / IB_AXI_ATTR / IB_ERR_RDATA, the
//                       loopback check of 11.4, CTRL.MRRS, INT_STATUS clear,
//                       INT_ENABLE, OB_EN / IB_EN)
//   pcie_axi_atu_seq  : (re)program one window: clear EN -> base/limit/target -> EN (4.1)
// =============================================================================

class apb_rw_seq extends uvm_sequence #(apb_item);
  `uvm_object_utils(apb_rw_seq)

  bit        write;
  bit [11:0] addr;
  bit [31:0] data;
  bit [3:0]  strb = 4'hF;
  bit [2:0]  prot = 3'b010;
  bit        slverr;

  function new(string name = "apb_rw_seq");
    super.new(name);
  endfunction

  task body();
    apb_item it = apb_item::type_id::create("apb");
    it.write = write;
    it.addr  = addr;
    it.data  = write ? data : 32'h0;
    it.strb  = write ? strb : 4'h0;
    it.prot  = prot;
    start_item(it);
    finish_item(it);
    data   = it.data;
    slverr = it.slverr;
  endtask
endclass : apb_rw_seq

// -----------------------------------------------------------------------------
// Base with write / read tasks (runs on the APB sequencer)
// -----------------------------------------------------------------------------
class apb_base_seq extends uvm_sequence #(apb_item);
  `uvm_object_utils(apb_base_seq)
  `uvm_declare_p_sequencer(apb_sequencer)

  function new(string name = "apb_base_seq");
    super.new(name);
  endfunction

  task write(bit [11:0] addr, bit [31:0] data, bit [3:0] strb = 4'hF);
    apb_rw_seq s = apb_rw_seq::type_id::create("wr");
    s.write = 1;
    s.addr  = addr;
    s.data  = data;
    s.strb  = strb;
    s.start(p_sequencer, this);
  endtask

  task read(bit [11:0] addr, output bit [31:0] data);
    apb_rw_seq s = apb_rw_seq::type_id::create("rd");
    s.write = 0;
    s.addr  = addr;
    s.start(p_sequencer, this);
    data = s.data;
  endtask

  task body();
  endtask
endclass : apb_base_seq

// -----------------------------------------------------------------------------
class pcie_axi_atu_seq extends apb_base_seq;
  `uvm_object_utils(pcie_axi_atu_seq)
  int unsigned     n;
  pcie_axi_atu_win win;
  function new(string name = "pcie_axi_atu_seq");
    super.new(name);
  endfunction
  task body();
    bit [11:0] b = 12'(pcie_axi_pkg::REG_ATU_BASE + pcie_axi_pkg::REG_ATU_STRIDE * n);
    write(b + pcie_axi_pkg::ATU_CTRL,         32'h0);
    write(b + pcie_axi_pkg::ATU_AXI_BASE,     win.axi_base);
    write(b + pcie_axi_pkg::ATU_AXI_LIMIT,    win.axi_limit);
    write(b + pcie_axi_pkg::ATU_PCIE_BASE_LO, win.pcie_base[31:0]);
    write(b + pcie_axi_pkg::ATU_PCIE_BASE_HI, win.pcie_base[63:32]);
    if (win.en) write(b + pcie_axi_pkg::ATU_CTRL, 32'h1);
  endtask
endclass : pcie_axi_atu_seq

// -----------------------------------------------------------------------------
class pcie_axi_init_seq extends apb_base_seq;
  `uvm_object_utils(pcie_axi_init_seq)

  pcie_axi_cfg       cfg;
  pcie_axi_reg_model rm;
  int unsigned       max_wait = 20000;    // cycles to wait for link up + enumeration

  function new(string name = "pcie_axi_init_seq");
    super.new(name);
  endfunction

  task body();
    bit [31:0]       v;
    int unsigned     n;
    pcie_axi_atu_seq a;
    // 1. link up, Host enumeration done (Bus Master / Memory Space enabled)
    for (n = 0; n < max_wait; n++) begin
      read(pcie_axi_pkg::REG_STATUS, v);
      if (v[0] && v[1] && v[2]) break;
    end
    if (n == max_wait) `uvm_error("AXI_INIT", $sformatf("STATUS = %08h: link / enumeration not done", v))
    // 2. ATU windows (EN last), inbound base / attributes
    foreach (cfg.atu_init[i]) begin
      if (i >= cfg.atu_num) break;
      a = pcie_axi_atu_seq::type_id::create($sformatf("atu%0d", i));
      a.n   = i;
      a.win = cfg.atu_init[i];
      a.start(p_sequencer, this);
    end
    write(pcie_axi_pkg::REG_IB_BASE,      cfg.ib_base_init);
    write(pcie_axi_pkg::REG_IB_AXI_ATTR,  {24'h0, cfg.ib_attr_init});
    write(pcie_axi_pkg::REG_IB_ERR_RDATA, cfg.ib_err_rdata_init);
    if (rm.ib_overlap())
      `uvm_error("AXI_INIT", $sformatf("IB_BASE %08h range is decoded by an enabled ATU window (loopback, 11.4)",
                                       cfg.ib_base_init))
    // 3. CTRL.MRRS (not above the Host's Max_Read_Request_Size)
    write(pcie_axi_pkg::REG_CTRL, {21'h0, cfg.mrrs_init, 8'h00});
    // 4. clear INT_STATUS, enable the interrupts
    write(pcie_axi_pkg::REG_INT_STATUS, 32'h003F_FFFF);
    write(pcie_axi_pkg::REG_INT_ENABLE, {10'h0, cfg.int_enable_init});
    // 5. OB_EN / IB_EN
    write(pcie_axi_pkg::REG_CTRL, {21'h0, cfg.mrrs_init, 6'h00, cfg.ib_en_init, cfg.ob_en_init});
    `uvm_info("AXI_INIT", $sformatf("bridge initialised: %0d ATU windows, IB_BASE %08h, MRRS %0dB, OB_EN %0d IB_EN %0d",
                                    cfg.atu_num, cfg.ib_base_init, 128 << cfg.mrrs_init, cfg.ob_en_init, cfg.ib_en_init),
              UVM_LOW)
  endtask
endclass : pcie_axi_init_seq
