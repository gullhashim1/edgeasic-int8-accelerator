// tb/tb_pooling_address_gen.sv
`timescale 1ns/1ps

import config_pkg::*;
import types_pkg::*;

module tb_pooling_address_gen;

    logic                  clk;
    logic                  rst_n;
    logic                  start;
    logic [2:0]            pool_size;
    logic [15:0]           in_h, in_w, in_c;
    logic [AXI_ADDR_W-1:0] src_base, dst_base;

    logic                  busy, done;
    logic                  mem_read_en;
    logic [AXI_ADDR_W-1:0] mem_read_addr;
    logic                  mem_write_en;
    logic [AXI_ADDR_W-1:0] mem_write_addr;
    logic                  window_last_sample;

    int errors = 0;

    always #2.5 clk = ~clk;

    pooling_address_gen u_dut (
        .clk                (clk),
        .rst_n              (rst_n),
        .start              (start),
        .pool_size          (pool_size),
        .in_h               (in_h),
        .in_w               (in_w),
        .in_c               (in_c),
        .src_base           (src_base),
        .dst_base           (dst_base),
        .busy               (busy),
        .done               (done),
        .mem_read_en        (mem_read_en),
        .mem_read_addr      (mem_read_addr),
        .mem_write_en       (mem_write_en),
        .mem_write_addr     (mem_write_addr),
        .window_last_sample (window_last_sample)
    );

    task automatic run_pool_case(
        input logic [2:0]  p_size,
        input logic [15:0] h,
        input logic [15:0] w,
        input logic [15:0] c,
        input string       label
    );
        int wr_count, rd_count;
        int exp_writes, exp_reads;
        logic [AXI_ADDR_W-1:0] exp_addr;
        logic [AXI_ADDR_W-1:0] src_limit;
        begin
            pool_size  = p_size;
            in_h       = h;
            in_w       = w;
            in_c       = c;
            src_base   = 64'h1000;
            dst_base   = 64'h2000;
            src_limit  = src_base + (h * w * c);
            wr_count   = 0;
            rd_count   = 0;
            exp_writes = (h / p_size) * (w / p_size) * c;
            exp_reads  = exp_writes * p_size * p_size;

            @(negedge clk);
            start = 1'b1;
            @(posedge clk);
            @(negedge clk);
            start = 1'b0;

            while (!done) begin
                @(posedge clk);
                #1;
                if (mem_read_en) begin
                    if (mem_read_addr < src_base || mem_read_addr >= src_limit) begin
                        $display("  FAIL [%s]: read #%0d out-of-bounds addr 0x%0X (valid [0x%0X, 0x%0X))",
                                 label, rd_count, mem_read_addr, src_base, src_limit);
                        errors++;
                    end
                    rd_count++;
                end
                if (mem_write_en) begin
                    exp_addr = dst_base + wr_count;
                    if (mem_write_addr !== exp_addr) begin
                        $display("  FAIL [%s]: write #%0d expected addr 0x%0X, got 0x%0X",
                                 label, wr_count, exp_addr, mem_write_addr);
                        errors++;
                    end
                    wr_count++;
                end
            end

            if (wr_count !== exp_writes || rd_count !== exp_reads) begin
                $display("  FAIL [%s]: expected %0d writes / %0d reads, observed %0d writes / %0d reads",
                         label, exp_writes, exp_reads, wr_count, rd_count);
                errors++;
            end else begin
                $display("  PASS [%s]: %0d in-bounds reads & %0d contiguous output writes verified.",
                         label, rd_count, wr_count);
            end
        end
    endtask

    initial begin
        clk       = 0;
        rst_n     = 0;
        start     = 0;
        pool_size = 3'd2;
        in_h      = 16'd4;
        in_w      = 16'd4;
        in_c      = 16'd1;
        src_base  = 64'h1000;
        dst_base  = 64'h2000;

        #10 rst_n = 1;
        #10;

        // 2x2 pooling over 4x4x1 -> 16 reads, 4 writes (0..3)
        run_pool_case(3'd2, 16'd4, 16'd4, 16'd1, "TC-POOL-001 4x4x1 2x2");
        // 2x2 pooling over 4x4x2 -> 32 reads, 8 writes (0..7)
        run_pool_case(3'd2, 16'd4, 16'd4, 16'd2, "TC-POOL-002 4x4x2 2x2");
        // Non-divisible 3x3x1 with 2x2 pooling -> 4 in-bounds reads (< 9), 1 write (0)
        run_pool_case(3'd2, 16'd3, 16'd3, 16'd1, "TC-POOL-003 3x3x1 2x2 non-divisible");
        // Non-divisible 5x5x2 with 2x2 pooling -> 32 in-bounds reads (< 50), 8 writes (0..7)
        run_pool_case(3'd2, 16'd5, 16'd5, 16'd2, "TC-POOL-004 5x5x2 2x2 non-divisible");

        if (errors == 0) begin
            $display("[PASS] ALL POOLING ADDRESS GENERATOR TESTS PASSED! (0 ERRORS)");
        end else begin
            $display("[FAIL] POOLING ADDRESS GENERATOR FAILED WITH %0d ERROR(S)", errors);
        end

        #20 $finish;
    end

endmodule
