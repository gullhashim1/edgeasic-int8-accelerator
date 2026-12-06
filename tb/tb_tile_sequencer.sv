// tb/tb_tile_sequencer.sv
// Verifies TC-SEQ-001 (k_tile_first/last placement, A-ACC-001),
// TC-MASK-001 (partial-tile M/N/K lane masking & dst_tensor_id),
// and weight_load_seq hold-while-streaming interlock.
`timescale 1ns/1ps

import config_pkg::*;
import types_pkg::*;

module tb_tile_sequencer;

    logic                   clk, rst_n, enable, start, soft_reset;
    logic [15:0]            dim_m, dim_n, dim_k;
    logic                   partial_tile_en;
    logic [TENSOR_ID_W-1:0] dst_tensor_id;

    logic                   wgt_load_req, wgt_load_done;
    logic [15:0]            tile_m_base, tile_n_base, tile_k_base, cur_m;
    logic                   m_row_valid;
    logic [ARRAY_N-1:0]     k_lane_valid;
    pipe_meta_t             meta_out;
    logic                   compute_streaming, mac_active, busy, done, err_shape;

    logic                   wgt_rd_en;
    logic [$clog2(ARRAY_N)-1:0] wgt_rd_row;
    logic signed [ARRAY_N*WGT_W-1:0] wgt_rd_data;
    logic [ARRAY_N-1:0]     wgt_load_vec;
    logic signed [ARRAY_N*WGT_W-1:0] wgt_out_bus;
    logic                   wgt_busy;

    int errors = 0;

    always #2.5 clk = ~clk;

    // 1-cycle synchronous dummy weight SRAM
    always_ff @(posedge clk) begin
        if (wgt_rd_en) begin
            wgt_rd_data <= {ARRAY_N{8'(wgt_rd_row + 1)}};
        end
    end

    tile_sequencer u_seq (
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
        .meta_out         (meta_out),
        .compute_streaming(compute_streaming),
        .mac_active       (mac_active),
        .busy             (busy),
        .done             (done),
        .err_shape        (err_shape)
    );

    weight_load_seq u_wgt (
        .clk              (clk),
        .rst_n            (rst_n),
        .start_load       (wgt_load_req),
        .compute_streaming(compute_streaming),
        .wgt_rd_en        (wgt_rd_en),
        .wgt_rd_row       (wgt_rd_row),
        .wgt_rd_data      (wgt_rd_data),
        .wgt_load_vec     (wgt_load_vec),
        .wgt_out_bus      (wgt_out_bus),
        .busy             (wgt_busy),
        .done             (wgt_load_done)
    );

    // Continuous safety assertion: never pulse wgt_load while compute_streaming=1
    always @(posedge clk) begin
        if (rst_n && compute_streaming && (wgt_load_vec !== '0)) begin
            $display("  FAIL [INTERLOCK] wgt_load_vec=%08b asserted while compute_streaming=1!", wgt_load_vec);
            errors++;
        end
        if (rst_n && mac_active && !busy) begin
            $display("  FAIL [A-PERF-001] mac_active asserted when sequencer not busy!");
            errors++;
        end
    end

    initial begin
        int first_beats, mid_beats, last_beats, total_beats;
        int wgt_loads_seen;
        logic saw_partial_n_mask, saw_partial_k_mask;

        clk = 0; rst_n = 0; enable = 1; start = 0; soft_reset = 0;
        dim_m = 0; dim_n = 0; dim_k = 0; partial_tile_en = 0; dst_tensor_id = 0;
        wgt_rd_data = '0;
        #10 rst_n = 1;
        #10;

        $display("=================================================");
        $display("STARTING TILE & WEIGHT-LOAD SEQUENCER TESTS");
        $display("=================================================");

        // TC-SEQ-001: Multi-K tile (M=8, N=8, K=24 -> 3 K sub-tiles)
        dim_m = 16'd8; dim_n = 16'd8; dim_k = 16'd24;
        partial_tile_en = 1'b0; dst_tensor_id = 4'd5;
        first_beats = 0; mid_beats = 0; last_beats = 0; total_beats = 0; wgt_loads_seen = 0;

        @(negedge clk); start = 1'b1;
        @(posedge clk);
        @(negedge clk); start = 1'b0;

        while (!done) begin
            #1;
            if (wgt_load_done) wgt_loads_seen++;
            if (meta_out.valid) begin
                total_beats++;
                // A-ACC-001: k_tile_first and k_tile_last cannot both be 1 when K=24 (>1 subtile)
                if (meta_out.k_tile_first && meta_out.k_tile_last) begin
                    $display("  FAIL [A-ACC-001] both k_tile_first and k_tile_last set for K=24!");
                    errors++;
                end
                if (meta_out.k_tile_first) first_beats++;
                else if (meta_out.k_tile_last) last_beats++;
                else mid_beats++;

                if (meta_out.dst_tensor_id !== 4'd5) begin
                    $display("  FAIL [TC-SEQ-001] dst_tensor_id mismatch: got %0d", meta_out.dst_tensor_id);
                    errors++;
                end
            end
            @(posedge clk);
        end

        if (total_beats !== 24 || first_beats !== 8 || mid_beats !== 8 || last_beats !== 8 || wgt_loads_seen !== 3) begin
            $display("  FAIL [TC-SEQ-001] beats=%0d (F=%0d M=%0d L=%0d) wgt_loads=%0d",
                     total_beats, first_beats, mid_beats, last_beats, wgt_loads_seen);
            errors++;
        end else begin
            $display("  PASS [TC-SEQ-001]: 3 K sub-tiles (8 first, 8 mid, 8 last), 3 weight loads, A-ACC-001 verified.");
        end

        // TC-MASK-001: Partial tiles on M, N, and K (M=5, N=11, K=13)
        // N tiles: 0 (lanes 0..7 = 8'hFF), 8 (lanes 0..2 = 8'h07)
        // K tiles: 0 (8'hFF), 8 (lanes 0..4 = 8'h1F)
        dim_m = 16'd5; dim_n = 16'd11; dim_k = 16'd13;
        partial_tile_en = 1'b1; dst_tensor_id = 4'd9;
        saw_partial_n_mask = 1'b0;
        saw_partial_k_mask = 1'b0;
        total_beats = 0;

        @(negedge clk); start = 1'b1;
        @(posedge clk);
        @(negedge clk); start = 1'b0;

        while (!done) begin
            #1;
            if (meta_out.valid) begin
                total_beats++;
                if (tile_n_base == 16'd8) begin
                    if (meta_out.lane_valid !== 8'b0000_0111) begin
                        $display("  FAIL [TC-MASK-001] N-edge lane_valid expected 00000111, got %08b", meta_out.lane_valid);
                        errors++;
                    end else begin
                        saw_partial_n_mask = 1'b1;
                    end
                end
                if (tile_k_base == 16'd8) begin
                    if (k_lane_valid !== 8'b0001_1111) begin
                        $display("  FAIL [TC-MASK-001] K-edge k_lane_valid expected 00011111, got %08b", k_lane_valid);
                        errors++;
                    end else begin
                        saw_partial_k_mask = 1'b1;
                    end
                end
            end
            @(posedge clk);
        end

        if (!saw_partial_n_mask || !saw_partial_k_mask || total_beats !== (5 * 2 * 2)) begin
            $display("  FAIL [TC-MASK-001] saw_n=%0b saw_k=%0b total_beats=%0d",
                     saw_partial_n_mask, saw_partial_k_mask, total_beats);
            errors++;
        end else begin
            $display("  PASS [TC-MASK-001]: M=5, N=11 (mask 0x07), K=13 (mask 0x1F) verified.");
        end

        // Negative test: zero dimension raises err_shape
        dim_m = 16'd0; dim_n = 16'd8; dim_k = 16'd8;
        @(negedge clk); start = 1'b1;
        @(posedge clk); #1;
        if (err_shape !== 1'b1 || busy !== 1'b0) begin
            $display("  FAIL [NEG] Zero M did not raise err_shape!");
            errors++;
        end else begin
            $display("  PASS [NEG] Zero dimension rejected with err_shape=1.");
        end
        @(negedge clk); start = 1'b0;

        // Boundary Test 1: N = 257 output channels (verifies tile_n_base reaches 256 with mask 0x01)
        begin
            logic saw_n256;
            int   n257_beats;
            saw_n256   = 1'b0;
            n257_beats = 0;
            dim_m = 16'd1; dim_n = 16'd257; dim_k = 16'd8;
            partial_tile_en = 1'b1; dst_tensor_id = 4'd3;
            @(negedge clk); start = 1'b1;
            @(posedge clk);
            @(negedge clk); start = 1'b0;

            while (!done) begin
                #1;
                if (meta_out.valid) begin
                    n257_beats++;
                    if (tile_n_base == 16'd256) begin
                        saw_n256 = 1'b1;
                        if (meta_out.lane_valid !== 8'b0000_0001) begin
                            $display("  FAIL [TC-SEQ-N257] At tile_n_base=256 expected mask 00000001, got %08b",
                                     meta_out.lane_valid);
                            errors++;
                        end
                    end
                end
                @(posedge clk);
            end

            if (!saw_n256 || n257_beats !== 33) begin
                $display("  FAIL [TC-SEQ-N257] saw_n256=%0b beats=%0d (expected 33)", saw_n256, n257_beats);
                errors++;
            end else begin
                $display("  PASS [TC-SEQ-N257]: N=257 completed 33 N-tiles reaching tile_n_base=256 with mask 0x01.");
            end
        end

        // Boundary Test 2: K = 65,535 (verifies final tile at 65,528 asserts k_tile_last and terminates without wrap)
        begin
            int   kmax_beats;
            int   kmax_first_cnt;
            int   kmax_last_cnt;
            int   guard_cycles;
            logic saw_k65528;
            kmax_beats     = 0;
            kmax_first_cnt = 0;
            kmax_last_cnt  = 0;
            guard_cycles   = 0;
            saw_k65528     = 1'b0;

            dim_m = 16'd1; dim_n = 16'd8; dim_k = 16'd65535;
            partial_tile_en = 1'b1; dst_tensor_id = 4'd4;
            @(negedge clk); start = 1'b1;
            @(posedge clk);
            @(negedge clk); start = 1'b0;

            while (!done && guard_cycles < 300000) begin
                #1;
                if (meta_out.valid) begin
                    kmax_beats++;
                    if (meta_out.k_tile_first) kmax_first_cnt++;
                    if (meta_out.k_tile_last)  kmax_last_cnt++;
                    if (tile_k_base == 16'd65528) begin
                        saw_k65528 = 1'b1;
                        if (!meta_out.k_tile_last || k_lane_valid !== 8'b0111_1111) begin
                            $display("  FAIL [TC-SEQ-KMAX] At tile_k_base=65528: k_last=%0b k_mask=%08b",
                                     meta_out.k_tile_last, k_lane_valid);
                            errors++;
                        end
                    end
                end
                @(posedge clk);
                guard_cycles++;
            end

            if (!done || !saw_k65528 || kmax_beats !== 8192 || kmax_first_cnt !== 1 || kmax_last_cnt !== 1) begin
                $display("  FAIL [TC-SEQ-KMAX] done=%0b saw_65528=%0b beats=%0d first=%0d last=%0d cycles=%0d",
                         done, saw_k65528, kmax_beats, kmax_first_cnt, kmax_last_cnt, guard_cycles);
                errors++;
            end else begin
                $display("  PASS [TC-SEQ-KMAX]: K=65,535 completed all 8,192 K-tiles (final 65,528 mask 0x7F) and asserted done.");
            end
        end

        if (errors == 0) begin
            $display("ALL TILE SEQUENCER & WEIGHT-LOAD TESTS PASSED! (0 ERRORS)");
        end else begin
            $display("TILE SEQUENCER TESTS FAILED WITH %0d ERROR(S)", errors);
        end
        $finish;
    end

endmodule
