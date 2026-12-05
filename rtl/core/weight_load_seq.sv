// rtl/core/weight_load_seq.sv
// EdgeASIC v5.0 Weight-Load Sequencer (Week 1)
// Generates one-hot per-row wgt_load[7:0] into systolic_array_8x8 from a
// 1-cycle synchronous weight SRAM port, enforcing hold-while-streaming safety.
`timescale 1ns/1ps

import config_pkg::*;
import types_pkg::*;

module weight_load_seq (
    input  logic                              clk,
    input  logic                              rst_n,
    input  logic                              start_load,
    input  logic                              compute_streaming,

    // Synchronous 1-cycle Weight SRAM Read Interface (8 INT8 weights per row)
    output logic                              wgt_rd_en,
    output logic [$clog2(ARRAY_N)-1:0]        wgt_rd_row,
    input  logic signed [ARRAY_N*WGT_W-1:0]   wgt_rd_data,

    // Systolic Array Weight-Load Interface
    output logic [ARRAY_N-1:0]                wgt_load_vec,
    output logic signed [ARRAY_N*WGT_W-1:0]   wgt_out_bus,

    output logic                              busy,
    output logic                              done
);

    typedef enum logic [1:0] {
        IDLE,
        WAIT_QUIESCENT,
        LOAD_ROWS,
        FINISH
    } state_e;

    state_e state;

    logic [3:0] rd_idx;     // 0..ARRAY_N (next row to request from SRAM)
    logic [3:0] load_idx;   // 0..ARRAY_N-1 (row whose SRAM data is valid now)
    logic       data_valid; // 1 cycle after wgt_rd_en

    assign busy = (state != IDLE);

    always_comb begin
        wgt_rd_en    = 1'b0;
        wgt_rd_row   = '0;
        wgt_load_vec = '0;
        wgt_out_bus  = '0;

        if (state == LOAD_ROWS && !compute_streaming) begin
            if (rd_idx < 4'(ARRAY_N)) begin
                wgt_rd_en  = 1'b1;
                wgt_rd_row = rd_idx[$clog2(ARRAY_N)-1:0];
            end
            if (data_valid && (load_idx < 4'(ARRAY_N))) begin
                wgt_load_vec[load_idx[$clog2(ARRAY_N)-1:0]] = 1'b1;
                wgt_out_bus = wgt_rd_data;
            end
        end
    end

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state      <= IDLE;
            rd_idx     <= '0;
            load_idx   <= '0;
            data_valid <= 1'b0;
            done       <= 1'b0;
        end else begin
            done <= 1'b0;

            case (state)
                IDLE: begin
                    data_valid <= 1'b0;
                    rd_idx     <= '0;
                    load_idx   <= '0;
                    if (start_load) begin
                        if (compute_streaming) begin
                            state <= WAIT_QUIESCENT;
                        end else begin
                            state <= LOAD_ROWS;
                        end
                    end
                end

                WAIT_QUIESCENT: begin
                    if (!compute_streaming) begin
                        rd_idx     <= '0;
                        load_idx   <= '0;
                        data_valid <= 1'b0;
                        state      <= LOAD_ROWS;
                    end
                end

                LOAD_ROWS: begin
                    if (!compute_streaming) begin
                        if (rd_idx < 4'(ARRAY_N)) begin
                            rd_idx     <= rd_idx + 4'd1;
                            data_valid <= 1'b1;
                        end else begin
                            data_valid <= 1'b0;
                        end

                        if (data_valid) begin
                            if (load_idx + 4'd1 == 4'(ARRAY_N)) begin
                                state <= FINISH;
                            end else begin
                                load_idx <= load_idx + 4'd1;
                            end
                        end
                    end
                end

                FINISH: begin
                    data_valid <= 1'b0;
                    done       <= 1'b1;
                    state      <= IDLE;
                end

                default: state <= IDLE;
            endcase
        end
    end

endmodule
