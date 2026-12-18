#==========================================================================
# MutantHunt-I2C
#
#   make            build the simulation
#   make run TEST=smoke [SEED=1] [WAVES=1] [VERB=2]
#   make regress     run the whole suite
#   make mutants     run the mutation campaign
#   make waves TEST=smoke
#   make lint        Yosys elaboration of the RTL
#   make clean
#
# RTL_DIR/BUILD are overridable so the mutation harness can build a mutated
# copy of the RTL without touching the working tree.
#==========================================================================

RTL_DIR ?= rtl
BUILD   ?= build
RESULTS ?= results

TEST ?= smoke
SEED ?= 1
VERB ?= 1

IVERILOG ?= iverilog
VVP      ?= vvp
PYTHON   ?= python3

RTL := $(RTL_DIR)/i2c_pkg.sv \
       $(RTL_DIR)/i2c_bit_ctrl.sv \
       $(RTL_DIR)/i2c_byte_ctrl.sv \
       $(RTL_DIR)/i2c_master.sv

TB  := tb/tb_log.sv \
       tb/apb_master_bfm.sv \
       tb/i2c_slave_model.sv \
       tb/i2c_other_master.sv \
       tb/i2c_monitor.sv \
       tb/i2c_coverage.sv \
       tb/i2c_scoreboard.sv \
       tb/i2c_reg_api.sv \
       tb/tb_top.sv

SIM  := $(BUILD)/sim.vvp
ARGS := +TEST=$(TEST) +SEED=$(SEED) +VERB=$(VERB)
ifdef WAVES
ARGS += +WAVES
endif

.PHONY: all run test-prescale regress mutants waves lint clean

all: $(SIM)

$(SIM): $(RTL) $(TB) tb/tests/i2c_tests.svh
	@mkdir -p $(BUILD) $(RESULTS)
	$(IVERILOG) -g2012 -Wall -Itb/tests -s tb_top -o $(SIM) $(RTL) $(TB)

run: $(SIM)
	@mkdir -p $(RESULTS)
	$(VVP) $(SIM) $(ARGS)

test-prescale: $(BUILD)/prescale.vvp
	$(VVP) $<

$(BUILD)/prescale.vvp: $(RTL) tb/tb_prescale_snapshot.sv
	@mkdir -p $(BUILD)
	$(IVERILOG) -g2012 -s tb_prescale_snapshot -o $@ $(RTL) tb/tb_prescale_snapshot.sv

regress: $(SIM) test-prescale
	$(PYTHON) scripts/regress.py

mutants:
	$(PYTHON) scripts/mutate.py

waves:
	$(MAKE) run TEST=$(TEST) WAVES=1
	gtkwave $(RESULTS)/$(TEST).vcd &

# Elaborate the DUT on its own, then the whole environment, with warnings
# on.  This catches undriven nets, width mismatches and missing ports
# without running a simulation.
#
# Note: Yosys 0.52 cannot parse SystemVerilog package imports, so it is not
# used as the lint engine here; synthesis checking is left to vendor tools.
lint:
	@mkdir -p $(RESULTS)
	$(IVERILOG) -g2012 -Wall -tnull -s i2c_master $(RTL)
	$(IVERILOG) -g2012 -Wall -tnull -Itb/tests -s tb_top $(RTL) $(TB)
	@echo "lint: clean"

clean:
	rm -rf $(BUILD) $(RESULTS) mutants/work
