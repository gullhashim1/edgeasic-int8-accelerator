// rtl/core/detect_head_export.sv
// EdgeASIC v5.0 Raw Detection Tensor Export Unit (Week 16)
// Packs completed INT8 NHWC detection head tensors (P3/P4/P5) into the agreed
// host-readable raw export format: NHWC byte order with each spatial row (W*C bytes)
// zero-padded to a 64-byte boundary (one 512-bit AXI beat).
`timescale 1ns/1ps

import config_pkg::*;
import types_pkg::*;

module detect_head_export #(
    parameter int ROW_ALIGN = 64
)(
    input  logic                   clk,
    input  logic                   rst_n,

    // Control & Tensor Geometry
    input  logic                   start,
    input  logic [1:0]             scale_id,     // 0=P3/8, 1=P4/16, 2=P5/32
    input  logic [15:0]            det_h,
    input  logic [15:0]            det_w,
    input  logic [15:0]            det_c,
    input  logic [AXI_ADDR_W-1:0]  src_base,
    input  logic [AXI_ADDR_W-1:0]  dst_base,

    output logic                   busy,
    output logic                   done,
    output logic                   err_shape,
    output logic [31:0]            bytes_exported,

    // Synchronous 1-cycle Source Tensor SRAM Read Port (byte-addressed NHWC)
    output logic                   src_rd_en,
    output logic [AXI_ADDR_W-1:0]  src_rd_addr,
    input  logic signed [OUT_W-1:0] src_rd_data,

    // Host-Readable Export Buffer Write Port (64-byte-row-aligned NHWC)
    output logic                   exp_wr_en,
    output logic [1:0]             exp_scale_id,
    output logic [AXI_ADDR_W-1:0]  exp_wr_addr,
    output logic signed [OUT_W-1:0] exp_wr_data
);

    typedef enum logic [2:0] {
        IDLE,
        RD_BYTE,
        WR_BYTE,
        PAD_ROW,
        FINISH
    } state_e;

    state_e state;

    logic [1:0]            cfg_scale_id;
    logic [15:0]           cfg_h;
    logic [31:0]           cfg_row_bytes;
    logic [31:0]           cfg_padded_row_bytes;
    logic [AXI_ADDR_W-1:0] cfg_src_base, cfg_dst_base;

    logic [15:0]           cur_h;
    logic [31:0]           cur_col_byte;
    logic [31:0]           src_off;
    logic [31:0]           dst_off;

    logic [31:0]           row_bytes_in;
    logic [31:0]           padded_row_in;

    always_comb begin
        row_bytes_in  = {16'd0, det_w} * {16'd0, det_c};
        padded_row_in = ((row_bytes_in + 32'(ROW_ALIGN - 1)) / 32'(ROW_ALIGN)) * 32'(ROW_ALIGN);
    end

    assign busy         = (state != IDLE);
    assign exp_scale_id = cfg_scale_id;
    assign src_rd_en    = (state == RD_BYTE);
    assign src_rd_addr  = src_rd_en ? (cfg_src_base + {{(AXI_ADDR_W-32){1'b0}}, src_off}) : '0;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state                <= IDLE;
            done                 <= 1'b0;
            err_shape            <= 1'b0;
            bytes_exported       <= '0;
            exp_wr_en            <= 1'b0;
            exp_wr_addr          <= '0;
            exp_wr_data          <= '0;
            cfg_scale_id         <= '0;
            cfg_h                <= '0;
            cfg_row_bytes        <= '0;
            cfg_padded_row_bytes <= '0;
            cfg_src_base         <= '0;
            cfg_dst_base         <= '0;
            cur_h                <= '0;
            cur_col_byte         <= '0;
            src_off              <= '0;
            dst_off              <= '0;
        end else begin
            done      <= 1'b0;
            err_shape <= 1'b0;
            exp_wr_en <= 1'b0;

            case (state)
                IDLE: begin
                    if (start) begin
                        if (det_h == 16'd0 || det_w == 16'd0 || det_c == 16'd0) begin
                            err_shape <= 1'b1;
                        end else begin
                            cfg_scale_id         <= scale_id;
                            cfg_h                <= det_h;
                            cfg_row_bytes        <= row_bytes_in;
                            cfg_padded_row_bytes <= padded_row_in;
                            cfg_src_base         <= src_base;
                            cfg_dst_base         <= dst_base;
                            cur_h                <= 16'd0;
                            cur_col_byte         <= 32'd0;
                            src_off              <= 32'd0;
                            dst_off              <= 32'd0;
                            bytes_exported       <= 32'd0;
                            state                <= RD_BYTE;
                        end
                    end
                end

                RD_BYTE: begin
                    state <= WR_BYTE;
                end

                WR_BYTE: begin
                    exp_wr_en      <= 1'b1;
                    exp_wr_addr    <= cfg_dst_base + {{(AXI_ADDR_W-32){1'b0}}, dst_off};
                    exp_wr_data    <= src_rd_data;
                    src_off        <= src_off + 32'd1;
                    dst_off        <= dst_off + 32'd1;
                    bytes_exported <= bytes_exported + 32'd1;

                    if (cur_col_byte + 32'd1 < cfg_row_bytes) begin
                        cur_col_byte <= cur_col_byte + 32'd1;
                        state        <= RD_BYTE;
                    end else if (cfg_row_bytes < cfg_padded_row_bytes) begin
                        cur_col_byte <= cur_col_byte + 32'd1;
                        state        <= PAD_ROW;
                    end else begin
                        cur_col_byte <= 32'd0;
                        if (cur_h + 16'd1 < cfg_h) begin
                            cur_h <= cur_h + 16'd1;
                            state <= RD_BYTE;
                        end else begin
                            state <= FINISH;
                        end
                    end
                end

                PAD_ROW: begin
                    exp_wr_en      <= 1'b1;
                    exp_wr_addr    <= cfg_dst_base + {{(AXI_ADDR_W-32){1'b0}}, dst_off};
                    exp_wr_data    <= 8'sd0;
                    dst_off        <= dst_off + 32'd1;
                    bytes_exported <= bytes_exported + 32'd1;

                    if (cur_col_byte + 32'd1 < cfg_padded_row_bytes) begin
                        cur_col_byte <= cur_col_byte + 32'd1;
                    end else begin
                        cur_col_byte <= 32'd0;
                        if (cur_h + 16'd1 < cfg_h) begin
                            cur_h <= cur_h + 16'd1;
                            state <= RD_BYTE;
                        end else begin
                            state <= FINISH;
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
