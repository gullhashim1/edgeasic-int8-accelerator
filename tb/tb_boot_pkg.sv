// tb/tb_boot_pkg.sv
// TC-BOOT-001: Package integrity smoke test verifying every required localparam
// and numeric typedef width from EdgeASIC v5.0 RTL Spec Section 3.1 / 3.2.
`timescale 1ns/1ps

import config_pkg::*;
import types_pkg::*;

module tb_boot_pkg;
    int errors = 0;

    task automatic check_eq(input int got, input int exp, input string name);
        if (got !== exp) begin
            $display("  FAIL [TC-BOOT-001] %s: expected %0d, got %0d", name, exp, got);
            errors++;
        end else begin
            $display("  PASS [TC-BOOT-001] %s = %0d", name, got);
        end
    endtask

    initial begin
        $display("=================================================");
        $display("STARTING PACKAGE INTEGRITY CHECK (TC-BOOT-001)");
        $display("=================================================");

        check_eq(N,           8,   "config_pkg::N");
        check_eq(ARRAY_N,     8,   "config_pkg::ARRAY_N");
        check_eq(PE_COUNT,    64,  "config_pkg::PE_COUNT");
        check_eq(DATA_W,      8,   "config_pkg::DATA_W");
        check_eq(ACT_W,       8,   "config_pkg::ACT_W");
        check_eq(WGT_W,       8,   "config_pkg::WGT_W");
        check_eq(OUT_W,       8,   "config_pkg::OUT_W");
        check_eq(ACC_W,       32,  "config_pkg::ACC_W");
        check_eq(ACC_BUFF,    33,  "config_pkg::ACC_BUFF");
        check_eq(BIAS_W,      32,  "config_pkg::BIAS_W");
        check_eq(SCALE_W,     24,  "config_pkg::SCALE_W");
        check_eq(SHIFT_W,     8,   "config_pkg::SHIFT_W");
        check_eq(AXI_DATA_W,  512, "config_pkg::AXI_DATA_W");
        check_eq(AXI_ADDR_W,  64,  "config_pkg::AXI_ADDR_W");
        check_eq(ACC_ADDR_W,  8,   "config_pkg::ACC_ADDR_W");
        check_eq(CHAN_W,      8,   "config_pkg::CHAN_W");
        check_eq(TENSOR_ID_W, 4,   "config_pkg::TENSOR_ID_W");
        check_eq(LUT_DEPTH,   256, "config_pkg::LUT_DEPTH");

        check_eq($bits(int8_s),  8,  "types_pkg::int8_s");
        check_eq($bits(int16_s), 16, "types_pkg::int16_s");
        check_eq($bits(int32_s), 32, "types_pkg::int32_s");
        check_eq($bits(int33_s), 33, "types_pkg::int33_s");
        check_eq($bits(int57_s), 57, "types_pkg::int57_s");

        if (errors == 0) begin
            $display("ALL PACKAGE INTEGRITY TESTS PASSED! (0 ERRORS)");
        end else begin
            $display("PACKAGE INTEGRITY TESTS FAILED WITH %0d ERROR(S)", errors);
        end
        $finish;
    end
endmodule
