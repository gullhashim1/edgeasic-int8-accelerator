// rtl/control/graph_scheduler.sv
`timescale 1ns / 1ps

import config_pkg::*;
import types_pkg::*;

module graph_scheduler #(
    parameter int TIMEOUT_LIMIT = 1024
) (
    input  logic                   clk,
    input  logic                   rst_n,
    input  logic                   soft_reset,

    // Scheduler Enable & Ring Interface
    input  logic                   sched_enable,
    input  logic                   ring_empty,
    input  wire descriptor_t       ring_head_desc,
    output logic                   ring_pop,

    // Tensor Table Dual Lookup Interface
    output logic [TENSOR_ID_W-1:0] tt_src0_id,
    input  wire tensor_entry_t     tt_src0_entry,
    output logic [TENSOR_ID_W-1:0] tt_src1_id,
    input  wire tensor_entry_t     tt_src1_entry,

    // Tensor Table Lifetime & Producer Updates
    output logic                   tt_produce_pulse,
    output logic [TENSOR_ID_W-1:0] tt_produce_id,
    output logic                   tt_consume0_pulse,
    output logic [TENSOR_ID_W-1:0] tt_consume0_id,
    output logic                   tt_consume1_pulse,
    output logic [TENSOR_ID_W-1:0] tt_consume1_id,

    // Engine Dispatch & Handshake
    output logic                   dispatch_valid,
    output descriptor_t            dispatch_desc,
    input  logic                   engine_busy,
    input  logic                   engine_done,

    // Error & Status Reporting
    output logic                   sched_halted,
    output logic                   error_timeout
);

    typedef enum logic [2:0] {
        IDLE,
        CHECK_DEPS,
        ISSUE_DESC,
        WAIT_DONE,
        HALTED
    } state_e;

    state_e      state;
    descriptor_t active_desc;
    int unsigned stall_timer;

    // Identify whether current descriptor requires two source tensors (rejoin)
    logic uses_src1;
    logic deps_ready;

    assign uses_src1  = active_desc.residual_en || (active_desc.op_type == OP_CONCAT);
    assign deps_ready = !active_desc.tensor_table_en ||
                        (tt_src0_entry.valid && (!uses_src1 || tt_src1_entry.valid));

    assign tt_src0_id    = (state == CHECK_DEPS) ? active_desc.src0_tensor_id : ring_head_desc.src0_tensor_id;
    assign tt_src1_id    = (state == CHECK_DEPS) ? active_desc.src1_tensor_id : ring_head_desc.src1_tensor_id;
    assign dispatch_desc = active_desc;
    assign sched_halted  = (state == HALTED);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state             <= IDLE;
            active_desc       <= '0;
            ring_pop          <= 1'b0;
            dispatch_valid    <= 1'b0;
            tt_produce_pulse  <= 1'b0;
            tt_produce_id     <= '0;
            tt_consume0_pulse <= 1'b0;
            tt_consume0_id    <= '0;
            tt_consume1_pulse <= 1'b0;
            tt_consume1_id    <= '0;
            error_timeout     <= 1'b0;
            stall_timer       <= 0;
        end else if (soft_reset) begin
            state             <= IDLE;
            ring_pop          <= 1'b0;
            dispatch_valid    <= 1'b0;
            tt_produce_pulse  <= 1'b0;
            tt_consume0_pulse <= 1'b0;
            tt_consume1_pulse <= 1'b0;
            error_timeout     <= 1'b0;
            stall_timer       <= 0;
        end else begin
            ring_pop          <= 1'b0;
            dispatch_valid    <= 1'b0;
            tt_produce_pulse  <= 1'b0;
            tt_consume0_pulse <= 1'b0;
            tt_consume1_pulse <= 1'b0;

            case (state)
                IDLE: begin
                    stall_timer <= 0;
                    if (sched_enable && !ring_empty && !engine_busy) begin
                        active_desc <= ring_head_desc;
                        ring_pop    <= 1'b1;
                        state       <= CHECK_DEPS;
                    end
                end

                CHECK_DEPS: begin
                    if (deps_ready) begin
                        stall_timer <= 0;
                        state       <= ISSUE_DESC;
                    end else if (stall_timer >= TIMEOUT_LIMIT) begin
                        error_timeout <= 1'b1;
                        state         <= HALTED;
                    end else begin
                        stall_timer <= stall_timer + 1;
                    end
                end

                ISSUE_DESC: begin
                    dispatch_valid <= 1'b1;
                    state          <= WAIT_DONE;
                end

                WAIT_DONE: begin
                    if (engine_done) begin
                        if (active_desc.tensor_table_en) begin
                            tt_produce_pulse  <= 1'b1;
                            tt_produce_id     <= active_desc.dst_tensor_id;
                            tt_consume0_pulse <= 1'b1;
                            tt_consume0_id    <= active_desc.src0_tensor_id;
                            if (uses_src1) begin
                                tt_consume1_pulse <= 1'b1;
                                tt_consume1_id    <= active_desc.src1_tensor_id;
                            end
                        end
                        state <= IDLE;
                    end
                end

                HALTED: begin
                    state <= HALTED;
                end

                default: state <= IDLE;
            endcase
        end
    end

endmodule