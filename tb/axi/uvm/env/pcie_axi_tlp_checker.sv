// =============================================================================
// pcie_axi_tlp_checker.sv
// Legality of every request TLP the bridge makes the TL send (12.4), fed by
// link_agt.mon.tx_ap:
//   MWr : Length <= 32 << MPS (Host Device Control, effective value), no 4KB
//         crossing, BE rules of 5.3 (Length >= 2: First BE in {F,E,C,8}, Last
//         BE in {F,7,3,1}), address inside the PCIe range of a window that was
//         enabled during the test
//   MRd : Length <= min(32 << CTRL.MRRS, 256) (current or previous CTRL.MRRS:
//         a read accepted just before a change uses the old value) and
//         <= 32 << Host Device Control MRRS (pcie_tl_scoreboard.cfgm mirror),
//         no 4KB crossing, address inside an enabled window's range
// Every MWr / MRd is forwarded in link order on mwr_ap / mrd_ap.
// =============================================================================
class pcie_axi_tlp_checker extends uvm_subscriber #(pcie_tlp_item);
  `uvm_component_utils(pcie_axi_tlp_checker)

  uvm_analysis_port #(pcie_tlp_item) mwr_ap;
  uvm_analysis_port #(pcie_tlp_item) mrd_ap;

  pcie_axi_reg_model rm;
  pcie_tl_scoreboard tl_sb;          // cfgm: the Host's Device Control mirror

  int unsigned n_mwr, n_mrd, n_err;

  function new(string name, uvm_component parent);
    super.new(name, parent);
  endfunction

  function void build_phase(uvm_phase phase);
    super.build_phase(phase);
    mwr_ap = new("mwr_ap", this);
    mrd_ap = new("mrd_ap", this);
  endfunction

  protected function void chk(bit ok, string msg);
    if (!ok) begin
      n_err++;
      `uvm_error("TLP_CHK", msg)
    end
  endfunction

  protected function bit in_windows(bit [63:0] a, int unsigned len);
    bit [63:0] e = a + 64'(len) * 4 - 1;
    foreach (rm.pcie_lo_hist[i])
      if (a >= rm.pcie_lo_hist[i] && e <= rm.pcie_hi_hist[i]) return 1;
    return 0;
  endfunction

  function void write(pcie_tlp_item t);
    int unsigned host_mrrs_dw;
    int unsigned br_mrrs_dw;
    if (!(t.kind inside {TLP_MWR, TLP_MRD})) return;
    chk(({52'h0, t.addr[11:0]} + 64'(t.len) * 4) <= 64'h1000,
        {"request crosses a 4KB boundary: ", t.convert2string()});
    chk(in_windows(t.addr, t.len),
        {"request outside every enabled ATU window's PCIe range: ", t.convert2string()});
    if (t.kind == TLP_MWR) begin
      n_mwr++;
      chk(t.len <= tl_sb.cfgm.mps_dw(),
          $sformatf("MWr Length %0d exceeds MPS %0d DW: %s", t.len, tl_sb.cfgm.mps_dw(), t.convert2string()));
      if (t.len >= 2)
        chk((t.first_be inside {4'hF, 4'hE, 4'hC, 4'h8}) && (t.last_be inside {4'hF, 4'h7, 4'h3, 4'h1}),
            {"MWr with non-contiguous byte enables (5.3): ", t.convert2string()});
      else
        chk(t.first_be != 4'h0 && t.last_be == 4'h0,
            {"1-DW MWr: First BE 0 or Last BE != 0: ", t.convert2string()});
      mwr_ap.write(t);
    end else begin
      n_mrd++;
      host_mrrs_dw = pcie_tl_util::mps_to_dw(tl_sb.cfgm.devctl[14:12]);
      br_mrrs_dw   = pcie_axi_reg_model::mrrs_seg_dw(rm.mrrs());
      if (pcie_axi_reg_model::mrrs_seg_dw(rm.mrrs_prev) > br_mrrs_dw)
        br_mrrs_dw = pcie_axi_reg_model::mrrs_seg_dw(rm.mrrs_prev);
      chk(t.len <= br_mrrs_dw,
          $sformatf("MRd Length %0d exceeds CTRL.MRRS (%0d DW): %s", t.len, br_mrrs_dw, t.convert2string()));
      chk(t.len <= host_mrrs_dw,
          $sformatf("MRd Length %0d exceeds the Host's Max_Read_Request_Size (%0d DW): %s",
                    t.len, host_mrrs_dw, t.convert2string()));
      mrd_ap.write(t);
    end
  endfunction

  function void report_phase(uvm_phase phase);
    `uvm_info("TLP_CHK", $sformatf("bridge requests on the link: MWr %0d MRd %0d, violations %0d", n_mwr, n_mrd, n_err), UVM_LOW)
  endfunction

endclass : pcie_axi_tlp_checker
