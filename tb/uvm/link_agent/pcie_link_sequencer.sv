// =============================================================================
// pcie_link_sequencer.sv
// Sequencer of the RC/link agent. Besides arbitration it sorts the TLPs sent
// by the DUT so that sequences can
//   * wait for the completion of a request they issued (wait_cpl)
//   * service DUT requests (responder sequence reads req_mbx)
// =============================================================================
class pcie_link_sequencer extends uvm_sequencer #(pcie_tlp_item);
  `uvm_component_utils(pcie_link_sequencer)

  pcie_link_agent_cfg cfg;

  uvm_tlm_analysis_fifo #(pcie_tlp_item) dut_tlp_fifo;
  mailbox #(pcie_tlp_item)               req_mbx;     // DUT requests (MRd/MWr/Msg)

  protected pcie_tlp_item cpl_q[$];
  protected event         cpl_ev;
  protected bit [7:0]     next_tag;

  function new(string name, uvm_component parent);
    super.new(name, parent);
  endfunction

  function void build_phase(uvm_phase phase);
    super.build_phase(phase);
    dut_tlp_fifo = new("dut_tlp_fifo", this);
    req_mbx      = new();
  endfunction

  task run_phase(uvm_phase phase);
    pcie_tlp_item t;
    forever begin
      dut_tlp_fifo.get(t);
      if (pcie_tl_util::is_cpl(t.kind)) begin
        cpl_q.push_back(t);
        ->cpl_ev;
      end else begin
        void'(req_mbx.try_put(t));
      end
    end
  endtask

  // Unique RC tag allocation (shared by all RC sequences)
  function bit [7:0] alloc_tag();
    alloc_tag = next_tag;
    next_tag++;
  endfunction

  // Block until a completion with the given tag is received
  task wait_cpl(bit [7:0] tag, output pcie_tlp_item cpl);
    forever begin
      foreach (cpl_q[i]) begin
        if (cpl_q[i].tag == tag) begin
          cpl = cpl_q[i];
          cpl_q.delete(i);
          return;
        end
      end
      @cpl_ev;
    end
  endtask

  // Drop completions nobody is waiting for
  function void flush_cpl(bit [7:0] tag);
    for (int i = cpl_q.size() - 1; i >= 0; i--)
      if (cpl_q[i].tag == tag) cpl_q.delete(i);
  endfunction

endclass : pcie_link_sequencer
