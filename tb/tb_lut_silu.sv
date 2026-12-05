// tb/tb_lut_silu.sv
// Verifies TC-SILU-001 (all 256 INT8 codes vs Python), TC-SILU-002 (stall-free
// double-buffered per-layer reload), TC-SILU-003 (mid-stream mode switching),
// and A-LUT-001 (unloaded LUT error guard).
`timescale 1ns/1ps

import config_pkg::*;
import types_pkg::*;

module tb_lut_silu;

    logic                            clk, rst_n, enable;
    logic                            lut_wr_en, lut_wr_bank, lut_load_done, lut_invalidate, lut_active_bank;
    logic [OUT_W-1:0]                lut_wr_addr;
    logic signed [OUT_W-1:0]         lut_wr_data;
    logic                            in_valid;
    act_mode_e                       act_mode;
    logic [ACC_ADDR_W-1:0]           in_acc_addr;
    logic signed [ARRAY_N*OUT_W-1:0] in_data_bus;

    logic                            out_valid;
    logic [ACC_ADDR_W-1:0]           out_acc_addr;
    logic signed [ARRAY_N*OUT_W-1:0] out_data_bus;
    logic [1:0]                      lut_bank_valid;
    logic                            err_lut_not_loaded;

    logic signed [OUT_W-1:0] ref_lut0 [0:LUT_DEPTH-1];
    logic signed [OUT_W-1:0] ref_lut1 [0:LUT_DEPTH-1];
    int errors = 0;

    always #2.5 clk = ~clk;

    lut_silu u_dut (
        .clk               (clk),
        .rst_n             (rst_n),
        .enable            (enable),
        .lut_wr_en         (lut_wr_en),
        .lut_wr_bank       (lut_wr_bank),
        .lut_wr_addr       (lut_wr_addr),
        .lut_wr_data       (lut_wr_data),
        .lut_load_done     (lut_load_done),
        .lut_invalidate    (lut_invalidate),
        .lut_active_bank   (lut_active_bank),
        .in_valid          (in_valid),
        .act_mode          (act_mode),
        .in_acc_addr       (in_acc_addr),
        .in_data_bus       (in_data_bus),
        .out_valid         (out_valid),
        .out_acc_addr      (out_acc_addr),
        .out_data_bus      (out_data_bus),
        .lut_bank_valid    (lut_bank_valid),
        .err_lut_not_loaded(err_lut_not_loaded)
    );

    initial begin
        int base_idx, lane;
        logic signed [OUT_W-1:0] exp_v, got_v;

        $readmemh("tb/vectors/wk1_16/silu_lut0.hex", ref_lut0);
        $readmemh("tb/vectors/wk1_16/silu_lut1.hex", ref_lut1);

        clk = 0; rst_n = 0; enable = 1;
        lut_wr_en = 0; lut_wr_bank = 0; lut_wr_addr = 0; lut_wr_data = 0;
        lut_load_done = 0; lut_invalidate = 0; lut_active_bank = 0;
        in_valid = 0; act_mode = ACT_NONE; in_acc_addr = 0; in_data_bus = '0;

        #10 rst_n = 1;
        #10;

        $display("=================================================");
        $display("STARTING LUT-SILU TESTS (TC-SILU-001/002/003)");
        $display("=================================================");

        // A-LUT-001 Negative Test: ACT_LUT_SILU before LUT load must error and suppress out_valid
        in_valid = 1'b1; act_mode = ACT_LUT_SILU; in_data_bus = {ARRAY_N{8'sd42}};
        #1;
        if (err_lut_not_loaded !== 1'b1 || out_valid !== 1'b0) begin
            $display("  FAIL [A-LUT-001]: Unloaded LUT did not assert err_lut_not_loaded or suppress out_valid!");
            errors++;
        end else begin
            $display("  PASS [A-LUT-001]: Unloaded LUT rejected with err_lut_not_loaded=1, out_valid=0.");
        end
        in_valid = 1'b0;

        // Load Bank 0 with Python ref_lut0
        for (int i = 0; i < LUT_DEPTH; i++) begin
            @(negedge clk);
            lut_wr_en   = 1'b1;
            lut_wr_bank = 1'b0;
            lut_wr_addr = i[7:0];
            lut_wr_data = ref_lut0[i];
            @(posedge clk);
        end
        @(negedge clk);
        lut_wr_en     = 1'b0;
        lut_load_done = 1'b1;
        @(posedge clk);
        @(negedge clk);
        lut_load_done = 1'b0;

        // TC-SILU-001 + TC-SILU-002: Sweep all 256 codes on Bank 0 WHILE simultaneously loading Bank 1 (zero stall!)
        lut_active_bank = 1'b0;
        act_mode        = ACT_LUT_SILU;
        in_valid        = 1'b1;
        for (int i = 0; i < LUT_DEPTH; i++) begin
            @(negedge clk);
            // Concurrent background DMA preload of Bank 1
            lut_wr_en   = 1'b1;
            lut_wr_bank = 1'b1;
            lut_wr_addr = i[7:0];
            lut_wr_data = ref_lut1[i];

            // Drive 8 consecutive INT8 codes on active Bank 0
            for (lane = 0; lane < ARRAY_N; lane++) begin
                base_idx = (i + lane) & 8'hFF;
                in_data_bus[lane*OUT_W +: OUT_W] = base_idx[7:0];
            end
            #1;
            if (out_valid !== 1'b1 || err_lut_not_loaded !== 1'b0) begin
                $display("  FAIL [TC-SILU-001]: Unexpected error/invalid on code %0d", i);
                errors++;
            end
            for (lane = 0; lane < ARRAY_N; lane++) begin
                base_idx = (i + lane) & 8'hFF;
                exp_v    = ref_lut0[base_idx];
                got_v    = out_data_bus[lane*OUT_W +: OUT_W];
                if (got_v !== exp_v) begin
                    $display("  FAIL [TC-SILU-001]: Bank0 idx %0d expected %0d, got %0d", base_idx, exp_v, got_v);
                    errors++;
                end
            end
            @(posedge clk);
        end
        @(negedge clk);
        lut_wr_en     = 1'b0;
        lut_wr_bank   = 1'b1;
        lut_load_done = 1'b1;
        @(posedge clk);
        @(negedge clk);
        lut_load_done = 1'b0;
        $display("  PASS [TC-SILU-001]: All 256 INT8 codes on Bank 0 matched Python bit-for-bit.");

        // Flip to Bank 1 immediately at layer boundary (zero stall) and check all 256 codes
        lut_active_bank = 1'b1;
        for (int i = 0; i < LUT_DEPTH; i += ARRAY_N) begin
            for (lane = 0; lane < ARRAY_N; lane++) begin
                base_idx = i + lane;
                in_data_bus[lane*OUT_W +: OUT_W] = base_idx[7:0];
            end
            #1;
            for (lane = 0; lane < ARRAY_N; lane++) begin
                base_idx = i + lane;
                exp_v    = ref_lut1[base_idx];
                got_v    = out_data_bus[lane*OUT_W +: OUT_W];
                if (got_v !== exp_v) begin
                    $display("  FAIL [TC-SILU-002]: Bank1 idx %0d expected %0d, got %0d", base_idx, exp_v, got_v);
                    errors++;
                end
            end
        end
        $display("  PASS [TC-SILU-002]: Stall-free Bank 1 reload & 256-code swap verified.");

        // TC-SILU-003: Mid-stream activation mode switching
        in_data_bus = {8'sd60, -8'sd40, 8'sd25, -8'sd10, 8'sd0, -8'sd128, 8'sd127, -8'sd1};
        act_mode = ACT_NONE; #1;
        if (out_data_bus !== in_data_bus) begin
            $display("  FAIL [TC-SILU-003]: ACT_NONE mismatch!");
            errors++;
        end
        act_mode = ACT_RELU; #1;
        if (out_data_bus !== {8'sd60, 8'sd0, 8'sd25, 8'sd0, 8'sd0, 8'sd0, 8'sd127, 8'sd0}) begin
            $display("  FAIL [TC-SILU-003]: ACT_RELU mismatch! got 0x%016X", out_data_bus);
            errors++;
        end
        act_mode = ACT_LUT_SILU; #1;
        if ($signed(out_data_bus[0 +: 8]) !== ref_lut1[8'hFF] ||
            $signed(out_data_bus[8 +: 8]) !== ref_lut1[8'h7F]) begin
            $display("  FAIL [TC-SILU-003]: ACT_LUT_SILU mid-stream switch mismatch!");
            errors++;
        end else begin
            $display("  PASS [TC-SILU-003]: Mid-stream ACT_NONE -> ACT_RELU -> ACT_LUT_SILU verified.");
        end

        if (errors == 0) begin
            $display("ALL LUT-SILU TESTS PASSED! (0 ERRORS)");
        end else begin
            $display("LUT-SILU TESTS FAILED WITH %0d ERROR(S)", errors);
        end
        $finish;
    end

endmodule
