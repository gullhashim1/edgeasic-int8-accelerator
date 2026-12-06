// rtl/memory/pooling_address_gen.sv
`timescale 1ns/1ps

import config_pkg::*;
import types_pkg::*;

module pooling_address_gen (
    input  logic                  clk,
    input  logic                  rst_n,

    // Control Handshake from Dispatcher / Core
    input  logic                  start,
    input  logic [2:0]            pool_size,    // 2 for 2x2, 5 for 5x5
    input  logic [15:0]           in_h,
    input  logic [15:0]           in_w,
    input  logic [15:0]           in_c,
    input  logic [AXI_ADDR_W-1:0] src_base,
    input  logic [AXI_ADDR_W-1:0] dst_base,

    output logic                  busy,
    output logic                  done,

    // Memory Read Address Stream to Output/Activation SRAM
    output logic                  mem_read_en,
    output logic [AXI_ADDR_W-1:0] mem_read_addr,

    // Memory Write Address Stream for Downsampled Output
    output logic                  mem_write_en,
    output logic [AXI_ADDR_W-1:0] mem_write_addr,
    output logic                  window_last_sample // Pulses high on the final pixel of a window
);

    typedef enum logic [1:0] {
        IDLE,
        GEN_WINDOW,
        WRITE_DRAIN,
        FINISH
    } state_e;

    state_e state;

    logic [2:0]            cfg_pool_size;
    logic [15:0]           cfg_in_h, cfg_in_w, cfg_in_c;
    logic [15:0]           cfg_out_h, cfg_out_w;
    logic [AXI_ADDR_W-1:0] cfg_src_base, cfg_dst_base;

    logic [15:0] cur_oh, cur_ow, cur_c;
    logic [15:0] out_h_idx, out_w_idx;
    logic [2:0]  win_h, win_w;

    assign busy = (state != IDLE);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state              <= IDLE;
            done               <= 1'b0;
            mem_read_en        <= 1'b0;
            mem_read_addr      <= '0;
            mem_write_en       <= 1'b0;
            mem_write_addr     <= '0;
            window_last_sample <= 1'b0;
            cfg_pool_size      <= '0;
            cfg_in_h           <= '0;
            cfg_in_w           <= '0;
            cfg_in_c           <= '0;
            cfg_out_h          <= '0;
            cfg_out_w          <= '0;
            cfg_src_base       <= '0;
            cfg_dst_base       <= '0;
            cur_oh             <= '0;
            cur_ow             <= '0;
            cur_c              <= '0;
            out_h_idx          <= '0;
            out_w_idx          <= '0;
            win_h              <= '0;
            win_w              <= '0;
        end else begin
            done               <= 1'b0;
            mem_read_en        <= 1'b0;
            mem_write_en       <= 1'b0;
            window_last_sample <= 1'b0;

            case (state)
                IDLE: begin
                    if (start) begin
                        cur_oh    <= '0;
                        cur_ow    <= '0;
                        cur_c     <= '0;
                        out_h_idx <= '0;
                        out_w_idx <= '0;
                        win_h     <= '0;
                        win_w     <= '0;

                        if (pool_size == 3'd0 || in_c == 16'd0 ||
                            in_h < {13'd0, pool_size} || in_w < {13'd0, pool_size}) begin
                            state <= FINISH;
                        end else begin
                            cfg_pool_size <= pool_size;
                            cfg_in_h      <= in_h;
                            cfg_in_w      <= in_w;
                            cfg_in_c      <= in_c;
                            cfg_out_h     <= in_h / {13'd0, pool_size};
                            cfg_out_w     <= in_w / {13'd0, pool_size};
                            cfg_src_base  <= src_base;
                            cfg_dst_base  <= dst_base;
                            state         <= GEN_WINDOW;
                        end
                    end
                end

                GEN_WINDOW: begin
                    // Compute flattened byte offset: ((cur_oh + win_h) * in_w + (cur_ow + win_w)) * in_c + cur_c
                    mem_read_en   <= 1'b1;
                    mem_read_addr <= cfg_src_base +
                                     (((cur_oh + {13'd0, win_h}) * cfg_in_w + (cur_ow + {13'd0, win_w})) * cfg_in_c + cur_c);

                    if (win_w == cfg_pool_size - 3'd1 && win_h == cfg_pool_size - 3'd1) begin
                        window_last_sample <= 1'b1;
                        state              <= WRITE_DRAIN;
                    end else if (win_w == cfg_pool_size - 3'd1) begin
                        win_w <= '0;
                        win_h <= win_h + 3'd1;
                    end else begin
                        win_w <= win_w + 3'd1;
                    end
                end

                WRITE_DRAIN: begin
                    mem_write_en   <= 1'b1;
                    mem_write_addr <= cfg_dst_base + ((out_h_idx * cfg_out_w + out_w_idx) * cfg_in_c + cur_c);

                    // Step across channels and complete in-bounds spatial output windows only
                    win_h <= '0;
                    win_w <= '0;

                    if (({1'b0, cur_c} + 17'd1) < {1'b0, cfg_in_c}) begin
                        cur_c <= cur_c + 16'd1;
                        state <= GEN_WINDOW;
                    end else begin
                        cur_c <= '0;
                        if (({1'b0, out_w_idx} + 17'd1) < {1'b0, cfg_out_w}) begin
                            cur_ow    <= cur_ow + {13'd0, cfg_pool_size};
                            out_w_idx <= out_w_idx + 16'd1;
                            state     <= GEN_WINDOW;
                        end else begin
                            cur_ow    <= '0;
                            out_w_idx <= '0;
                            if (({1'b0, out_h_idx} + 17'd1) < {1'b0, cfg_out_h}) begin
                                cur_oh    <= cur_oh + {13'd0, cfg_pool_size};
                                out_h_idx <= out_h_idx + 16'd1;
                                state     <= GEN_WINDOW;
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
            endcase
        end
    end

endmodule
