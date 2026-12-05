# Layer-Boundary, Quiescence, and Graph Re-Entry Contract (Weeks 5–6, 8, 12–13)

1. **Layer-Boundary Parameter Switching (`TC-CHAIN-001`, `TC-PARAM-001`)**:
   - `edgeasic_compute_top` latches layer-level drain parameters (`act_mode`, `residual_en`, `res_scale0`, `res_scale1`, `res_shift`, `lut_active_bank`) atomically on `start && !busy`.
   - `lut_silu` is double-buffered across Bank 0 and Bank 1 so the next layer's 256-entry SiLU table can be DMA-loaded into the inactive bank while the active layer streams with zero stall cycles (`TC-SILU-002`).
2. **Descriptor-Boundary Quiescence & Zero Leakage (Weeks 6 & 12)**:
   - After the final `M` row of every `(n_tile, k_tile)` sub-tile, `tile_sequencer` executes `DRAIN_CYCLES = 2*ARRAY_N + 2 = 18` enabled flush cycles before requesting the next weight load (`wgt_load_req`) or asserting `done`.
   - `weight_load_seq` enforces a hardware interlock (`!compute_streaming`) so weights are never overwritten while data is in flight.
   - Because `accum_engine` seeds from `bias + psum` whenever `k_tile_first = 1`, no residual accumulator or SRAM state leaks across layers, descriptor boundaries, or non-linear branch rejoins (Week 13).
3. **Engine `busy`/`done` Contract for `graph_scheduler` (Week 12)**:
   - `engine_busy` stays high continuously from accepted `START` until the final drained output beat has been emitted and all internal pipelines (`act_skew`, `systolic_array_8x8`, `sddu`, `accum_engine`) are quiescent.
   - `engine_done` pulses high for exactly one clock cycle upon transition back to `IDLE`.
4. **Global Backpressure & Cycle Accounting (`TC-CHAIN-003`, `TC-PERF-001`, `A-PERF-001`)**:
   - Deasserting `compute_enable` freezes `tile_sequencer`, `act_skew`, metadata pipelines, `systolic_array_8x8`, `sddu`, and `accum_engine` in lockstep, gating `out_valid` to prevent duplicate capture.
   - `perf_counters` tracks `TOTAL_CYCLES`, `COMPUTE_CYCLES`, `DMA_WAIT_CYCLES`, `STALL_CYCLES`, `WRITEBACK_CYCLES`, and `MAC_ACTIVE_CYCLES` (`MAC_ACTIVE_CYCLES <= COMPUTE_CYCLES`), exposed strictly through CSRs `0x60..0x74`.
