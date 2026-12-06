// rtl/core/edgeasic_compute_top.sv
// EdgeASIC v5.0 Integrated Compute Spine (Weeks 1-8, 11-16)
// Wires: tile_sequencer + weight_load_seq + input_skew -> systolic_array_8x8
//        -> sddu -> accum_engine (+ accum_buffer) -> requant -> lut_silu
//        -> elementwise_unit
// Features:
//  - Arbitrary (M, N, K) tiling with partial-tile M/N/K lane masking
//  - Matched-delay dynamic metadata pipeline (lane_valid, out_chan_base, dst_tensor_id, cur_m)
//  - Stall-safe global backpressure (enable freezes all stages in lockstep)
//  - Clean sub-tile drain & descriptor-boundary quiescence (zero state leakage)
//  - Stall-free double-buffered per-layer SiLU LUT reload + A-LUT-001 guard
//  - Dual-scale INT8 residual add in the drain path
`timescale 1ns/1ps

import config_pkg::*;
import types_pkg::*;

module edgeasic_compute_top (
    input  logic                              clk,
    input  logic                              rst_n,
    input  logic                              enable,       // Global compute stall/backpressure control (1=run, 0=freeze)
    input  logic                              start,
    input  logic                              soft_reset,

    // Layer Configuration (latched at start / layer boundary)
    input  logic [15:0]                       dim_m,
    input  logic [15:0]                       dim_n,
    input  logic [15:0]                       dim_k,
    input  act_mode_e                         act_mode,
    input  logic                              partial_tile_en,
    input  logic                              residual_en,
    input  logic [SCALE_W-1:0]                res_scale0,
    input  logic [SCALE_W-1:0]                res_scale1,
    input  logic [SHIFT_W-1:0]                res_shift,
    input  logic [TENSOR_ID_W-1:0]            dst_tensor_id,

    // SiLU LUT Reload & Active Bank Control (Week 4)
    input  logic                              lut_wr_en,
    input  logic                              lut_wr_bank,
    input  logic [OUT_W-1:0]                  lut_wr_addr,
    input  logic signed [OUT_W-1:0]           lut_wr_data,
    input  logic                              lut_load_done,
    input  logic                              lut_invalidate,
    input  logic                              lut_active_bank,

    // Activation Operand Feed (8 INT8 K-elements for current (cur_m, tile_k_base))
    output logic [15:0]                       act_req_m,
    output logic [15:0]                       act_req_k_base,
    output logic [ARRAY_N-1:0]                act_req_k_mask,
    output logic                              act_req_valid,
    input  logic signed [ARRAY_N*ACT_W-1:0]   act_row_bus,

    // Synchronous 1-cycle Weight SRAM Read Interface (row 0..7 of (tile_k_base, tile_n_base))
    output logic                              wgt_rd_en,
    output logic [15:0]                       wgt_rd_k_base,
    output logic [15:0]                       wgt_rd_n_base,
    output logic [$clog2(ARRAY_N)-1:0]        wgt_rd_row,
    input  logic signed [ARRAY_N*WGT_W-1:0]   wgt_rd_data,

    // Per-Channel Bias, Scale & Shift Lookup (full 16-bit output channel base, supports N > 256)
    output logic [15:0]                       bias_chan_base,
    input  logic signed [ARRAY_N*BIAS_W-1:0]  bias_in_bus,
    output logic [15:0]                       quant_chan_base,
    input  logic [ARRAY_N*SCALE_W-1:0]        scale_in_bus,
    input  logic [ARRAY_N*SHIFT_W-1:0]        shift_in_bus,

    // Residual Branch Operand Lookup (aligned with drain output (out_m_idx, out_n_base))
    output logic [15:0]                       res_req_m,
    output logic [15:0]                       res_req_n_base,
    input  logic signed [ARRAY_N*OUT_W-1:0]   res_in_bus,

    // Drained INT8 Output Stream
    output logic                              out_valid,
    output logic [15:0]                       out_m_idx,
    output logic [15:0]                       out_n_base,
    output logic [ACC_ADDR_W-1:0]             out_acc_addr,
    output logic [ARRAY_N-1:0]                out_lane_valid,
    output logic [TENSOR_ID_W-1:0]            out_dst_tensor_id,
    output logic signed [ARRAY_N*OUT_W-1:0]   out_data_bus,

    // Engine Status, Utilization & Error Flags
    output logic                              busy,
    output logic                              done,
    output logic                              mac_active,
    output logic                              writeback_active,
    output logic                              pipeline_stalled,
    output logic                              err_shape,
    output logic                              err_lut_not_loaded
);

    localparam int SDDU_DELAY = ARRAY_N - 1; // 7 cycles

    // Latched layer parameters (allows next-layer parameter staging without corrupting active layer)
    act_mode_e            cfg_act_mode;
    logic                 cfg_residual_en;
    logic [SCALE_W-1:0]   cfg_res_scale0;
    logic [SCALE_W-1:0]   cfg_res_scale1;
    logic [SHIFT_W-1:0]   cfg_res_shift;
    logic                 cfg_lut_bank;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            cfg_act_mode    <= ACT_NONE;
            cfg_residual_en <= 1'b0;
            cfg_res_scale0  <= '0;
            cfg_res_scale1  <= '0;
            cfg_res_shift   <= '0;
            cfg_lut_bank    <= 1'b0;
        end else if (start && !busy) begin
            cfg_act_mode    <= act_mode;
            cfg_residual_en <= residual_en;
            cfg_res_scale0  <= res_scale0;
            cfg_res_scale1  <= res_scale1;
            cfg_res_shift   <= res_shift;
            cfg_lut_bank    <= lut_active_bank;
        end
    end

    // =========================================================================
    // 1. Tile Sequencer & Weight-Load Sequencer
    // =========================================================================
    logic                   wgt_load_req;
    logic                   wgt_load_done;
    logic                   wgt_seq_busy;
    logic [15:0]            tile_m_base, tile_n_base, tile_k_base, cur_m;
    logic                   m_row_valid;
    logic [ARRAY_N-1:0]     k_lane_valid;
    pipe_meta_t             seq_meta;
    logic                   compute_streaming;
    logic                   seq_mac_active;
    logic                   seq_busy;
    logic                   seq_done;

    tile_sequencer u_tile_seq (
        .clk              (clk),
        .rst_n            (rst_n),
        .enable           (enable),
        .start            (start),
        .soft_reset       (soft_reset),
        .dim_m            (dim_m),
        .dim_n            (dim_n),
        .dim_k            (dim_k),
        .partial_tile_en  (partial_tile_en),
        .dst_tensor_id    (dst_tensor_id),
        .wgt_load_req     (wgt_load_req),
        .wgt_load_done    (wgt_load_done),
        .tile_m_base      (tile_m_base),
        .tile_n_base      (tile_n_base),
        .tile_k_base      (tile_k_base),
        .cur_m            (cur_m),
        .m_row_valid      (m_row_valid),
        .k_lane_valid     (k_lane_valid),
        .meta_out         (seq_meta),
        .compute_streaming(compute_streaming),
        .mac_active       (seq_mac_active),
        .busy             (seq_busy),
        .done             (seq_done),
        .err_shape        (err_shape)
    );

    logic [ARRAY_N-1:0]              wgt_load_vec;
    logic signed [ARRAY_N*WGT_W-1:0] wgt_out_bus;

    weight_load_seq u_wgt_seq (
        .clk              (clk),
        .rst_n            (rst_n),
        .start_load       (wgt_load_req),
        .compute_streaming(compute_streaming),
        .wgt_rd_en        (wgt_rd_en),
        .wgt_rd_row       (wgt_rd_row),
        .wgt_rd_data      (wgt_rd_data),
        .wgt_load_vec     (wgt_load_vec),
        .wgt_out_bus      (wgt_out_bus),
        .busy             (wgt_seq_busy),
        .done             (wgt_load_done)
    );

    assign wgt_rd_k_base  = tile_k_base;
    assign wgt_rd_n_base  = tile_n_base;

    assign act_req_m      = cur_m;
    assign act_req_k_base = tile_k_base;
    assign act_req_k_mask = k_lane_valid;
    assign act_req_valid  = seq_meta.valid;

    assign busy             = seq_busy || wgt_seq_busy;
    assign done             = seq_done;
    assign mac_active       = seq_mac_active;
    assign pipeline_stalled = compute_streaming && !enable;

    // Global pipeline enable: runs strictly during compute_streaming when not stalled
    logic pipe_enable;
    assign pipe_enable = enable && compute_streaming;

    // =========================================================================
    // 2. Input Activation Triangular Skew Unit (row r delayed by r cycles)
    // =========================================================================
    logic signed [ACT_W-1:0] masked_act [0:ARRAY_N-1];
    logic signed [ACT_W-1:0] act_skew_pipe [0:ARRAY_N-1][0:ARRAY_N-2];
    logic signed [ARRAY_N*ACT_W-1:0] array_act_in_bus;

    always_comb begin
        for (int r = 0; r < ARRAY_N; r++) begin
            if (seq_meta.valid && m_row_valid && k_lane_valid[r]) begin
                masked_act[r] = act_row_bus[r*ACT_W +: ACT_W];
            end else begin
                masked_act[r] = '0;
            end
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (int r = 0; r < ARRAY_N; r++) begin
                for (int s = 0; s < ARRAY_N - 1; s++) begin
                    act_skew_pipe[r][s] <= '0;
                end
            end
        end else if (soft_reset) begin
            for (int r = 0; r < ARRAY_N; r++) begin
                for (int s = 0; s < ARRAY_N - 1; s++) begin
                    act_skew_pipe[r][s] <= '0;
                end
            end
        end else if (pipe_enable) begin
            for (int r = 0; r < ARRAY_N; r++) begin
                act_skew_pipe[r][0] <= masked_act[r];
                for (int s = 1; s < ARRAY_N - 1; s++) begin
                    act_skew_pipe[r][s] <= act_skew_pipe[r][s-1];
                end
            end
        end
    end

    generate
        for (genvar r = 0; r < ARRAY_N; r++) begin : gen_act_skew_out
            if (r == 0) begin
                assign array_act_in_bus[r*ACT_W +: ACT_W] = masked_act[0];
            end else begin
                assign array_act_in_bus[r*ACT_W +: ACT_W] = act_skew_pipe[r][r-1];
            end
        end
    endgenerate

    // =========================================================================
    // 3. Matched-Delay Dynamic Metadata Pipeline
    //    - 8 stages (ARRAY_N) to match systolic array col-0 exit -> feeds SDDU
    //    - 7 stages (SDDU_DELAY) to match SDDU deskew -> aligns with accum S1
    //    - 1 stage to match accum_engine S1->S2 -> aligns with requant/silu/ew
    // =========================================================================
    pipe_meta_t  arr_meta_pipe  [0:ARRAY_N-1];
    logic [15:0] arr_m_pipe     [0:ARRAY_N-1];
    logic [15:0] arr_n_pipe     [0:ARRAY_N-1];

    pipe_meta_t  sddu_meta_pipe [0:SDDU_DELAY-1];
    logic [15:0] sddu_m_pipe    [0:SDDU_DELAY-1];
    logic [15:0] sddu_n_pipe    [0:SDDU_DELAY-1];

    pipe_meta_t  acc_s1_meta;
    logic [15:0] acc_s1_m;
    logic [15:0] acc_s1_n;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (int i = 0; i < ARRAY_N; i++) begin
                arr_meta_pipe[i] <= '0;
                arr_m_pipe[i]    <= '0;
                arr_n_pipe[i]    <= '0;
            end
            for (int i = 0; i < SDDU_DELAY; i++) begin
                sddu_meta_pipe[i] <= '0;
                sddu_m_pipe[i]    <= '0;
                sddu_n_pipe[i]    <= '0;
            end
            acc_s1_meta <= '0;
            acc_s1_m    <= '0;
            acc_s1_n    <= '0;
        end else if (soft_reset) begin
            for (int i = 0; i < ARRAY_N; i++) begin
                arr_meta_pipe[i] <= '0;
                arr_m_pipe[i]    <= '0;
                arr_n_pipe[i]    <= '0;
            end
            for (int i = 0; i < SDDU_DELAY; i++) begin
                sddu_meta_pipe[i] <= '0;
                sddu_m_pipe[i]    <= '0;
                sddu_n_pipe[i]    <= '0;
            end
            acc_s1_meta <= '0;
            acc_s1_m    <= '0;
            acc_s1_n    <= '0;
        end else if (pipe_enable) begin
            arr_meta_pipe[0] <= seq_meta;
            arr_m_pipe[0]    <= cur_m;
            arr_n_pipe[0]    <= tile_n_base;
            for (int i = 1; i < ARRAY_N; i++) begin
                arr_meta_pipe[i] <= arr_meta_pipe[i-1];
                arr_m_pipe[i]    <= arr_m_pipe[i-1];
                arr_n_pipe[i]    <= arr_n_pipe[i-1];
            end

            sddu_meta_pipe[0] <= arr_meta_pipe[ARRAY_N-1];
            sddu_m_pipe[0]    <= arr_m_pipe[ARRAY_N-1];
            sddu_n_pipe[0]    <= arr_n_pipe[ARRAY_N-1];
            for (int i = 1; i < SDDU_DELAY; i++) begin
                sddu_meta_pipe[i] <= sddu_meta_pipe[i-1];
                sddu_m_pipe[i]    <= sddu_m_pipe[i-1];
                sddu_n_pipe[i]    <= sddu_n_pipe[i-1];
            end

            acc_s1_meta <= sddu_meta_pipe[SDDU_DELAY-1];
            acc_s1_m    <= sddu_m_pipe[SDDU_DELAY-1];
            acc_s1_n    <= sddu_n_pipe[SDDU_DELAY-1];
        end
    end

    // =========================================================================
    // 4. 8x8 Weight-Stationary Systolic Array -> SDDU -> Accumulator (+ SRAM)
    // =========================================================================
    logic signed [ARRAY_N*ACC_W-1:0] array_psum_out_bus;
    logic signed [ARRAY_N*ACT_W-1:0] array_act_out_bus;

    systolic_array_8x8 u_array (
        .clk         (clk),
        .rst_n       (rst_n),
        .enable      (pipe_enable),
        .wgt_load    (wgt_load_vec),
        .act_in_bus  (array_act_in_bus),
        .wgt_in_bus  (wgt_out_bus),
        .psum_out_bus(array_psum_out_bus),
        .act_out_bus (array_act_out_bus)
    );

    logic                            sddu_out_valid;
    logic signed [ARRAY_N*ACC_W-1:0] sddu_out_psum_bus;
    logic                            sddu_out_k_first;
    logic                            sddu_out_k_last;
    logic [ACC_ADDR_W-1:0]           sddu_out_acc_addr;

    sddu u_sddu (
        .clk             (clk),
        .rst_n           (rst_n),
        .in_valid        (arr_meta_pipe[ARRAY_N-1].valid),
        .enable          (pipe_enable),
        .in_psum_bus     (array_psum_out_bus),
        .in_k_tile_first (arr_meta_pipe[ARRAY_N-1].k_tile_first),
        .in_k_tile_last  (arr_meta_pipe[ARRAY_N-1].k_tile_last),
        .in_acc_addr     (arr_meta_pipe[ARRAY_N-1].acc_addr),
        .out_valid       (sddu_out_valid),
        .out_psum_bus    (sddu_out_psum_bus),
        .out_k_tile_first(sddu_out_k_first),
        .out_k_tile_last (sddu_out_k_last),
        .out_acc_addr    (sddu_out_acc_addr)
    );

    // Bias channel lookup aligned with SDDU exit (full 16-bit channel base)
    assign bias_chan_base = sddu_n_pipe[SDDU_DELAY-1];

    logic                               buf_read_en;
    logic [ACC_ADDR_W-1:0]              buf_read_addr;
    logic signed [ACC_BUFF*ARRAY_N-1:0] buf_read_data;
    logic                               buf_write_en;
    logic [ACC_ADDR_W-1:0]              buf_write_addr;
    logic signed [ACC_BUFF*ARRAY_N-1:0] buf_write_data;

    logic                               acc_out_valid;
    logic                               acc_out_k_first;
    logic                               acc_out_k_last;
    logic [ACC_ADDR_W-1:0]              acc_out_addr;
    logic signed [ARRAY_N*ACC_BUFF-1:0] acc_out_bus;

    accum_buffer u_accum_buf (
        .clk          (clk),
        .read_enable  (buf_read_en),
        .read_address (buf_read_addr),
        .read_data    (buf_read_data),
        .write_enable (buf_write_en),
        .write_address(buf_write_addr),
        .write_data   (buf_write_data)
    );

    accum_engine u_accum (
        .clk             (clk),
        .rst_n           (rst_n),
        .enable          (pipe_enable),
        .in_valid        (sddu_out_valid),
        .in_psum_bus     (sddu_out_psum_bus),
        .in_k_tile_first (sddu_out_k_first),
        .in_k_tile_last  (sddu_out_k_last),
        .in_acc_addr     (sddu_out_acc_addr),
        .bias_in_bus     (bias_in_bus),
        .buf_read_en     (buf_read_en),
        .buf_read_addr   (buf_read_addr),
        .buf_read_data   (buf_read_data),
        .buf_write_en    (buf_write_en),
        .buf_write_addr  (buf_write_addr),
        .buf_write_data  (buf_write_data),
        .out_valid       (acc_out_valid),
        .out_k_tile_first(acc_out_k_first),
        .out_k_tile_last (acc_out_k_last),
        .out_acc_addr    (acc_out_addr),
        .out_acc_bus     (acc_out_bus)
    );

    // =========================================================================
    // 5. Drain Path: Requant -> LUT-SiLU Activation -> Elementwise Residual Add
    // =========================================================================
    assign quant_chan_base = acc_s1_n;

    logic                            req_out_valid;
    logic [ACC_ADDR_W-1:0]           req_out_addr;
    logic signed [ARRAY_N*OUT_W-1:0] req_out_bus;

    // requant runs with ACT_NONE here; lut_silu applies ACT_NONE/ACT_RELU/ACT_LUT_SILU cleanly
    requant u_requant (
        .clk         (clk),
        .rst_n       (rst_n),
        .enable      (pipe_enable),
        .in_valid    (acc_out_valid),
        .in_acc_addr (acc_out_addr),
        .in_acc_bus  (acc_out_bus),
        .scale_bus   (scale_in_bus),
        .shift_bus   (shift_in_bus),
        .act_mode    (ACT_NONE),
        .out_valid   (req_out_valid),
        .out_acc_addr(req_out_addr),
        .out_data_bus(req_out_bus)
    );

    logic                            silu_out_valid;
    logic [ACC_ADDR_W-1:0]           silu_out_addr;
    logic signed [ARRAY_N*OUT_W-1:0] silu_out_bus;
    logic [1:0]                      lut_bank_valid;

    lut_silu u_lut_silu (
        .clk               (clk),
        .rst_n             (rst_n),
        .enable            (pipe_enable),
        .lut_wr_en         (lut_wr_en),
        .lut_wr_bank       (lut_wr_bank),
        .lut_wr_addr       (lut_wr_addr),
        .lut_wr_data       (lut_wr_data),
        .lut_load_done     (lut_load_done),
        .lut_invalidate    (lut_invalidate),
        .lut_active_bank   (cfg_lut_bank),
        .in_valid          (req_out_valid),
        .act_mode          (cfg_act_mode),
        .in_acc_addr       (req_out_addr),
        .in_data_bus       (req_out_bus),
        .out_valid         (silu_out_valid),
        .out_acc_addr      (silu_out_addr),
        .out_data_bus      (silu_out_bus),
        .lut_bank_valid    (lut_bank_valid),
        .err_lut_not_loaded(err_lut_not_loaded)
    );

    assign res_req_m      = acc_s1_m;
    assign res_req_n_base = acc_s1_n;

    elementwise_unit u_elemwise (
        .clk              (clk),
        .rst_n            (rst_n),
        .enable           (pipe_enable),
        .in_valid         (silu_out_valid),
        .residual_en      (cfg_residual_en),
        .scale0           (cfg_res_scale0),
        .scale1           (cfg_res_scale1),
        .shift            (cfg_res_shift),
        .in_acc_addr      (silu_out_addr),
        .in_lane_valid    (acc_s1_meta.lane_valid),
        .in_dst_tensor_id (acc_s1_meta.dst_tensor_id),
        .in0_data_bus     (silu_out_bus),
        .in1_data_bus     (res_in_bus),
        .out_valid        (out_valid),
        .out_acc_addr     (out_acc_addr),
        .out_lane_valid   (out_lane_valid),
        .out_dst_tensor_id(out_dst_tensor_id),
        .out_data_bus     (out_data_bus)
    );

    assign out_m_idx        = acc_s1_m;
    assign out_n_base       = acc_s1_n;
    assign writeback_active = out_valid;

endmodule
