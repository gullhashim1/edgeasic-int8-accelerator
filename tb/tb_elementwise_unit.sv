// tb/tb_elementwise_unit.sv
// Verifies TC-EW-001 (residual add & passthrough), TC-EW-002 (mismatched dual scales),
// TC-EW-003 (INT8 saturation + lane masking + dst_tensor_id propagation) over 256 golden beats.
`timescale 1ns/1ps

import config_pkg::*;
import types_pkg::*;

module tb_elementwise_unit;

    localparam int NUM_BEATS = 256;

    logic                            clk, rst_n, enable, in_valid, residual_en;
    logic [SCALE_W-1:0]              scale0, scale1;
    logic [SHIFT_W-1:0]              shift;
    logic [ACC_ADDR_W-1:0]           in_acc_addr;
    logic [ARRAY_N-1:0]              in_lane_valid;
    logic [TENSOR_ID_W-1:0]          in_dst_tensor_id;
    logic signed [ARRAY_N*OUT_W-1:0] in0_data_bus, in1_data_bus;

    logic                            out_valid;
    logic [ACC_ADDR_W-1:0]           out_acc_addr;
    logic [ARRAY_N-1:0]              out_lane_valid;
    logic [TENSOR_ID_W-1:0]          out_dst_tensor_id;
    logic signed [ARRAY_N*OUT_W-1:0] out_data_bus;

    logic [ARRAY_N*OUT_W-1:0] stim_in0   [0:NUM_BEATS-1];
    logic [ARRAY_N*OUT_W-1:0] stim_in1   [0:NUM_BEATS-1];
    logic [SCALE_W-1:0]       stim_s0    [0:NUM_BEATS-1];
    logic [SCALE_W-1:0]       stim_s1    [0:NUM_BEATS-1];
    logic [SHIFT_W-1:0]       stim_shift [0:NUM_BEATS-1];
    logic [ARRAY_N-1:0]       stim_mask  [0:NUM_BEATS-1];
    logic [ARRAY_N*OUT_W-1:0] exp_out    [0:NUM_BEATS-1];

    int errors = 0;

    elementwise_unit u_dut (
        .clk              (clk),
        .rst_n            (rst_n),
        .enable           (enable),
        .in_valid         (in_valid),
        .residual_en      (residual_en),
        .scale0           (scale0),
        .scale1           (scale1),
        .shift            (shift),
        .in_acc_addr      (in_acc_addr),
        .in_lane_valid    (in_lane_valid),
        .in_dst_tensor_id (in_dst_tensor_id),
        .in0_data_bus     (in0_data_bus),
        .in1_data_bus     (in1_data_bus),
        .out_valid        (out_valid),
        .out_acc_addr     (out_acc_addr),
        .out_lane_valid   (out_lane_valid),
        .out_dst_tensor_id(out_dst_tensor_id),
        .out_data_bus     (out_data_bus)
    );

    initial begin
        $readmemh("tb/vectors/wk1_16/ew_in0.hex",    stim_in0);
        $readmemh("tb/vectors/wk1_16/ew_in1.hex",    stim_in1);
        $readmemh("tb/vectors/wk1_16/ew_scale0.hex", stim_s0);
        $readmemh("tb/vectors/wk1_16/ew_scale1.hex", stim_s1);
        $readmemh("tb/vectors/wk1_16/ew_shift.hex",  stim_shift);
        $readmemh("tb/vectors/wk1_16/ew_mask.hex",   stim_mask);
        $readmemh("tb/vectors/wk1_16/ew_exp.hex",    exp_out);

        clk = 0; rst_n = 1; enable = 1; in_valid = 1; residual_en = 1;

        $display("=================================================");
        $display("STARTING ELEMENTWISE RESIDUAL TESTS (TC-EW-001..003)");
        $display("=================================================");

        // Passthrough check (residual_en = 0)
        residual_en      = 1'b0;
        in0_data_bus     = stim_in0[0];
        in1_data_bus     = stim_in1[0];
        in_lane_valid    = 8'hFF;
        in_acc_addr      = 8'h5A;
        in_dst_tensor_id = 4'hB;
        #1;
        if (out_data_bus !== stim_in0[0] || out_acc_addr !== 8'h5A || out_dst_tensor_id !== 4'hB) begin
            $display("  FAIL [TC-EW-001]: Passthrough mismatch!");
            errors++;
        end else begin
            $display("  PASS [TC-EW-001]: Passthrough & metadata propagation verified.");
        end

        // 256-beat golden sweep (equal scale, saturation, mismatched scale, random + lane masking)
        residual_en = 1'b1;
        for (int i = 0; i < NUM_BEATS; i++) begin
            in0_data_bus     = stim_in0[i];
            in1_data_bus     = stim_in1[i];
            scale0           = stim_s0[i];
            scale1           = stim_s1[i];
            shift            = stim_shift[i];
            in_lane_valid    = stim_mask[i];
            in_acc_addr      = i[7:0];
            in_dst_tensor_id = i[3:0];
            #1;
            if (out_valid !== 1'b1 || out_data_bus !== exp_out[i] ||
                out_lane_valid !== stim_mask[i] || out_dst_tensor_id !== i[3:0]) begin
                $display("  FAIL [TC-EW beat %0d]: expected 0x%016X, got 0x%016X (s0=%0d s1=%0d sh=%0d mask=%02X)",
                         i, exp_out[i], out_data_bus, scale0, scale1, shift, in_lane_valid);
                errors++;
            end
        end

        if (errors == 0) begin
            $display("  PASS [TC-EW-002/003]: All %0d dual-scale & saturation beats matched Python bit-for-bit!", NUM_BEATS);
            $display("ALL ELEMENTWISE RESIDUAL TESTS PASSED! (0 ERRORS)");
        end else begin
            $display("ELEMENTWISE TESTS FAILED WITH %0d ERROR(S)", errors);
        end
        $finish;
    end

endmodule
