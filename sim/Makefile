# =============================================================================
# Synopsys VCS flow
#   make comp                         compile (UVM 1.2 bundled with VCS)
#   make run TEST=pcie_tl_mixed_test  run one test (SEED=random by default)
#   make regress                      run every test, summary in regress.log
#   make cov                          merge coverage and open URG report
#   make verdi TEST=.. SEED=..        open Verdi on <test>_<seed>.fsdb with the
#                                     signal groups of pcie_tl.rc (WAVES=1 builds)
#   Waveforms: make comp WAVES=1 COV=0, then make run TEST=.. SEED=..
#              (make run follows the WAVES / COV of the last make comp)
#              writes <test>_<seed>.fsdb (one file per test and seed)
# =============================================================================
TEST    ?= pcie_tl_mixed_test
SEED    ?= $(shell date +%N | cut -c1-8)
# evaluate the default seed once: the same seed for the run, the log and the fsdb name
SEED    := $(SEED)
VERB    ?= UVM_LOW
WAVES   ?= 0
COV     ?= 1
UVM_VER ?= uvm-1.2
# make verdi FSDB=<file> opens a different fsdb (default <test>_<seed>.fsdb)
FSDB    ?= $(TEST)_$(SEED).fsdb

TESTS := pcie_tl_enum_test pcie_tl_rc_mem_test pcie_tl_app_dma_test \
         pcie_tl_mixed_test pcie_tl_mps128_test pcie_tl_fc_stress_test \
         pcie_tl_ur_test pcie_tl_err_test pcie_tl_app_ur_test \
         pcie_tl_poison_test pcie_tl_cpl_timeout_test

# Stage 3 advanced tests (docs/review.md section 7)
TESTS += pcie_adv_tag_test pcie_adv_fc_wrap_test pcie_adv_b2b_test pcie_adv_bar_len_test \
         pcie_adv_cpl_status_test pcie_adv_cov_closure_test pcie_adv_link_flap_test
# Link-down / slow-application regressions for the R-01, R-02 (G-14), R-03 (G-09), T-01 fixes
TESTS += pcie_adv_link_mwr_drop_test pcie_adv_link_fast_flap_test pcie_adv_slow_app_test \
         pcie_adv_link_raw_test pcie_adv_cto_test

VCS_OPTS := -full64 -sverilog -ntb_opts $(UVM_VER) -timescale=1ns/1ps \
            -lca -kdb -debug_access+all +lint=TFIPC-L -assert svaext \
            -top tb_top -l comp.log
ifeq ($(COV),1)
VCS_OPTS += -cm line+cond+fsm+tgl+branch+assert -cm_dir cov.vdb
endif
ifeq ($(WAVES),1)
VCS_OPTS += +define+DUMP_FSDB
endif

# make comp records the COV / WAVES it was built with in simv_opts.mk, and
# make run follows them: WAVES=1 / COV=0 only need to be given to make comp.
-include simv_opts.mk
RUN_COV   := $(if $(SIMV_COV),$(SIMV_COV),$(COV))
RUN_WAVES := $(if $(SIMV_WAVES),$(SIMV_WAVES),$(WAVES))
ifeq ($(RUN_COV),1)
SIM_COV  := -cm line+cond+fsm+tgl+branch+assert -cm_dir cov.vdb -cm_name $(TEST)_$(SEED)
endif
ifeq ($(RUN_WAVES),1)
SIM_WAVE := +WAVE_FILE=$(TEST)_$(SEED).fsdb
endif

comp:
	vcs $(VCS_OPTS) -f rtl.f -f tb.f -o simv
	@printf 'SIMV_COV   := $(COV)\nSIMV_WAVES := $(WAVES)\n' > simv_opts.mk

run:
	./simv +UVM_TESTNAME=$(TEST) +ntb_random_seed=$(SEED) +UVM_VERBOSITY=$(VERB) \
	       $(SIM_COV) $(SIM_WAVE) -l $(TEST)_$(SEED).log

regress: comp
	@rm -f regress.log
	@for t in $(TESTS); do \
	  $(MAKE) --no-print-directory run TEST=$$t SEED=$(SEED) > /dev/null; \
	  r=$$(grep -h -E "TEST (PASSED|FAILED)" $${t}_$(SEED).log || echo "NO RESULT"); \
	  echo "$$t seed=$(SEED) : $$r" | tee -a regress.log; \
	done

cov:
	urg -dir cov.vdb -report urgReport -format both
	@echo "open urgReport/dashboard.html"

verdi:
	@test -f $(FSDB) || { echo "no $(FSDB): make comp WAVES=1, then make run TEST=$(TEST) SEED=$(SEED)"; exit 1; }
	sed 's#@FSDB@#$(CURDIR)/$(FSDB)#g' pcie_tl.rc > verdi_signals.rc
	verdi -dbdir simv.daidir -ssf $(FSDB) -sswr verdi_signals.rc &

# Directed smoke test without UVM (also runs on Verilator: make -f Makefile.verilator)
smoke:
	vcs -full64 -sverilog -timescale=1ns/1ps -f rtl.f ../tb/smoke/tb_smoke.sv -top tb_smoke -o simv_smoke -l smoke_comp.log
	./simv_smoke -l smoke.log

clean:
	rm -rf simv* verdi_signals.rc csrc *.daidir *.log *.key *.vpd *.fsdb *.vcd ucli.key vc_hdrs.h cov.vdb urgReport verdiLog novas* obj_*

.PHONY: comp run regress cov verdi smoke clean
