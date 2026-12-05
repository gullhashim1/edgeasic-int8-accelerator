// tb/tb_operator_dispatcher.sv
`timescale 1ns/1ps

import config_pkg::*;
import types_pkg::*;

module tb_operator_dispatcher;

    logic        clk;
    logic        rst_n;

    logic        start_dispatch;
    descriptor_t desc;

    logic        conv_gemm_en;
    logic        conv2d_en;
    logic        maxpool_sppf_en;
    logic        lut_silu_en;
    logic        raw_export_en;
    logic        addressing_only_op;
    logic        error_unsupported_op;

    int errors = 0;

    always #2.5 clk = ~clk;

    operator_dispatcher dut (
        .clk                 (clk),
        .rst_n               (rst_n),
        .start_dispatch      (start_dispatch),
        .desc                (desc),
        .conv_gemm_en        (conv_gemm_en),
        .conv2d_en           (conv2d_en),
        .maxpool_sppf_en     (maxpool_sppf_en),
        .lut_silu_en         (lut_silu_en),
        .raw_export_en       (raw_export_en),
        .addressing_only_op  (addressing_only_op),
        .error_unsupported_op(error_unsupported_op)
    );

    task automatic check_dispatch(
        input op_type_e op,
        input logic     exp_gemm,
        input logic     exp_conv2d,
        input logic     exp_pool,
        input logic     exp_silu,
        input logic     exp_raw,
        input logic     exp_addr,
        input logic     exp_err,
        input string    label
    );
        logic [6:0] got, exp;
        begin
            desc.op_type   = op;
            start_dispatch = 1'b1;
            #1;
            got = {conv_gemm_en, conv2d_en, maxpool_sppf_en, lut_silu_en,
                   raw_export_en, addressing_only_op, error_unsupported_op};
            exp = {exp_gemm, exp_conv2d, exp_pool, exp_silu,
                   exp_raw, exp_addr, exp_err};
            if (got !== exp) begin
                $display("  FAIL [%s]: expected flags %07b, got %07b", label, exp, got);
                errors++;
            end else begin
                $display("  PASS [%s]: flags %07b", label, got);
            end

            start_dispatch = 1'b0;
            #1;
            got = {conv_gemm_en, conv2d_en, maxpool_sppf_en, lut_silu_en,
                   raw_export_en, addressing_only_op, error_unsupported_op};
            if (got !== 7'b0) begin
                $display("  FAIL [%s]: outputs did not gate off when start_dispatch=0 (got %07b)", label, got);
                errors++;
            end
        end
    endtask

    initial begin
        clk            = 0;
        rst_n          = 0;
        start_dispatch = 0;
        desc           = '0;

        #10 rst_n = 1;
        #10;

        $display("=================================================");
        $display("STARTING OPERATOR DISPATCHER TESTS (TC-ERR-001)");
        $display("=================================================");

        check_dispatch(OP_CONV_GEMM,    1,0,0,0,0,0,0, "OP_CONV_GEMM");
        check_dispatch(OP_CONV2D,       0,1,0,0,0,0,0, "OP_CONV2D");
        check_dispatch(OP_MAXPOOL,      0,0,1,0,0,0,0, "OP_MAXPOOL");
        check_dispatch(OP_SPPF,         0,0,1,0,0,0,0, "OP_SPPF");
        check_dispatch(OP_LUT_SILU,     0,0,0,1,0,0,0, "OP_LUT_SILU");
        check_dispatch(OP_RAW_EXPORT,   0,0,0,0,1,0,0, "OP_RAW_EXPORT");
        check_dispatch(OP_SPLIT,        0,0,0,0,0,1,0, "OP_SPLIT");
        check_dispatch(OP_CONCAT,       0,0,0,0,0,1,0, "OP_CONCAT");
        check_dispatch(OP_UPSAMPLE,     0,0,0,0,0,1,0, "OP_UPSAMPLE");
        check_dispatch(op_type_e'(4'hF),0,0,0,0,0,0,1, "ILLEGAL_0xF");

        $display("\n=================================================");
        if (errors == 0) begin
            $display("ALL OPERATOR DISPATCHER TESTS PASSED! (0 ERRORS)");
        end else begin
            $display("OPERATOR DISPATCHER TESTS FAILED WITH %0d ERROR(S)", errors);
        end
        $display("=================================================");
        $finish;
    end

endmodule
