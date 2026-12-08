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

    // Tensor Table Lookup Interface
    output logic [TENSOR_ID_W-1:0] tt_src0_id,
    input  wire tensor_entry_t     tt_src0_entry,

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

    // Continuous lookup of the current head descriptor's primary source tensor
    assign tt_src0_id    = (state == CHECK_DEPS) ? active_desc.src0_tensor_id : ring_head_desc.src0_tensor_id;
    assign dispatch_desc = active_desc;
    assign sched_halted  = (state == HALTED);

    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state          <= IDLE;
            active_desc    <= '0;
            ring_pop       <= 1'b0;
            dispatch_valid <= 1'b0;
            error_timeout  <= 1'b0;
            stall_timer    <= 0;
        end else if (soft_reset) begin
            state          <= IDLE;
            ring_pop       <= 1'b0;
            dispatch_valid <= 1'b0;
            error_timeout  <= 1'b0;
            stall_timer    <= 0;
        end else begin
            ring_pop       <= 1'b0;
            dispatch_valid <= 1'b0;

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
                    // If Tensor Table is disabled, bypass dependency check; otherwise wait for src0 valid
                    if (!active_desc.tensor_table_en || tt_src0_entry.valid) begin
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
                        state <= IDLE;
                    end
                end

                HALTED: begin
                    // Preserve state for host inspection until soft_reset or hard reset
                    state <= HALTED;
                end

                default: state <= IDLE;
            endcase
        end
    end

endmodule