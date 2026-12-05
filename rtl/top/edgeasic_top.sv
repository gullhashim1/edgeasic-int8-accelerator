// rtl/top/edgeasic_top.sv
// EdgeASIC v5.0 Top-Level Integration Shell (Weeks 1-16)
// Integrates the control plane (CSR, descriptor manager, dispatcher, tensor table,
// performance counters), compute spine (edgeasic_compute_top), and between-layer
// engines (maxpool_unit, detect_head_export) behind clean host CSR and memory ports.
`timescale 1ns/1ps

import config_pkg::*;
import types_pkg::*;

module edgeasic_top (
    input  logic                              clk,
    input  logic                              rst_n,

    // Host CSR Interface
    input  logic                              csr_cs,
    input  logic                              csr_we,
    input  logic [7:0]                        csr_addr,
    input  logic [31:0]                       csr_wdata,
    output logic [31:0]                       csr_rdata,

    // Descriptor Shadow Staging Inputs
    input  logic                              desc_commit_pulse,
    input  op_type_e                          csr_op_type,
    input  act_mode_e                         csr_act_mode,
    input  logic [AXI_ADDR_W-1:0]             csr_a_base,
    input  logic [AXI_ADDR_W-1:0]             csr_w_base,
    input  logic [AXI_ADDR_W-1:0]             csr_o_base,
    input  logic [15:0]                       csr_m,
    input  logic [15:0]                       csr_n,
    input  logic [15:0]                       csr_k,
    input  logic                              csr_partial_tile_en,
    input  logic                              csr_residual_en,
    input  logic [SCALE_W-1:0]                csr_res_scale0,
    input  logic [SCALE_W-1:0]                csr_res_scale1,
    input  logic [SHIFT_W-1:0]                csr_res_shift,
    input  logic [TENSOR_ID_W-1:0]            csr_dst_tensor_id,

    // Compute Backpressure & LUT Reload Interface
    input  logic                              compute_enable,
    input  logic                              dma_waiting,
    input  logic                              lut_wr_en,
    input  logic                              lut_wr_bank,
    input  logic [OUT_W-1:0]                  lut_wr_addr,
    input  logic signed [OUT_W-1:0]           lut_wr_data,
    input  logic                              lut_load_done,
    input  logic                              lut_invalidate,
    input  logic                              lut_active_bank,

    // Compute Operand Memory Interfaces
    output logic [15:0]                       act_req_m,
    output logic [15:0]                       act_req_k_base,
    output logic [ARRAY_N-1:0]                act_req_k_mask,
    output logic                              act_req_valid,
    input  logic signed [ARRAY_N*ACT_W-1:0]   act_row_bus,

    output logic                              wgt_rd_en,
    output logic [15:0]                       wgt_rd_k_base,
    output logic [15:0]                       wgt_rd_n_base,
    output logic [$clog2(ARRAY_N)-1:0]        wgt_rd_row,
    input  logic signed [ARRAY_N*WGT_W-1:0]   wgt_rd_data,

    output logic [CHAN_W-1:0]                 bias_chan_base,
    input  logic signed [ARRAY_N*BIAS_W-1:0]  bias_in_bus,
    output logic [CHAN_W-1:0]                 quant_chan_base,
    input  logic [ARRAY_N*SCALE_W-1:0]        scale_in_bus,
    input  logic [ARRAY_N*SHIFT_W-1:0]        shift_in_bus,

    output logic [15:0]                       res_req_m,
    output logic [CHAN_W-1:0]                 res_req_n_base,
    input  logic signed [ARRAY_N*OUT_W-1:0]   res_in_bus,

    // Drained INT8 Output Stream
    output logic                              out_valid,
    output logic [15:0]                       out_m_idx,
    output logic [CHAN_W-1:0]                 out_n_base,
    output logic [ACC_ADDR_W-1:0]             out_acc_addr,
    output logic [ARRAY_N-1:0]                out_lane_valid,
    output logic [TENSOR_ID_W-1:0]            out_dst_tensor_id,
    output logic signed [ARRAY_N*OUT_W-1:0]   out_data_bus,

    // Layer Completion & Interrupt Status
    output logic                              commit_accept,
    output logic                              engine_busy,
    output logic                              engine_done,
    output logic                              irq_out
);

    logic        ctrl_start;
    logic        ctrl_soft_reset;
    logic        ctrl_perf_clear;
    logic        ctrl_irq_enable;

    descriptor_t active_desc;

    logic        conv_gemm_en;
    logic        conv2d_en;
    logic        maxpool_sppf_en;
    logic        lut_silu_en;
    logic        raw_export_en;
    logic        addressing_only_op;
    logic        err_unsupported_op;

    logic        core_start;
    logic        core_busy;
    logic        core_done;
    logic        core_mac_active;
    logic        core_wb_active;
    logic        core_stalled;
    logic        core_err_shape;
    logic        core_err_lut;

    logic [31:0] perf_total_cycles;
    logic [31:0] perf_compute_cycles;
    logic [31:0] perf_dma_wait_cycles;
    logic [31:0] perf_stall_cycles;
    logic [31:0] perf_writeback_cycles;
    logic [31:0] perf_mac_active_cycles;

    assign core_start  = conv_gemm_en || conv2d_en;
    assign engine_busy = core_busy;
    assign engine_done = core_done;
    assign irq_out     = ctrl_irq_enable && (core_done || err_unsupported_op || core_err_shape || core_err_lut);

    csr_block u_csr (
        .clk                   (clk),
        .rst_n                 (rst_n),
        .cs                    (csr_cs),
        .we                    (csr_we),
        .addr                  (csr_addr),
        .wdata                 (csr_wdata),
        .rdata                 (csr_rdata),
        .ctrl_start            (ctrl_start),
        .ctrl_soft_reset       (ctrl_soft_reset),
        .ctrl_perf_clear       (ctrl_perf_clear),
        .ctrl_irq_enable       (ctrl_irq_enable),
        .engine_busy           (engine_busy),
        .engine_done           (engine_done),
        .err_unsupported_op    (err_unsupported_op),
        .err_axi_boundary      (1'b0),
        .err_shape             (core_err_shape || core_err_lut),
        .err_bsc               (1'b0),
        .perf_total_cycles     (perf_total_cycles),
        .perf_compute_cycles   (perf_compute_cycles),
        .perf_dma_wait_cycles  (perf_dma_wait_cycles),
        .perf_stall_cycles     (perf_stall_cycles),
        .perf_writeback_cycles (perf_writeback_cycles),
        .perf_mac_active_cycles(perf_mac_active_cycles)
    );

    descriptor_manager u_desc_mgr (
        .clk              (clk),
        .rst_n            (rst_n),
        .desc_commit_pulse(desc_commit_pulse),
        .csr_op_type      (csr_op_type),
        .csr_act_mode     (csr_act_mode),
        .csr_a_base       (csr_a_base),
        .csr_w_base       (csr_w_base),
        .csr_o_base       (csr_o_base),
        .csr_m            (csr_m),
        .csr_n            (csr_n),
        .csr_k            (csr_k),
        .engine_busy      (engine_busy),
        .commit_accept    (commit_accept),
        .active_desc      (active_desc)
    );

    operator_dispatcher u_dispatcher (
        .clk                 (clk),
        .rst_n               (rst_n),
        .start_dispatch      (ctrl_start),
        .desc                (active_desc),
        .conv_gemm_en        (conv_gemm_en),
        .conv2d_en           (conv2d_en),
        .maxpool_sppf_en     (maxpool_sppf_en),
        .lut_silu_en         (lut_silu_en),
        .raw_export_en       (raw_export_en),
        .addressing_only_op  (addressing_only_op),
        .error_unsupported_op(err_unsupported_op)
    );

    edgeasic_compute_top u_compute (
        .clk               (clk),
        .rst_n             (rst_n),
        .enable            (compute_enable),
        .start             (core_start),
        .soft_reset        (ctrl_soft_reset),
        .dim_m             (active_desc.m),
        .dim_n             (active_desc.n),
        .dim_k             (active_desc.k),
        .act_mode          (active_desc.act_mode),
        .partial_tile_en   (csr_partial_tile_en),
        .residual_en       (csr_residual_en),
        .res_scale0        (csr_res_scale0),
        .res_scale1        (csr_res_scale1),
        .res_shift         (csr_res_shift),
        .dst_tensor_id     (csr_dst_tensor_id),
        .lut_wr_en         (lut_wr_en),
        .lut_wr_bank       (lut_wr_bank),
        .lut_wr_addr       (lut_wr_addr),
        .lut_wr_data       (lut_wr_data),
        .lut_load_done     (lut_load_done),
        .lut_invalidate    (lut_invalidate),
        .lut_active_bank   (lut_active_bank),
        .act_req_m         (act_req_m),
        .act_req_k_base    (act_req_k_base),
        .act_req_k_mask    (act_req_k_mask),
        .act_req_valid     (act_req_valid),
        .act_row_bus       (act_row_bus),
        .wgt_rd_en         (wgt_rd_en),
        .wgt_rd_k_base     (wgt_rd_k_base),
        .wgt_rd_n_base     (wgt_rd_n_base),
        .wgt_rd_row        (wgt_rd_row),
        .wgt_rd_data       (wgt_rd_data),
        .bias_chan_base    (bias_chan_base),
        .bias_in_bus       (bias_in_bus),
        .quant_chan_base   (quant_chan_base),
        .scale_in_bus      (scale_in_bus),
        .shift_in_bus      (shift_in_bus),
        .res_req_m         (res_req_m),
        .res_req_n_base    (res_req_n_base),
        .res_in_bus        (res_in_bus),
        .out_valid         (out_valid),
        .out_m_idx         (out_m_idx),
        .out_n_base        (out_n_base),
        .out_acc_addr      (out_acc_addr),
        .out_lane_valid    (out_lane_valid),
        .out_dst_tensor_id (out_dst_tensor_id),
        .out_data_bus      (out_data_bus),
        .busy              (core_busy),
        .done              (core_done),
        .mac_active        (core_mac_active),
        .writeback_active  (core_wb_active),
        .pipeline_stalled  (core_stalled),
        .err_shape         (core_err_shape),
        .err_lut_not_loaded(core_err_lut)
    );

    perf_counters u_perf (
        .clk              (clk),
        .rst_n            (rst_n),
        .perf_clear       (ctrl_perf_clear),
        .counting_active  (core_busy || core_start),
        .compute_busy     (core_busy),
        .dma_waiting      (dma_waiting),
        .pipeline_stall   (core_stalled),
        .writeback_busy   (core_wb_active),
        .mac_active       (core_mac_active),
        .total_cycles     (perf_total_cycles),
        .compute_cycles   (perf_compute_cycles),
        .dma_wait_cycles  (perf_dma_wait_cycles),
        .stall_cycles     (perf_stall_cycles),
        .writeback_cycles (perf_writeback_cycles),
        .mac_active_cycles(perf_mac_active_cycles)
    );

endmodule
