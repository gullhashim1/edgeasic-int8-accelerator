// tb/tb_conv2d_window_gen.sv
// Verifies TC-WGEN-001 (3x3 s1 counters), TC-WGEN-002 (padding edges/corners),
// TC-CONV1X1-001 (1x1 mode), TC-STRIDE-001 (stride-2), and negative shape check.
`timescale 1ns/1ps

import config_pkg::*;
import types_pkg::*;

module tb_conv2d_window_gen;

    logic                  clk, rst_n, enable, start;
    logic [15:0]           in_h, in_w, in_c;
    logic [3:0]            kernel, stride, pad;
    logic [AXI_ADDR_W-1:0] src_base;

    logic [15:0]           out_h, out_w;
    logic                  busy, done, err_shape;
    logic                  beat_valid;
    logic [15:0]           cur_oh, cur_ow, cur_ic;
    logic [3:0]            cur_kh, cur_kw;
    logic [15:0]           out_m_idx, out_k_idx;
    logic                  is_pad, act_rd_en, mac_active_beat;
    logic [AXI_ADDR_W-1:0] act_rd_addr;

    int errors = 0;

    always #2.5 clk = ~clk;

    conv2d_window_gen u_dut (
        .clk            (clk),
        .rst_n          (rst_n),
        .enable         (enable),
        .start          (start),
        .in_h           (in_h),
        .in_w           (in_w),
        .in_c           (in_c),
        .kernel         (kernel),
        .stride         (stride),
        .pad            (pad),
        .src_base       (src_base),
        .out_h          (out_h),
        .out_w          (out_w),
        .busy           (busy),
        .done           (done),
        .err_shape      (err_shape),
        .beat_valid     (beat_valid),
        .cur_oh         (cur_oh),
        .cur_ow         (cur_ow),
        .cur_kh         (cur_kh),
        .cur_kw         (cur_kw),
        .cur_ic         (cur_ic),
        .out_m_idx      (out_m_idx),
        .out_k_idx      (out_k_idx),
        .is_pad         (is_pad),
        .act_rd_en      (act_rd_en),
        .act_rd_addr    (act_rd_addr),
        .mac_active_beat(mac_active_beat)
    );

    task automatic run_window_test(
        input logic [15:0] h,
        input logic [15:0] w,
        input logic [15:0] c,
        input logic [3:0]  k,
        input logic [3:0]  s,
        input logic [3:0]  p,
        input string       label
    );
        int exp_oh, exp_ow;
        int total_beats, pad_beats, mac_beats;
        int ih, iw;
        logic exp_pad;
        logic [AXI_ADDR_W-1:0] exp_addr;
        begin
            in_h     = h;
            in_w     = w;
            in_c     = c;
            kernel   = k;
            stride   = s;
            pad      = p;
            src_base = 64'h1000;
            enable   = 1'b1;

            exp_oh = (h + 2 * p - k) / s + 1;
            exp_ow = (w + 2 * p - k) / s + 1;

            @(negedge clk);
            start = 1'b1;
            @(posedge clk);
            @(negedge clk);
            start = 1'b0;

            total_beats = 0;
            pad_beats   = 0;
            mac_beats   = 0;

            while (!done) begin
                #1;
                if (beat_valid) begin
                    ih = cur_oh * s + cur_kh - p;
                    iw = cur_ow * s + cur_kw - p;
                    exp_pad = (ih < 0) || (ih >= h) || (iw < 0) || (iw >= w);
                    exp_addr = exp_pad ? 64'h0 : (src_base + ((ih * w + iw) * c + cur_ic));

                    if (is_pad !== exp_pad || act_rd_en !== !exp_pad ||
                        mac_active_beat !== !exp_pad || act_rd_addr !== exp_addr) begin
                        $display("  FAIL [%s] beat %0d (oh=%0d,ow=%0d,kh=%0d,kw=%0d,ic=%0d): pad=%0b(exp %0b) addr=0x%0X(exp 0x%0X)",
                                 label, total_beats, cur_oh, cur_ow, cur_kh, cur_kw, cur_ic,
                                 is_pad, exp_pad, act_rd_addr, exp_addr);
                        errors++;
                    end
                    if (out_m_idx !== (cur_oh * exp_ow + cur_ow) ||
                        out_k_idx !== ((cur_kh * k + cur_kw) * c + cur_ic)) begin
                        $display("  FAIL [%s] m/k idx mismatch: m=%0d k=%0d", label, out_m_idx, out_k_idx);
                        errors++;
                    end
                    total_beats++;
                    if (is_pad) pad_beats++;
                    if (mac_active_beat) mac_beats++;
                end
                @(posedge clk);
            end

            if (out_h !== exp_oh || out_w !== exp_ow ||
                total_beats !== (exp_oh * exp_ow * k * k * c) ||
                (pad_beats + mac_beats) !== total_beats) begin
                $display("  FAIL [%s] summary mismatch: out=%0dx%0d beats=%0d pad=%0d mac=%0d",
                         label, out_h, out_w, total_beats, pad_beats, mac_beats);
                errors++;
            end else begin
                $display("  PASS [%s]: out=%0dx%0d total=%0d beats (mac_active=%0d, zero_pad=%0d)",
                         label, out_h, out_w, total_beats, mac_beats, pad_beats);
            end
        end
    endtask

    initial begin
        clk = 0; rst_n = 0; enable = 1; start = 0;
        in_h = 0; in_w = 0; in_c = 0; kernel = 1; stride = 1; pad = 0; src_base = 0;
        #10 rst_n = 1;
        #10;

        $display("=================================================");
        $display("STARTING CONV2D WINDOW GENERATOR TESTS");
        $display("=================================================");

        // TC-WGEN-001: 3x3 stride 1 pad 0 over 4x4x2
        run_window_test(16'd4, 16'd4, 16'd2, 4'd3, 4'd1, 4'd0, "TC-WGEN-001 3x3 s1 p0");

        // TC-WGEN-002: 3x3 stride 1 pad 1 over 3x3x2 (edges and corners padded)
        run_window_test(16'd3, 16'd3, 16'd2, 4'd3, 4'd1, 4'd1, "TC-WGEN-002 3x3 s1 p1");

        // TC-CONV1X1-001: 1x1 stride 1 pad 0 over 4x4x4
        run_window_test(16'd4, 16'd4, 16'd4, 4'd1, 4'd1, 4'd0, "TC-CONV1X1-001 1x1 s1 p0");

        // TC-STRIDE-001: 3x3 stride 2 pad 1 over 6x6x2 -> 3x3 output
        run_window_test(16'd6, 16'd6, 16'd2, 4'd3, 4'd2, 4'd1, "TC-STRIDE-001 3x3 s2 p1");

        // Negative test: illegal kernel = 2 raises err_shape and does not start
        in_h = 16'd4; in_w = 16'd4; in_c = 16'd2; kernel = 4'd2; stride = 4'd1; pad = 4'd0;
        @(negedge clk); start = 1'b1;
        @(posedge clk); #1;
        if (err_shape !== 1'b1 || busy !== 1'b0) begin
            $display("  FAIL [NEG] Illegal kernel=2 did not raise err_shape!");
            errors++;
        end else begin
            $display("  PASS [NEG] Illegal kernel=2 rejected with err_shape=1, busy=0.");
        end
        @(negedge clk); start = 1'b0;

        if (errors == 0) begin
            $display("ALL CONV2D WINDOW GENERATOR TESTS PASSED! (0 ERRORS)");
        end else begin
            $display("CONV2D WINDOW GENERATOR FAILED WITH %0d ERROR(S)", errors);
        end
        $finish;
    end

endmodule
