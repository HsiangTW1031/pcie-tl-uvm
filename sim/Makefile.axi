# =============================================================================
# Synopsys VCS flow for the stage 2 AXI bridge (tb_axi_top, docs/stage2_axi_bridge.md 13.3)
#   make -f Makefile.axi comp                          compile -> simv_axi (UVM 1.2 bundled with VCS)
#   make -f Makefile.axi run TEST=pcie_axi_smoke_test  run one test (SEED=random by default)
#   make -f Makefile.axi regress [SEEDS="1 2 3"]       run every test (default seeds 1..5, 12.8),
#                                                      summary in regress_axi.log; a log with an
#                                                      assertion failure counts as FAILED
#   make -f Makefile.axi cov                           merge coverage (cov_axi.vdb), URG report
#   make -f Makefile.axi verdi TEST=.. SEED=..         open Verdi on <test>_<seed>.fsdb with the
#                                                      signal groups of pcie_axi.rc (WAVES=1 builds)
#   Waveforms: make -f Makefile.axi comp WAVES=1 COV=0, then make -f Makefile.axi run TEST=.. SEED=..
#              (run follows the WAVES / COV of the last comp, recorded in simv_axi_opts.mk)
#              writes <test>_<seed>.fsdb (one file per test and seed)
# The existing Makefile (tb_top, simv, cov.vdb) is not affected: every output
# of this flow has its own name (simv_axi, csrc_axi, cov_axi.vdb, comp_axi.log).
# =============================================================================
TEST    ?= pcie_axi_smoke_test
SEED    ?= $(shell date +%N | cut -c1-8)
# evaluate the default seed once: the same seed for the run, the log and the fsdb name
SEED    := $(SEED)
SEEDS   ?= 1 2 3 4 5
VERB    ?= UVM_LOW
WAVES   ?= 0
COV     ?= 1
UVM_VER ?= uvm-1.2
# bridge parameter overrides, e.g. PARAMS="-pvalue+tb_axi_top.OB_RSEG_MAX=2"
PARAMS  ?=
# make verdi FSDB=<file> opens a different fsdb (default <test>_<seed>.fsdb)
FSDB    ?= $(TEST)_$(SEED).fsdb

# AXI bridge tests (docs/stage2_axi_bridge.md 12.7)
TESTS := pcie_axi_reg_test pcie_axi_smoke_test pcie_axi_wr_smoke_test pcie_axi_rd_smoke_test \
         pcie_axi_wr_burst_test pcie_axi_wr_mps128_test pcie_axi_wr_strb_test pcie_axi_wr_zero_strb_test \
         pcie_axi_wr_unaligned_test pcie_axi_hs_test pcie_axi_rd_burst_test pcie_axi_rd_mrrs_test \
         pcie_axi_rd_split_test pcie_axi_rd_multi_id_test pcie_axi_rd_backpressure_test \
         pcie_axi_rd_unaligned_test pcie_axi_wr_then_rd_test pcie_axi_atu_test pcie_axi_4k_test \
         pcie_axi_ib_wr_test pcie_axi_ib_rd_test pcie_axi_ib_order_test pcie_axi_ib_attr_test \
         pcie_axi_atu_miss_test pcie_axi_unsup_test pcie_axi_4k_cross_test pcie_axi_bme_test \
         pcie_axi_rd_ur_test pcie_axi_rd_ca_crs_test pcie_axi_rd_poison_test pcie_axi_rd_cto_test \
         pcie_axi_link_down_wr_test pcie_axi_link_down_rd_test pcie_axi_link_down_idle_test \
         pcie_axi_cpl_len_test pcie_axi_ib_err_test pcie_axi_mps_change_test pcie_axi_irq_test \
         pcie_axi_ib_en_toggle_test pcie_axi_link_pulse_test pcie_axi_mrrs_neg_test pcie_axi_reset_test \
         pcie_axi_proto_viol_test pcie_axi_ob_rand_test pcie_axi_ib_rand_test pcie_axi_mixed_rand_test \
         pcie_axi_fc_stress_test pcie_axi_err_rand_test pcie_axi_link_flap_rand_test

VCS_OPTS := -full64 -sverilog -ntb_opts $(UVM_VER) -timescale=1ns/1ps \
            -lca -kdb -debug_access+all +lint=TFIPC-L -assert svaext \
            -top tb_axi_top -Mdir=csrc_axi -l comp_axi.log $(PARAMS)
ifeq ($(COV),1)
# code coverage of the bridge RTL only (12.8 item 4)
VCS_OPTS += -cm line+cond+fsm+tgl+branch+assert -cm_dir cov_axi.vdb -cm_hier cm_axi.cfg
endif
ifeq ($(WAVES),1)
VCS_OPTS += +define+DUMP_FSDB
endif

-include simv_axi_opts.mk
RUN_COV   := $(if $(SIMV_COV),$(SIMV_COV),$(COV))
RUN_WAVES := $(if $(SIMV_WAVES),$(SIMV_WAVES),$(WAVES))
ifeq ($(RUN_COV),1)
SIM_COV  := -cm line+cond+fsm+tgl+branch+assert -cm_dir cov_axi.vdb -cm_name $(TEST)_$(SEED)
endif
ifeq ($(RUN_WAVES),1)
SIM_WAVE := +WAVE_FILE=$(TEST)_$(SEED).fsdb
endif

# cm_axi.cfg (code coverage scope: tb_axi_top.dut without u_tl) is a source file
comp:
	vcs $(VCS_OPTS) -f rtl_axi.f -f tb_axi.f -o simv_axi
	@printf 'SIMV_COV   := $(COV)\nSIMV_WAVES := $(WAVES)\n' > simv_axi_opts.mk

run:
	./simv_axi +UVM_TESTNAME=$(TEST) +ntb_random_seed=$(SEED) +UVM_VERBOSITY=$(VERB) \
	           $(SIM_COV) $(SIM_WAVE) -l $(TEST)_$(SEED).log

regress: comp
	@rm -f regress_axi.log
	@for s in $(SEEDS); do for t in $(TESTS); do \
	  $(MAKE) --no-print-directory -f Makefile.axi run TEST=$$t SEED=$$s > /dev/null; \
	  r=$$(grep -h -E "TEST (PASSED|FAILED)" $${t}_$$s.log || echo "NO RESULT"); \
	  if grep -q -E "Offending|\[SVA\]" $${t}_$$s.log; then r="TEST FAILED (assertion)"; fi; \
	  echo "$$t seed=$$s : $$r" | tee -a regress_axi.log; \
	done; done

cov:
	urg -dir cov_axi.vdb -report urgReport_axi -format both
	@echo "open urgReport_axi/dashboard.html"

verdi:
	@test -f $(FSDB) || { echo "no $(FSDB): make -f Makefile.axi comp WAVES=1, then make -f Makefile.axi run TEST=$(TEST) SEED=$(SEED)"; exit 1; }
	sed 's#@FSDB@#$(CURDIR)/$(FSDB)#g' pcie_axi.rc > verdi_axi_signals.rc
	verdi -dbdir simv_axi.daidir -ssf $(FSDB) -sswr verdi_axi_signals.rc &

clean:
	rm -rf simv_axi simv_axi.daidir simv_axi_opts.mk csrc_axi cov_axi.vdb urgReport_axi \
	       verdi_axi_signals.rc comp_axi.log pcie_axi_*.log pcie_axi_*.fsdb regress_axi.log

.PHONY: comp run regress cov verdi clean
