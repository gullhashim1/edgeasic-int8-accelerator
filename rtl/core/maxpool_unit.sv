// rtl/core/maxpool_unit.sv
// EdgeASIC v5.0 MaxPool & SPPF Engine (Week 9)
// Signed INT8 compare engine supporting 2x2 (stride 2) and 5x5 (stride 1, pad 2)
// windows over a completed NHWC tensor in SRAM, plus strided channel writes for SPPF.
`timescale 1ns/1ps

import config_pkg::*;
import types_pkg::*;

module maxpool_unit (
    input  logic                   clk,
    input  logic                   rst_n,

    // Control & Geometry
    input  logic                   start,
    input  logic [2:0]             pool_size,    // 2 (2x2) or 5 (5x5)
    input  logic [2:0]             pool_stride,  // 2 for 2x2, 1 for 5x5
    input  logic [2:0]             pool_pad,     // 0 for 2x2, 2 for 5x5 same-pad
    input  logic [15:0]            in_h,
    input  logic [15:0]            in_w,
    input  logic [15:0]            in_c,
    input  logic [15:0]            dst_c_stride, // 0 => contiguous in_c; >0 => strided concat write (SPPF)
    input  logic [15:0]            dst_c_offset, // channel offset inside destination buffer (SPPF)
    input  logic [AXI_ADDR_W-1:0]  src_base,
    input  logic [AXI_ADDR_W-1:0]  dst_base,

    output logic [15:0]            out_h,
    output logic [15:0]            out_w,
    output logic                   busy,
    output logic                   done,
    output logic                   err_shape,

    // Synchronous 1-cycle Source SRAM Read Interface (1 INT8 sample/beat)
    output logic                   mem_read_en,
    output logic [AXI_ADDR_W-1:0]  mem_read_addr,
    input  logic signed [OUT_W-1:0] mem_read_data,

    // Destination SRAM Write Interface
    output logic                   mem_write_en,
    output logic [AXI_ADDR_W-1:0]  mem_write_addr,
    output logic signed [OUT_W-1:0] mem_write_data
);

    typedef enum logic [2:0] {
        IDLE,
        ISSUE_RD,
        CAPTURE_CMP,
        WRITE_OUT,
        FINISH
    } state_e;

    state_e state;

    logic [2:0]  cfg_psize, cfg_pstride, cfg_ppad;
    logic [15:0] cfg_in_h, cfg_in_w, cfg_in_c;
    logic [15:0] cfg_out_h, cfg_out_w;
    logic [15:0] cfg_dst_c_stride, cfg_dst_c_offset;
    logic [AXI_ADDR_W-1:0] cfg_src_base, cfg_dst_base;

    logic [15:0] cur_oh, cur_ow, cur_c;
    logic [2:0]  cur_kh, cur_kw;
    logic signed [OUT_W-1:0] max_acc;

    // Geometry validation
    logic shape_ok;
    logic signed [17:0] num_h, num_w;
    logic [15:0] calc_out_h, calc_out_w;

    always_comb begin
        num_h      = $signed({2'b0, in_h}) + $signed({14'b0, pool_pad, 1'b0}) - $signed({15'b0, pool_size});
        num_w      = $signed({2'b0, in_w}) + $signed({14'b0, pool_pad, 1'b0}) - $signed({15'b0, pool_size});
        calc_out_h = 16'd0;
        calc_out_w = 16'd0;
        shape_ok   = 1'b0;

        if ((in_h > 16'd0) && (in_w > 16'd0) && (in_c > 16'd0) &&
            ((pool_size == 3'd2) || (pool_size == 3'd5)) &&
            ((pool_stride == 3'd1) || (pool_stride == 3'd2)) &&
            (num_h >= 18'sd0) && (num_w >= 18'sd0)) begin
            shape_ok = 1'b1;
            if (pool_stride == 3'd1) begin
                calc_out_h = num_h[15:0] + 16'd1;
                calc_out_w = num_w[15:0] + 16'd1;
            end else begin
                calc_out_h = num_h[16:1] + 16'd1;
                calc_out_w = num_w[16:1] + 16'd1;
            end
        end
    end

    assign out_h = (state == IDLE) ? calc_out_h : cfg_out_h;
    assign out_w = (state == IDLE) ? calc_out_w : cfg_out_w;
    assign busy  = (state != IDLE);

    // Current window coordinate check
    logic signed [17:0] ih_s, iw_s;
    logic               is_pad;
    logic               last_win_pos;
    logic [AXI_ADDR_W-1:0] rd_addr_comb;
    logic [AXI_ADDR_W-1:0] wr_addr_comb;
    logic [15:0]           eff_c_stride;

    always_comb begin
        ih_s         = $signed({2'b0, cur_oh}) * $signed({15'b0, cfg_pstride})
                       + $signed({15'b0, cur_kh}) - $signed({15'b0, cfg_ppad});
        iw_s         = $signed({2'b0, cur_ow}) * $signed({15'b0, cfg_pstride})
                       + $signed({15'b0, cur_kw}) - $signed({15'b0, cfg_ppad});
        is_pad       = (ih_s < 18'sd0) || (ih_s >= $signed({2'b0, cfg_in_h})) ||
                       (iw_s < 18'sd0) || (iw_s >= $signed({2'b0, cfg_in_w}));
        last_win_pos = (cur_kh + 3'd1 == cfg_psize) && (cur_kw + 3'd1 == cfg_psize);

        rd_addr_comb = cfg_src_base +
                       (({{(AXI_ADDR_W-16){1'b0}}, ih_s[15:0]} * {{(AXI_ADDR_W-16){1'b0}}, cfg_in_w}
                       + {{(AXI_ADDR_W-16){1'b0}}, iw_s[15:0]}) * {{(AXI_ADDR_W-16){1'b0}}, cfg_in_c}
                       + {{(AXI_ADDR_W-16){1'b0}}, cur_c});

        eff_c_stride = (cfg_dst_c_stride == 16'd0) ? cfg_in_c : cfg_dst_c_stride;
        wr_addr_comb = cfg_dst_base +
                       (({{(AXI_ADDR_W-16){1'b0}}, cur_oh} * {{(AXI_ADDR_W-16){1'b0}}, cfg_out_w}
                       + {{(AXI_ADDR_W-16){1'b0}}, cur_ow}) * {{(AXI_ADDR_W-16){1'b0}}, eff_c_stride}
                       + {{(AXI_ADDR_W-16){1'b0}}, cfg_dst_c_offset}
                       + {{(AXI_ADDR_W-16){1'b0}}, cur_c});
    end

    // Synchronous read request issued during ISSUE_RD for in-bounds positions
    assign mem_read_en   = (state == ISSUE_RD) && !is_pad;
    assign mem_read_addr = mem_read_en ? rd_addr_comb : '0;

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state            <= IDLE;
            done             <= 1'b0;
            err_shape        <= 1'b0;
            mem_write_en     <= 1'b0;
            mem_write_addr   <= '0;
            mem_write_data   <= '0;
            cfg_psize        <= '0;
            cfg_pstride      <= '0;
            cfg_ppad         <= '0;
            cfg_in_h         <= '0;
            cfg_in_w         <= '0;
            cfg_in_c         <= '0;
            cfg_out_h        <= '0;
            cfg_out_w        <= '0;
            cfg_dst_c_stride <= '0;
            cfg_dst_c_offset <= '0;
            cfg_src_base     <= '0;
            cfg_dst_base     <= '0;
            cur_oh           <= '0;
            cur_ow           <= '0;
            cur_c            <= '0;
            cur_kh           <= '0;
            cur_kw           <= '0;
            max_acc          <= -8'sd128;
        end else begin
            done         <= 1'b0;
            err_shape    <= 1'b0;
            mem_write_en <= 1'b0;

            case (state)
                IDLE: begin
                    if (start) begin
                        if (!shape_ok) begin
                            err_shape <= 1'b1;
                        end else begin
                            cfg_psize        <= pool_size;
                            cfg_pstride      <= pool_stride;
                            cfg_ppad         <= pool_pad;
                            cfg_in_h         <= in_h;
                            cfg_in_w         <= in_w;
                            cfg_in_c         <= in_c;
                            cfg_out_h        <= calc_out_h;
                            cfg_out_w        <= calc_out_w;
                            cfg_dst_c_stride <= dst_c_stride;
                            cfg_dst_c_offset <= dst_c_offset;
                            cfg_src_base     <= src_base;
                            cfg_dst_base     <= dst_base;
                            cur_oh           <= '0;
                            cur_ow           <= '0;
                            cur_c            <= '0;
                            cur_kh           <= '0;
                            cur_kw           <= '0;
                            max_acc          <= -8'sd128;
                            state            <= ISSUE_RD;
                        end
                    end
                end

                ISSUE_RD: begin
                    if (is_pad) begin
                        // Out-of-bounds pad position has identity -128 -> skip SRAM read
                        if (last_win_pos) begin
                            state <= WRITE_OUT;
                        end else if (cur_kw + 3'd1 < cfg_psize) begin
                            cur_kw <= cur_kw + 3'd1;
                        end else begin
                            cur_kw <= '0;
                            cur_kh <= cur_kh + 3'd1;
                        end
                    end else begin
                        state <= CAPTURE_CMP;
                    end
                end

                CAPTURE_CMP: begin
                    if (mem_read_data > max_acc) begin
                        max_acc <= mem_read_data;
                    end

                    if (last_win_pos) begin
                        state <= WRITE_OUT;
                    end else if (cur_kw + 3'd1 < cfg_psize) begin
                        cur_kw <= cur_kw + 3'd1;
                        state  <= ISSUE_RD;
                    end else begin
                        cur_kw <= '0;
                        cur_kh <= cur_kh + 3'd1;
                        state  <= ISSUE_RD;
                    end
                end

                WRITE_OUT: begin
                    mem_write_en   <= 1'b1;
                    mem_write_addr <= wr_addr_comb;
                    mem_write_data <= max_acc;

                    cur_kh  <= '0;
                    cur_kw  <= '0;
                    max_acc <= -8'sd128;

                    if (cur_c + 16'd1 < cfg_in_c) begin
                        cur_c <= cur_c + 16'd1;
                        state <= ISSUE_RD;
                    end else begin
                        cur_c <= '0;
                        if (cur_ow + 16'd1 < cfg_out_w) begin
                            cur_ow <= cur_ow + 16'd1;
                            state  <= ISSUE_RD;
                        end else begin
                            cur_ow <= '0;
                            if (cur_oh + 16'd1 < cfg_out_h) begin
                                cur_oh <= cur_oh + 16'd1;
                                state  <= ISSUE_RD;
                            end else begin
                                state <= FINISH;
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
