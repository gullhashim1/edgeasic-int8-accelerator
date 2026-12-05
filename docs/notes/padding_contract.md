# Conv2D Padding Contract (Week 1 Freeze)

- **Decision**: **Option A — Zero-Beat Injection** (Architecture Spec §13.1).
- **RTL Implementation**: `rtl/core/conv2d_window_gen.sv`
  - For every `(oh, ow, kh, kw, ic)` tuple, signed input coordinates are computed as:
    `ih = oh * stride + kh - pad`, `iw = ow * stride + kw - pad`.
  - When `ih < 0 || ih >= in_h || iw < 0 || iw >= in_w`, `is_pad = 1`, `act_rd_en = 0`, `act_rd_addr = 0`, and zero-valued INT8 activations are injected into the compute spine.
- **Consequences**:
  - Tile cycle counts are data-independent; `tile_sequencer` `k_tile_first`/`k_tile_last` and `acc_addr` timing remain strictly deterministic.
  - `mac_active_beat` is gated by `!is_pad` so `MAC_ACTIVE_CYCLES` excludes zero-injected padding beats and masked lanes (`A-PERF-001`).
- **Verification**: `TC-WGEN-001`, `TC-WGEN-002`, `TC-CONV1X1-001`, `TC-STRIDE-001`, `TC-E2E-001`.
