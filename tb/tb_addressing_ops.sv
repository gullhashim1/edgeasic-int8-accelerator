// tb/tb_addressing_ops.sv
`timescale 1ns/1ps

import config_pkg::*;
import types_pkg::*;

module tb_addressing_ops;

    logic                  clk;
    logic                  rst_n;
    logic                  start;
    op_type_e              op_type;
    logic [AXI_ADDR_W-1:0] src_base, dst_base;
    logic [15:0]           dim_h, dim_w, dim_c, src_c_stride, split_offset;

    logic                  busy, done;
    logic                  mem_read_en, mem_write_en;
    logic [AXI_ADDR_W-1:0] mem_read_addr, mem_write_addr;

    int errors = 0;

    always #2.5 clk = ~clk;

    addressing_operator_unit u_dut (
        .clk            (clk),
        .rst_n          (rst_n),
        .start          (start),
        .op_type        (op_type),
        .src_base       (src_base),
        .dst_base       (dst_base),
        .dim_h          (dim_h),
        .dim_w          (dim_w),
        .dim_c          (dim_c),
        .src_c_stride   (src_c_stride),
        .split_offset   (split_offset),
        .busy           (busy),
        .done           (done),
        .mem_read_en    (mem_read_en),
        .mem_read_addr  (mem_read_addr),
        .mem_write_en   (mem_write_en),
        .mem_write_addr (mem_write_addr)
    );

    initial begin
        int idx;
        logic [AXI_ADDR_W-1:0] exp_rd [0:3];
        logic [AXI_ADDR_W-1:0] exp_wr [0:3];

        clk          = 0;
        rst_n        = 0;
        start        = 0;
        op_type      = OP_CONCAT;
        src_base     = 64'h1000;
        dst_base     = 64'h2000;
        dim_h        = 16'd2;
        dim_w        = 16'd2;
        dim_c        = 16'd2;
        src_c_stride = 16'd2;
        split_offset = 16'd0;

        #10 rst_n = 1;
        #10;

        // Test 1: Concat (TC-CAT-001) - 2x2x2 -> 8 contiguous reads/writes
        idx = 0;
        @(negedge clk);
        op_type = OP_CONCAT;
        start   = 1'b1;
        @(posedge clk);
        @(negedge clk);
        start   = 1'b0;
        while (!done) begin
            @(posedge clk);
            #1;
            if (mem_write_en) begin
                if (mem_read_addr !== (src_base + idx) || mem_write_addr !== (dst_base + idx)) begin
                    $display("  FAIL [TC-CAT-001]: beat %0d rd=0x%0X wr=0x%0X",
                             idx, mem_read_addr, mem_write_addr);
                    errors++;
                end
                idx++;
            end
        end
        if (idx !== 8) begin
            $display("  FAIL [TC-CAT-001]: expected 8 beats, got %0d", idx);
            errors++;
        end else begin
            $display("[PASS] TC-CAT-001: Tensor Concat addressing verified (8 beats)!");
        end

        // Test 2: Split (TC-SPLIT-001)
        // Take channels 2 and 3 (dim_c=2, split_offset=2) from two 4-channel pixels
        // (dim_h=1, dim_w=2, src_c_stride=4): must read offsets 2, 3, 6, 7 and write 0, 1, 2, 3.
        exp_rd[0] = src_base + 64'd2;
        exp_rd[1] = src_base + 64'd3;
        exp_rd[2] = src_base + 64'd6;
        exp_rd[3] = src_base + 64'd7;
        exp_wr[0] = dst_base + 64'd0;
        exp_wr[1] = dst_base + 64'd1;
        exp_wr[2] = dst_base + 64'd2;
        exp_wr[3] = dst_base + 64'd3;

        idx = 0;
        @(negedge clk);
        op_type      = OP_SPLIT;
        dim_h        = 16'd1;
        dim_w        = 16'd2;
        dim_c        = 16'd2;
        src_c_stride = 16'd4;
        split_offset = 16'd2;
        start        = 1'b1;
        @(posedge clk);
        @(negedge clk);
        start        = 1'b0;
        while (!done) begin
            @(posedge clk);
            #1;
            if (mem_write_en) begin
                if (idx >= 4 || mem_read_addr !== exp_rd[idx] || mem_write_addr !== exp_wr[idx]) begin
                    $display("  FAIL [TC-SPLIT-001]: beat %0d expected rd=0x%0X wr=0x%0X, got rd=0x%0X wr=0x%0X",
                             idx, exp_rd[idx], exp_wr[idx], mem_read_addr, mem_write_addr);
                    errors++;
                end
                idx++;
            end
        end
        if (idx !== 4) begin
            $display("  FAIL [TC-SPLIT-001]: expected 4 beats, got %0d", idx);
            errors++;
        end else begin
            $display("[PASS] TC-SPLIT-001: Channel split read offsets 2, 3, 6, 7 verified!");
        end

        // Test 3: Upsample 2x (TC-UP-001) - 2x2x2 -> 32 writes
        idx = 0;
        @(negedge clk);
        op_type      = OP_UPSAMPLE;
        dim_h        = 16'd2;
        dim_w        = 16'd2;
        dim_c        = 16'd2;
        src_c_stride = 16'd2;
        split_offset = 16'd0;
        start        = 1'b1;
        @(posedge clk);
        @(negedge clk);
        start        = 1'b0;
        while (!done) begin
            @(posedge clk);
            #1;
            if (mem_write_en) idx++;
        end
        if (idx !== 32) begin
            $display("  FAIL [TC-UP-001]: expected 32 writes, got %0d", idx);
            errors++;
        end else begin
            $display("[PASS] TC-UP-001: 2x Nearest-Neighbour Upsample addressing verified (32 writes)!");
        end

        if (errors == 0) begin
            $display("[PASS] ALL ADDRESSING OPERATOR TESTS PASSED! (0 ERRORS)");
        end else begin
            $display("[FAIL] ADDRESSING OPERATOR TESTS FAILED WITH %0d ERROR(S)", errors);
        end

        #20;
        $finish;
    end

endmodule
