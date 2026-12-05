# Addressing-Only Operators Proof Note (Week 10)

All three tensor-restructuring operators in YOLOv8n (`OP_CONCAT`, `OP_SPLIT`, `OP_UPSAMPLE`) perform zero arithmetic and require **zero new compute datapath** beyond address translation (`rtl/memory/addressing_operator_unit.sv`):

1. **Channel Concatenation (`OP_CONCAT`, `TC-CAT-001`)**:
   - Adjacent NHWC channel writes using destination base/channel offset (or strided channel offset as verified in `maxpool_unit.sv` SPPF concatenation `TC-SPPF-001`).
2. **Channel Split (`OP_SPLIT`, `TC-SPLIT-001`)**:
   - Strided base-plus-offset NHWC view read:
     `read_addr = src_base + ((cur_h * dim_w + cur_w) * src_c_stride + split_offset + cur_c)`.
   - **Descriptor gap documented and resolved**: source pixel channel stride (`src_c_stride`) must be carried separately from copied channel count (`dim_c`) so pixels after index 0 advance by the full source channel width rather than the slice width.
3. **2× Nearest-Neighbour Upsample (`OP_UPSAMPLE`, `TC-UP-001`)**:
   - Read-address repeat pattern writing each `(cur_h, cur_w, cur_c)` element to the 2×2 spatial block `(2*cur_h + rh, 2*cur_w + rw, cur_c)`.
