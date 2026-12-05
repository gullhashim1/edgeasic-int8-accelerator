// rtl/core/tile_sequencer.sv
// EdgeASIC v5.0 Tiled GEMM/Conv2D Sequencer (Weeks 1-2, 6, 11-12)
// Decomposes arbitrary (M, N, K) into ARRAY_N=8 sub-tiles, dynamically generates
// pipe_meta_t (k_tile_first, k_tile_last, acc_addr, out_chan_base, lane_valid,
// dst_tensor_id), enforces partial-tile M/N/K masking, and drains each sub-tile
// cleanly before requesting the next weight load or signaling layer done.
`timescale 1ns/1ps

import config_pkg::*;
import types_pkg::*;

module tile_sequencer #(
    parameter int DRAIN_CYCLES = (2 * ARRAY_N) + 2, // 18 cycles: full flush through skew+array+SDDU+accum
    parameter int M_BLOCK_SIZE = (1 << ACC_ADDR_W)  // 256 rows max per accum_buffer pass
)(
    input  logic                   clk,
    input  logic                   rst_n,
    input  logic                   enable,
    input  logic                   start,
    input  logic                   soft_reset,

    // Layer Tile Dimensions & Flags
    input  logic [15:0]            dim_m,
    input  logic [15:0]            dim_n,
    input  logic [15:0]            dim_k,
    input  logic                   partial_tile_en,
    input  logic [TENSOR_ID_W-1:0] dst_tensor_id,

    // Weight-Load Sequencer Handshake
    output logic                   wgt_load_req,
    input  logic                   wgt_load_done,

    // Current Tile & Row Coordinates
    output logic [15:0]            tile_m_base,
    output logic [15:0]            tile_n_base,
    output logic [15:0]            tile_k_base,
    output logic [15:0]            cur_m,
    output logic                   m_row_valid,
    output logic [ARRAY_N-1:0]     k_lane_valid,

    // Dynamic Pipeline Metadata (Ch 8.1 -- never static descriptor bits)
    output pipe_meta_t             meta_out,

    // Status & Utilization Signals
    output logic                   compute_streaming,
    output logic                   mac_active,
    output logic                   busy,
    output logic                   done,
    output logic                   err_shape
);

    typedef enum logic [2:0] {
        IDLE,
        REQ_WGT,
        WAIT_WGT,
        STREAM_M,
        DRAIN_TILE,
        FINISH
    } state_e;

    state_e state;

    logic [15:0] cfg_m, cfg_n, cfg_k;
    logic        cfg_partial_en;
    logic [TENSOR_ID_W-1:0] cfg_dst_tid;

    logic [15:0] m_block_end;
    logic [15:0] m_row_off;
    logic [7:0]  drain_cnt;

    logic        is_k_first;
    logic        is_k_last;
    logic        row_in_bounds;
    logic [ARRAY_N-1:0] n_lane_mask;
    logic [ARRAY_N-1:0] k_lane_mask;

    assign busy              = (state != IDLE);
    assign compute_streaming = (state == STREAM_M) || (state == DRAIN_TILE);
    assign cur_m             = tile_m_base + m_row_off;

    // Combinational dynamic metadata & partial-tile lane masks
    always_comb begin
        is_k_first    = (tile_k_base == 16'd0);
        is_k_last     = ((tile_k_base + 16'(ARRAY_N)) >= cfg_k);
        row_in_bounds = (cur_m < cfg_m);

        for (int c = 0; c < ARRAY_N; c++) begin
            if (cfg_partial_en) begin
                n_lane_mask[c] = row_in_bounds && ((tile_n_base + 16'(c)) < cfg_n);
            end else begin
                n_lane_mask[c] = 1'b1;
            end
            k_lane_mask[c] = ((tile_k_base + 16'(c)) < cfg_k);
        end

        m_row_valid  = (state == STREAM_M) && row_in_bounds;
        k_lane_valid = (state == STREAM_M) ? k_lane_mask : '0;

        meta_out               = '0;
        if (state == STREAM_M) begin
            meta_out.valid         = 1'b1;
            meta_out.k_tile_first  = is_k_first;
            meta_out.k_tile_last   = is_k_last;
            meta_out.acc_addr      = m_row_off[ACC_ADDR_W-1:0];
            meta_out.out_chan_base = tile_n_base[CHAN_W-1:0];
            meta_out.lane_valid    = n_lane_mask;
            meta_out.dst_tensor_id = cfg_dst_tid;
        end

        // MAC active excludes masked M/N edges and zero-padded K lanes (A-PERF-001)
        mac_active = (state == STREAM_M) && enable && row_in_bounds &&
                     (|n_lane_mask) && (|k_lane_mask);
    end

    // Helper: end of current M block (padded up to ARRAY_N multiple if partial_tile_en=0, or exact dim_m)
    logic [15:0] next_m_end;
    always_comb begin
        if (tile_m_base + 16'(M_BLOCK_SIZE) < cfg_m) begin
            next_m_end = tile_m_base + 16'(M_BLOCK_SIZE);
        end else begin
            next_m_end = cfg_m;
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state          <= IDLE;
            done           <= 1'b0;
            err_shape      <= 1'b0;
            wgt_load_req   <= 1'b0;
            cfg_m          <= '0;
            cfg_n          <= '0;
            cfg_k          <= '0;
            cfg_partial_en <= 1'b0;
            cfg_dst_tid    <= '0;
            tile_m_base    <= '0;
            tile_n_base    <= '0;
            tile_k_base    <= '0;
            m_block_end    <= '0;
            m_row_off      <= '0;
            drain_cnt      <= '0;
        end else if (soft_reset) begin
            state        <= IDLE;
            done         <= 1'b0;
            err_shape    <= 1'b0;
            wgt_load_req <= 1'b0;
            m_row_off    <= '0;
            drain_cnt    <= '0;
        end else begin
            done         <= 1'b0;
            err_shape    <= 1'b0;
            wgt_load_req <= 1'b0;

            case (state)
                IDLE: begin
                    if (start) begin
                        if (dim_m == 16'd0 || dim_n == 16'd0 || dim_k == 16'd0) begin
                            err_shape <= 1'b1;
                        end else begin
                            cfg_m          <= dim_m;
                            cfg_n          <= dim_n;
                            cfg_k          <= dim_k;
                            cfg_partial_en <= partial_tile_en;
                            cfg_dst_tid    <= dst_tensor_id;
                            tile_m_base    <= 16'd0;
                            tile_n_base    <= 16'd0;
                            tile_k_base    <= 16'd0;
                            m_row_off      <= 16'd0;
                            drain_cnt      <= 8'd0;
                            m_block_end    <= (dim_m > 16'(M_BLOCK_SIZE)) ? 16'(M_BLOCK_SIZE) : dim_m;
                            state          <= REQ_WGT;
                        end
                    end
                end

                REQ_WGT: begin
                    wgt_load_req <= 1'b1;
                    state        <= WAIT_WGT;
                end

                WAIT_WGT: begin
                    if (wgt_load_done) begin
                        m_row_off <= 16'd0;
                        state     <= STREAM_M;
                    end
                end

                STREAM_M: begin
                    if (enable) begin
                        if ((tile_m_base + m_row_off + 16'd1) < m_block_end) begin
                            m_row_off <= m_row_off + 16'd1;
                        end else begin
                            drain_cnt <= 8'd0;
                            state     <= DRAIN_TILE;
                        end
                    end
                end

                DRAIN_TILE: begin
                    if (enable) begin
                        if (drain_cnt + 8'd1 < 8'(DRAIN_CYCLES)) begin
                            drain_cnt <= drain_cnt + 8'd1;
                        end else begin
                            // Advance K sub-tile -> N tile -> M block
                            if (tile_k_base + 16'(ARRAY_N) < cfg_k) begin
                                tile_k_base <= tile_k_base + 16'(ARRAY_N);
                                state       <= REQ_WGT;
                            end else begin
                                tile_k_base <= 16'd0;
                                if (tile_n_base + 16'(ARRAY_N) < cfg_n) begin
                                    tile_n_base <= tile_n_base + 16'(ARRAY_N);
                                    state       <= REQ_WGT;
                                end else begin
                                    tile_n_base <= 16'd0;
                                    if (tile_m_base + 16'(M_BLOCK_SIZE) < cfg_m) begin
                                        tile_m_base <= tile_m_base + 16'(M_BLOCK_SIZE);
                                        if (tile_m_base + 16'(2 * M_BLOCK_SIZE) < cfg_m) begin
                                            m_block_end <= tile_m_base + 16'(2 * M_BLOCK_SIZE);
                                        end else begin
                                            m_block_end <= cfg_m;
                                        end
                                        state <= REQ_WGT;
                                    end else begin
                                        state <= FINISH;
                                    end
                                end
                            end
                        end
                    end
                end

                FINISH: begin
                    done  <= 1'b1;
                    state <= IDLE;
                end

                default: state <= IDLE;
            endcase
        end
    end

endmodule
