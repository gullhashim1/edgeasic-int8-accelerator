# Raw Detection Tensor Export Layout Specification (Week 16)

- **RTL Implementation**: `rtl/core/detect_head_export.sv`
- **Python Reference**: `pack_raw_export_nhwc()` in `golden model/edgeasic_model.py`
- **Layout Contract (`TC-HEAD-001`, `TC-HEAD-002`, `TC-HEAD-003`)**:
  - Three detection head scales are exported independently with `scale_id` ∈ `{0 (P3/8), 1 (P4/16), 2 (P5/32)}`.
  - Element format: signed INT8 (`ACT_NONE`, post-requantization raw logits/offsets).
  - Tensor byte order: **NHWC** (channel contiguous within each pixel, pixels contiguous along `W`, rows ordered along `H`).
  - **Row Padding Alignment**: each spatial row of length `row_bytes = det_w * det_c` is zero-padded at the tail to a multiple of **64 bytes** (`ROW_ALIGN = 64`, matching one 512-bit AXI beat):
    `padded_row_bytes = ceil(row_bytes / 64) * 64`.
  - Total exported bytes per scale: `det_h * padded_row_bytes`, reported on `bytes_exported`.
  - Host software performs box decoding, confidence filtering, and NMS directly from the exported raw buffers.
