// rtl/core/lut_silu.sv
// EdgeASIC v5.0 Post-Requantization LUT-SiLU Activation Unit (Week 4)
// 256-entry (LUT_DEPTH) INT8-indexed SRAM table, double-buffered across 2 banks
// for stall-free per-layer reload. Enforces A-LUT-001 (error on unloaded LUT).
`timescale 1ns/1ps

import config_pkg::*;
import types_pkg::*;

module lut_silu (
    input  logic                            clk,
    input  logic                            rst_n,
    input  logic                            enable,

    // LUT DMA Reload Port (writes shadow or selected bank without stalling active stream)
    input  logic                            lut_wr_en,
    input  logic                            lut_wr_bank,     // 0 or 1
    input  logic [OUT_W-1:0]                lut_wr_addr,     // unsigned index 0..255 (two's-comp INT8 code)
    input  logic signed [OUT_W-1:0]         lut_wr_data,
    input  logic                            lut_load_done,   // marks lut_wr_bank valid
    input  logic                            lut_invalidate,  // optional invalidate of lut_wr_bank
    input  logic                            lut_active_bank, // bank selected for active inference

    // Stream Input Interface (post-requant INT8)
    input  logic                            in_valid,
    input  act_mode_e                       act_mode,
    input  logic [ACC_ADDR_W-1:0]           in_acc_addr,
    input  logic signed [ARRAY_N*OUT_W-1:0] in_data_bus,

    // Stream Output Interface (activated INT8)
    output logic                            out_valid,
    output logic [ACC_ADDR_W-1:0]           out_acc_addr,
    output logic signed [ARRAY_N*OUT_W-1:0] out_data_bus,

    // Status / Assertion A-LUT-001 Guard
    output logic [1:0]                      lut_bank_valid,
    output logic                            err_lut_not_loaded
);

    // Double-buffered 256-entry x 8-bit LUT SRAM
    logic signed [OUT_W-1:0] lut_bank0 [0:LUT_DEPTH-1];
    logic signed [OUT_W-1:0] lut_bank1 [0:LUT_DEPTH-1];

    logic [1:0] bank_valid_q;
    assign lut_bank_valid = bank_valid_q;

    // LUT write and validity tracking
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            bank_valid_q <= 2'b00;
        end else begin
            if (lut_wr_en) begin
                if (lut_wr_bank == 1'b0) begin
                    lut_bank0[lut_wr_addr] <= lut_wr_data;
                end else begin
                    lut_bank1[lut_wr_addr] <= lut_wr_data;
                end
            end

            if (lut_invalidate) begin
                bank_valid_q[lut_wr_bank] <= 1'b0;
            end else if (lut_load_done) begin
                bank_valid_q[lut_wr_bank] <= 1'b1;
            end
        end
    end

    // A-LUT-001: never read LUT before loaded for current layer
    logic active_lut_ready;
    assign active_lut_ready   = lut_active_bank ? bank_valid_q[1] : bank_valid_q[0];
    assign err_lut_not_loaded = enable && in_valid && (act_mode == ACT_LUT_SILU) && !active_lut_ready;

    always_comb begin
        if (enable && in_valid && !err_lut_not_loaded) begin
            out_valid    = 1'b1;
            out_acc_addr = in_acc_addr;
        end else begin
            out_valid    = 1'b0;
            out_acc_addr = '0;
        end
    end

    // 8-lane parallel combinational activation & LUT lookup
    generate
        for (genvar lane = 0; lane < ARRAY_N; lane++) begin : gen_silu_lane
            logic signed [OUT_W-1:0] in_val;
            logic [OUT_W-1:0]        lut_idx;
            logic signed [OUT_W-1:0] lut_val0;
            logic signed [OUT_W-1:0] lut_val1;
            logic signed [OUT_W-1:0] lut_sel;
            logic signed [OUT_W-1:0] act_val;

            assign in_val   = in_data_bus[lane*OUT_W +: OUT_W];
            assign lut_idx  = in_val;
            assign lut_val0 = lut_bank0[lut_idx];
            assign lut_val1 = lut_bank1[lut_idx];
            assign lut_sel  = lut_active_bank ? lut_val1 : lut_val0;

            always_comb begin
                if (enable && in_valid && !err_lut_not_loaded) begin
                    case (act_mode)
                        ACT_NONE:     act_val = in_val;
                        ACT_RELU:     act_val = (in_val < 8'sd0) ? 8'sd0 : in_val;
                        ACT_LUT_SILU: act_val = lut_sel;
                        default:      act_val = in_val;
                    endcase
                end else begin
                    act_val = '0;
                end
            end

            assign out_data_bus[lane*OUT_W +: OUT_W] = act_val;
        end
    endgenerate

endmodule
