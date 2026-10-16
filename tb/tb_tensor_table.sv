// tb/tb_tensor_table.sv
`timescale 1ns / 1ps

import config_pkg::*;
import types_pkg::*;

module tb_tensor_table;

    logic                   clk;
    logic                   rst_n;

    logic                   tt_write_en;
    logic [TENSOR_ID_W-1:0] tt_write_id;
    tensor_entry_t          tt_write_entry;

    logic [TENSOR_ID_W-1:0] src0_id;
    tensor_entry_t          src0_entry;

    logic [TENSOR_ID_W-1:0] src1_id;
    tensor_entry_t          src1_entry;

    logic                   consume_pulse;
    logic [TENSOR_ID_W-1:0] consume_id;

    logic                   produce_pulse;
    logic [TENSOR_ID_W-1:0] produce_id;

    logic                   err_tensor_invalid;

    always #2.5 clk = ~clk;

    tensor_table u_dut (
        .clk                (clk),
        .rst_n              (rst_n),
        .tt_write_en        (tt_write_en),
        .tt_write_id        (tt_write_id),
        .tt_write_entry     (tt_write_entry),
        .src0_id            (src0_id),
        .src0_entry         (src0_entry),
        .src1_id            (src1_id),
        .src1_entry         (src1_entry),
        .consume_pulse      (consume_pulse),
        .consume_id         (consume_id),
        .produce_pulse      (produce_pulse),
        .produce_id         (produce_id),
        .err_tensor_invalid (err_tensor_invalid)
    );

    initial begin
        clk                = 0;
        rst_n              = 0;
        tt_write_en        = 0;
        tt_write_id        = '0;
        tt_write_entry     = '0;
        src0_id            = '0;
        src1_id            = '0;
        consume_pulse      = 0;
        consume_id         = '0;
        produce_pulse      = 0;
        produce_id         = '0;

        #10 rst_n = 1;
        #10;

        // Test 1: Write Entry & Combinational Lookup (TC-TT-001 & TC-TT-002)
        @(posedge clk);
        tt_write_en                 <= 1'b1;
        tt_write_id                 <= 4'd2;
        tt_write_entry.base         <= 64'h0000_5000;
        tt_write_entry.h            <= 16'd32;
        tt_write_entry.w            <= 16'd32;
        tt_write_entry.c            <= 16'd16;
        tt_write_entry.row_stride   <= 16'd512;
        tt_write_entry.chan_stride  <= 16'd1;
        tt_write_entry.consumer_count <= 8'd2; // Two downstream layers consume this tensor
        tt_write_entry.valid        <= 1'b0;  // Not ready yet

        @(posedge clk);
        tt_write_en <= 1'b0;
        src0_id     <= 4'd2;

        @(posedge clk);
        if (src0_entry.base == 64'h0000_5000 && src0_entry.row_stride == 16'd512 && src0_entry.valid == 1'b0) begin
            $display("[PASS] TC-TT-001 & TC-TT-002: Tensor Table write, read, and stride decode verified!");
        end else begin
            $display("[FAIL] Tensor Table lookup mismatch!");
        end

        // Test 2: Producer Completes (Sets valid bit)
        @(posedge clk);
        produce_pulse <= 1'b1;
        produce_id    <= 4'd2;
        @(posedge clk);
        produce_pulse <= 1'b0;

        @(posedge clk);
        if (src0_entry.valid == 1'b1) begin
            $display("[PASS] Producer pulse successfully set tensor valid bit!");
        end else begin
            $display("[FAIL] Valid bit not asserted on producer pulse!");
        end

        // Test 3: Consumer Lifetime Tracking (TC-TT-003)
        // First consumer completes
        @(posedge clk);
        consume_pulse <= 1'b1;
        consume_id    <= 4'd2;
        @(posedge clk);
        consume_pulse <= 1'b0;

        @(posedge clk);
        if (src0_entry.consumer_count == 8'd1 && src0_entry.valid == 1'b1) begin
            $display("[PASS] TC-TT-003: First consumer decremented count; tensor preserved for second consumer!");
        end else begin
            $display("[FAIL] Consumer count decrement error!");
        end

        // Second consumer completes (reaches zero, frees tensor)
        @(posedge clk);
        consume_pulse <= 1'b1;
        consume_id    <= 4'd2;
        @(posedge clk);
        consume_pulse <= 1'b0;

        @(posedge clk);
        if (src0_entry.consumer_count == 8'd0 && src0_entry.valid == 1'b0) begin
            $display("[PASS] TC-TT-003: Final consumer decremented count to 0; tensor freed!");
        end else begin
            $display("[FAIL] Tensor not freed on final consumer!");
        end

        #20;
        $finish;
    end

endmodule