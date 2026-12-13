// tb/tb_graph_branch_rejoin.sv
`timescale 1ns / 1ps

import config_pkg::*;
import types_pkg::*;

module tb_graph_branch_rejoin;

    logic                   clk;
    logic                   rst_n;
    logic                   soft_reset;

    logic                   sched_enable;
    logic                   ring_empty;
    descriptor_t            ring_head_desc;
    logic                   ring_pop;

    logic [TENSOR_ID_W-1:0] tt_src0_id, tt_src1_id;
    tensor_entry_t          tt_src0_entry, tt_src1_entry;

    logic                   tt_produce_pulse, tt_consume0_pulse, tt_consume1_pulse;
    logic [TENSOR_ID_W-1:0] tt_produce_id, tt_consume0_id, tt_consume1_id;

    logic                   dispatch_valid;
    descriptor_t            dispatch_desc;
    logic                   engine_busy, engine_done;
    logic                   sched_halted, error_timeout;

    always #2.5 clk = ~clk;

    graph_scheduler #(
        .TIMEOUT_LIMIT(30)
    ) u_dut (
        .clk               (clk),
        .rst_n             (rst_n),
        .soft_reset        (soft_reset),
        .sched_enable      (sched_enable),
        .ring_empty        (ring_empty),
        .ring_head_desc    (ring_head_desc),
        .ring_pop          (ring_pop),
        .tt_src0_id        (tt_src0_id),
        .tt_src0_entry     (tt_src0_entry),
        .tt_src1_id        (tt_src1_id),
        .tt_src1_entry     (tt_src1_entry),
        .tt_produce_pulse  (tt_produce_pulse),
        .tt_produce_id     (tt_produce_id),
        .tt_consume0_pulse (tt_consume0_pulse),
        .tt_consume0_id    (tt_consume0_id),
        .tt_consume1_pulse (tt_consume1_pulse),
        .tt_consume1_id    (tt_consume1_id),
        .dispatch_valid    (dispatch_valid),
        .dispatch_desc     (dispatch_desc),
        .engine_busy       (engine_busy),
        .engine_done       (engine_done),
        .sched_halted      (sched_halted),
        .error_timeout     (error_timeout)
    );

    initial begin
        clk            = 0;
        rst_n          = 0;
        soft_reset     = 0;
        sched_enable   = 0;
        ring_empty     = 1;
        ring_head_desc = '0;
        tt_src0_entry  = '0;
        tt_src1_entry  = '0;
        engine_busy    = 0;
        engine_done    = 0;

        #10 rst_n = 1;
        #10;

        // -----------------------------------------------------------------
        // TC-GS-003 & TC-GS-005: Branch Fan-Out & Lifetime Pulse Verification
        // -----------------------------------------------------------------
        @(posedge clk);
        ring_head_desc.op_type         <= OP_CONV2D;
        ring_head_desc.tensor_table_en <= 1'b1;
        ring_head_desc.src0_tensor_id  <= 4'd1; // Shared branch tensor
        ring_head_desc.dst_tensor_id   <= 4'd4;
        tt_src0_entry.valid            <= 1'b1;
        tt_src0_entry.consumer_count   <= 8'd2;
        ring_empty                     <= 1'b0;
        sched_enable                   <= 1'b1;

        while (!ring_pop) @(posedge clk);
        @(posedge clk);
        ring_empty <= 1'b1;

        while (!dispatch_valid) @(posedge clk);
        @(posedge clk);
        engine_done <= 1'b1;
        @(posedge clk);
        engine_done <= 1'b0;
        #1; // Allow non-blocking registered pulses to settle after clock edge

        // Check that consume0_pulse and produce_pulse fired on completion
        if (tt_consume0_pulse && tt_consume0_id === 4'd1 && tt_produce_pulse && tt_produce_id === 4'd4) begin
            $display("[PASS] TC-GS-003 & TC-GS-005: Branch consumer decrement and dst valid pulses verified!");
        end else begin
            $display("[FAIL] TC-GS-003/005: Missing lifetime update pulses on layer completion!");
        end

        @(posedge clk);

        // -----------------------------------------------------------------
        // TC-GS-004: Dual-Source Rejoin Synchronisation (Stalls until BOTH valid)
        // -----------------------------------------------------------------
        ring_head_desc.op_type         <= OP_CONCAT;
        ring_head_desc.tensor_table_en <= 1'b1;
        ring_head_desc.src0_tensor_id  <= 4'd4;
        ring_head_desc.src1_tensor_id  <= 4'd5;
        tt_src0_entry.valid            <= 1'b1; // Branch A ready
        tt_src1_entry.valid            <= 1'b0; // Branch B still pending
        ring_empty                     <= 1'b0;

        while (!ring_pop) @(posedge clk);
        @(posedge clk);
        ring_empty <= 1'b1;

        // Verify scheduler stalls while src1 is invalid
        repeat (5) begin
            @(posedge clk);
            if (dispatch_valid !== 1'b0) begin
                $display("[FAIL] TC-GS-004: Rejoin issued early while src1 invalid!");
            end
        end

        // Complete Branch B -> assert src1 valid
        tt_src1_entry.valid <= 1'b1;
        while (!dispatch_valid) @(posedge clk);
        $display("[PASS] TC-GS-004: Rejoin descriptor stalled until both branches were valid!");

        // Complete rejoin and check dual consume pulses
        @(posedge clk);
        engine_done <= 1'b1;
        @(posedge clk);
        engine_done <= 1'b0;
        #1; // Allow non-blocking registered pulses to settle after clock edge

        if (tt_consume0_pulse && tt_consume1_pulse) begin
            $display("[PASS] TC-GS-004: Dual consumer lifetime pulses emitted on rejoin completion!");
        end else begin
            $display("[FAIL] TC-GS-004: Dual consumer pulses missing!");
        end

        #20 $finish;
    end

endmodule