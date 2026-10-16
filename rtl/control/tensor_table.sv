// rtl/control/tensor_table.sv
`timescale 1ns / 1ps

import config_pkg::*;
import types_pkg::*;

module tensor_table (
    input  logic                   clk,
    input  logic                   rst_n,

    // Host / CSR Write Port
    input  logic                   tt_write_en,
    input  logic [TENSOR_ID_W-1:0] tt_write_id,
    input  wire tensor_entry_t     tt_write_entry,

    // Lookup Port 0 (Source Tensor 0)
    input  logic [TENSOR_ID_W-1:0] src0_id,
    output tensor_entry_t          src0_entry,

    // Lookup Port 1 (Source Tensor 1 / Residual)
    input  logic [TENSOR_ID_W-1:0] src1_id,
    output tensor_entry_t          src1_entry,

    // Consumer Lifetime Decrement Interface
    input  logic                   consume_pulse,
    input  logic [TENSOR_ID_W-1:0] consume_id,

    // Producer Complete (Sets Valid Bit)
    input  logic                   produce_pulse,
    input  logic [TENSOR_ID_W-1:0] produce_id,

    // Status / Error Reporting
    output logic                   err_tensor_invalid
);

    localparam int TABLE_SIZE = 1 << TENSOR_ID_W; // 16 entries

    tensor_entry_t entries [TABLE_SIZE-1:0];

    // Combinational Lookup Ports
    assign src0_entry = entries[src0_id];
    assign src1_entry = entries[src1_id];

    // Table Storage & Lifetime Logic
    always_ff @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            for (int i = 0; i < TABLE_SIZE; i++) begin
                entries[i] <= '0;
            end
            err_tensor_invalid <= 1'b0;
        end else begin
            err_tensor_invalid <= 1'b0;

            // 1. Host/CSR Direct Table Write
            if (tt_write_en) begin
                entries[tt_write_id] <= tt_write_entry;
            end

            // 2. Producer Complete (Marks Tensor Valid)
            if (produce_pulse) begin
                entries[produce_id].valid <= 1'b1;
            end

            // 3. Consumer Complete (Decrements Lifetime)
            if (consume_pulse) begin
                if (!entries[consume_id].valid) begin
                    err_tensor_invalid <= 1'b1;
                end else if (entries[consume_id].consumer_count > 0) begin
                    entries[consume_id].consumer_count <= entries[consume_id].consumer_count - 1'b1;
                    if (entries[consume_id].consumer_count == 8'd1) begin
                        entries[consume_id].valid <= 1'b0; // Freed when count hits zero
                    end
                end
            end
        end
    end

endmodule