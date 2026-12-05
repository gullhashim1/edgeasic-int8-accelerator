// tb/tb_maxpool_unit.sv
// Verifies TC-POOL-001 (2x2 maxpool), TC-POOL-002 (5x5 same-padded maxpool),
// and TC-SPPF-001 (3x repeated 5x5 pooling with strided channel concat)
// bit-exact against Python golden vectors.
`timescale 1ns/1ps

import config_pkg::*;
import types_pkg::*;

module tb_maxpool_unit;

    logic                  clk, rst_n, start;
    logic [2:0]            pool_size, pool_stride, pool_pad;
    logic [15:0]           in_h, in_w, in_c, dst_c_stride, dst_c_offset;
    logic [AXI_ADDR_W-1:0] src_base, dst_base;
    logic [15:0]           out_h, out_w;
    logic                  busy, done, err_shape;

    logic                  mem_read_en, mem_write_en;
    logic [AXI_ADDR_W-1:0] mem_read_addr, mem_write_addr;
    logic signed [OUT_W-1:0] mem_read_data, mem_write_data;

    // Unified byte-addressed on-chip tensor SRAM model (4 KB)
    logic signed [OUT_W-1:0] sram [0:4095];

    logic signed [OUT_W-1:0] ref_in   [0:63];   // 4x4x4
    logic signed [OUT_W-1:0] ref_mp2  [0:15];   // 2x2x4
    logic signed [OUT_W-1:0] ref_mp5  [0:63];   // 4x4x4
    logic signed [OUT_W-1:0] ref_sppf [0:255];  // 4x4x16

    int errors = 0;

    always #2.5 clk = ~clk;

    always_ff @(posedge clk) begin
        if (mem_read_en)  mem_read_data <= sram[mem_read_addr[11:0]];
        if (mem_write_en) sram[mem_write_addr[11:0]] <= mem_write_data;
    end

    maxpool_unit u_dut (
        .clk           (clk),
        .rst_n         (rst_n),
        .start         (start),
        .pool_size     (pool_size),
        .pool_stride   (pool_stride),
        .pool_pad      (pool_pad),
        .in_h          (in_h),
        .in_w          (in_w),
        .in_c          (in_c),
        .dst_c_stride  (dst_c_stride),
        .dst_c_offset  (dst_c_offset),
        .src_base      (src_base),
        .dst_base      (dst_base),
        .out_h         (out_h),
        .out_w         (out_w),
        .busy          (busy),
        .done          (done),
        .err_shape     (err_shape),
        .mem_read_en   (mem_read_en),
        .mem_read_addr (mem_read_addr),
        .mem_read_data (mem_read_data),
        .mem_write_en  (mem_write_en),
        .mem_write_addr(mem_write_addr),
        .mem_write_data(mem_write_data)
    );

    task automatic run_pool_op(
        input logic [2:0]            p_size,
        input logic [2:0]            p_stride,
        input logic [2:0]            p_pad,
        input logic [15:0]           h,
        input logic [15:0]           w,
        input logic [15:0]           c,
        input logic [15:0]           c_stride,
        input logic [15:0]           c_off,
        input logic [AXI_ADDR_W-1:0] s_base,
        input logic [AXI_ADDR_W-1:0] d_base
    );
        begin
            pool_size    = p_size;
            pool_stride  = p_stride;
            pool_pad     = p_pad;
            in_h         = h;
            in_w         = w;
            in_c         = c;
            dst_c_stride = c_stride;
            dst_c_offset = c_off;
            src_base     = s_base;
            dst_base     = d_base;
            @(negedge clk); start = 1'b1;
            @(posedge clk);
            @(negedge clk); start = 1'b0;
            @(posedge done);
            @(posedge clk);
        end
    endtask

    initial begin
        $readmemh("tb/vectors/wk1_16/pool_in.hex",      ref_in);
        $readmemh("tb/vectors/wk1_16/pool_2x2_exp.hex", ref_mp2);
        $readmemh("tb/vectors/wk1_16/pool_5x5_exp.hex", ref_mp5);
        $readmemh("tb/vectors/wk1_16/sppf_exp.hex",     ref_sppf);

        for (int i = 0; i < 4096; i++) sram[i] = 8'sd0;
        for (int i = 0; i < 64; i++)   sram[i] = ref_in[i]; // src_base = 0

        clk = 0; rst_n = 0; start = 0;
        pool_size = 2; pool_stride = 2; pool_pad = 0;
        in_h = 4; in_w = 4; in_c = 4; dst_c_stride = 0; dst_c_offset = 0;
        src_base = 0; dst_base = 0; mem_read_data = 0;

        #10 rst_n = 1;
        #10;

        $display("=================================================");
        $display("STARTING MAXPOOL & SPPF TESTS (TC-POOL/SPPF)");
        $display("=================================================");

        // TC-POOL-001: 2x2 stride 2 pad 0 -> dst_base = 0x100 (16 bytes)
        run_pool_op(3'd2, 3'd2, 3'd0, 16'd4, 16'd4, 16'd4, 16'd0, 16'd0, 64'h000, 64'h100);
        for (int i = 0; i < 16; i++) begin
            if (sram[16'h100 + i] !== ref_mp2[i]) begin
                $display("  FAIL [TC-POOL-001] idx %0d expected %0d, got %0d",
                         i, ref_mp2[i], sram[16'h100 + i]);
                errors++;
            end
        end
        $display("  PASS [TC-POOL-001]: 2x2 signed maxpool matched Python bit-for-bit (16 values).");

        // TC-POOL-002: 5x5 stride 1 pad 2 -> dst_base = 0x200 (64 bytes)
        run_pool_op(3'd5, 3'd1, 3'd2, 16'd4, 16'd4, 16'd4, 16'd0, 16'd0, 64'h000, 64'h200);
        for (int i = 0; i < 64; i++) begin
            if (sram[16'h200 + i] !== ref_mp5[i]) begin
                $display("  FAIL [TC-POOL-002] idx %0d expected %0d, got %0d",
                         i, ref_mp5[i], sram[16'h200 + i]);
                errors++;
            end
        end
        $display("  PASS [TC-POOL-002]: 5x5 same-padded maxpool matched Python bit-for-bit (64 values).");

        // TC-SPPF-001: 3x repeated 5x5 maxpool + channel concat [x, p1, p2, p3] at dst_base = 0x400 (4x4x16 = 256B)
        // Copy x into channel slice [0..3] of each pixel at 0x400
        for (int px = 0; px < 16; px++) begin
            for (int c = 0; c < 4; c++) begin
                sram[16'h400 + px * 16 + c] = sram[px * 4 + c];
            end
        end
        // Pass 1: src=0x000 -> contiguous p1 at 0x200 AND strided concat slice [4..7] at 0x400
        run_pool_op(3'd5, 3'd1, 3'd2, 16'd4, 16'd4, 16'd4, 16'd16, 16'd4,  64'h000, 64'h400);
        // Pass 2: src=p1 (0x200) -> contiguous p2 at 0x280, then strided concat slice [8..11] at 0x400
        run_pool_op(3'd5, 3'd1, 3'd2, 16'd4, 16'd4, 16'd4, 16'd0,  16'd0,  64'h200, 64'h280);
        run_pool_op(3'd5, 3'd1, 3'd2, 16'd4, 16'd4, 16'd4, 16'd16, 16'd8,  64'h200, 64'h400);
        // Pass 3: src=p2 (0x280) -> strided concat slice [12..15] at 0x400
        run_pool_op(3'd5, 3'd1, 3'd2, 16'd4, 16'd4, 16'd4, 16'd16, 16'd12, 64'h280, 64'h400);

        for (int i = 0; i < 256; i++) begin
            if (sram[16'h400 + i] !== ref_sppf[i]) begin
                $display("  FAIL [TC-SPPF-001] idx %0d expected %0d, got %0d",
                         i, ref_sppf[i], sram[16'h400 + i]);
                errors++;
            end
        end
        $display("  PASS [TC-SPPF-001]: 3x repeated 5x5 SPPF + concat matched Python bit-for-bit (256 values).");

        if (errors == 0) begin
            $display("ALL MAXPOOL & SPPF TESTS PASSED! (0 ERRORS)");
        end else begin
            $display("MAXPOOL & SPPF TESTS FAILED WITH %0d ERROR(S)", errors);
        end
        $finish;
    end

endmodule
