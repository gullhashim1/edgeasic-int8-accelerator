// tb/tb_graph_scheduler.sv
`timescale 1ns / 1ps

import config_pkg::*;
import types_pkg::*;

module tb_graph_scheduler;

    logic                   clk;
    logic                   rst_n;
    logic                   soft_reset;

    logic                   sched_enable;
    logic                   ring_empty;
    descriptor_t            ring_head_desc;
    logic                   ring_pop;

    logic [TENSOR_ID_W-1:0] tt_src0_id;
    tensor_entry_t          tt_src0_entry;

    logic                   dispatch_valid;
    descriptor_t            dispatch_desc;
    logic                   engine_busy;
    logic                   engine_done;

    logic                   sched_halted;
    logic                   error_timeout;

    always #2.5 clk = ~clk;

    // Instantiate DUT with short timeout for deadlock verification
    graph_scheduler #(
        .TIMEOUT_LIMIT(15)
    ) u_dut (
        .clk            (clk),
        .rst_n          (rst_n),
        .soft_reset     (soft_reset),
        .sched_enable   (sched_enable),
        .ring_empty     (ring_empty),
        .ring_head_desc (ring_head_desc),
        .ring_pop       (ring_pop),
        .tt_src0_id     (tt_src0_id),
        .tt_src0_entry  (tt_src0_entry),
        .dispatch_valid (dispatch_valid),
        .dispatch_desc  (dispatch_desc),
        .engine_busy    (engine_busy),
        .engine_done    (engine_done),
        .sched_halted   (sched_halted),
        .error_timeout  (error_timeout)
    );

    initial begin
        clk            = 0;
        rst_n          = 0;
        soft_reset     = 0;
        sched_enable   = 0;
        ring_empty     = 1;
        ring_head_desc = '0;
        tt_src0_entry  = '0;
        engine_busy    = 0;
        engine_done    = 0;

        #10 rst_n = 1;
        #10;

        // -----------------------------------------------------------------
        // TC-GS-001: In-order layer sequence when dependency is ready
        // -----------------------------------------------------------------
        @(posedge clk);
        ring_head_desc.op_type         <= OP_CONV2D;
        ring_head_desc.tensor_table_en <= 1'b1;
        ring_head_desc.src0_tensor_id  <= 4'd1;
        ring_head_desc.dst_tensor_id   <= 4'd2;
        tt_src0_entry.valid            <= 1'b1;
        ring_empty                     <= 1'b0;
        sched_enable                   <= 1'b1;

        // Wait for ring_pop
        while (!ring_pop) @(posedge clk);
        @(posedge clk);
        ring_empty <= 1'b1;

        // Wait for dispatch_valid
        while (!dispatch_valid) @(posedge clk);
        if (dispatch_desc.op_type === OP_CONV2D && dispatch_desc.dst_tensor_id === 4'd2) begin
            $display("[PASS] TC-GS-001: In-order descriptor issued cleanly when tensor valid!");
        end else begin
            $display("[FAIL] TC-GS-001: Dispatched descriptor fields mismatched!");
        end

        // Simulate engine execution completion
        @(posedge clk);
        engine_busy <= 1'b1;
        repeat (3) @(posedge clk);
        engine_busy <= 1'b0;
        engine_done <= 1'b1;
        @(posedge clk);
        engine_done <= 1'b0;
        @(posedge clk);

        // -----------------------------------------------------------------
        // TC-GS-002: Dependency stall until producer completes
        // -----------------------------------------------------------------
        ring_head_desc.op_type         <= OP_CONV_GEMM;
        ring_head_desc.tensor_table_en <= 1'b1;
        ring_head_desc.src0_tensor_id  <= 4'd2;
        ring_head_desc.dst_tensor_id   <= 4'd3;
        tt_src0_entry.valid            <= 1'b0; // Producer not done yet
        ring_empty                     <= 1'b0;

        while (!ring_pop) @(posedge clk);
        @(posedge clk);
        ring_empty <= 1'b1;

        // Hold invalid for 6 cycles and confirm scheduler stalls (no dispatch_valid)
        repeat (6) begin
            @(posedge clk);
            if (dispatch_valid !== 1'b0) begin
                $display("[FAIL] TC-GS-002: Scheduler issued prematurely while src0 invalid!");
            end
        end

        // Producer completes -> assert valid
        tt_src0_entry.valid <= 1'b1;
        while (!dispatch_valid) @(posedge clk);
        $display("[PASS] TC-GS-002: Scheduler stalled on invalid tensor and issued upon producer completion!");

        // Complete layer
        @(posedge clk);
        engine_done <= 1'b1;
        @(posedge clk);
        engine_done <= 1'b0;
        @(posedge clk);

        // -----------------------------------------------------------------
        // Deadlock Guard Verification (A-GS-02)
        // -----------------------------------------------------------------
        tt_src0_entry.valid <= 1'b0;
        ring_empty          <= 1'b0;
        while (!ring_pop) @(posedge clk);
        @(posedge clk);
        ring_empty <= 1'b1;

        while (!error_timeout) @(posedge clk);
        if (sched_halted === 1'b1) begin
            $display("[PASS] A-GS-02: Deadlock watchdog triggered error_timeout and halted scheduler!");
        end else begin
            $display("[FAIL] A-GS-02: Scheduler did not halt on timeout!");
        end

        #20 $finish;
    end

endmodule