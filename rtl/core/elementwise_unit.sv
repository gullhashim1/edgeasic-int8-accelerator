// rtl/core/elementwise_unit.sv
// EdgeASIC v5.0 Dual-Scale INT8 Residual Elementwise Unit (Week 15)
// Performs 8-lane parallel rescaled residual addition in the drain path:
//   sum = in0 * scale0 + in1 * scale1   (signed 34-bit)
//   out = sat_int8(round_half_up(sum >> shift))
// Supports passthrough when residual_en=0 and partial-tile lane_valid masking.
`timescale 1ns/1ps

import config_pkg::*;
import types_pkg::*;

module elementwise_unit (
    input  logic                            clk,
    input  logic                            rst_n,
    input  logic                            enable,

    // Control & Quantization Rescaling Parameters
    input  logic                            in_valid,
    input  logic                            residual_en,
    input  logic [SCALE_W-1:0]              scale0,
    input  logic [SCALE_W-1:0]              scale1,
    input  logic [SHIFT_W-1:0]              shift,

    // Metadata Passthrough
    input  logic [ACC_ADDR_W-1:0]           in_acc_addr,
    input  logic [ARRAY_N-1:0]              in_lane_valid,
    input  logic [TENSOR_ID_W-1:0]          in_dst_tensor_id,

    // Operands (INT8 x ARRAY_N lanes)
    input  logic signed [ARRAY_N*OUT_W-1:0] in0_data_bus, // Primary drain stream
    input  logic signed [ARRAY_N*OUT_W-1:0] in1_data_bus, // Residual branch stream

    // Output Stream
    output logic                            out_valid,
    output logic [ACC_ADDR_W-1:0]           out_acc_addr,
    output logic [ARRAY_N-1:0]              out_lane_valid,
    output logic [TENSOR_ID_W-1:0]          out_dst_tensor_id,
    output logic signed [ARRAY_N*OUT_W-1:0] out_data_bus
);

    always_comb begin
        if (enable && in_valid) begin
            out_valid         = 1'b1;
            out_acc_addr      = in_acc_addr;
            out_lane_valid    = in_lane_valid;
            out_dst_tensor_id = in_dst_tensor_id;
        end else begin
            out_valid         = 1'b0;
            out_acc_addr      = '0;
            out_lane_valid    = '0;
            out_dst_tensor_id = '0;
        end
    end

    generate
        for (genvar lane = 0; lane < ARRAY_N; lane++) begin : gen_ew_lane
            logic signed [OUT_W-1:0] a0;
            logic signed [OUT_W-1:0] a1;
            logic                    lane_en;

            logic signed [32:0]      prod0;
            logic signed [32:0]      prod1;
            logic signed [33:0]      sum34;
            logic                    round_bit;
            logic signed [33:0]      shifted_raw;
            logic signed [33:0]      rounded_val;
            logic signed [OUT_W-1:0] sat_val;
            logic signed [OUT_W-1:0] lane_out;

            assign a0      = in0_data_bus[lane*OUT_W +: OUT_W];
            assign a1      = in1_data_bus[lane*OUT_W +: OUT_W];
            assign lane_en = in_lane_valid[lane];

            always_comb begin
                prod0       = '0;
                prod1       = '0;
                sum34       = '0;
                round_bit   = 1'b0;
                shifted_raw = '0;
                rounded_val = '0;
                sat_val     = '0;
                lane_out    = '0;

                if (enable && in_valid && lane_en) begin
                    if (!residual_en) begin
                        lane_out = a0;
                    end else begin
                        prod0 = $signed(a0) * $signed({1'b0, scale0});
                        prod1 = $signed(a1) * $signed({1'b0, scale1});
                        sum34 = $signed({prod0[32], prod0}) + $signed({prod1[32], prod1});

                        if (shift == 8'd0) begin
                            rounded_val = sum34;
                        end else if (shift < 8'd34) begin
                            round_bit   = sum34[shift - 8'd1];
                            shifted_raw = sum34 >>> shift;
                            rounded_val = shifted_raw + $signed({33'd0, round_bit});
                        end else begin
                            rounded_val = 34'sd0;
                        end

                        if (rounded_val > 34'sd127) begin
                            sat_val = 8'sd127;
                        end else if (rounded_val < -34'sd128) begin
                            sat_val = -8'sd128;
                        end else begin
                            sat_val = rounded_val[OUT_W-1:0];
                        end

                        lane_out = sat_val;
                    end
                end
            end

            assign out_data_bus[lane*OUT_W +: OUT_W] = lane_out;
        end
    endgenerate

endmodule
