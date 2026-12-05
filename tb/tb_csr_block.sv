// tb/tb_csr_block.sv
`timescale 1ns/1ps

import config_pkg::*;
import types_pkg::*;

module tb_csr_block;

    logic        clk;
    logic        rst_n;

    logic        cs;
    logic        we;
    logic [7:0]  addr;
    logic [31:0] wdata;
    logic [31:0] rdata;

    logic        ctrl_start;
    logic        ctrl_soft_reset;
    logic        ctrl_perf_clear;
    logic        ctrl_irq_enable;

    logic        engine_busy;
    logic        engine_done;

    logic        err_unsupported_op;
    logic        err_axi_boundary;
    logic        err_shape;
    logic        err_bsc;

    logic [31:0] perf_total_cycles;
    logic [31:0] perf_compute_cycles;
    logic [31:0] perf_dma_wait_cycles;
    logic [31:0] perf_stall_cycles;
    logic [31:0] perf_writeback_cycles;
    logic [31:0] perf_mac_active_cycles;

    int errors = 0;
    logic [31:0] rd_val;

    always #2.5 clk = ~clk;

    csr_block dut (
        .clk                   (clk),
        .rst_n                 (rst_n),
        .cs                    (cs),
        .we                    (we),
        .addr                  (addr),
        .wdata                 (wdata),
        .rdata                 (rdata),
        .ctrl_start            (ctrl_start),
        .ctrl_soft_reset       (ctrl_soft_reset),
        .ctrl_perf_clear       (ctrl_perf_clear),
        .ctrl_irq_enable       (ctrl_irq_enable),
        .engine_busy           (engine_busy),
        .engine_done           (engine_done),
        .err_unsupported_op    (err_unsupported_op),
        .err_axi_boundary      (err_axi_boundary),
        .err_shape             (err_shape),
        .err_bsc               (err_bsc),
        .perf_total_cycles     (perf_total_cycles),
        .perf_compute_cycles   (perf_compute_cycles),
        .perf_dma_wait_cycles  (perf_dma_wait_cycles),
        .perf_stall_cycles     (perf_stall_cycles),
        .perf_writeback_cycles (perf_writeback_cycles),
        .perf_mac_active_cycles(perf_mac_active_cycles)
    );

    // Host write task
    task automatic host_wr(input logic [7:0] wr_addr, input logic [31:0] data);
        @(negedge clk);
        addr  = wr_addr;
        wdata = data;
        cs    = 1'b1;
        we    = 1'b1;
        @(posedge clk);
        #1;
        @(negedge clk);
        cs    = 1'b0;
        we    = 1'b0;
    endtask

    // Host read task
    task automatic host_rd(input logic [7:0] rd_addr, output logic [31:0] data);
        @(negedge clk);
        addr = rd_addr;
        cs   = 1'b1;
        we   = 1'b0;
        #1; // Combinational read
        data = rdata;
        @(posedge clk);
        @(negedge clk);
        cs   = 1'b0;
    endtask

    initial begin
        clk                    = 0;
        rst_n                  = 0;
        cs                     = 0;
        we                     = 0;
        addr                   = '0;
        wdata                  = '0;
        engine_busy            = 0;
        engine_done            = 0;
        err_unsupported_op     = 0;
        err_axi_boundary       = 0;
        err_shape              = 0;
        err_bsc                = 0;
        perf_total_cycles      = 32'h1111_0001;
        perf_compute_cycles    = 32'h2222_0002;
        perf_dma_wait_cycles   = 32'h3333_0003;
        perf_stall_cycles      = 32'h4444_0004;
        perf_writeback_cycles  = 32'h5555_0005;
        perf_mac_active_cycles = 32'h6666_0006;

        #10 rst_n = 1;
        #10;

        $display("=================================================");
        $display("STARTING CSR BLOCK VERIFICATION (TC-CSR-001/002)");
        $display("=================================================");

        // TEST 1: TC-CSR-001 Reset Defaults
        $display("\n[TEST 1] TC-CSR-001: Checking Reset Default Values");
        if (ctrl_start !== 1'b0 || ctrl_soft_reset !== 1'b0 ||
            ctrl_perf_clear !== 1'b0 || ctrl_irq_enable !== 1'b0) begin
            $display("  FAIL: Internal control lines not zeroed on reset!");
            errors++;
        end else begin
            $display("  PASS: Internal control lines reset correctly.");
        end

        host_rd(8'h04, rd_val);
        if (rd_val !== 32'h0) begin
            $display("  FAIL: Status register not zero at reset! Got 0x%08X", rd_val);
            errors++;
        end else begin
            $display("  PASS: Status register defaults to 0x00000000.");
        end

        // TEST 2: Control Register Write & Auto-Clearing Pulses
        $display("\n[TEST 2] Writing Control Register (Pulses & IRQ Enable)");
        @(negedge clk);
        addr  = 8'h00;
        wdata = 32'h0000_000F; // start, soft_reset, perf_clear, irq_enable
        cs    = 1'b1;
        we    = 1'b1;
        @(posedge clk);
        #1;
        if (ctrl_start !== 1'b1 || ctrl_soft_reset !== 1'b1 ||
            ctrl_perf_clear !== 1'b1 || ctrl_irq_enable !== 1'b1) begin
            $display("  FAIL: Control bits failed to assert! start=%0b soft=%0b pclr=%0b irq=%0b",
                     ctrl_start, ctrl_soft_reset, ctrl_perf_clear, ctrl_irq_enable);
            errors++;
        end else begin
            $display("  PASS: Control pulses and IRQ enable asserted on write.");
        end

        @(negedge clk);
        cs = 1'b0;
        we = 1'b0;
        @(posedge clk);
        #1;
        if (ctrl_start !== 1'b0 || ctrl_soft_reset !== 1'b0 || ctrl_perf_clear !== 1'b0) begin
            $display("  FAIL: Control pulses did not auto-clear after 1 cycle!");
            errors++;
        end else begin
            $display("  PASS: Control pulses correctly auto-cleared in next cycle.");
        end

        if (ctrl_irq_enable !== 1'b1) begin
            $display("  FAIL: ctrl_irq_enable should remain latched!");
            errors++;
        end else begin
            $display("  PASS: ctrl_irq_enable remains latched.");
        end

        // TEST 3: Dynamic Status Register Reading (engine_busy / engine_done)
        $display("\n[TEST 3] Dynamic Status Mirroring (engine_busy & engine_done)");
        engine_busy = 1'b1;
        engine_done = 1'b1;
        host_rd(8'h04, rd_val);
        if (rd_val[0] !== 1'b1 || rd_val[1] !== 1'b1) begin
            $display("  FAIL: Status bits 0/1 not reflected! Got 0x%08X", rd_val);
            errors++;
        end else begin
            $display("  PASS: Status bits 0/1 reflect engine_busy and engine_done.");
        end
        engine_busy = 1'b0;
        engine_done = 1'b0;

        // TEST 4: TC-CSR-002 Sticky Error Capture & W1C Clearing
        $display("\n[TEST 4] TC-CSR-002: Sticky Errors and W1C Clearing");
        @(negedge clk);
        err_unsupported_op = 1'b1;
        err_axi_boundary   = 1'b1;
        err_shape          = 1'b1;
        err_bsc            = 1'b1;
        @(posedge clk);
        #1;
        @(negedge clk);
        err_unsupported_op = 1'b0;
        err_axi_boundary   = 1'b0;
        err_shape          = 1'b0;
        err_bsc            = 1'b0;

        host_rd(8'h04, rd_val);
        if (rd_val[2] !== 1'b1 || rd_val[4] !== 1'b1 ||
            rd_val[6] !== 1'b1 || rd_val[8] !== 1'b1) begin
            $display("  FAIL: Sticky errors not latched in status! Got 0x%08X", rd_val);
            errors++;
        end else begin
            $display("  PASS: All sticky errors latched (bits 2, 4, 6, 8).");
        end

        // Clear only AXI error with W1C
        host_wr(8'h04, 32'h0000_0010);
        host_rd(8'h04, rd_val);
        if (rd_val[4] !== 1'b0 || rd_val[2] !== 1'b1 ||
            rd_val[6] !== 1'b1 || rd_val[8] !== 1'b1) begin
            $display("  FAIL: Only AXI error (bit 4) should be cleared! Got 0x%08X", rd_val);
            errors++;
        end else begin
            $display("  PASS: AXI error cleared while other sticky errors remained.");
        end

        // TEST 5: Simultaneous New Error Must Take Priority Over Software W1C Clear
        $display("\n[TEST 5] Simultaneous New Error vs W1C Clear Priority");
        @(negedge clk);
        addr      = 8'h04;
        wdata     = 32'h0000_0040; // Software tries to clear shape error (bit 6)
        cs        = 1'b1;
        we        = 1'b1;
        err_shape = 1'b1;          // New shape error arrives on the same clock
        @(posedge clk);
        #1;
        @(negedge clk);
        cs        = 1'b0;
        we        = 1'b0;
        err_shape = 1'b0;

        host_rd(8'h04, rd_val);
        if (rd_val[6] !== 1'b1) begin
            $display("  FAIL: Software W1C cleared a newly arrived err_shape! Got 0x%08X", rd_val);
            errors++;
        end else begin
            $display("  PASS: New err_shape took priority over simultaneous W1C clear.");
        end

        // Clear remaining sticky errors
        host_wr(8'h04, 32'h0000_0144);
        host_rd(8'h04, rd_val);
        if (rd_val !== 32'h0) begin
            $display("  FAIL: Remaining sticky errors not cleared! Got 0x%08X", rd_val);
            errors++;
        end else begin
            $display("  PASS: All sticky errors cleanly cleared via W1C.");
        end

        // TEST 6: Performance Counter Readback & Unmapped Read
        $display("\n[TEST 6] Performance Counters & Unmapped Address Read");
        host_rd(8'h60, rd_val);
        if (rd_val !== 32'h1111_0001) begin
            $display("  FAIL: REG_PERF_TOTAL mismatch! Got 0x%08X", rd_val);
            errors++;
        end
        host_rd(8'h74, rd_val);
        if (rd_val !== 32'h6666_0006) begin
            $display("  FAIL: REG_PERF_MAC_ACT mismatch! Got 0x%08X", rd_val);
            errors++;
        end
        host_rd(8'h7C, rd_val);
        if (rd_val !== 32'h0000_0000) begin
            $display("  FAIL: Expected 0x00000000 for unmapped read, got 0x%08X", rd_val);
            errors++;
        end else begin
            $display("  PASS: Performance counters and unmapped read verified.");
        end

        $display("\n=================================================");
        if (errors == 0) begin
            $display("ALL CSR BLOCK TESTS PASSED! (0 ERRORS)");
        end else begin
            $display("CSR BLOCK TESTS FAILED WITH %0d ERROR(S)", errors);
        end
        $display("=================================================");
        $finish;
    end

endmodule
