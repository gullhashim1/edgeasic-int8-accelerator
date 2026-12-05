# EdgeASIC INT8 Accelerator -- Top-Level Simulation and Golden-Model Makefile
#
#   make                run every unit testbench (Datapath, Control, Memory, Golden Regressions)
#   make core           run compute datapath testbenches (PE, Array, SDDU, Accum, Requant)
#   make control        run control layer testbenches (CSR, Descriptor, Dispatcher)
#   make memory         run memory layer testbenches (BSC, Packing FIFO, DMA Master, Router, SRAMs)
#   make requant        run requant directed testbench
#   make requant-golden run requant 5000-beat golden regression
#   make golden         regenerate vectors + run all golden regressions
#   make sweep          multi-seed random regression
#   make model          run Python golden-model self-tests only
#   make clean

IVERILOG := iverilog -g2012
VVP      := vvp
SIM      := sim
PY       := python3

PKG  := rtl/pkg/config_pkg.sv rtl/pkg/types_pkg.sv

VEC_SEEDS ?= 1 7 42 1337 99999
VEC_BEATS ?= 5000

.PHONY: all core control memory e2e boot pe array sddu accum adversarial requant requant-golden wgen tseq silu maxpool elemwise csr desc disp bsc fifo dma router act_sram wgt_sram out_sram pool addr_ops golden sweep model vectors vectors-wk1-16 clean dirs

all: boot core control memory e2e

core: pe array sddu accum adversarial requant requant-golden wgen tseq silu maxpool elemwise

control: csr desc disp

memory: bsc fifo dma router act_sram wgt_sram out_sram pool addr_ops

e2e: dirs vectors-wk1-16
	@echo "=== [E2E] END-TO-END DATAPATH (WEEKS 1-16: Conv2D, CBSx5, Backpressure, C2f, Detect Head) ==="
	@$(IVERILOG) -o $(SIM)/e2e.vvp $(PKG) \
		rtl/core/pe_mac.sv rtl/core/systolic_array_8x8.sv rtl/core/sddu.sv \
		rtl/core/accum_buffer.sv rtl/core/accum_engine.sv rtl/core/requant.sv \
		rtl/core/lut_silu.sv rtl/core/elementwise_unit.sv \
		rtl/core/tile_sequencer.sv rtl/core/weight_load_seq.sv \
		rtl/core/edgeasic_compute_top.sv rtl/core/detect_head_export.sv \
		rtl/control/csr_block.sv rtl/control/descriptor_manager.sv \
		rtl/control/operator_dispatcher.sv rtl/control/perf_counters.sv \
		rtl/top/edgeasic_top.sv tb/tb_e2e_datapath.sv
	@$(VVP) $(SIM)/e2e.vvp

dirs:
	@mkdir -p $(SIM) tb/vectors

# ============================================================================
# Core Compute Datapath Targets (Weeks 5 - 8)
# ============================================================================

boot: dirs
	@echo "=== [0/24] PACKAGE INTEGRITY (TC-BOOT-001) ==="
	@$(IVERILOG) -o $(SIM)/boot.vvp $(PKG) tb/tb_boot_pkg.sv
	@$(VVP) $(SIM)/boot.vvp

pe: dirs
	@echo "=== [1/15] PE MAC ==="
	@$(IVERILOG) -o $(SIM)/pe.vvp $(PKG) rtl/core/pe_mac.sv tb/tb_pe_mac.sv
	@$(VVP) $(SIM)/pe.vvp

array: dirs
	@echo "=== [2/15] 8x8 SYSTOLIC ARRAY ==="
	@$(IVERILOG) -o $(SIM)/array.vvp $(PKG) rtl/core/pe_mac.sv \
		rtl/core/systolic_array_8x8.sv tb/tb_systolic_array_8x8.sv
	@$(VVP) $(SIM)/array.vvp

sddu: dirs
	@echo "=== [3/15] SDDU (Basic Deskew) ==="
	@$(IVERILOG) -o $(SIM)/sddu.vvp $(PKG) rtl/core/sddu.sv tb/tb_SDDU.sv
	@$(VVP) $(SIM)/sddu.vvp
	@echo "=== [3/15] SDDU (Metadata & Data Integrity) ==="
	@$(IVERILOG) -o $(SIM)/sddu_meta.vvp $(PKG) rtl/core/sddu.sv tb/tb_sddu_meta.sv
	@$(VVP) $(SIM)/sddu_meta.vvp

accum: dirs
	@echo "=== [4/15] ACCUMULATOR (directed) ==="
	@$(IVERILOG) -o $(SIM)/accum.vvp $(PKG) rtl/core/accum_buffer.sv \
		rtl/core/accum_engine.sv tb/tb_accum_system.sv
	@$(VVP) $(SIM)/accum.vvp

adversarial: dirs
	@echo "=== [5/15] ACCUMULATOR (adversarial: stall + bypass + overflow) ==="
	@$(IVERILOG) -o $(SIM)/adv.vvp $(PKG) rtl/core/accum_buffer.sv \
		rtl/core/accum_engine.sv 'golden model/tb_accum_adversarial.sv'
	@$(VVP) $(SIM)/adv.vvp

requant: dirs
	@echo "=== [6/15] REQUANT (directed) ==="
	@$(IVERILOG) -o $(SIM)/requant.vvp $(PKG) rtl/core/requant.sv tb/tb_requant.sv
	@$(VVP) $(SIM)/requant.vvp

requant-golden: dirs vectors
	@echo "=== [6/15] REQUANT (golden 5000-beat regression) ==="
	@$(IVERILOG) -o $(SIM)/requant_golden.vvp $(PKG) rtl/core/requant.sv tb/tb_requant_golden.sv
	@$(VVP) $(SIM)/requant_golden.vvp

wgen: dirs
	@echo "=== [WK1-2] CONV2D WINDOW GENERATOR (TC-WGEN-001/002, TC-CONV1X1, TC-STRIDE) ==="
	@$(IVERILOG) -o $(SIM)/wgen.vvp $(PKG) rtl/core/conv2d_window_gen.sv tb/tb_conv2d_window_gen.sv
	@$(VVP) $(SIM)/wgen.vvp

tseq: dirs
	@echo "=== [WK1-2] TILE & WEIGHT-LOAD SEQUENCER (TC-SEQ-001, TC-MASK-001) ==="
	@$(IVERILOG) -o $(SIM)/tseq.vvp $(PKG) rtl/core/tile_sequencer.sv rtl/core/weight_load_seq.sv tb/tb_tile_sequencer.sv
	@$(VVP) $(SIM)/tseq.vvp

silu: dirs vectors-wk1-16
	@echo "=== [WK4] LUT-SILU ACTIVATION (TC-SILU-001/002/003, A-LUT-001) ==="
	@$(IVERILOG) -o $(SIM)/silu.vvp $(PKG) rtl/core/lut_silu.sv tb/tb_lut_silu.sv
	@$(VVP) $(SIM)/silu.vvp

maxpool: dirs vectors-wk1-16
	@echo "=== [WK9] MAXPOOL & SPPF ENGINE (TC-POOL-001/002, TC-SPPF-001) ==="
	@$(IVERILOG) -o $(SIM)/maxpool.vvp $(PKG) rtl/core/maxpool_unit.sv tb/tb_maxpool_unit.sv
	@$(VVP) $(SIM)/maxpool.vvp

elemwise: dirs vectors-wk1-16
	@echo "=== [WK15] ELEMENTWISE RESIDUAL ADD (TC-EW-001/002/003) ==="
	@$(IVERILOG) -o $(SIM)/elemwise.vvp $(PKG) rtl/core/elementwise_unit.sv tb/tb_elementwise_unit.sv
	@$(VVP) $(SIM)/elemwise.vvp

# ============================================================================
# Control Plane Targets (Week 3)
# ============================================================================

csr: dirs
	@echo "=== [7/15] CSR BLOCK (TC-CSR-001/002) ==="
	@$(IVERILOG) -o $(SIM)/csr.vvp $(PKG) rtl/control/csr_block.sv tb/tb_csr_block.sv
	@$(VVP) $(SIM)/csr.vvp

desc: dirs
	@echo "=== [8/15] DESCRIPTOR MANAGER (TC-DESC-001/002) ==="
	@$(IVERILOG) -o $(SIM)/desc.vvp $(PKG) rtl/control/descriptor_manager.sv tb/tb_descriptor_manager.sv
	@$(VVP) $(SIM)/desc.vvp

disp: dirs
	@echo "=== [9/15] OPERATOR DISPATCHER (TC-ERR-001) ==="
	@$(IVERILOG) -o $(SIM)/disp.vvp $(PKG) rtl/control/operator_dispatcher.sv tb/tb_operator_dispatcher.sv
	@$(VVP) $(SIM)/disp.vvp

# ============================================================================
# Memory Plane Targets (Weeks 4 & 9)
# ============================================================================

bsc: dirs
	@echo "=== [10/15] BANK STATE CONTROLLER (TC-BSC-001/002) ==="
	@$(IVERILOG) -o $(SIM)/bsc.vvp $(PKG) rtl/memory/bank_state_controller.sv tb/tb_bank_state_controller.sv
	@$(VVP) $(SIM)/bsc.vvp

fifo: dirs
	@echo "=== [11/15] PACKING FIFO (TC-FIFO-001/002) ==="
	@$(IVERILOG) -o $(SIM)/fifo.vvp $(PKG) rtl/memory/packing_fifo.sv tb/tb_packing_fifo.sv
	@$(VVP) $(SIM)/fifo.vvp

dma: dirs
	@echo "=== [12/15] AXI DMA MASTER (TC-DMA-001/002) ==="
	@$(IVERILOG) -o $(SIM)/dma.vvp $(PKG) rtl/memory/axi_dma_master_abs.sv tb/tb_axi_dma_master_abs.sv
	@$(VVP) $(SIM)/dma.vvp

router: dirs
	@echo "=== [13/15] DMA READ ROUTER (TC-DMA-003) ==="
	@$(IVERILOG) -o $(SIM)/router.vvp $(PKG) rtl/memory/dma_read_router.sv tb/tb_dma_read_router.sv
	@$(VVP) $(SIM)/router.vvp

act_sram: dirs
	@echo "=== [14/15] ACTIVATION SRAM (TC-MEM-001) ==="
	@$(IVERILOG) -o $(SIM)/act_sram.vvp $(PKG) rtl/memory/activation_sram.sv tb/tb_activation_sram.sv
	@$(VVP) $(SIM)/act_sram.vvp

wgt_sram: dirs
	@echo "=== [14/15] WEIGHT SRAM (TC-MEM-001) ==="
	@$(IVERILOG) -o $(SIM)/wgt_sram.vvp $(PKG) rtl/memory/weight_sram.sv tb/tb_weight_sram.sv
	@$(VVP) $(SIM)/wgt_sram.vvp

out_sram: dirs
	@echo "=== [15/17] OUTPUT SRAM (TC-MEM-001) ==="
	@$(IVERILOG) -o $(SIM)/out_sram.vvp $(PKG) rtl/memory/output_sram.sv tb/tb_output_sram.sv
	@$(VVP) $(SIM)/out_sram.vvp

pool: dirs
	@echo "=== [16/17] POOLING ADDRESS GENERATOR (TC-POOL-001/002) ==="
	@$(IVERILOG) -o $(SIM)/pool.vvp $(PKG) rtl/memory/pooling_address_gen.sv tb/tb_pooling_address_gen.sv
	@$(VVP) $(SIM)/pool.vvp

addr_ops: dirs
	@echo "=== [17/17] ADDRESSING OPERATOR UNIT (TC-CAT/SPLIT/UP) ==="
	@$(IVERILOG) -o $(SIM)/addr_ops.vvp $(PKG) rtl/memory/addressing_operator_unit.sv tb/tb_addressing_ops.sv
	@$(VVP) $(SIM)/addr_ops.vvp

# ============================================================================
# Golden Model & Regression Targets
# ============================================================================

model:
	@echo "=== GOLDEN MODEL SELF-TESTS ==="
	@$(PY) 'golden model/test_model.py'

vectors: dirs
	@$(PY) 'golden model/gen_vectors.py' --target all --beats $(VEC_BEATS) --out tb/vectors

vectors-wk1-16: dirs
	@$(PY) 'golden model/gen_wk1_16_vectors.py' --out tb/vectors/wk1_16

golden: dirs model vectors requant-golden
	@echo "=== ACCUMULATOR GOLDEN MODEL REGRESSION ==="
	@$(IVERILOG) -o $(SIM)/golden.vvp $(PKG) rtl/core/accum_buffer.sv \
		rtl/core/accum_engine.sv 'golden model/tb_accum_golden.sv'
	@$(VVP) $(SIM)/golden.vvp

# Multi-seed sweep across both Accumulator and Requant
sweep: dirs
	@$(IVERILOG) -o $(SIM)/golden.vvp $(PKG) rtl/core/accum_buffer.sv \
		rtl/core/accum_engine.sv 'golden model/tb_accum_golden.sv'
	@$(IVERILOG) -o $(SIM)/req_gold.vvp $(PKG) rtl/core/requant.sv tb/tb_requant_golden.sv
	@fail=0; \
	for s in $(VEC_SEEDS); do \
		echo "--- Running seed $$s ---"; \
		$(PY) 'golden model/gen_vectors.py' --target all --beats $(VEC_BEATS) --seed $$s --out tb/vectors >/dev/null; \
		r_acc=$$($(VVP) $(SIM)/golden.vvp 2>/dev/null | grep RESULT | sed 's/.*: //'); \
		r_req=$$($(VVP) $(SIM)/req_gold.vvp 2>/dev/null | grep RESULT | sed 's/.*: //'); \
		echo "  [ACCUM]   seed $$s: $$r_acc"; \
		echo "  [REQUANT] seed $$s: $$r_req"; \
		case "$$r_acc" in PASS*) ;; *) fail=1 ;; esac; \
		case "$$r_req" in PASS*) ;; *) fail=1 ;; esac; \
	done; \
	if [ $$fail -ne 0 ]; then echo "SWEEP FAILED"; exit 1; fi; \
	echo "SWEEP PASSED (ALL SEEDS 100% BIT-EXACT)"

clean:
	@rm -rf $(SIM) tb/vectors 'golden model'/__pycache__
	@echo "cleaned"
