// rtl/core/conv2d_window_gen.sv
// EdgeASIC v5.0 Conv2D Window Generator (Weeks 1-2)
// Supports 1x1 and 3x3 kernels, stride 1 and 2, Option A zero-beat padding injection,
// NHWC im2col address generation, and MAC-active beat tagging (excludes padded beats).
`timescale 1ns/1ps

import config_pkg::*;
import types_pkg::*;

module conv2d_window_gen (
    input  logic                   clk,
    input  logic                   rst_n,
    input  logic                   enable,
    input  logic                   start,

    // Layer Geometry
    input  logic [15:0]            in_h,
    input  logic [15:0]            in_w,
    input  logic [15:0]            in_c,
    input  logic [3:0]             kernel,     // 1 = 1x1, 3 = 3x3
    input  logic [3:0]             stride,     // 1 or 2
    input  logic [3:0]             pad,        // symmetric spatial padding (0 or 1)
    input  logic [AXI_ADDR_W-1:0]  src_base,

    // Computed Output Geometry & Status
    output logic [15:0]            out_h,
    output logic [15:0]            out_w,
    output logic                   busy,
    output logic                   done,
    output logic                   err_shape,

    // Im2col Address & Coordinate Stream
    output logic                   beat_valid,
    output logic [15:0]            cur_oh,
    output logic [15:0]            cur_ow,
    output logic [3:0]             cur_kh,
    output logic [3:0]             cur_kw,
    output logic [15:0]            cur_ic,
    output logic [15:0]            out_m_idx,       // oh * out_w + ow
    output logic [15:0]            out_k_idx,       // (kh * kernel + kw) * in_c + ic
    output logic                   is_pad,          // Option A zero-beat injection flag
    output logic                   act_rd_en,       // Read activation SRAM only on non-pad beats
    output logic [AXI_ADDR_W-1:0]  act_rd_addr,
    output logic                   mac_active_beat  // Excludes padded beats (A-PERF-001)
);

    typedef enum logic [1:0] {
        IDLE,
        STREAM,
        FINISH
    } state_e;

    state_e state;

    // Latched configuration for active traversal
    logic [15:0] cfg_in_h, cfg_in_w, cfg_in_c;
    logic [15:0] cfg_out_h, cfg_out_w;
    logic [3:0]  cfg_kernel, cfg_stride, cfg_pad;
    logic [AXI_ADDR_W-1:0] cfg_src_base;

    // Combinational geometry validation & output extent calculation
    logic        shape_ok;
    logic signed [17:0] num_h, num_w;
    logic [15:0] calc_out_h, calc_out_w;

    always_comb begin
        num_h      = $signed({2'b0, in_h}) + $signed({13'b0, pad, 1'b0}) - $signed({14'b0, kernel});
        num_w      = $signed({2'b0, in_w}) + $signed({13'b0, pad, 1'b0}) - $signed({14'b0, kernel});
        calc_out_h = 16'd0;
        calc_out_w = 16'd0;
        shape_ok   = 1'b0;

        if ((in_h > 16'd0) && (in_w > 16'd0) && (in_c > 16'd0) &&
            ((kernel == 4'd1) || (kernel == 4'd3)) &&
            ((stride == 4'd1) || (stride == 4'd2)) &&
            (num_h >= 18'sd0) && (num_w >= 18'sd0)) begin
            shape_ok = 1'b1;
            if (stride == 4'd1) begin
                calc_out_h = num_h[15:0] + 16'd1;
                calc_out_w = num_w[15:0] + 16'd1;
            end else begin
                calc_out_h = (num_h[16:1]) + 16'd1;
                calc_out_w = (num_w[16:1]) + 16'd1;
            end
        end
    end

    assign out_h = (state == IDLE) ? calc_out_h : cfg_out_h;
    assign out_w = (state == IDLE) ? calc_out_w : cfg_out_w;
    assign busy  = (state != IDLE);

    // Combinational coordinate and NHWC address calculation for current counter state
    logic signed [17:0] ih_s, iw_s;
    logic               pad_now;
    logic [AXI_ADDR_W-1:0] ih_u, iw_u, in_w_u, in_c_u, ic_u;

    always_comb begin
        ih_s            = $signed({2'b0, cur_oh}) * $signed({14'b0, cfg_stride})
                          + $signed({14'b0, cur_kh}) - $signed({14'b0, cfg_pad});
        iw_s            = $signed({2'b0, cur_ow}) * $signed({14'b0, cfg_stride})
                          + $signed({14'b0, cur_kw}) - $signed({14'b0, cfg_pad});

        pad_now         = (ih_s < 18'sd0) || (ih_s >= $signed({2'b0, cfg_in_h})) ||
                          (iw_s < 18'sd0) || (iw_s >= $signed({2'b0, cfg_in_w}));

        ih_u            = {{(AXI_ADDR_W-16){1'b0}}, ih_s[15:0]};
        iw_u            = {{(AXI_ADDR_W-16){1'b0}}, iw_s[15:0]};
        in_w_u          = {{(AXI_ADDR_W-16){1'b0}}, cfg_in_w};
        in_c_u          = {{(AXI_ADDR_W-16){1'b0}}, cfg_in_c};
        ic_u            = {{(AXI_ADDR_W-16){1'b0}}, cur_ic};

        beat_valid      = (state == STREAM);
        is_pad          = (state == STREAM) ? pad_now : 1'b0;
        act_rd_en       = (state == STREAM) && !pad_now;
        mac_active_beat = (state == STREAM) && !pad_now;

        if (state == STREAM) begin
            out_m_idx   = cur_oh * cfg_out_w + cur_ow;
            out_k_idx   = (({12'd0, cur_kh} * {12'd0, cfg_kernel}) + {12'd0, cur_kw}) * cfg_in_c + cur_ic;
            act_rd_addr = pad_now ? '0 : (cfg_src_base + ((ih_u * in_w_u + iw_u) * in_c_u + ic_u));
        end else begin
            out_m_idx   = '0;
            out_k_idx   = '0;
            act_rd_addr = '0;
        end
    end

    // Nested oh -> ow -> kh -> kw -> ic traversal FSM
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state        <= IDLE;
            done         <= 1'b0;
            err_shape    <= 1'b0;
            cfg_in_h     <= '0;
            cfg_in_w     <= '0;
            cfg_in_c     <= '0;
            cfg_out_h    <= '0;
            cfg_out_w    <= '0;
            cfg_kernel   <= '0;
            cfg_stride   <= '0;
            cfg_pad      <= '0;
            cfg_src_base <= '0;
            cur_oh       <= '0;
            cur_ow       <= '0;
            cur_kh       <= '0;
            cur_kw       <= '0;
            cur_ic       <= '0;
        end else begin
            done      <= 1'b0;
            err_shape <= 1'b0;

            case (state)
                IDLE: begin
                    if (start) begin
                        if (!shape_ok) begin
                            err_shape <= 1'b1;
                        end else begin
                            cfg_in_h     <= in_h;
                            cfg_in_w     <= in_w;
                            cfg_in_c     <= in_c;
                            cfg_out_h    <= calc_out_h;
                            cfg_out_w    <= calc_out_w;
                            cfg_kernel   <= kernel;
                            cfg_stride   <= stride;
                            cfg_pad      <= pad;
                            cfg_src_base <= src_base;
                            cur_oh       <= '0;
                            cur_ow       <= '0;
                            cur_kh       <= '0;
                            cur_kw       <= '0;
                            cur_ic       <= '0;
                            state        <= STREAM;
                        end
                    end
                end

                STREAM: begin
                    if (enable) begin
                        if (cur_ic + 16'd1 < cfg_in_c) begin
                            cur_ic <= cur_ic + 16'd1;
                        end else begin
                            cur_ic <= '0;
                            if (cur_kw + 4'd1 < cfg_kernel) begin
                                cur_kw <= cur_kw + 4'd1;
                            end else begin
                                cur_kw <= '0;
                                if (cur_kh + 4'd1 < cfg_kernel) begin
                                    cur_kh <= cur_kh + 4'd1;
                                end else begin
                                    cur_kh <= '0;
                                    if (cur_ow + 16'd1 < cfg_out_w) begin
                                        cur_ow <= cur_ow + 16'd1;
                                    end else begin
                                        cur_ow <= '0;
                                        if (cur_oh + 16'd1 < cfg_out_h) begin
                                            cur_oh <= cur_oh + 16'd1;
                                        end else begin
                                            state <= FINISH;
                                        end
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
