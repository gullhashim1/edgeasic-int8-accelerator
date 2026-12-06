// tb/tb_e2e_datapath.sv
// Comprehensive End-to-End Datapath & Integration Testbench (Weeks 1-16 Person A)
// Covers:
//   - TC-E2E-001       : 3x3 s1 p1 Conv2D (multi-K, LUT-SiLU) bit-exact vs Python
//   - TC-CONV1X1-002/3 : 1x1 partial-tile (M=5, K=11, N=6) with lane masking (TC-MASK-001, TC-E2E-002)
//   - TC-E2E-003/004   : Signed adversarial negative tensors & INT8 boundary saturation
//   - TC-CHAIN-001/002 : 5-layer CBS stack with per-layer parameter & LUT bank switch (TC-PARAM-001)
//   - TC-CHAIN-003     : Sustained pipeline backpressure & CSR performance counter checks (TC-PERF-001, A-PERF-001)
//   - TC-C2F-001       : C2f bottleneck Conv + LUT-SiLU + dual-scale residual add + dst_tensor_id
//   - TC-HEAD-001..003 : 3-scale detect head convs (P3/P4/P5) + 64B-aligned raw export layout
`timescale 1ns/1ps

import config_pkg::*;
import types_pkg::*;

module tb_e2e_datapath;

    logic clk, rst_n;

    // CSR interface
    logic        csr_cs, csr_we;
    logic [7:0]  csr_addr;
    logic [31:0] csr_wdata, csr_rdata;

    // Descriptor staging
    logic                   desc_commit_pulse;
    op_type_e               csr_op_type;
    act_mode_e              csr_act_mode;
    logic [AXI_ADDR_W-1:0]  csr_a_base, csr_w_base, csr_o_base;
    logic [15:0]            csr_m, csr_n, csr_k;
    logic                   csr_partial_tile_en;
    logic                   csr_residual_en;
    logic [SCALE_W-1:0]     csr_res_scale0, csr_res_scale1;
    logic [SHIFT_W-1:0]     csr_res_shift;
    logic [TENSOR_ID_W-1:0] csr_dst_tensor_id;

    // Backpressure & LUT
    logic                   compute_enable, dma_waiting;
    logic                   lut_wr_en, lut_wr_bank, lut_load_done, lut_invalidate, lut_active_bank;
    logic [OUT_W-1:0]       lut_wr_addr;
    logic signed [OUT_W-1:0] lut_wr_data;

    // Compute memory interfaces
    logic [15:0]                       act_req_m, act_req_k_base;
    logic [ARRAY_N-1:0]                act_req_k_mask;
    logic                              act_req_valid;
    logic signed [ARRAY_N*ACT_W-1:0]   act_row_bus;

    logic                              wgt_rd_en;
    logic [15:0]                       wgt_rd_k_base, wgt_rd_n_base;
    logic [$clog2(ARRAY_N)-1:0]        wgt_rd_row;
    logic signed [ARRAY_N*WGT_W-1:0]   wgt_rd_data;

    logic [15:0]                       bias_chan_base, quant_chan_base;
    logic signed [ARRAY_N*BIAS_W-1:0]  bias_in_bus;
    logic [ARRAY_N*SCALE_W-1:0]        scale_in_bus;
    logic [ARRAY_N*SHIFT_W-1:0]        shift_in_bus;

    logic [15:0]                       res_req_m;
    logic [15:0]                       res_req_n_base;
    logic signed [ARRAY_N*OUT_W-1:0]   res_in_bus;

    logic                              out_valid;
    logic [15:0]                       out_m_idx;
    logic [15:0]                       out_n_base;
    logic [ACC_ADDR_W-1:0]             out_acc_addr;
    logic [ARRAY_N-1:0]                out_lane_valid;
    logic [TENSOR_ID_W-1:0]            out_dst_tensor_id;
    logic signed [ARRAY_N*OUT_W-1:0]   out_data_bus;

    logic commit_accept, engine_busy, engine_done, irq_out;

    // Detect-head raw export unit signals
    logic                  exp_start, exp_busy, exp_done, exp_err_shape;
    logic [1:0]            exp_scale_id, exp_out_scale_id;
    logic [15:0]           exp_h, exp_w, exp_c;
    logic [AXI_ADDR_W-1:0] exp_src_base, exp_dst_base;
    logic [31:0]           exp_bytes_exported;
    logic                  exp_src_rd_en, exp_wr_en;
    logic [AXI_ADDR_W-1:0] exp_src_rd_addr, exp_wr_addr;
    logic signed [OUT_W-1:0] exp_src_rd_data, exp_wr_data;

    // Active dimensions for memory responder
    int cur_M, cur_N, cur_K;
    logic [TENSOR_ID_W-1:0] exp_tid;
    int errors = 0;
    int drain_beats = 0;

    // On-chip testbench tensor buffers (sized to cover N=257 wide-channel regression)
    logic signed [ACT_W-1:0]  act_buf   [0:2047];
    logic signed [WGT_W-1:0]  wgt_buf   [0:4095];
    logic signed [OUT_W-1:0]  res_buf   [0:2047];
    logic signed [OUT_W-1:0]  out_buf   [0:2047];
    logic signed [OUT_W-1:0]  exp_buf   [0:2047];
    logic signed [BIAS_W-1:0] bias_buf  [0:511];
    logic [SCALE_W-1:0]       scale_buf [0:511];
    logic [SHIFT_W-1:0]       shift_buf [0:511];
    logic signed [OUT_W-1:0]  lut0_mem  [0:LUT_DEPTH-1];
    logic signed [OUT_W-1:0]  lut1_mem  [0:LUT_DEPTH-1];

    logic signed [OUT_W-1:0]  raw_out_buf [0:511];
    logic signed [OUT_W-1:0]  raw_exp_buf [0:511];

    always #2.5 clk = ~clk;

    edgeasic_top u_top (
        .clk               (clk),
        .rst_n             (rst_n),
        .csr_cs            (csr_cs),
        .csr_we            (csr_we),
        .csr_addr          (csr_addr),
        .csr_wdata         (csr_wdata),
        .csr_rdata         (csr_rdata),
        .desc_commit_pulse (desc_commit_pulse),
        .csr_op_type       (csr_op_type),
        .csr_act_mode      (csr_act_mode),
        .csr_a_base        (csr_a_base),
        .csr_w_base        (csr_w_base),
        .csr_o_base        (csr_o_base),
        .csr_m             (csr_m),
        .csr_n             (csr_n),
        .csr_k             (csr_k),
        .csr_partial_tile_en(csr_partial_tile_en),
        .csr_residual_en   (csr_residual_en),
        .csr_res_scale0    (csr_res_scale0),
        .csr_res_scale1    (csr_res_scale1),
        .csr_res_shift     (csr_res_shift),
        .csr_dst_tensor_id (csr_dst_tensor_id),
        .compute_enable    (compute_enable),
        .dma_waiting       (dma_waiting),
        .lut_wr_en         (lut_wr_en),
        .lut_wr_bank       (lut_wr_bank),
        .lut_wr_addr       (lut_wr_addr),
        .lut_wr_data       (lut_wr_data),
        .lut_load_done     (lut_load_done),
        .lut_invalidate    (lut_invalidate),
        .lut_active_bank   (lut_active_bank),
        .act_req_m         (act_req_m),
        .act_req_k_base    (act_req_k_base),
        .act_req_k_mask    (act_req_k_mask),
        .act_req_valid     (act_req_valid),
        .act_row_bus       (act_row_bus),
        .wgt_rd_en         (wgt_rd_en),
        .wgt_rd_k_base     (wgt_rd_k_base),
        .wgt_rd_n_base     (wgt_rd_n_base),
        .wgt_rd_row        (wgt_rd_row),
        .wgt_rd_data       (wgt_rd_data),
        .bias_chan_base    (bias_chan_base),
        .bias_in_bus       (bias_in_bus),
        .quant_chan_base   (quant_chan_base),
        .scale_in_bus      (scale_in_bus),
        .shift_in_bus      (shift_in_bus),
        .res_req_m         (res_req_m),
        .res_req_n_base    (res_req_n_base),
        .res_in_bus        (res_in_bus),
        .out_valid         (out_valid),
        .out_m_idx         (out_m_idx),
        .out_n_base        (out_n_base),
        .out_acc_addr      (out_acc_addr),
        .out_lane_valid    (out_lane_valid),
        .out_dst_tensor_id (out_dst_tensor_id),
        .out_data_bus      (out_data_bus),
        .commit_accept     (commit_accept),
        .engine_busy       (engine_busy),
        .engine_done       (engine_done),
        .irq_out           (irq_out)
    );

    detect_head_export #(.ROW_ALIGN(64)) u_export (
        .clk           (clk),
        .rst_n         (rst_n),
        .start         (exp_start),
        .scale_id      (exp_scale_id),
        .det_h         (exp_h),
        .det_w         (exp_w),
        .det_c         (exp_c),
        .src_base      (exp_src_base),
        .dst_base      (exp_dst_base),
        .busy          (exp_busy),
        .done          (exp_done),
        .err_shape     (exp_err_shape),
        .bytes_exported(exp_bytes_exported),
        .src_rd_en     (exp_src_rd_en),
        .src_rd_addr   (exp_src_rd_addr),
        .src_rd_data   (exp_src_rd_data),
        .exp_wr_en     (exp_wr_en),
        .exp_scale_id  (exp_out_scale_id),
        .exp_wr_addr   (exp_wr_addr),
        .exp_wr_data   (exp_wr_data)
    );

    // Combinational operand responders for activation, bias/quant, and residual
    always_comb begin
        act_row_bus  = '0;
        bias_in_bus  = '0;
        scale_in_bus = '0;
        shift_in_bus = '0;
        res_in_bus   = '0;

        for (int r = 0; r < ARRAY_N; r++) begin
            if ((act_req_m < cur_M) && ((act_req_k_base + r) < cur_K)) begin
                act_row_bus[r*ACT_W +: ACT_W] = act_buf[act_req_m * cur_K + act_req_k_base + r];
            end
        end

        for (int c = 0; c < ARRAY_N; c++) begin
            if ((bias_chan_base + c) < cur_N) begin
                bias_in_bus[c*BIAS_W +: BIAS_W] = bias_buf[bias_chan_base + c];
            end
            if ((quant_chan_base + c) < cur_N) begin
                scale_in_bus[c*SCALE_W +: SCALE_W] = scale_buf[quant_chan_base + c];
                shift_in_bus[c*SHIFT_W +: SHIFT_W] = shift_buf[quant_chan_base + c];
            end
            if ((res_req_m < cur_M) && ((res_req_n_base + c) < cur_N)) begin
                res_in_bus[c*OUT_W +: OUT_W] = res_buf[res_req_m * cur_N + res_req_n_base + c];
            end
        end
    end

    // Synchronous 1-cycle weight SRAM & export SRAM responders + drain capture
    always_ff @(posedge clk) begin
        if (wgt_rd_en) begin
            for (int c = 0; c < ARRAY_N; c++) begin
                if (((wgt_rd_k_base + wgt_rd_row) < cur_K) && ((wgt_rd_n_base + c) < cur_N)) begin
                    wgt_rd_data[c*WGT_W +: WGT_W] <= wgt_buf[(wgt_rd_k_base + wgt_rd_row) * cur_N + (wgt_rd_n_base + c)];
                end else begin
                    wgt_rd_data[c*WGT_W +: WGT_W] <= 8'sd0;
                end
            end
        end

        if (exp_src_rd_en) begin
            exp_src_rd_data <= out_buf[exp_src_rd_addr[9:0]];
        end
        if (exp_wr_en) begin
            raw_out_buf[exp_wr_addr[8:0]] <= exp_wr_data;
        end

        if (rst_n && out_valid) begin
            drain_beats <= drain_beats + 1;
            if (out_dst_tensor_id !== exp_tid) begin
                $display("  FAIL [TID]: expected dst_tensor_id=%0d, got %0d", exp_tid, out_dst_tensor_id);
                errors++;
            end
            for (int c = 0; c < ARRAY_N; c++) begin
                if (out_lane_valid[c] && ((out_n_base + c) < cur_N) && (out_m_idx < cur_M)) begin
                    out_buf[out_m_idx * cur_N + out_n_base + c] <= out_data_bus[c*OUT_W +: OUT_W];
                end
            end
        end
    end

    // CSR helper tasks
    task automatic csr_write(input logic [7:0] a, input logic [31:0] d);
        begin
            @(negedge clk);
            csr_addr = a; csr_wdata = d; csr_cs = 1'b1; csr_we = 1'b1;
            @(posedge clk);
            @(negedge clk);
            csr_cs = 1'b0; csr_we = 1'b0;
        end
    endtask

    task automatic csr_read(input logic [7:0] a, output logic [31:0] d);
        begin
            @(negedge clk);
            csr_addr = a; csr_cs = 1'b1; csr_we = 1'b0;
            #1;
            d = csr_rdata;
            @(posedge clk);
            @(negedge clk);
            csr_cs = 1'b0;
        end
    endtask

    task automatic load_lut_bank(input logic bank);
        begin
            for (int i = 0; i < LUT_DEPTH; i++) begin
                @(negedge clk);
                lut_wr_en   = 1'b1;
                lut_wr_bank = bank;
                lut_wr_addr = i[7:0];
                lut_wr_data = bank ? lut1_mem[i] : lut0_mem[i];
                @(posedge clk);
            end
            @(negedge clk);
            lut_wr_en     = 1'b0;
            lut_wr_bank   = bank;
            lut_load_done = 1'b1;
            @(posedge clk);
            @(negedge clk);
            lut_load_done = 1'b0;
        end
    endtask

    task automatic run_layer(
        input int               m,
        input int               n,
        input int               k,
        input op_type_e         op,
        input act_mode_e        act,
        input logic             part_en,
        input logic             res_en,
        input logic [SCALE_W-1:0] rs0,
        input logic [SCALE_W-1:0] rs1,
        input logic [SHIFT_W-1:0] rsh,
        input logic             lut_bank,
        input logic [TENSOR_ID_W-1:0] tid,
        input logic             inject_stall
    );
        int cyc;
        begin
            cur_M = m; cur_N = n; cur_K = k; exp_tid = tid;
            drain_beats = 0;
            for (int i = 0; i < m * n; i++) out_buf[i] = 8'sd0;

            csr_op_type         = op;
            csr_act_mode        = act;
            csr_m               = m[15:0];
            csr_n               = n[15:0];
            csr_k               = k[15:0];
            csr_partial_tile_en = part_en;
            csr_residual_en     = res_en;
            csr_res_scale0      = rs0;
            csr_res_scale1      = rs1;
            csr_res_shift       = rsh;
            csr_dst_tensor_id   = tid;
            lut_active_bank     = lut_bank;

            // Commit descriptor via descriptor_manager
            @(negedge clk); desc_commit_pulse = 1'b1;
            @(posedge clk);
            @(negedge clk); desc_commit_pulse = 1'b0;

            // Clear perf counters, enable IRQ, and pulse START via CSR CONTROL
            csr_write(8'h00, 32'h0000_0004); // PERF_CLEAR
            csr_write(8'h00, 32'h0000_0009); // START | IRQ_ENABLE

            cyc = 0;
            while (!engine_done) begin
                @(negedge clk);
                if (inject_stall) begin
                    compute_enable = ((cyc % 3) != 0);
                end else begin
                    compute_enable = 1'b1;
                end
                @(posedge clk);
                cyc++;
            end
            @(negedge clk);
            compute_enable = 1'b1;
            @(posedge clk);
        end
    endtask

    task automatic verify_output(input int count, input string label);
        int local_err;
        begin
            local_err = 0;
            for (int i = 0; i < count; i++) begin
                if (out_buf[i] !== exp_buf[i]) begin
                    if (local_err < 5) begin
                        $display("  FAIL [%s] elem %0d expected %0d, got %0d",
                                 label, i, exp_buf[i], out_buf[i]);
                    end
                    local_err++;
                    errors++;
                end
            end
            if (local_err == 0) begin
                $display("  PASS [%s]: %0d INT8 outputs matched Python golden model bit-for-bit!", label, count);
            end
        end
    endtask

    initial begin
        logic [31:0] c_tot, c_cmp, c_stl, c_wb, c_mac;

        $readmemh("tb/vectors/wk1_16/silu_lut0.hex", lut0_mem);
        $readmemh("tb/vectors/wk1_16/silu_lut1.hex", lut1_mem);

        clk = 0; rst_n = 0;
        csr_cs = 0; csr_we = 0; csr_addr = 0; csr_wdata = 0;
        desc_commit_pulse = 0;
        csr_op_type = OP_CONV_GEMM; csr_act_mode = ACT_NONE;
        csr_a_base = 0; csr_w_base = 0; csr_o_base = 0;
        csr_m = 0; csr_n = 0; csr_k = 0;
        csr_partial_tile_en = 0; csr_residual_en = 0;
        csr_res_scale0 = 0; csr_res_scale1 = 0; csr_res_shift = 0;
        csr_dst_tensor_id = 0;
        compute_enable = 1; dma_waiting = 0;
        lut_wr_en = 0; lut_wr_bank = 0; lut_wr_addr = 0; lut_wr_data = 0;
        lut_load_done = 0; lut_invalidate = 0; lut_active_bank = 0;
        wgt_rd_data = '0;
        exp_start = 0; exp_scale_id = 0; exp_h = 0; exp_w = 0; exp_c = 0;
        exp_src_base = 0; exp_dst_base = 0; exp_src_rd_data = 0;
        cur_M = 0; cur_N = 0; cur_K = 0; exp_tid = 0;

        #10 rst_n = 1;
        #10;

        // Preload both SiLU LUT banks
        load_lut_bank(1'b0);
        load_lut_bank(1'b1);

        $display("============================================================");
        $display("STARTING END-TO-END DATAPATH REGRESSION (WEEKS 1-16)");
        $display("============================================================");

        // ----------------------------------------------------------------
        // 1. TC-E2E-001: Conv2D 3x3 s1 p1 (M=16, K=27, N=8, LUT-SiLU)
        // ----------------------------------------------------------------
        $readmemh("tb/vectors/wk1_16/e2e_conv3x3_A.hex",     act_buf,   0, 16*27-1);
        $readmemh("tb/vectors/wk1_16/e2e_conv3x3_W.hex",     wgt_buf,   0, 27*8-1);
        $readmemh("tb/vectors/wk1_16/e2e_conv3x3_bias.hex",  bias_buf,  0, 7);
        $readmemh("tb/vectors/wk1_16/e2e_conv3x3_scale.hex", scale_buf, 0, 7);
        $readmemh("tb/vectors/wk1_16/e2e_conv3x3_shift.hex", shift_buf, 0, 7);
        $readmemh("tb/vectors/wk1_16/e2e_conv3x3_exp.hex",   exp_buf,   0, 16*8-1);
        run_layer(16, 8, 27, OP_CONV2D, ACT_LUT_SILU, 1'b1, 1'b0, 0, 0, 0, 1'b0, 4'd1, 1'b0);
        verify_output(16 * 8, "TC-E2E-001 Conv2D 3x3 s1 p1 + LUT-SiLU");

        // ----------------------------------------------------------------
        // 2. TC-CONV1X1-002/003 & TC-MASK-001 & TC-E2E-002: Partial tile (5x11x6)
        // ----------------------------------------------------------------
        $readmemh("tb/vectors/wk1_16/e2e_partial_A.hex",     act_buf,   0, 5*11-1);
        $readmemh("tb/vectors/wk1_16/e2e_partial_W.hex",     wgt_buf,   0, 11*6-1);
        $readmemh("tb/vectors/wk1_16/e2e_partial_bias.hex",  bias_buf,  0, 5);
        $readmemh("tb/vectors/wk1_16/e2e_partial_scale.hex", scale_buf, 0, 5);
        $readmemh("tb/vectors/wk1_16/e2e_partial_shift.hex", shift_buf, 0, 5);
        $readmemh("tb/vectors/wk1_16/e2e_partial_exp.hex",   exp_buf,   0, 5*6-1);
        run_layer(5, 6, 11, OP_CONV_GEMM, ACT_RELU, 1'b1, 1'b0, 0, 0, 0, 1'b0, 4'd2, 1'b0);
        verify_output(5 * 6, "TC-CONV1X1/MASK/E2E-002 Partial Tile 5x11x6");

        // ----------------------------------------------------------------
        // 3. TC-E2E-003/004: Signed adversarial negative tensors & saturation
        // ----------------------------------------------------------------
        $readmemh("tb/vectors/wk1_16/e2e_adv_A.hex",     act_buf,   0, 8*16-1);
        $readmemh("tb/vectors/wk1_16/e2e_adv_W.hex",     wgt_buf,   0, 16*8-1);
        $readmemh("tb/vectors/wk1_16/e2e_adv_bias.hex",  bias_buf,  0, 7);
        $readmemh("tb/vectors/wk1_16/e2e_adv_scale.hex", scale_buf, 0, 7);
        $readmemh("tb/vectors/wk1_16/e2e_adv_shift.hex", shift_buf, 0, 7);
        $readmemh("tb/vectors/wk1_16/e2e_adv_exp.hex",   exp_buf,   0, 8*8-1);
        run_layer(8, 8, 16, OP_CONV_GEMM, ACT_NONE, 1'b0, 1'b0, 0, 0, 0, 1'b0, 4'd3, 1'b0);
        verify_output(8 * 8, "TC-E2E-003/004 Adversarial Signed & Saturation");

        // ----------------------------------------------------------------
        // 4. TC-CHAIN-001/002 & TC-PARAM-001: 5-Layer CBS Stack (no reset between layers!)
        // ----------------------------------------------------------------
        $readmemh("tb/vectors/wk1_16/cbs_in.hex", act_buf, 0, 16*8-1);

        // Layer 0 (LUT bank 0)
        $readmemh("tb/vectors/wk1_16/cbs_l0_W.hex",     wgt_buf,   0, 63);
        $readmemh("tb/vectors/wk1_16/cbs_l0_bias.hex",  bias_buf,  0, 7);
        $readmemh("tb/vectors/wk1_16/cbs_l0_scale.hex", scale_buf, 0, 7);
        $readmemh("tb/vectors/wk1_16/cbs_l0_shift.hex", shift_buf, 0, 7);
        $readmemh("tb/vectors/wk1_16/cbs_l0_exp.hex",   exp_buf,   0, 127);
        run_layer(16, 8, 8, OP_CONV2D, ACT_LUT_SILU, 1'b0, 1'b0, 0, 0, 0, 1'b0, 4'd4, 1'b0);
        verify_output(16 * 8, "TC-CHAIN-002 CBS Layer 0 (LUT0)");
        for (int i = 0; i < 128; i++) act_buf[i] = out_buf[i];

        // Layer 1 (LUT bank 1 -- mid-chain parameter & LUT switch!)
        $readmemh("tb/vectors/wk1_16/cbs_l1_W.hex",     wgt_buf,   0, 63);
        $readmemh("tb/vectors/wk1_16/cbs_l1_bias.hex",  bias_buf,  0, 7);
        $readmemh("tb/vectors/wk1_16/cbs_l1_scale.hex", scale_buf, 0, 7);
        $readmemh("tb/vectors/wk1_16/cbs_l1_shift.hex", shift_buf, 0, 7);
        $readmemh("tb/vectors/wk1_16/cbs_l1_exp.hex",   exp_buf,   0, 127);
        run_layer(16, 8, 8, OP_CONV2D, ACT_LUT_SILU, 1'b0, 1'b0, 0, 0, 0, 1'b1, 4'd5, 1'b0);
        verify_output(16 * 8, "TC-CHAIN-001/PARAM-001 CBS Layer 1 (LUT1)");
        for (int i = 0; i < 128; i++) act_buf[i] = out_buf[i];

        // Layer 2 (LUT bank 0)
        $readmemh("tb/vectors/wk1_16/cbs_l2_W.hex",     wgt_buf,   0, 63);
        $readmemh("tb/vectors/wk1_16/cbs_l2_bias.hex",  bias_buf,  0, 7);
        $readmemh("tb/vectors/wk1_16/cbs_l2_scale.hex", scale_buf, 0, 7);
        $readmemh("tb/vectors/wk1_16/cbs_l2_shift.hex", shift_buf, 0, 7);
        $readmemh("tb/vectors/wk1_16/cbs_l2_exp.hex",   exp_buf,   0, 127);
        run_layer(16, 8, 8, OP_CONV2D, ACT_LUT_SILU, 1'b0, 1'b0, 0, 0, 0, 1'b0, 4'd6, 1'b0);
        verify_output(16 * 8, "TC-CHAIN-002 CBS Layer 2 (LUT0)");
        for (int i = 0; i < 128; i++) act_buf[i] = out_buf[i];

        // Layer 3 (LUT bank 1)
        $readmemh("tb/vectors/wk1_16/cbs_l3_W.hex",     wgt_buf,   0, 63);
        $readmemh("tb/vectors/wk1_16/cbs_l3_bias.hex",  bias_buf,  0, 7);
        $readmemh("tb/vectors/wk1_16/cbs_l3_scale.hex", scale_buf, 0, 7);
        $readmemh("tb/vectors/wk1_16/cbs_l3_shift.hex", shift_buf, 0, 7);
        $readmemh("tb/vectors/wk1_16/cbs_l3_exp.hex",   exp_buf,   0, 127);
        run_layer(16, 8, 8, OP_CONV2D, ACT_LUT_SILU, 1'b0, 1'b0, 0, 0, 0, 1'b1, 4'd7, 1'b0);
        verify_output(16 * 8, "TC-CHAIN-002 CBS Layer 3 (LUT1)");
        for (int i = 0; i < 128; i++) act_buf[i] = out_buf[i];

        // Layer 4 (LUT bank 0)
        $readmemh("tb/vectors/wk1_16/cbs_l4_W.hex",     wgt_buf,   0, 63);
        $readmemh("tb/vectors/wk1_16/cbs_l4_bias.hex",  bias_buf,  0, 7);
        $readmemh("tb/vectors/wk1_16/cbs_l4_scale.hex", scale_buf, 0, 7);
        $readmemh("tb/vectors/wk1_16/cbs_l4_shift.hex", shift_buf, 0, 7);
        $readmemh("tb/vectors/wk1_16/cbs_l4_exp.hex",   exp_buf,   0, 127);
        run_layer(16, 8, 8, OP_CONV2D, ACT_LUT_SILU, 1'b0, 1'b0, 0, 0, 0, 1'b0, 4'd8, 1'b0);
        verify_output(16 * 8, "TC-CHAIN-002 CBS Layer 4 (LUT0)");

        // ----------------------------------------------------------------
        // 5. TC-CHAIN-003 & TC-PERF-001: Sustained Backpressure + CSR Perf Counters
        // ----------------------------------------------------------------
        $readmemh("tb/vectors/wk1_16/cbs_in.hex",       act_buf,   0, 127);
        $readmemh("tb/vectors/wk1_16/cbs_l0_W.hex",     wgt_buf,   0, 63);
        $readmemh("tb/vectors/wk1_16/cbs_l0_bias.hex",  bias_buf,  0, 7);
        $readmemh("tb/vectors/wk1_16/cbs_l0_scale.hex", scale_buf, 0, 7);
        $readmemh("tb/vectors/wk1_16/cbs_l0_shift.hex", shift_buf, 0, 7);
        $readmemh("tb/vectors/wk1_16/cbs_l0_exp.hex",   exp_buf,   0, 127);
        run_layer(16, 8, 8, OP_CONV2D, ACT_LUT_SILU, 1'b0, 1'b0, 0, 0, 0, 1'b0, 4'd9, 1'b1);
        verify_output(16 * 8, "TC-CHAIN-003 Sustained Backpressure");

        csr_read(8'h60, c_tot);
        csr_read(8'h64, c_cmp);
        csr_read(8'h6C, c_stl);
        csr_read(8'h70, c_wb);
        csr_read(8'h74, c_mac);
        if (c_tot == 0 || c_cmp == 0 || c_stl == 0 || c_mac == 0 || (c_mac > c_cmp) || c_wb !== 32'd16) begin
            $display("  FAIL [TC-PERF-001/A-PERF-001]: tot=%0d cmp=%0d stl=%0d wb=%0d mac=%0d",
                     c_tot, c_cmp, c_stl, c_wb, c_mac);
            errors++;
        end else begin
            $display("  PASS [TC-PERF-001/A-PERF-001]: CSR counters verified (tot=%0d cmp=%0d stl=%0d wb=%0d mac=%0d)",
                     c_tot, c_cmp, c_stl, c_wb, c_mac);
        end

        // ----------------------------------------------------------------
        // 6. TC-C2F-001: C2f Bottleneck Conv + LUT-SiLU + Dual-Scale Residual Add
        // ----------------------------------------------------------------
        $readmemh("tb/vectors/wk1_16/c2f_res_A.hex",     act_buf,   0, 63);
        $readmemh("tb/vectors/wk1_16/c2f_res_W.hex",     wgt_buf,   0, 63);
        $readmemh("tb/vectors/wk1_16/c2f_res_R.hex",     res_buf,   0, 63);
        $readmemh("tb/vectors/wk1_16/c2f_res_bias.hex",  bias_buf,  0, 7);
        $readmemh("tb/vectors/wk1_16/c2f_res_scale.hex", scale_buf, 0, 7);
        $readmemh("tb/vectors/wk1_16/c2f_res_shift.hex", shift_buf, 0, 7);
        $readmemh("tb/vectors/wk1_16/c2f_res_exp.hex",   exp_buf,   0, 63);
        run_layer(8, 8, 8, OP_CONV2D, ACT_LUT_SILU, 1'b0, 1'b1,
                  24'd192, 24'd320, 8'd8, 1'b0, 4'd10, 1'b0);
        verify_output(8 * 8, "TC-C2F-001 Bottleneck Conv + SiLU + Dual-Scale Residual");

        // ----------------------------------------------------------------
        // 7. TC-HEAD-001/002/003: Three-Scale Detect Head + 64B Raw Export
        // ----------------------------------------------------------------
        // Scale P3 (4x4x6 -> 4 rows x 64B = 256B exported)
        $readmemh("tb/vectors/wk1_16/head_p3_A.hex",     act_buf,     0, 16*8-1);
        $readmemh("tb/vectors/wk1_16/head_p3_W.hex",     wgt_buf,     0, 8*6-1);
        $readmemh("tb/vectors/wk1_16/head_p3_bias.hex",  bias_buf,    0, 5);
        $readmemh("tb/vectors/wk1_16/head_p3_scale.hex", scale_buf,   0, 5);
        $readmemh("tb/vectors/wk1_16/head_p3_shift.hex", shift_buf,   0, 5);
        $readmemh("tb/vectors/wk1_16/head_p3_exp.hex",   exp_buf,     0, 16*6-1);
        $readmemh("tb/vectors/wk1_16/head_p3_raw64.hex", raw_exp_buf, 0, 255);
        run_layer(16, 6, 8, OP_CONV2D, ACT_NONE, 1'b1, 1'b0, 0, 0, 0, 1'b0, 4'd11, 1'b0);
        verify_output(16 * 6, "TC-HEAD-001 Detect Head P3 (4x4x6)");

        exp_scale_id = 2'd0; exp_h = 16'd4; exp_w = 16'd4; exp_c = 16'd6;
        exp_src_base = 64'h0; exp_dst_base = 64'h0;
        @(negedge clk); exp_start = 1'b1;
        @(posedge clk);
        @(negedge clk); exp_start = 1'b0;
        @(posedge exp_done);
        @(posedge clk);
        if (exp_bytes_exported !== 32'd256) begin
            $display("  FAIL [TC-HEAD-003 P3]: expected 256 exported bytes, got %0d", exp_bytes_exported);
            errors++;
        end
        for (int i = 0; i < 256; i++) begin
            if (raw_out_buf[i] !== raw_exp_buf[i]) begin
                $display("  FAIL [TC-HEAD-003 P3] byte %0d expected 0x%02X, got 0x%02X",
                         i, raw_exp_buf[i][7:0], raw_out_buf[i][7:0]);
                errors++;
            end
        end
        $display("  PASS [TC-HEAD-003 P3]: 256-byte 64B-row-aligned raw export verified.");

        // Scale P4 (2x2x6 -> 2 rows x 64B = 128B exported)
        $readmemh("tb/vectors/wk1_16/head_p4_A.hex",     act_buf,     0, 4*8-1);
        $readmemh("tb/vectors/wk1_16/head_p4_W.hex",     wgt_buf,     0, 8*6-1);
        $readmemh("tb/vectors/wk1_16/head_p4_bias.hex",  bias_buf,    0, 5);
        $readmemh("tb/vectors/wk1_16/head_p4_scale.hex", scale_buf,   0, 5);
        $readmemh("tb/vectors/wk1_16/head_p4_shift.hex", shift_buf,   0, 5);
        $readmemh("tb/vectors/wk1_16/head_p4_exp.hex",   exp_buf,     0, 4*6-1);
        $readmemh("tb/vectors/wk1_16/head_p4_raw64.hex", raw_exp_buf, 0, 127);
        run_layer(4, 6, 8, OP_CONV2D, ACT_NONE, 1'b1, 1'b0, 0, 0, 0, 1'b0, 4'd12, 1'b0);
        verify_output(4 * 6, "TC-HEAD-002 Detect Head P4 (2x2x6)");

        exp_scale_id = 2'd1; exp_h = 16'd2; exp_w = 16'd2; exp_c = 16'd6;
        @(negedge clk); exp_start = 1'b1;
        @(posedge clk);
        @(negedge clk); exp_start = 1'b0;
        @(posedge exp_done);
        @(posedge clk);
        for (int i = 0; i < 128; i++) begin
            if (raw_out_buf[i] !== raw_exp_buf[i]) begin
                $display("  FAIL [TC-HEAD-003 P4] byte %0d mismatch", i);
                errors++;
            end
        end
        $display("  PASS [TC-HEAD-003 P4]: 128-byte raw export verified.");

        // Scale P5 (1x1x6 -> 1 row x 64B = 64B exported)
        $readmemh("tb/vectors/wk1_16/head_p5_A.hex",     act_buf,     0, 1*8-1);
        $readmemh("tb/vectors/wk1_16/head_p5_W.hex",     wgt_buf,     0, 8*6-1);
        $readmemh("tb/vectors/wk1_16/head_p5_bias.hex",  bias_buf,    0, 5);
        $readmemh("tb/vectors/wk1_16/head_p5_scale.hex", scale_buf,   0, 5);
        $readmemh("tb/vectors/wk1_16/head_p5_shift.hex", shift_buf,   0, 5);
        $readmemh("tb/vectors/wk1_16/head_p5_exp.hex",   exp_buf,     0, 1*6-1);
        $readmemh("tb/vectors/wk1_16/head_p5_raw64.hex", raw_exp_buf, 0, 63);
        run_layer(1, 6, 8, OP_CONV2D, ACT_NONE, 1'b1, 1'b0, 0, 0, 0, 1'b0, 4'd13, 1'b0);
        verify_output(1 * 6, "TC-HEAD-002 Detect Head P5 (1x1x6)");

        exp_scale_id = 2'd2; exp_h = 16'd1; exp_w = 16'd1; exp_c = 16'd6;
        @(negedge clk); exp_start = 1'b1;
        @(posedge clk);
        @(negedge clk); exp_start = 1'b0;
        @(posedge exp_done);
        @(posedge clk);
        for (int i = 0; i < 64; i++) begin
            if (raw_out_buf[i] !== raw_exp_buf[i]) begin
                $display("  FAIL [TC-HEAD-003 P5] byte %0d mismatch", i);
                errors++;
            end
        end
        $display("  PASS [TC-HEAD-003 P5]: 64-byte raw export verified.");

        // ----------------------------------------------------------------
        // 8. TC-N257: Wide Output Channels (N=257 > 256) No 8-Bit Channel Wrap
        //    Verifies channel 256 uses its own bias/scale/output slot without
        //    wrapping onto channel 0.
        // ----------------------------------------------------------------
        begin
            int ch;
            // M=2, K=8, N=257:
            // Row 0 activations = [1, 0, ..., 0], Row 1 = [2, 0, ..., 0]
            // Weight W[0][ch] = 1 for ch < 256, W[0][256] = 3; W[1..7][*] = 0
            // Bias[0] = 10, Bias[256] = 90, Bias[ch] = ch % 50 for 1..255
            // Scale = 1, Shift = 0 (direct identity requant -> INT8)
            for (int i = 0; i < 16; i++) act_buf[i] = 8'sd0;
            act_buf[0] = 8'sd1;
            act_buf[8] = 8'sd2;
            for (int r = 0; r < 8; r++) begin
                for (ch = 0; ch < 257; ch++) begin
                    if (r == 0) begin
                        wgt_buf[r * 257 + ch] = (ch == 256) ? 8'sd3 : 8'sd1;
                    end else begin
                        wgt_buf[r * 257 + ch] = 8'sd0;
                    end
                end
            end
            for (ch = 0; ch < 257; ch++) begin
                if (ch == 0)        bias_buf[ch] = 32'sd10;
                else if (ch == 256) bias_buf[ch] = 32'sd90;
                else                bias_buf[ch] = 32'(ch % 50);
                scale_buf[ch] = 24'd1;
                shift_buf[ch] = 8'd0;
                // Expected: row 0 = 1*W[0][ch] + bias[ch], row 1 = 2*W[0][ch] + bias[ch]
                exp_buf[0 * 257 + ch] = 8'(1 * wgt_buf[ch] + bias_buf[ch]);
                exp_buf[1 * 257 + ch] = 8'(2 * wgt_buf[ch] + bias_buf[ch]);
            end

            run_layer(2, 257, 8, OP_CONV_GEMM, ACT_NONE, 1'b1, 1'b0, 0, 0, 0, 1'b0, 4'd14, 1'b0);
            verify_output(2 * 257, "TC-N257 Wide Output Channels (N=257, ch256 != ch0)");
        end

        $display("============================================================");
        if (errors == 0) begin
            $display("ALL END-TO-END WEEKS 1-16 TESTS PASSED! (0 ERRORS)");
        end else begin
            $display("END-TO-END TESTS FAILED WITH %0d ERROR(S)", errors);
        end
        $display("============================================================");
        $finish;
    end

endmodule
